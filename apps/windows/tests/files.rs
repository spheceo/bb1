//! Sends files between two copies of the engine on this computer, over real connections, and through a
//! line that breaks.

use base64::Engine;
use bb1::core::client::Auth;
use bb1::core::files::{FileEvents, Files, FilesConfig, Phase, Recipient, Route, Transfer};
use bb1::core::store;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

const SECRET: [u8; 32] = [7; 32];

struct Quiet;
impl FileEvents for Quiet {
    fn changed(&self) {}
}

/// One folder for the whole run: bb1's own files, with this computer paired to itself.
fn root() -> &'static Path {
    static ROOT: OnceLock<PathBuf> = OnceLock::new();
    ROOT.get_or_init(|| {
        let root = std::env::temp_dir().join(format!("bb1-files-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("support")).unwrap();
        // Before any other thread reads them (every test starts here).
        unsafe {
            std::env::set_var("BB1_SUPPORT_DIR", root.join("support"));
            std::env::set_var("BB1_FILES_PORT", "0");
        }
        let (id, secret) = (store::device_id(), base64::engine::general_purpose::STANDARD.encode(SECRET));
        std::fs::write(root.join("support/paired-devices.json"), format!(r#"[{{"id":"{id}","name":"Me","secret":"{secret}","via":"code"}}]"#)).unwrap();
        root
    })
}

struct Side {
    files: Files,
    folder: PathBuf,
    port: u16,
}

fn side(test: &str) -> Side {
    let folder = root().join(test).join("saved");
    std::fs::create_dir_all(&folder).unwrap();
    let cfg = FilesConfig { name: test.into(), device_id: store::device_id(), folder: folder.clone(), receive: true, allow_tailscale: false };
    let files = Files::new(cfg, Arc::new(Quiet));
    let port = files.listen().unwrap();
    Side { files, folder, port }
}

fn to(port: u16, secret: &[u8]) -> Recipient {
    let secret = secret.to_vec();
    Recipient {
        id: store::device_id(),
        name: "Studio".into(),
        routes: Arc::new(move || vec![Route { address: format!("127.0.0.1:{port}"), auth: Auth::Device(secret.clone()) }]),
        invite: None,
    }
}

fn source(test: &str, name: &str, size: usize) -> PathBuf {
    let p = root().join(test).join("source").join(name);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    let mut x = size as u64 | 1;
    let bytes: Vec<u8> = (0..size)
        .map(|_| {
            x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (x >> 33) as u8
        })
        .collect();
    std::fs::write(&p, bytes).unwrap();
    p
}

fn find(f: &Files, id: &str) -> Option<Transfer> {
    f.transfers().into_iter().find(|t| t.id == id)
}

fn wait(f: &Files, id: &str) -> Transfer {
    let start = Instant::now();
    loop {
        if let Some(t) = find(f, id).filter(|t| t.over()) {
            return t;
        }
        assert!(start.elapsed() < Duration::from_secs(60), "still going: {:?}", f.transfers());
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn nothing_left(folder: &Path) {
    let start = Instant::now();
    while folder.join(".bb1-incoming").exists() {
        assert!(start.elapsed() < Duration::from_secs(5), "half a transfer stayed behind");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn a_file_a_folder_and_an_empty_one() {
    let a = side("mixed");
    let film = source("mixed", "film.mov", 40_000_000);
    let empty = source("mixed", "empty.txt", 0);
    source("mixed", "Trip/one.jpg", 300_001);
    source("mixed", "Trip/more/two.jpg", 17);
    let trip = film.parent().unwrap().join("Trip");
    std::fs::create_dir_all(trip.join("nothing in here")).unwrap();
    let id = a.files.send(vec![film.clone(), trip.clone(), empty], to(a.port, &SECRET));
    let t = wait(&a.files, &id);
    assert_eq!(t.phase, Phase::Done, "{t:?}");
    assert_eq!((t.done, t.name.as_str()), (40_300_018, "3 items"));
    assert!(std::fs::read(&film).unwrap() == std::fs::read(a.folder.join("film.mov")).unwrap());
    assert!(std::fs::read(trip.join("more/two.jpg")).unwrap() == std::fs::read(a.folder.join("Trip/more/two.jpg")).unwrap());
    assert!(a.folder.join("Trip/nothing in here").is_dir());
    assert_eq!(std::fs::metadata(a.folder.join("empty.txt")).unwrap().len(), 0);
    let times = [&film, &a.folder.join("film.mov")].map(|p| std::fs::metadata(p).unwrap().modified().unwrap());
    assert!(times[0].duration_since(times[1]).unwrap_or_default() < Duration::from_millis(2));
    nothing_left(&a.folder);

    // The same again doesn't replace the first.
    let id = a.files.send(vec![film.clone()], to(a.port, &SECRET));
    assert_eq!(wait(&a.files, &id).phase, Phase::Done);
    assert_eq!(std::fs::read_dir(&a.folder).unwrap().count(), 4);
    a.files.stop();
}

/// Passes connections on, and breaks each of the first `breaks` after `after` bytes.
fn bad_line(to: u16, breaks: u32, after: u64) -> (u16, Arc<AtomicU32>) {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    let count = Arc::new(AtomicU32::new(0));
    let seen = count.clone();
    std::thread::spawn(move || {
        for a in l.incoming().flatten() {
            let n = seen.fetch_add(1, SeqCst);
            let b = TcpStream::connect(("127.0.0.1", to)).unwrap();
            let left = Arc::new(AtomicU64::new(if n < breaks { after } else { u64::MAX / 2 }));
            for (mut from, mut into) in [(a.try_clone().unwrap(), b.try_clone().unwrap()), (b, a)] {
                let left = left.clone();
                std::thread::spawn(move || {
                    let mut buf = [0; 16384];
                    while let Ok(n) = from.read(&mut buf) {
                        let had = left.load(SeqCst);
                        if n == 0 || had < n as u64 || into.write_all(&buf[..n]).is_err() {
                            break;
                        }
                        left.fetch_sub(n as u64, SeqCst);
                    }
                    let _ = from.shutdown(Shutdown::Both);
                    let _ = into.shutdown(Shutdown::Both);
                });
            }
        }
    });
    (port, count)
}

#[test]
fn carries_on_when_the_line_breaks() {
    let a = side("breaks");
    let film = source("breaks", "film.mov", 30_000_000);
    let (port, connections) = bad_line(a.port, 4, 7_000_000);
    let id = a.files.send(vec![film.clone()], to(port, &SECRET));
    let t = wait(&a.files, &id);
    assert_eq!(t.phase, Phase::Done, "{t:?}");
    assert!(std::fs::read(&film).unwrap() == std::fs::read(a.folder.join("film.mov")).unwrap());
    // Starting over each time would never get past 7 MB, let alone finish on the fifth.
    assert_eq!(connections.load(SeqCst), 5);
    nothing_left(&a.folder);
    a.files.stop();
}

#[test]
fn cancelling_either_side_leaves_nothing() {
    let a = side("cancel");
    let film = source("cancel", "film.mov", 60_000_000);
    // Gentle, so it's still going when it's cancelled.
    a.files.set_streaming(true);
    let id = a.files.send(vec![film.clone()], to(a.port, &SECRET));
    let start = Instant::now();
    while find(&a.files, &id).is_none_or(|t| t.done == 0) {
        assert!(start.elapsed() < Duration::from_secs(10));
        std::thread::sleep(Duration::from_millis(5));
    }
    a.files.cancel(&id);
    for t in a.files.transfers() {
        let t = wait(&a.files, &t.id);
        assert_eq!(t.phase, Phase::Cancelled, "{t:?}");
    }
    nothing_left(&a.folder);
    assert!(!a.folder.join("film.mov").exists());
    a.files.stop();
}

#[test]
fn turned_away() {
    let a = side("refused");
    let note = source("refused", "note.txt", 100);
    let id = a.files.send(vec![note.clone()], to(a.port, &[1; 32]));
    assert!(matches!(wait(&a.files, &id).phase, Phase::Failed(_)), "a wrong secret got in");
    let mut cfg = a.files.config();
    cfg.receive = false;
    a.files.configure(cfg);
    let id = a.files.send(vec![note], to(a.port, &SECRET));
    let t = wait(&a.files, &id);
    assert!(t.status().contains("isn't taking files"), "{t:?}");
    // Nobody there at all.
    let nobody = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let id = a.files.send(vec![source("refused", "b.txt", 1)], to(nobody, &SECRET));
    assert_eq!(wait(&a.files, &id).status(), "Couldn't reach Studio. Is bb1 open there?");
    assert_eq!(std::fs::read_dir(&a.folder).unwrap().count(), 0);
    a.files.stop();
}

/// The computer being watched can't connect to the one watching: it asks it to come and get them.
#[test]
fn fetched_by_the_one_watching() {
    let host = side("fetch-host");
    let viewer = side("fetch-viewer");
    store::KnownHost::remember(store::KnownHost {
        host_id: store::device_id(),
        name: "Studio".into(),
        secret: SECRET.to_vec(),
        tailscale_ip: None,
        address: Some(format!("127.0.0.1:{}", host.port)),
        lan_address: None,
    });
    let film = source("fetch-host", "film.mov", 5_000_000);
    let invited = Arc::new(Mutex::new(0));
    let (watching, count, port) = (viewer.files.clone(), invited.clone(), host.port);
    let id = host.files.send(vec![film.clone()], Recipient {
        id: store::device_id(),
        name: "Viewer".into(),
        routes: Arc::new(Vec::new),
        invite: Some(Arc::new(move |offer| {
            *count.lock().unwrap() += 1;
            watching.fetch(offer.clone(), &format!("127.0.0.1:{port}"));
            true
        })),
    });
    let t = wait(&host.files, &id);
    assert_eq!(t.phase, Phase::Done, "{t:?}");
    assert_eq!(*invited.lock().unwrap(), 1);
    let t = wait(&viewer.files, &id);
    assert_eq!((t.phase.clone(), t.peer.as_str()), (Phase::Done, "Studio"), "{t:?}");
    assert!(std::fs::read(&film).unwrap() == std::fs::read(viewer.folder.join("film.mov")).unwrap());
    host.files.stop();
    viewer.files.stop();
}
