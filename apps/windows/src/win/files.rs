//! Files, on Windows: the engine (core/files.rs) with this PC's file pickers, Explorer, notifications, and
//! "Send with bb1" in Explorer's right-click menu (installer/bb1.nsi), which starts `bb1.exe send …` and
//! hands the files to the copy that's running.

use crate::core::directory::Directory;
use crate::core::filedesk::{Desk, Desktop};
use crate::core::files::{FileEvents, Files, FilesConfig, Phase, Transfer};
use crate::core::overlay::Shown;
use crate::core::proto::FileOffer;
use crate::core::recipients;
use crate::logi;
use crate::win::app::{self, UiEvent};
use crate::win::{connect, stream, tray, webui};
use serde_json::{Value, json};
use std::cell::Cell;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::*;
use windows::Win32::System::Com::*;
use windows::Win32::System::DataExchange::COPYDATASTRUCT;
use windows::Win32::System::Registry::*;
use windows::Win32::System::Threading::GetCurrentProcessId;
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HSTRING, w};

static DESK: OnceLock<Desk> = OnceLock::new();
static DIRECTORY: OnceLock<Directory> = OnceLock::new();
/// What the last notification was about: a click on it shows this.
static NOTIFIED: Mutex<Option<PathBuf>> = Mutex::new(None);

thread_local! {
    /// When files last came from Explorer (UI thread).
    static CAME: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// UI thread, once, before the window and the icon.
pub fn start() {
    let files = Files::new(FilesConfig::from_settings(&app::settings()), Arc::new(AppFileEvents));
    if let Err(e) = files.listen() {
        logi!("files: {e}");
    }
    let _ = DESK.set(Desk::new(files));
}

pub fn stop() {
    if let Some(d) = DESK.get() {
        d.files.stop();
    }
}

pub fn use_directory(d: &Directory) {
    let _ = DIRECTORY.set(d.clone());
}

pub fn engine() -> Option<Files> {
    DESK.get().map(|d| d.files.clone())
}

struct AppFileEvents;

impl FileEvents for AppFileEvents {
    fn changed(&self) {
        app::post(UiEvent::HostsChanged);
    }
    fn milestone(&self, t: &Transfer) {
        if t.over() && t.phase != Phase::Cancelled && !seen(t) {
            let title = if t.incoming { format!("{} from {}", t.name, t.peer) } else { t.name.clone() };
            *NOTIFIED.lock().unwrap() = t.path.clone().filter(|_| t.incoming && t.phase == Phase::Done);
            tray::notify_about(&title, &t.status());
        }
        self.changed();
    }
}

/// The window in front shows how it went by itself: bb1's own, or the stream's for what it sent.
fn seen(t: &Transfer) -> bool {
    let front = unsafe { GetForegroundWindow() };
    app::event_window() == Some(front) || (!t.incoming && !front.is_invalid() && app::stream_window() == Some(front))
}

/// The notification was clicked.
pub fn show_notified() {
    if let Some(p) = NOTIFIED.lock().unwrap().take() {
        show_in_explorer(&p);
    }
}

/// UI thread: something about transfers, viewers or the connection changed.
pub fn changed() {
    let Some(d) = DESK.get() else { return };
    // Transfers keep out of a stream's way.
    d.files.set_streaming(stream::connected() || !tray::viewers().is_empty());
    stream::show_transfers(Shown::list(&d.files.transfers()));
}

pub fn settings_changed() {
    if let Some(d) = DESK.get() {
        d.files.configure(FilesConfig::from_settings(&app::settings()));
    }
}

/// For the page (apps/ui/src/types.ts, FilesState).
pub fn state() -> Value {
    match (DESK.get(), DIRECTORY.get()) {
        (Some(d), Some(dir)) => d.state(dir, tray::host().as_ref(), &app::settings()),
        _ => Value::Null,
    }
}

/// A command from the page, or the icon's menu. false: it isn't about files.
pub fn command(c: &Value) -> bool {
    let (Some(d), Some(dir)) = (DESK.get(), DIRECTORY.get()) else { return false };
    let save_in = |folder: Option<String>| {
        app::post(UiEvent::Run(Box::new(move || {
            app::update_settings(|s| s.files_folder = folder);
            settings_changed();
            connect::refresh();
        })));
    };
    d.command(c, dir, tray::host, &Explorer, &app::settings(), save_in)
}

/// Who files can go to now: id and name.
pub fn recipients() -> Vec<(String, String)> {
    DIRECTORY.get().map(|d| recipients::all(d, tray::host().as_ref()).into_iter().map(|r| (r.id, r.name)).collect()).unwrap_or_default()
}

/// "Sending holiday.mov, 40%", while something's on its way.
pub fn under_way() -> Option<String> {
    let t = DESK.get()?.files.transfers().into_iter().find(|t| !t.over())?;
    Some(format!("{} {}, {:.0}%", if t.incoming { "Getting" } else { "Sending" }, t.name, t.fraction() * 100.0))
}

/// Dropped on the main window: kept until the page says who they're for.
pub fn hold(paths: Vec<PathBuf>) {
    if let Some(d) = DESK.get() {
        d.hold(paths);
    }
}

/// To the computer the stream window shows.
pub fn send_to_host(paths: Vec<PathBuf>, address: &str, label: &str) {
    if let Some(d) = DESK.get().filter(|_| !paths.is_empty()) {
        d.files.send(paths, recipients::host_at(address, label));
    }
}

pub fn pick_for_host(address: &str, label: &str) {
    let (address, label) = (address.to_string(), label.to_string());
    Explorer.pick_files(&format!("Send files to {label}"), Box::new(move |paths| send_to_host(paths, &address, &label)));
}

/// The computer a stream shows has files for this one.
pub fn fetch(offer: FileOffer, address: &str) {
    if let Some(d) = DESK.get() {
        d.files.fetch(offer, address);
    }
}

// MARK: From Explorer

/// `bb1.exe send [--to COMPUTER] FILES…`: the files, and who they're for. None: this isn't that.
pub fn asked_to_send() -> Option<(Vec<PathBuf>, Option<String>)> {
    let mut args = std::env::args_os().skip(1);
    if args.next()? != "send" {
        return None;
    }
    let (mut paths, mut to) = (Vec::new(), None);
    while let Some(a) = args.next() {
        if a == "--to" {
            to = args.next().map(|t| t.to_string_lossy().into_owned());
        } else {
            paths.push(std::path::absolute(&a).unwrap_or_else(|_| a.into()));
        }
    }
    Some((paths, to))
}

/// For the bb1 that's running (`copied` gets it there).
pub fn hand_over(to_window: HWND, paths: &[PathBuf], to: &Option<String>) {
    let text = json!({ "send": paths, "to": to }).to_string();
    let data = COPYDATASTRUCT { dwData: COPY_ID, cbData: text.len() as u32, lpData: text.as_ptr() as *mut _ };
    unsafe {
        SendMessageTimeoutW(to_window, WM_COPYDATA, WPARAM(0), LPARAM(&data as *const _ as isize), SMTO_ABORTIFHUNG, 5000, None);
    }
}

const COPY_ID: usize = 0x6262_3101;

/// WM_COPYDATA on the main window.
pub fn copied(lparam: LPARAM) -> LRESULT {
    let data = unsafe { &*(lparam.0 as *const COPYDATASTRUCT) };
    if data.dwData != COPY_ID || data.lpData.is_null() {
        return LRESULT(0);
    }
    let bytes = unsafe { std::slice::from_raw_parts(data.lpData as *const u8, data.cbData as usize) };
    if let Ok(v) = serde_json::from_slice::<Value>(bytes) {
        let paths = serde_json::from_value(v["send"].clone()).unwrap_or_default();
        let to = v["to"].as_str().map(str::to_string);
        // Not in here: the other copy waits for this to return.
        app::post(UiEvent::Run(Box::new(move || send(paths, to))));
    }
    LRESULT(1)
}

/// UI thread: files from Explorer. Without a `to` the window comes up and asks.
pub fn send(paths: Vec<PathBuf>, to: Option<String>) {
    let (Some(d), Some(dir)) = (DESK.get(), DIRECTORY.get()) else { return };
    if paths.is_empty() {
        return connect::bring_forward();
    }
    if let Some(to) = to {
        match recipients::all(dir, tray::host().as_ref()).into_iter().find(|r| r.id == to || r.name.eq_ignore_ascii_case(&to)) {
            Some(r) => {
                d.files.send(paths, r);
            }
            None => tray::notify(&format!("{to} isn't there"), "Is bb1 open on it?"),
        }
        return;
    }
    // Explorer starts one bb1 for each selected file: they belong together.
    let same_click = CAME.with(|c| c.replace(Some(Instant::now()))).is_some_and(|t| t.elapsed() < Duration::from_secs(3));
    if same_click { d.hold_more(paths) } else { d.hold(paths) }
    if webui::active() {
        if !same_click {
            connect::bring_forward();
        }
        connect::refresh();
    } else if !same_click {
        // No page to ask (no WebView2): a menu does, once they've all come.
        std::thread::spawn(|| {
            std::thread::sleep(Duration::from_millis(1500));
            app::post(UiEvent::Run(Box::new(|| {
                command(&match tray::ask_who() {
                    Some(id) => json!({ "cmd": "sendFiles", "to": id }),
                    None => json!({ "cmd": "forgetDropped" }),
                });
            })));
        });
    }
}

// MARK: Explorer and its pickers

struct Explorer;

impl Desktop for Explorer {
    fn pick_files(&self, title: &str, done: Box<dyn FnOnce(Vec<PathBuf>) + Send>) {
        pick(title, FOS_ALLOWMULTISELECT | FOS_FILEMUSTEXIST, None, done);
    }
    fn pick_folder(&self, title: &str, start: &Path, done: Box<dyn FnOnce(PathBuf) + Send>) {
        pick(title, FOS_PICKFOLDERS, Some(start.into()), move |mut p| done(p.remove(0)));
    }
    fn show(&self, path: &Path) {
        show_in_explorer(path);
    }
}

/// Opens a folder, or the one a file is in with it selected.
fn show_in_explorer(path: &Path) {
    let mut c = std::process::Command::new("explorer.exe");
    if path.is_dir() {
        c.arg(path);
    } else {
        c.raw_arg(format!("/select,\"{}\"", path.display()));
    }
    let _ = c.spawn();
}

/// On its own thread, so a stream goes on meanwhile.
fn pick(title: &str, options: FILEOPENDIALOGOPTIONS, start: Option<PathBuf>, done: impl FnOnce(Vec<PathBuf>) + Send + 'static) {
    let title = HSTRING::from(title);
    // In front of whichever of bb1's windows asked.
    let owner = unsafe {
        let front = GetForegroundWindow();
        let mut process = 0;
        GetWindowThreadProcessId(front, Some(&mut process));
        if process == GetCurrentProcessId() && IsWindowVisible(front).as_bool() { front.0 as isize } else { 0 }
    };
    std::thread::spawn(move || {
        let picked = unsafe {
            let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
            let picked = run_picker(&title, options, start, owner);
            CoUninitialize();
            picked
        };
        match picked {
            Ok(paths) if !paths.is_empty() => done(paths),
            Ok(_) => {}
            Err(e) if e.code() == ERROR_CANCELLED.to_hresult() => {}
            Err(e) => logi!("files: the picker didn't open: {e}"),
        }
    });
}

unsafe fn run_picker(title: &HSTRING, options: FILEOPENDIALOGOPTIONS, start: Option<PathBuf>, owner: isize) -> windows::core::Result<Vec<PathBuf>> {
    unsafe {
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(dialog.GetOptions()? | options | FOS_FORCEFILESYSTEM)?;
        dialog.SetTitle(title)?;
        if let Some(start) = start
            && let Ok(item) = SHCreateItemFromParsingName::<_, _, IShellItem>(&HSTRING::from(start.as_path()), None)
        {
            let _ = dialog.SetFolder(&item);
        }
        dialog.Show((owner != 0).then_some(HWND(owner as _)))?;
        let items = dialog.GetResults()?;
        let mut paths = Vec::new();
        for i in 0..items.GetCount()? {
            let name = items.GetItemAt(i)?.GetDisplayName(SIGDN_FILESYSPATH)?;
            paths.push(PathBuf::from(std::ffi::OsString::from(name.to_hstring())));
            CoTaskMemFree(Some(name.0 as _));
        }
        Ok(paths)
    }
}

// MARK: Opening at login

const RUN: windows::core::PCWSTR = w!("Software\\Microsoft\\Windows\\CurrentVersion\\Run");

pub fn opens_at_login() -> bool {
    unsafe { RegGetValueW(HKEY_CURRENT_USER, RUN, w!("bb1"), RRF_RT_REG_SZ, None, None, None) == ERROR_SUCCESS }
}

pub fn open_at_login(on: bool) {
    unsafe {
        if !on {
            let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, RUN, w!("bb1"));
            return;
        }
        let Ok(exe) = std::env::current_exe() else { return };
        let line = crate::win::util::wide(&format!("\"{}\" --background", exe.display()));
        let r = RegSetKeyValueW(HKEY_CURRENT_USER, RUN, w!("bb1"), REG_SZ.0, Some(line.as_ptr() as _), (line.len() * 2) as u32);
        if r != ERROR_SUCCESS {
            logi!("app: couldn't set up opening at login: {r:?}");
        }
    }
}
