//! One bb1 window at a time, and a way to ask it things: `bb1` again brings it forward, and `bb1 send`
//! (from the terminal, or the file manager's right-click menu) hands it files. One JSON object there and
//! one back, over a socket only this user can open.

use crate::core::directory::Directory;
use crate::core::files::{FileEvents, Files, FilesConfig, Phase};
use crate::core::store::{self, Settings};
use crate::core::{filestore, recipients};
use crate::logi;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

fn path() -> PathBuf {
    match std::env::var_os("XDG_RUNTIME_DIR") {
        Some(d) if std::env::var_os("BB1_SUPPORT_DIR").is_none() => PathBuf::from(d).join("bb1.sock"),
        _ => store::support_dir().join("bb1.sock"),
    }
}

/// Asks the bb1 that's running. None: there isn't one.
pub fn ask(v: &Value) -> Option<Value> {
    let mut s = UnixStream::connect(path()).ok()?;
    let _ = s.set_read_timeout(Some(Duration::from_secs(5)));
    writeln!(s, "{v}").ok()?;
    let mut line = String::new();
    BufReader::new(s).read_line(&mut line).ok()?;
    serde_json::from_str(&line).ok()
}

/// This is the one others ask.
pub fn serve(answer: impl Fn(Value) -> Value + Send + 'static) {
    let path = path();
    let _ = std::fs::remove_file(&path); // from one that's gone (`ask` got no answer)
    let listener = match UnixListener::bind(&path) {
        Ok(l) => l,
        Err(e) => return logi!("ipc: {e}"),
    };
    let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    std::thread::spawn(move || {
        for mut s in listener.incoming().flatten() {
            let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
            let mut line = String::new();
            let Ok(r) = s.try_clone() else { continue };
            if BufReader::new(r).read_line(&mut line).is_ok()
                && let Ok(v) = serde_json::from_str(&line)
            {
                let _ = writeln!(s, "{}", answer(v));
            }
        }
    });
}

pub fn stop_serving() {
    let _ = std::fs::remove_file(path());
}

/// `bb1 send FILES… [--to NAME]`. Some(files): no bb1 is running, so this one opens and asks who to.
pub fn send(args: &[String]) -> Option<Vec<PathBuf>> {
    let file = |a: &str| crate::core::filedesk::path_of_uri(a).unwrap_or_else(|| std::path::absolute(a).unwrap_or_else(|_| a.into()));
    let mut to = None;
    let mut paths = Vec::new();
    let mut args = args.iter();
    while let Some(a) = args.next() {
        match a.as_str() {
            "--to" => to = args.next().cloned(),
            "--list" => list(),
            // Everything after it is a file, even one called "--to".
            "--" => paths.extend(args.by_ref().map(|a| file(a))),
            a => paths.push(file(a)),
        }
    }
    if paths.is_empty() {
        fail("Which files? bb1 send FILES… [--to COMPUTER]   (bb1 send --list: your computers)");
    }
    if let Some(p) = paths.iter().find(|p| !p.exists()) {
        fail(&format!("{} isn't there.", p.display()));
    }
    let asked: Vec<String> = paths.iter().map(|p| p.to_string_lossy().into_owned()).collect();
    match (ask(&json!({ "send": asked, "to": to })), to) {
        (Some(answer), _) => match answer.get("error").and_then(Value::as_str) {
            Some(e) => fail(e),
            None => std::process::exit(0),
        },
        (None, Some(to)) => send_here(paths, &to),
        (None, None) => Some(paths),
    }
}

fn fail(why: &str) -> ! {
    eprintln!("{why}");
    std::process::exit(1);
}

struct Quiet;
impl FileEvents for Quiet {
    fn changed(&self) {}
}

/// Looks around for `wait`, or until `enough`.
fn look(wait: Duration, enough: impl Fn(&[recipients::Found]) -> bool) -> Directory {
    let dir = Directory::start(|| {});
    dir.set_active(false);
    let start = Instant::now();
    while start.elapsed() < wait && !enough(&dir.file_peers()) {
        std::thread::sleep(Duration::from_millis(200));
    }
    dir
}

fn list() -> ! {
    let dir = look(Duration::from_secs(5), |_| false);
    let all = recipients::all(&dir, None);
    if all.is_empty() {
        fail("No other computer has bb1 open.");
    }
    for r in all {
        println!("{}", r.name);
    }
    std::process::exit(0);
}

/// Without a window: from a script, or over SSH.
fn send_here(paths: Vec<PathBuf>, to: &str) -> ! {
    let named = |id: &str, name: &str| id == to || name.eq_ignore_ascii_case(to);
    let dir = look(Duration::from_secs(8), |all| all.iter().any(|f| named(&f.id, &f.shown_name())));
    let Some(r) = recipients::all(&dir, None).into_iter().find(|r| named(&r.id, &r.name)) else {
        fail(&format!("{to} isn't there. Is bb1 open on it? (bb1 send --list: your computers)"));
    };
    let files = Files::new(FilesConfig::from_settings(&Settings::load()), Arc::new(Quiet));
    let what = filestore::label(&paths);
    let id = files.send(paths, r);
    loop {
        std::thread::sleep(Duration::from_millis(200));
        let Some(t) = files.transfers().into_iter().find(|t| t.id == id) else { std::process::exit(1) };
        match &t.phase {
            Phase::Done => {
                println!("\r\x1b[K{what}: {}", t.status());
                std::process::exit(0);
            }
            Phase::Failed(_) | Phase::Cancelled => {
                eprint!("\r\x1b[K");
                fail(&format!("{what}: {}", t.status()));
            }
            _ => {
                eprint!("\r\x1b[K{what}: {}", if t.total > 0 { t.progress() } else { t.status() });
                let _ = std::io::stderr().flush();
            }
        }
    }
}
