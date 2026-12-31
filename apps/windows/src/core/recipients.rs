//! Who files can be sent to right now: the computers where bb1 is open (directory.rs finds them), and
//! the ones watching this one.

use crate::core::client::{Auth, Target};
use crate::core::directory::Directory;
use crate::core::files::{Recipient, Route, over_tailscale};
use crate::core::host::{Host, paired_devices, paired_secret};
use crate::core::store::KnownHost;
use crate::core::FILES_PORT;
use std::sync::Arc;

/// A computer where bb1 is open, and where it answers.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Found {
    pub id: String,
    pub name: String,
    /// "192.168.3.10:47803", home network first.
    pub addresses: Vec<String>,
}

impl Found {
    /// The name it has here: what it was called when they paired, else what it calls itself.
    pub fn shown_name(&self) -> String {
        let known = KnownHost::load().into_iter().find(|k| k.host_id == self.id).map(|k| k.name);
        known.unwrap_or_else(|| self.name.clone())
    }

    /// Every way in that this computer has.
    pub fn routes(&self) -> Vec<Route> {
        let known = KnownHost::load().into_iter().find(|k| k.host_id == self.id && !k.secret.is_empty()).map(|k| k.secret);
        let paired = paired_secret(&self.id);
        let mut out = Vec::new();
        for a in &self.addresses {
            let mut add = |auth| out.push(Route { address: a.clone(), auth });
            if let Some(s) = &known {
                add(Auth::Device(s.clone()));
            }
            if let Some(s) = &paired {
                add(Auth::Host(s.clone()));
            }
            if over_tailscale(a) {
                add(Auth::Tailscale);
            }
        }
        out
    }
}

/// Everyone, by name. `host`: this computer's sharing, if it's on.
pub fn all(dir: &Directory, host: Option<&Host>) -> Vec<Recipient> {
    let mut out: Vec<Recipient> = Vec::new();
    for (viewer, id, name) in host.map(|h| h.file_viewers()).unwrap_or_default() {
        let host = host.unwrap().clone();
        let (dir, wanted) = (dir.clone(), id.clone());
        let name = paired_devices().into_iter().find(|d| d.0 == id).map(|d| d.1).unwrap_or(name);
        out.push(Recipient {
            id: id.clone(),
            name,
            routes: Arc::new(move || routes_to(&dir, &wanted)),
            // It may have reconnected since: ask for whichever connection it has now.
            invite: Some(Arc::new(move |offer| {
                let now = host.file_viewers().into_iter().find(|v| v.0 == viewer || v.1 == id).map(|v| v.0);
                now.is_some_and(|v| host.offer_files(v, offer))
            })),
        });
    }
    for f in dir.file_peers() {
        if out.iter().any(|r| r.id == f.id) || f.routes().is_empty() {
            continue;
        }
        let (dir, id) = (dir.clone(), f.id.clone());
        out.push(Recipient { id: f.id.clone(), name: f.shown_name(), routes: Arc::new(move || routes_to(&dir, &id)), invite: None });
    }
    out.sort_by_key(|r| r.name.to_lowercase());
    out
}

fn routes_to(dir: &Directory, id: &str) -> Vec<Route> {
    dir.file_peers().into_iter().find(|f| f.id == id).map(|f| f.routes()).unwrap_or_default()
}

/// The computer a stream is connected to: the address that stream uses works for files too.
pub fn host_at(address: &str, name: &str) -> Recipient {
    let target = Target::new(address, name);
    let known = KnownHost::find(&target.address, name);
    let name = known.as_ref().map(|k| k.name.clone()).filter(|_| name.is_empty()).unwrap_or(target.label.clone());
    Recipient {
        id: known.map(|k| k.host_id).unwrap_or_default(),
        name: name.clone(),
        routes: Arc::new(move || {
            // Again each time: it may only just have been paired.
            let t = Target::new(&target.address, &name);
            let ip = crate::core::store::host_of(&t.address);
            let ip = if ip.contains(':') { format!("[{ip}]") } else { ip };
            [t.address.clone(), format!("{ip}:{FILES_PORT}")].into_iter().map(|address| Route { address, auth: t.auth.clone() }).filter(|r| !matches!(r.auth, Auth::Code)).collect()
        }),
        invite: None,
    }
}
