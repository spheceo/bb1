//! Files between computers, any size, both ways (docs/decisions/0007-file-transfer.md).
//!
//! Every transfer has a connection of its own (purpose "files"), so a stream's messages never wait
//! behind one. A bb1 that's running takes them on port 47803 whether or not it's shared; one that is
//! shared also takes them on its usual port. After sign-in the sender offers, the receiver says where to
//! start, and everything follows in order; when the connection breaks the sender comes back with the same
//! ID and carries on at the exact byte.
//!
//! A host can't always connect to the computer watching it (a firewall there), so it asks for it over the
//! stream instead (FileWaiting) and that computer comes and gets the files.
//!
//! While a stream is running on either side, a transfer only takes what the line has to spare: it watches
//! how long its data is on the way and slows down as soon as that grows.

use crate::core::client::{Auth, End, Target, connect_tcp, handshake_with, read_frame, with_port, write_frame};
use crate::core::crypto::StreamSealer;
use crate::core::filestore::{self, Incoming};
use crate::core::host::{Authed, paired_secret, plain_ip, sign_in, tailscale_secret};
use crate::core::proto::*;
use crate::core::store::{self, KnownHost};
use crate::core::{FILES_BONJOUR_TYPE, FILES_PORT, tailscale};
use crate::logi;
use std::collections::{HashMap, VecDeque};
use std::io::Read;
use std::net::{IpAddr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// Binary frames, told apart from messages (JSON, which starts with "{") by their first byte.
/// Contents: 0x01, item index (u32), offset in that item (u64), bytes.
const CHUNK: u8 = 0x01;
const CHUNK_HEADER: usize = 13;
/// How much arrived on this connection (u64), and whether a stream is running there (u8).
const ACK: u8 = 0x02;

const CHUNK_SIZE: usize = 256 * 1024;
/// While a stream is running: small pieces, so none of them holds up a frame.
const GENTLE_CHUNK: usize = 32 * 1024;
/// On the way at most. Enough for a gigabit line halfway across the world.
const WINDOW: u64 = 32 * 1024 * 1024;
const GENTLE_WINDOW: u64 = 64 * 1024;
/// How much longer than usual data may take before a gentle transfer slows down.
const GENTLE_DELAY: Duration = Duration::from_millis(15);
/// Nothing heard for this long: the connection's gone.
const SILENCE: Duration = Duration::from_secs(60);
/// Keep trying to reach the other computer for this long after the last byte.
const GIVE_UP: Duration = Duration::from_secs(3600);

#[derive(Clone, Debug, PartialEq)]
pub enum Phase {
    /// Getting ready, or the other computer isn't answering right now.
    Waiting,
    Moving,
    Done,
    Failed(String),
    Cancelled,
}

/// One transfer, for the app to show.
#[derive(Clone, Debug)]
pub struct Transfer {
    pub id: String,
    /// "holiday.mov", or "3 files"
    pub name: String,
    pub peer: String,
    pub incoming: bool,
    pub phase: Phase,
    pub done: u64,
    pub total: u64,
    /// Bytes a second, lately.
    pub rate: f64,
    /// Where it was saved (coming in, once done), or what was sent.
    pub path: Option<PathBuf>,
}

impl Transfer {
    pub fn over(&self) -> bool {
        !matches!(self.phase, Phase::Waiting | Phase::Moving)
    }

    pub fn fraction(&self) -> f64 {
        if self.phase == Phase::Done { 1.0 } else if self.total == 0 { 0.0 } else { (self.done as f64 / self.total as f64).min(1.0) }
    }

    /// "Sending to Kenobi", "Saved in Downloads/bb1"
    pub fn status(&self) -> String {
        let peer = &self.peer;
        match (&self.phase, self.incoming) {
            (Phase::Waiting, _) if self.done > 0 => format!("Waiting for {peer}"),
            (Phase::Waiting | Phase::Moving, false) => format!("Sending to {peer}"),
            (Phase::Waiting | Phase::Moving, true) => format!("Coming from {peer}"),
            (Phase::Done, false) => format!("Sent to {peer}"),
            (Phase::Done, true) => {
                let folder = self.path.as_deref().and_then(|p| if p.is_dir() { Some(p) } else { p.parent() });
                format!("Saved in {}", folder.map(store::short_path).unwrap_or_default())
            }
            (Phase::Failed(why), _) => {
                let mut why = why.clone();
                if !why.starts_with("bb1")
                    && let Some(first) = why.get_mut(0..1)
                {
                    first.make_ascii_uppercase();
                }
                why
            }
            (Phase::Cancelled, _) => "Cancelled".into(),
        }
    }

    /// "1.2 of 4.2 GB, 2 min left"
    pub fn progress(&self) -> String {
        let (done, total) = (filestore::size(self.done), filestore::size(self.total));
        // "1.8 of 4.2 GB": the unit once, when it's the same.
        let done = done.split_once(' ').filter(|(_, unit)| total.ends_with(&format!(" {unit}"))).map(|(n, _)| n.to_string()).unwrap_or(done);
        let mut s = format!("{done} of {total}");
        if self.phase == Phase::Moving && self.rate > 1000.0 {
            let left = (self.total.saturating_sub(self.done)) as f64 / self.rate;
            s += &match left as u64 {
                0..=4 => String::new(),
                l @ 5..=59 => format!(", {l} s left"),
                l @ 60..=3599 => format!(", {} min left", l.div_ceil(60)),
                l => format!(", {:.1} h left", l as f64 / 3600.0),
            };
        }
        s
    }
}

/// A way to reach a computer: "192.168.3.10:47803" and how to sign in there.
#[derive(Clone, Debug)]
pub struct Route {
    pub address: String,
    pub auth: Auth,
}

/// Who to send to.
#[derive(Clone)]
pub struct Recipient {
    /// Its device ID, when it's known.
    pub id: String,
    pub name: String,
    /// How to reach it, best first. Asked again for every try: it may have moved to another network.
    pub routes: Arc<dyn Fn() -> Vec<Route> + Send + Sync>,
    /// It's watching this computer: tell it there's something for it. False: it isn't any more.
    pub invite: Option<Arc<dyn Fn(&FileOffer) -> bool + Send + Sync>>,
}

/// Called from the transfers' threads; keep them quick.
pub trait FileEvents: Send + Sync + 'static {
    /// Something to show changed (at most ten times a second).
    fn changed(&self);
    /// A transfer began (`!t.over()`) or ended.
    fn milestone(&self, _t: &Transfer) {}
}

#[derive(Clone)]
pub struct FilesConfig {
    pub name: String,
    pub device_id: String,
    pub folder: PathBuf,
    /// Take files from the other computers.
    pub receive: bool,
    /// Computers on this Tailscale account may send without having connected before.
    pub allow_tailscale: bool,
}

impl FilesConfig {
    pub fn from_settings(s: &store::Settings) -> FilesConfig {
        FilesConfig { name: store::device_name(), device_id: store::device_id(), folder: s.save_folder(), receive: s.receive_files, allow_tailscale: s.allow_tailscale }
    }
}

struct Outgoing {
    paths: Vec<PathBuf>,
    to: Recipient,
    /// A connection the other computer opened for this (FileFetch), for the thread that sends it.
    fetched: Mutex<Option<Link>>,
    knock: Condvar,
}

struct Job {
    view: Mutex<Transfer>,
    /// What was moved when, for the speed.
    pace: Mutex<VecDeque<(Instant, u64)>>,
    cancelled: AtomicBool,
    /// To break off a connection that's in the middle of something.
    tcp: Mutex<Option<TcpStream>>,
    outgoing: Option<Outgoing>,
    /// Coming in: which computer it's from, and which of its connections is the latest.
    from: String,
    turn: AtomicU64,
    /// Coming in: one connection at a time writes to the disk.
    disk: Mutex<()>,
}

struct Shared {
    cfg: Mutex<FilesConfig>,
    events: Arc<dyn FileEvents>,
    jobs: Mutex<Vec<Arc<Job>>>,
    streaming: AtomicBool,
    told: Mutex<Instant>,
    stopped: AtomicBool,
    port: Mutex<Option<u16>>,
    bonjour: Mutex<Option<mdns_sd::ServiceDaemon>>,
}

/// This computer's files, coming and going.
#[derive(Clone)]
pub struct Files {
    shared: Arc<Shared>,
}

/// A signed-in connection for one transfer.
struct Link {
    stream: TcpStream,
    sealer: StreamSealer,
    opener: StreamSealer,
    peer_name: String,
    peer_id: String,
}

enum Frame {
    Msg(Msg),
    Chunk(u32, u64, Vec<u8>),
    Ack(u64, bool),
    Other,
}

impl Link {
    fn write(&mut self, plain: &[u8]) -> Result<(), String> {
        let sealed = self.sealer.seal(plain);
        write_frame(&mut self.stream, &sealed).map_err(|e| format!("the connection broke ({e})"))
    }

    fn send(&mut self, m: &Msg) -> Result<(), String> {
        self.write(&m.encode())
    }

    fn read(&mut self) -> Result<Frame, String> {
        read_one(&mut self.stream, &mut self.opener)
    }
}

fn read_one(stream: &mut TcpStream, opener: &mut StreamSealer) -> Result<Frame, String> {
    let body = read_frame(stream)?;
    let Some(plain) = opener.open(&body) else {
        // Turned away: that answer isn't sealed.
        return match Msg::decode(&body) {
            Some(Msg::AuthFailed(why)) => Ok(Frame::Msg(Msg::AuthFailed(why))),
            _ => Err("a message failed authentication".into()),
        };
    };
    let u64_at = |i: usize| u64::from_le_bytes(plain[i..i + 8].try_into().unwrap());
    Ok(match plain.first() {
        Some(&CHUNK) if plain.len() > CHUNK_HEADER => {
            let (index, offset) = (u32::from_le_bytes(plain[1..5].try_into().unwrap()), u64_at(5));
            Frame::Chunk(index, offset, plain)
        }
        Some(&ACK) if plain.len() >= 10 => Frame::Ack(u64_at(1), plain[9] != 0),
        _ => Msg::decode(&plain).map(Frame::Msg).unwrap_or(Frame::Other),
    })
}

/// How one connection's worth of a transfer ended.
enum Over {
    Done(Option<PathBuf>),
    Cancelled,
    /// Trying again won't help.
    Failed(String),
    /// The connection broke: try again.
    Lost(String),
}

fn new_id() -> String {
    crate::core::random_bytes::<16>().iter().map(|b| format!("{b:02x}")).collect()
}

impl Files {
    pub fn new(cfg: FilesConfig, events: Arc<dyn FileEvents>) -> Files {
        let folder = cfg.folder.clone();
        std::thread::spawn(move || filestore::clean_up(&folder));
        Files {
            shared: Arc::new(Shared {
                cfg: Mutex::new(cfg),
                events,
                jobs: Mutex::default(),
                streaming: AtomicBool::new(false),
                told: Mutex::new(Instant::now()),
                stopped: AtomicBool::new(false),
                port: Mutex::new(None),
                bonjour: Mutex::new(None),
            }),
        }
    }

    /// Take files on `FILES_PORT` (BB1_FILES_PORT overrides it), and say so on the home network.
    pub fn listen(&self) -> Result<u16, String> {
        let port = std::env::var("BB1_FILES_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(FILES_PORT);
        let listener = TcpListener::bind(("0.0.0.0", port)).map_err(|e| format!("can't take files on port {port} ({e})"))?;
        let port = listener.local_addr().map(|a| a.port()).unwrap_or(port);
        *self.shared.port.lock().unwrap() = Some(port);
        let me = self.clone();
        std::thread::Builder::new()
            .name("bb1 files".into())
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    if me.shared.stopped.load(Relaxed) {
                        return;
                    }
                    let me = me.clone();
                    std::thread::spawn(move || me.accept(stream));
                }
            })
            .map_err(|e| e.to_string())?;
        self.advertise();
        logi!("files: taking files on port {port}");
        Ok(port)
    }

    fn advertise(&self) {
        let Some(port) = *self.shared.port.lock().unwrap() else { return };
        let cfg = self.config();
        let mut bonjour = self.shared.bonjour.lock().unwrap();
        if !cfg.receive {
            if let Some(d) = bonjour.take() {
                let _ = d.shutdown();
            }
            return;
        }
        if bonjour.is_some() {
            return;
        }
        let host: String = cfg.name.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
        let txt = HashMap::from([("id".to_string(), cfg.device_id.clone())]);
        *bonjour = mdns_sd::ServiceDaemon::new().ok().filter(|d| {
            mdns_sd::ServiceInfo::new(FILES_BONJOUR_TYPE, &cfg.name, &format!("{host}.local."), "", port, txt)
                .and_then(|i| d.register(i.enable_addr_auto()))
                .is_ok()
        });
    }

    /// Before quitting: let go of the network name and break off what's running.
    pub fn stop(&self) {
        self.shared.stopped.store(true, Relaxed);
        if let Some(d) = self.shared.bonjour.lock().unwrap().take() {
            let _ = d.shutdown();
        }
        for j in self.shared.jobs.lock().unwrap().iter() {
            if let Some(tcp) = j.tcp.lock().unwrap().as_ref() {
                let _ = tcp.shutdown(Shutdown::Both);
            }
        }
    }

    pub fn configure(&self, cfg: FilesConfig) {
        *self.shared.cfg.lock().unwrap() = cfg;
        self.advertise();
    }

    pub fn config(&self) -> FilesConfig {
        self.shared.cfg.lock().unwrap().clone()
    }

    /// A stream is running here (either way): transfers keep out of its way.
    pub fn set_streaming(&self, on: bool) {
        self.shared.streaming.store(on, Relaxed);
    }

    /// Newest first.
    pub fn transfers(&self) -> Vec<Transfer> {
        self.shared.jobs.lock().unwrap().iter().rev().map(|j| j.view.lock().unwrap().clone()).collect()
    }

    pub fn busy(&self) -> bool {
        self.shared.jobs.lock().unwrap().iter().any(|j| !j.view.lock().unwrap().over())
    }

    fn job(&self, id: &str) -> Option<Arc<Job>> {
        self.shared.jobs.lock().unwrap().iter().find(|j| j.view.lock().unwrap().id == id).cloned()
    }

    pub fn cancel(&self, id: &str) {
        let Some(job) = self.job(id) else { return };
        if job.view.lock().unwrap().over() {
            return;
        }
        job.cancelled.store(true, Relaxed);
        let tcp = job.tcp.lock().unwrap().take();
        self.end(&job, Phase::Cancelled, None);
        // The transfer's own thread tells the other side. This is for one that's stuck.
        let me = self.clone();
        std::thread::spawn(move || {
            if let Some(o) = &job.outgoing {
                o.knock.notify_all();
                std::thread::sleep(Duration::from_secs(10));
                if let Some(tcp) = tcp {
                    let _ = tcp.shutdown(Shutdown::Both);
                }
            } else {
                std::thread::sleep(Duration::from_millis(500));
                if let Some(tcp) = tcp {
                    let _ = tcp.shutdown(Shutdown::Read);
                }
                // With no connection right now, nobody else throws away what arrived.
                let _disk = job.disk.lock().unwrap();
                me.throw_away(&job);
            }
        });
    }

    /// Take a finished one off the list.
    pub fn clear(&self, id: &str) {
        self.shared.jobs.lock().unwrap().retain(|j| {
            let v = j.view.lock().unwrap();
            v.id != id || !v.over()
        });
        self.shared.events.changed();
    }

    /// Send one that failed again.
    pub fn retry(&self, id: &str) {
        let Some(job) = self.job(id) else { return };
        let Some(o) = &job.outgoing else { return };
        if matches!(job.view.lock().unwrap().phase, Phase::Failed(_)) {
            let (paths, to) = (o.paths.clone(), o.to.clone());
            self.clear(id);
            self.send(paths, to);
        }
    }

    // MARK: Showing how it's going

    fn tell(&self, now: bool) {
        let mut told = self.shared.told.lock().unwrap();
        if now || told.elapsed() >= Duration::from_millis(100) {
            *told = Instant::now();
            drop(told);
            self.shared.events.changed();
        }
    }

    fn moved(&self, job: &Job, done: u64) {
        let now = Instant::now();
        let mut pace = job.pace.lock().unwrap();
        pace.push_back((now, done));
        while pace.len() > 2 && pace.front().is_some_and(|(t, _)| now - *t > Duration::from_secs(3)) {
            pace.pop_front();
        }
        let (t, d) = pace[0];
        let secs = (now - t).as_secs_f64();
        let mut v = job.view.lock().unwrap();
        if v.over() {
            return;
        }
        v.done = done;
        if secs > 0.2 {
            v.rate = done.saturating_sub(d) as f64 / secs;
        }
        let fresh = v.phase == Phase::Waiting;
        v.phase = Phase::Moving;
        drop(v);
        drop(pace);
        self.tell(fresh);
    }

    fn waiting(&self, job: &Job) {
        job.pace.lock().unwrap().clear();
        let mut v = job.view.lock().unwrap();
        if v.over() {
            return;
        }
        v.phase = Phase::Waiting;
        v.rate = 0.0;
        drop(v);
        self.tell(true);
    }

    fn end(&self, job: &Job, phase: Phase, path: Option<PathBuf>) {
        let mut v = job.view.lock().unwrap();
        if v.over() {
            return;
        }
        if phase == Phase::Done {
            v.done = v.total;
        }
        v.phase = phase;
        v.rate = 0.0;
        if path.is_some() {
            v.path = path;
        }
        let t = v.clone();
        drop(v);
        logi!("files: {} {} {}: {:?}", t.name, if t.incoming { "from" } else { "to" }, t.peer, t.phase);
        *job.tcp.lock().unwrap() = None;
        // Finished ones stay on the list, but not forever.
        {
            let mut jobs = self.shared.jobs.lock().unwrap();
            let over = jobs.iter().filter(|j| j.view.lock().unwrap().over()).count();
            let mut extra = over.saturating_sub(20);
            jobs.retain(|j| {
                let drop = extra > 0 && j.view.lock().unwrap().over();
                extra -= drop as usize;
                !drop
            });
        }
        self.tell(true);
        self.shared.events.milestone(&t);
    }

    // MARK: Sending

    /// Send these files and folders. Returns the transfer's ID.
    pub fn send(&self, paths: Vec<PathBuf>, to: Recipient) -> String {
        let id = new_id();
        let job = Arc::new(Job {
            view: Mutex::new(Transfer {
                id: id.clone(),
                name: filestore::label(&paths),
                peer: to.name.clone(),
                incoming: false,
                phase: Phase::Waiting,
                done: 0,
                total: 0,
                rate: 0.0,
                path: paths.first().cloned(),
            }),
            pace: Mutex::default(),
            cancelled: AtomicBool::new(false),
            tcp: Mutex::new(None),
            outgoing: Some(Outgoing { paths, to, fetched: Mutex::new(None), knock: Condvar::new() }),
            from: String::new(),
            turn: AtomicU64::new(0),
            disk: Mutex::new(()),
        });
        self.shared.jobs.lock().unwrap().push(job.clone());
        self.tell(true);
        let t = job.view.lock().unwrap().clone();
        self.shared.events.milestone(&t);
        let me = self.clone();
        std::thread::Builder::new().name("bb1 send".into()).spawn(move || me.run(&job)).unwrap();
        id
    }

    fn run(&self, job: &Job) {
        let out = job.outgoing.as_ref().unwrap();
        let items = match filestore::scan(&out.paths) {
            Ok(i) => i,
            Err(why) => return self.end(job, Phase::Failed(why), None),
        };
        let offer = {
            let mut v = job.view.lock().unwrap();
            v.total = items.iter().map(|i| i.item.size).sum();
            FileOffer { id: v.id.clone(), name: v.name.clone(), files: items.iter().filter(|i| i.item.kind == "file").count() as i64, bytes: v.total }
        };
        logi!("files: sending {} ({} files, {}) to {}", offer.name, offer.files, filestore::size(offer.bytes), out.to.name);
        let mut wait = Duration::from_millis(500);
        let mut tries = 0;
        let mut last_byte = Instant::now();
        let mut best = 0;
        loop {
            let over = match self.reach(job, &offer) {
                Ok(link) => self.push(job, link, &offer, &items),
                Err(over) => over,
            };
            if job.cancelled.load(Relaxed) {
                return self.end(job, Phase::Cancelled, None);
            }
            let why = match over {
                Over::Done(_) => return self.end(job, Phase::Done, None),
                Over::Cancelled => return self.end(job, Phase::Cancelled, None),
                Over::Failed(why) => return self.end(job, Phase::Failed(why), None),
                Over::Lost(why) => why,
            };
            if self.shared.stopped.load(Relaxed) {
                return;
            }
            let done = job.view.lock().unwrap().done;
            if done > best {
                (best, last_byte, tries, wait) = (done, Instant::now(), 0, Duration::from_millis(500));
            }
            tries += 1;
            // Never got anywhere: say so soon. Halfway through: it's worth waiting for.
            if (best == 0 && tries >= 3) || last_byte.elapsed() > GIVE_UP {
                let why = if why.starts_with("couldn't reach") { why } else { format!("the connection to {} keeps breaking", out.to.name) };
                return self.end(job, Phase::Failed(why), None);
            }
            logi!("files: {} to {}: {why}; trying again", offer.name, out.to.name);
            self.waiting(job);
            let slept = Instant::now();
            while slept.elapsed() < wait && !job.cancelled.load(Relaxed) {
                std::thread::sleep(Duration::from_millis(100));
            }
            wait = (wait * 2).min(Duration::from_secs(10));
        }
    }

    /// A connection to the other computer: one it opens, if it's watching this one, else one to it.
    fn reach(&self, job: &Job, offer: &FileOffer) -> Result<Link, Over> {
        let out = job.outgoing.as_ref().unwrap();
        let mut refused = None;
        if let Some(invite) = &out.to.invite {
            let mut fetched = out.fetched.lock().unwrap();
            *fetched = None;
            if invite(offer) {
                let until = Instant::now() + Duration::from_secs(8);
                while fetched.is_none() && Instant::now() < until && !job.cancelled.load(Relaxed) {
                    fetched = out.knock.wait_timeout(fetched, Duration::from_millis(300)).unwrap().0;
                }
                if let Some(link) = fetched.take() {
                    return Ok(link);
                }
            }
        }
        for r in (out.to.routes)() {
            if job.cancelled.load(Relaxed) {
                return Err(Over::Cancelled);
            }
            match dial(&r, &out.to.name) {
                Ok(link) => {
                    // The address may be another computer's by now.
                    if !out.to.id.is_empty() && !link.peer_id.is_empty() && link.peer_id != out.to.id {
                        logi!("files: {} is {} now, not {}", r.address, link.peer_name, out.to.name);
                        continue;
                    }
                    return Ok(link);
                }
                Err(End::Rejected(why)) => {
                    logi!("files: {} ({}): {why}", r.address, r.auth.mode());
                    refused = Some(why);
                }
                Err(End::Closed(why) | End::Ended(why)) => logi!("files: {} ({}): {why}", r.address, r.auth.mode()),
            }
        }
        Err(match refused {
            Some(why) => Over::Failed(why),
            None => Over::Lost(format!("couldn't reach {}. Is bb1 open there?", out.to.name)),
        })
    }

    /// Sends everything the receiver doesn't have yet over this connection.
    fn push(&self, job: &Job, mut link: Link, offer: &FileOffer, items: &[filestore::Item]) -> Over {
        let _ = link.stream.set_read_timeout(Some(SILENCE));
        *job.tcp.lock().unwrap() = link.stream.try_clone().ok();
        if let Err(e) = link.send(&Msg::FileOffer(v(offer.clone()))) {
            return Over::Lost(e);
        }
        let (start, offset) = loop {
            match link.read() {
                Ok(Frame::Msg(Msg::FileReady { index, offset })) => break (index.max(0) as usize, offset),
                Ok(Frame::Msg(m)) => {
                    if let Some(over) = ending(m) {
                        return over;
                    }
                }
                Ok(_) => {}
                Err(e) => return Over::Lost(e),
            }
        };
        if start > items.len() {
            return Over::Failed("the other computer lost track of it".into());
        }
        let before: u64 = items[..start].iter().map(|i| i.item.size).sum::<u64>() + offset;
        self.moved(job, before);

        let flow = Arc::new((Mutex::new(Flow::default()), Condvar::new()));
        let Link { mut stream, mut sealer, mut opener, .. } = link;
        // Answers come in on their own thread, so sending never waits for them.
        let reader = {
            let Ok(mut stream) = stream.try_clone() else { return Over::Lost("the connection broke".into()) };
            let flow = flow.clone();
            std::thread::spawn(move || loop {
                let frame = read_one(&mut stream, &mut opener);
                let mut f = flow.0.lock().unwrap();
                match frame {
                    Ok(Frame::Ack(n, gentle)) => f.ack(n, gentle),
                    Ok(Frame::Msg(m)) => f.over = ending(m),
                    Ok(_) => {}
                    // Quiet is fine while there's nothing on its way.
                    Err(e) => f.over = Some(Over::Lost(e)),
                }
                let over = f.over.is_some();
                f.deaf = over;
                drop(f);
                flow.1.notify_all();
                if over {
                    return;
                }
            })
        };
        let mut write = |plain: &[u8]| {
            let sealed = sealer.seal(plain);
            write_frame(&mut stream, &sealed).map_err(|e| Over::Lost(format!("the connection broke ({e})")))
        };
        let mut buf = vec![0u8; CHUNK_HEADER + CHUNK_SIZE];
        let mut sent = 0u64;
        let mut push_all = || -> Result<(), Over> {
            for (i, it) in items.iter().enumerate().skip(start) {
                write(&Msg::FileItem(v(it.item.clone())).encode())?;
                if it.item.kind != "file" {
                    continue;
                }
                let mut at = if i == start { offset.min(it.item.size) } else { 0 };
                if at == it.item.size {
                    continue;
                }
                let mut file = filestore::open_source(it, at).map_err(Over::Failed)?;
                while at < it.item.size {
                    // Wait until there's room on the way.
                    let mut f = flow.0.lock().unwrap();
                    loop {
                        if job.cancelled.load(Relaxed) {
                            return Err(Over::Cancelled);
                        }
                        if let Some(over) = f.over.take() {
                            return Err(over);
                        }
                        f.gentle_here = self.shared.streaming.load(Relaxed);
                        if sent - f.acked < f.window() {
                            break;
                        }
                        f = flow.1.wait_timeout(f, Duration::from_millis(200)).unwrap().0;
                    }
                    self.moved(job, before + f.acked);
                    let most = if f.gentle() { GENTLE_CHUNK } else { CHUNK_SIZE };
                    drop(f);
                    let want = (it.item.size - at).min(most as u64) as usize;
                    buf[0] = CHUNK;
                    buf[1..5].copy_from_slice(&(i as u32).to_le_bytes());
                    buf[5..13].copy_from_slice(&at.to_le_bytes());
                    file.read_exact(&mut buf[CHUNK_HEADER..CHUNK_HEADER + want])
                        .map_err(|e| Over::Failed(format!("couldn't read {} ({e})", it.item.path)))?;
                    at += want as u64;
                    sent += want as u64;
                    flow.0.lock().unwrap().on_way.push_back((sent, Instant::now()));
                    write(&buf[..CHUNK_HEADER + want])?;
                }
            }
            write(&Msg::FileEnd {}.encode())
        };
        let over = match push_all() {
            Ok(()) => {
                // All sent: the receiver says when it's saved.
                let mut f = flow.0.lock().unwrap();
                loop {
                    if let Some(over) = f.over.take() {
                        break over;
                    }
                    if job.cancelled.load(Relaxed) {
                        break Over::Cancelled;
                    }
                    self.moved(job, before + f.acked);
                    f = flow.1.wait_timeout(f, Duration::from_millis(200)).unwrap().0;
                }
            }
            // A write that failed often means the other side said why just before hanging up.
            Err(Over::Lost(why)) => {
                let f = flow.0.lock().unwrap();
                let mut f = flow.1.wait_timeout_while(f, Duration::from_secs(1), |f| f.over.is_none()).unwrap().0;
                f.over.take().unwrap_or(Over::Lost(why))
            }
            Err(over) => over,
        };
        if let Over::Cancelled | Over::Failed(_) = &over {
            let why = if let Over::Failed(why) = &over { why.clone() } else { "cancelled".into() };
            let _ = write(&Msg::FileCancel(v(why)).encode());
            // It hangs up once it has read that; hanging up first could lose it.
            let _ = stream.shutdown(Shutdown::Write);
            let f = flow.0.lock().unwrap();
            let _ = flow.1.wait_timeout_while(f, Duration::from_secs(8), |f| !f.deaf);
        }
        let _ = stream.shutdown(Shutdown::Both);
        let _ = reader.join();
        over
    }

    // MARK: Taking them

    /// May this computer send files here, or come and get some? Its secret, or why not.
    pub fn authorize(&self, hello: &ClientHello, remote: Option<IpAddr>) -> Result<Vec<u8>, String> {
        let id = hello.device_id.as_deref().unwrap_or_default();
        let me = store::device_name();
        match hello.mode.as_deref().unwrap_or_default() {
            // One that connects here.
            "device" => paired_secret(id).ok_or(format!("{me} doesn't know {} yet: connect to it with bb1 once", hello.name)),
            // One this computer connects to.
            "host" => KnownHost::load().into_iter().find(|k| k.host_id == id && !k.secret.is_empty()).map(|k| k.secret)
                .ok_or(format!("{me} doesn't know {} yet: connect to it with bb1 once", hello.name)),
            "tailscale" if self.config().allow_tailscale => tailscale_secret(&hello.name, remote),
            "tailscale" => Err(format!("Tailscale sign-in is turned off on {me}")),
            _ => Err(format!("{me} doesn't know {} yet: connect to it with bb1 once", hello.name)),
        }
    }

    fn accept(&self, mut stream: TcpStream) {
        let _ = stream.set_nodelay(true);
        let cfg = self.config();
        let authed = sign_in(&mut stream, &cfg.name, &cfg.device_id, &mut |_, hello, remote| {
            if hello.purpose.as_deref() == Some("files") { self.authorize(hello, remote) } else { Err("this port is only for files".into()) }
        });
        match authed {
            Ok(a) => self.connected(stream, a),
            Err(e) if e.contains("closed the connection") => {} // only checking whether bb1 is here
            Err(e) => logi!("files: turned away {}: {e}", stream.peer_addr().map(|a| plain_ip(a.ip()).to_string()).unwrap_or_default()),
        }
    }

    /// A signed-in "files" connection from another computer.
    pub(crate) fn connected(&self, stream: TcpStream, authed: Authed) {
        let mut link = Link {
            sealer: StreamSealer::new(&authed.keys.host_to_client),
            opener: StreamSealer::new(&authed.keys.client_to_host),
            stream,
            peer_name: authed.hello.name.clone(),
            peer_id: authed.hello.device_id.clone().unwrap_or_default(),
        };
        // The name this computer gave it, when it did.
        if let Some(k) = KnownHost::load().into_iter().find(|k| k.host_id == link.peer_id) {
            link.peer_name = k.name;
        }
        let _ = link.stream.set_read_timeout(Some(SILENCE));
        match link.read() {
            Ok(Frame::Msg(Msg::FileOffer(o))) => {
                if self.config().receive {
                    self.receive(link, o.v);
                } else {
                    refuse(&mut link, &format!("{} isn't taking files (bb1's Settings there)", self.config().name));
                }
            }
            Ok(Frame::Msg(Msg::FileFetch { id })) => {
                let job = self.job(&id);
                let out = job.as_ref().and_then(|j| j.outgoing.as_ref()).filter(|o| o.to.invite.is_some() && o.to.id == link.peer_id);
                match out {
                    Some(out) => {
                        *out.fetched.lock().unwrap() = Some(link);
                        out.knock.notify_all();
                    }
                    None => refuse(&mut link, "there's nothing waiting any more"),
                }
            }
            _ => {}
        }
    }

    /// The computer this one is watching has files for it: connect to it and get them.
    pub fn fetch(&self, offer: FileOffer, address: &str) {
        let (me, address) = (self.clone(), address.to_string());
        std::thread::spawn(move || {
            if !me.config().receive {
                logi!("files: not getting {}: receiving is turned off", offer.name);
                return;
            }
            let target = Target::new(&address, "");
            if matches!(target.auth, Auth::Code) {
                return;
            }
            let name = KnownHost::find(&target.address, "").map(|k| k.name).unwrap_or(target.label.clone());
            match dial(&Route { address: target.address, auth: target.auth }, &name) {
                Ok(mut link) => {
                    link.peer_name = name;
                    let asked = link.send(&Msg::FileFetch { id: offer.id.clone() }).is_ok();
                    let _ = link.stream.set_read_timeout(Some(SILENCE));
                    if let (true, Ok(Frame::Msg(Msg::FileOffer(o)))) = (asked, link.read())
                        && o.v.id == offer.id
                    {
                        me.receive(link, o.v);
                    }
                }
                Err(End::Rejected(e) | End::Closed(e) | End::Ended(e)) => logi!("files: couldn't get {} from {name}: {e}", offer.name),
            }
        });
    }

    fn receive(&self, mut link: Link, offer: FileOffer) {
        let known = self.job(&offer.id).filter(|j| j.outgoing.is_none());
        if known.as_ref().is_some_and(|j| j.from != link.peer_id) {
            return refuse(&mut link, "that isn't its transfer");
        }
        // It's over here, but the sender didn't hear how it went.
        match known.as_ref().map(|j| j.view.lock().unwrap().phase.clone()) {
            None | Some(Phase::Waiting | Phase::Moving) => {}
            Some(Phase::Done) => {
                let _ = link.send(&Msg::FileResult { ok: true, message: String::new() });
                return hang_up(link);
            }
            Some(Phase::Cancelled) => {
                let _ = link.send(&Msg::FileCancel(v("cancelled".into())));
                return hang_up(link);
            }
            Some(Phase::Failed(why)) => return refuse(&mut link, &why),
        }
        let fresh = known.is_none();
        let job = known.unwrap_or_else(|| {
            let job = Arc::new(Job {
                view: Mutex::new(Transfer {
                    id: offer.id.clone(),
                    name: offer.name.clone(),
                    peer: link.peer_name.clone(),
                    incoming: true,
                    phase: Phase::Waiting,
                    done: 0,
                    total: offer.bytes,
                    rate: 0.0,
                    path: None,
                }),
                pace: Mutex::default(),
                cancelled: AtomicBool::new(false),
                tcp: Mutex::new(None),
                outgoing: None,
                from: link.peer_id.clone(),
                turn: AtomicU64::new(0),
                disk: Mutex::new(()),
            });
            self.shared.jobs.lock().unwrap().push(job.clone());
            job
        });
        // It came back before the old connection was seen to be gone: that one stops now.
        let turn = job.turn.fetch_add(1, Relaxed) + 1;
        if let Some(old) = job.tcp.lock().unwrap().take() {
            let _ = old.shutdown(Shutdown::Both);
        }
        let disk = job.disk.lock().unwrap();
        if job.turn.load(Relaxed) != turn || job.view.lock().unwrap().over() {
            return;
        }
        *job.tcp.lock().unwrap() = link.stream.try_clone().ok();
        if fresh {
            logi!("files: {} ({} files, {}) coming from {}", offer.name, offer.files, filestore::size(offer.bytes), link.peer_name);
            let t = job.view.lock().unwrap().clone();
            self.tell(true);
            self.shared.events.milestone(&t);
        }
        let over = self.pull(&job, &mut link, &offer);
        match over {
            Over::Done(path) => {
                self.end(&job, Phase::Done, path);
                let _ = link.send(&Msg::FileResult { ok: true, message: String::new() });
                hang_up(link);
            }
            Over::Cancelled => {
                self.end(&job, Phase::Cancelled, None);
                let _ = link.send(&Msg::FileCancel(v("cancelled".into())));
                hang_up(link);
            }
            Over::Failed(why) => {
                let _ = link.send(&Msg::FileResult { ok: false, message: why.clone() });
                self.end(&job, Phase::Failed(why), None);
                hang_up(link);
            }
            Over::Lost(why) => {
                logi!("files: {} from {}: {why}; it can carry on", offer.name, link.peer_name);
                self.waiting(&job);
                drop(disk);
                // Nobody comes back for it: give the space back.
                let (me, job) = (self.clone(), job.clone());
                std::thread::spawn(move || {
                    std::thread::sleep(GIVE_UP);
                    let _disk = job.disk.lock().unwrap();
                    if job.turn.load(Relaxed) == turn && !job.view.lock().unwrap().over() {
                        me.throw_away(&job);
                        let peer = job.view.lock().unwrap().peer.clone();
                        me.end(&job, Phase::Failed(format!("{peer} went away before all of it arrived")), None);
                    }
                });
            }
        }
    }

    /// What arrived of a transfer that won't be finished.
    fn throw_away(&self, job: &Job) {
        let id = job.view.lock().unwrap().id.clone();
        if let Ok(i) = Incoming::open(&self.config().folder, &id, 0) {
            i.discard();
        }
    }

    fn pull(&self, job: &Job, link: &mut Link, offer: &FileOffer) -> Over {
        let mut store = match Incoming::open(&self.config().folder, &offer.id, offer.bytes) {
            Ok(s) => s,
            Err(why) => return Over::Failed(why),
        };
        let mut done = store.finished + store.offset;
        if let Err(e) = link.send(&Msg::FileReady { index: store.index, offset: store.offset }) {
            return Over::Lost(e);
        }
        if done > 0 {
            self.moved(job, done);
        }
        let mut arrived = 0u64;
        loop {
            if job.cancelled.load(Relaxed) {
                store.discard();
                return Over::Cancelled;
            }
            let frame = match link.read() {
                Ok(f) => f,
                Err(_) if job.cancelled.load(Relaxed) => {
                    store.discard();
                    return Over::Cancelled;
                }
                Err(e) => return Over::Lost(e),
            };
            let saved = match frame {
                Frame::Chunk(index, offset, plain) => {
                    let data = &plain[CHUNK_HEADER..];
                    let r = store.write(index, offset, data);
                    if r.is_ok() {
                        arrived += data.len() as u64;
                        done += data.len() as u64;
                        self.moved(job, done);
                        let mut ack = [ACK; 10];
                        ack[1..9].copy_from_slice(&arrived.to_le_bytes());
                        ack[9] = self.shared.streaming.load(Relaxed) as u8;
                        if let Err(e) = link.write(&ack) {
                            return Over::Lost(e);
                        }
                    }
                    r
                }
                Frame::Msg(Msg::FileItem(i)) => store.begin(i.v),
                Frame::Msg(Msg::FileEnd {}) => {
                    if done != offer.bytes {
                        store.discard();
                        return Over::Failed("some of it is missing".into());
                    }
                    return match store.finish() {
                        Ok(path) => Over::Done(Some(path)),
                        Err(why) => Over::Failed(why),
                    };
                }
                Frame::Msg(m) => match ending(m) {
                    Some(over) => {
                        store.discard();
                        return over;
                    }
                    None => Ok(()),
                },
                _ => Ok(()),
            };
            if let Err(why) = saved {
                store.discard();
                return Over::Failed(why);
            }
        }
    }
}

/// Our last word is sent: let the other side hang up. Closing first, with its data still coming in,
/// could lose that word.
fn hang_up(mut link: Link) {
    let _ = link.stream.shutdown(Shutdown::Write);
    let _ = link.stream.set_read_timeout(Some(Duration::from_secs(5)));
    let until = Instant::now() + Duration::from_secs(8);
    while Instant::now() < until && matches!(link.stream.read(&mut [0; 65536]), Ok(n) if n > 0) {}
}

fn refuse(link: &mut Link, why: &str) {
    logi!("files: refused {}: {why}", link.peer_name);
    let _ = link.send(&Msg::FileResult { ok: false, message: why.into() });
    std::thread::sleep(Duration::from_millis(200));
}

/// A message that ends a transfer.
fn ending(m: Msg) -> Option<Over> {
    match m {
        Msg::FileResult { ok: true, .. } => Some(Over::Done(None)),
        Msg::FileResult { message, .. } => Some(Over::Failed(message)),
        Msg::FileCancel(why) if why.v == "cancelled" => Some(Over::Cancelled),
        Msg::FileCancel(why) => Some(Over::Failed(why.v)),
        Msg::AuthFailed(why) => Some(Over::Failed(why.v)),
        _ => None,
    }
}

fn dial(r: &Route, name: &str) -> Result<Link, End> {
    let mut stream = connect_tcp(&with_port(&r.address), Duration::from_secs(4)).map_err(End::Closed)?;
    let _ = stream.set_nodelay(true);
    let target = Target { address: r.address.clone(), label: name.into(), auth: r.auth.clone(), tailscale_ip: None, routes: Vec::new() };
    let (keys, host) = handshake_with(&mut stream, &target, Some("files"), &|_: &str| None)?;
    Ok(Link {
        sealer: StreamSealer::new(&keys.client_to_host),
        opener: StreamSealer::new(&keys.host_to_client),
        stream,
        peer_name: name.into(),
        peer_id: host.host_id.unwrap_or_default(),
    })
}

/// Who answers at this Tailscale address: its device ID and name, and whether it takes files.
pub fn identify(address: &str) -> Result<(String, String, bool), String> {
    let addr: SocketAddr = address.parse().map_err(|_| "not an address")?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(1500)).map_err(|e| e.to_string())?;
    let hello = ClientHello {
        version: crate::core::PROTOCOL_VERSION,
        nonce: crate::core::random_bytes::<32>().to_vec(),
        name: store::device_name(),
        device_id: Some(store::device_id()),
        mode: Some("tailscale".into()),
        ecdh_pub: Some(crate::core::crypto::Ephemeral::new().public.to_vec()),
        app_build: Some(crate::core::updater::BUILD),
        purpose: Some("files".into()),
        codecs: None,
        features: my_features(),
    };
    write_frame(&mut stream, &Msg::ClientHello(v(hello)).encode()).map_err(|e| e.to_string())?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(8)));
    match Msg::decode(&read_frame(&mut stream)?) {
        Some(Msg::HostHello(h)) => Ok((h.v.host_id.unwrap_or_default(), h.v.name, takes_files(&h.v.features))),
        Some(Msg::AuthFailed(why)) => Err(why.v),
        _ => Err("it didn't say who it is".into()),
    }
}

/// How much may be on the way, and how that's going.
#[derive(Default)]
struct Flow {
    acked: u64,
    /// (sent up to here, when)
    on_way: VecDeque<(u64, Instant)>,
    gentle_here: bool,
    gentle_there: bool,
    was_gentle: bool,
    /// While gentle: the window, the quickest trip lately, and when it was last cut.
    room: u64,
    quickest: Option<(Duration, Instant)>,
    cut: Option<Instant>,
    over: Option<Over>,
    /// Nobody's reading the answers any more.
    deaf: bool,
}

impl Flow {
    fn gentle(&self) -> bool {
        self.gentle_here || self.gentle_there
    }

    fn window(&mut self) -> u64 {
        if self.gentle() != self.was_gentle {
            self.was_gentle = self.gentle();
            (self.room, self.quickest, self.cut) = (4 * GENTLE_WINDOW, None, None);
        }
        if self.gentle() { self.room } else { WINDOW }
    }

    fn ack(&mut self, n: u64, gentle: bool) {
        let fresh = n.saturating_sub(self.acked);
        self.acked = self.acked.max(n);
        self.gentle_there = gentle;
        let mut sent = None;
        while self.on_way.front().is_some_and(|(upto, _)| *upto <= n) {
            sent = self.on_way.pop_front().map(|(_, at)| at);
        }
        let (true, Some(sent)) = (self.gentle(), sent) else { return };
        let trip = sent.elapsed();
        // The quickest trip is what the line does when it's free. Look again every 20 s: it may have changed.
        if self.quickest.is_none_or(|(q, at)| trip < q || at.elapsed() > Duration::from_secs(20)) {
            self.quickest = Some((trip, Instant::now()));
        }
        let usual = self.quickest.unwrap().0;
        if trip > usual + GENTLE_DELAY {
            if self.cut.is_none_or(|t| t.elapsed() > trip) {
                self.room = (self.room * 6 / 10).max(GENTLE_WINDOW);
                self.cut = Some(Instant::now());
            }
        } else {
            // Quick until the first time it was too much, then a little per trip.
            self.room += if self.cut.is_none() { fresh } else { GENTLE_CHUNK as u64 * fresh / self.room.max(1) };
            self.room = self.room.min(WINDOW);
        }
    }
}

/// Is bb1 taking files at this Tailscale address, and on which port? The one for files first, then the
/// one it's shared on (a firewall may only let that one through).
pub fn find_port(ip: &str) -> Option<String> {
    let ip: IpAddr = ip.parse().ok()?;
    [FILES_PORT, crate::core::CONTROL_PORT]
        .into_iter()
        .map(|p| SocketAddr::new(ip, p))
        .find(|a| TcpStream::connect_timeout(a, Duration::from_millis(1500)).is_ok())
        .map(|a| a.to_string())
}

/// "100.64.0.10:47803" is on Tailscale.
pub fn over_tailscale(address: &str) -> bool {
    tailscale::is_tailscale_ip(&store::host_of(address))
}
