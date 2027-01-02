//! What this PC remembers: its bb1 identity, the Macs it's paired with, and settings.
//! %APPDATA%\bb1 on Windows (`BB1_SUPPORT_DIR` overrides it, for tests).

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

pub fn support_dir() -> PathBuf {
    let dir = if let Ok(d) = std::env::var("BB1_SUPPORT_DIR") {
        PathBuf::from(d)
    } else if cfg!(target_os = "linux") {
        xdg("XDG_CONFIG_HOME", ".config").join("bb1")
    } else if let Ok(appdata) = std::env::var("APPDATA") {
        PathBuf::from(appdata).join("bb1")
    } else {
        PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".bb1-windows")
    };
    let _ = std::fs::create_dir_all(&dir);
    dir
}

/// $XDG_… or ~/<fallback> (Linux).
fn xdg(var: &str, fallback: &str) -> PathBuf {
    match std::env::var(var) {
        Ok(d) if d.starts_with('/') => PathBuf::from(d),
        _ => PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(fallback),
    }
}

pub fn log_dir() -> PathBuf {
    if cfg!(target_os = "linux") && std::env::var_os("BB1_SUPPORT_DIR").is_none() {
        return xdg("XDG_STATE_HOME", ".local/state").join("bb1");
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        PathBuf::from(local).join("bb1").join("Logs")
    } else {
        support_dir().join("logs")
    }
}

/// This PC's permanent bb1 ID (a UUID, like the Macs use).
pub fn device_id() -> String {
    let path = support_dir().join("device-id");
    if let Ok(text) = std::fs::read_to_string(&path) {
        let t = text.trim();
        if !t.is_empty() {
            return t.to_string();
        }
    }
    let mut b = crate::core::random_bytes::<16>();
    b[6] = (b[6] & 0x0F) | 0x40;
    b[8] = (b[8] & 0x3F) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02X}")).collect();
    let id = format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32]);
    let _ = std::fs::write(&path, &id);
    id
}

pub fn device_name() -> String {
    std::env::var("BB1_DEVICE_NAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .or_else(|_| {
            // Linux: the computer's name (HOSTNAME is a shell variable, rarely exported).
            std::fs::read_to_string("/proc/sys/kernel/hostname").map(|h| h.trim().to_string()).map_err(|_| ()).and_then(|h| if h.is_empty() { Err(()) } else { Ok(h) })
        })
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| if cfg!(target_os = "linux") { "Linux PC".into() } else { "Windows PC".into() })
}

mod b64 {
    use super::*;
    use serde::{Deserializer, Serializer};
    pub fn serialize<S: Serializer>(v: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&STANDARD.encode(v))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        let s = String::deserialize(d)?;
        STANDARD.decode(s.as_bytes()).map_err(serde::de::Error::custom)
    }
}

/// A Mac this PC has paired with. From then on it signs in with `secret`.
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct KnownHost {
    pub host_id: String,
    pub name: String,
    #[serde(with = "b64")]
    pub secret: Vec<u8>,
    #[serde(default)]
    pub tailscale_ip: Option<String>,
    /// The address used when pairing.
    #[serde(default)]
    pub address: Option<String>,
    /// Where it was last seen on the home network ("192.168.3.10:47800"), so it can be tried even when
    /// Bonjour is quiet (a firewall blocking it, say).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lan_address: Option<String>,
}

impl KnownHost {
    fn path() -> PathBuf {
        support_dir().join("known-hosts.json")
    }

    pub fn load() -> Vec<KnownHost> {
        std::fs::read(Self::path()).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
    }

    pub fn save(hosts: &[KnownHost]) {
        if let Ok(d) = serde_json::to_vec_pretty(hosts) {
            let tmp = Self::path().with_extension("tmp");
            if std::fs::write(&tmp, d).is_ok() {
                let _ = std::fs::rename(&tmp, Self::path());
            }
        }
    }

    pub fn remember(host: KnownHost) {
        let mut hosts = Self::load();
        hosts.retain(|h| h.host_id != host.host_id);
        hosts.push(host);
        Self::save(&hosts);
    }

    pub fn forget(host_id: &str) {
        let mut hosts = Self::load();
        hosts.retain(|h| h.host_id != host_id);
        Self::save(&hosts);
    }

    /// Remember where a paired Mac is on the home network (only writes when it changed).
    pub fn note_lan_address(host_id: &str, address: &str) {
        let mut hosts = Self::load();
        let Some(h) = hosts.iter_mut().find(|h| h.host_id == host_id) else { return };
        if h.lan_address.as_deref() == Some(address) {
            return;
        }
        h.lan_address = Some(address.to_string());
        Self::save(&hosts);
    }

    /// Every address this Mac can be reached at, home network first.
    pub fn routes(&self) -> Vec<String> {
        let mut v: Vec<String> = Vec::new();
        let home = self.lan_address.clone().or_else(|| self.address.clone().filter(|a| !crate::core::tailscale::is_tailscale_ip(&host_of(a))));
        for a in [home, self.tailscale_ip.clone()].into_iter().flatten() {
            if !v.iter().any(|x| host_of(x) == host_of(&a)) {
                v.push(a);
            }
        }
        v
    }

    /// The pairing for a Mac reached at this address or with this name, if any.
    pub fn find(address: &str, name: &str) -> Option<KnownHost> {
        let host_part = address.rsplit_once(':').map(|(h, _)| h).unwrap_or(address);
        Self::load().into_iter().find(|h| {
            h.tailscale_ip.as_deref() == Some(host_part)
                || h.address.as_deref() == Some(address)
                || h.address.as_deref() == Some(host_part)
                || h.lan_address.as_deref() == Some(address)
                || (!name.is_empty() && h.name.eq_ignore_ascii_case(name))
        })
    }
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub modifier_layout: String,
    pub sound: bool,
    pub clipboard: bool,
    pub last_address: Option<String>,
    /// Lines per wheel notch.
    pub wheel_lines: f64,
    /// Update channel: nightlies (true) or releases only.
    pub nightly: bool,
    /// Share this PC (start sharing whenever bb1 runs).
    pub sharing: bool,
    /// Told once that closing the window keeps bb1 running by the clock.
    pub told_about_tray: bool,
    /// Sharing: apps whose sound isn't shared ("discord", "chrome", "helium"; see win/apps.rs).
    pub muted_apps: Vec<String>,
    /// Sharing: computers on this PC's Tailscale account connect without asking.
    pub allow_tailscale: bool,
    /// Sharing: new computers can pair with a 6-digit code.
    pub allow_pairing: bool,
    /// Files from your other computers are saved here, without asking.
    pub receive_files: bool,
    /// Where (None: Downloads/bb1).
    pub files_folder: Option<String>,
    /// Closing the window leaves bb1 running, by the clock or in the bar.
    pub keep_running: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { modifier_layout: "standard".into(), sound: true, clipboard: true, last_address: None, wheel_lines: 3.0, nightly: false, sharing: false, told_about_tray: false,
                   muted_apps: vec!["discord".into()], allow_tailscale: true, allow_pairing: true, receive_files: true, files_folder: None, keep_running: true }
    }
}

impl Settings {
    fn path() -> PathBuf {
        support_dir().join("settings.json")
    }

    pub fn load() -> Settings {
        std::fs::read(Self::path()).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
    }

    pub fn save(&self) {
        if let Ok(d) = serde_json::to_vec_pretty(self) {
            let _ = std::fs::write(Self::path(), d);
        }
    }

    /// Where files from other computers go.
    pub fn save_folder(&self) -> PathBuf {
        match &self.files_folder {
            Some(f) if !f.trim().is_empty() => PathBuf::from(f),
            _ => downloads_dir().join("bb1"),
        }
    }
}

/// This user's Downloads folder (`BB1_DOWNLOADS` overrides it, for tests).
pub fn downloads_dir() -> PathBuf {
    if let Ok(d) = std::env::var("BB1_DOWNLOADS") {
        return PathBuf::from(d);
    }
    #[cfg(windows)]
    {
        use windows::Win32::UI::Shell::{FOLDERID_Downloads, KF_FLAG_DEFAULT, SHGetKnownFolderPath};
        // Where it really is: people move it to another drive.
        if let Ok(p) = unsafe { SHGetKnownFolderPath(&FOLDERID_Downloads, KF_FLAG_DEFAULT, None) } {
            let path = unsafe { p.to_string() };
            unsafe { windows::Win32::System::Com::CoTaskMemFree(Some(p.0 as _)) };
            if let Ok(path) = path {
                return PathBuf::from(path);
            }
        }
        return PathBuf::from(std::env::var("USERPROFILE").unwrap_or_else(|_| ".".into())).join("Downloads");
    }
    #[cfg(not(windows))]
    {
        let home = PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into()));
        // Linux: ~/.config/user-dirs.dirs says, and it may be in another language.
        let dirs = std::fs::read_to_string(xdg("XDG_CONFIG_HOME", ".config").join("user-dirs.dirs")).unwrap_or_default();
        let named = dirs.lines().find_map(|l| l.trim().strip_prefix("XDG_DOWNLOAD_DIR=")).map(|v| v.trim_matches('"'));
        match named {
            Some(v) if v.starts_with("$HOME/") => home.join(&v[6..]),
            Some(v) if v.starts_with('/') => PathBuf::from(v),
            _ => home.join("Downloads"),
        }
    }
}

/// `path` for people: "Downloads/bb1" when it's in the home folder, else as it is.
pub fn short_path(path: &std::path::Path) -> String {
    let home = std::env::var(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).unwrap_or_default();
    match path.strip_prefix(&home) {
        Ok(rest) if !home.is_empty() && rest.components().next().is_some() => rest.display().to_string(),
        _ => path.display().to_string(),
    }
}

/// "192.168.3.10:47800" → "192.168.3.10", "[fd7a::1]:47800" → "fd7a::1", "studio" → "studio"
pub fn host_of(address: &str) -> String {
    let a = address.trim();
    if let Some(rest) = a.strip_prefix('[') {
        return rest.split(']').next().unwrap_or(rest).to_string();
    }
    if a.matches(':').count() == 1 {
        return a.split(':').next().unwrap_or(a).to_string();
    }
    a.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn routes_put_the_home_network_first() {
        let k = KnownHost {
            host_id: "x".into(),
            name: "Mac".into(),
            secret: vec![1],
            tailscale_ip: Some("100.101.102.103".into()),
            address: Some("100.101.102.103:47800".into()),
            lan_address: Some("192.168.3.10:47800".into()),
        };
        assert_eq!(k.routes(), vec!["192.168.3.10:47800".to_string(), "100.101.102.103".to_string()]);
        let paired_over_tailscale = KnownHost { lan_address: None, ..k.clone() };
        assert_eq!(paired_over_tailscale.routes(), vec!["100.101.102.103".to_string()]);
        assert_eq!(host_of("[fd7a::1]:47800"), "fd7a::1");
        assert_eq!(host_of("192.168.3.10:47800"), "192.168.3.10");
        assert_eq!(host_of("studio"), "studio");
    }
}
