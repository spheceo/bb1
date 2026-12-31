//! What the stream window draws over the other computer's screen: "Drop to send to Kenobi" while files are
//! dragged over it, which then shrinks into the transfer's progress in the corner, and ends in a tick.
//!
//! It's one card that changes shape, drawn here into a small picture (premultiplied RGBA), so Linux (SDL)
//! and Windows (a layered window) show exactly the same. `frame` is called while `Frame::moving`, and
//! again when `drag` or `show` changed something. The Mac draws its own (DropOverlay.swift).

use crate::core::files::{Phase, Transfer};
use ab_glyph::{Font, FontVec, GlyphId, PxScale, ScaleFont};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::time::Instant;

/// A transfer as the card shows it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Shown {
    pub id: String,
    pub name: String,
    pub text: String,
    pub fraction: f32,
    pub incoming: bool,
    /// None: still going. Some(false): it failed.
    pub done: Option<bool>,
}

impl Shown {
    /// The ones worth showing, newest first: all that are still going, and the last few that ended.
    pub fn list(all: &[Transfer]) -> Vec<Shown> {
        let mut ended = 0;
        let worth = |t: &&Transfer| {
            ended += t.over() as u32;
            t.phase != Phase::Cancelled && (!t.over() || ended <= 5)
        };
        all.iter().filter(worth).map(Shown::of).collect()
    }

    fn of(t: &Transfer) -> Shown {
        let done = match t.phase {
            Phase::Waiting | Phase::Moving => None,
            Phase::Done => Some(true),
            _ => Some(false),
        };
        // The peer's on screen already: what matters is how far it is.
        let text = if t.phase == Phase::Moving { t.progress() } else { t.status() };
        Shown { id: t.id.clone(), name: t.name.clone(), text, fraction: t.fraction() as f32, incoming: t.incoming, done }
    }
}

/// The card's picture and where it goes, in the window's pixels.
pub struct Frame<'a> {
    /// How much to darken the other computer's screen (0…1).
    pub dim: f32,
    /// Something's still moving: ask again for the next frame.
    pub moving: bool,
    pub x: i32,
    pub y: i32,
    pub w: usize,
    pub h: usize,
    /// Premultiplied; empty when there's nothing to show.
    pub rgba: &'a [u8],
}

/// How long the card says everything before it shrinks to its ring, and how long the end stays.
const SPELLED_OUT: f32 = 4.0;
const DONE_FOR: f32 = 3.0;
const FAILED_FOR: f32 = 8.0;

const WARN: [f32; 3] = [1.0, 0.62, 0.35];

pub struct Overlay {
    font: Option<FontVec>,
    /// Files hang over the window: who they'd go to.
    drop: Option<String>,
    drop_name: String,
    transfer: Option<Shown>,
    /// Its state began, and the ones that ended and had their turn.
    since: Instant,
    seen: HashSet<String>,
    first: bool,
    last: Instant,
    /// Where the card is now: centre, size, radius (px); how visible, and how much each content is.
    at: Option<[f32; 5]>,
    alpha: f32,
    card: f32,
    words: f32,
    tick: f32,
    fraction: f32,
    dim: f32,
    clock: f32,
    pixels: Vec<u8>,
}

impl Default for Overlay {
    fn default() -> Self {
        Overlay {
            font: load_font(),
            drop: None,
            drop_name: String::new(),
            transfer: None,
            since: Instant::now(),
            seen: HashSet::new(),
            first: true,
            last: Instant::now(),
            at: None,
            alpha: 0.0,
            card: 0.0,
            words: 0.0,
            tick: 0.0,
            fraction: 0.0,
            dim: 0.0,
            clock: 0.0,
            pixels: Vec::new(),
        }
    }
}

impl Overlay {
    /// Files are dragged over the window (Some: who they'd go to), or left it.
    pub fn drag(&mut self, to: Option<&str>) {
        if let Some(to) = to {
            self.drop_name = to.to_string();
        }
        self.drop = to.map(str::to_string);
    }

    /// How the transfers are doing (`Shown::list`). Returns whether there's something new to draw.
    pub fn show(&mut self, all: Vec<Shown>) -> bool {
        // Those that ended before this window opened aren't news.
        if std::mem::take(&mut self.first) {
            self.seen.extend(all.iter().filter(|t| t.done.is_some()).map(|t| t.id.clone()));
        }
        let news = |t: &Shown| t.done.is_none() || !self.seen.contains(&t.id);
        let going = all.iter().position(|t| t.done.is_none());
        let here = self.transfer.as_ref().and_then(|now| all.iter().position(|t| t.id == now.id && news(t)));
        // One that ends says so before another gets its place, unless that one's newer.
        let pick = here.filter(|&i| all[i].done.is_some() && going.is_none_or(|g| g > i)).or(going).or(all.iter().position(news));
        // The others had their chance: they don't come up later.
        self.seen.extend(all.iter().enumerate().filter(|(i, t)| t.done.is_some() && Some(*i) != pick).map(|(_, t)| t.id.clone()));
        let t = pick.map(|i| all[i].clone());
        if t == self.transfer {
            return false;
        }
        let same = matches!((&t, &self.transfer), (Some(a), Some(b)) if a.id == b.id && a.done == b.done);
        if !same && t.is_some() {
            self.since = Instant::now();
            if self.transfer.as_ref().map(|x| &x.id) != t.as_ref().map(|x| &x.id) {
                self.fraction = 0.0;
                self.tick = 0.0;
            }
        }
        if t.is_some() || self.transfer.as_ref().is_some_and(|t| t.done.is_none()) {
            self.transfer = t;
        }
        true
    }

    /// Draws the card for a window of `width`×`height` pixels, `scale` pixels to a point.
    pub fn frame(&mut self, width: u32, height: u32, scale: f32) -> Frame<'_> {
        let dt = self.last.elapsed().as_secs_f32().min(0.05);
        self.last = Instant::now();
        self.step(dt, self.since.elapsed().as_secs_f32(), width as f32, height as f32, scale)
    }

    fn step(&mut self, dt: f32, age: f32, width: f32, height: f32, s: f32) -> Frame<'_> {
        self.clock += dt;
        // An ended one goes away after a while.
        if let Some(t) = &self.transfer
            && t.done.is_some_and(|ok| age > if ok { DONE_FOR } else { FAILED_FOR })
            && self.alpha < 0.01
        {
            self.seen.insert(t.id.clone());
            self.transfer = None;
        }
        let leaving = self.transfer.as_ref().is_none_or(|t| t.done.is_some_and(|ok| age > if ok { DONE_FOR } else { FAILED_FOR }));
        let dropping = self.drop.is_some();
        let (done, spelled) = match &self.transfer {
            Some(t) => (t.done, t.done.is_some() || age < SPELLED_OUT),
            None => (None, false),
        };

        // Where it wants to be.
        let title = format!("Drop to send to {}", self.drop_name);
        let max = width / s - 40.0;
        let card = [width / 2.0, height / 2.0, (self.measure(&title, 16.0) + 72.0).clamp(240.0, max.max(120.0)) * s, 148.0 * s, 26.0 * s];
        let pill = {
            let words = self.transfer.as_ref().map(|t| self.measure(&t.name, 13.5).max(self.measure(&t.text, 12.0))).unwrap_or(0.0).min(if done == Some(false) { 380.0 } else { 260.0 }).min(max - 84.0);
            let (w, h) = if spelled { (64.0 + words + 20.0, 60.0) } else { (48.0, 48.0) };
            let r = if spelled { 20.0 } else { 24.0 };
            [width - (20.0 + w / 2.0) * s, height - (20.0 + h / 2.0) * s, w * s, h * s, r * s]
        };
        let shown = dropping || !leaving;
        let as_card = dropping || (self.transfer.is_none() && self.card > 0.5);
        let wanted = if as_card { card } else { pill };
        // It comes up a little smaller than it is, and goes the same way.
        let small = |r: [f32; 5]| [r[0], r[1], r[2] * 0.9, r[3] * 0.9, r[4] * 0.9];
        let at = self.at.get_or_insert(small(wanted));
        if self.alpha < 0.01 && shown {
            *at = small(wanted);
        }
        let goal = if shown { wanted } else { small(wanted) };
        let near = |k: f32| 1.0 - (-k * dt).exp();
        let mut moving = shown && (dropping || self.transfer.as_ref().is_some_and(|t| t.done.is_none())); // the arrow bobs, the ring fills
        let mut ease = |v: &mut f32, to: f32, k: f32, close: f32| {
            *v += (to - *v) * near(k);
            if (to - *v).abs() < close {
                *v = to;
            } else {
                moving = true;
            }
        };
        for (v, to) in at.iter_mut().zip(goal) {
            ease(v, to, 13.0, 0.3);
        }
        let b = |on: bool| on as u8 as f32;
        ease(&mut self.alpha, b(shown), if shown { 20.0 } else { 12.0 }, 0.004);
        ease(&mut self.card, b(as_card), 16.0, 0.004);
        ease(&mut self.words, b(spelled), 14.0, 0.004);
        ease(&mut self.dim, 0.5 * b(dropping), 12.0, 0.002);
        ease(&mut self.tick, b(done.is_some()), 9.0, 0.004);
        let fraction = match &self.transfer {
            Some(t) if t.done == Some(true) => 1.0,
            Some(t) => t.fraction,
            None => self.fraction,
        };
        ease(&mut self.fraction, fraction, 8.0, 0.001);
        if done.is_some() && !leaving {
            moving = true; // counting down to leave
        }
        let at = self.at.unwrap();
        if self.alpha < 0.01 {
            self.at = None;
            return Frame { dim: self.dim, moving, x: 0, y: 0, w: 0, h: 0, rgba: &[] };
        }
        let (w, h) = (at[2].ceil().max(8.0) as usize, at[3].ceil().max(8.0) as usize);
        let pixels = std::mem::take(&mut self.pixels);
        let mut c = Canvas::new(pixels, w, h);
        self.draw(&mut c, at[4], s, &title);
        self.pixels = c.finish(self.alpha);
        Frame { dim: self.dim, moving, x: (at[0] - w as f32 / 2.0).round() as i32, y: (at[1] - h as f32 / 2.0).round() as i32, w, h, rgba: &self.pixels }
    }

    fn draw(&self, c: &mut Canvas, radius: f32, s: f32, title: &str) {
        let (w, h) = (c.w as f32, c.h as f32);
        let white = [1.0, 1.0, 1.0];
        let r = radius.min(w / 2.0).min(h / 2.0);
        c.shape([0.0, 0.0, w, h], [0.086, 0.09, 0.105], 0.94, |x, y| rounded(x, y, w, h, r));
        c.shape([0.0, 0.0, w, h], white, 0.14, |x, y| (rounded(x, y, w, h, r) + 0.5 * s).abs() - 0.5 * s);

        // "Drop to send to Kenobi", with an arrow that keeps pointing down.
        if self.card > 0.01 {
            let a = self.card;
            let (cx, cy) = (w / 2.0, h / 2.0 - 18.0 * s);
            let bob = (self.clock * 5.0).sin() * 2.5 * s;
            c.shape(around(cx, cy, 25.0 * s), white, a, |x, y| (x - cx).hypot(y - cy) - 24.0 * s);
            let ink = [0.043, 0.043, 0.047];
            arrow(c, cx, cy + bob, 9.0 * s, 1.5 * s, ink, a, true);
            self.text(c, title, w / 2.0, h / 2.0 + 40.0 * s, 16.0, s, white, a, w - 40.0 * s, true);
        }

        let Some(t) = &self.transfer else { return };
        let a = 1.0 - self.card;
        if a < 0.01 {
            return;
        }
        // The ring: how far it is, then a disc with a tick.
        let failed = t.done == Some(false);
        let ink = if failed { WARN } else { white };
        let (cx, cy) = ((12.0 * self.words + 24.0) * s - 2.0 * s * self.words, h / 2.0);
        let ring = 14.0 * s;
        let thick = 1.4 * s;
        let box_ = around(cx, cy, ring + 4.0 * s);
        c.shape(box_, ink, 0.22 * a, |x, y| ((x - cx).hypot(y - cy) - ring).abs() - thick);
        let sweep = self.fraction.clamp(0.02, 1.0) * std::f32::consts::TAU;
        let end = (cx + ring * sweep.sin(), cy - ring * sweep.cos());
        c.shape(box_, ink, a, |x, y| {
            let (dx, dy) = (x - cx, y - cy);
            let angle = dx.atan2(-dy).rem_euclid(std::f32::consts::TAU);
            if angle <= sweep {
                (dx.hypot(dy) - ring).abs() - thick
            } else {
                dx.hypot(dy + ring).min((x - end.0).hypot(y - end.1)) - thick
            }
        });
        let k = self.tick;
        if k < 0.99 {
            arrow(c, cx, cy, 5.5 * s, 1.2 * s, white, a * (1.0 - k * 2.0).max(0.0), t.incoming);
        }
        if k > 0.01 {
            c.shape(box_, ink, a * k, |x, y| (x - cx).hypot(y - cy) - (ring + thick) * (0.5 + 0.5 * k));
            let dark = [0.043, 0.043, 0.047];
            if failed {
                c.line((cx, cy - 6.0 * s), (cx, cy + 1.5 * s), 1.4 * s, dark, a * k);
                c.line((cx, cy + 6.0 * s), (cx, cy + 6.1 * s), 1.6 * s, dark, a * k);
            } else {
                // Drawn as a pen would: the short stroke, then the long one.
                let p = [(-5.6, 0.4), (-1.8, 4.2), (5.8, -4.0)].map(|(x, y)| (cx + x * s, cy + y * s));
                let part = |a: (f32, f32), b: (f32, f32), t: f32| (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t);
                let (one, two) = (((k - 0.35) / 0.2).clamp(0.0, 1.0), ((k - 0.55) / 0.4).clamp(0.0, 1.0));
                if one > 0.0 {
                    c.line(p[0], part(p[0], p[1], one), 1.4 * s, dark, a);
                }
                if two > 0.0 {
                    c.line(p[1], part(p[1], p[2], two), 1.4 * s, dark, a);
                }
            }
        }
        let a = a * self.words;
        if a > 0.01 {
            let x = 64.0 * s;
            let room = w - x - 16.0 * s;
            self.text(c, &t.name, x, h / 2.0 - 4.5 * s, 13.5, s, white, a, room, false);
            self.text(c, &t.text, x, h / 2.0 + 13.5 * s, 12.0, s, if failed { WARN } else { white }, a * if failed { 1.0 } else { 0.62 }, room, false);
        }
    }

    /// Points wide, at a size in points.
    fn measure(&self, text: &str, size: f32) -> f32 {
        let Some(font) = &self.font else { return 0.0 };
        let f = font.as_scaled(px(font, size));
        text.chars().map(|ch| f.h_advance(f.glyph_id(ch))).sum()
    }

    /// `y`: the baseline.
    #[allow(clippy::too_many_arguments)]
    fn text(&self, c: &mut Canvas, text: &str, x: f32, y: f32, size: f32, s: f32, color: [f32; 3], alpha: f32, room: f32, centered: bool) {
        let Some(font) = &self.font else { return };
        let f = font.as_scaled(px(font, size * s));
        let mut glyphs: Vec<(GlyphId, f32)> = Vec::new();
        let mut width = 0.0;
        let dots = f.glyph_id('…');
        for ch in text.chars() {
            let id = f.glyph_id(ch);
            if id.0 == 0 {
                continue; // not in this font: better left out than a box
            }
            width += f.h_advance(id);
            glyphs.push((id, f.h_advance(id)));
        }
        if width > room {
            let end = f.h_advance(dots);
            while width + end > room {
                let Some((_, a)) = glyphs.pop() else { return };
                width -= a;
            }
            glyphs.push((dots, end));
            width += end;
        }
        let mut pen = if centered { x - width / 2.0 } else { x };
        for (id, advance) in glyphs {
            if let Some(o) = font.outline_glyph(id.with_scale_and_position(px(font, size * s), ab_glyph::point(pen, y))) {
                let b = o.px_bounds();
                o.draw(|gx, gy, cover| c.dot(b.min.x as i32 + gx as i32, b.min.y as i32 + gy as i32, color, cover * alpha));
            }
            pen += advance;
        }
    }
}

/// `size` as people mean it (the em), where ab_glyph wants the height of a line.
fn px(font: &FontVec, size: f32) -> PxScale {
    let em = font.units_per_em().unwrap_or(1000.0);
    PxScale::from(size * font.height_unscaled() / em)
}

/// This computer's usual font.
fn load_font() -> Option<FontVec> {
    let (path, index) = if cfg!(windows) {
        let fonts = std::env::var("WINDIR").unwrap_or_else(|_| r"C:\Windows".into()) + r"\Fonts\";
        let file = ["seguisb.ttf", "segoeui.ttf", "arial.ttf"].iter().map(|f| fonts.clone() + f).find(|f| std::path::Path::new(f).exists())?;
        (file, 0)
    } else {
        let out = std::process::Command::new("fc-match").args(["--format=%{file}|%{index}", "sans-serif:semibold"]).output().ok()?;
        let line = String::from_utf8(out.stdout).ok()?;
        let (file, index) = line.trim().split_once('|')?;
        // The high half says which style of a variable font.
        (file.to_string(), index.parse::<u32>().unwrap_or(0) & 0xFFFF)
    };
    FontVec::try_from_vec_and_index(std::fs::read(path).ok()?, index).ok()
}

// MARK: Drawing: shapes are how far a point is outside them (px)

fn rounded(x: f32, y: f32, w: f32, h: f32, r: f32) -> f32 {
    let (dx, dy) = ((x - w / 2.0).abs() - (w / 2.0 - r), (y - h / 2.0).abs() - (h / 2.0 - r));
    dx.max(0.0).hypot(dy.max(0.0)) + dx.max(dy).min(0.0) - r
}

fn around(x: f32, y: f32, r: f32) -> [f32; 4] {
    [x - r, y - r, x + r, y + r]
}

#[allow(clippy::too_many_arguments)]
fn arrow(c: &mut Canvas, cx: f32, cy: f32, size: f32, thick: f32, color: [f32; 3], alpha: f32, down: bool) {
    let d = if down { 1.0 } else { -1.0 };
    let tip = (cx, cy + size * d);
    let side = |x: f32| (cx + x * size * 0.8, cy + size * 0.2 * d);
    c.polyline(&[(cx, cy - size * d), tip], &[side(-1.0), tip, side(1.0)], thick, color, alpha);
}

fn to_segment(x: f32, y: f32, a: (f32, f32), b: (f32, f32)) -> f32 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let t = (((x - a.0) * dx + (y - a.1) * dy) / (dx * dx + dy * dy).max(1e-6)).clamp(0.0, 1.0);
    (x - a.0 - dx * t).hypot(y - a.1 - dy * t)
}

struct Canvas {
    w: usize,
    h: usize,
    /// Premultiplied, 0…1.
    p: Vec<[f32; 4]>,
    out: Vec<u8>,
}

impl Canvas {
    fn new(out: Vec<u8>, w: usize, h: usize) -> Canvas {
        Canvas { w, h, p: vec![[0.0; 4]; w * h], out }
    }

    fn dot(&mut self, x: i32, y: i32, color: [f32; 3], a: f32) {
        if x < 0 || y < 0 || x as usize >= self.w || y as usize >= self.h || a <= 0.0 {
            return;
        }
        let a = a.min(1.0);
        let p = &mut self.p[y as usize * self.w + x as usize];
        for i in 0..3 {
            p[i] = color[i] * a + p[i] * (1.0 - a);
        }
        p[3] = a + p[3] * (1.0 - a);
    }

    fn shape(&mut self, [x0, y0, x1, y1]: [f32; 4], color: [f32; 3], alpha: f32, outside: impl Fn(f32, f32) -> f32) {
        for y in (y0.floor().max(0.0) as i32)..(y1.ceil().min(self.h as f32) as i32) {
            for x in (x0.floor().max(0.0) as i32)..(x1.ceil().min(self.w as f32) as i32) {
                let cover = (0.5 - outside(x as f32 + 0.5, y as f32 + 0.5)).clamp(0.0, 1.0);
                self.dot(x, y, color, cover * alpha);
            }
        }
    }

    fn line(&mut self, a: (f32, f32), b: (f32, f32), thick: f32, color: [f32; 3], alpha: f32) {
        self.polyline(&[a, b], &[], thick, color, alpha);
    }

    /// One shape out of both, so they don't show where they cross.
    fn polyline(&mut self, one: &[(f32, f32)], two: &[(f32, f32)], thick: f32, color: [f32; 3], alpha: f32) {
        let all = || one.iter().chain(two);
        let by = |f: fn(&(f32, f32)) -> f32| (all().map(f).fold(f32::MAX, f32::min) - thick - 1.0, all().map(f).fold(f32::MIN, f32::max) + thick + 1.0);
        let ((x0, x1), (y0, y1)) = (by(|p| p.0), by(|p| p.1));
        self.shape([x0, y0, x1, y1], color, alpha, |x, y| {
            let d = one.windows(2).chain(two.windows(2)).map(|s| to_segment(x, y, s[0], s[1])).fold(f32::MAX, f32::min);
            d - thick
        });
    }

    fn finish(mut self, alpha: f32) -> Vec<u8> {
        self.out.clear();
        self.out.extend(self.p.iter().flat_map(|p| p.map(|v| (v * alpha * 255.0 + 0.5) as u8)));
        self.out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shown(id: &str, fraction: f32, done: Option<bool>) -> Shown {
        Shown { id: id.into(), name: "Holiday in Cape Town, final cut.mov".into(), text: "1.8 of 4.2 GB, 2 min left".into(), fraction, incoming: false, done }
    }

    /// Runs it for `secs` and returns the last frame's rectangle.
    fn run(o: &mut Overlay, from: f32, secs: f32) -> (i32, i32, usize, usize, bool) {
        let mut t = 0.0;
        loop {
            let f = o.step(1.0 / 60.0, from + t, 1600.0, 1000.0, 2.0);
            t += 1.0 / 60.0;
            if t >= secs {
                assert_eq!(f.rgba.len(), f.w * f.h * 4);
                return (f.x, f.y, f.w, f.h, f.moving);
            }
        }
    }

    #[test]
    fn from_a_card_to_a_tick_and_away() {
        let mut o = Overlay::default();
        assert_eq!(run(&mut o, 0.0, 0.1), (0, 0, 0, 0, false));
        o.drag(Some("Kenobi"));
        let (x, y, w, h, _) = run(&mut o, 0.0, 1.0);
        assert!((x + w as i32 / 2 - 800).abs() < 3 && (y + h as i32 / 2 - 500).abs() < 3, "in the middle");
        o.drag(None);
        o.show(vec![shown("a", 0.1, None)]);
        let (x, _, wide, _, _) = run(&mut o, 0.0, 2.0);
        assert!((x + wide as i32 - 1560).abs() < 3, "in the corner");
        let (_, _, ring, _, _) = run(&mut o, 5.0, 2.0);
        assert!(ring < wide / 2, "only its ring after a while");
        o.show(vec![shown("a", 1.0, Some(true))]);
        assert!(run(&mut o, 0.0, 1.0).2 > ring);
        assert_eq!(run(&mut o, 4.0, 2.0).2, 0, "gone");
        // Still in the list, but it had its turn.
        o.show(vec![shown("a", 1.0, Some(true))]);
        assert_eq!(run(&mut o, 0.0, 1.0), (0, 0, 0, 0, false));
    }

    #[test]
    fn what_ended_before_isnt_news() {
        let mut o = Overlay::default();
        o.show(vec![shown("a", 1.0, Some(true))]);
        assert_eq!(run(&mut o, 0.0, 1.0).2, 0);
        o.show(vec![shown("b", 1.0, Some(true)), shown("a", 1.0, Some(true))]);
        assert!(run(&mut o, 0.0, 1.0).2 > 0);
    }

    #[test]
    fn two_at_once_both_say_they_ended() {
        let on = |o: &Overlay| o.transfer.as_ref().map(|t| (t.id.clone(), t.done));
        let mut o = Overlay::default();
        o.show(vec![shown("big", 0.1, None)]);
        o.show(vec![shown("small", 0.1, None), shown("big", 0.2, None)]);
        assert_eq!(on(&o), Some(("small".into(), None)), "the newest");
        o.show(vec![shown("small", 1.0, Some(true)), shown("big", 0.3, None)]);
        assert_eq!(on(&o), Some(("small".into(), Some(true))));
        run(&mut o, 4.0, 2.0);
        o.show(vec![shown("small", 1.0, Some(true)), shown("big", 0.4, None)]);
        assert_eq!(on(&o), Some(("big".into(), None)));
        o.show(vec![shown("small", 1.0, Some(true)), shown("big", 1.0, Some(true))]);
        assert_eq!(on(&o), Some(("big".into(), Some(true))));
        run(&mut o, 4.0, 2.0);
        o.show(vec![shown("small", 1.0, Some(true)), shown("big", 1.0, Some(true))]);
        assert_eq!(on(&o), None);
    }

    /// BB1_OVERLAY_PNG=folder cargo test overlay: writes the card's looks there.
    #[test]
    fn pictures() {
        let Ok(dir) = std::env::var("BB1_OVERLAY_PNG") else { return };
        let mut o = Overlay::default();
        let save = |o: &Overlay, w: usize, name: &str| {
            let file = std::fs::File::create(format!("{dir}/{name}.png")).unwrap();
            let mut e = png::Encoder::new(file, w as u32, (o.pixels.len() / 4 / w) as u32);
            e.set_color(png::ColorType::Rgba);
            let plain: Vec<u8> = o.pixels.chunks(4).flat_map(|p| [0, 1, 2, 3].map(|i| if i == 3 { p[3] } else { (p[i] as u32 * 255 / p[3].max(1) as u32) as u8 })).collect();
            e.write_header().unwrap().write_image_data(&plain).unwrap();
        };
        o.drag(Some("Kenobi"));
        let w = run(&mut o, 0.0, 1.0).2;
        save(&o, w, "1-drop");
        o.drag(None);
        o.show(vec![shown("a", 0.42, None)]);
        let w = run(&mut o, 0.0, 0.12).2;
        save(&o, w, "2-between");
        let w = run(&mut o, 0.1, 2.0).2;
        save(&o, w, "3-going");
        let w = run(&mut o, 5.0, 2.0).2;
        save(&o, w, "4-ring");
        o.show(vec![Shown { text: "Sent to Kenobi".into(), ..shown("a", 1.0, Some(true)) }]);
        let w = run(&mut o, 0.0, 1.0).2;
        save(&o, w, "5-done");
        o.show(vec![Shown { text: "There isn't enough room: it needs 4.2 GB, and 1 GB is free".into(), ..shown("b", 0.4, Some(false)) }]);
        let w = run(&mut o, 0.0, 1.0).2;
        save(&o, w, "6-failed");
    }
}
