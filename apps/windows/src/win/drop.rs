//! Files dragged onto the stream window go to the computer it shows. The card that says so, and how they're
//! doing (core/overlay.rs), is a window of its own over the picture: see-through to the mouse, so the video
//! underneath is left alone. Another one, plain black, darkens the picture while files hang over it.
//! UI thread only.

use crate::core::overlay::{Overlay, Shown};
use crate::logi;
use std::cell::{Cell, RefCell};
use std::ffi::OsString;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::Com::{DVASPECT_CONTENT, FORMATETC, IDataObject, TYMED_HGLOBAL};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Ole::*;
use windows::Win32::System::SystemServices::MODIFIERKEYS_FLAGS;
use windows::Win32::UI::Shell::{DragQueryFileW, HDROP};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{implement, w};

pub const TIMER_CARD: usize = 5;

struct Card {
    owner: HWND,
    card: HWND,
    shade: HWND,
    overlay: Overlay,
    /// What's on screen: how dark, and whether the card shows.
    dim: u8,
    visible: bool,
    animating: bool,
    _target: Option<IDropTarget>,
}

thread_local! {
    static CARD: RefCell<Option<Card>> = const { RefCell::new(None) };
}

/// The stream window opened: take drops, and be ready to draw.
pub fn attach(owner: HWND) {
    unsafe {
        let instance = GetModuleHandleW(None).unwrap_or_default();
        let class = WNDCLASSW { lpfnWndProc: Some(wndproc), hInstance: instance.into(), hbrBackground: HBRUSH(GetStockObject(BLACK_BRUSH).0), lpszClassName: w!("bb1Card"), ..Default::default() };
        RegisterClassW(&class);
        // Owned by the stream window: in front of it, minimized and destroyed with it.
        let make = || {
            CreateWindowExW(WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, w!("bb1Card"), w!(""), WS_POPUP, 0, 0, 1, 1, Some(owner), None, Some(instance.into()), None)
        };
        let (Ok(shade), Ok(card)) = (make(), make()) else { return logi!("drop: couldn't make the card's windows") };
        let target: IDropTarget = Target { owner, files: Cell::new(false) }.into();
        let registered = RegisterDragDrop(owner, &target);
        if let Err(e) = &registered {
            logi!("drop: the stream window can't take files: {e}");
        }
        let c = Card { owner, card, shade, overlay: Overlay::default(), dim: 0, visible: false, animating: false, _target: registered.is_ok().then_some(target) };
        CARD.with(|x| *x.borrow_mut() = Some(c));
    }
}

/// Before the stream window's destroyed.
pub fn detach() {
    if let Some(c) = CARD.with(|x| x.borrow_mut().take()) {
        unsafe {
            let _ = KillTimer(Some(c.owner), TIMER_CARD);
            let _ = RevokeDragDrop(c.owner);
        }
    }
}

/// How the transfers are doing.
pub fn show(t: Vec<Shown>) {
    let animate = CARD.with(|x| x.borrow_mut().as_mut().is_some_and(|c| c.overlay.show(t)));
    if animate {
        start();
    }
}

fn drag(to: Option<&str>) {
    CARD.with(|x| {
        if let Some(c) = x.borrow_mut().as_mut() {
            c.overlay.drag(to);
        }
    });
    start();
}

/// Draw until it's still.
fn start() {
    let Some(owner) = CARD.with(|x| x.borrow_mut().as_mut().and_then(|c| (!std::mem::replace(&mut c.animating, true)).then_some(c.owner))) else { return };
    unsafe {
        SetTimer(Some(owner), TIMER_CARD, 15, None);
    }
}

/// The window moved or changed size: the card goes with it.
pub fn moved() {
    if CARD.with(|x| x.try_borrow().is_ok_and(|c| c.as_ref().is_some_and(|c| c.visible || c.dim > 0))) {
        draw();
    }
}

/// TIMER_CARD, on the stream window.
pub fn draw() {
    // Out of the cell meanwhile: moving windows can call straight back into `moved`.
    let Some(mut c) = CARD.with(|x| x.try_borrow_mut().ok().and_then(|mut x| x.take())) else { return };
    unsafe {
        let mut rc = RECT::default();
        let _ = GetClientRect(c.owner, &mut rc);
        let mut at = POINT::default();
        let _ = ClientToScreen(c.owner, &mut at);
        let scale = crate::win::util::dpi(c.owner) as f32 / 96.0;
        let f = c.overlay.frame(rc.right.max(1) as u32, rc.bottom.max(1) as u32, scale);
        let up = IsWindowVisible(c.owner).as_bool() && !IsIconic(c.owner).as_bool();

        let dim = if up { (f.dim.clamp(0.0, 1.0) * 255.0) as u8 } else { 0 };
        if dim > 0 {
            let _ = SetLayeredWindowAttributes(c.shade, COLORREF(0), dim, LWA_ALPHA);
            let _ = SetWindowPos(c.shade, Some(c.card), at.x, at.y, rc.right, rc.bottom, SWP_NOACTIVATE | SWP_SHOWWINDOW);
        } else if c.dim > 0 {
            let _ = ShowWindow(c.shade, SW_HIDE);
        }
        c.dim = dim;

        let visible = up && !f.rgba.is_empty() && f.w > 0 && f.h > 0;
        if visible {
            paint(c.card, f.rgba, f.w, f.h, POINT { x: at.x + f.x, y: at.y + f.y });
            if !c.visible {
                let _ = ShowWindow(c.card, SW_SHOWNOACTIVATE);
            }
        } else if c.visible {
            let _ = ShowWindow(c.card, SW_HIDE);
        }
        c.visible = visible;
        if !f.moving {
            c.animating = false;
            let _ = KillTimer(Some(c.owner), TIMER_CARD);
        }
    }
    CARD.with(|x| {
        if let Ok(mut x) = x.try_borrow_mut() {
            *x = Some(c);
        }
    });
}

/// Puts a premultiplied RGBA picture on screen as the whole of a layered window.
unsafe fn paint(hwnd: HWND, rgba: &[u8], w: usize, h: usize, at: POINT) {
    unsafe {
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w as i32,
                biHeight: -(h as i32), // from the top
                biPlanes: 1,
                biBitCount: 32,
                ..Default::default()
            },
            ..Default::default()
        };
        let dc = CreateCompatibleDC(None);
        let mut bits = std::ptr::null_mut();
        if let Ok(bitmap) = CreateDIBSection(Some(dc), &info, DIB_RGB_COLORS, &mut bits, None, 0) {
            let out = std::slice::from_raw_parts_mut(bits as *mut u8, w * h * 4);
            for (o, i) in out.chunks_exact_mut(4).zip(rgba.chunks_exact(4)) {
                o.copy_from_slice(&[i[2], i[1], i[0], i[3]]);
            }
            let old = SelectObject(dc, bitmap.into());
            let blend = BLENDFUNCTION { BlendOp: AC_SRC_OVER as u8, BlendFlags: 0, SourceConstantAlpha: 255, AlphaFormat: AC_SRC_ALPHA as u8 };
            let _ = UpdateLayeredWindow(hwnd, None, Some(&at), Some(&SIZE { cx: w as i32, cy: h as i32 }), Some(dc), Some(&POINT::default()), COLORREF(0), Some(&blend), ULW_ALPHA);
            SelectObject(dc, old);
            let _ = DeleteObject(bitmap.into());
        }
        let _ = DeleteDC(dc);
    }
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
}

// MARK: Drops

#[implement(IDropTarget)]
struct Target {
    owner: HWND,
    /// What's over the window is files, and they have somewhere to go.
    files: Cell<bool>,
}

const FILES: FORMATETC = FORMATETC { cfFormat: CF_HDROP.0, ptd: std::ptr::null_mut(), dwAspect: DVASPECT_CONTENT.0, lindex: -1, tymed: TYMED_HGLOBAL.0 as u32 };

impl Target_Impl {
    fn effect(&self) -> DROPEFFECT {
        if self.files.get() { DROPEFFECT_COPY } else { DROPEFFECT_NONE }
    }
}

#[allow(non_snake_case)]
impl IDropTarget_Impl for Target_Impl {
    fn DragEnter(&self, data: windows_core::Ref<'_, IDataObject>, _keys: MODIFIERKEYS_FLAGS, _at: &POINTL, effect: *mut DROPEFFECT) -> windows_core::Result<()> {
        let to = crate::win::stream::sends_to();
        let files = data.as_ref().is_some_and(|d| unsafe { d.QueryGetData(&FILES) } == S_OK);
        self.files.set(files && to.is_some());
        if self.files.get() {
            drag(to.map(|t| t.1).as_deref());
        }
        unsafe { *effect = self.effect() };
        Ok(())
    }

    fn DragOver(&self, _keys: MODIFIERKEYS_FLAGS, _at: &POINTL, effect: *mut DROPEFFECT) -> windows_core::Result<()> {
        unsafe { *effect = self.effect() };
        Ok(())
    }

    fn DragLeave(&self) -> windows_core::Result<()> {
        if self.files.replace(false) {
            drag(None);
        }
        Ok(())
    }

    fn Drop(&self, data: windows_core::Ref<'_, IDataObject>, _keys: MODIFIERKEYS_FLAGS, _at: &POINTL, effect: *mut DROPEFFECT) -> windows_core::Result<()> {
        unsafe { *effect = self.effect() };
        if !self.files.replace(false) {
            return Ok(());
        }
        let paths = data.as_ref().map(paths_in).unwrap_or_default();
        if let Some((address, label)) = crate::win::stream::sends_to() {
            crate::win::files::send_to_host(paths, &address, &label);
        }
        drag(None);
        unsafe {
            let _ = SetForegroundWindow(self.owner);
        }
        Ok(())
    }
}

fn paths_in(data: &IDataObject) -> Vec<PathBuf> {
    unsafe {
        let Ok(mut medium) = data.GetData(&FILES) else { return Vec::new() };
        let drop = HDROP(medium.u.hGlobal.0);
        let count = DragQueryFileW(drop, u32::MAX, None);
        let paths = (0..count)
            .map(|i| {
                let mut name = vec![0u16; DragQueryFileW(drop, i, None) as usize + 1];
                let n = DragQueryFileW(drop, i, Some(&mut name)) as usize;
                PathBuf::from(OsString::from_wide(&name[..n]))
            })
            .collect();
        ReleaseStgMedium(&mut medium);
        paths
    }
}
