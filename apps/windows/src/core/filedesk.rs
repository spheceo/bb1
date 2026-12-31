//! Files, as the main window's page sees them (apps/ui/src/types.ts, FilesState): what's coming and going,
//! who can be sent something, and what the page asks for. Windows and Linux add their own file pickers
//! (`Desktop`).

use crate::core::directory::Directory;
use crate::core::files::{Files, Phase};
use crate::core::host::Host;
use crate::core::recipients;
use crate::core::store::{self, Settings};
use crate::logi;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

/// The system's own windows, for files. None of these wait.
pub trait Desktop {
    fn pick_files(&self, title: &str, done: Box<dyn FnOnce(Vec<PathBuf>) + Send>);
    fn pick_folder(&self, title: &str, start: &Path, done: Box<dyn FnOnce(PathBuf) + Send>);
    /// Open a folder, or the folder this is in with it selected.
    fn show(&self, path: &Path);
}

#[derive(Clone)]
pub struct Desk {
    pub files: Files,
    /// Waiting for a computer to be picked.
    held: Arc<Mutex<Vec<PathBuf>>>,
}

impl Desk {
    pub fn new(files: Files) -> Desk {
        Desk { files, held: Arc::default() }
    }

    /// These came without saying who they're for: the page asks.
    pub fn hold(&self, paths: Vec<PathBuf>) {
        *self.held.lock().unwrap() = paths;
    }

    /// More of the same (Explorer hands over a selection one by one).
    pub fn hold_more(&self, paths: Vec<PathBuf>) {
        let mut held = self.held.lock().unwrap();
        for p in paths {
            if !held.contains(&p) {
                held.push(p);
            }
        }
    }

    pub fn state(&self, dir: &Directory, host: Option<&Host>, settings: &Settings) -> Value {
        let to: Vec<Value> = recipients::all(dir, host).into_iter().map(|r| json!({ "id": r.id, "name": r.name })).collect();
        let transfers: Vec<Value> = self
            .files
            .transfers()
            .into_iter()
            .filter(|t| t.phase != Phase::Cancelled)
            .map(|t| {
                json!({
                    "id": t.id,
                    "name": t.name,
                    "peer": t.peer,
                    "incoming": t.incoming,
                    "phase": match t.phase {
                        Phase::Waiting => "waiting",
                        Phase::Moving => "moving",
                        Phase::Done => "done",
                        Phase::Failed(_) => "failed",
                        Phase::Cancelled => "cancelled",
                    },
                    "fraction": t.fraction(),
                    "status": t.status(),
                    "progress": (t.total > 0).then(|| t.progress()),
                })
            })
            .collect();
        let held = self.held.lock().unwrap();
        json!({
            "folder": store::short_path(&settings.save_folder()),
            "isDefault": settings.files_folder.is_none(),
            "to": to,
            "transfers": transfers,
            "sending": (!held.is_empty()).then(|| json!({ "label": crate::core::filestore::label(&held) })),
        })
    }

    pub fn send(&self, paths: Vec<PathBuf>, to: &str, dir: &Directory, host: Option<&Host>) {
        if paths.is_empty() {
            return;
        }
        match recipients::all(dir, host).into_iter().find(|r| r.id == to) {
            Some(r) => {
                self.files.send(paths, r);
            }
            None => {
                logi!("files: that computer isn't there any more; asking again");
                self.hold(paths);
            }
        }
    }

    /// A command from the page. false: it isn't about files. `host` and `save_in` (where files go from
    /// now on; None: the usual place) are asked again when a picker closes, on another thread.
    pub fn command(&self, c: &Value, dir: &Directory, host: impl Fn() -> Option<Host> + Send + 'static, desktop: &dyn Desktop, settings: &Settings, save_in: impl Fn(Option<String>) + Send + 'static) -> bool {
        let s = |k: &str| c.get(k).and_then(Value::as_str).unwrap_or_default().to_string();
        match c.get("cmd").and_then(Value::as_str).unwrap_or_default() {
            "pickFiles" => {
                let (me, dir, to) = (self.clone(), dir.clone(), s("to"));
                desktop.pick_files("Send files", Box::new(move |paths| me.send(paths, &to, &dir, host().as_ref())));
            }
            "sendFiles" => {
                let paths = std::mem::take(&mut *self.held.lock().unwrap());
                self.send(paths, &s("to"), dir, host().as_ref());
            }
            "forgetDropped" => self.held.lock().unwrap().clear(),
            "cancelTransfer" => self.files.cancel(&s("id")),
            "clearTransfer" => self.files.clear(&s("id")),
            "retryTransfer" => self.files.retry(&s("id")),
            "showTransfer" => {
                if let Some(p) = self.files.transfers().into_iter().find(|t| t.id == s("id")).and_then(|t| t.path) {
                    desktop.show(&p);
                }
            }
            "openFolder" => {
                let folder = settings.save_folder();
                let _ = std::fs::create_dir_all(&folder);
                desktop.show(&folder);
            }
            "chooseFolder" => {
                let folder = settings.save_folder();
                let start = if folder.is_dir() { folder } else { store::downloads_dir() };
                desktop.pick_folder("Save files from your other computers in", &start, Box::new(move |p| save_in(Some(p.to_string_lossy().into_owned()))));
            }
            "resetFolder" => save_in(None),
            _ => return false,
        }
        true
    }
}

/// "file:///home/me/a%20b.txt" → /home/me/a b.txt (what file pickers and drops give on Linux).
#[cfg(unix)]
pub fn path_of_uri(uri: &str) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    let rest = uri.trim().strip_prefix("file://")?;
    let rest = &rest.as_bytes()[rest.find('/')?..];
    let mut out = Vec::with_capacity(rest.len());
    let mut i = 0;
    while i < rest.len() {
        let hex = rest.get(i + 1..i + 3).filter(|_| rest[i] == b'%').and_then(|h| std::str::from_utf8(h).ok()).and_then(|h| u8::from_str_radix(h, 16).ok());
        out.push(hex.unwrap_or(rest[i]));
        i += if hex.is_some() { 3 } else { 1 };
    }
    Some(PathBuf::from(std::ffi::OsString::from_vec(out)))
}

#[cfg(all(test, unix))]
mod tests {
    #[test]
    fn uris() {
        let p = |s| super::path_of_uri(s).map(|p| p.display().to_string());
        assert_eq!(p("file:///home/me/a%20b%C3%A9.txt\r"), Some("/home/me/a bé.txt".into()));
        assert_eq!(p("file://localhost/tmp/100%"), Some("/tmp/100%".into()));
        assert_eq!(p("https://example.com/a"), None);
    }
}
