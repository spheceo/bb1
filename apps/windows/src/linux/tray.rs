//! bb1's icon in the bar (StatusNotifierItem: Waybar, KDE, Omarchy, GNOME with its extension). While it's
//! there, closing the window leaves bb1 running, so this computer can still be sent files.

use crate::logi;
use ksni::blocking::{Handle, TrayMethods};
use ksni::menu::{CheckmarkItem, StandardItem, Submenu};
use ksni::{Icon, MenuItem, ToolTip};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};

/// What was picked.
#[derive(Clone, Debug)]
pub enum Pick {
    Open,
    /// Send files to this one (its ID).
    Send(String),
    ReceivedFiles,
    Share(bool),
    Quit,
}

/// What the icon's menu says.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Shown {
    /// Who can be sent files: (ID, name).
    pub to: Vec<(String, String)>,
    pub sharing: bool,
    /// "Sending holiday.mov, 40%"
    pub status: Option<String>,
}

struct BarIcon {
    shown: Shown,
    picked: Arc<dyn Fn(Pick) + Send + Sync>,
    there: Arc<AtomicBool>,
}

impl BarIcon {
    fn item(label: &str, pick: Pick) -> MenuItem<Self> {
        StandardItem { label: label.replace('_', "__"), activate: Box::new(move |t: &mut Self, _| (t.picked)(pick.clone())), ..Default::default() }.into()
    }
}

impl ksni::Tray for BarIcon {
    fn id(&self) -> String {
        "bb1".into()
    }
    fn title(&self) -> String {
        "bb1".into()
    }
    fn icon_name(&self) -> String {
        String::new() // the one below, installed or not
    }
    fn icon_pixmap(&self) -> Vec<Icon> {
        static ICON: std::sync::OnceLock<Vec<Icon>> = std::sync::OnceLock::new();
        ICON.get_or_init(|| super::ui::icon_rgba().map(|(rgba, w, h)| Icon { width: w as i32, height: h as i32, data: rgba.chunks(4).flat_map(|p| [p[3], p[0], p[1], p[2]]).collect() }).into_iter().collect()).clone()
    }
    fn tool_tip(&self) -> ToolTip {
        ToolTip { title: "bb1".into(), description: self.shown.status.clone().unwrap_or_default(), ..Default::default() }
    }
    fn activate(&mut self, _x: i32, _y: i32, _token: Option<String>) {
        (self.picked)(Pick::Open);
    }
    fn tray_available(&self) {
        self.there.store(true, Relaxed);
    }
    fn tray_unavailable(&self, _why: ksni::Error) -> bool {
        self.there.store(false, Relaxed);
        true // the bar may come back
    }
    fn menu(&self) -> Vec<MenuItem<Self>> {
        let mut menu = vec![Self::item("Open bb1", Pick::Open), MenuItem::Separator];
        if let Some(s) = &self.shown.status {
            menu.push(StandardItem { label: s.replace('_', "__"), enabled: false, ..Default::default() }.into());
        }
        let nobody = self.shown.to.is_empty();
        menu.push(
            Submenu {
                label: if nobody { "Send files (no other computer has bb1 open)" } else { "Send files to" }.into(),
                enabled: !nobody,
                submenu: self.shown.to.iter().map(|(id, name)| Self::item(name, Pick::Send(id.clone()))).collect(),
                ..Default::default()
            }
            .into(),
        );
        menu.push(Self::item("Received files", Pick::ReceivedFiles));
        menu.push(MenuItem::Separator);
        let on = self.shown.sharing;
        menu.push(CheckmarkItem { label: "Share this computer".into(), checked: on, activate: Box::new(move |t: &mut Self, _| (t.picked)(Pick::Share(!on))), ..Default::default() }.into());
        menu.push(Self::item("Quit bb1", Pick::Quit));
        menu
    }
}

pub struct Tray {
    handle: Handle<BarIcon>,
    there: Arc<AtomicBool>,
    last: Shown,
}

impl Tray {
    /// None: this desktop has no place for it (no D-Bus).
    pub fn start(picked: impl Fn(Pick) + Send + Sync + 'static) -> Option<Tray> {
        let there = Arc::new(AtomicBool::new(true));
        let icon = BarIcon { shown: Shown::default(), picked: Arc::new(picked), there: there.clone() };
        // At login bb1 can be there before the bar is.
        match icon.assume_sni_available(true).spawn() {
            Ok(handle) => Some(Tray { handle, there, last: Shown::default() }),
            Err(e) => {
                logi!("tray: no icon in the bar: {e}");
                None
            }
        }
    }

    /// Someone can see it: closing the window doesn't lose bb1.
    pub fn there(&self) -> bool {
        self.there.load(Relaxed) && !self.handle.is_stopped()
    }

    pub fn show(&mut self, s: Shown) {
        if s != self.last {
            self.last = s.clone();
            self.handle.update(move |t| t.shown = s);
        }
    }
}
