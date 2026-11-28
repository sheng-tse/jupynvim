//! The WPE engine (Linux, headless: no display needed). WPE WebKit draws
//! into WPEBackend-fdo's shared memory export: per view an exportable
//! backend sized in CSS pixels (`ceil`), whose buffers are that size times
//! the device scale. Below a scale of 1 WPE WebKit draws nothing at such a
//! device scale (the page's animation frames never run), so there the
//! device scale is 1, the backend is `ceil(css x s)` device pixels a side
//! and the page is zoomed by the scale (`scaling`): its viewport is the
//! backend's side over the zoom, truncated, and the page script gives it
//! the scale as its `devicePixelRatio` and undoes the zoom in a wheel's
//! deltas, as on WebKitGTK. Each export is copied into the view's own buffer and
//! released at once (frame complete sent at once), while the view is live
//! or a snapshot waits; a live view's export also marks the view dirty for
//! the host, so its last export is always followed by a snapshot of it.
//!
//! WPE has no snapshot call, and its latest export can lag the page by a
//! frame. So an exact snapshot (`snapshot`: renders, loads, resizes and
//! captures) syncs on a sentinel (decision 31, `wpe_sync`): the page script
//! shows a 4 CSS px mark in a fresh color at the viewport's bottom right,
//! the engine waits for an export that shows it, hides it, and crops the
//! first export without it, which follows every change the page made
//! before. A page whose CSS hides the mark is synced by toggling the
//! view's height one CSS pixel and back instead: the first export of the
//! original size after that is cropped. A live view's change frames
//! (`snapshot_latest`) crop the latest export at once.
//!
//! Input goes through the family queue of `linux_input`, in device pixels.
//! Runs on the GLib loop of `glib`.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, VecDeque};
use std::ffi::{c_void, CString};
use std::ptr::null_mut;
use std::rc::Rc;
use std::time::{Duration, Instant};

use super::glib::{self, connect, connect_plain, cstr, ViewCore};
use super::linux_input::{key_char, named_keysym, Ack, Family};
use super::wpe_sync::{self, Colors, Mark};
use super::wpe_sys::*;
use super::{Engine, EngineEvent, HostTx, InputEvent, InputKind, LoopKind, PixelFormat, Pixels, Snapshot, ViewId, ViewSpec};
use super::{MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT};
use crate::log::Level;

const TRANSPORT: &str = "(function (h) { return function (m) { h.postMessage(m); }; })(window.webkit.messageHandlers.jupynvim)";

/// Run just before the view's focused state goes: the frame that has the
/// focus blurs its focused element natively and keeps it, so the page is
/// restyled while the view still has the focus (the page script's
/// `_lose`, which `__jnvFocusRepair` turns on; the window's focus then
/// focuses the element again in the page).
const LOSE: &str = "window.jupynvim && jupynvim._lose && jupynvim._lose()";

/// The processes of WPE WebKit (`comm` keeps 15 bytes).
pub const PROCESS_NAMES: &[&str] = &["WPEWebProcess", NETWORK_NAME, "WPEGPUProcess"];
const NETWORK_NAME: &str = "WPENetworkProce";

/// How long the sentinel may take to show, or to go.
const MARK_MS: u64 = 1000;
/// How often a waiting half of the size toggle looks again.
const TOGGLE_MS: u64 = 2000;
/// The longest a snapshot waits for WPE's frames (the host's own job
/// deadline is shorter by default).
const SYNC_CAP_SECS: u64 = 15;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Phase {
    /// The mark in this color is asked for; waiting for an export with it.
    Show([u8; 3]),
    /// It was seen and is asked to go; the first export without it is the
    /// snapshot.
    Hide([u8; 3]),
    /// The height was set one CSS px larger; waiting for an export of
    /// that size.
    Grow,
    /// The height is back; once the page said its viewport has that size
    /// (true), the latest export of the view's size is the snapshot. The
    /// first such export alone is not: WPE before 2.48 draws a resized
    /// view's first frame from its old scene (the taller layout).
    Shrink(bool),
}

/// A mark asked for at the paint before a snapshot (`prepare_snapshot`),
/// drawn in the rendering update that ends the paint: its color, whether
/// the page said it drew it (its `ready`), whether an export showed it,
/// the generation of its timers.
#[derive(Clone, Copy, Debug)]
struct Early {
    color: [u8; 3],
    drawn: bool,
    seen: bool,
    gen: u64,
}

struct Pending {
    token: u64,
    rect: [f64; 4],
    phase: Phase,
    /// When the snapshot was asked for.
    since: Instant,
    /// Bumped at every phase change: a timer for an older phase does
    /// nothing.
    gen: u64,
}

/// One view's exports and the snapshots waiting for them (main thread).
struct Frames {
    w: &'static Wpe,
    core: Rc<ViewCore>,
    /// The exportable backend and its view backend (NULL once destroyed).
    exp: Cell<*mut c_void>,
    wb: Cell<*mut c_void>,
    /// The latest export copied (`w * 4` bytes a row), its size, and
    /// whether it is the latest export (only copied while needed).
    last: RefCell<Vec<u8>>,
    size: Cell<(u32, u32)>,
    current: Cell<bool>,
    exports: Cell<u64>,
    /// The view's size as set on its backend (CSS pixels; device pixels
    /// below a scale of 1), its scale, and the device scale and page zoom
    /// that make it (`scaling`).
    css: Cell<(u32, u32)>,
    scale: Cell<f64>,
    ds: Cell<f64>,
    zoom: Cell<f64>,
    pending: RefCell<VecDeque<Pending>>,
    colors: RefCell<Colors>,
    gens: Cell<u64>,
    /// An export in a format the engine cannot read.
    bad_format: Cell<Option<u32>>,
    early: Cell<Option<Early>>,
    /// The frame complete of the export that showed an early mark, held
    /// back until the snapshot is asked for: the frame after it (the
    /// snapshot's) is then drawn after the request.
    held: Cell<bool>,
}

/// How long an early mark waits for its snapshot, once an export showed
/// it (the page's next frame waits that long at most).
const HOLD_MS: u64 = 200;

static CLIENT: FdoClient =
    FdoClient { export_buffer_resource: None, export_dmabuf_resource: None, export_shm_buffer: Some(export_shm), reserved0: None, reserved1: None };

/// A random start for each view's sentinel colors.
fn seed() -> u32 {
    let mut b = [0u8; 4];
    // SAFETY: the getrandom system call into a 4-byte buffer (the C
    // function is newer than the helper's glibc floor).
    let n = unsafe { libc::syscall(libc::SYS_getrandom, b.as_mut_ptr() as *mut c_void, 4usize, 0u32) };
    if n == 4 {
        u32::from_ne_bytes(b)
    } else {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(1)
    }
}

impl Frames {
    fn keep(&self) -> bool {
        self.core.live.get() || !self.pending.borrow().is_empty() || self.early.get().is_some()
    }

    /// Send the held frame complete, if one is held.
    fn release_frame(&self) {
        if self.held.replace(false) {
            let e = self.exp.get();
            if !e.is_null() {
                // SAFETY: the view's live exportable.
                unsafe { (self.w.fdo.wpe_view_backend_exportable_fdo_dispatch_frame_complete)(e) };
            }
        }
    }

    fn cancel_early(&self) {
        self.early.set(None);
        self.release_frame();
    }

    /// A settle whose snapshot follows: the page shows the mark in the
    /// frame where it measures, so the snapshot waits one frame, not two.
    /// Only on WPE 2.48 and later (`WpeEngine::prepare_snapshot`), where
    /// the page process applies a resize in the same commit as the layout
    /// it causes (`LayerTreeHost::flushLayers`), so every frame of the new
    /// size has the new layout, whatever mark was up before. Before 2.48
    /// the compositor draws the old scene at the new size as soon as the
    /// size comes (`LayerTreeHost::sizeDidChange`), the old viewport's mark
    /// included, and only a mark the page drew after the resize tells a
    /// frame of the new layout: the snapshot's own mark.
    fn prepare(self: &Rc<Self>) {
        self.cancel_early();
        if !self.pending.borrow().is_empty() || self.core.dead.get() {
            return;
        }
        let color = self.colors.borrow_mut().next();
        let gen = self.next_gen();
        self.early.set(Some(Early { color, drawn: false, seen: false, gen }));
        self.run_js(&format!("jupynvim._markOnReady('#{:02x}{:02x}{:02x}')", color[0], color[1], color[2]));
    }

    /// A snapshot asked for: it takes over the early mark (when no export
    /// showed it yet, or its export's frame complete is held, the frame
    /// it takes is drawn after this request); else a sync of its own.
    fn request(self: &Rc<Self>, token: u64, rect: [f64; 4]) {
        let now = Instant::now();
        match self.early.take() {
            Some(e) if self.pending.borrow().is_empty() && (!e.seen || self.held.get()) => {
                let gen = self.next_gen();
                let c = e.color;
                if e.seen {
                    self.pending.borrow_mut().push_back(Pending { token, rect, phase: Phase::Hide(c), since: now, gen });
                    self.run_js("jupynvim._mark(null)");
                    self.release_frame();
                } else {
                    // Its export is still to come (the page's ready, sent
                    // in the update that draws it, often comes first); or
                    // the page never drew it (no ready: the host's own
                    // timer ended the settle), so it is asked for now.
                    self.pending.borrow_mut().push_back(Pending { token, rect, phase: Phase::Show(c), since: now, gen });
                    if !e.drawn {
                        self.run_js(&format!("jupynvim._mark('#{:02x}{:02x}{:02x}', true)", c[0], c[1], c[2]));
                    }
                }
                self.arm(gen, MARK_MS);
            }
            other => {
                if other.is_some() {
                    self.release_frame();
                }
                self.pending.borrow_mut().push_back(Pending { token, rect, phase: Phase::Show([0; 3]), since: now, gen: 0 });
                self.start_front();
            }
        }
    }

    fn run_js(&self, src: &str) {
        let web = self.core.web.get();
        if web.is_null() || self.core.dead.get() {
            return;
        }
        run_js(self.w, web, src);
    }

    /// Whether an export of `w` x `h` is of the view's size now (a resize
    /// reaches the frames a frame or more after it is set).
    fn fits(&self, w: u32, h: u32) -> bool {
        let (cw, ch) = self.css.get();
        self.is_size(w, h, cw, ch)
    }

    /// Whether `w` x `h` device pixels are a backend of `cw` x `ch` at the
    /// view's device scale (within the rounding of a fractional scale).
    fn is_size(&self, w: u32, h: u32, cw: u32, ch: u32) -> bool {
        let s = self.ds.get();
        (w as f64 - cw as f64 * s).abs() <= 1.0 && (h as f64 - ch as f64 * s).abs() <= 1.0
    }

    /// The clip `rect` (CSS px) of the latest copied export, cut in device
    /// pixels (`super::device_clip`). At a fractional scale WPE's frame
    /// truncates `css x s` where a frame rounds it: the frame's last column
    /// or row is then the one the surface ends inside, and repeats its
    /// neighbour.
    fn crop(&self, rect: [f64; 4]) -> Result<Snapshot, String> {
        if let Some(f) = self.bad_format.get() {
            return Err(format!("WPE exported a frame in wl_shm format {f}, which the engine cannot read"));
        }
        let (sw, sh) = self.size.get();
        if self.exports.get() == 0 || sw == 0 {
            return Err("the view has drawn no frame yet".into());
        }
        let last = self.last.borrow();
        if last.len() < sw as usize * sh as usize * 4 {
            return Err(format!("WPE's frame of {sw} x {sh} pixels holds {} bytes", last.len()));
        }
        let clip = super::device_clip(rect, self.scale.get(), (sw, sh)).map_err(|e| format!("WPE's frame: {e}"))?;
        let mut out = vec![0u8; clip.w as usize * clip.h as usize * 4];
        super::copy_clip(&last, sw as usize * 4, &clip, &mut out);
        Ok(Snapshot { width: clip.w, height: clip.h, stride: clip.w * 4, format: PixelFormat::BgraPremul, data: Pixels::Vec(out) })
    }

    fn next_gen(&self) -> u64 {
        let g = self.gens.get() + 1;
        self.gens.set(g);
        g
    }

    /// End the front snapshot with `result` and start the next one.
    fn finish(self: &Rc<Self>, result: Result<Snapshot, String>) {
        let p = self.pending.borrow_mut().pop_front();
        if let Some(p) = p {
            if !self.core.dead.get() {
                self.core.tx.event(EngineEvent::Snapshot { view: self.core.id, token: p.token, result });
            }
        }
        self.start_front();
    }

    /// Phase Show of the front snapshot, when it has not started.
    fn start_front(self: &Rc<Self>) {
        let start = {
            let mut q = self.pending.borrow_mut();
            match q.front_mut() {
                Some(p) if p.gen == 0 => {
                    let c = self.colors.borrow_mut().next();
                    p.phase = Phase::Show(c);
                    p.gen = self.next_gen();
                    Some((c, p.gen))
                }
                _ => None,
            }
        };
        if let Some((c, gen)) = start {
            // Shown for one rendering update: the next one, which follows at
            // once when this frame completes, has no mark.
            self.run_js(&format!("jupynvim._mark('#{:02x}{:02x}{:02x}', true)", c[0], c[1], c[2]));
            self.arm(gen, MARK_MS);
        }
    }

    fn arm(self: &Rc<Self>, gen: u64, ms: u64) {
        let me = self.clone();
        glib::after(self.w.wk.g, ms, move || me.deadline(gen));
    }

    /// A phase's time ran out.
    fn deadline(self: &Rc<Self>, gen: u64) {
        if self.core.dead.get() {
            return;
        }
        let (phase, since) = match self.pending.borrow().front() {
            Some(p) if p.gen == gen => (p.phase, p.since),
            _ => return,
        };
        if since.elapsed() >= Duration::from_secs(SYNC_CAP_SECS) {
            let (cw, ch) = self.css.get();
            if matches!(phase, Phase::Grow | Phase::Shrink(_)) {
                self.set_size(cw, ch);
            }
            return self.finish(Err(format!("WPE drew no frame of the view's size within {SYNC_CAP_SECS} s")));
        }
        // A new view's first frame, and the first frame after a resize, can
        // take seconds (WPE sets up its drawing then): the times below
        // count only once frames of the view's size come.
        let (w, h) = self.size.get();
        let flowing = self.exports.get() > 0 && self.fits(w, h);
        match phase {
            Phase::Show(_) if flowing => {
                // The page's CSS hides the mark: sync by a size toggle.
                log!(Level::Info, "view {}: sentinel not seen; size-toggle sync", self.core.id);
                self.run_js("jupynvim._mark(null)");
                let (cw, ch) = self.css.get();
                let g = self.set_phase(Phase::Grow);
                self.set_size(cw, ch + 1);
                self.arm(g, TOGGLE_MS);
            }
            Phase::Hide(_) if flowing => {
                // The page's own pixels there are the mark's color: the
                // latest export is the page as it is.
                let r = self.crop(self.rect_front());
                self.finish(r);
            }
            Phase::Show(_) | Phase::Hide(_) => self.arm(gen, MARK_MS),
            // The toggle's frames are still to come.
            Phase::Grow | Phase::Shrink(_) => self.arm(gen, TOGGLE_MS),
        }
    }


    /// A page message: `{t:"sized",k}` is this engine's; `{t:"ready"}`
    /// (the host's) says the early mark is in that rendering update.
    fn on_page(self: &Rc<Self>, json: &str) -> bool {
        if json.starts_with("{\"t\":\"sized\"") {
            let k = serde_json::from_str::<serde_json::Value>(json).ok().and_then(|v| v["k"].as_str().and_then(|k| k.parse::<u64>().ok()));
            if let Some(k) = k {
                self.on_sized(k);
            }
            return true;
        }
        if json.starts_with("{\"t\":\"ready\"") {
            if let Some(mut e) = self.early.get() {
                e.drawn = true;
                self.early.set(Some(e));
            }
        }
        false
    }

    /// The page's `{t:"sized",k}`: its viewport has had the view's size
    /// for a whole rendering update, so the latest export (when it is of
    /// that size) has the layout of that size.
    fn on_sized(self: &Rc<Self>, k: u64) {
        let front = self.pending.borrow().front().map(|p| (p.phase, p.gen));
        if front != Some((Phase::Shrink(false), k)) || self.core.dead.get() {
            return;
        }
        let (w, h) = self.size.get();
        if self.current.get() && self.fits(w, h) {
            let r = self.crop(self.rect_front());
            self.finish(r);
        } else {
            let g = self.set_phase(Phase::Shrink(true));
            self.arm(g, TOGGLE_MS);
        }
    }

    fn rect_front(&self) -> [f64; 4] {
        self.pending.borrow().front().map_or([0.0; 4], |p| p.rect)
    }

    fn set_phase(&self, phase: Phase) -> u64 {
        let g = self.next_gen();
        if let Some(p) = self.pending.borrow_mut().front_mut() {
            p.phase = phase;
            p.gen = g;
        }
        g
    }

    fn set_size(&self, cw: u32, ch: u32) {
        let wb = self.wb.get();
        if !wb.is_null() && !self.core.dead.get() {
            // SAFETY: the view's live backend.
            unsafe { (self.w.wpe.wpe_view_backend_dispatch_set_size)(wb, cw.max(1), ch.max(1)) };
        }
    }

    /// The sync step after an export of `w` x `h` was copied.
    fn on_export(self: &Rc<Self>, w: u32, h: u32) {
        let phase = match self.pending.borrow().front() {
            Some(p) if p.gen != 0 => p.phase,
            _ => return,
        };
        if crate::log::enabled(Level::Debug) {
            let since = self.pending.borrow().front().map_or(0.0, |p| p.since.elapsed().as_secs_f64() * 1000.0);
            log!(Level::Debug, "view {}: export {w} x {h} {:.1} ms into the sync ({phase:?})", self.core.id, since);
        }
        match phase {
            Phase::Show(c) => {
                let m = { wpe_sync::state(&self.last.borrow(), w as usize * 4, w, h, self.scale.get(), c) };
                if m == Mark::Seen {
                    // The page hides it by itself in its next rendering
                    // update; the call is for a page whose animation frames
                    // stopped.
                    let g = self.set_phase(Phase::Hide(c));
                    self.run_js("jupynvim._mark(null)");
                    self.arm(g, MARK_MS);
                }
            }
            Phase::Hide(c) => {
                let m = { wpe_sync::state(&self.last.borrow(), w as usize * 4, w, h, self.scale.get(), c) };
                if m != Mark::Seen && self.fits(w, h) {
                    let r = self.crop(self.rect_front());
                    self.finish(r);
                }
            }
            Phase::Grow => {
                let (cw, ch) = self.css.get();
                if self.is_size(w, h, cw, ch + 1) {
                    let g = self.set_phase(Phase::Shrink(false));
                    self.set_size(cw, ch);
                    // The page answers in the second rendering update after
                    // the first one at the view's size, which starts only
                    // after this engine copied the frame of that first
                    // one's layout (see `_sized` in the page script): its
                    // answer may come before or after the frames between,
                    // but never before that one. The frame alone cannot
                    // tell (the frame after a resize may be the old scene),
                    // and a message the page sent once that frame was drawn
                    // can still come before it (another socket).
                    let z = self.zoom.get();
                    self.run_js(&format!("jupynvim._sized({},{},\"{g}\")", viewport_side(cw, z), viewport_side(ch, z)));
                    self.arm(g, TOGGLE_MS);
                }
            }
            Phase::Shrink(true) => {
                if self.fits(w, h) {
                    let r = self.crop(self.rect_front());
                    self.finish(r);
                }
            }
            Phase::Shrink(false) => {}
        }
    }
}

/// `export_shm_buffer` of the fdo client: copy (when needed), release at
/// once, frame complete at once, then the sync step and the live mark.
unsafe extern "C" fn export_shm(data: *mut c_void, buf: *mut c_void) {
    let p = data as *const Frames;
    Rc::increment_strong_count(p);
    let fr = Rc::from_raw(p);
    let w = fr.w;
    let shm = (w.fdo.wpe_fdo_shm_exported_buffer_get_shm_buffer)(buf);
    let mut copied = None;
    if !shm.is_null() && fr.keep() && !fr.core.dead.get() {
        (w.wl.wl_shm_buffer_begin_access)(shm);
        let (bw, bh, stride, fmt) = (
            (w.wl.wl_shm_buffer_get_width)(shm).max(0) as u32,
            (w.wl.wl_shm_buffer_get_height)(shm).max(0) as u32,
            (w.wl.wl_shm_buffer_get_stride)(shm).max(0) as usize,
            (w.wl.wl_shm_buffer_get_format)(shm),
        );
        let src = (w.wl.wl_shm_buffer_get_data)(shm) as *const u8;
        if fmt != WL_SHM_FORMAT_ARGB8888 && fmt != WL_SHM_FORMAT_XRGB8888 {
            fr.bad_format.set(Some(fmt));
        } else if !src.is_null() && stride >= bw as usize * 4 {
            fr.bad_format.set(None);
            let row = bw as usize * 4;
            let mut last = fr.last.borrow_mut();
            last.resize(row * bh as usize, 0);
            for y in 0..bh as usize {
                std::ptr::copy_nonoverlapping(src.add(y * stride), last.as_mut_ptr().add(y * row), row);
            }
            if fmt == WL_SHM_FORMAT_XRGB8888 {
                for a in last.iter_mut().skip(3).step_by(4) {
                    *a = 255;
                }
            }
            copied = Some((bw, bh));
        }
        (w.wl.wl_shm_buffer_end_access)(shm);
    }
    // An early mark this export shows: its frame complete waits for the
    // snapshot (at most HOLD_MS), and the mark is asked to go now, so the
    // commit of the resize before the snapshot (which comes with its
    // layout on the versions that make early marks) has none: the first
    // frame after the hold is then the snapshot's. Any frame after this
    // one is of the settled document.
    let mut hold = false;
    if let (Some(mut early), Some((bw, bh))) = (fr.early.get(), copied) {
        if !early.seen && wpe_sync::state(&fr.last.borrow(), bw as usize * 4, bw, bh, fr.scale.get(), early.color) == Mark::Seen {
            early.seen = true;
            fr.early.set(Some(early));
            hold = true;
            fr.run_js("jupynvim._mark(null)");
            let gen = early.gen;
            let me = fr.clone();
            glib::after(w.wk.g, HOLD_MS, move || {
                if me.early.get().is_some_and(|e| e.gen == gen) {
                    me.cancel_early();
                }
            });
        }
    }
    // The buffer is never kept past this callback: the engine then reuses
    // one buffer.
    let e = fr.exp.get();
    if !e.is_null() {
        (w.fdo.wpe_view_backend_exportable_fdo_dispatch_release_shm_exported_buffer)(e, buf);
        if hold {
            fr.held.set(true);
        } else {
            (w.fdo.wpe_view_backend_exportable_fdo_dispatch_frame_complete)(e);
        }
    }
    if fr.core.dead.get() {
        return;
    }
    fr.exports.set(fr.exports.get() + 1);
    match copied {
        Some((bw, bh)) => {
            fr.size.set((bw, bh));
            fr.current.set(true);
            fr.on_export(bw, bh);
        }
        None => {
            fr.current.set(false);
            if fr.bad_format.get().is_some() && !fr.pending.borrow().is_empty() {
                let r = fr.crop([0.0; 4]);
                fr.finish(r);
            }
        }
    }
    if fr.core.live.get() {
        fr.core.tx.event(EngineEvent::Page { view: fr.core.id, json: "{\"t\":\"dirty\"}".into() });
    }
}

/// What the view backend's destroy notify ends: the exportable (after its
/// view is gone, so nothing draws into it) and its reference to the frames.
struct Gone {
    w: &'static Wpe,
    exp: *mut c_void,
    frames: *const Frames,
}

unsafe extern "C" fn backend_gone(data: *mut c_void) {
    let g = Box::from_raw(data as *mut Gone);
    let fr = Rc::from_raw(g.frames);
    fr.exp.set(null_mut());
    fr.wb.set(null_mut());
    (g.w.fdo.wpe_view_backend_exportable_fdo_destroy)(g.exp);
    drop(fr);
}

/// "web-process-terminated" (after the shared handler): snapshots waiting
/// on a page that is gone fail.
unsafe extern "C" fn frames_terminated(_web: *mut c_void, _reason: std::ffi::c_int, data: *mut c_void) {
    let p = data as *const Frames;
    Rc::increment_strong_count(p);
    let fr = Rc::from_raw(p);
    while !fr.pending.borrow().is_empty() {
        fr.finish(Err("the page crashed during the snapshot".into()));
    }
}

fn run_js(w: &Wpe, web: *mut c_void, src: &str) {
    let s = cstr(src);
    // SAFETY: fire and forget; WebKit copies the script.
    unsafe {
        match &w.api {
            Api::Two(a) => (a.webkit_web_view_evaluate_javascript)(web, s.as_ptr(), -1, null_mut(), null_mut(), null_mut(), None, null_mut()),
            Api::One(a) => (a.webkit_web_view_run_javascript)(web, s.as_ptr(), null_mut(), None, null_mut()),
        }
    }
}

struct WView {
    core: Rc<ViewCore>,
    frames: Rc<Frames>,
    web: *mut c_void,
    /// Its user content manager (the view holds a reference).
    ucm: *mut c_void,
    spec: ViewSpec,
}

pub struct WpeEngine {
    w: &'static Wpe,
    /// The network session (API 2) or web context (API 1), its store in the
    /// helper's temp dir (`glib::store_dir`).
    session: *mut c_void,
    /// The same for the views without the network
    /// (`glib::WebKit::no_route`).
    no_network: *mut c_void,
    filter: *mut c_void,
    /// The shared part of the page script (a view's starts with its
    /// `page_script`).
    script: String,
    views: HashMap<ViewId, WView>,
    tx: HostTx,
    version: String,
    xkb: *mut c_void,
    clock: Instant,
    /// WPE 2.48 or later: a resize is applied with its layout in one
    /// commit (see `Frames::prepare`).
    atomic_resize: bool,
    /// A device scale change without a size change comes inside a size
    /// toggle (WPE WebKit 2.48 and later: see `resize`).
    rescale_toggle: bool,
}

/// The CSS size a backend gets: whole CSS pixels, never less than asked.
fn css_px(v: f64) -> u32 {
    (v.ceil().max(1.0)).min(u32::MAX as f64) as u32
}

/// How a view of scale `s` is scaled: `(device scale, page zoom)`. From 1
/// up the device scale is `s`; below 1 it is 1 and the page is zoomed by
/// `s`, since WPE WebKit draws no frame at a device scale below 1.
fn scaling(s: f64) -> (f64, f64) {
    if s < 1.0 {
        (1.0, s)
    } else {
        (s, 1.0)
    }
}

/// The side a backend gets for a CSS length at scale `s`: whole CSS pixels
/// from 1 up (`css_px`); below 1, where the backend's pixel is the device
/// pixel, `ceil(css x s)`, so its frame covers `round(css x s)`.
fn backend_px(css: f64, s: f64) -> u32 {
    if s < 1.0 {
        ((css * s - 1e-9).ceil().max(1.0)).min(u32::MAX as f64) as u32
    } else {
        css_px(css)
    }
}

/// The CSS viewport side WebKit lays a backend side of `b` pixels out at
/// under page zoom `z`: `b / z` in f32 (WebKit keeps the zoom as a float),
/// truncated; `b` itself without a zoom.
fn viewport_side(b: u32, z: f64) -> f64 {
    if z == 1.0 {
        b as f64
    } else {
        ((b as f32) / (z as f32)).floor() as f64
    }
}

/// What the page script gets of a view of scale `s`: `[wheel, ratio]`
/// (`_scales`). Where the page is zoomed by `z`, WebKit's DOM deltas are
/// `z` times the CSS ones and the page sees the ratio `s` only through the
/// override; elsewhere the engine's own are right.
fn page_scales(s: f64) -> (f64, f64) {
    let (_, z) = scaling(s);
    if z == 1.0 {
        (1.0, 0.0)
    } else {
        (1.0 / z, s)
    }
}

/// The page script of a view of scale `s`.
fn page_script(shared: &str, s: f64) -> CString {
    let (wheel, ratio) = page_scales(s);
    cstr(&format!("window.__jnvScales = [{wheel}, {ratio}];\n{shared}"))
}

/// Device pixels of a CSS coordinate.
fn dev(v: f64, scale: f64) -> i32 {
    (v * scale).round() as i32
}

impl WpeEngine {
    /// Start WPE on the main thread: the backend and its shared memory
    /// export, the two sessions, the block list.
    pub fn new(tx: HostTx) -> Result<WpeEngine, String> {
        let w = load()?;
        let tmp = super::tmpdir().ok_or("the helper has no temp dir for WebKit's rule store")?;
        let t = Instant::now();
        let lib = cstr(FDO_LIB);
        // SAFETY: libwpe's one-time setup on the main thread.
        unsafe {
            if !(w.wpe.wpe_loader_init)(lib.as_ptr()) {
                return Err(format!("libwpe could not load {FDO_LIB}"));
            }
            if !(w.fdo.wpe_fdo_initialize_shm)() {
                return Err("WPEBackend-fdo could not set up its shared memory export".into());
            }
        }
        let g = w.wk.g;
        // API 1 leaves its sandbox to the application (API 2 always has
        // it, unless the variable says otherwise): on, unless web.sandbox
        // = false.
        let sandbox = glib::sandbox_wanted();
        let (major, minor) = glib::STORE_ON_DISK;
        let on_disk = w.wk.at_least(major, minor);
        let new_session = |store: &str| -> Result<*mut c_void, String> {
            let dir = if on_disk { glib::store_dir(tmp, store)? } else { CString::default() };
            // SAFETY: plain constructors on the main thread.
            let (session, kind) = unsafe {
                match &w.api {
                    Api::Two(a) => ((a.webkit_network_session_new)(dir.as_ptr(), dir.as_ptr()), c"WebKitNetworkSession"),
                    Api::One(a) if on_disk => {
                        (glib::web_context_in(w.wk.g, (a.webkit_website_data_manager_get_type)(), a.webkit_web_context_new_with_website_data_manager, &dir), c"WebKitWebContext")
                    }
                    Api::One(a) => ((a.webkit_web_context_new_ephemeral)(), c"WebKitWebContext"),
                }
            };
            if session.is_null() {
                return Err("WPE WebKit made no network session".into());
            }
            if let Api::One(a) = &w.api {
                // SAFETY: a fresh context, no page process yet.
                unsafe { (a.webkit_web_context_set_sandbox_enabled)(session, sandbox as std::ffi::c_int) };
            }
            // SAFETY: the download handler's data is the 'static API.
            unsafe {
                connect_plain(g, session, (g.g_type_from_name)(kind.as_ptr()), "download-started", glib::on_download as *const c_void, &w.wk as *const glib::WebKit as *mut c_void)
            };
            Ok(session)
        };
        let session = new_session(glib::STORE)?;
        let no_network = new_session(glib::STORE_NO_NETWORK)?;
        // SAFETY: a fresh session, no view yet; the setters copy the settings.
        unsafe {
            w.wk.no_route(|mode, settings| match &w.api {
                Api::Two(a) => (a.webkit_network_session_set_proxy_settings)(no_network, mode, settings),
                Api::One(a) => (a.webkit_website_data_manager_set_network_proxy_settings)((a.webkit_web_context_get_website_data_manager)(no_network), mode, settings),
            })
        };
        let filters = tmp.join("filters");
        std::fs::create_dir_all(&filters).map_err(|e| format!("cannot make WebKit's rule store {}: {e}", filters.display()))?;
        let filter = w.wk.compile_filter(&filters)?;
        // No animation frame after the resize: the snapshot's own sync
        // waits for a frame drawn after it was asked for (and a frame held
        // for it would hold an animation frame too).
        // WPE restyles nothing a focus change at the view's blur or
        // focus affects (the ancestors of the focused element keep their
        // :focus-within style); the page script makes the change while
        // the view has the focus (`__jnvFocusRepair`). WPE is built
        // without drag support, so a drag selects nothing, and before
        // 2.42 it gives every press the click count 1 (libwpe's pointer
        // event carries none): the page script extends a selection by a
        // drag (`__jnvDragSelect`) and counts presses (`__jnvClickCount`).
        let clicks = if w.wk.at_least(2, 42) { "" } else { "window.__jnvClickCount = true;\n" };
        let script = format!("window.__jnvFocusRepair = true;\nwindow.__jnvDragSelect = true;\n{clicks}{}", super::page_script_ack(TRANSPORT, 0));
        // SAFETY: a plain query.
        let xkb = unsafe { (w.wpe.wpe_input_xkb_context_get_default)() };
        super::set_wake(glib::post_turn);
        let version = format!("WPE WebKit {} (API {})", w.wk.version(), w.api_name);
        log!(Level::Info, "{version} set up in {:.1} ms, sandbox {sandbox}", t.elapsed().as_secs_f64() * 1000.0);
        let atomic_resize = w.wk.at_least(2, 48);
        let rescale_toggle = w.wk.at_least(2, 48);
        Ok(WpeEngine { w, session, no_network, filter, script, views: HashMap::new(), tx, version, xkb, clock: Instant::now(), atomic_resize, rescale_toggle })
    }

    fn time(&self) -> u32 {
        self.clock.elapsed().as_millis() as u32
    }

    /// The key code (keysym) and hardware code of a key, and whether it
    /// is the shifted level of its key.
    fn key_codes(&self, key: &str) -> (u32, u32, bool) {
        let ks = match (named_keysym(key), key_char(key)) {
            (Some(k), _) => k,
            (None, Some('\n')) | (None, Some('\r')) => 0xff0d,
            (None, Some('\t')) => 0xff09,
            // SAFETY: a plain conversion.
            (None, Some(c)) => unsafe { (self.w.wpe.wpe_unicode_to_key_code)(c as u32) },
            (None, None) => 0,
        };
        if self.xkb.is_null() || ks == 0 {
            return (ks, 0, false);
        }
        let mut entries: *mut WpeXkbEntry = null_mut();
        let mut n: u32 = 0;
        // SAFETY: libwpe fills a malloc'd list we free.
        unsafe {
            (self.w.wpe.wpe_input_xkb_context_get_entries_for_key_code)(self.xkb, ks, &mut entries, &mut n);
            if entries.is_null() {
                return (ks, 0, false);
            }
            let r = if n > 0 { ((*entries).hardware_key_code, (*entries).level == 1) } else { (0, false) };
            libc::free(entries as *mut c_void);
            (ks, r.0, r.1)
        }
    }

    fn mods(mods: u8, buttons: u8) -> u32 {
        let mut m = 0;
        if mods & MOD_CTRL != 0 {
            m |= WPE_MOD_CONTROL;
        }
        if mods & MOD_SHIFT != 0 {
            m |= WPE_MOD_SHIFT;
        }
        if mods & MOD_ALT != 0 {
            m |= WPE_MOD_ALT;
        }
        if mods & MOD_META != 0 {
            m |= WPE_MOD_META;
        }
        // DOM buttons: 1 left, 2 right, 4 middle.
        if buttons & 1 != 0 {
            m |= WPE_MOD_BUTTON1;
        }
        if buttons & 2 != 0 {
            m |= WPE_MOD_BUTTON2;
        }
        if buttons & 4 != 0 {
            m |= WPE_MOD_BUTTON3;
        }
        m
    }

    /// WPE's button numbers: protocol 0 (left) is 1, 2 (right) is 2, 1
    /// (middle) is 3.
    fn button(b: u8) -> u32 {
        match b {
            2 => 2,
            1 => 3,
            _ => 1,
        }
    }

    fn queue(&self, v: &WView, f: impl FnOnce(*mut c_void) + 'static, family: Family, ack: Option<Ack>) {
        let core = v.core.clone();
        let frames = v.frames.clone();
        let c2 = core.clone();
        core.input(
            Box::new(move || {
                let wb = frames.wb.get();
                if !c2.dead.get() && !wb.is_null() {
                    f(wb);
                }
            }),
            family,
            ack,
        );
    }

    fn pointer(&self, v: &WView, ev: &InputEvent, press: Option<bool>) {
        let w = self.w;
        let s = v.spec.scale;
        let (x, y) = (dev(ev.x, s), dev(ev.y, s));
        let time = self.time();
        match press {
            Some(down) => {
                let mut e = WpePointerEvent {
                    type_: WPE_POINTER_BUTTON,
                    time,
                    x,
                    y,
                    button: Self::button(ev.button),
                    state: down as u32,
                    modifiers: Self::mods(ev.mods, ev.buttons),
                };
                // SAFETY: a pointer event on the view's live backend.
                self.queue(v, move |wb| unsafe { (w.wpe.wpe_view_backend_dispatch_pointer_event)(wb, &mut e) }, Family::Mouse, Some(if down { Ack::MouseDown } else { Ack::MouseUp }));
            }
            None => {
                let mut e = WpePointerEvent { type_: WPE_POINTER_MOTION, time, x, y, button: 0, state: 0, modifiers: Self::mods(ev.mods, ev.buttons) };
                // SAFETY: as above.
                self.queue(v, move |wb| unsafe { (w.wpe.wpe_view_backend_dispatch_pointer_event)(wb, &mut e) }, Family::Mouse, None);
            }
        }
    }

    fn key(&self, v: &WView, down: bool, ks: u32, code: u32, modifiers: u32) {
        let w = self.w;
        let mut e = WpeKeyboardEvent { time: self.time(), key_code: ks, hardware_key_code: code, pressed: down, modifiers };
        // SAFETY: a key event on the view's live backend.
        self.queue(v, move |wb| unsafe { (w.wpe.wpe_view_backend_dispatch_keyboard_event)(wb, &mut e) }, Family::Key, Some(if down { Ack::KeyDown } else { Ack::KeyUp }));
    }
}

impl Engine for WpeEngine {
    fn name(&self) -> &'static str {
        "wpe"
    }

    fn loop_kind(&self) -> LoopKind {
        LoopKind::Glib
    }

    fn version(&self) -> String {
        self.version.clone()
    }

    fn pids(&self) -> Vec<i32> {
        glib::descendants_named(PROCESS_NAMES)
    }

    /// What WebKit lays a view of `spec` out at: its CSS size from 1 up;
    /// below 1 the backend's side over the page zoom, truncated (93 by 1 at
    /// 0.5 is a backend of 47 by 1 pixels and a viewport of 94 by 2; at
    /// 0.9, 84 by 1 and 93 by 1).
    fn page_viewport(&self, _view: ViewId, spec: &ViewSpec) -> Option<(f64, f64)> {
        let (s, (_, z)) = (spec.scale, scaling(spec.scale));
        if z == 1.0 {
            return Some((spec.css_width, spec.css_height));
        }
        Some((viewport_side(backend_px(spec.css_width, s), z), viewport_side(backend_px(spec.css_height, s), z)))
    }

    fn page_zoom(&self, _view: ViewId, spec: &ViewSpec) -> f64 {
        scaling(spec.scale).1
    }

    fn create(&mut self, view: ViewId, spec: &ViewSpec) -> Result<(), String> {
        if self.views.contains_key(&view) {
            return Err(format!("view {view} exists"));
        }
        let w = self.w;
        let g = w.wk.g;
        let f = &w.wk.f;
        let core = ViewCore::new(view, self.tx.clone(), &w.wk);
        core.live.set(spec.live);
        // Every visible change is an export, which marks a live view dirty
        // itself: the page script's marks would only ask for the export
        // before it.
        core.drop_dirty.set(true);
        let (cw, ch) = (backend_px(spec.css_width, spec.scale), backend_px(spec.css_height, spec.scale));
        let (ds, zoom) = scaling(spec.scale);
        let frames = Rc::new(Frames {
            w,
            core: core.clone(),
            exp: Cell::new(null_mut()),
            wb: Cell::new(null_mut()),
            last: RefCell::new(Vec::new()),
            size: Cell::new((0, 0)),
            current: Cell::new(false),
            exports: Cell::new(0),
            css: Cell::new((cw, ch)),
            scale: Cell::new(spec.scale),
            ds: Cell::new(ds),
            zoom: Cell::new(zoom),
            pending: RefCell::new(VecDeque::new()),
            colors: RefCell::new(Colors::new(seed())),
            gens: Cell::new(0),
            bad_format: Cell::new(None),
            early: Cell::new(None),
            held: Cell::new(false),
        });
        let weak = Rc::downgrade(&frames);
        *core.on_page.borrow_mut() = Some(Box::new(move |json| weak.upgrade().is_some_and(|f| f.on_page(json))));
        // SAFETY: GObjects and backends made and wired on the main thread;
        // every handler has its signal's C signature; the view owns its
        // backend, whose destroy notify ends the exportable and drops the
        // reference to the frames it was given here.
        unsafe {
            let fptr = Rc::into_raw(frames.clone());
            let exp = (w.fdo.wpe_view_backend_exportable_fdo_create)(&CLIENT, fptr as *mut c_void, cw, ch);
            if exp.is_null() {
                drop(Rc::from_raw(fptr));
                return Err("WPEBackend-fdo made no view backend".into());
            }
            let wb = (w.fdo.wpe_view_backend_exportable_fdo_get_view_backend)(exp);
            frames.exp.set(exp);
            frames.wb.set(wb);
            let gone = Box::into_raw(Box::new(Gone { w, exp, frames: fptr }));
            let backend = (w.wkw.webkit_web_view_backend_new)(wb, Some(backend_gone), gone as *mut c_void);
            let ucm = (f.webkit_user_content_manager_new)();
            let ok = match &w.api {
                Api::Two(a) => (a.webkit_user_content_manager_register_script_message_handler)(ucm, c"jupynvim".as_ptr(), null_mut()),
                Api::One(a) => (a.webkit_user_content_manager_register_script_message_handler)(ucm, c"jupynvim".as_ptr()),
            };
            if ok == 0 {
                log!(Level::Warn, "view {view}: WPE WebKit refused the page script's message handler");
            }
            connect(g, ucm, "script-message-received::jupynvim", glib::on_script_message as *const c_void, &core);
            w.wk.add_content(ucm, &page_script(&self.script, spec.scale), self.filter, spec.network);
            let session_prop = match &w.api {
                Api::Two(_) => c"network-session",
                Api::One(_) => c"web-context",
            };
            let web = (g.g_object_new)(
                (f.webkit_web_view_get_type)(),
                c"backend".as_ptr(),
                backend,
                c"user-content-manager".as_ptr(),
                ucm,
                session_prop.as_ptr(),
                if spec.network { self.session } else { self.no_network },
                std::ptr::null::<std::ffi::c_char>(),
            );
            (g.g_object_unref)(ucm);
            if web.is_null() {
                return Err("WPE WebKit made no view".into());
            }
            w.wk.set_up(web, spec.javascript, spec.network);
            let clear = WebKitColor { red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0 };
            (w.wkw.webkit_web_view_set_background_color)(web, &clear);
            (w.wpe.wpe_view_backend_dispatch_set_device_scale_factor)(wb, ds as f32);
            if zoom != 1.0 {
                (w.wkw.webkit_web_view_set_zoom_level)(web, zoom);
            }
            // A static view has the focus; a live one gets it only from the
            // host (Engine::input).
            let focused = if spec.live { 0 } else { WPE_ACTIVITY_FOCUSED };
            (w.wpe.wpe_view_backend_add_activity_state)(wb, WPE_ACTIVITY_VISIBLE | focused | WPE_ACTIVITY_IN_WINDOW);
            core.web.set(web);
            glib::connect_view(&core, web);
            connect(g, web, "web-process-terminated", frames_terminated as *const c_void, &frames);
            let t = (f.webkit_web_view_get_type)();
            connect_plain(g, web, t, "context-menu", glib::handled4 as *const c_void, null_mut());
            connect_plain(g, web, t, "show-option-menu", glib::handled4 as *const c_void, null_mut());
            self.views.insert(view, WView { core, frames, web, ucm, spec: spec.clone() });
        }
        Ok(())
    }

    fn load(&mut self, view: ViewId, html: &[u8], base_url: &str) {
        match self.views.get(&view) {
            Some(v) => v.core.load(html, base_url),
            None => self.tx.event(EngineEvent::Loaded { view, ok: false, error: Some("no such view".into()) }),
        }
    }

    fn resize(&mut self, view: ViewId, css_w: f64, css_h: f64, scale: f64) {
        let Some(v) = self.views.get_mut(&view) else { return };
        v.spec.css_width = css_w;
        v.spec.css_height = css_h;
        let rescale = v.spec.scale != scale;
        v.spec.scale = scale;
        let fr = &v.frames;
        let (cw, ch) = (backend_px(css_w, scale), backend_px(css_h, scale));
        let (ds, zoom) = scaling(scale);
        if rescale {
            // The scale is not applied in the commit of its layout (see
            // `Frames::prepare`).
            fr.cancel_early();
        }
        let same_size = fr.css.get() == (cw, ch);
        fr.css.set((cw, ch));
        let wb = fr.wb.get();
        if wb.is_null() {
            return;
        }
        // SAFETY: the view's live backend.
        unsafe {
            if rescale {
                if same_size && self.rescale_toggle {
                    // WPE WebKit 2.48 keeps drawing the scene it had after
                    // a device scale change that comes without a size
                    // change: its frames have the new size and the old
                    // picture for good, whatever the page draws (measured,
                    // 2.48.3); with a size change it draws again. So the
                    // scale changes inside a toggle of the height by one
                    // CSS pixel and back (the page sees a resize to it and
                    // back, as with the size-toggle sync).
                    (self.w.wpe.wpe_view_backend_dispatch_set_size)(wb, cw, ch + 1);
                }
                fr.scale.set(scale);
                fr.ds.set(ds);
                (self.w.wpe.wpe_view_backend_dispatch_set_device_scale_factor)(wb, ds as f32);
                if fr.zoom.get() != zoom {
                    fr.zoom.set(zoom);
                    (self.w.wkw.webkit_web_view_set_zoom_level)(v.web, zoom);
                }
                // Later documents, then this one.
                (self.w.wk.f.webkit_user_content_manager_remove_all_scripts)(v.ucm);
                self.w.wk.add_script(v.ucm, &page_script(&self.script, scale));
            }
            (self.w.wpe.wpe_view_backend_dispatch_set_size)(wb, cw, ch);
        }
        if rescale {
            let (wheel, ratio) = page_scales(scale);
            self.run_js(view, &format!("jupynvim._scales({wheel}, {ratio})"));
        }
    }

    fn run_js(&mut self, view: ViewId, source: &str) {
        if let Some(v) = self.views.get(&view) {
            run_js(self.w, v.web, source);
        }
    }

    fn snapshot(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        let Some(v) = self.views.get(&view) else {
            self.tx.event(EngineEvent::Snapshot { view, token, result: Err("no such view".into()) });
            return;
        };
        v.frames.request(token, rect);
    }

    fn prepare_snapshot(&mut self, view: ViewId) {
        if !self.atomic_resize {
            return;
        }
        if let Some(v) = self.views.get(&view) {
            v.frames.prepare();
        }
    }

    fn snapshot_latest(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        let result = match self.views.get(&view) {
            Some(v) if v.frames.current.get() => v.frames.crop(rect),
            // Not copied while it was static: an exact snapshot then.
            Some(_) => return self.snapshot(view, rect, token),
            None => Err("no such view".into()),
        };
        self.tx.event(EngineEvent::Snapshot { view, token, result });
    }

    fn input(&mut self, view: ViewId, ev: &InputEvent) {
        let Some(v) = self.views.get(&view) else { return };
        match ev.kind {
            InputKind::MouseDown => self.pointer(v, ev, Some(true)),
            InputKind::MouseUp => self.pointer(v, ev, Some(false)),
            InputKind::Click => {
                for _ in 0..ev.clicks.max(1) {
                    self.pointer(v, ev, Some(true));
                    self.pointer(v, ev, Some(false));
                }
            }
            InputKind::MouseMove => self.pointer(v, ev, None),
            InputKind::Wheel => {
                let w = self.w;
                let s = v.spec.scale;
                let base = WpeAxisEvent {
                    type_: WPE_AXIS_MASK_2D | WPE_AXIS_MOTION_SMOOTH,
                    time: self.time(),
                    x: dev(ev.x, s),
                    y: dev(ev.y, s),
                    axis: 0,
                    value: 0,
                    modifiers: Self::mods(ev.mods, ev.buttons),
                };
                // WebKit's wheel delta is the DOM's negated: a positive
                // `dy` (down) is a negative axis value. In device pixels.
                let (x_axis, y_axis) = (-ev.dx * s, -ev.dy * s);
                self.queue(
                    v,
                    move |wb| {
                        // Made here, whole: WPE reads the 2D fields after the
                        // base it is given.
                        let mut e = WpeAxis2dEvent { base, x_axis, y_axis };
                        // SAFETY: a 2D axis event on the view's live backend.
                        unsafe { (w.wpe.wpe_view_backend_dispatch_axis_event)(wb, &mut e.base) }
                    },
                    Family::Wheel,
                    Some(Ack::Wheel),
                );
            }
            InputKind::KeyDown | InputKind::KeyUp => {
                let name = if ev.key.is_empty() { ev.code.as_str() } else { ev.key.as_str() };
                let (ks, code, _) = self.key_codes(name);
                self.key(v, ev.kind == InputKind::KeyDown, ks, code, Self::mods(ev.mods, 0));
            }
            InputKind::Focus | InputKind::Blur => {
                // The view's focused activity state, in order with its
                // input: what a WPE browser's view gets when its window
                // gains or loses the focus.
                let (w, on) = (self.w, ev.kind == InputKind::Focus);
                let web = v.web;
                let f = move |wb| {
                    if !on {
                        // The page blurs its focused element, its change and
                        // blur the page's, while the view still has the
                        // focus: WebKit restyles what that changes only
                        // then (the script and the state reach the web
                        // process in that order, on one connection); the
                        // window's blur follows. The window's focus has the
                        // page focus it again.
                        run_js(w, web, LOSE);
                    }
                    // SAFETY: the view's live backend.
                    unsafe {
                        if on {
                            (w.wpe.wpe_view_backend_add_activity_state)(wb, WPE_ACTIVITY_FOCUSED)
                        } else {
                            (w.wpe.wpe_view_backend_remove_activity_state)(wb, WPE_ACTIVITY_FOCUSED)
                        }
                    }
                };
                self.queue(v, f, Family::Focus, Some(if on { Ack::Focus } else { Ack::Blur }));
            }
            InputKind::Text => {
                for c in ev.text.chars() {
                    let (ks, code, shifted) = self.key_codes(&c.to_string());
                    let m = Self::mods(if shifted { ev.mods | MOD_SHIFT } else { ev.mods }, 0);
                    self.key(v, true, ks, code, m);
                    self.key(v, false, ks, code, m);
                }
            }
        }
    }

    fn destroy(&mut self, view: ViewId) {
        let Some(v) = self.views.remove(&view) else { return };
        v.core.dead.set(true);
        v.frames.pending.borrow_mut().clear();
        // SAFETY: the view's own object. Its page process goes now (a hung
        // page would not end by itself); the view's backend notify ends
        // the exportable once the view is finalized.
        unsafe {
            (self.w.wk.f.webkit_web_view_terminate_web_process)(v.web);
            (self.w.wk.g.g_object_unref)(v.web);
        }
    }

    fn shutdown(&mut self) {
        let network = glib::descendants_named(&[NETWORK_NAME]);
        let ids: Vec<ViewId> = self.views.keys().copied().collect();
        for v in ids {
            self.destroy(v);
        }
        for session in [&mut self.session, &mut self.no_network] {
            if !session.is_null() {
                // SAFETY: our own reference.
                unsafe { (self.w.wk.g.g_object_unref)(*session) };
                *session = null_mut();
            }
        }
        glib::end_network_processes(&network, NETWORK_NAME);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn buttons_modifiers_and_sizes() {
        assert_eq!((WpeEngine::button(0), WpeEngine::button(2), WpeEngine::button(1)), (1, 2, 3));
        assert_eq!(WpeEngine::mods(MOD_SHIFT | MOD_CTRL, 0), WPE_MOD_SHIFT | WPE_MOD_CONTROL);
        assert_eq!(WpeEngine::mods(MOD_ALT | MOD_META, 1 | 2 | 4), WPE_MOD_ALT | WPE_MOD_META | WPE_MOD_BUTTON1 | WPE_MOD_BUTTON2 | WPE_MOD_BUTTON3);
        assert_eq!((css_px(100.0), css_px(100.2), css_px(0.0)), (100, 101, 1));
        // Below 1 the backend is device pixels and the page is zoomed.
        assert_eq!((scaling(2.0), scaling(1.0), scaling(0.5)), ((2.0, 1.0), (1.0, 1.0), (1.0, 0.5)));
        assert_eq!((backend_px(93.0, 1.5), backend_px(93.0, 0.5), backend_px(1.0, 0.5), backend_px(93.0, 0.9), backend_px(100.0, 0.5)), (93, 47, 1, 84, 50));
        assert_eq!((viewport_side(47, 0.5), viewport_side(1, 0.5), viewport_side(84, 0.9), viewport_side(1, 0.9), viewport_side(93, 1.0)), (94.0, 2.0, 93.0, 1.0, 93.0));
        assert_eq!((page_scales(2.0), page_scales(1.5), page_scales(0.5)), ((1.0, 0.0), (1.0, 0.0), (2.0, 0.5)));
        assert_eq!((dev(50.0, 2.0), dev(10.5, 1.5), dev(0.2, 1.0)), (100, 16, 0));
    }
}
