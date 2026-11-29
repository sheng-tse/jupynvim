//! The macOS engine: WKWebView views through the Objective-C host in
//! `src/mac/host.m` (compiled by build.rs), on the Cocoa run loop.
//!
//! The main thread runs `[NSApp run]` ([`run_cocoa`]). The host and the
//! engine live in a thread local there; a turn of the host runs from a
//! main-queue callback that the wake posts (one per burst of messages:
//! [`post_turn`] posts only when none is pending) and from one timer armed
//! at the host's next deadline (a generation counter drops timers a later
//! turn replaced). The host's `turn` returning an exit code stops the run
//! loop.
//!
//! Engine callbacks from Cocoa (a load finished, a page message, a
//! snapshot, a page process ended) only send an event to the host's
//! channel, never call the host, so nothing re-enters it.
//!
//! Snapshots are drawn by the host straight into a shared memory frame
//! region made here for the snapshot's token (premultiplied RGBA), so the
//! host's `frame::normalize` only un-premultiplies in place.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Instant;

use jupynvim::web::shm::{self, ShmMapMut};

use super::{
    Engine, EngineEvent, HostTx, InputEvent, InputKind, LoopKind, PixelFormat, Pixels, Snapshot, ViewId, ViewSpec, MOD_ALT, MOD_CTRL,
    MOD_META, MOD_SHIFT,
};
use crate::host::{Block, Host};
use crate::log::Level;

#[repr(C)]
struct JnvwCb {
    ctx: *mut c_void,
    loaded: extern "C" fn(*mut c_void, u64, i32, *const c_char),
    page: extern "C" fn(*mut c_void, u64, *const c_char, usize),
    alloc: extern "C" fn(*mut c_void, u64, u32, u32, *mut u32) -> *mut u8,
    snapshot: extern "C" fn(*mut c_void, u64, u64, i32, u32, u32, *const c_char),
    crashed: extern "C" fn(*mut c_void, u64),
}

const JNVW_OK: i32 = 0;
const JNVW_EXISTS: i32 = -1;
const JNVW_NO_SCALE_SPI: i32 = -2;
const JNVW_NO_NETWORK_SPI: i32 = -4;

const MOUSE_DOWN: i32 = 0;
const MOUSE_UP: i32 = 1;
const MOUSE_MOVE: i32 = 2;
const MOUSE_DRAG: i32 = 3;
const MOUSE_WHEEL: i32 = 4;

// The frameworks the host uses, linked wherever this module is (the helper
// and its unit tests; never the integration test programs).
#[link(name = "AppKit", kind = "framework")]
#[link(name = "WebKit", kind = "framework")]
#[link(name = "Foundation", kind = "framework")]
#[link(name = "CoreGraphics", kind = "framework")]
#[link(name = "QuartzCore", kind = "framework")]
extern "C" {
    fn jnvw_mac_available(why: *mut c_char, n: usize) -> i32;
    fn jnvw_mac_store_on_disk() -> i32;
    fn jnvw_mac_dns_prefetch_switch() -> i32;
    fn jnvw_mac_init(cb: *const JnvwCb, bootstrap: *const c_char, len: usize, tmpdir: *const c_char, err: *mut c_char, n: usize) -> i32;
    fn jnvw_mac_run();
    fn jnvw_mac_post(f: extern "C" fn(*mut c_void), arg: *mut c_void);
    fn jnvw_mac_after(ms: u64, f: extern "C" fn(*mut c_void), arg: *mut c_void);
    fn jnvw_mac_view_new(view: u64, css_w: f64, css_h: f64, scale: f64, network: i32, javascript: i32, focused: i32) -> i32;
    fn jnvw_mac_view_focus(view: u64, on: i32);
    fn jnvw_mac_view_load(view: u64, html: *const c_char, len: usize, base_url: *const c_char);
    fn jnvw_mac_view_resize(view: u64, css_w: f64, css_h: f64, scale: f64);
    fn jnvw_mac_view_js(view: u64, src: *const c_char, len: usize);
    fn jnvw_mac_view_snapshot(view: u64, x: u32, y: u32, w: u32, h: u32, token: u64);
    fn jnvw_mac_view_mouse(view: u64, kind: i32, x: f64, y: f64, button: i32, clicks: i32, mods: u32, dx: f64, dy: f64);
    fn jnvw_mac_view_key(view: u64, down: i32, keycode: u16, chars: *const c_char, chars_nomod: *const c_char, mods: u32);
    fn jnvw_mac_view_pid(view: u64) -> i32;
    fn jnvw_mac_network_pid() -> i32;
    fn jnvw_mac_view_free(view: u64);
    fn jnvw_mac_quit();
    fn jnvw_mac_activity(on: i32);
    fn jnvw_mac_version(out: *mut c_char, n: usize);
    fn jnvw_mac_aux_pids(out: *mut i32, n: i32) -> i32;
    fn jnvw_mac_app_state(policy: *mut i32, active: *mut i32, activations: *mut u64, menus_closed: *mut u64);
}

fn text_of(buf: &[c_char]) -> String {
    let bytes: Vec<u8> = buf.iter().take_while(|&&c| c != 0).map(|&c| c as u8).collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

/// Whether WKWebView can run here, and why (starts nothing).
pub fn available() -> (bool, String) {
    let mut why = [0 as c_char; 512];
    // SAFETY: the host writes a NUL-terminated text of at most 512 bytes.
    let ok = unsafe { jnvw_mac_available(why.as_mut_ptr(), why.len()) } == 1;
    (ok, text_of(&why))
}

// ----- callbacks from the host (main thread, from the run loop) -----

/// What the callbacks reach: the host's channel and the frame regions of
/// the snapshots in flight, by token. Lives for the life of the process.
struct Cb {
    tx: HostTx,
    regions: RefCell<HashMap<u64, ShmMapMut>>,
}

fn cb_of(ctx: *mut c_void) -> &'static Cb {
    // SAFETY: `ctx` is the leaked `Cb` given to jnvw_mac_init.
    unsafe { &*(ctx as *const Cb) }
}

fn opt_text(p: *const c_char) -> Option<String> {
    // SAFETY: the host passes NULL or a NUL-terminated string.
    (!p.is_null()).then(|| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

extern "C" fn cb_loaded(ctx: *mut c_void, view: u64, ok: i32, err: *const c_char) {
    cb_of(ctx).tx.event(EngineEvent::Loaded { view, ok: ok != 0, error: opt_text(err) });
}

extern "C" fn cb_page(ctx: *mut c_void, view: u64, json: *const c_char, len: usize) {
    if json.is_null() {
        return;
    }
    // SAFETY: the host passes `len` bytes at `json`.
    let bytes = unsafe { std::slice::from_raw_parts(json as *const u8, len) };
    // The host's input queue stopped waiting for the page's
    // acknowledgements at its bound (`mac/host.m`).
    if bytes == br#"{"t":"ibound"}"# {
        log!(Level::Info, "view {view}: the page did not acknowledge its input within 1000 ms; sending on");
        return;
    }
    // A view freed soon after a wheel was released later (`mac/host.m`,
    // jnvw_mac_view_free): it is gone from the host already.
    if bytes.starts_with(br#"{"t":"irelease""#) {
        let v: serde_json::Value = serde_json::from_slice(bytes).unwrap_or_default();
        log!(
            Level::Debug,
            "view {view}: released {} ms after its close, which came {} ms after its last wheel",
            v["held_ms"],
            v["after_wheel_ms"]
        );
        return;
    }
    cb_of(ctx).tx.event(EngineEvent::Page { view, json: String::from_utf8_lossy(bytes).into_owned() });
}

extern "C" fn cb_alloc(ctx: *mut c_void, token: u64, w: u32, h: u32, stride: *mut u32) -> *mut u8 {
    let cb = cb_of(ctx);
    let len = w as usize * h as usize * 4;
    match shm::create(len) {
        Ok(mut m) => {
            let p = m.as_mut_slice().as_mut_ptr();
            if !stride.is_null() {
                // SAFETY: the host passes a valid pointer for the stride.
                unsafe { *stride = w * 4 };
            }
            match cb.regions.try_borrow_mut() {
                Ok(mut r) => {
                    r.insert(token, m);
                    p
                }
                Err(_) => null_mut(),
            }
        }
        Err(e) => {
            log!(Level::Warn, "no shared memory for a {w} x {h} snapshot: {e}");
            null_mut()
        }
    }
}

extern "C" fn cb_snapshot(ctx: *mut c_void, view: u64, token: u64, ok: i32, w: u32, h: u32, err: *const c_char) {
    let cb = cb_of(ctx);
    let region = cb.regions.try_borrow_mut().ok().and_then(|mut r| r.remove(&token));
    let result = if ok != 0 {
        match region {
            Some(m) => Ok(Snapshot { width: w, height: h, stride: w * 4, format: PixelFormat::RgbaPremul, data: Pixels::Shm(m) }),
            None => Err("the snapshot's memory is gone".to_string()),
        }
    } else {
        Err(opt_text(err).unwrap_or_else(|| "the snapshot failed".into()))
    };
    cb.tx.event(EngineEvent::Snapshot { view, token, result });
}

extern "C" fn cb_crashed(ctx: *mut c_void, view: u64) {
    cb_of(ctx).tx.event(EngineEvent::Crashed { view, reason: "the page's WebContent process ended".into() });
}

// ----- the Cocoa loop -----

thread_local! {
    static LOOP: RefCell<Option<(Host, Box<dyn Engine>)>> = const { RefCell::new(None) };
    static CODE: Cell<Option<i32>> = const { Cell::new(None) };
}

/// A turn is posted and has not run yet.
static PENDING: AtomicBool = AtomicBool::new(false);
/// The generation of the one timer that may run a turn.
static GEN: AtomicU64 = AtomicU64::new(0);

/// The wake: post one turn unless one is pending (any thread).
pub fn post_turn() {
    if !PENDING.swap(true, Ordering::SeqCst) {
        // SAFETY: posting a plain function with no argument.
        unsafe { jnvw_mac_post(turn_cb, null_mut()) };
    }
}

extern "C" fn turn_cb(_: *mut c_void) {
    PENDING.store(false, Ordering::SeqCst);
    LOOP.with(|l| {
        let Ok(mut g) = l.try_borrow_mut() else {
            // A turn is running further up this stack: run again after it.
            post_turn();
            return;
        };
        let Some((host, eng)) = g.as_mut() else { return };
        if CODE.with(Cell::get).is_some() {
            return;
        }
        match host.turn(eng.as_mut(), Block::No) {
            Some(code) => {
                CODE.with(|c| c.set(Some(code)));
                GEN.fetch_add(1, Ordering::SeqCst);
                // SAFETY: on the main thread, inside the run loop.
                unsafe { jnvw_mac_quit() };
            }
            None => arm(host.next_deadline()),
        }
    });
}

/// One timer for the host's next deadline; every earlier one is stale.
fn arm(deadline: Option<Instant>) {
    let gen = GEN.fetch_add(1, Ordering::SeqCst) + 1;
    let Some(t) = deadline else { return };
    let ms = t.saturating_duration_since(Instant::now()).as_micros().div_ceil(1000) as u64;
    // SAFETY: the argument is a plain number, never dereferenced.
    unsafe { jnvw_mac_after(ms, timer_cb, gen as usize as *mut c_void) };
}

extern "C" fn timer_cb(arg: *mut c_void) {
    if arg as usize as u64 == GEN.load(Ordering::SeqCst) {
        turn_cb(null_mut());
    }
}

/// Run the host on the Cocoa run loop until it decides to exit; its exit
/// code, with the host and the engine back.
pub fn run_cocoa(host: Host, eng: Box<dyn Engine>) -> (i32, Host, Box<dyn Engine>) {
    LOOP.with(|l| *l.borrow_mut() = Some((host, eng)));
    CODE.with(|c| c.set(None));
    post_turn();
    // SAFETY: on the main thread; returns after jnvw_mac_quit.
    unsafe { jnvw_mac_run() };
    let (host, eng) = LOOP.with(|l| l.borrow_mut().take()).expect("the Cocoa loop keeps its host and engine");
    (CODE.with(Cell::get).unwrap_or(0), host, eng)
}

// ----- page processes of closed views -----

/// How long after a view is freed its page process may still run.
const REAP_MS: u64 = 1500;

thread_local! {
    /// The open views, for the reap check (main thread only).
    static OPEN: RefCell<Vec<ViewId>> = const { RefCell::new(Vec::new()) };
}

/// Whether `pid` runs WebKit's page process (checked before a signal, so a
/// reused pid is never signalled).
fn is_webcontent(pid: i32) -> bool {
    let mut buf = vec![0u8; 4 * libc::PATH_MAX as usize];
    // SAFETY: proc_pidpath writes at most the buffer's size.
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
    n > 0 && String::from_utf8_lossy(&buf[..n as usize]).contains("com.apple.WebKit.WebContent")
}

/// Whether `pid` runs WebKit's network process.
fn is_network(pid: i32) -> bool {
    let mut buf = vec![0u8; 4 * libc::PATH_MAX as usize];
    // SAFETY: proc_pidpath writes at most the buffer's size.
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
    n > 0 && String::from_utf8_lossy(&buf[..n as usize]).contains("com.apple.WebKit.Networking")
}

fn pid_runs(pid: i32) -> bool {
    // SAFETY: signal 0 only asks whether the pid exists.
    unsafe { libc::kill(pid, 0) == 0 }
}

/// End a page process of ours with SIGKILL (no crash report), when it
/// still runs WebKit's page process.
fn end_page_process(pid: i32, level: Level, why: &str) {
    if pid > 0 && pid_runs(pid) && is_webcontent(pid) {
        log!(level, "page process {pid} {why}; ending it (SIGKILL)");
        // SAFETY: a WebKit page process of this helper, checked just above.
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
}

/// `REAP_MS` after a view was freed: WebKit does not end a page process
/// whose script spins (a hung page), so one that still runs then, and that
/// no open view uses, is ended.
extern "C" fn reap_cb(arg: *mut c_void) {
    let pid = arg as usize as i32;
    // SAFETY: plain queries of open views.
    let used = OPEN.with(|o| o.borrow().iter().any(|&v| unsafe { jnvw_mac_view_pid(v) } == pid));
    if !used {
        end_page_process(pid, Level::Info, &format!("of a closed view still runs {REAP_MS} ms later"));
    }
}

// ----- the engine -----

struct MView {
    spec: ViewSpec,
}

/// The points a view side of `css` CSS pixels gets: the whole CSS pixel at
/// or above it. WebKit lays a view out at whole CSS pixels (a side of 93.2
/// points has a viewport of 94), so a whole view is the one whose drawing
/// covers its page's viewport; the frame is cut out of it.
fn points(css: f64) -> f64 {
    (css - 1e-9).ceil().max(1.0)
}

pub struct MacEngine {
    cb: &'static Cb,
    views: HashMap<ViewId, MView>,
    /// Open live views (the activity is held while there is one).
    live: usize,
    version: String,
}

/// The transport prelude: the page's handler, taken before any of the
/// document's scripts can replace `window.webkit`.
const TRANSPORT: &str = "(function (h) { return function (m) { h.postMessage(m); }; })(window.webkit.messageHandlers.jupynvim)";

impl MacEngine {
    /// Set up WebKit (once, on the main thread, before the helper's other
    /// threads start).
    pub fn new(tx: HostTx) -> Result<MacEngine, String> {
        let tmp = super::tmpdir().ok_or("the helper has no temp dir for WebKit's rule store")?;
        let tmpc = CString::new(tmp.as_os_str().as_bytes()).map_err(|_| "the temp dir's path holds a NUL")?;
        // One frame after the resize: the snapshot (afterScreenUpdates)
        // itself waits for the next presentation update. The page
        // acknowledges its input: the host's input queue keeps the order
        // of keys and wheels by it (`mac/host.m`).
        let script = super::page_script_ack(TRANSPORT, 1);
        let cb: &'static Cb = Box::leak(Box::new(Cb { tx, regions: RefCell::new(HashMap::new()) }));
        let raw = JnvwCb {
            ctx: cb as *const Cb as *mut c_void,
            loaded: cb_loaded,
            page: cb_page,
            alloc: cb_alloc,
            snapshot: cb_snapshot,
            crashed: cb_crashed,
        };
        let mut err = [0 as c_char; 1024];
        let t = Instant::now();
        // SAFETY: the host copies the callbacks and the script; the
        // strings are valid for the call.
        let rc = unsafe {
            jnvw_mac_init(&raw, script.as_ptr() as *const c_char, script.len(), tmpc.as_ptr(), err.as_mut_ptr(), err.len())
        };
        if rc != 0 {
            return Err(text_of(&err));
        }
        super::set_wake(post_turn);
        let mut v = [0 as c_char; 256];
        // SAFETY: the host writes at most 256 bytes, NUL-terminated.
        unsafe { jnvw_mac_version(v.as_mut_ptr(), v.len()) };
        let version = text_of(&v);
        log!(Level::Info, "{version} set up in {:.1} ms", t.elapsed().as_secs_f64() * 1000.0);
        // SAFETY: a plain query after jnvw_mac_init.
        if unsafe { jnvw_mac_store_on_disk() } == 0 {
            log!(Level::Info, "this macOS has no WebKit store on disk: views keep their storage in memory");
        }
        Ok(MacEngine { cb, views: HashMap::new(), live: 0, version })
    }

    fn mouse(&self, view: ViewId, kind: i32, ev: &InputEvent, button: i32) {
        // SAFETY: plain values; an unknown view is ignored by the host.
        unsafe { jnvw_mac_view_mouse(view, kind, ev.x, ev.y, button, ev.clicks as i32, ns_mods(ev.mods), ev.dx, ev.dy) };
    }

    fn key(&self, view: ViewId, down: bool, code: u16, chars: &str, nomod: &str, mods: u32) {
        let (Ok(c), Ok(n)) = (CString::new(chars), CString::new(nomod)) else { return };
        // SAFETY: two valid C strings for the call.
        unsafe { jnvw_mac_view_key(view, down as i32, code, c.as_ptr(), n.as_ptr(), mods) };
    }
}

/// The protocol's modifier mask as NSEventModifierFlags.
fn ns_mods(m: u8) -> u32 {
    let mut f = 0;
    if m & MOD_SHIFT != 0 {
        f |= 1 << 17;
    }
    if m & MOD_CTRL != 0 {
        f |= 1 << 18;
    }
    if m & MOD_ALT != 0 {
        f |= 1 << 19;
    }
    if m & MOD_META != 0 {
        f |= 1 << 20;
    }
    f
}

/// US layout keys by DOM `code`: (virtual key code, character, shifted).
const PRINTABLE: &[(&str, u16, char, char)] = &[
    ("KeyA", 0, 'a', 'A'),
    ("KeyS", 1, 's', 'S'),
    ("KeyD", 2, 'd', 'D'),
    ("KeyF", 3, 'f', 'F'),
    ("KeyH", 4, 'h', 'H'),
    ("KeyG", 5, 'g', 'G'),
    ("KeyZ", 6, 'z', 'Z'),
    ("KeyX", 7, 'x', 'X'),
    ("KeyC", 8, 'c', 'C'),
    ("KeyV", 9, 'v', 'V'),
    ("KeyB", 11, 'b', 'B'),
    ("KeyQ", 12, 'q', 'Q'),
    ("KeyW", 13, 'w', 'W'),
    ("KeyE", 14, 'e', 'E'),
    ("KeyR", 15, 'r', 'R'),
    ("KeyY", 16, 'y', 'Y'),
    ("KeyT", 17, 't', 'T'),
    ("Digit1", 18, '1', '!'),
    ("Digit2", 19, '2', '@'),
    ("Digit3", 20, '3', '#'),
    ("Digit4", 21, '4', '$'),
    ("Digit6", 22, '6', '^'),
    ("Digit5", 23, '5', '%'),
    ("Equal", 24, '=', '+'),
    ("Digit9", 25, '9', '('),
    ("Digit7", 26, '7', '&'),
    ("Minus", 27, '-', '_'),
    ("Digit8", 28, '8', '*'),
    ("Digit0", 29, '0', ')'),
    ("BracketRight", 30, ']', '}'),
    ("KeyO", 31, 'o', 'O'),
    ("KeyU", 32, 'u', 'U'),
    ("BracketLeft", 33, '[', '{'),
    ("KeyI", 34, 'i', 'I'),
    ("KeyP", 35, 'p', 'P'),
    ("KeyL", 37, 'l', 'L'),
    ("KeyJ", 38, 'j', 'J'),
    ("Quote", 39, '\'', '"'),
    ("KeyK", 40, 'k', 'K'),
    ("Semicolon", 41, ';', ':'),
    ("Backslash", 42, '\\', '|'),
    ("Comma", 43, ',', '<'),
    ("Slash", 44, '/', '?'),
    ("KeyN", 45, 'n', 'N'),
    ("KeyM", 46, 'm', 'M'),
    ("Period", 47, '.', '>'),
    ("Backquote", 50, '`', '~'),
    ("Space", 49, ' ', ' '),
];

/// Keys that are not characters, by DOM `code` (which equals their `key`):
/// (virtual key code, the characters AppKit gives them).
const SPECIAL: &[(&str, u16, &str)] = &[
    ("Enter", 36, "\r"),
    ("Tab", 48, "\t"),
    ("Backspace", 51, "\u{7f}"),
    ("Escape", 53, "\u{1b}"),
    ("Delete", 117, "\u{f728}"),
    ("Home", 115, "\u{f729}"),
    ("End", 119, "\u{f72b}"),
    ("PageUp", 116, "\u{f72c}"),
    ("PageDown", 121, "\u{f72d}"),
    ("ArrowLeft", 123, "\u{f702}"),
    ("ArrowRight", 124, "\u{f703}"),
    ("ArrowDown", 125, "\u{f701}"),
    ("ArrowUp", 126, "\u{f700}"),
    ("F1", 122, "\u{f704}"),
    ("F2", 120, "\u{f705}"),
    ("F3", 99, "\u{f706}"),
    ("F4", 118, "\u{f707}"),
    ("F5", 96, "\u{f708}"),
    ("F6", 97, "\u{f709}"),
    ("F7", 98, "\u{f70a}"),
    ("F8", 100, "\u{f70b}"),
    ("F9", 101, "\u{f70c}"),
    ("F10", 109, "\u{f70d}"),
    ("F11", 103, "\u{f70e}"),
    ("F12", 111, "\u{f70f}"),
];

/// A key for a typed character: (key code, unshifted character, shift).
/// Characters outside the US layout get key code 0 and their own text.
fn key_for_char(c: char) -> (u16, String, bool) {
    match c {
        '\n' | '\r' => return (36, "\r".into(), false),
        '\t' => return (48, "\t".into(), false),
        _ => {}
    }
    for &(_, kc, base, shifted) in PRINTABLE {
        if c == base {
            return (kc, base.to_string(), false);
        }
        if c == shifted {
            return (kc, base.to_string(), true);
        }
    }
    (0, c.to_string(), false)
}

/// The key code and characters of a key event, from its DOM `code` (or,
/// without one, its `key`).
pub fn key_parts(key: &str, code: &str, mods: u8) -> (u16, String, String) {
    let name = if code.is_empty() { key } else { code };
    if let Some(&(_, kc, chars)) = SPECIAL.iter().find(|(n, _, _)| *n == name || (code.is_empty() && *n == key)) {
        return (kc, chars.to_string(), chars.to_string());
    }
    if let Some(&(_, kc, base, shifted)) = PRINTABLE.iter().find(|(n, _, _, _)| *n == code) {
        let typed: String = if key.chars().count() == 1 {
            key.to_string()
        } else if mods & MOD_SHIFT != 0 {
            shifted.to_string()
        } else {
            base.to_string()
        };
        let chars = control_chars(&typed, mods);
        return (kc, chars, base.to_string());
    }
    if key.chars().count() == 1 {
        let c = key.chars().next().expect("one character");
        let (kc, base, _) = key_for_char(c);
        return (kc, control_chars(key, mods), base);
    }
    (0, String::new(), String::new())
}

/// With Control, a letter gives its control character, as AppKit does.
fn control_chars(typed: &str, mods: u8) -> String {
    if mods & MOD_CTRL != 0 {
        if let Some(c) = typed.chars().next().filter(|c| c.is_ascii_alphabetic()) {
            return char::from((c.to_ascii_lowercase() as u8) & 0x1f).to_string();
        }
    }
    typed.to_string()
}

/// The DOM `buttons` mask's first pressed button as a DOM `button`.
fn pressed_button(buttons: u8) -> Option<i32> {
    if buttons & 1 != 0 {
        Some(0)
    } else if buttons & 2 != 0 {
        Some(2)
    } else if buttons & 4 != 0 {
        Some(1)
    } else {
        None
    }
}

impl Engine for MacEngine {
    fn name(&self) -> &'static str {
        "wkwebview"
    }

    fn loop_kind(&self) -> LoopKind {
        LoopKind::Cocoa
    }

    fn version(&self) -> String {
        self.version.clone()
    }

    fn pids(&self) -> Vec<i32> {
        let mut out: Vec<i32> = Vec::new();
        let mut ids: Vec<ViewId> = self.views.keys().copied().collect();
        ids.sort_unstable();
        for v in ids {
            // SAFETY: a plain query.
            let p = unsafe { jnvw_mac_view_pid(v) };
            if p > 0 && !out.contains(&p) {
                out.push(p);
            }
        }
        let mut aux = [0i32; 8];
        // SAFETY: the host writes at most 8 pids.
        let n = unsafe { jnvw_mac_aux_pids(aux.as_mut_ptr(), aux.len() as i32) };
        for &p in &aux[..n.clamp(0, 8) as usize] {
            if p > 0 && !out.contains(&p) {
                out.push(p);
            }
        }
        out
    }

    fn create(&mut self, view: ViewId, spec: &ViewSpec) -> Result<(), String> {
        // SAFETY: plain values.
        let rc = unsafe {
            jnvw_mac_view_new(view, points(spec.css_width), points(spec.css_height), spec.scale, spec.network as i32, spec.javascript as i32, !spec.live as i32)
        };
        match rc {
            JNVW_OK => {}
            JNVW_EXISTS => return Err(format!("view {view} exists")),
            JNVW_NO_SCALE_SPI => return Err("this WebKit has no device scale override (_setOverrideDeviceScaleFactor:)".into()),
            JNVW_NO_NETWORK_SPI => return Err("this WebKit cannot keep a page off the network (_setAllowedNetworkHosts:)".into()),
            _ => return Err("WebKit could not make the view".into()),
        }
        // SAFETY: a plain query.
        if !spec.network && unsafe { jnvw_mac_dns_prefetch_switch() } == 0 {
            log!(Level::Debug, "view {view}: this WebKit has no switch for name prefetching (_setDNSPrefetchingEnabled:); the view's empty set of allowed hosts holds it");
        }
        if spec.live {
            self.live += 1;
            if self.live == 1 {
                // SAFETY: on the main thread.
                unsafe { jnvw_mac_activity(1) };
            }
        }
        self.views.insert(view, MView { spec: spec.clone() });
        OPEN.with(|o| o.borrow_mut().push(view));
        Ok(())
    }

    fn load(&mut self, view: ViewId, html: &[u8], base_url: &str) {
        let base = CString::new(base_url).unwrap_or_else(|_| CString::new(crate::host::DEFAULT_URL).expect("no NUL"));
        // SAFETY: `html` and `base` are valid for the call; the host copies
        // them.
        unsafe { jnvw_mac_view_load(view, html.as_ptr() as *const c_char, html.len(), base.as_ptr()) };
    }

    fn resize(&mut self, view: ViewId, css_w: f64, css_h: f64, scale: f64) {
        if let Some(v) = self.views.get_mut(&view) {
            v.spec.css_width = css_w;
            v.spec.css_height = css_h;
            v.spec.scale = scale;
        }
        // SAFETY: plain values.
        unsafe { jnvw_mac_view_resize(view, points(css_w), points(css_h), scale) };
    }

    /// The view's whole points ([`points`]): what WebKit lays a view of a
    /// fractional side out at.
    fn page_viewport(&self, _view: ViewId, spec: &ViewSpec) -> Option<(f64, f64)> {
        Some((points(spec.css_width), points(spec.css_height)))
    }

    fn run_js(&mut self, view: ViewId, source: &str) {
        // SAFETY: `source` is valid for the call; the host copies it.
        unsafe { jnvw_mac_view_js(view, source.as_ptr() as *const c_char, source.len()) };
    }

    /// The frame of `rect`, cut in device pixels out of the view's drawing
    /// of `round(points x scale)` pixels each way; the host takes the
    /// view's own pixels there and repeats a last column or row its surface
    /// ends inside.
    fn snapshot(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        let clip = match self.views.get(&view) {
            Some(v) => {
                let s = v.spec.scale;
                let px = |css: f64| (points(css) * s).round().clamp(0.0, u32::MAX as f64) as u32;
                super::device_clip(rect, s, (px(v.spec.css_width), px(v.spec.css_height)))
            }
            None => Err("no such view".into()),
        };
        match clip {
            // SAFETY: plain values; the result comes through cb_snapshot.
            Ok(c) => unsafe { jnvw_mac_view_snapshot(view, c.x, c.y, c.w, c.h, token) },
            Err(e) => self.cb.tx.event(EngineEvent::Snapshot { view, token, result: Err(e) }),
        }
    }

    fn input(&mut self, view: ViewId, ev: &InputEvent) {
        let mods = ns_mods(ev.mods);
        match ev.kind {
            InputKind::MouseDown => self.mouse(view, MOUSE_DOWN, ev, ev.button as i32),
            InputKind::MouseUp => self.mouse(view, MOUSE_UP, ev, ev.button as i32),
            InputKind::Click => {
                self.mouse(view, MOUSE_DOWN, ev, ev.button as i32);
                self.mouse(view, MOUSE_UP, ev, ev.button as i32);
            }
            InputKind::MouseMove => match pressed_button(ev.buttons) {
                Some(b) => self.mouse(view, MOUSE_DRAG, ev, b),
                None => self.mouse(view, MOUSE_MOVE, ev, 0),
            },
            InputKind::Wheel => self.mouse(view, MOUSE_WHEEL, ev, 0),
            InputKind::KeyDown | InputKind::KeyUp => {
                let (kc, chars, nomod) = key_parts(&ev.key, &ev.code, ev.mods);
                self.key(view, ev.kind == InputKind::KeyDown, kc, &chars, &nomod, mods);
            }
            // SAFETY: plain values; the change goes through the view's input
            // queue.
            InputKind::Focus | InputKind::Blur => unsafe { jnvw_mac_view_focus(view, (ev.kind == InputKind::Focus) as i32) },
            InputKind::Text => {
                for c in ev.text.chars() {
                    let (kc, base, shift) = key_for_char(c);
                    let m = if shift { mods | ns_mods(MOD_SHIFT) } else { mods };
                    let typed = if c == '\n' { "\r".to_string() } else { c.to_string() };
                    self.key(view, true, kc, &typed, &base, m);
                    self.key(view, false, kc, &typed, &base, m);
                }
            }
        }
    }

    fn destroy(&mut self, view: ViewId) {
        // SAFETY: a plain query, then freeing a view of ours (an unknown one
        // is ignored).
        let pid = unsafe { jnvw_mac_view_pid(view) };
        unsafe { jnvw_mac_view_free(view) };
        OPEN.with(|o| o.borrow_mut().retain(|&v| v != view));
        if pid > 0 {
            // SAFETY: the argument is a plain number, never dereferenced.
            unsafe { jnvw_mac_after(REAP_MS, reap_cb, pid as usize as *mut c_void) };
        }
        if let Some(v) = self.views.remove(&view) {
            if v.spec.live {
                self.live = self.live.saturating_sub(1);
                if self.live == 0 {
                    // SAFETY: on the main thread.
                    unsafe { jnvw_mac_activity(0) };
                }
            }
        }
    }

    fn shutdown(&mut self) {
        let ids: Vec<ViewId> = self.views.keys().copied().collect();
        // SAFETY: plain queries.
        let pages: Vec<i32> = ids.iter().map(|&v| unsafe { jnvw_mac_view_pid(v) }).filter(|&p| p > 0).collect();
        // SAFETY: a plain query.
        let network = unsafe { jnvw_mac_network_pid() };
        for v in ids {
            self.destroy(v);
        }
        // The helper exits now: no page process of its views may outlive it
        // (one whose script spins would not see the helper go for seconds).
        for p in pages {
            end_page_process(p, Level::Debug, "still runs as the helper exits");
        }
        super::end_writer(network, |p| pid_runs(p) && is_network(p));
        if let Ok(mut r) = self.cb.regions.try_borrow_mut() {
            r.clear();
        }
        // SAFETY: on the main thread.
        unsafe { jnvw_mac_activity(0) };
    }

    fn app_state(&self) -> Option<serde_json::Value> {
        let (mut policy, mut active, mut activations, mut menus) = (-1i32, 0i32, 0u64, 0u64);
        // SAFETY: four out pointers to locals; on the main thread, as every
        // engine method is.
        unsafe { jnvw_mac_app_state(&mut policy, &mut active, &mut activations, &mut menus) };
        Some(serde_json::json!({
            "policy": policy_name(policy),
            "active": active != 0,
            "activations": activations,
            "menus_closed": menus,
        }))
    }
}

/// An `NSApplicationActivationPolicy` as DEBUG's `app` names it.
fn policy_name(policy: i32) -> String {
    match policy {
        0 => "regular".into(),
        1 => "accessory".into(),
        2 => "prohibited".into(),
        n => n.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn activation_policies_are_named() {
        assert_eq!(policy_name(0), "regular");
        assert_eq!(policy_name(1), "accessory");
        assert_eq!(policy_name(2), "prohibited");
        assert_eq!(policy_name(-1), "-1");
        assert_eq!(policy_name(7), "7");
    }

    #[test]
    fn keys_map_to_us_virtual_codes() {
        assert_eq!(key_parts("a", "KeyA", 0), (0, "a".into(), "a".into()));
        assert_eq!(key_parts("A", "KeyA", MOD_SHIFT), (0, "A".into(), "a".into()));
        assert_eq!(key_parts("Enter", "Enter", 0), (36, "\r".into(), "\r".into()));
        assert_eq!(key_parts("Enter", "", 0).0, 36);
        assert_eq!(key_parts("ArrowUp", "ArrowUp", 0).0, 126);
        assert_eq!(key_parts("F12", "F12", 0).0, 111);
        assert_eq!(key_parts("!", "Digit1", MOD_SHIFT), (18, "!".into(), "1".into()));
        assert_eq!(key_parts("c", "KeyC", MOD_CTRL).1, "\u{3}");
        assert_eq!(key_for_char('B'), (11, "b".into(), true));
        assert_eq!(key_for_char('\u{e9}').0, 0);
    }

    #[test]
    fn modifiers_map_to_appkit_flags() {
        assert_eq!(ns_mods(MOD_SHIFT | MOD_META), (1 << 17) | (1 << 20));
        assert_eq!(ns_mods(MOD_CTRL | MOD_ALT), (1 << 18) | (1 << 19));
        assert_eq!(pressed_button(4), Some(1));
        assert_eq!(pressed_button(0), None);
    }

    #[test]
    fn a_stale_timer_runs_no_turn() {
        // The generation moves on with every arm; only the newest timer's
        // argument matches it.
        let before = GEN.load(Ordering::SeqCst);
        arm(None);
        assert_eq!(GEN.load(Ordering::SeqCst), before + 1);
    }
}
