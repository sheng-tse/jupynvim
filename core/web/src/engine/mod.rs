//! The engine contract: what every web engine (the system WebKit, Chrome,
//! the test engine) implements, and how the host and an engine exchange
//! work.
//!
//! Every [`Engine`] method is called on the helper's main thread, where
//! WebKit and GTK need to run, and returns at once: work that takes time
//! ends with an [`EngineEvent`] sent through the engine's [`HostTx`]. The
//! host owns all policy (queues, timeouts, frames, diffs); an engine only
//! creates views, loads documents, runs page scripts, takes snapshots and
//! forwards input.
//!
//! Two loop styles drive the host ([`Engine::loop_kind`]). The channel
//! loop (the test engine and Chrome) blocks on the host's channel until the
//! next deadline: [`run_channel_loop`]. A native loop (Cocoa; GLib for
//! WebKitGTK and WPE) runs its own event loop; the engine installs its wake with [`set_wake`], which
//! posts a main-thread callback that calls `Host::turn(engine, Block::No)`
//! and re-arms one native timer at `Host::next_deadline()`.

pub mod cdp;
pub mod chrome;
pub mod fake;
#[cfg(target_os = "linux")]
pub mod glib;
#[cfg(target_os = "linux")]
pub mod gtk;
#[cfg(target_os = "linux")]
pub mod gtk_sys;
// Pure parts of the Linux engines, compiled (and tested) everywhere; the
// input queue orders Chrome's input too.
pub mod linux_input;
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub mod linux_probe;
#[cfg(target_os = "macos")]
pub mod mac;
#[cfg(target_os = "linux")]
pub mod wpe;
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub mod wpe_sync;
#[cfg(target_os = "linux")]
pub mod wl_headless;
#[cfg(target_os = "linux")]
pub mod wpe_sys;

use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, OnceLock};

use jupynvim::web::proto::Msg;
use jupynvim::web::shm::ShmMapMut;

use crate::host::{Block, Host};

/// An engine view's id, chosen by the host, never reused in a helper.
pub type ViewId = u64;

/// What a view is created with (CSS pixels and the device scale).
#[derive(Clone, Debug, PartialEq)]
pub struct ViewSpec {
    pub css_width: f64,
    pub css_height: f64,
    pub scale: f64,
    /// Allow network requests other than the document itself and data:,
    /// blob: and about: URLs.
    pub network: bool,
    /// Run the document's own scripts (the page script always runs).
    pub javascript: bool,
    /// A dedicated live view rather than a pooled static one. A live view
    /// is created without the focus (its page unfocused) and gets it only
    /// from [`InputKind::Focus`]; a static one is created focused, as
    /// before.
    pub live: bool,
}

// Premultiplied formats and Shm come from the native engines.
#[allow(dead_code)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PixelFormat {
    RgbaPremul,
    RgbaStraight,
    BgraPremul,
}

/// An engine's picture of a rectangle, before normalizing.
pub struct Snapshot {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub format: PixelFormat,
    pub data: Pixels,
}

#[allow(dead_code)]
pub enum Pixels {
    /// The engine drew straight into a frame region.
    Shm(ShmMapMut),
    Vec(Vec<u8>),
}

/// A frame's place in what an engine drew, in device pixels: `w` by `h`
/// pixels from `x`, `y`, of which the engine's drawing holds `have_w` by
/// `have_h` (the same, or one less where its surface ends inside the
/// frame's last column or row).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DeviceClip {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
    pub have_w: u32,
    pub have_h: u32,
}

/// The frame of the clip `rect` (`[x, y, w, h]`, CSS pixels, any numbers)
/// at scale `s` in an engine's drawing of `have` device pixels (width,
/// height). The frame is exactly `round(w x s)` by `round(h x s)` pixels
/// (at least one each way), the size the host counts, from the clip's
/// device origin `round(x x s)`, `round(y x s)`, moved left or up where the
/// frame would end past the drawing: an origin and a side that both round
/// up end one pixel past it. A drawing that is one pixel short of the frame
/// is said in `have_w` or `have_h`, and that last column or row repeats its
/// neighbour ([`copy_clip`]): it is the pixel the engine's surface ends
/// inside (93 CSS px at 1.5 are 139.5 pixels). A drawing more than a pixel
/// short each way, or an empty one, is an error that names both sizes.
/// Every engine cuts its frame with this, never scales it, so a consumer
/// that counts pixels and element boxes gets the same frame from each.
pub fn device_clip(rect: [f64; 4], s: f64, have: (u32, u32)) -> Result<DeviceClip, String> {
    let px = |c: f64, least: f64| (c * s).round().clamp(least, u32::MAX as f64) as u32;
    let (w, h) = (px(rect[2], 1.0), px(rect[3], 1.0));
    if have.0 == 0 || have.1 == 0 || w > have.0.saturating_add(1) || h > have.1.saturating_add(1) {
        return Err(format!("the clip is {w} x {h} pixels and the engine drew {} x {}", have.0, have.1));
    }
    let x = px(rect[0], 0.0).min(have.0.saturating_sub(w));
    let y = px(rect[1], 0.0).min(have.1.saturating_sub(h));
    Ok(DeviceClip { x, y, w, h, have_w: w.min(have.0 - x), have_h: h.min(have.1 - y) })
}

/// Copy the clip `c` out of `src`, an engine's drawing of 4 byte pixels in
/// rows of `stride` bytes, into `out`, tightly packed (`c.w` by `c.h`
/// pixels): the `have_w` by `have_h` pixels the drawing holds, then the
/// last column and row repeated into what is left (at most one each), so
/// no pixel of a frame stays unwritten.
pub fn copy_clip(src: &[u8], stride: usize, c: &DeviceClip, out: &mut [u8]) {
    let (w, h, have_w, have_h) = (c.w as usize, c.h as usize, c.have_w as usize, c.have_h as usize);
    let row = w * 4;
    for r in 0..have_h {
        let from = (c.y as usize + r) * stride + c.x as usize * 4;
        let (kept, past) = out[r * row..(r + 1) * row].split_at_mut(have_w * 4);
        kept.copy_from_slice(&src[from..from + have_w * 4]);
        for p in past.chunks_exact_mut(4) {
            p.copy_from_slice(&kept[(have_w - 1) * 4..]);
        }
    }
    for r in have_h..h {
        out.copy_within((have_h - 1) * row..have_h * row, r * row);
    }
}

pub const MOD_SHIFT: u8 = 1;
pub const MOD_CTRL: u8 = 2;
pub const MOD_ALT: u8 = 4;
pub const MOD_META: u8 = 8;

/// One input event in CSS pixels from the view's top left.
#[derive(Clone, Debug, PartialEq)]
pub struct InputEvent {
    pub kind: InputKind,
    pub x: f64,
    pub y: f64,
    pub button: u8,
    pub buttons: u8,
    pub clicks: u8,
    /// [`MOD_SHIFT`] | [`MOD_CTRL`] | [`MOD_ALT`] | [`MOD_META`].
    pub mods: u8,
    pub dx: f64,
    pub dy: f64,
    pub key: String,
    pub code: String,
    pub text: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputKind {
    MouseDown,
    MouseUp,
    MouseMove,
    /// A down and an up.
    Click,
    Wheel,
    KeyDown,
    KeyUp,
    /// Each character as keydown, input and keyup.
    Text,
    /// The view gets the focus: its page focused (the window's `focus`,
    /// then its focused element's).
    Focus,
    /// The view loses the focus: its focused element's `blur`, then the
    /// window's, `document.hasFocus()` false, every list the page drew
    /// closed, in every frame.
    Blur,
}

impl InputKind {
    pub fn parse(s: &str) -> Option<InputKind> {
        Some(match s {
            "mousedown" => InputKind::MouseDown,
            "mouseup" => InputKind::MouseUp,
            "mousemove" => InputKind::MouseMove,
            "click" => InputKind::Click,
            "wheel" => InputKind::Wheel,
            "keydown" => InputKind::KeyDown,
            "keyup" => InputKind::KeyUp,
            "text" => InputKind::Text,
            "focus" => InputKind::Focus,
            "blur" => InputKind::Blur,
            _ => return None,
        })
    }

    pub fn name(self) -> &'static str {
        match self {
            InputKind::MouseDown => "mousedown",
            InputKind::MouseUp => "mouseup",
            InputKind::MouseMove => "mousemove",
            InputKind::Click => "click",
            InputKind::Wheel => "wheel",
            InputKind::KeyDown => "keydown",
            InputKind::KeyUp => "keyup",
            InputKind::Text => "text",
            InputKind::Focus => "focus",
            InputKind::Blur => "blur",
        }
    }
}

/// The modifier names of a mask, in the protocol's order.
pub fn mod_names(mods: u8) -> Vec<&'static str> {
    [(MOD_SHIFT, "shift"), (MOD_CTRL, "ctrl"), (MOD_ALT, "alt"), (MOD_META, "meta")]
        .iter()
        .filter(|(bit, _)| mods & bit != 0)
        .map(|(_, n)| *n)
        .collect()
}

/// How the main thread waits for work: on the host's channel, or in the
/// engine's native event loop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LoopKind {
    Channel,
    /// The Cocoa run loop (`mac::run_cocoa`).
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    Cocoa,
    /// The GLib main loop (`glib::run_glib`: WebKitGTK and WPE).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    Glib,
}

pub trait Engine {
    fn name(&self) -> &'static str;
    /// The main loop this engine needs.
    fn loop_kind(&self) -> LoopKind {
        LoopKind::Channel
    }
    fn version(&self) -> String;
    /// Processes the engine runs, for DEBUG.
    fn pids(&self) -> Vec<i32>;
    /// The real device scales of the browsers the engine runs, oldest
    /// first, for DEBUG (Chrome's).
    fn scales(&self) -> Option<Vec<f64>> {
        None
    }
    fn create(&mut self, view: ViewId, spec: &ViewSpec) -> Result<(), String>;
    /// Ends with [`EngineEvent::Loaded`].
    fn load(&mut self, view: ViewId, html: &[u8], base_url: &str);
    /// The new size reaches the page before anything sent after it: a
    /// document loaded next runs its scripts at the new viewport (a script
    /// that sizes its content when it runs never sees the old one).
    fn resize(&mut self, view: ViewId, css_w: f64, css_h: f64, scale: f64);
    /// The viewport (`innerWidth` by `innerHeight`, CSS pixels) this engine
    /// gives the page of `view`, whose spec is `spec`: the view's CSS size,
    /// unless the engine lays the page out at another (a page zoom
    /// truncates; a side that is not whole is laid out at the whole CSS
    /// pixel above it). The host has a page wait for it before its measure and
    /// before its paint, so a page that sees its viewport late is measured
    /// and captured at it (at another only when its wait runs out, which is
    /// logged). None where the engine's
    /// own order sets the size before a load and its paint asks in its own
    /// way (Chrome).
    fn page_viewport(&self, _view: ViewId, spec: &ViewSpec) -> Option<(f64, f64)> {
        Some((spec.css_width, spec.css_height))
    }
    /// The page zoom of `view`, whose spec is `spec` (1: none). Under a
    /// zoom the root's scroll size is the engine's rounding, not the
    /// content's size, and the page measures by its boxes.
    fn page_zoom(&self, _view: ViewId, _spec: &ViewSpec) -> f64 {
        1.0
    }
    /// Ask the page of `view`, whose viewport is to be `vw` by `vh` CSS
    /// pixels ([`Engine::page_viewport`]), for its `painted` answer of
    /// `token` (the host's decimal string): the page waits until its
    /// viewport (`innerWidth`, `innerHeight`) is that size within a pixel,
    /// at most 60 animation frames, then for its paint; a side below 0 asks
    /// for the viewport as it is. Chrome's own viewport can differ from the
    /// view's, so its engine asks once the view's metrics change was
    /// answered, for the viewport the page has then (`chrome.rs`).
    fn paint(&mut self, view: ViewId, token: &str, css_w: f64, css_h: f64) {
        self.run_js(view, &format!("jupynvim._painted(\"{token}\",{css_w},{css_h})"));
    }
    /// Fire and forget; results come back through the page's messages.
    fn run_js(&mut self, view: ViewId, source: &str);
    /// `rect` is `[x, y, w, h]` in CSS pixels, any numbers inside the view.
    /// Ends with [`EngineEvent::Snapshot`] carrying the same token. The
    /// snapshot is exactly `round(w x scale)` by `round(h x scale)` pixels
    /// at the view's scale, cut out of what the engine drew at the clip's
    /// device origin ([`device_clip`]); the host refuses any other size.
    fn snapshot(&mut self, view: ViewId, rect: [f64; 4], token: u64);
    /// A live view's change frame: the latest picture the engine has, at
    /// once (the WPE engine's exact snapshot waits for a frame of its own;
    /// a live view follows every one of its frames with a snapshot
    /// anyway). Every other engine's snapshot is already the latest.
    fn snapshot_latest(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        self.snapshot(view, rect, token)
    }
    /// The host is about to settle a loaded document whose
    /// [`Engine::snapshot`] follows (the WPE engine starts its frame sync
    /// in the frame that ends the settle).
    fn prepare_snapshot(&mut self, _view: ViewId) {}
    /// A mouse move with no button held reaches the page as the pointer's
    /// move (its hover follows it); one outside the view is the pointer
    /// leaving the page (mouseout, the hover ends), as when the pointer
    /// leaves a browser's window (E61).
    ///
    /// [`InputKind::Focus`] and [`InputKind::Blur`] come only from the
    /// host, once per change and only for live views (the host keeps at
    /// most one focused): the engine changes the page's focus itself, as a
    /// browser's window gaining or losing it does, and keeps the change in
    /// order with the events around it. An engine never gives a live view
    /// the focus by itself.
    fn input(&mut self, view: ViewId, ev: &InputEvent);
    fn destroy(&mut self, view: ViewId);
    /// Ends the engine. When it returns nothing of the engine writes under
    /// the helper's temp dir any more, so the removal that follows is final.
    fn shutdown(&mut self);
    /// What the system says of the helper as an app, for DEBUG's `app`
    /// (macOS WebKit: its activation policy, whether it is active, how
    /// often it became active, how many menus WebKit began that the
    /// helper cancelled); None when the helper is no app.
    fn app_state(&self) -> Option<serde_json::Value> {
        None
    }
}

// Fatal comes from the native engines.
#[allow(dead_code)]
pub enum EngineEvent {
    Loaded {
        view: ViewId,
        ok: bool,
        error: Option<String>,
    },
    /// What the page script posted through its transport (a JSON string).
    Page {
        view: ViewId,
        json: String,
    },
    Snapshot {
        view: ViewId,
        token: u64,
        result: Result<Snapshot, String>,
    },
    /// That view's page process died.
    Crashed {
        view: ViewId,
        reason: String,
    },
    /// The engine itself died.
    Fatal {
        reason: String,
    },
}

/// What the host's channel carries.
pub enum HostInput {
    /// A frame from the library.
    Lib(Msg),
    Engine(EngineEvent),
    /// The library closed its end.
    Eof,
    /// The library broke the protocol: the helper exits 2.
    Bad(String),
    /// SIGTERM.
    Term,
}

/// The sending side of the host's channel. `send` queues, then wakes the
/// main thread's loop (a no-op for the channel loop, which is blocked on
/// the channel itself).
#[derive(Clone)]
pub struct HostTx {
    tx: mpsc::Sender<HostInput>,
    wake: Arc<dyn Fn() + Send + Sync>,
}

impl HostTx {
    pub fn new(tx: mpsc::Sender<HostInput>, wake: Arc<dyn Fn() + Send + Sync>) -> HostTx {
        HostTx { tx, wake }
    }

    pub fn send(&self, input: HostInput) {
        // A closed channel means the host is gone and the helper exiting.
        let _ = self.tx.send(input);
        (self.wake)();
    }

    pub fn event(&self, e: EngineEvent) {
        self.send(HostInput::Engine(e));
    }
}

/// The page script every real engine injects at document start, after its
/// own transport prelude.
pub const BOOTSTRAP: &str = include_str!("bootstrap.js");

/// The page script with the prelude of an engine whose transport is
/// `transport` (a JavaScript function of one JSON string), with the log
/// level's debug flag and the animation frames `_painted` waits after the
/// viewport has its size (1 for an engine whose snapshot itself waits for
/// the next rendering update, 0 for one whose snapshot waits for a frame
/// drawn after it was asked for, else 2).
pub fn page_script(transport: &str, paint_frames: u32) -> String {
    let debug = crate::log::enabled(crate::log::Level::Debug);
    format!(
        "window.__jnvTransport = {transport};\nwindow.__jnvDebug = {debug};\nwindow.__jnvPaintFrames = {};\n{BOOTSTRAP}",
        paint_frames
    )
}

/// [`page_script`] with the input acknowledgements on (`window.__jnvAck`:
/// every real engine keeps its input order by them, the macOS one beside
/// WebKit's own calls) for an engine that injects it into every frame.
pub fn page_script_ack(transport: &str, paint_frames: u32) -> String {
    format!("window.__jnvAck = true;\n{}", page_script(transport, paint_frames))
}

/// The main loop's wake, installed by an engine with a native loop.
static WAKE: OnceLock<fn()> = OnceLock::new();

/// Install the wake every [`HostTx`] calls after a send (the first call
/// wins). The channel loop installs none: it blocks on the channel itself.
#[cfg_attr(not(any(target_os = "macos", target_os = "linux")), allow(dead_code))]
pub fn set_wake(f: fn()) {
    let _ = WAKE.set(f);
}

/// Wake the main loop, when an engine installed a wake.
pub fn wake() {
    if let Some(f) = WAKE.get() {
        f();
    }
}

/// The helper's own temporary directory (`$TMPDIR/jupynvim-web-<pid>-*`),
/// set once by `main` before the engine starts.
static TMPDIR: OnceLock<PathBuf> = OnceLock::new();

pub fn set_tmpdir(p: PathBuf) {
    let _ = TMPDIR.set(p);
}

pub fn tmpdir() -> Option<&'static Path> {
    TMPDIR.get().map(PathBuf::as_path)
}

/// The engine names a hello may ask for: a preference (`auto`, `webkit`,
/// `chrome`), the test engine, or one Linux WebKit engine by its own name
/// (the engine suite runs each).
pub fn known_preference(p: &str) -> bool {
    matches!(p, "auto" | "webkit" | "webkitgtk" | "wpe" | "chrome" | "fake")
}

/// The text a refused preference gets.
/// How long a shutdown waits for a store's writer to go: well inside the
/// 2 s the library gives a helper that was told to go.
const WRITER_WAIT: std::time::Duration = std::time::Duration::from_millis(1000);

/// End `pid`, the WebKit network process that owns the store under the
/// helper's temp dir, with SIGKILL (no crash report) and wait until it
/// writes no more. It would see the helper go only after the helper is
/// gone, so a removal that did not wait for it races its writes: the
/// removal meets a file made behind it and fails, or the process makes the
/// directories again. The store is the helper's alone and dies with it.
/// `is_it` says whether `pid` still runs that process.
#[cfg_attr(not(any(target_os = "macos", target_os = "linux")), allow(dead_code))]
pub fn end_writer(pid: i32, is_it: impl Fn(i32) -> bool) {
    if pid <= 0 {
        return;
    }
    let start = std::time::Instant::now();
    if is_it(pid) {
        // SAFETY: one positive pid, checked just above to be the engine's.
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
    while is_it(pid) {
        if start.elapsed() >= WRITER_WAIT {
            log!(crate::log::Level::Warn, "the network process {pid} still runs {} ms after SIGKILL", WRITER_WAIT.as_millis());
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    log!(crate::log::Level::Debug, "the network process {pid} went after {:.1} ms", start.elapsed().as_secs_f64() * 1000.0);
}

pub const PREFERENCES: &str = "use auto, webkit, chrome, webkitgtk, wpe or fake";

/// Whether one engine can run here, checked without starting anything.
#[derive(Clone, Debug, PartialEq)]
pub struct Avail {
    pub engine: String,
    pub ok: bool,
    pub why: String,
    /// The executable, for engines that run one (Chrome).
    pub path: Option<String>,
}

/// The system WebKit engines, in the order `auto` and `webkit` try them.
fn system_webkits() -> &'static [&'static str] {
    if cfg!(target_os = "macos") {
        &["wkwebview"]
    } else {
        &["webkitgtk", "wpe"]
    }
}

/// Whether an X display name (`DISPLAY`) leads to an X server of this
/// host through a local socket, read as Xlib and XCB read it:
/// `[protocol/][host]:number[.screen]`. No host, the host `unix`, the
/// protocol `unix` or `local`, or a name that is a socket path (it starts
/// with `/`) is a local socket. Any other host (`localhost:10.0`, which
/// ssh's X forwarding sets; `127.0.0.1:0`; `[::1]:0`; `otherhost:0`) or
/// another protocol (`tcp`, `inet`, `inet6`) is a TCP connection: a
/// forwarded or remote display, with no shared memory with this host, so
/// every frame drawn on it would cross that connection. A name with no
/// colon names no display; it is left to GTK, which opens none.
pub fn x_display_is_local(name: &str) -> bool {
    if name.starts_with('/') {
        return true;
    }
    let rest = match name.split_once('/') {
        Some(("unix" | "local", rest)) => rest,
        Some(_) => return false,
        None => name,
    };
    match rest.rfind(':') {
        Some(colon) => matches!(&rest[..colon], "" | "unix"),
        None => true,
    }
}

/// Where WebKitGTK draws, decided from `DISPLAY` and `WAYLAND_DISPLAY`
/// alone (nothing connects).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GtkSession {
    /// GDK's X11 backend, on an X display of this host (an X server, or a
    /// Wayland session's XWayland).
    X11,
    /// GDK's Wayland backend on headless displays of the helper's own: on a
    /// Wayland session without XWayland (`forwarded` none), or where
    /// `DISPLAY` names an X display that is not on this host (`forwarded`
    /// names it), which the engine never connects to.
    OwnWayland { forwarded: Option<String> },
    /// No display at all.
    None,
}

/// [`GtkSession`] for these values of `DISPLAY` and `WAYLAND_DISPLAY` (an
/// empty value is no value).
pub fn gtk_session(display: Option<&str>, wayland: Option<&str>) -> GtkSession {
    match (display.filter(|d| !d.is_empty()), wayland.filter(|w| !w.is_empty())) {
        (Some(d), _) if x_display_is_local(d) => GtkSession::X11,
        (Some(d), _) => GtkSession::OwnWayland { forwarded: Some(d.to_string()) },
        (None, Some(_)) => GtkSession::OwnWayland { forwarded: None },
        (None, None) => GtkSession::None,
    }
}

/// [`gtk_session`] of this process's environment.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn gtk_session_here() -> GtkSession {
    let var = |k: &str| std::env::var_os(k).map(|v| v.to_string_lossy().into_owned());
    gtk_session(var("DISPLAY").as_deref(), var("WAYLAND_DISPLAY").as_deref())
}

/// What a reason says of an X display that is not on this host.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn forwarded_note(display: &str) -> String {
    format!("the X display {display} is not on this host (a forwarded or remote display, where every frame would cross the connection)")
}

/// The engines `pref` allows, in the order `select` tries them.
fn candidates(pref: &str) -> Vec<&'static str> {
    match pref {
        "fake" => vec!["fake"],
        "chrome" => vec!["chrome"],
        "webkitgtk" => vec!["webkitgtk"],
        "wpe" => vec!["wpe"],
        "webkit" => system_webkits().to_vec(),
        _ => system_webkits().iter().copied().chain(["chrome"]).collect(),
    }
}

/// Whether `engine` can run here (its libraries load, a desktop session
/// for WebKitGTK, an executable for Chrome). Starts nothing.
fn avail(engine: &str, chrome: &[String]) -> Avail {
    let (ok, why) = match engine {
        "fake" => (true, "the test engine".to_string()),
        "chrome" => return chrome::find(chrome),
        #[cfg(target_os = "macos")]
        "wkwebview" => mac::available(),
        #[cfg(target_os = "linux")]
        "webkitgtk" => {
            // WebKitGTK renders through GDK's X11 backend on an X display of
            // this host (X11 or XWayland), and through its Wayland backend
            // on headless displays of the helper's own (libwayland-server)
            // on a Wayland session without XWayland or where DISPLAY names
            // an X display that is not on this host (`gtk_session`); with
            // no display at all there is no desktop session.
            match gtk_session_here() {
                GtkSession::OwnWayland { forwarded } => {
                    let note = forwarded.as_deref().map(forwarded_note);
                    match (gtk_sys::load(), wl_headless::load()) {
                        (Ok(g), Ok(_)) if g.wayland.is_some() => (
                            true,
                            format!(
                                "the system WebKitGTK {} ({}) on headless Wayland displays of the helper's own{}",
                                g.wk.version(),
                                g.api,
                                note.map(|n| format!(", as {n}")).unwrap_or_default()
                            ),
                        ),
                        (Ok(_), Ok(_)) => (
                            false,
                            match note {
                                None => "this GTK has no Wayland backend, which WebKitGTK needs on a Wayland session without XWayland".to_string(),
                                Some(n) => format!("{n}, and this GTK has no Wayland backend to draw on displays of the helper's own instead; WPE renders without a display"),
                            },
                        ),
                        (Err(e), _) | (_, Err(e)) => (false, match note {
                            None => e,
                            Some(n) => format!("{n}, and WebKitGTK cannot draw on displays of the helper's own instead: {e}"),
                        }),
                    }
                }
                GtkSession::None => (false, "no display here (DISPLAY and WAYLAND_DISPLAY are not set); WPE renders without one".to_string()),
                GtkSession::X11 => match gtk_sys::load() {
                    Ok(g) => (true, format!("the system WebKitGTK {} ({})", g.wk.version(), g.api)),
                    Err(e) => (false, e),
                },
            }
        }
        #[cfg(target_os = "linux")]
        "wpe" => match wpe_sys::load() {
            Ok(w) => (true, format!("the system WPE WebKit {} (API {})", w.wk.version(), w.api_name)),
            Err(e) => (false, e),
        },
        other => (false, format!("this build of the helper has no {other} engine")),
    };
    Avail { engine: engine.into(), ok, why, path: None }
}

/// The engines `pref` allows, in the order `select` tries them, each with
/// whether it can run here and why. Starts nothing. `chrome` is the
/// hello's list of Chrome executables, tried before the usual places.
pub fn availability(pref: &str, chrome: &[String]) -> Vec<Avail> {
    candidates(pref).into_iter().map(|e| avail(e, chrome)).collect()
}

/// The probe child's kind of a Linux WebKit engine.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn probe_kind(engine: &str) -> Option<&'static str> {
    match engine {
        "webkitgtk" => Some("gtk"),
        "wpe" => Some("wpe"),
        _ => None,
    }
}

/// Start the first engine `pref` allows that can run and starts, with why
/// each engine tried before it could not (the hello names them), or say
/// why each one cannot, as `(engine, why)`. Each engine is checked only
/// when its turn comes, and a Linux WebKit engine starts in a probe child
/// first: WebKit aborts its process when its sandbox cannot start.
/// `sandbox` false renders without the browser
/// sandbox (Linux WebKit, and Chrome anywhere). `scale` is the first
/// request's, a Chrome's real scale. `fake` (tests only) is never picked by
/// `auto`, and `chrome_tests` (the hello's test settings) reach only Chrome.
#[allow(clippy::type_complexity)]
pub fn select(
    pref: &str,
    chrome: &[String],
    tx: &HostTx,
    sandbox: bool,
    scale: f64,
    chrome_tests: &chrome::ChromeTests,
) -> Result<(Box<dyn Engine>, Vec<(String, String)>), Vec<(String, String)>> {
    #[cfg(target_os = "linux")]
    {
        // The variable WebKit reads; never inherited silently.
        if sandbox {
            std::env::remove_var("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS");
        } else {
            std::env::set_var("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "1");
        }
    }
    let mut reasons = Vec::new();
    for name in candidates(pref) {
        let a = avail(name, chrome);
        if !a.ok {
            reasons.push((a.engine, a.why));
            continue;
        }
        #[cfg(target_os = "linux")]
        if let Some(kind) = probe_kind(name) {
            let tmp = tmpdir().map(Path::to_path_buf).unwrap_or_else(std::env::temp_dir);
            if let Err(why) = linux_probe::probe_engine(kind, sandbox, &tmp) {
                reasons.push((a.engine, why));
                continue;
            }
        }
        match start(&a, tx, sandbox, scale, chrome_tests) {
            Ok(e) => return Ok((e, reasons)),
            Err(why) => reasons.push((a.engine, why)),
        }
    }
    Err(reasons)
}

fn start(a: &Avail, tx: &HostTx, sandbox: bool, scale: f64, chrome_tests: &chrome::ChromeTests) -> Result<Box<dyn Engine>, String> {
    match a.engine.as_str() {
        "fake" => Ok(Box::new(fake::FakeEngine::new(tx.clone()))),
        "chrome" => {
            let path = a.path.as_deref().ok_or("no Chrome path")?;
            chrome::ChromeEngine::new(tx.clone(), Path::new(path), sandbox, scale, chrome_tests.clone()).map(|e| Box::new(e) as Box<dyn Engine>)
        }
        #[cfg(target_os = "macos")]
        "wkwebview" => mac::MacEngine::new(tx.clone()).map(|e| Box::new(e) as Box<dyn Engine>),
        #[cfg(target_os = "linux")]
        "webkitgtk" => gtk::GtkEngine::new(tx.clone()).map(|e| Box::new(e) as Box<dyn Engine>),
        #[cfg(target_os = "linux")]
        "wpe" => wpe::WpeEngine::new(tx.clone()).map(|e| Box::new(e) as Box<dyn Engine>),
        other => Err(format!("this build of the helper cannot start {other}")),
    }
}

/// The channel loop: block on the host's channel up to the next deadline,
/// handle everything, repeat, until the host decides to exit.
pub fn run_channel_loop(host: &mut Host, engine: &mut dyn Engine) -> i32 {
    loop {
        let deadline = host.next_deadline();
        if let Some(code) = host.turn(engine, Block::Until(deadline)) {
            return code;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::process::{Command, Stdio};
    use std::time::Duration;

    use super::{copy_clip, device_clip, gtk_session, x_display_is_local, DeviceClip, GtkSession, InputKind};

    /// An X display name is local only when it leads to a socket of this
    /// host; a host name (what ssh's X forwarding sets) or a network
    /// protocol is a TCP connection.
    #[test]
    fn x_display_names_local_and_not() {
        for d in [":0", ":0.0", ":99", ":1.1", "unix:0", "unix:10.0", "unix/:0", "local/:1", "/private/tmp/com.apple.launchd.x/org.xquartz:0", ":jnv-none"] {
            assert!(x_display_is_local(d), "{d} is a display of this host");
        }
        for d in ["localhost:10.0", "localhost:10", "127.0.0.1:0", "[::1]:0", "::1:0", "otherhost:0", "login1.example.org:12.0", "172.22.0.1:0", "tcp/localhost:10", "inet/:0", "inet6/[::1]:0", "host::0"] {
            assert!(!x_display_is_local(d), "{d} is not on this host");
        }
    }

    /// Where WebKitGTK draws: X11 only on an X display of this host; a
    /// forwarded X display, like a Wayland session without XWayland, gets
    /// the helper's own Wayland displays; no display, none.
    #[test]
    fn gtk_session_by_display() {
        assert_eq!(gtk_session(Some(":0"), None), GtkSession::X11);
        assert_eq!(gtk_session(Some(":0"), Some("wayland-0")), GtkSession::X11, "XWayland");
        assert_eq!(gtk_session(Some("localhost:10.0"), None), GtkSession::OwnWayland { forwarded: Some("localhost:10.0".into()) });
        assert_eq!(gtk_session(Some("localhost:10.0"), Some("wayland-0")), GtkSession::OwnWayland { forwarded: Some("localhost:10.0".into()) });
        assert_eq!(gtk_session(None, Some("wayland-0")), GtkSession::OwnWayland { forwarded: None });
        assert_eq!(gtk_session(Some(""), Some("wayland-0")), GtkSession::OwnWayland { forwarded: None }, "an empty DISPLAY is none");
        assert_eq!(gtk_session(None, None), GtkSession::None);
        assert_eq!(gtk_session(Some(""), Some("")), GtkSession::None);
    }

    /// A focus change is an input of its own kind, named as the protocol
    /// names it.
    #[test]
    fn focus_and_blur_are_input_kinds() {
        for name in ["focus", "blur"] {
            let k = InputKind::parse(name);
            assert!(k.is_some(), "{name} is an input type");
            assert_eq!(k.map(InputKind::name), Some(name));
        }
        assert_ne!(InputKind::parse("focus"), InputKind::parse("blur"));
        assert_eq!(InputKind::parse("focusin"), None);
    }

    /// A frame is `round(side x s)` pixels from its clip's rounded origin,
    /// moved in where it would end past what the engine drew; one pixel
    /// short of it is said (`have_w`, `have_h`), more is an error.
    #[test]
    fn a_device_clip_is_the_frame_inside_what_the_engine_drew() {
        // Whole clips are what they were.
        assert_eq!(device_clip([0.0, 0.0, 100.0, 50.0], 1.0, (100, 50)), Ok(DeviceClip { x: 0, y: 0, w: 100, h: 50, have_w: 100, have_h: 50 }));
        assert_eq!(device_clip([10.0, 5.0, 20.0, 30.0], 2.0, (200, 100)), Ok(DeviceClip { x: 20, y: 10, w: 40, h: 60, have_w: 40, have_h: 60 }));
        assert_eq!(device_clip([26.0, 0.0, 26.0, 10.0], 1.5, (150, 15)), Ok(DeviceClip { x: 39, y: 0, w: 39, h: 15, have_w: 39, have_h: 15 }));
        // An origin and a width that both round up end a pixel past a 100
        // px surface: the frame moves in.
        assert_eq!(device_clip([10.5, 0.0, 89.5, 40.0], 1.0, (100, 50)), Ok(DeviceClip { x: 10, y: 0, w: 90, h: 40, have_w: 90, have_h: 40 }));
        assert_eq!(device_clip([0.0, 10.5, 40.0, 39.5], 1.0, (100, 50)), Ok(DeviceClip { x: 0, y: 10, w: 40, h: 40, have_w: 40, have_h: 40 }));
        // A fractional side: the frame is its rounding, inside a surface
        // of the whole CSS pixel above it.
        assert_eq!(device_clip([0.0, 0.0, 123.4, 50.5], 2.25, (279, 115)), Ok(DeviceClip { x: 0, y: 0, w: 278, h: 114, have_w: 278, have_h: 114 }));
        // A surface that ends inside the frame's last pixel is one short.
        assert_eq!(device_clip([0.0, 0.0, 93.0, 40.0], 1.5, (139, 60)), Ok(DeviceClip { x: 0, y: 0, w: 140, h: 60, have_w: 139, have_h: 60 }));
        assert_eq!(device_clip([0.0, 0.0, 40.0, 93.0], 1.5, (60, 139)), Ok(DeviceClip { x: 0, y: 0, w: 60, h: 140, have_w: 60, have_h: 139 }));
        // Two short, or nothing drawn, is an error that names both sizes.
        let e = device_clip([0.0, 0.0, 93.0, 40.0], 1.5, (138, 60)).unwrap_err();
        assert!(e.contains("140 x 60") && e.contains("138 x 60"), "{e}");
        let e = device_clip([0.0, 0.0, 40.0, 93.0], 1.5, (60, 138)).unwrap_err();
        assert!(e.contains("60 x 140") && e.contains("60 x 138"), "{e}");
        let e = device_clip([0.0, 0.0, 1.0, 1.0], 1.0, (0, 5)).unwrap_err();
        assert!(e.contains("1 x 1") && e.contains("0 x 5"), "{e}");
        // A frame is never less than one pixel a side.
        assert_eq!(device_clip([3.0, 3.0, 0.2, 0.2], 1.0, (10, 10)), Ok(DeviceClip { x: 3, y: 3, w: 1, h: 1, have_w: 1, have_h: 1 }));
    }

    /// The copy of a clip: the source's pixels at the clip, a missing last
    /// column and row repeating their neighbours.
    #[test]
    fn a_clip_is_copied_and_a_missing_last_column_and_row_repeat() {
        // A 3 x 2 source with a stride of 4 pixels; pixel (x, y) holds
        // 10 y + x in each byte.
        let px = |v: u8| [v, v, v, 255];
        let src: Vec<u8> = [0, 1, 2, 99, 10, 11, 12, 99].into_iter().flat_map(px).collect();
        let whole = DeviceClip { x: 0, y: 0, w: 3, h: 2, have_w: 3, have_h: 2 };
        let mut out = vec![7u8; 3 * 2 * 4];
        copy_clip(&src, 16, &whole, &mut out);
        assert_eq!(out, [0, 1, 2, 10, 11, 12].into_iter().flat_map(px).collect::<Vec<u8>>());
        let inner = DeviceClip { x: 1, y: 1, w: 2, h: 1, have_w: 2, have_h: 1 };
        let mut out = vec![7u8; 2 * 4];
        copy_clip(&src, 16, &inner, &mut out);
        assert_eq!(out, [11, 12].into_iter().flat_map(px).collect::<Vec<u8>>());
        // One column and one row short: each repeats the one before.
        let short = DeviceClip { x: 1, y: 0, w: 3, h: 3, have_w: 2, have_h: 2 };
        let mut out = vec![7u8; 3 * 3 * 4];
        copy_clip(&src, 16, &short, &mut out);
        assert_eq!(out, [1, 2, 2, 11, 12, 12, 11, 12, 12].into_iter().flat_map(px).collect::<Vec<u8>>());
    }

    /// The stand-in for WebKit's network process: one process, as it is, so
    /// SIGKILL ends every write of it (a shell loop's `mkdir` children would
    /// outlive the shell).
    #[test]
    #[ignore = "started by a_removal_after_end_writer_is_final"]
    fn a_writer_that_never_stops() {
        let Some(dir) = std::env::var_os("JNV_TEST_WRITER_DIR").map(std::path::PathBuf::from) else { return };
        loop {
            let _ = std::fs::create_dir_all(&dir);
            let _ = std::fs::write(dir.join("f"), b"x");
        }
    }

    /// A removal after `end_writer` is final: the writer keeps making its
    /// files until it is killed, so a removal beside it fails or is undone,
    /// and one after it holds.
    #[test]
    fn a_removal_after_end_writer_is_final() {
        let root = std::env::temp_dir().join(format!("jnv-end-writer-{}", std::process::id()));
        let dir = root.join("store").join("x");
        let child = Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", "engine::tests::a_writer_that_never_stops"])
            .env("JNV_TEST_WRITER_DIR", &dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let child = RefCell::new(child);
        let pid = child.borrow().id() as i32;
        while !dir.join("f").exists() {
            std::thread::sleep(Duration::from_millis(1));
        }
        super::end_writer(pid, |_| matches!(child.borrow_mut().try_wait(), Ok(None)));
        let removed = std::fs::remove_dir_all(&root);
        std::thread::sleep(Duration::from_millis(50));
        let back = root.exists();
        let _ = child.borrow_mut().kill();
        let _ = child.borrow_mut().wait();
        let _ = std::fs::remove_dir_all(&root);
        assert!(removed.is_ok() && !back, "removed {removed:?}, the directories made again: {back}");
    }

    #[test]
    fn end_writer_leaves_a_process_that_is_not_the_writer() {
        let mut child = Command::new("/bin/sleep").arg("30").stdin(Stdio::null()).spawn().unwrap();
        super::end_writer(child.id() as i32, |_| false);
        assert!(child.try_wait().unwrap().is_none(), "it still runs");
        child.kill().unwrap();
        child.wait().unwrap();
    }
}
