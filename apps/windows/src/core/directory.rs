//! Your Macs: who's out there, who's sharing, and what their screens look like. A port of the Mac
//! client's HostDirectory + HostPreviews.
//!
//! Every few seconds: Macs on this Tailscale account are checked (does bb1 answer on its port?),
//! joined with Macs on the home network (Bonjour) and the ones this PC is paired with. Each Mac that
//! lets this PC in without a code gets a quiet side connection ("update": it doesn't touch a stream)
//! that asks for a small screenshot and a ping every 4 s. The last picture of each Mac is kept on
//! disk, so an offline Mac still shows what it last looked like.

use crate::core::client::{Auth, SideChannel, Target};
use crate::core::discovery::Browser;
use crate::core::proto::*;
use crate::core::recipients::Found;
use crate::core::store::{self, KnownHost};
use crate::core::{now_us, tailscale};
use crate::logi;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

/// The first host build that answers preview requests.
const MIN_PREVIEW_BUILD: i64 = 15;
const PREVIEW_EVERY: Duration = Duration::from_secs(4);
const PREVIEW_WIDTH: i64 = 1600;
/// The widest picture worth asking for (Macs older than nightly-50 send 1600 at most).
const PREVIEW_WIDTH_MAX: i64 = 3840;
/// The computers in the corner get a new picture every this many rounds; the one filling the window, every one.
const SMALL_PREVIEW_ROUNDS: u32 = 3;
/// A big picture that took longer than this to arrive isn't worth it on this connection.
const SLOW_PREVIEW: Duration = Duration::from_millis(2500);

#[derive(Clone, Debug)]
pub struct Entry {
    pub name: String,
    /// Where to connect ("100.101.102.103", "192.168.3.10:47800").
    pub address: Option<String>,
    pub online: bool,
    /// Paired, or on this Tailscale account: connects without a code.
    pub quiet: bool,
}

#[derive(Clone)]
pub struct Preview {
    pub jpeg: Arc<Vec<u8>>,
    pub at: SystemTime,
    /// Bumps with every new picture, so the UI knows to decode it again.
    pub version: u64,
}

#[derive(Default)]
struct State {
    entries: Vec<Entry>,
    previews: HashMap<String, Preview>,
    latency_ms: HashMap<String, f64>,
    builds: HashMap<String, i64>,
    sessions: HashMap<String, Arc<AtomicBool>>,
    failed_at: HashMap<String, Instant>,
    /// Tailscale Macs whose bb1 answered, by IP.
    answering: HashSet<String>,
    /// Paired Macs that answered at their remembered home-network address (Bonjour may not see them).
    lan_answering: HashSet<String>,
    /// Tailscale peer IP → its address on the home network, when Tailscale reaches it directly at a
    /// private address and bb1 answers there (another way to find a Mac Bonjour can't see).
    lan_via_tailscale: HashMap<String, String>,
    /// What the last refresh said, so the log only shows changes.
    last_summary: String,
    peers: Vec<tailscale::Peer>,
    tailscale_running: bool,
    /// `tailscale status` failed once after working: wait for a second failure before believing it.
    tailscale_missed: bool,
    next_version: u64,
    /// The computer whose picture fills the window, and how many pixels wide it's shown.
    looked: Option<(String, i64)>,
    /// Tailscale address → who takes files there, and where (None: it doesn't, or didn't say).
    /// Asked once, until it stops answering; one that doesn't is asked again after a minute (it may be updated by then).
    file_peers: HashMap<String, (Option<Found>, Instant)>,
    /// Computers that said whether they take files, by name (from their previews' connection).
    takes_files: HashMap<String, bool>,
}

#[derive(Clone)]
pub struct Directory {
    state: Arc<Mutex<State>>,
    changed: Arc<dyn Fn() + Send + Sync>,
    browser: Arc<Mutex<Option<Browser>>>,
    /// Previews only while the list is on screen.
    active: Arc<AtomicBool>,
    /// Held while asking who takes files.
    asking: Arc<Mutex<()>>,
}

impl Directory {
    /// `changed` is called (from background threads) whenever something to show changed.
    pub fn start(changed: impl Fn() + Send + Sync + 'static) -> Directory {
        let d = Directory {
            state: Arc::default(),
            changed: Arc::new(changed),
            browser: Arc::default(),
            active: Arc::new(AtomicBool::new(true)),
            asking: Arc::default(),
        };
        let notify = d.changed.clone();
        let browser = Browser::start(move || notify());
        *d.browser.lock().unwrap() = Some(browser);
        let me = d.clone();
        std::thread::Builder::new()
            .name("bb1 directory".into())
            .spawn(move || loop {
                me.refresh_tailscale();
                me.rebuild();
                std::thread::sleep(Duration::from_secs(5));
            })
            .unwrap();
        d
    }

    pub fn entries(&self) -> Vec<Entry> {
        self.state.lock().unwrap().entries.clone()
    }

    pub fn tailscale_running(&self) -> bool {
        self.state.lock().unwrap().tailscale_running
    }

    pub fn preview(&self, name: &str) -> Option<Preview> {
        let mut s = self.state.lock().unwrap();
        if let Some(p) = s.previews.get(name) {
            return Some(p.clone());
        }
        // The last picture seen, from disk.
        let path = cache_path(name);
        let jpeg = std::fs::read(&path).ok()?;
        let at = std::fs::metadata(&path).and_then(|m| m.modified()).unwrap_or(SystemTime::now());
        s.next_version += 1;
        let p = Preview { jpeg: Arc::new(jpeg), at, version: s.next_version };
        s.previews.insert(name.to_string(), p.clone());
        Some(p)
    }

    pub fn latency_ms(&self, name: &str) -> Option<f64> {
        self.state.lock().unwrap().latency_ms.get(name).copied()
    }

    /// Computers where bb1 is open and takes files, shared or not.
    pub fn file_peers(&self) -> Vec<Found> {
        let mut out: Vec<Found> = self.browser.lock().unwrap().as_ref().map(|b| b.files()).unwrap_or_default();
        let s = self.state.lock().unwrap();
        let mut add = |f: Found| match out.iter_mut().find(|o| o.id == f.id) {
            Some(o) => {
                for a in f.addresses {
                    if !o.addresses.contains(&a) {
                        o.addresses.push(a);
                    }
                }
            }
            None => out.push(f),
        };
        for f in s.file_peers.values().filter_map(|p| p.0.as_ref()) {
            add(f.clone());
        }
        // A shared computer takes them where it's shared, too: maybe its firewall only lets that through.
        let known = KnownHost::load();
        for e in s.entries.iter().filter(|e| e.online && s.takes_files.get(&e.name) == Some(&true)) {
            if let (Some(k), Some(a)) = (known.iter().find(|k| k.name.eq_ignore_ascii_case(&e.name)), &e.address) {
                add(Found { id: k.host_id.clone(), name: k.name.clone(), addresses: vec![crate::core::client::with_port(a)] });
            }
        }
        let me = store::device_id();
        out.retain(|f| !f.id.is_empty() && f.id != me);
        out
    }

    /// Asks the computers on this Tailscale account whether they take files.
    fn refresh_file_peers(&self, candidates: &[tailscale::Peer]) {
        let handles: Vec<_> = candidates
            .iter()
            .map(|p| {
                let (ip, me) = (p.ip.clone(), self.clone());
                std::thread::spawn(move || {
                    let before = me.state.lock().unwrap().file_peers.get(&ip).cloned();
                    let Some(address) = crate::core::files::find_port(&ip) else {
                        me.state.lock().unwrap().file_peers.remove(&ip);
                        return before.is_some_and(|b| b.0.is_some());
                    };
                    // Same answer as last time, at the same place: nothing to ask.
                    if before.as_ref().is_some_and(|(found, at)| found.as_ref().map_or(at.elapsed() < Duration::from_secs(60), |f| f.addresses.contains(&address))) {
                        return false;
                    }
                    let found = match crate::core::files::identify(&address) {
                        Ok((id, name, true)) => {
                            logi!("directory: {name} takes files at {address}");
                            Some(Found { id, name, addresses: vec![address] })
                        }
                        Ok((_, name, false)) => {
                            logi!("directory: {name}'s bb1 is too old for files");
                            None
                        }
                        Err(e) => {
                            logi!("directory: {ip} didn't say whether it takes files: {e}");
                            None
                        }
                    };
                    let news = found.is_some() || before.is_some_and(|b| b.0.is_some());
                    me.state.lock().unwrap().file_peers.insert(ip, (found, Instant::now()));
                    news
                })
            })
            .collect();
        let changed = handles.into_iter().filter_map(|h| h.join().ok()).fold(false, |a, b| a | b);
        let here: HashSet<&String> = candidates.iter().map(|p| &p.ip).collect();
        self.state.lock().unwrap().file_peers.retain(|ip, _| here.contains(ip));
        if changed {
            (self.changed)();
        }
    }

    pub fn build(&self, name: &str) -> Option<i64> {
        self.state.lock().unwrap().builds.get(name).copied()
    }

    /// This computer's picture fills the window now, that many pixels wide: get it sharp, right away.
    pub fn look(&self, name: &str, width: i64) {
        self.state.lock().unwrap().looked = Some((name.to_string(), width.clamp(PREVIEW_WIDTH, PREVIEW_WIDTH_MAX)));
    }

    /// Pause previews while streaming or hidden (they'd only cost bandwidth).
    pub fn set_active(&self, on: bool) {
        self.active.store(on, Relaxed);
        if !on {
            let sessions: Vec<_> = self.state.lock().unwrap().sessions.drain().collect();
            for (_, stop) in sessions {
                stop.store(true, Relaxed);
            }
        } else {
            self.rebuild();
        }
    }

    /// Check again now (after pairing, forgetting, or showing the list).
    pub fn refresh_now(&self) {
        let me = self.clone();
        std::thread::spawn(move || {
            me.refresh_tailscale();
            me.rebuild();
        });
    }

    fn refresh_tailscale(&self) {
        let peers = tailscale::peers();
        let running = peers.is_some();
        // One slow or failed `tailscale status` isn't Tailscale stopping (a friend's PC, 2026-11-21: every Mac
        // showed as offline for 10 s in the middle of a session). Keep what we had for one round.
        {
            let mut s = self.state.lock().unwrap();
            if !running && s.tailscale_running && !s.tailscale_missed {
                s.tailscale_missed = true;
                return;
            }
            s.tailscale_missed = false;
        }
        let candidates: Vec<tailscale::Peer> =
            peers.clone().unwrap_or_default().into_iter().filter(|p| p.online && (p.os == "macOS" || p.os == "windows" || p.os == "linux") && p.mine).collect();
        // Check them all at once: each is a TCP connect that may take a second to fail.
        let handles: Vec<_> = candidates
            .iter()
            .map(|p| {
                let ip = p.ip.clone();
                std::thread::spawn(move || (tailscale::bb1_answers(&ip, Duration::from_millis(1500)), ip))
            })
            .collect();
        // Paired Macs at their last home-network address, in case Bonjour can't see them.
        let lan_handles: Vec<_> = KnownHost::load()
            .into_iter()
            .filter_map(|k| k.lan_address)
            .map(|a| {
                std::thread::spawn(move || {
                    let ok = a.parse::<std::net::SocketAddr>().is_ok_and(|sa| std::net::TcpStream::connect_timeout(&sa, Duration::from_millis(600)).is_ok());
                    (ok, a)
                })
            })
            .collect();
        let answering: HashSet<String> = handles.into_iter().filter_map(|h| h.join().ok()).filter(|(ok, _)| *ok).map(|(_, ip)| ip).collect();
        // Tailscale's direct path to a Mac at home is its home-network address: try bb1 there too.
        let lan_handles2: Vec<_> = candidates
            .iter()
            .filter(|p| answering.contains(&p.ip))
            .filter_map(|p| {
                let ip = p.direct.as_deref()?.rsplit_once(':')?.0.trim_matches(['[', ']']).to_string();
                let private = ip.parse::<std::net::Ipv4Addr>().is_ok_and(|a| a.is_private());
                private.then(|| (p.ip.clone(), format!("{ip}:{}", crate::core::CONTROL_PORT)))
            })
            .map(|(ts, lan)| {
                std::thread::spawn(move || {
                    let ok = lan.parse::<std::net::SocketAddr>().is_ok_and(|sa| std::net::TcpStream::connect_timeout(&sa, Duration::from_millis(600)).is_ok());
                    (ok, ts, lan)
                })
            })
            .collect();
        let lan_via_tailscale: HashMap<String, String> =
            lan_handles2.into_iter().filter_map(|h| h.join().ok()).filter(|(ok, _, _)| *ok).map(|(_, ts, lan)| (ts, lan)).collect();
        let lan_answering: HashSet<String> = lan_handles.into_iter().filter_map(|h| h.join().ok()).filter(|(ok, _)| *ok).map(|(_, a)| a).collect();
        let mut s = self.state.lock().unwrap();
        s.answering = answering.clone();
        s.lan_answering = lan_answering;
        let summary = format!(
            "tailscale {} · Macs on this account: {} · bb1 answering: {} · home addresses via Tailscale: {}",
            if running { "running" } else { "not running" },
            candidates.iter().map(|p| format!("{} {}{}", p.name, p.ip, p.direct.as_ref().map(|d| format!(" (direct {d})")).unwrap_or_default())).collect::<Vec<_>>().join(", "),
            // Sorted: in set order, the same answer read differently each time and was logged every 7 s.
            sorted(answering.iter().cloned()).join(", "),
            sorted(lan_via_tailscale.iter().map(|(t, l)| format!("{t} → {l}"))).join(", "),
        );
        if summary != s.last_summary {
            logi!("directory: {summary}");
            s.last_summary = summary;
        }
        s.lan_via_tailscale = lan_via_tailscale;
        s.peers = peers.unwrap_or_default();
        s.tailscale_running = running;
        drop(s);
        // Not waited for: a computer that doesn't answer mustn't hold up the list.
        let me = self.clone();
        std::thread::spawn(move || {
            if let Ok(_one) = me.asking.try_lock() {
                me.refresh_file_peers(&candidates);
            }
        });
    }

    /// Joins the sources into the list, and keeps previews going for the Macs that can send them.
    fn rebuild(&self) {
        let lan = self.browser.lock().unwrap().as_ref().map(|b| b.hosts()).unwrap_or_default();
        let known = KnownHost::load();
        let mut changed = false;
        let mut want_previews: Vec<Target> = Vec::new();
        {
            let mut s = self.state.lock().unwrap();
            // One row per Mac. A paired Mac is recognised on every network by its pairing, so its
            // Tailscale name ("studio") and Bonjour name ("Sam's MacBook Air") meet in one row.
            struct Row {
                name: String,
                lan: Option<String>,
                tailscale: Option<String>,
                remembered: Option<String>,
                paired: bool,
                on_my_tailscale: bool,
            }
            let mut rows: Vec<Row> = Vec::new();
            fn row<'a>(rows: &'a mut Vec<Row>, name: &str) -> &'a mut Row {
                if let Some(i) = rows.iter().position(|r| r.name.eq_ignore_ascii_case(name)) {
                    return &mut rows[i];
                }
                rows.push(Row { name: name.to_string(), lan: None, tailscale: None, remembered: None, paired: false, on_my_tailscale: false });
                rows.last_mut().unwrap()
            }
            for k in &known {
                let r = row(&mut rows, &k.name);
                r.paired = true;
                r.remembered = k.tailscale_ip.clone().or_else(|| k.lan_address.clone()).or_else(|| k.address.clone());
                if k.lan_address.as_ref().is_some_and(|a| s.lan_answering.contains(a)) {
                    r.lan = k.lan_address.clone();
                }
            }
            for h in &lan {
                let k = KnownHost::find(&h.address, &h.name);
                if let Some(k) = &k {
                    KnownHost::note_lan_address(&k.host_id, &h.address);
                }
                let name = k.map(|k| k.name).unwrap_or_else(|| h.name.clone());
                row(&mut rows, &name).lan = Some(h.address.clone());
            }
            for p in s.peers.iter().filter(|p| s.answering.contains(&p.ip)) {
                let name = known.iter().find(|k| k.tailscale_ip.as_deref() == Some(p.ip.as_str())).map(|k| k.name.clone()).unwrap_or_else(|| p.name.clone());
                let lan = s.lan_via_tailscale.get(&p.ip).cloned();
                if let (Some(lan), Some(k)) = (&lan, known.iter().find(|k| k.name.eq_ignore_ascii_case(&name))) {
                    KnownHost::note_lan_address(&k.host_id, lan);
                }
                let r = row(&mut rows, &name);
                r.tailscale = Some(p.ip.clone());
                r.on_my_tailscale = true;
                if r.lan.is_none() {
                    r.lan = lan;
                }
            }
            // Where to connect: a paired Mac goes over the home network when it's there, else Tailscale
            // (the connection falls back between them by itself). An unpaired one signs in with Tailscale
            // if it can, since the home network would need a code.
            let by_name: Vec<Entry> = rows
                .into_iter()
                .map(|r| {
                    let online = r.lan.is_some() || r.on_my_tailscale;
                    let address = if r.paired {
                        r.lan.clone().or(r.tailscale.clone()).or(r.remembered.clone())
                    } else {
                        r.tailscale.clone().or(r.lan.clone())
                    };
                    Entry { name: r.name, address, online, quiet: r.paired || r.on_my_tailscale }
                })
                .collect();
            let mut by_name = by_name;
            by_name.sort_by(|a, b| (!a.online, a.name.to_lowercase()).cmp(&(!b.online, b.name.to_lowercase())));
            if by_name.iter().map(|e| (&e.name, e.online, &e.address)).ne(s.entries.iter().map(|e| (&e.name, e.online, &e.address))) {
                changed = true;
                let list: Vec<String> = by_name
                    .iter()
                    .map(|e| format!("{} ({}{}{})", e.name, if e.online { "online" } else { "offline" },
                                     e.address.as_ref().map(|a| format!(" at {a}")).unwrap_or_default(),
                                     if e.quiet { ", signs in by itself" } else { ", needs pairing" }))
                    .collect();
                logi!("directory: Macs: {}", if list.is_empty() { "none".into() } else { list.join("; ") });
            }
            s.entries = by_name;

            if self.active.load(Relaxed) {
                for e in s.entries.iter().filter(|e| e.online) {
                    let Some(address) = &e.address else { continue };
                    let target = Target::new(address, &e.name);
                    if matches!(target.auth, Auth::Code) {
                        continue; // needs pairing first
                    }
                    if s.builds.get(&e.name).is_some_and(|&b| b < MIN_PREVIEW_BUILD) {
                        continue;
                    }
                    want_previews.push(target);
                }
                // Stop previews for Macs that went away.
                let wanted: HashSet<String> = want_previews.iter().map(|t| t.label.clone()).collect();
                s.sessions.retain(|name, stop| {
                    let keep = wanted.contains(name);
                    if !keep {
                        stop.store(true, Relaxed);
                    }
                    keep
                });
            }
        }
        for target in want_previews {
            self.ensure_preview(target);
        }
        if changed {
            (self.changed)();
        }
    }

    fn ensure_preview(&self, target: Target) {
        let name = target.label.clone();
        let stop = {
            let mut s = self.state.lock().unwrap();
            if s.sessions.contains_key(&name) || s.failed_at.get(&name).is_some_and(|t| t.elapsed() < Duration::from_secs(15)) {
                return;
            }
            let stop = Arc::new(AtomicBool::new(false));
            s.sessions.insert(name.clone(), stop.clone());
            stop
        };
        let me = self.clone();
        std::thread::Builder::new()
            .name("bb1 preview".into())
            .spawn(move || {
                let result = me.run_preview(&target, &stop);
                let mut s = me.state.lock().unwrap();
                if s.sessions.get(&name).is_some_and(|x| Arc::ptr_eq(x, &stop)) {
                    s.sessions.remove(&name);
                }
                if let Err(e) = result {
                    s.failed_at.insert(name.clone(), Instant::now());
                    if !stop.load(Relaxed) {
                        logi!("previews: {name}: {e}");
                    }
                }
            })
            .unwrap();
    }

    fn run_preview(&self, target: &Target, stop: &AtomicBool) -> Result<(), String> {
        let name = target.label.clone();
        let mut ch = SideChannel::open(target, Duration::from_secs(3))?;
        {
            let mut s = self.state.lock().unwrap();
            s.builds.insert(name.clone(), ch.host_build);
            s.takes_files.insert(name.clone(), ch.takes_files);
        }
        (self.changed)();
        if ch.host_build < MIN_PREVIEW_BUILD {
            return Ok(()); // too old to send its screen
        }
        let mut seq = 0u32;
        let mut sent_at = Instant::now();
        let mut answers_pings = false;
        let looked = || self.state.lock().unwrap().looked.as_ref().filter(|l| l.0 == name).map(|l| l.1);
        // The connection is too slow for big pictures.
        let mut small = false;
        while !stop.load(Relaxed) {
            let round = seq;
            seq = seq.wrapping_add(1);
            let big = looked();
            ch.send(&Msg::Ping(v(PingMsg { seq, client_us: now_us(), received: 0, decoded: 0, displayed: 0, rtt_ms: None })))?;
            if big.is_some() || round % SMALL_PREVIEW_ROUNDS == 0 {
                ch.send(&Msg::RequestPreview { max_width: big.filter(|_| !small).unwrap_or(PREVIEW_WIDTH) })?;
                sent_at = Instant::now();
            }
            let deadline = Instant::now() + PREVIEW_EVERY;
            // Until the next round, or until it's picked (or shown bigger).
            while Instant::now() < deadline && !stop.load(Relaxed) && looked() <= big {
                let left = deadline.saturating_duration_since(Instant::now()).min(Duration::from_millis(500));
                match ch.receive(left.max(Duration::from_millis(1))) {
                    Ok(Some(Msg::Pong(p))) => {
                        answers_pings = true;
                        let ms = (now_us().saturating_sub(p.v.client_us)) as f64 / 1000.0;
                        self.state.lock().unwrap().latency_ms.insert(name.clone(), ms.max(1.0));
                        (self.changed)();
                    }
                    Ok(Some(Msg::Preview(p))) => {
                        let p = p.v;
                        if big.is_some() && !small && sent_at.elapsed().as_secs_f64() - p.capture_ms / 1000.0 > SLOW_PREVIEW.as_secs_f64() {
                            logi!("previews: {name} is on a slow connection; asking for smaller pictures");
                            small = true;
                        }
                        let mut s = self.state.lock().unwrap();
                        if !answers_pings {
                            let ms = sent_at.elapsed().as_secs_f64() * 1000.0 - p.capture_ms;
                            s.latency_ms.insert(name.clone(), ms.max(1.0));
                        }
                        s.failed_at.remove(&name);
                        if let Some(jpeg) = p.jpeg {
                            let _ = std::fs::write(cache_path(&name), &jpeg);
                            s.next_version += 1;
                            let version = s.next_version;
                            s.previews.insert(name.clone(), Preview { jpeg: Arc::new(jpeg), at: SystemTime::now(), version });
                        }
                        drop(s);
                        (self.changed)();
                    }
                    Ok(_) => {}
                    Err(e) => return Err(e),
                }
            }
        }
        Ok(())
    }
}

fn cache_path(name: &str) -> PathBuf {
    let dir = store::support_dir().join("previews");
    let _ = std::fs::create_dir_all(&dir);
    let safe: String = name.chars().map(|c| if c.is_alphanumeric() { c } else { '_' }).collect();
    dir.join(format!("{safe}.jpg"))
}

/// "just now", "5 min ago", "3 h ago", "2 days ago"
pub fn ago(at: SystemTime) -> String {
    let s = SystemTime::now().duration_since(at).unwrap_or_default().as_secs();
    match s {
        0..=59 => "just now".into(),
        60..=3599 => format!("{} min ago", s / 60),
        3600..=86_399 => format!("{} h ago", s / 3600),
        _ => {
            let d = s / 86_400;
            format!("{d} day{} ago", if d == 1 { "" } else { "s" })
        }
    }
}

fn sorted(items: impl Iterator<Item = String>) -> Vec<String> {
    let mut v: Vec<String> = items.collect();
    v.sort();
    v
}
