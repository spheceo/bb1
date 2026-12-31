//! `bb1` on Linux:
//!   bb1                         the main window: your computers, connect, share this computer
//!   bb1 --background            the same without showing the window (at login: it's in the bar)
//!   bb1 send FILES… [--to NAME]  send files to another computer; without a name, the window asks
//!   bb1 send --list             the computers they can go to
//!   bb1 --host [--synthetic]    share this computer without a window (pairing codes in the terminal
//!                               and as notifications); --synthetic: a test picture, no portal
//!   bb1 --stream ADDRESS [--label NAME]   the stream window (the main window starts it)

use crate::core::host::HostEvents;
use crate::core::store::{self, Settings};
use crate::logi;
use std::sync::Arc;

pub fn main() {
    let args: Vec<String> = std::env::args().collect();
    let arg = |name: &str| args.iter().position(|a| a == name).and_then(|i| args.get(i + 1)).cloned();
    let has = |name: &str| args.iter().any(|a| a == name);
    if has("--version") {
        println!("bb1 {}", crate::core::updater::this_version());
        return;
    }
    let mut waiting = Vec::new();
    if args.get(1).is_some_and(|a| a == "send") {
        crate::core::log::setup(store::log_dir(), "client");
        match crate::linux::ipc::send(&args[2..]) {
            Some(paths) => waiting = paths,
            None => return,
        }
        crate::linux::ui::run(false, waiting);
    } else if has("--host") {
        crate::core::log::setup(store::log_dir(), "host");
        logi!("bb1 {} (Linux) sharing from the terminal", crate::core::updater::this_version());
        host_headless(has("--synthetic"));
    } else if let Some(address) = arg("--stream") {
        crate::core::log::setup(store::log_dir(), "client");
        let label = arg("--label").unwrap_or_default();
        crate::linux::stream::run(&address, &label);
    } else {
        crate::core::log::setup(store::log_dir(), "client");
        logi!("bb1 {} (Linux)", crate::core::updater::this_version());
        crate::linux::ui::run(has("--background"), waiting);
    }
}

/// Shows a desktop notification (best effort).
pub fn notify(title: &str, body: &str) {
    let _ = std::process::Command::new("notify-send")
        .args(["--app-name=bb1", "--urgency=critical", "--expire-time=60000", title, body])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn();
}

/// Files came in (or didn't), or couldn't be sent. A click on it opens `show`.
pub fn notify_files(t: &crate::core::files::Transfer) {
    let title = if t.incoming { format!("{} from {}", t.name, t.peer) } else { t.name.clone() };
    let (body, show) = (t.status(), t.path.clone().filter(|_| t.incoming && t.phase == crate::core::files::Phase::Done));
    std::thread::spawn(move || {
        let mut c = std::process::Command::new("notify-send");
        c.args(["--app-name=bb1", "--expire-time=10000"]);
        if show.is_some() {
            c.arg("--action=default=Show"); // waits for the click, and says "default"
        }
        let clicked = c.args(["--", &title, &body]).stdin(std::process::Stdio::null()).output().is_ok_and(|o| o.stdout.starts_with(b"default"));
        if let Some(p) = show.filter(|_| clicked) {
            crate::linux::ui::show_in_files(&p);
        }
    });
}

/// Files for `bb1 --host`, which has no window.
struct TerminalFiles;

impl crate::core::files::FileEvents for TerminalFiles {
    fn changed(&self) {}
    fn milestone(&self, t: &crate::core::files::Transfer) {
        println!("  {}: {}", t.name, t.status());
        if t.over() {
            notify_files(t);
        }
    }
}

struct TerminalEvents;

impl HostEvents for TerminalEvents {
    fn pairing_code(&self, device: &str, code: &str) {
        println!("\n  {device} wants to connect. Type this code on it:  {code}\n");
        notify(&format!("{device} wants to connect"), &format!("Type this code on it: {code}"));
    }
    fn pairing_finished(&self, paired: bool) {
        println!("{}", if paired { "  Paired." } else { "  Pairing ended." });
    }
    fn viewers_changed(&self, names: &[String]) {
        if names.is_empty() {
            println!("  Nobody watching.");
        } else {
            println!("  Watching: {}", names.join(", "));
        }
    }
}

fn host_headless(synthetic: bool) {
    let settings = Settings::load();
    use crate::core::files::{Files, FilesConfig};
    let files = Files::new(FilesConfig::from_settings(&settings), Arc::new(TerminalFiles));
    if let Err(e) = files.listen() {
        logi!("files: {e}"); // bb1's window has it, say; they still come in on the usual port
    }
    match crate::linux::sharing::Sharing::start(Arc::new(TerminalEvents), &settings, synthetic, Some(files)) {
        Ok(_sharing) => {
            println!("Sharing {} — connect from bb1 on your other computers. Ctrl+C stops.", store::device_name());
            loop {
                std::thread::park();
            }
        }
        Err(e) => {
            eprintln!("Couldn't share this computer: {e}");
            std::process::exit(1);
        }
    }
}
