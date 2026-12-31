//! The main window: the shared React UI (apps/ui) in a web view (wry on WebKitGTK, in a tao window),
//! and its bridge to the app (apps/ui/src/types.ts is the contract).
//!
//! - The page is embedded in the binary (apps/ui/dist/index.html) and served as bb1://localhost/,
//!   with computers' screenshots at bb1://localhost/preview/<name>. BB1_UI_URL=http://localhost:5173
//!   loads the UI's dev server instead (cd apps/ui && bun run dev), for working on it live.
//! - App → page: the whole state as JSON, through window.bb1Receive, whenever something changes and
//!   once a second (latencies, viewers).
//! - Page → app: one JSON command per message (window.ipc.postMessage).
//!
//! The window has no title bar: the page reaches its top edge, and asks for it to be moved, resized and
//! closed (WindowCommand).
//!
//! The stream runs in its own process (stream.rs), which reports over its stdout and gets pairing
//! codes and the transfer to show on its stdin.
//!
//! Files (core/files.rs) come and go from this process, whether or not a stream is running. While its icon
//! is in the bar (tray.rs), closing the window only hides it.

use crate::core::directory::Directory;
use crate::core::filedesk::{Desk, Desktop};
use crate::core::files::{FileEvents, Files, FilesConfig, Transfer};
use crate::core::host::{Access, Host, HostEvents};
use crate::core::overlay;
use crate::core::proto::FileOffer;
use crate::core::recipients;
use crate::core::store::{self, Settings};
use crate::linux::sharing::Sharing;
use crate::linux::tray::{self, Pick, Tray};
use crate::linux::{ipc, portal};
use crate::logi;
use serde_json::{Value, json};
use std::borrow::Cow;
use std::io::{BufRead, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder, EventLoopProxy};
use tao::window::{Icon, ResizeDirection, Theme, WindowBuilder};
use wry::{DragDropEvent, WebViewBuilder};
use wry::http::{Response, header::CONTENT_TYPE};

#[cfg(bb1_ui)]
const PAGE: &str = include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../ui/dist/index.html"));
#[cfg(not(bb1_ui))]
const PAGE: &str = "<!doctype html><html><body style='background:#09090a;color:#eee;font:15px system-ui;padding:40px'>\
<h2>bb1's window isn't built</h2><p>Build the UI, then bb1 again:</p>\
<pre>cd apps/ui &amp;&amp; bun install &amp;&amp; bun run build\ncd ../windows &amp;&amp; cargo build --release</pre></body></html>";

#[derive(Debug)]
enum UserEvent {
    /// Something changed: send the state to the page.
    Push,
    Window(WindowCommand),
    /// Bring the window up.
    Show,
    /// Files over the window, or let go there.
    Drag(DragDropEvent),
    Picked(Pick),
}

/// What a title bar would do, asked for by the page.
#[derive(Debug, Clone, Copy)]
enum WindowCommand {
    Drag,
    Resize(ResizeDirection),
    Zoom,
    Minimize,
    Close,
}

/// Tiling desktops place windows themselves and give them no buttons.
fn tiling_desktop() -> bool {
    let desktop = std::env::var("XDG_CURRENT_DESKTOP").unwrap_or_default().to_lowercase();
    ["hyprland", "sway", "niri", "i3", "river", "bspwm", "awesome", "qtile", "dwm", "dwl"].iter().any(|d| desktop.split(':').any(|x| x == *d))
}

fn resize_direction(edge: &str) -> Option<ResizeDirection> {
    Some(match edge {
        "top" => ResizeDirection::North,
        "bottom" => ResizeDirection::South,
        "left" => ResizeDirection::West,
        "right" => ResizeDirection::East,
        "topLeft" => ResizeDirection::NorthWest,
        "topRight" => ResizeDirection::NorthEast,
        "bottomLeft" => ResizeDirection::SouthWest,
        "bottomRight" => ResizeDirection::SouthEast,
        _ => return None,
    })
}

/// The stream window's process, and what it last said.
struct StreamProc {
    label: String,
    address: String,
    /// What it was last told about transfers.
    transfers: Vec<overlay::Shown>,
    child: Child,
    stdin: Option<ChildStdin>,
    status: String,
    connected: bool,
    asking_code: Option<String>,
}

enum Share {
    Off,
    Starting,
    On(Sharing),
    Failed(String),
}

struct Model {
    settings: Settings,
    stream: Option<StreamProc>,
    last_ended: Option<String>,
    share: Share,
    pairing: Option<(String, String)>,
    me: String,
    desk: Desk,
}

impl Model {
    fn host(&self) -> Option<Host> {
        if let Share::On(s) = &self.share { Some(s.host().clone()) } else { None }
    }

    /// Transfers keep out of a stream's way.
    fn note_streaming(&self) {
        let watched = self.host().is_some_and(|h| !h.viewers().is_empty());
        self.desk.files.set_streaming(watched || self.stream.as_ref().is_some_and(|s| s.connected));
    }
}

type Shared = Arc<Mutex<Model>>;

struct UiHostEvents {
    model: Shared,
    files: Files,
    watching: Arc<AtomicBool>,
    proxy: EventLoopProxy<UserEvent>,
}

impl HostEvents for UiHostEvents {
    fn pairing_code(&self, device: &str, code: &str) {
        self.model.lock().unwrap().pairing = Some((device.to_string(), code.to_string()));
        crate::linux::app::notify(&format!("{device} wants to connect"), &format!("Type this code on it: {code}"));
        let _ = self.proxy.send_event(UserEvent::Push);
    }
    fn pairing_finished(&self, _paired: bool) {
        self.model.lock().unwrap().pairing = None;
        let _ = self.proxy.send_event(UserEvent::Push);
    }
    fn viewers_changed(&self, names: &[String]) {
        // (Not through the model: this can come from inside a call that holds it.)
        self.files.set_streaming(!names.is_empty() || self.watching.load(Relaxed));
        let _ = self.proxy.send_event(UserEvent::Push);
    }
}

struct UiFileEvents {
    proxy: EventLoopProxy<UserEvent>,
    /// The window's in front: it shows how a transfer went by itself.
    focused: Arc<AtomicBool>,
    /// So does the stream window.
    watching: Arc<AtomicBool>,
}

impl FileEvents for UiFileEvents {
    fn changed(&self) {
        let _ = self.proxy.send_event(UserEvent::Push);
    }
    fn milestone(&self, t: &Transfer) {
        let seen = self.focused.load(Relaxed) || (self.watching.load(Relaxed) && !t.incoming);
        if t.over() && t.phase != crate::core::files::Phase::Cancelled && !seen {
            crate::linux::app::notify_files(t);
        }
        self.changed();
    }
}

/// The desktop's own file picker and file manager.
struct LinuxDesktop;

impl LinuxDesktop {
    fn pick(title: &str, folder: bool, start: Option<PathBuf>, done: impl FnOnce(Vec<PathBuf>) + Send + 'static) {
        let title = title.to_string();
        std::thread::spawn(move || match portal::pick(&title, folder, start.as_deref()) {
            Ok(paths) if !paths.is_empty() => done(paths),
            Ok(_) => {}
            Err(e) => {
                logi!("files: {e}");
                crate::linux::app::notify("Couldn't open the file picker", "Drag files onto bb1's window instead.");
            }
        });
    }
}

impl Desktop for LinuxDesktop {
    fn pick_files(&self, title: &str, done: Box<dyn FnOnce(Vec<PathBuf>) + Send>) {
        Self::pick(title, false, None, done);
    }
    fn pick_folder(&self, title: &str, start: &Path, done: Box<dyn FnOnce(PathBuf) + Send>) {
        Self::pick(title, true, Some(start.into()), move |mut p| done(p.remove(0)));
    }
    fn show(&self, path: &Path) {
        show_in_files(path);
    }
}

/// Opens a folder, or the one a file is in (with it selected, where the file manager can).
pub fn show_in_files(path: &Path) {
    if path.is_dir() {
        let _ = Command::new("xdg-open").arg(path).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        return;
    }
    let path = path.to_path_buf();
    std::thread::spawn(move || {
        let encoded: String = path.to_string_lossy().bytes().map(|b| if b.is_ascii_alphanumeric() || b"/-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect();
        let shown = zbus::blocking::Connection::session()
            .and_then(|c| c.call_method(Some("org.freedesktop.FileManager1"), "/org/freedesktop/FileManager1", Some("org.freedesktop.FileManager1"), "ShowItems", &(vec![format!("file://{encoded}")], "")));
        if shown.is_err() {
            let _ = Command::new("xdg-open").arg(path.parent().unwrap_or(&path)).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        }
    });
}

/// Starting at login: an entry in the desktop's autostart folder.
fn autostart_path() -> PathBuf {
    let config = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).filter(|p| p.is_absolute());
    config.unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".config")).join("autostart/bb1.desktop")
}

fn set_autostart(on: bool) {
    let path = autostart_path();
    if !on {
        let _ = std::fs::remove_file(path);
        return;
    }
    let exe = std::env::current_exe().map(|p| p.display().to_string()).unwrap_or_else(|_| "bb1".into());
    let entry = format!("[Desktop Entry]\nType=Application\nName=bb1\nComment=Your other computers can send files here\nExec=\"{exe}\" --background\nIcon=bb1\nTerminal=false\nX-GNOME-Autostart-enabled=true\n");
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if let Err(e) = std::fs::write(&path, entry) {
        logi!("ui: couldn't set up opening at login: {e}");
    }
}

/// `background`: don't show the window yet. `waiting`: files to send, once a computer's picked.
pub fn run(background: bool, waiting: Vec<PathBuf>) {
    // Running already: that one comes forward.
    if ipc::ask(&if background { json!({}) } else { json!({ "show": true }) }).is_some() {
        return;
    }
    // WebKitGTK's DMA-BUF renderer shows a blank or flickering window with NVIDIA's driver.
    if std::path::Path::new("/proc/driver/nvidia/version").exists() && std::env::var_os("WEBKIT_DISABLE_DMABUF_RENDERER").is_none() {
        unsafe { std::env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1") };
    }
    let event_loop = EventLoopBuilder::<UserEvent>::with_user_event().build();
    let proxy = event_loop.create_proxy();
    let window = WindowBuilder::new()
        .with_title("bb1")
        .with_inner_size(tao::dpi::LogicalSize::new(1100.0, 760.0))
        .with_min_inner_size(tao::dpi::LogicalSize::new(480.0, 420.0))
        .with_theme(Some(Theme::Dark))
        .with_decorations(false)
        .with_window_icon(icon())
        .with_visible(!background)
        .build(&event_loop)
        .expect("couldn't open bb1's window");

    let settings = Settings::load();
    let start_sharing = settings.sharing;
    let (focused, watching) = (Arc::new(AtomicBool::new(!background)), Arc::new(AtomicBool::new(false)));
    let files = Files::new(FilesConfig::from_settings(&settings), Arc::new(UiFileEvents { proxy: proxy.clone(), focused: focused.clone(), watching: watching.clone() }));
    if let Err(e) = files.listen() {
        logi!("files: {e}");
    }
    let desk = Desk::new(files);
    desk.hold(waiting);
    let model: Shared = Arc::new(Mutex::new(Model {
        settings,
        stream: None,
        last_ended: None,
        share: Share::Off,
        pairing: None,
        me: store::device_name(),
        desk,
    }));
    WATCHING.with(|w| *w.borrow_mut() = Some(watching));
    let p = proxy.clone();
    let directory = Directory::start(move || {
        let _ = p.send_event(UserEvent::Push);
    });

    let previews = directory.clone();
    let (m, p) = (model.clone(), proxy.clone());
    let dir = directory.clone();
    let mut builder = WebViewBuilder::new()
        .with_background_color((9, 9, 10, 255))
        .with_devtools(cfg!(debug_assertions))
        .with_custom_protocol("bb1".into(), move |_id, request| {
            let path = request.uri().path().to_string();
            if let Some(name) = path.strip_prefix("/preview/") {
                let name = percent_decode(name);
                if let Some(p) = previews.preview(&name) {
                    return Response::builder().header(CONTENT_TYPE, "image/jpeg").header("Cache-Control", "max-age=31536000").body(Cow::Owned(p.jpeg.to_vec())).unwrap();
                }
                return Response::builder().status(404).body(Cow::Borrowed(&b""[..])).unwrap();
            }
            Response::builder().header(CONTENT_TYPE, "text/html; charset=utf-8").body(Cow::Borrowed(PAGE.as_bytes())).unwrap()
        })
        .with_ipc_handler(move |req| {
            let body: &String = req.body();
            match serde_json::from_str::<Value>(body) {
                Ok(cmd) => command(&m, &dir, &p, &cmd),
                Err(e) => logi!("ui: bad message from the page: {e}"),
            }
        });
    let p = proxy.clone();
    builder = builder.with_drag_drop_handler(move |e| {
        let _ = p.send_event(UserEvent::Drag(e));
        true
    });
    builder = match std::env::var("BB1_UI_URL") {
        Ok(url) => builder.with_url(url),
        Err(_) => builder.with_url("bb1://localhost/"),
    };
    let webview = {
        use tao::platform::unix::WindowExtUnix;
        use wry::WebViewBuilderExtUnix;
        builder.build_gtk(window.default_vbox().expect("no GTK box")).expect("couldn't open the web view")
    };

    if start_sharing {
        start_sharing_now(&model, &proxy);
    }
    let p = proxy.clone();
    let mut tray = Tray::start(move |pick| {
        let _ = p.send_event(UserEvent::Picked(pick));
    });
    {
        let (model, dir, proxy) = (model.clone(), directory.clone(), proxy.clone());
        ipc::serve(move |v| asked(&v, &model, &dir, &proxy));
    }
    let mut dragged = 0;
    let tiling = tiling_desktop();
    let frame = move |maximized: bool| {
        if tiling {
            return json!({ "buttons": [], "maximized": maximized });
        }
        json!({
            "buttons": ["minimize", "maximize", "close"],
            "maximized": maximized,
            "edges": ["top", "bottom", "left", "right", "topLeft", "topRight", "bottomLeft", "bottomRight"],
        })
    };
    let quit = {
        let model = model.clone();
        move || {
            let mut m = model.lock().unwrap();
            disconnect(&mut m);
            m.desk.files.stop();
            if let Share::On(s) = std::mem::replace(&mut m.share, Share::Off) {
                s.stop();
            }
            ipc::stop_serving();
        }
    };
    let state_of = model.clone();
    // Closed: gone, or only out of sight while the icon in the bar is there to bring it back.
    let close = {
        let (model, directory) = (model.clone(), directory.clone());
        move |window: &tao::window::Window, tray: &Option<Tray>| {
            let mut m = model.lock().unwrap();
            if !m.settings.keep_running || !tray.as_ref().is_some_and(|t| t.there()) {
                return false;
            }
            window.set_visible(false);
            directory.set_active(false);
            if !m.settings.told_about_tray {
                m.settings.told_about_tray = true;
                m.settings.save();
                crate::linux::app::notify("bb1 is still running", "It's in the bar, so your other computers can send files here. Its menu quits it.");
            }
            true
        }
    };
    let mut last_push = Instant::now() - Duration::from_secs(10);
    event_loop.run(move |event, _, control_flow| {
        *control_flow = ControlFlow::WaitUntil(Instant::now() + Duration::from_secs(1));
        match event {
            Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => {
                if !close(&window, &tray) {
                    quit();
                    *control_flow = ControlFlow::Exit;
                }
            }
            Event::WindowEvent { event: WindowEvent::Focused(on), .. } => {
                focused.store(on, Relaxed);
                directory.set_active(on);
            }
            Event::UserEvent(UserEvent::Show) => {
                window.set_visible(true);
                window.set_minimized(false);
                window.set_focus();
                directory.set_active(true);
                directory.refresh_now();
                let _ = proxy.send_event(UserEvent::Push);
            }
            Event::UserEvent(UserEvent::Picked(pick)) => {
                let page = |c: Value| command(&state_of, &directory, &proxy, &c);
                match pick {
                    Pick::Open => {
                        let _ = proxy.send_event(UserEvent::Show);
                    }
                    Pick::Send(id) => page(json!({ "cmd": "pickFiles", "to": id })),
                    Pick::ReceivedFiles => page(json!({ "cmd": "openFolder" })),
                    Pick::Share(on) => page(json!({ "cmd": "setSharing", "on": on })),
                    Pick::Quit => {
                        quit();
                        *control_flow = ControlFlow::Exit;
                    }
                }
            }
            Event::UserEvent(UserEvent::Drag(e)) => {
                let event = match e {
                    DragDropEvent::Enter { paths, position: (x, y) } => {
                        dragged = paths.len();
                        json!({ "kind": "over", "x": x, "y": y, "count": dragged })
                    }
                    DragDropEvent::Over { position: (x, y) } => json!({ "kind": "over", "x": x, "y": y, "count": dragged }),
                    DragDropEvent::Drop { paths, position: (x, y) } => {
                        // Kept here first: the page answers with who it's for, or asks.
                        state_of.lock().unwrap().desk.hold(paths);
                        push(&webview, &state_of, &directory, frame(window.is_maximized()));
                        json!({ "kind": "drop", "x": x, "y": y })
                    }
                    _ => json!({ "kind": "leave" }),
                };
                let _ = webview.evaluate_script(&format!("window.bb1Drop && window.bb1Drop({event})"));
            }
            Event::UserEvent(UserEvent::Window(c)) => match c {
                WindowCommand::Drag => {
                    let _ = window.drag_window();
                }
                WindowCommand::Resize(d) => {
                    let _ = window.drag_resize_window(d);
                }
                WindowCommand::Zoom => window.set_maximized(!window.is_maximized()),
                WindowCommand::Minimize => window.set_minimized(true),
                WindowCommand::Close => {
                    if !close(&window, &tray) {
                        quit();
                        *control_flow = ControlFlow::Exit;
                    }
                }
            },
            Event::WindowEvent { event: WindowEvent::Resized(_), .. } => {
                let _ = proxy.send_event(UserEvent::Push); // maximized, or not any more
            }
            Event::UserEvent(UserEvent::Push) => {
                push(&webview, &model, &directory, frame(window.is_maximized()));
                show_elsewhere(&model, &directory, &mut tray);
                last_push = Instant::now();
            }
            Event::NewEvents(tao::event::StartCause::ResumeTimeReached { .. }) if last_push.elapsed() >= Duration::from_millis(900) => {
                push(&webview, &model, &directory, frame(window.is_maximized()));
                show_elsewhere(&model, &directory, &mut tray);
                if !window.is_visible() {
                    directory.set_active(false); // started in the background: nobody's looking
                }
                last_push = Instant::now();
            }
            _ => {}
        }
    });
}

thread_local! {
    /// The stream window is connected (UiFileEvents, UiHostEvents). Kept here for `connect`.
    static WATCHING: std::cell::RefCell<Option<Arc<AtomicBool>>> = const { std::cell::RefCell::new(None) };
}

fn watching() -> Arc<AtomicBool> {
    WATCHING.with(|w| w.borrow().clone()).unwrap_or_default()
}

/// Another `bb1` asks something (ipc.rs).
fn asked(v: &Value, model: &Shared, directory: &Directory, proxy: &EventLoopProxy<UserEvent>) -> Value {
    if v.get("show").is_some() {
        let _ = proxy.send_event(UserEvent::Show);
    }
    if let Some(paths) = v.get("send").and_then(Value::as_array) {
        let paths: Vec<PathBuf> = paths.iter().filter_map(Value::as_str).map(PathBuf::from).collect();
        let (desk, host) = {
            let m = model.lock().unwrap();
            (m.desk.clone(), m.host())
        };
        match v.get("to").and_then(Value::as_str) {
            Some(to) => {
                let Some(r) = recipients::all(directory, host.as_ref()).into_iter().find(|r| r.id == to || r.name.eq_ignore_ascii_case(to)) else {
                    return json!({ "error": format!("{to} isn't there. Is bb1 open on it?") });
                };
                desk.files.send(paths, r);
            }
            None => {
                desk.hold(paths);
                let _ = proxy.send_event(UserEvent::Show);
            }
        }
    }
    json!({ "ok": true })
}

/// How the transfers go, for the stream window and the icon in the bar.
fn show_elsewhere(model: &Shared, directory: &Directory, tray: &mut Option<Tray>) {
    let (transfers, host, sharing) = {
        let mut m = model.lock().unwrap();
        let transfers = m.desk.files.transfers();
        let shown = overlay::Shown::list(&transfers);
        if let Some(st) = m.stream.as_mut().filter(|st| st.connected && st.transfers != shown) {
            if let Some(stdin) = st.stdin.as_mut() {
                let _ = writeln!(stdin, "{}", json!({ "transfers": shown }));
                let _ = stdin.flush();
            }
            st.transfers = shown;
        }
        (transfers, m.host(), !matches!(m.share, Share::Off | Share::Failed(_)))
    };
    let Some(tray) = tray else { return };
    let status = transfers.iter().find(|t| !t.over()).map(|t| format!("{} {}, {:.0}%", if t.incoming { "Getting" } else { "Sending" }, t.name, t.fraction() * 100.0));
    let to = recipients::all(directory, host.as_ref()).into_iter().map(|r| (r.id, r.name)).collect();
    tray.show(tray::Shown { to, sharing, status });
}

fn icon() -> Option<Icon> {
    let (rgba, w, h) = icon_rgba()?;
    Icon::from_rgba(rgba, w, h).ok()
}

pub fn icon_rgba() -> Option<(Vec<u8>, u32, u32)> {
    let mut reader = png::Decoder::new(std::io::Cursor::new(&include_bytes!("../../res/bb1.png")[..])).read_info().ok()?;
    let mut buf = vec![0; reader.output_buffer_size()?];
    let info = reader.next_frame(&mut buf).ok()?;
    if info.color_type != png::ColorType::Rgba {
        return None;
    }
    buf.truncate(info.width as usize * info.height as usize * 4);
    Some((buf, info.width, info.height))
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// The state the page shows (apps/ui/src/types.ts, State).
fn state(model: &Shared, directory: &Directory, frame: Value) -> Value {
    let m = model.lock().unwrap();
    let computers: Vec<Value> = directory
        .entries()
        .into_iter()
        .map(|e| {
            let preview = directory.preview(&e.name);
            let known = e.address.as_deref().and_then(|a| store::KnownHost::find(a, &e.name)).or_else(|| store::KnownHost::find("", &e.name));
            json!({
                "name": e.name,
                "address": e.address,
                "online": e.online,
                "quiet": e.quiet,
                "latencyMs": directory.latency_ms(&e.name),
                "previewVersion": preview.as_ref().map(|p| p.version),
                "previewAgo": preview.as_ref().filter(|_| !e.online).map(|p| crate::core::directory::ago(p.at)),
                "canForget": known.is_some(),
            })
        })
        .collect();
    let (share_state, error, viewers) = match &m.share {
        Share::Off => ("off", None, vec![]),
        Share::Starting => ("starting", None, vec![]),
        Share::Failed(e) => ("failed", Some(e.clone()), vec![]),
        Share::On(s) => (
            "on",
            None,
            s.host()
                .viewers()
                .into_iter()
                .map(|v| json!({ "id": v.id, "name": v.name, "mouse": v.mouse, "keyboard": v.keyboard, "controller": v.controller }))
                .collect(),
        ),
    };
    let s = &m.settings;
    let files = m.desk.state(directory, m.host().as_ref(), s);
    json!({
        "platform": "linux",
        "frame": frame,
        "me": m.me,
        "build": crate::core::updater::this_version(),
        "tailscaleRunning": directory.tailscale_running(),
        "computers": computers,
        "stream": m.stream.as_ref().map(|st| json!({
            "label": st.label,
            "status": st.status,
            "connected": st.connected,
            "askingCode": st.asking_code,
        })),
        "lastEnded": m.last_ended,
        "sharing": {
            "state": share_state,
            "error": error,
            "pairing": m.pairing.as_ref().filter(|_| share_state == "on").map(|(d, c)| json!({ "device": d, "code": c })),
            "viewers": viewers,
        },
        "settings": {
            "sound": s.sound,
            "clipboard": s.clipboard,
            "modifierLayout": s.modifier_layout,
            "allowTailscale": s.allow_tailscale,
            "allowPairing": s.allow_pairing,
            "sharing": s.sharing,
            "nightly": s.nightly,
            "receiveFiles": s.receive_files,
        },
        "files": files,
        "app": { "openAtLogin": autostart_path().exists(), "keepRunning": s.keep_running },
        "logDir": store::log_dir().display().to_string(),
        "pairedCount": crate::core::host::paired_device_count(),
    })
}

fn push(webview: &wry::WebView, model: &Shared, directory: &Directory, frame: Value) {
    let s = state(model, directory, frame);
    let _ = webview.evaluate_script(&format!("window.bb1Receive && window.bb1Receive({{type:'state',state:{s}}})"));
}

/// One command from the page (apps/ui/src/types.ts, Command).
fn command(model: &Shared, directory: &Directory, proxy: &EventLoopProxy<UserEvent>, c: &Value) {
    let s = |k: &str| c.get(k).and_then(Value::as_str).unwrap_or_default().to_string();
    let b = |k: &str| c.get(k).and_then(Value::as_bool).unwrap_or(false);
    match c.get("cmd").and_then(Value::as_str).unwrap_or_default() {
        "ready" => directory.set_active(true),
        "look" => directory.look(&s("name"), c.get("width").and_then(Value::as_i64).unwrap_or(0)),
        "dragWindow" | "resizeWindow" | "zoomWindow" | "minimizeWindow" | "closeWindow" => {
            let what = match c["cmd"].as_str().unwrap_or_default() {
                "dragWindow" => Some(WindowCommand::Drag),
                "resizeWindow" => resize_direction(&s("edge")).map(WindowCommand::Resize),
                "zoomWindow" => Some(WindowCommand::Zoom),
                "minimizeWindow" => Some(WindowCommand::Minimize),
                _ => Some(WindowCommand::Close),
            };
            if let Some(what) = what {
                let _ = proxy.send_event(UserEvent::Window(what));
            }
            return;
        }
        "connect" => connect(model, proxy, &s("address"), &s("label")),
        "disconnect" => disconnect(&mut model.lock().unwrap()),
        "sendCode" => {
            let code: String = s("code").chars().filter(|c| c.is_ascii_digit()).collect();
            let mut m = model.lock().unwrap();
            if let Some(st) = m.stream.as_mut() {
                if let Some(stdin) = st.stdin.as_mut() {
                    let _ = writeln!(stdin, "{code}");
                    let _ = stdin.flush();
                }
                st.asking_code = None;
            }
        }
        "setSharing" => {
            let on = b("on");
            {
                let mut m = model.lock().unwrap();
                m.settings.sharing = on;
                m.settings.save();
            }
            if on {
                start_sharing_now(model, proxy);
            } else {
                let old = std::mem::replace(&mut model.lock().unwrap().share, Share::Off);
                if let Share::On(s) = old {
                    s.stop();
                }
                model.lock().unwrap().pairing = None;
            }
        }
        "setViewerAccess" => {
            let id = c.get("id").and_then(Value::as_u64).unwrap_or(0) as u32;
            let what = match s("what").as_str() {
                "mouse" => Access::Mouse,
                "keyboard" => Access::Keyboard,
                _ => Access::Controller,
            };
            if let Share::On(sh) = &model.lock().unwrap().share {
                sh.host().set_access(id, what, b("on"));
            }
        }
        "disconnectViewer" => {
            let id = c.get("id").and_then(Value::as_u64).unwrap_or(0) as u32;
            if let Share::On(sh) = &model.lock().unwrap().share {
                sh.host().disconnect(id);
            }
        }
        "setSettings" => {
            let Some(new) = c.get("settings") else { return };
            let mut m = model.lock().unwrap();
            let st = &mut m.settings;
            let flag = |k: &str, v: &mut bool| {
                if let Some(x) = new.get(k).and_then(Value::as_bool) {
                    *v = x;
                }
            };
            flag("sound", &mut st.sound);
            flag("clipboard", &mut st.clipboard);
            flag("allowTailscale", &mut st.allow_tailscale);
            flag("allowPairing", &mut st.allow_pairing);
            flag("nightly", &mut st.nightly);
            flag("receiveFiles", &mut st.receive_files);
            if let Some(l) = new.get("modifierLayout").and_then(Value::as_str) {
                st.modifier_layout = l.to_string();
            }
            st.save();
            if let Share::On(sh) = &m.share {
                sh.apply_settings(&m.settings);
            }
            m.desk.files.configure(FilesConfig::from_settings(&m.settings));
        }
        "setApp" => {
            let app = c.get("app").cloned().unwrap_or_default();
            if let Some(on) = app.get("openAtLogin").and_then(Value::as_bool) {
                set_autostart(on);
            }
            if let Some(on) = app.get("keepRunning").and_then(Value::as_bool) {
                let mut m = model.lock().unwrap();
                m.settings.keep_running = on;
                m.settings.save();
            }
        }
        "openLogs" => {
            let _ = Command::new("xdg-open").arg(store::log_dir()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        }
        "dismissEnded" => model.lock().unwrap().last_ended = None,
        "forgetPaired" => crate::core::host::forget_paired_devices(),
        "forgetComputer" => {
            if let Some(k) = store::KnownHost::find("", &s("name")) {
                store::KnownHost::forget(&k.host_id);
                logi!("ui: forgot the pairing with {}", k.name);
            }
            directory.refresh_now();
        }
        "cancelPairing" => {
            if let Share::On(sh) = &model.lock().unwrap().share {
                sh.host().cancel_pairing();
            }
            model.lock().unwrap().pairing = None;
        }
        other => {
            let (desk, settings) = {
                let m = model.lock().unwrap();
                (m.desk.clone(), m.settings.clone())
            };
            let host = {
                let model = model.clone();
                move || model.lock().unwrap().host()
            };
            let (m, p) = (model.clone(), proxy.clone());
            let save_in = move |folder: Option<String>| {
                let mut m = m.lock().unwrap();
                m.settings.files_folder = folder;
                m.settings.save();
                m.desk.files.configure(FilesConfig::from_settings(&m.settings));
                let _ = p.send_event(UserEvent::Push);
            };
            if !desk.command(c, directory, host, &LinuxDesktop, &settings, save_in) {
                logi!("ui: unknown command {other}");
            }
        }
    }
    let _ = proxy.send_event(UserEvent::Push);
}

fn start_sharing_now(model: &Shared, proxy: &EventLoopProxy<UserEvent>) {
    model.lock().unwrap().share = Share::Starting;
    let (model, proxy, watching) = (model.clone(), proxy.clone(), watching());
    std::thread::spawn(move || {
        let (settings, files) = {
            let m = model.lock().unwrap();
            (m.settings.clone(), m.desk.files.clone())
        };
        let events = Arc::new(UiHostEvents { model: model.clone(), files: files.clone(), watching, proxy: proxy.clone() });
        let result = Sharing::start(events, &settings, false, Some(files));
        let mut m = model.lock().unwrap();
        match result {
            Ok(sharing) => {
                if matches!(m.share, Share::Starting) {
                    m.share = Share::On(sharing);
                } else {
                    sharing.stop(); // turned off while starting
                }
            }
            Err(e) => {
                logi!("host: couldn't share: {e}");
                if matches!(m.share, Share::Starting) {
                    m.share = Share::Failed(e);
                }
            }
        }
        drop(m);
        let _ = proxy.send_event(UserEvent::Push);
    });
}

fn connect(model: &Shared, proxy: &EventLoopProxy<UserEvent>, address: &str, label: &str) {
    let mut m = model.lock().unwrap();
    disconnect(&mut m);
    m.last_ended = None;
    let exe = std::env::current_exe().unwrap_or_else(|_| "bb1".into());
    let child = Command::new(exe).args(["--stream", address, "--label", label]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit()).spawn();
    let mut child = match child {
        Ok(c) => c,
        Err(e) => {
            m.last_ended = Some(format!("Couldn't start the stream window: {e}"));
            return;
        }
    };
    let shown = if label.is_empty() { store::host_of(address) } else { label.to_string() };
    let pid = child.id();
    if let Some(out) = child.stdout.take() {
        let (model, proxy, watching) = (model.clone(), proxy.clone(), watching());
        std::thread::spawn(move || {
            let mut ended = None;
            for line in std::io::BufReader::new(out).lines().map_while(Result::ok) {
                let Some(rest) = line.strip_prefix('@') else { continue };
                let (kind, text) = rest.split_once(' ').unwrap_or((rest, ""));
                let mut m = model.lock().unwrap();
                let desk = m.desk.clone();
                if let Some(st) = m.stream.as_mut().filter(|st| st.child.id() == pid) {
                    match kind {
                        "status" => {
                            st.status = text.to_string();
                            if !text.starts_with("Type the") {
                                st.asking_code = None;
                            }
                        }
                        "connected" => {
                            st.connected = true;
                            watching.store(true, Relaxed);
                            st.asking_code = None;
                            st.label = text.to_string();
                            st.status = "Connected".into();
                        }
                        "ask-code" => st.asking_code = Some(text.to_string()),
                        "paired" => st.status = format!("Paired with {text}"),
                        "notice" => st.status = text.to_string(),
                        "ended" => ended = Some(text.to_string()),
                        // Dropped on its window.
                        "files" => {
                            let paths = serde_json::from_str::<Vec<PathBuf>>(text).unwrap_or_default();
                            let to = recipients::host_at(&st.address, &st.label);
                            if !paths.is_empty() {
                                desk.files.send(paths, to);
                            }
                        }
                        // The computer it shows has files for this one.
                        "file-waiting" => {
                            let w = serde_json::from_str::<Value>(text).unwrap_or_default();
                            if let (Ok(offer), Some(address)) = (serde_json::from_value::<FileOffer>(w["offer"].clone()), w["address"].as_str()) {
                                desk.files.fetch(offer, address);
                            }
                        }
                        _ => {}
                    }
                }
                m.note_streaming();
                drop(m);
                let _ = proxy.send_event(UserEvent::Push);
            }
            // The stream window closed.
            let mut m = model.lock().unwrap();
            if m.stream.as_ref().is_none_or(|st| st.child.id() == pid) {
                watching.store(false, Relaxed);
            }
            if m.stream.as_ref().is_some_and(|st| st.child.id() == pid) {
                if let Some(mut st) = m.stream.take() {
                    std::thread::spawn(move || {
                        let _ = st.child.wait();
                    });
                }
                let reason = ended.unwrap_or_else(|| "The stream window closed.".into());
                if reason != "Disconnected." {
                    m.last_ended = Some(reason);
                }
            }
            m.note_streaming();
            drop(m);
            let _ = proxy.send_event(UserEvent::Push);
        });
    }
    let stdin = child.stdin.take();
    m.stream = Some(StreamProc { label: shown, address: address.to_string(), transfers: Vec::new(), child, stdin, status: "Connecting…".into(), connected: false, asking_code: None });
    m.settings.last_address = Some(address.to_string());
    m.settings.save();
}

fn disconnect(m: &mut Model) {
    if let Some(mut st) = m.stream.take() {
        // SIGTERM: the stream window says goodbye to the host and closes.
        unsafe { kill(st.child.id() as i32, 15) };
        std::thread::spawn(move || {
            let _ = st.child.wait();
        });
    }
}

unsafe extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}
