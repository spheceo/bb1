//! Files on this computer's disk, for core/files.rs: what's in a drop (`scan`), and the ones coming in
//! (`Incoming`).
//!
//! What comes in is written to a hidden folder inside the save folder (`.bb1-incoming/<transfer>`), and
//! only moves next to the others once all of it is there, so a half-arrived film never looks finished.
//! That folder is also what lets a transfer carry on: `at` holds the index of the item being written, and
//! `<index>.part` is as long as what arrived of it.
//!
//! Names come from another computer, so nothing here trusts them: they can't leave the transfer's folder,
//! can't overwrite anything, and links are only made at the very end and only inside it.

use crate::core::proto::FileItem;
use std::fs::File;
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const INCOMING: &str = ".bb1-incoming";
/// Left on the disk after the last byte.
const SPARE: u64 = 200_000_000;

// MARK: What to send

/// One thing to send, and where it is here.
#[derive(Clone, Debug)]
pub struct Item {
    pub item: FileItem,
    pub source: PathBuf,
}

/// "holiday.mov", "Holiday" or "3 files": what a transfer of these is called.
pub fn label(paths: &[PathBuf]) -> String {
    match paths {
        [one] => file_name(one),
        many if many.iter().all(|p| p.is_dir()) => format!("{} folders", many.len()),
        many if many.iter().any(|p| p.is_dir()) => format!("{} items", many.len()),
        many => format!("{} files", many.len()),
    }
}

fn file_name(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "Files".into())
}

/// Everything in these files and folders, in the order it's sent: folders before what's in them, links last.
pub fn scan(paths: &[PathBuf]) -> Result<Vec<Item>, String> {
    let mut items = Vec::new();
    let mut links = Vec::new();
    let mut tops: Vec<String> = Vec::new();
    for p in paths {
        let p = std::path::absolute(p).unwrap_or_else(|_| p.clone());
        // Two files of the same name from different folders.
        let name = unique(&file_name(&p), |n| tops.iter().any(|t| t.eq_ignore_ascii_case(n)));
        tops.push(name.clone());
        // What was picked is followed if it's a link; links inside a folder stay links.
        let meta = std::fs::metadata(&p).map_err(|e| cant_read(&p, &e))?;
        walk(&p, name, &meta, &mut items, &mut links)?;
    }
    items.append(&mut links);
    for (i, it) in items.iter_mut().enumerate() {
        it.item.index = i as i64;
    }
    Ok(items)
}

fn walk(p: &Path, path: String, meta: &std::fs::Metadata, items: &mut Vec<Item>, links: &mut Vec<Item>) -> Result<(), String> {
    let modified = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_millis() as i64);
    if meta.is_dir() {
        items.push(Item { item: FileItem { path: path.clone(), kind: "folder".into(), modified, ..Default::default() }, source: p.into() });
        let mut inside: Vec<_> = std::fs::read_dir(p).and_then(|d| d.collect::<Result<Vec<_>, _>>()).map_err(|e| cant_read(p, &e))?;
        inside.sort_by_key(|e| e.file_name());
        for e in inside {
            let (source, child) = (e.path(), format!("{path}/{}", e.file_name().to_string_lossy()));
            let meta = std::fs::symlink_metadata(&source).map_err(|e| cant_read(&source, &e))?;
            if meta.file_type().is_symlink() {
                if let Ok(target) = std::fs::read_link(&source) {
                    let target = target.to_string_lossy().replace(std::path::MAIN_SEPARATOR, "/");
                    links.push(Item { item: FileItem { path: child, kind: "link".into(), target: Some(target), ..Default::default() }, source });
                }
            } else if meta.is_dir() || meta.is_file() {
                walk(&source, child, &meta, items, links)?;
            }
            // Sockets, pipes and devices aren't files.
        }
    } else if meta.is_file() {
        let item = FileItem { path, kind: "file".into(), size: meta.len(), modified, executable: executable(meta).then_some(true), ..Default::default() };
        items.push(Item { item, source: p.into() });
    } else {
        return Err(format!("{} isn't a file or folder", file_name(p)));
    }
    Ok(())
}

fn cant_read(p: &Path, e: &std::io::Error) -> String {
    match e.kind() {
        std::io::ErrorKind::NotFound => format!("{} isn't there any more", file_name(p)),
        std::io::ErrorKind::PermissionDenied => format!("bb1 isn't allowed to read {}", file_name(p)),
        _ => format!("couldn't read {} ({e})", file_name(p)),
    }
}

/// Open a file to send from `offset`. It has to be the one that was scanned: carrying on halfway into
/// one that changed since would mix the two.
pub fn open_source(it: &Item, offset: u64) -> Result<File, String> {
    let mut f = File::open(&it.source).map_err(|e| cant_read(&it.source, &e))?;
    let meta = f.metadata().map_err(|e| cant_read(&it.source, &e))?;
    let modified = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_millis() as i64);
    if meta.len() != it.item.size || modified != it.item.modified {
        return Err(format!("{} changed while it was being sent", file_name(&it.source)));
    }
    if offset > 0 {
        f.seek(SeekFrom::Start(offset)).map_err(|e| cant_read(&it.source, &e))?;
    }
    Ok(f)
}

#[cfg(unix)]
fn executable(meta: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o100 != 0
}

#[cfg(not(unix))]
fn executable(_meta: &std::fs::Metadata) -> bool {
    false
}

// MARK: What comes in

/// A transfer arriving, on disk. Where it is (`index`, `offset`) is where it carries on.
pub struct Incoming {
    folder: PathBuf,
    dir: PathBuf,
    at: File,
    pub index: i64,
    pub offset: u64,
    part: Option<(File, FileItem)>,
    links_started: bool,
    /// Bytes of whole files already here.
    pub finished: u64,
}

impl Incoming {
    /// Start, or carry on with, transfer `id` into `folder`.
    pub fn open(folder: &Path, id: &str, bytes: u64) -> Result<Incoming, String> {
        // The ID names a folder: only what one of ours looks like.
        if id.is_empty() || id.len() > 64 || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
            return Err("that isn't a bb1 transfer".into());
        }
        let dir = folder.join(INCOMING).join(id);
        std::fs::create_dir_all(dir.join("items")).map_err(|e| cant_save(folder, &e))?;
        hide(&folder.join(INCOMING));
        let read = |name: &str| std::fs::read_to_string(dir.join(name)).ok();
        let (index, finished) = read("at")
            .and_then(|t| {
                let mut n = t.split_whitespace().map(|x| x.parse::<u64>().ok());
                Some((n.next()?? as i64, n.next()??))
            })
            .unwrap_or((0, 0));
        let offset = std::fs::metadata(dir.join(format!("{index}.part"))).map(|m| m.len()).unwrap_or(0);
        if let Some(free) = free_space(folder) {
            let needed = bytes.saturating_sub(finished + offset);
            if needed.saturating_add(SPARE) > free {
                return Err(format!("there isn't enough room: it needs {}, and {} is free", size(needed), size(free)));
            }
        }
        let at = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(dir.join("at")).map_err(|e| cant_save(folder, &e))?;
        Ok(Incoming { folder: folder.into(), dir, at, index, offset, part: None, links_started: false, finished })
    }

    fn part_path(&self) -> PathBuf {
        self.dir.join(format!("{}.part", self.index))
    }

    /// The next file, folder or link. A file's contents follow through `write`.
    pub fn begin(&mut self, item: FileItem) -> Result<(), String> {
        if item.index != self.index || self.part.is_some() {
            return Err("the files came in the wrong order".into());
        }
        let path = self.dir.join("items").join(safe_path(&item.path)?);
        match item.kind.as_str() {
            "folder" => {
                self.no_links_yet()?;
                std::fs::create_dir_all(&path).map_err(|e| cant_save(&self.folder, &e))?;
                self.next(0)
            }
            "file" => {
                self.no_links_yet()?;
                if self.offset > item.size {
                    return Err("it changed since the last try".into());
                }
                let mut f = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(self.part_path()).map_err(|e| cant_save(&self.folder, &e))?;
                f.set_len(self.offset).and_then(|_| f.seek(SeekFrom::End(0))).map_err(|e| cant_save(&self.folder, &e))?;
                self.part = Some((f, item));
                self.finish_if_whole()
            }
            "link" => {
                // From here on nothing is written any more, so a link can't lead a file elsewhere.
                self.links_started = true;
                self.link(&item, &path)?;
                self.next(0)
            }
            _ => self.next(0), // something newer: leave it out
        }
    }

    fn no_links_yet(&self) -> Result<(), String> {
        if self.links_started { Err("the files came in the wrong order".into()) } else { Ok(()) }
    }

    pub fn write(&mut self, index: u32, offset: u64, data: &[u8]) -> Result<(), String> {
        let folder = &self.folder;
        let Some((f, item)) = self.part.as_mut() else { return Err("the files came in the wrong order".into()) };
        if index as i64 != self.index || offset != self.offset || offset + data.len() as u64 > item.size {
            return Err("the files came in the wrong order".into());
        }
        f.write_all(data).map_err(|e| cant_save(folder, &e))?;
        self.offset += data.len() as u64;
        self.finish_if_whole()
    }

    fn finish_if_whole(&mut self) -> Result<(), String> {
        if self.part.as_ref().is_none_or(|(_, item)| self.offset < item.size) {
            return Ok(());
        }
        let (f, item) = self.part.take().unwrap();
        if let Some(ms) = item.modified.filter(|ms| *ms > 0) {
            let _ = f.set_modified(UNIX_EPOCH + Duration::from_millis(ms as u64));
        }
        if item.executable == Some(true) {
            make_executable(&f);
        }
        drop(f);
        let wanted = self.dir.join("items").join(safe_path(&item.path)?);
        let parent = wanted.parent().unwrap_or(&self.dir);
        std::fs::create_dir_all(parent).map_err(|e| cant_save(&self.folder, &e))?;
        let to = free_name(&wanted);
        std::fs::rename(self.part_path(), &to).map_err(|e| cant_save(&self.folder, &e))?;
        self.next(item.size)
    }

    fn next(&mut self, size: u64) -> Result<(), String> {
        self.index += 1;
        self.offset = 0;
        self.finished += size;
        // Fixed width, so a shorter number never leaves a digit of a longer one behind.
        let line = format!("{:<20} {:<20}\n", self.index, self.finished);
        self.at.seek(SeekFrom::Start(0)).and_then(|_| self.at.write_all(line.as_bytes())).map_err(|e| cant_save(&self.folder, &e))
    }

    /// A link that points at something inside the same folder. Others are left out: they'd point at
    /// nothing here, or at something they shouldn't.
    fn link(&self, item: &FileItem, path: &Path) -> Result<(), String> {
        let items = self.dir.join("items");
        let Some(target) = item.target.as_deref().filter(|t| !t.is_empty() && !t.starts_with('/')) else { return Ok(()) };
        // How deep the link is below the transfer's own top folder, and how far the target climbs.
        let mut depth = item.path.split('/').filter(|s| !s.is_empty()).count() as i64 - 2;
        for part in target.split('/') {
            match part {
                "" | "." => {}
                ".." => depth -= 1,
                _ => depth += 1,
            }
            if depth < 0 {
                return Ok(());
            }
        }
        let parent = path.parent().unwrap_or(&items);
        let mut p = parent;
        while p != items {
            if std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink()) {
                return Ok(()); // a link inside a link: its real depth isn't the one counted above
            }
            let Some(up) = p.parent() else { return Ok(()) };
            p = up;
        }
        #[cfg(unix)]
        {
            let _ = std::fs::create_dir_all(parent);
            let _ = std::os::unix::fs::symlink(target, path);
        }
        Ok(())
    }

    /// Everything's here: move it out of the hidden folder. Returns where it is: the file or folder
    /// itself, or the save folder when there are several.
    pub fn finish(self) -> Result<PathBuf, String> {
        if self.part.is_some() {
            return Err("some of it is missing".into());
        }
        let mut saved = Vec::new();
        let mut inside: Vec<_> = std::fs::read_dir(self.dir.join("items")).and_then(|d| d.collect::<Result<Vec<_>, _>>()).map_err(|e| cant_save(&self.folder, &e))?;
        inside.sort_by_key(|e| e.file_name());
        for e in inside {
            let to = free_name(&self.folder.join(e.file_name()));
            std::fs::rename(e.path(), &to).map_err(|e| cant_save(&self.folder, &e))?;
            saved.push(to);
        }
        let folder = self.folder.clone();
        self.discard();
        Ok(if saved.len() == 1 { saved.remove(0) } else { folder })
    }

    /// Throw away what arrived.
    pub fn discard(self) {
        let Incoming { dir, at, part, .. } = self;
        drop((at, part)); // Windows doesn't delete open files
        let _ = std::fs::remove_dir_all(&dir);
        if let Some(all) = dir.parent() {
            let _ = std::fs::remove_dir(all); // only if it's empty
        }
    }
}

/// Transfers that never finished and nobody came back for.
pub fn clean_up(folder: &Path) {
    let all = folder.join(INCOMING);
    for e in std::fs::read_dir(&all).into_iter().flatten().flatten() {
        let old = std::fs::metadata(e.path().join("at")).or_else(|_| e.metadata()).and_then(|m| m.modified());
        if old.is_ok_and(|t| SystemTime::now().duration_since(t).is_ok_and(|d| d > Duration::from_secs(3 * 86_400))) {
            let _ = std::fs::remove_dir_all(e.path());
        }
    }
    let _ = std::fs::remove_dir(all);
}

/// A name from the other computer as a path that stays inside its folder, and that this system allows.
fn safe_path(path: &str) -> Result<PathBuf, String> {
    let mut out = PathBuf::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => return Err("a file's name leads outside its folder".into()),
            p => out.push(safe_name(p, cfg!(windows))),
        }
    }
    if out.as_os_str().is_empty() { Err("a file has no name".into()) } else { Ok(out) }
}

fn safe_name(name: &str, windows: bool) -> String {
    let mut n: String = name
        .chars()
        .map(|c| if c == '/' || c == '\0' || (windows && (c < ' ' || r#"<>:"\|?*"#.contains(c))) { '_' } else { c })
        .collect();
    if windows {
        n = n.trim_end_matches(['.', ' ']).to_string();
        let stem = n.split('.').next().unwrap_or("").trim_end().to_uppercase();
        let port = |p: &str| stem.strip_prefix(p).is_some_and(|d| d.chars().count() == 1 && "0123456789¹²³".contains(d));
        if n.is_empty() || matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$") || port("COM") || port("LPT") {
            n.insert(0, '_');
        }
    }
    if n == INCOMING { format!("_{n}") } else { n }
}

/// "a.jpg", or "a (2).jpg" when that's taken.
fn unique(name: &str, taken: impl Fn(&str) -> bool) -> String {
    if !taken(name) {
        return name.into();
    }
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => name.split_at(i),
        _ => (name, ""),
    };
    (2..).map(|n| format!("{stem} ({n}){ext}")).find(|n| !taken(n)).unwrap()
}

fn free_name(path: &Path) -> PathBuf {
    let there = |p: &Path| std::fs::symlink_metadata(p).is_ok();
    path.with_file_name(unique(&file_name(path), |n| there(&path.with_file_name(n))))
}

fn cant_save(folder: &Path, e: &std::io::Error) -> String {
    match e.kind() {
        std::io::ErrorKind::StorageFull | std::io::ErrorKind::QuotaExceeded => "the disk is full".into(),
        std::io::ErrorKind::PermissionDenied | std::io::ErrorKind::ReadOnlyFilesystem => format!("bb1 isn't allowed to save in {}", crate::core::store::short_path(folder)),
        std::io::ErrorKind::FileTooLarge => "that disk can't hold a file this big".into(),
        _ => format!("couldn't save it ({e})"),
    }
}

/// "4.2 GB"
pub fn size(bytes: u64) -> String {
    let b = bytes as f64;
    match bytes {
        0..=999 => format!("{bytes} bytes"),
        1_000..=999_999 => format!("{:.0} KB", b / 1e3),
        1_000_000..=99_999_999 => format!("{:.1} MB", b / 1e6),
        100_000_000..=999_999_999 => format!("{:.0} MB", b / 1e6),
        _ => format!("{:.1} GB", b / 1e9),
    }
}

#[cfg(unix)]
fn free_space(folder: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt;
    let path = std::ffi::CString::new(folder.as_os_str().as_bytes()).ok()?;
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    (unsafe { libc::statvfs(path.as_ptr(), &mut s) } == 0).then(|| s.f_bavail as u64 * s.f_frsize as u64)
}

#[cfg(windows)]
fn free_space(folder: &Path) -> Option<u64> {
    let mut free = 0u64;
    let path = windows::core::HSTRING::from(folder.as_os_str());
    unsafe { windows::Win32::Storage::FileSystem::GetDiskFreeSpaceExW(&path, Some(&mut free), None, None) }.ok()?;
    Some(free)
}

#[cfg(windows)]
fn hide(folder: &Path) {
    use windows::Win32::Storage::FileSystem::{FILE_ATTRIBUTE_HIDDEN, SetFileAttributesW};
    let _ = unsafe { SetFileAttributesW(&windows::core::HSTRING::from(folder.as_os_str()), FILE_ATTRIBUTE_HIDDEN) };
}

#[cfg(not(windows))]
fn hide(_folder: &Path) {} // the dot does it

#[cfg(unix)]
fn make_executable(f: &File) {
    use std::os::unix::fs::PermissionsExt;
    if let Ok(m) = f.metadata() {
        let _ = f.set_permissions(std::fs::Permissions::from_mode(m.permissions().mode() | 0o111));
    }
}

#[cfg(not(unix))]
fn make_executable(_f: &File) {}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("bb1-filestore-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn file(index: i64, path: &str, size: u64) -> FileItem {
        FileItem { index, path: path.into(), kind: "file".into(), size, ..Default::default() }
    }

    #[test]
    fn names_cant_leave_the_folder() {
        assert!(safe_path("../../.ssh/authorized_keys").is_err());
        assert!(safe_path("a/../../b").is_err());
        assert!(safe_path("//").is_err());
        assert_eq!(safe_path("/etc/passwd").unwrap(), PathBuf::from("etc/passwd"));
        assert_eq!(safe_name(r"..\..\evil.exe", true), ".._.._evil.exe");
        assert_eq!(safe_name("C:evil", true), "C_evil");
        assert_eq!(safe_name("nul.txt", true), "_nul.txt");
        assert_eq!(safe_name("com1", true), "_com1");
        assert_eq!(safe_name("community.txt", true), "community.txt");
        assert_eq!(safe_name("what? .", true), "what_");
        assert_eq!(safe_name("...", true), "_");
        assert_eq!(safe_name("what?", false), "what?");
    }

    #[test]
    fn nothing_is_overwritten() {
        let d = temp("unique");
        std::fs::write(d.join("a.jpg"), "old").unwrap();
        for _ in 0..2 {
            let mut i = Incoming::open(&d, "t1", 3).unwrap();
            i.begin(file(0, "a.jpg", 3)).unwrap();
            i.write(0, 0, b"new").unwrap();
            i.finish().unwrap();
        }
        assert_eq!(std::fs::read(d.join("a.jpg")).unwrap(), b"old");
        assert_eq!(std::fs::read(d.join("a (2).jpg")).unwrap(), b"new");
        assert_eq!(std::fs::read(d.join("a (3).jpg")).unwrap(), b"new");
        assert!(!d.join(INCOMING).exists());
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn carries_on_from_the_disk() {
        let d = temp("resume");
        let mut i = Incoming::open(&d, "t2", 10).unwrap();
        i.begin(file(0, "one", 4)).unwrap();
        i.write(0, 0, b"1111").unwrap();
        i.begin(file(1, "two", 6)).unwrap();
        i.write(1, 0, b"22").unwrap();
        drop(i);
        assert!(!d.join("one").exists()); // not before it's all there
        let mut i = Incoming::open(&d, "t2", 10).unwrap();
        assert_eq!((i.index, i.offset, i.finished), (1, 2, 4));
        i.begin(file(1, "two", 6)).unwrap();
        assert!(i.write(1, 0, b"22").is_err());
        i.write(1, 2, b"3333").unwrap();
        assert_eq!(i.finish().unwrap(), d);
        assert_eq!(std::fs::read(d.join("two")).unwrap(), b"223333");
        let _ = std::fs::remove_dir_all(d);
    }

    #[cfg(unix)]
    #[test]
    fn links_stay_inside() {
        let d = temp("links");
        let link = |index, path: &str, target: &str| FileItem { index, path: path.into(), kind: "link".into(), target: Some(target.into()), ..Default::default() };
        let mut i = Incoming::open(&d, "t3", 0).unwrap();
        i.begin(FileItem { index: 0, path: "app/deep".into(), kind: "folder".into(), ..Default::default() }).unwrap();
        i.begin(link(1, "app/deep/up", "..")).unwrap();
        i.begin(link(2, "app/current", "deep")).unwrap();
        i.begin(link(3, "app/out", "../..")).unwrap();
        i.begin(link(4, "app/abs", "/etc")).unwrap();
        i.begin(link(5, "top", "..")).unwrap();
        i.begin(link(6, "app/deep/up/sneaky", "../x")).unwrap();
        assert!(i.begin(file(7, "app/current/late", 0)).is_err());
        i.finish().unwrap();
        let made = |p: &str| std::fs::symlink_metadata(d.join(p)).is_ok();
        assert!(made("app/deep/up") && made("app/current"));
        assert!(!made("app/out") && !made("app/abs") && !made("top") && !made("app/sneaky"));
        let _ = std::fs::remove_dir_all(d);
    }

    #[test]
    fn sizes_for_people() {
        assert_eq!(size(12), "12 bytes");
        assert_eq!(size(4_200_000_000), "4.2 GB");
        assert_eq!(label(&["/x/holiday.mov".into()]), "holiday.mov");
    }
}
