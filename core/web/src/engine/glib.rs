//! GLib for the Linux WebKit engines (WebKitGTK and WPE): the libraries
//! loaded with `dlopen` (nothing of GLib, GTK or WebKit is linked, so one
//! helper binary runs on every Linux whether they are installed or not),
//! the GLib main loop that drives the host, and the helpers both engines
//! share (signal connections that own their data, one-shot timers, the
//! helper's WebKit processes).
//!
//! The loop has the contract of the Cocoa one (`mac::run_cocoa`): the main
//! thread runs `g_main_loop_run` on the default context; a [`HostTx`]
//! send from any thread posts one turn (an idle source at default priority,
//! so a turn never runs inside the caller, even on the main thread inside
//! an engine callback); a turn runs the host with `Block::No` and re-arms
//! one timeout at the host's next deadline; the host's exit code quits the
//! loop.
//!
//! [`HostTx`]: super::HostTx

use std::any::Any;
use std::cell::{Cell, RefCell};
use std::ffi::{c_char, c_int, c_uint, c_void, CStr, CString};
use std::ptr::{null, null_mut};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use std::time::Instant;

use super::Engine;
use crate::log::Level;

pub type GType = usize;
pub type Gboolean = c_int;
pub type GCallback = *const c_void;
pub type GDestroyNotify = Option<unsafe extern "C" fn(*mut c_void)>;
pub type GClosureNotify = Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>;
pub type GSourceFunc = unsafe extern "C" fn(*mut c_void) -> Gboolean;
pub type GAsyncReadyCallback = Option<unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void)>;

/// `G_PRIORITY_DEFAULT` (glib/gmain.h).
pub const G_PRIORITY_DEFAULT: c_int = 0;

/// `GError` (glib/gerror.h): domain, code, message.
#[repr(C)]
pub struct GError {
    pub domain: u32,
    pub code: c_int,
    pub message: *mut c_char,
}

/// The text of a `GError`, freed.
///
/// # Safety
/// `e` is NULL or a `GError` the caller owns.
pub unsafe fn take_error(g: &Glib, e: *mut GError) -> String {
    if e.is_null() {
        return "no error text".into();
    }
    let s = text((*e).message).unwrap_or_else(|| "no error text".into());
    (g.g_error_free)(e);
    s
}

/// A C string's text (lossy), or None for NULL.
///
/// # Safety
/// `p` is NULL or a NUL-terminated string.
pub unsafe fn text(p: *const c_char) -> Option<String> {
    (!p.is_null()).then(|| CStr::from_ptr(p).to_string_lossy().into_owned())
}

/// A C string (a NUL inside is dropped, never an error: the texts passed
/// are the helper's own or a page's, which cannot hold one).
pub fn cstr(s: &str) -> CString {
    CString::new(s.replace('\0', "")).expect("no NUL left")
}

/// One shared library, opened with `dlopen`.
pub struct Lib {
    handle: *mut c_void,
    pub name: String,
}

// The handle is only read (dlsym) and never closed.
unsafe impl Send for Lib {}
unsafe impl Sync for Lib {}

impl Lib {
    /// The first of `names` that loads (`RTLD_NOW`, and `RTLD_GLOBAL`
    /// when `global`).
    pub fn open(names: &[&str], global: bool) -> Result<Lib, String> {
        let flags = libc::RTLD_NOW | if global { libc::RTLD_GLOBAL } else { libc::RTLD_LOCAL };
        let mut why = Vec::new();
        for n in names {
            let c = cstr(n);
            // SAFETY: dlopen of a library name; dlerror reads the thread's
            // last error.
            let h = unsafe { libc::dlopen(c.as_ptr(), flags) };
            if !h.is_null() {
                return Ok(Lib { handle: h, name: n.to_string() });
            }
            // SAFETY: as above.
            let e = unsafe { text(libc::dlerror()) }.unwrap_or_else(|| format!("{n} did not load"));
            why.push(e);
        }
        Err(why.join("; "))
    }

    /// The address of `name`, or why there is none.
    pub fn sym(&self, name: &str) -> Result<*mut c_void, String> {
        self.opt(name).ok_or_else(|| format!("{} has no {name}", self.name))
    }

    pub fn opt(&self, name: &str) -> Option<*mut c_void> {
        let c = cstr(name);
        // SAFETY: dlsym on a handle dlopen gave.
        let p = unsafe { libc::dlsym(self.handle, c.as_ptr()) };
        (!p.is_null()).then_some(p)
    }
}

/// A struct of C function pointers, each loaded by its own name from a
/// [`Lib`]: `syms! { pub struct Name { f: unsafe extern "C" fn(A) -> R; } }`.
macro_rules! syms {
    ($(#[$m:meta])* $vis:vis struct $name:ident { $($f:ident : $t:ty;)* }) => {
        $(#[$m])*
        #[allow(non_snake_case, dead_code)]
        $vis struct $name { $(pub $f: $t,)* }
        impl $name {
            /// Every function, or the first that is missing.
            #[allow(clippy::missing_transmute_annotations)]
            pub fn load(lib: &$crate::engine::glib::Lib) -> Result<$name, String> {
                // SAFETY: each symbol has the C signature declared for it.
                unsafe { Ok($name { $($f: std::mem::transmute::<*mut std::ffi::c_void, $t>(lib.sym(stringify!($f))?),)* }) }
            }
        }
    };
}
pub(crate) use syms;

syms! {
    /// GLib and GObject.
    pub struct Glib {
        g_main_loop_new: unsafe extern "C" fn(*mut c_void, Gboolean) -> *mut c_void;
        g_main_loop_run: unsafe extern "C" fn(*mut c_void);
        g_main_loop_quit: unsafe extern "C" fn(*mut c_void);
        g_main_loop_unref: unsafe extern "C" fn(*mut c_void);
        g_main_context_iteration: unsafe extern "C" fn(*mut c_void, Gboolean) -> Gboolean;
        g_main_context_invoke: unsafe extern "C" fn(*mut c_void, GSourceFunc, *mut c_void);
        g_idle_add_full: unsafe extern "C" fn(c_int, GSourceFunc, *mut c_void, GDestroyNotify) -> c_uint;
        g_timeout_add: unsafe extern "C" fn(c_uint, GSourceFunc, *mut c_void) -> c_uint;
        g_timeout_add_full: unsafe extern "C" fn(c_int, c_uint, GSourceFunc, *mut c_void, GDestroyNotify) -> c_uint;
        g_source_remove: unsafe extern "C" fn(c_uint) -> Gboolean;
        g_object_new: unsafe extern "C" fn(GType, *const c_char, ...) -> *mut c_void;
        g_object_ref: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        g_object_unref: unsafe extern "C" fn(*mut c_void);
        g_object_set: unsafe extern "C" fn(*mut c_void, *const c_char, ...);
        g_object_notify: unsafe extern "C" fn(*mut c_void, *const c_char);
        g_signal_connect_data: unsafe extern "C" fn(*mut c_void, *const c_char, GCallback, *mut c_void, GClosureNotify, c_int) -> u64;
        g_signal_handler_disconnect: unsafe extern "C" fn(*mut c_void, u64);
        g_signal_lookup: unsafe extern "C" fn(*const c_char, GType) -> c_uint;
        g_type_from_name: unsafe extern "C" fn(*const c_char) -> GType;
        g_free: unsafe extern "C" fn(*mut c_void);
        g_bytes_new: unsafe extern "C" fn(*const c_void, usize) -> *mut c_void;
        g_bytes_unref: unsafe extern "C" fn(*mut c_void);
        g_error_free: unsafe extern "C" fn(*mut GError);
        g_quark_to_string: unsafe extern "C" fn(u32) -> *const c_char;
        g_signal_stop_emission_by_name: unsafe extern "C" fn(*mut c_void, *const c_char);
    }
}

struct Loaded {
    glib: Glib,
}

static GLIB: OnceLock<Result<Loaded, String>> = OnceLock::new();

/// GLib and GObject, loaded once (`RTLD_GLOBAL`, so the engine libraries
/// share these copies).
pub fn glib() -> Result<&'static Glib, String> {
    let r = GLIB.get_or_init(|| {
        let g = Lib::open(&["libglib-2.0.so.0"], true)?;
        let o = Lib::open(&["libgobject-2.0.so.0"], true)?;
        // Every symbol from GObject's handle: it depends on GLib, so dlsym
        // finds GLib's own there too.
        let _ = g;
        Ok(Loaded { glib: Glib::load(&o)? })
    });
    match r {
        Ok(l) => Ok(&l.glib),
        Err(e) => Err(e.clone()),
    }
}

// ----- signal connections and timers that own their data -----

unsafe extern "C" fn drop_rc<T>(data: *mut c_void, _closure: *mut c_void) {
    drop(Rc::from_raw(data as *const T));
}

/// Connect `handler` (a C function of the signal's exact signature, its
/// last argument the data) to `signal` of `instance`, with its own
/// reference to `data`, dropped by GLib when the handler goes (the
/// instance finalized or the handler disconnected).
///
/// # Safety
/// `instance` is a live GObject; `handler` has the signal's signature with
/// `*const T` as its data.
pub unsafe fn connect<T>(g: &Glib, instance: *mut c_void, signal: &str, handler: *const c_void, data: &Rc<T>) -> u64 {
    let s = cstr(signal);
    let d = Rc::into_raw(data.clone()) as *mut c_void;
    (g.g_signal_connect_data)(instance, s.as_ptr(), handler, d, Some(drop_rc::<T>), 0)
}

/// A boxed one-shot callback for GLib's `user_data`.
pub struct Once(RefCell<Option<Box<dyn FnOnce()>>>);

unsafe extern "C" fn once_run(data: *mut c_void) -> Gboolean {
    let o = &*(data as *const Once);
    let f = o.0.borrow_mut().take();
    if let Some(f) = f {
        f();
    }
    0
}

unsafe extern "C" fn once_drop(data: *mut c_void) {
    drop(Box::from_raw(data as *mut Once));
}

/// Run `f` once on the main loop after `ms` milliseconds (it checks for
/// itself whether what it was for is still there).
pub fn after(g: &Glib, ms: u64, f: impl FnOnce() + 'static) {
    let b = Box::into_raw(Box::new(Once(RefCell::new(Some(Box::new(f))))));
    // SAFETY: the source owns the box; once_drop frees it when the source
    // goes.
    unsafe { (g.g_timeout_add_full)(G_PRIORITY_DEFAULT, ms.min(u32::MAX as u64) as c_uint, once_run, b as *mut c_void, Some(once_drop)) };
}

// ----- the loop -----

/// What the GLib loop drives: the host, or the probe child.
pub trait Driver: Any {
    /// Handle what is queued; `Some(code)` ends the loop.
    fn turn(&mut self, eng: &mut dyn Engine) -> Option<i32>;
    fn next_deadline(&self) -> Option<Instant>;
    fn into_any(self: Box<Self>) -> Box<dyn Any>;
}

/// The loop's driver and engine, while it runs.
type Looped = (Box<dyn Driver>, Box<dyn Engine>);

thread_local! {
    static LOOP: RefCell<Option<Looped>> = const { RefCell::new(None) };
    static MAIN: Cell<*mut c_void> = const { Cell::new(null_mut()) };
    static CODE: Cell<Option<i32>> = const { Cell::new(None) };
    /// The one host timer: its source id and deadline.
    static TIMER: Cell<Option<(c_uint, Instant)>> = const { Cell::new(None) };
    /// A turn was asked for while one ran further up the stack.
    static AGAIN: Cell<bool> = const { Cell::new(false) };
}

/// A turn is posted and has not run yet.
static PENDING: AtomicBool = AtomicBool::new(false);

/// The wake (any thread): post one turn unless one is pending.
pub fn post_turn() {
    if PENDING.swap(true, Ordering::SeqCst) {
        return;
    }
    match glib() {
        // SAFETY: an idle source with no data on the default context.
        Ok(g) => unsafe {
            (g.g_idle_add_full)(G_PRIORITY_DEFAULT, turn_cb, null_mut(), None);
        },
        Err(_) => PENDING.store(false, Ordering::SeqCst),
    }
}

unsafe extern "C" fn turn_cb(_: *mut c_void) -> Gboolean {
    PENDING.store(false, Ordering::SeqCst);
    run_turn();
    0
}

fn run_turn() {
    loop {
        let again = LOOP.with(|l| {
            let Ok(mut g) = l.try_borrow_mut() else {
                // A turn runs further up this stack: it runs again after.
                AGAIN.with(|a| a.set(true));
                return false;
            };
            let Some((d, eng)) = g.as_mut() else { return false };
            if CODE.with(Cell::get).is_some() {
                return false;
            }
            AGAIN.with(|a| a.set(false));
            match d.turn(eng.as_mut()) {
                Some(code) => {
                    CODE.with(|c| c.set(Some(code)));
                    disarm();
                    let m = MAIN.with(Cell::get);
                    if let (false, Ok(gl)) = (m.is_null(), glib()) {
                        // SAFETY: the loop run_glib made, on its thread.
                        unsafe { (gl.g_main_loop_quit)(m) };
                    }
                    false
                }
                None => {
                    arm(d.next_deadline());
                    AGAIN.with(Cell::get)
                }
            }
        });
        if !again {
            return;
        }
    }
}

fn disarm() {
    if let (Some((id, _)), Ok(g)) = (TIMER.with(|t| t.take()), glib()) {
        // SAFETY: a pending source of ours (timer_cb clears it as it runs).
        unsafe { (g.g_source_remove)(id) };
    }
}

/// One timer for the host's next deadline, replacing an earlier one.
fn arm(deadline: Option<Instant>) {
    let Ok(g) = glib() else { return };
    let cur = TIMER.with(Cell::get);
    if cur.map(|(_, d)| d) == deadline {
        return;
    }
    disarm();
    let Some(t) = deadline else { return };
    let ms = t.saturating_duration_since(Instant::now()).as_micros().div_ceil(1000).min(u32::MAX as u128) as c_uint;
    // SAFETY: a plain source with no data.
    let id = unsafe { (g.g_timeout_add_full)(G_PRIORITY_DEFAULT, ms, timer_cb, null_mut(), None) };
    TIMER.with(|c| c.set(Some((id, t))));
}

unsafe extern "C" fn timer_cb(_: *mut c_void) -> Gboolean {
    // Returning 0 removes this source: it is no longer the pending one.
    TIMER.with(|t| t.set(None));
    run_turn();
    0
}

/// Run `driver` and `eng` on the GLib main loop until the driver ends it;
/// its exit code, with both back.
pub fn run_glib<D: Driver>(driver: D, eng: Box<dyn Engine>) -> (i32, D, Box<dyn Engine>) {
    let g = glib().expect("an engine with the GLib loop loaded GLib");
    LOOP.with(|l| *l.borrow_mut() = Some((Box::new(driver), eng)));
    CODE.with(|c| c.set(None));
    // SAFETY: a new loop on the default context, run on this (the main)
    // thread, freed after it returns.
    let m = unsafe { (g.g_main_loop_new)(null_mut(), 0) };
    MAIN.with(|c| c.set(m));
    post_turn();
    // SAFETY: as above.
    unsafe { (g.g_main_loop_run)(m) };
    MAIN.with(|c| c.set(null_mut()));
    // SAFETY: the loop is ours and no longer runs.
    unsafe { (g.g_main_loop_unref)(m) };
    disarm();
    let (d, eng) = LOOP.with(|l| l.borrow_mut().take()).expect("the GLib loop keeps its driver and engine");
    let d = d.into_any().downcast::<D>().map(|b| *b).unwrap_or_else(|_| unreachable!("the driver run_glib was given"));
    (CODE.with(Cell::get).unwrap_or(0), d, eng)
}

/// The host as the loop's driver.
pub struct HostDriver(pub crate::host::Host);

impl Driver for HostDriver {
    fn turn(&mut self, eng: &mut dyn Engine) -> Option<i32> {
        self.0.turn(eng, crate::host::Block::No)
    }

    fn next_deadline(&self) -> Option<Instant> {
        self.0.next_deadline()
    }

    fn into_any(self: Box<Self>) -> Box<dyn Any> {
        self
    }
}

/// Wait in the main loop (iterating the default context) until `done()`
/// or `ms` passed; whether `done()` came. Only before the loop runs (an
/// engine's setup), never inside a turn.
pub fn wait_until(g: &Glib, ms: u64, done: impl Fn() -> bool) -> bool {
    let end = Instant::now() + std::time::Duration::from_millis(ms);
    let woke = Rc::new(Cell::new(false));
    while !done() {
        if Instant::now() >= end {
            return false;
        }
        // A timer so that the blocking iteration returns by the deadline.
        let w = woke.clone();
        let left = end.saturating_duration_since(Instant::now()).as_millis() as u64;
        after(g, left.clamp(1, 50), move || w.set(true));
        // SAFETY: on the main thread, which owns the default context.
        unsafe { (g.g_main_context_iteration)(null_mut(), 1) };
    }
    true
}

// ----- the helper's WebKit processes -----

/// Whether `pid` runs a process of kernel name `name`: a zombie runs nothing.
fn runs_named(pid: i32, name: &str) -> bool {
    let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { return false };
    let (Some(open), Some(close)) = (stat.find('('), stat.rfind(')')) else { return false };
    let state = stat[close + 1..].split_whitespace().next().unwrap_or("Z");
    &stat[open + 1..close] == name && state != "Z" && state != "X"
}

/// End `pids`, the helper's network processes of kernel name `name`, listed
/// before its views went, ahead of the temp dir ([`super::end_writer`]).
pub fn end_network_processes(pids: &[i32], name: &str) {
    for &pid in pids {
        super::end_writer(pid, |p| runs_named(p, name));
    }
}

/// The processes below this one (children of children too, so the ones a
/// sandbox runs count) whose kernel name (`comm`, 15 bytes at most) is one
/// of `names`, in pid order.
pub fn descendants_named(names: &[&str]) -> Vec<i32> {
    let me = std::process::id() as i32;
    let mut parent: Vec<(i32, i32, String)> = Vec::new();
    if let Ok(rd) = std::fs::read_dir("/proc") {
        for e in rd.flatten() {
            let Some(pid) = e.file_name().to_str().and_then(|s| s.parse::<i32>().ok()) else { continue };
            let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { continue };
            // pid (comm) state ppid ...: the name may hold spaces and ')'.
            let (Some(open), Some(close)) = (stat.find('('), stat.rfind(')')) else { continue };
            let comm = stat[open + 1..close].to_string();
            let ppid = stat[close + 1..].split_whitespace().nth(1).and_then(|s| s.parse::<i32>().ok()).unwrap_or(0);
            parent.push((pid, ppid, comm));
        }
    }
    let mut ours = vec![me];
    let mut i = 0;
    while i < ours.len() {
        let p = ours[i];
        for (pid, ppid, _) in &parent {
            if *ppid == p && !ours.contains(pid) {
                ours.push(*pid);
            }
        }
        i += 1;
    }
    let mut out: Vec<i32> =
        parent.iter().filter(|(pid, _, comm)| *pid != me && ours.contains(pid) && names.contains(&comm.as_str())).map(|(p, _, _)| *p).collect();
    out.sort_unstable();
    out
}

/// The library version of a WebKit build as `x.y.z`.
pub fn version3(major: u32, minor: u32, micro: u32) -> String {
    format!("{major}.{minor}.{micro}")
}

// ----- the WebKit GLib API both engines share -----

/// `WebKitPolicyDecisionType` (webkit/WebKitWebView.h:107 to 109 in
/// WebKitGTK 2.54, wpe/WebKitWebView.h:101 to 103 in WPE 2.48).
pub const WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION: c_int = 0;
pub const WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION: c_int = 1;
pub const WEBKIT_POLICY_DECISION_TYPE_RESPONSE: c_int = 2;
/// `WebKitLoadEvent` (webkit/WebKitWebView.h:131 to 134, wpe/WebKitWebView.h:125 to 128).
pub const WEBKIT_LOAD_STARTED: c_int = 0;
pub const WEBKIT_LOAD_FINISHED: c_int = 3;
/// `WebKitNavigationType` (WebKitNavigationAction.h:49 and 50 in both).
pub const WEBKIT_NAVIGATION_TYPE_BACK_FORWARD: c_int = 2;
pub const WEBKIT_NAVIGATION_TYPE_RELOAD: c_int = 3;
/// `WebKitUserContentInjectedFrames` and `WebKitUserScriptInjectionTime`
/// (WebKitUserContent.h:46 and 107 in both).
pub const WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES: c_int = 0;
pub const WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START: c_int = 0;
/// `WEBKIT_USER_STYLE_LEVEL_USER` (WebKitUserContent.h:63 in both).
pub const WEBKIT_USER_STYLE_LEVEL_USER: c_int = 0;

/// No scrollbar is ever drawn or takes room, in any frame (as Chrome's
/// `--hide-scrollbars`): WPE's frames would show the overlay scrollbar a
/// scroll brings up, and a classic scrollbar would narrow the viewport the
/// page is measured in. A user sheet's `!important` wins over the page's
/// own scrollbar styles.
pub const NO_SCROLLBARS: &str =
    "::-webkit-scrollbar { display: none !important; width: 0 !important; height: 0 !important; }";
/// `WEBKIT_NETWORK_ERROR_CANCELLED` and
/// `WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE`
/// (WebKitError.h:58 and 76 in WebKitGTK, 57 and 75 in WPE).
pub const WEBKIT_NETWORK_ERROR_CANCELLED: c_int = 302;
pub const WEBKIT_NETWORK_PROXY_MODE_CUSTOM: c_int = 2;
pub const WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE: c_int = 102;
/// `WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM` (WebKitScriptDialog.h:53 in
/// both, the fourth `WebKitScriptDialogType`).
pub const WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM: c_int = 3;

/// The proxy of a session without the network: port 1 on the loopback, as
/// Chrome's context of `network = false` views has.
const NO_ROUTE_PROXY: &CStr = c"http://127.0.0.1:1";

/// The network block list of static renders: the same rules as the macOS
/// engine's (`host.m`'s `kBlockRules`): everything but data:, blob: and
/// about: URLs (the document itself is given, never fetched).
pub const BLOCK_RULES: &str = concat!(
    r#"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},"#,
    r#"{"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},"#,
    r#"{"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},"#,
    r#"{"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]"#
);

syms! {
    /// The functions both WebKit ports export with the same signature.
    pub struct WkFns {
        webkit_get_major_version: unsafe extern "C" fn() -> c_uint;
        webkit_get_minor_version: unsafe extern "C" fn() -> c_uint;
        webkit_get_micro_version: unsafe extern "C" fn() -> c_uint;
        webkit_web_view_get_type: unsafe extern "C" fn() -> GType;
        webkit_user_content_manager_new: unsafe extern "C" fn() -> *mut c_void;
        webkit_user_script_new: unsafe extern "C" fn(*const c_char, c_int, c_int, *const *const c_char, *const *const c_char) -> *mut c_void;
        webkit_user_script_unref: unsafe extern "C" fn(*mut c_void);
        webkit_user_content_manager_add_script: unsafe extern "C" fn(*mut c_void, *mut c_void);
        webkit_user_content_manager_remove_all_scripts: unsafe extern "C" fn(*mut c_void);
        webkit_user_content_manager_add_filter: unsafe extern "C" fn(*mut c_void, *mut c_void);
        webkit_user_style_sheet_new: unsafe extern "C" fn(*const c_char, c_int, c_int, *const *const c_char, *const *const c_char) -> *mut c_void;
        webkit_user_style_sheet_unref: unsafe extern "C" fn(*mut c_void);
        webkit_user_content_manager_add_style_sheet: unsafe extern "C" fn(*mut c_void, *mut c_void);
        webkit_user_content_filter_store_new: unsafe extern "C" fn(*const c_char) -> *mut c_void;
        webkit_user_content_filter_store_save: unsafe extern "C" fn(*mut c_void, *const c_char, *mut c_void, *mut c_void, GAsyncReadyCallback, *mut c_void);
        webkit_user_content_filter_store_save_finish: unsafe extern "C" fn(*mut c_void, *mut c_void, *mut *mut GError) -> *mut c_void;
        webkit_web_view_load_bytes: unsafe extern "C" fn(*mut c_void, *mut c_void, *const c_char, *const c_char, *const c_char);
        webkit_web_view_get_settings: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_settings_set_enable_javascript_markup: unsafe extern "C" fn(*mut c_void, Gboolean);
        webkit_settings_set_enable_developer_extras: unsafe extern "C" fn(*mut c_void, Gboolean);
        webkit_web_view_get_uri: unsafe extern "C" fn(*mut c_void) -> *const c_char;
        webkit_web_view_terminate_web_process: unsafe extern "C" fn(*mut c_void);
        webkit_policy_decision_use: unsafe extern "C" fn(*mut c_void);
        webkit_policy_decision_ignore: unsafe extern "C" fn(*mut c_void);
        webkit_navigation_policy_decision_get_navigation_action: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_navigation_action_get_request: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_navigation_action_get_navigation_type: unsafe extern "C" fn(*mut c_void) -> c_int;
        webkit_uri_request_get_uri: unsafe extern "C" fn(*mut c_void) -> *const c_char;
        webkit_response_policy_decision_is_mime_type_supported: unsafe extern "C" fn(*mut c_void) -> Gboolean;
        webkit_permission_request_deny: unsafe extern "C" fn(*mut c_void);
        webkit_download_cancel: unsafe extern "C" fn(*mut c_void);
        webkit_file_chooser_request_cancel: unsafe extern "C" fn(*mut c_void);
        webkit_authentication_request_cancel: unsafe extern "C" fn(*mut c_void);
        webkit_script_dialog_get_dialog_type: unsafe extern "C" fn(*mut c_void) -> c_int;
        webkit_script_dialog_confirm_set_confirmed: unsafe extern "C" fn(*mut c_void, Gboolean);
        webkit_network_error_quark: unsafe extern "C" fn() -> u32;
        webkit_policy_error_quark: unsafe extern "C" fn() -> u32;
        webkit_network_proxy_settings_new: unsafe extern "C" fn(*const c_char, *const *const c_char) -> *mut c_void;
        webkit_network_proxy_settings_free: unsafe extern "C" fn(*mut c_void);
    }
}

syms! {
    /// WebKit's feature switches (2.42 and later).
    pub struct FeatureFns {
        webkit_settings_get_all_features: unsafe extern "C" fn() -> *mut c_void;
        webkit_feature_list_get_length: unsafe extern "C" fn(*mut c_void) -> usize;
        webkit_feature_list_get: unsafe extern "C" fn(*mut c_void, usize) -> *mut c_void;
        webkit_feature_list_unref: unsafe extern "C" fn(*mut c_void);
        webkit_feature_get_identifier: unsafe extern "C" fn(*mut c_void) -> *const c_char;
        webkit_settings_get_feature_enabled: unsafe extern "C" fn(*mut c_void, *mut c_void) -> Gboolean;
        webkit_settings_set_feature_enabled: unsafe extern "C" fn(*mut c_void, *mut c_void, Gboolean);
    }
}

/// What the page's script messages are.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Payload {
    /// A `WebKitJavascriptResult *` (WebKitGTK 4.x, WPE API 1).
    Result,
    /// A `JSCValue *` (WPE API 2).
    Value,
}

/// One WebKit port's shared API.
pub struct WebKit {
    pub f: WkFns,
    pub g: &'static Glib,
    pub payload: Payload,
    pub jsc_value_to_string: unsafe extern "C" fn(*mut c_void) -> *mut c_char,
    pub get_js_value: Option<unsafe extern "C" fn(*mut c_void) -> *mut c_void>,
    /// `webkit_response_policy_decision_is_main_frame_main_resource` (2.40
    /// and later).
    pub is_main_frame_main_resource: Option<unsafe extern "C" fn(*mut c_void) -> Gboolean>,
    /// `webkit_settings_set_enable_dns_prefetching`, where the build has
    /// it.
    pub set_dns_prefetching: Option<unsafe extern "C" fn(*mut c_void, Gboolean)>,
    pub features: Option<FeatureFns>,
}

// Every field is a function address or a 'static reference; the engine
// that loads it calls them on the main thread only.
unsafe impl Send for WebKit {}
unsafe impl Sync for WebKit {}

impl WebKit {
    /// The shared API from the WebKit library `wk`, with
    /// `jsc_value_to_string` from `jsc` (WPE has it in its own library).
    pub fn load(wk: &Lib, jsc: &Lib, payload: Payload) -> Result<WebKit, String> {
        let g = glib()?;
        let f = WkFns::load(wk)?;
        // SAFETY: each address has the C signature declared.
        unsafe {
            let jsc_value_to_string = std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void) -> *mut c_char>(jsc.sym("jsc_value_to_string")?);
            let get_js_value = match payload {
                Payload::Result => Some(std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void) -> *mut c_void>(
                    wk.sym("webkit_javascript_result_get_js_value")?,
                )),
                Payload::Value => None,
            };
            let is_main_frame_main_resource = wk
                .opt("webkit_response_policy_decision_is_main_frame_main_resource")
                .map(|p| std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void) -> Gboolean>(p));
            let set_dns_prefetching = wk
                .opt("webkit_settings_set_enable_dns_prefetching")
                .map(|p| std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void, Gboolean)>(p));
            let features = FeatureFns::load(wk).ok();
            Ok(WebKit { f, g, payload, jsc_value_to_string, get_js_value, is_main_frame_main_resource, set_dns_prefetching, features })
        }
    }

    /// Turn the feature `id` on or off in `settings`; whether this WebKit
    /// has it.
    pub fn set_feature(&self, settings: *mut c_void, id: &str, on: bool) -> bool {
        let Some(ff) = &self.features else { return false };
        let mut found = false;
        // SAFETY: WebKit's own list, unreferenced after.
        unsafe {
            let l = (ff.webkit_settings_get_all_features)();
            for i in 0..(ff.webkit_feature_list_get_length)(l) {
                let f = (ff.webkit_feature_list_get)(l, i);
                if text((ff.webkit_feature_get_identifier)(f)).as_deref() == Some(id) {
                    (ff.webkit_settings_set_feature_enabled)(settings, f, on as Gboolean);
                    found = true;
                }
            }
            (ff.webkit_feature_list_unref)(l);
        }
        found
    }

    /// `x.y.z` of the loaded library.
    pub fn version(&self) -> String {
        // SAFETY: plain queries.
        unsafe { version3((self.f.webkit_get_major_version)(), (self.f.webkit_get_minor_version)(), (self.f.webkit_get_micro_version)()) }
    }

    /// Whether the loaded WebKit is `major.minor` or later.
    pub fn at_least(&self, major: u32, minor: u32) -> bool {
        // SAFETY: plain queries.
        let v = unsafe { ((self.f.webkit_get_major_version)(), (self.f.webkit_get_minor_version)()) };
        v >= (major, minor)
    }

    /// The text of a script message's payload.
    ///
    /// # Safety
    /// `p` is the signal's payload of this port.
    pub unsafe fn message_text(&self, p: *mut c_void) -> Option<String> {
        if p.is_null() {
            return None;
        }
        let v = match (self.payload, self.get_js_value) {
            (Payload::Result, Some(get)) => get(p),
            _ => p,
        };
        if v.is_null() {
            return None;
        }
        let s = (self.jsc_value_to_string)(v);
        let t = text(s);
        if !s.is_null() {
            (self.g.g_free)(s as *mut c_void);
        }
        t
    }

    /// The page script in every frame of later documents, at document
    /// start.
    ///
    /// # Safety
    /// `ucm` is a live user content manager.
    pub unsafe fn add_script(&self, ucm: *mut c_void, script: &CStr) {
        let f = &self.f;
        let us = (f.webkit_user_script_new)(script.as_ptr(), WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, null_mut(), null_mut());
        (f.webkit_user_content_manager_add_script)(ucm, us);
        (f.webkit_user_script_unref)(us);
    }

    /// A view's user content: the page script (`add_script`), the scrollbar
    /// sheet, and the block list unless the view may use the network.
    ///
    /// # Safety
    /// `ucm` is a live user content manager; `filter` a compiled filter.
    pub unsafe fn add_content(&self, ucm: *mut c_void, script: &CStr, filter: *mut c_void, network: bool) {
        let f = &self.f;
        self.add_script(ucm, script);
        let css = cstr(NO_SCROLLBARS);
        let sheet = (f.webkit_user_style_sheet_new)(css.as_ptr(), WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, WEBKIT_USER_STYLE_LEVEL_USER, null_mut(), null_mut());
        (f.webkit_user_content_manager_add_style_sheet)(ucm, sheet);
        (f.webkit_user_style_sheet_unref)(sheet);
        if !network {
            (f.webkit_user_content_manager_add_filter)(ucm, filter);
        }
    }

    /// A view's settings: page scripts as the spec says (the page script
    /// runs either way), no developer extras, and mixed content as current
    /// WebKit has it: a WebKit that upgrades mixed content but then also
    /// refuses an image of a loopback or IP address (WPE 2.48 does) gets
    /// the passive content shown as is, never scripts. Without the network:
    /// no peer connections, no WebTransport, no name prefetching.
    ///
    /// # Safety
    /// `web` is a live `WebKitWebView`.
    pub unsafe fn set_up(&self, web: *mut c_void, javascript: bool, network: bool) {
        let f = &self.f;
        let settings = (f.webkit_web_view_get_settings)(web);
        (f.webkit_settings_set_enable_javascript_markup)(settings, javascript as Gboolean);
        (f.webkit_settings_set_enable_developer_extras)(settings, 0);
        if self.set_feature(settings, "UpgradeMixedContent", false) {
            self.set_feature(settings, "AllowDisplayOfInsecureContent", true);
        }
        // These two go over UDP, which neither the content rules nor the
        // session of `no_route` holds. A build without either has nothing
        // to turn off.
        if !network {
            self.set_feature(settings, "PeerConnectionEnabled", false);
            self.set_feature(settings, "WebTransportEnabled", false);
            // A page's name prefetching (a dns-prefetch hint, the links a
            // document holds) asks for names outside every load. A build
            // without the switch has the session of `no_route`, whose
            // proxy takes every name.
            if let Some(set) = self.set_dns_prefetching {
                set(settings, 0);
            }
        }
    }

    /// Give `set` the proxy settings of a session that reaches nothing,
    /// for the views without the network. The content rules see a page's
    /// loads, not everything WebKit opens for it: a link the page clicks
    /// gets a connection ahead of any load (WebKit's server preconnect).
    /// Every connection of a session goes through its proxy, the loopback
    /// included, and nothing listens there, so no host is looked up either.
    ///
    /// # Safety
    /// `set` applies the settings to a live session; it keeps no pointer to
    /// them.
    pub unsafe fn no_route(&self, set: impl FnOnce(c_int, *mut c_void)) {
        let settings = (self.f.webkit_network_proxy_settings_new)(NO_ROUTE_PROXY.as_ptr(), null());
        set(WEBKIT_NETWORK_PROXY_MODE_CUSTOM, settings);
        (self.f.webkit_network_proxy_settings_free)(settings);
    }

    /// Compile the network block list once into `dir` (a content filter
    /// store), waiting in the main loop up to 10 s as the macOS engine does.
    pub fn compile_filter(&self, dir: &std::path::Path) -> Result<*mut c_void, String> {
        let g = self.g;
        let path = cstr(&dir.to_string_lossy());
        let id = cstr("jupynvim-block");
        let out: Rc<RefCell<Option<Result<*mut c_void, String>>>> = Rc::new(RefCell::new(None));
        struct Ctx {
            wk: *const WebKit,
            out: Rc<RefCell<Option<Result<*mut c_void, String>>>>,
        }
        unsafe extern "C" fn done(store: *mut c_void, res: *mut c_void, data: *mut c_void) {
            let ctx = Box::from_raw(data as *mut Ctx);
            let wk = &*ctx.wk;
            let mut err: *mut GError = null_mut();
            let f = (wk.f.webkit_user_content_filter_store_save_finish)(store, res, &mut err);
            *ctx.out.borrow_mut() = Some(if f.is_null() { Err(take_error(wk.g, err)) } else { Ok(f) });
        }
        // SAFETY: a new store at our own path; the rules are copied into a
        // GBytes; `done` gets the box back once.
        unsafe {
            let store = (self.f.webkit_user_content_filter_store_new)(path.as_ptr());
            if store.is_null() {
                return Err("WebKit made no content filter store".into());
            }
            let bytes = (g.g_bytes_new)(BLOCK_RULES.as_ptr() as *const c_void, BLOCK_RULES.len());
            let ctx = Box::into_raw(Box::new(Ctx { wk: self as *const WebKit, out: out.clone() }));
            (self.f.webkit_user_content_filter_store_save)(store, id.as_ptr(), bytes, null_mut(), Some(done), ctx as *mut c_void);
            (g.g_bytes_unref)(bytes);
            let o = out.clone();
            let came = wait_until(g, 10_000, move || o.borrow().is_some());
            (g.g_object_unref)(store);
            if !came {
                return Err("cannot compile the network block list: no answer in 10 s".into());
            }
        }
        let r = out.borrow_mut().take().expect("checked");
        r.map_err(|e| format!("cannot compile the network block list: {e}"))
    }

    /// Whether a `GError` is the cancel of a load or WebKit's own stop by a
    /// policy decision (neither is the document failing).
    ///
    /// # Safety
    /// `e` is NULL or a live `GError`.
    pub unsafe fn is_cancel(&self, e: *const GError) -> bool {
        if e.is_null() {
            return false;
        }
        let (d, c) = ((*e).domain, (*e).code);
        (d == (self.f.webkit_network_error_quark)() && c == WEBKIT_NETWORK_ERROR_CANCELLED)
            || (d == (self.f.webkit_policy_error_quark)() && c == WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE)
    }
}

/// An engine's look at a page message (see `ViewCore::on_page`).
pub type PageHook = Box<dyn Fn(&str) -> bool>;

/// What every view of both engines shares: its id, the host's channel,
/// its load state, the policy its main frame follows, its input queue.
pub struct ViewCore {
    pub id: super::ViewId,
    pub tx: super::HostTx,
    pub wk: &'static WebKit,
    /// The view was destroyed: callbacks that still come do nothing.
    pub dead: Cell<bool>,
    /// Its page process ended (no load failure is reported after it).
    pub crashed: Cell<bool>,
    /// The `WebKitWebView *` (valid until `dead`).
    pub web: Cell<*mut c_void>,
    /// Our `load` asked for a load that has not finished.
    pub loading: Cell<bool>,
    /// The next main-frame navigation is our load's.
    pub own_next: Cell<bool>,
    /// The main frame's current provisional load is not ours (a navigation
    /// the page made: stopped at its response).
    pub foreign: Cell<bool>,
    /// The URL of the document we loaded.
    pub url: RefCell<String>,
    pub queue: RefCell<super::linux_input::InputQueue<Box<dyn FnOnce()>>>,
    /// The deadline the queue's timer is armed for.
    pub queue_timer: Cell<Option<Instant>>,
    /// Exports and page messages of a live view.
    pub live: Cell<bool>,
    /// The page script's own change marks are dropped (WPE: every visible
    /// change is an export, which marks the view itself).
    pub drop_dirty: Cell<bool>,
    /// A load that waits for the empty document loaded before it.
    pub after: RefCell<Option<(Vec<u8>, String)>>,
    /// The engine's look at each page message first (the WPE engine's
    /// frame sync); true when the message was the engine's own.
    pub on_page: RefCell<Option<PageHook>>,
}

/// Whether the WebKit engines render inside the browser sandbox: unless
/// `WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS` is set, which `select` sets
/// only for a hello with `sandbox` false (and the probe child inherits).
pub fn sandbox_wanted() -> bool {
    std::env::var_os("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS").is_none()
}

/// The URL without its fragment.
pub fn without_fragment(u: &str) -> &str {
    u.split('#').next().unwrap_or(u)
}

/// Whether loading `next` over the document at `current` is a move within
/// that document for a browser (the same URL but its fragment, and `next`
/// has one): older WebKit then only scrolls, even for a load of new HTML.
pub fn same_document(current: &str, next: &str) -> bool {
    next.contains('#') && without_fragment(current) == without_fragment(next)
}

impl ViewCore {
    pub fn new(id: super::ViewId, tx: super::HostTx, wk: &'static WebKit) -> Rc<ViewCore> {
        Rc::new(ViewCore {
            id,
            tx,
            wk,
            dead: Cell::new(false),
            crashed: Cell::new(false),
            web: Cell::new(null_mut()),
            loading: Cell::new(false),
            own_next: Cell::new(false),
            foreign: Cell::new(false),
            url: RefCell::new(String::new()),
            queue: RefCell::new(super::linux_input::InputQueue::new()),
            queue_timer: Cell::new(None),
            live: Cell::new(false),
            drop_dirty: Cell::new(false),
            after: RefCell::new(None),
            on_page: RefCell::new(None),
        })
    }

    /// Load `html` at `base` (ends with `EngineEvent::Loaded`). Over a
    /// document at the same URL but its fragment, an empty document comes
    /// first (WebKit before 2.5x would only scroll the old one).
    pub fn load(&self, html: &[u8], base: &str) {
        let web = self.web.get();
        if self.dead.get() || web.is_null() {
            return;
        }
        // SAFETY: a plain query of a live view.
        let current = unsafe { text((self.wk.f.webkit_web_view_get_uri)(web)) }.unwrap_or_default();
        if same_document(&current, base) {
            *self.after.borrow_mut() = Some((html.to_vec(), base.to_string()));
            self.start_load(b"", "about:blank");
        } else {
            self.after.borrow_mut().take();
            self.start_load(html, base);
        }
    }

    fn start_load(&self, html: &[u8], base: &str) {
        let web = self.web.get();
        let g = self.wk.g;
        *self.url.borrow_mut() = base.to_string();
        self.loading.set(true);
        self.own_next.set(true);
        self.foreign.set(false);
        let b = cstr(base);
        // WebKit refuses an empty body; a lone space parses to the same
        // empty document (the parser drops whitespace before <html>).
        let html: &[u8] = if html.is_empty() { b" " } else { html };
        // SAFETY: the bytes are copied into a GBytes the view takes a
        // reference to; the strings live for the call.
        unsafe {
            let bytes = (g.g_bytes_new)(html.as_ptr() as *const c_void, html.len());
            (self.wk.f.webkit_web_view_load_bytes)(web, bytes, c"text/html".as_ptr(), c"UTF-8".as_ptr(), b.as_ptr());
            (g.g_bytes_unref)(bytes);
        }
    }

    /// Queue one input event (`f` dispatches it to the view) and release
    /// what may go.
    pub fn input(self: &Rc<Self>, f: Box<dyn FnOnce()>, family: super::linux_input::Family, ack: Option<super::linux_input::Ack>) {
        self.queue.borrow_mut().push(f, family, ack);
        self.pump();
    }

    /// Release every queued event that may go now; arm the timer of the
    /// queue's wait.
    pub fn pump(self: &Rc<Self>) {
        loop {
            if self.dead.get() {
                return;
            }
            let (next, hits) = {
                let mut q = self.queue.borrow_mut();
                let before = q.bound_hits();
                (q.next(Instant::now()), q.bound_hits() - before)
            };
            if hits > 0 {
                log!(Level::Info, "view {}: the page did not acknowledge its input within 1000 ms; sending on", self.id);
            }
            match next {
                Some(f) => f(),
                None => break,
            }
        }
        let deadline = self.queue.borrow().deadline();
        if let Some(t) = deadline {
            if self.queue_timer.get() != Some(t) {
                self.queue_timer.set(Some(t));
                let me = self.clone();
                let ms = t.saturating_duration_since(Instant::now()).as_micros().div_ceil(1000) as u64;
                after(self.wk.g, ms, move || {
                    if me.queue_timer.get() == Some(t) {
                        me.queue_timer.set(None);
                    }
                    me.pump();
                });
            }
        }
    }

    /// A message the page script posted: input acknowledgements are this
    /// engine's, and what its `on_page` takes; everything else goes to the
    /// host.
    pub fn on_message(self: &Rc<Self>, json: String) {
        if self.dead.get() {
            return;
        }
        if json.starts_with("{\"t\":\"iack\"") {
            let k = serde_json::from_str::<serde_json::Value>(&json).ok().and_then(|v| v["k"].as_str().and_then(super::linux_input::Ack::parse));
            if let Some(k) = k {
                self.queue.borrow_mut().on_ack(k);
                self.pump();
            }
            return;
        }
        if self.on_page.borrow().as_ref().is_some_and(|f| f(&json)) {
            return;
        }
        if self.drop_dirty.get() && json == "{\"t\":\"dirty\"}" {
            return;
        }
        self.tx.event(super::EngineEvent::Page { view: self.id, json });
    }

    /// Our load finished or failed (the empty document before a load: that
    /// load starts now).
    fn loaded(&self, ok: bool, error: Option<String>) {
        let next = self.after.borrow_mut().take();
        if let Some((html, base)) = next {
            if self.loading.get() && !self.dead.get() {
                self.start_load(&html, &base);
                return;
            }
        }
        if self.loading.replace(false) {
            self.tx.event(super::EngineEvent::Loaded { view: self.id, ok, error });
        }
    }
}

unsafe fn core<'a>(data: *mut c_void) -> &'a ViewCore {
    &*(data as *const ViewCore)
}

/// The core of a callback's data with a strong reference (for work that
/// outlives the callback).
unsafe fn core_rc(data: *mut c_void) -> Rc<ViewCore> {
    let p = data as *const ViewCore;
    Rc::increment_strong_count(p);
    Rc::from_raw(p)
}

/// "script-message-received::jupynvim" on the user content manager.
pub unsafe extern "C" fn on_script_message(_ucm: *mut c_void, payload: *mut c_void, data: *mut c_void) {
    let c = core_rc(data);
    if c.dead.get() {
        return;
    }
    if let Some(t) = c.wk.message_text(payload) {
        c.on_message(t);
    }
}

/// "load-changed".
pub unsafe extern "C" fn on_load_changed(web: *mut c_void, event: c_int, data: *mut c_void) {
    let c = core(data);
    if c.dead.get() {
        return;
    }
    match event {
        WEBKIT_LOAD_STARTED => {
            // The main frame starts a load: ours when we asked for one and
            // its navigation came (or no decision was asked for it).
            let own = c.own_next.replace(false) && c.loading.get();
            c.foreign.set(!own);
            if !own {
                let uri = text((c.wk.f.webkit_web_view_get_uri)(web)).unwrap_or_default();
                log!(Level::Debug, "view {}: the page started a load of its own ({}); it stops at its response", c.id, crate::host::cut_text(&uri));
            }
        }
        WEBKIT_LOAD_FINISHED => {
            if c.foreign.replace(false) {
                return;
            }
            c.loaded(true, None);
        }
        _ => {}
    }
}

/// "load-failed": never WebKit's own error page.
pub unsafe extern "C" fn on_load_failed(_web: *mut c_void, _event: c_int, uri: *const c_char, error: *mut GError, data: *mut c_void) -> Gboolean {
    let c = core(data);
    if c.dead.get() || c.crashed.get() {
        return 1;
    }
    if c.foreign.get() || c.wk.is_cancel(error) {
        // A navigation the page made, stopped; or our own superseded load.
        c.foreign.set(false);
        return 1;
    }
    let why = if error.is_null() { "no error text".to_string() } else { text((*error).message).unwrap_or_default() };
    let u = text(uri).unwrap_or_default();
    c.loaded(false, Some(format!("the document did not load: {why} ({})", crate::host::cut_text(&u))));
    1
}

/// "web-process-terminated".
pub unsafe extern "C" fn on_terminated(_web: *mut c_void, reason: c_int, data: *mut c_void) {
    let c = core(data);
    if c.dead.get() || c.crashed.replace(true) {
        return;
    }
    let why = match reason {
        1 => "the page's web process went over its memory limit",
        2 => "the page's web process was ended",
        _ => "the page's web process crashed",
    };
    c.loading.set(false);
    c.tx.event(super::EngineEvent::Crashed { view: c.id, reason: why.into() });
}

/// "decide-policy": the main frame shows only the documents we load (and
/// moves within them); a page's own navigations of its main frame stop:
/// at their navigation for about: pages and history, at their response
/// for the rest. Frames load as the network rules allow. No new windows,
/// no downloads.
pub unsafe extern "C" fn on_decide_policy(_web: *mut c_void, decision: *mut c_void, kind: c_int, data: *mut c_void) -> Gboolean {
    let c = core(data);
    let f = &c.wk.f;
    if c.dead.get() {
        (f.webkit_policy_decision_ignore)(decision);
        return 1;
    }
    match kind {
        WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION => {
            let action = (f.webkit_navigation_policy_decision_get_navigation_action)(decision);
            let (uri, nav) = if action.is_null() {
                (String::new(), -1)
            } else {
                let req = (f.webkit_navigation_action_get_request)(action);
                let uri = if req.is_null() { String::new() } else { text((f.webkit_uri_request_get_uri)(req)).unwrap_or_default() };
                (uri, (f.webkit_navigation_action_get_navigation_type)(action))
            };
            let own = c.own_next.get() && c.loading.get() && uri == *c.url.borrow();
            let refuse = !own && (nav == WEBKIT_NAVIGATION_TYPE_BACK_FORWARD || nav == WEBKIT_NAVIGATION_TYPE_RELOAD || uri == "about:blank");
            if refuse {
                log!(Level::Debug, "view {}: refused a navigation to {}", c.id, crate::host::cut_text(&uri));
                (f.webkit_policy_decision_ignore)(decision);
            } else {
                (f.webkit_policy_decision_use)(decision);
            }
        }
        WEBKIT_POLICY_DECISION_TYPE_RESPONSE => {
            // Before WebKit 2.40 nothing tells a frame's response from the
            // main frame's, and the view's URI is still the old document's
            // here: while the page loads over its main frame, every
            // response counts as that load's. A frame's response in those
            // moments stops with it.
            let main = c.wk.is_main_frame_main_resource.is_none_or(|m| m(decision) != 0);
            if main && c.foreign.get() {
                log!(Level::Debug, "view {}: stopped a navigation the page made at its response", c.id);
                (f.webkit_policy_decision_ignore)(decision);
            } else if (f.webkit_response_policy_decision_is_mime_type_supported)(decision) == 0 {
                (f.webkit_policy_decision_ignore)(decision);
            } else {
                (f.webkit_policy_decision_use)(decision);
            }
        }
        // A window the page opens: never ("create" makes none either).
        WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION => (f.webkit_policy_decision_ignore)(decision),
        _ => (f.webkit_policy_decision_ignore)(decision),
    }
    1
}

/// "create": no window a page opens.
pub unsafe extern "C" fn on_create(_web: *mut c_void, _action: *mut c_void, _data: *mut c_void) -> *mut c_void {
    null_mut()
}

/// "permission-request": every one denied.
pub unsafe extern "C" fn on_permission(_web: *mut c_void, req: *mut c_void, data: *mut c_void) -> Gboolean {
    let c = core(data);
    (c.wk.f.webkit_permission_request_deny)(req);
    1
}

/// "run-file-chooser": no chooser.
pub unsafe extern "C" fn on_file_chooser(_web: *mut c_void, req: *mut c_void, data: *mut c_void) -> Gboolean {
    let c = core(data);
    (c.wk.f.webkit_file_chooser_request_cancel)(req);
    1
}

/// "authenticate": no dialog; the request is cancelled.
pub unsafe extern "C" fn on_authenticate(_web: *mut c_void, req: *mut c_void, data: *mut c_void) -> Gboolean {
    let c = core(data);
    (c.wk.f.webkit_authentication_request_cancel)(req);
    1
}

/// "script-dialog": no dialog. An alert returns at once, a confirm is
/// false, a prompt has no answer; a page that asks before it unloads is
/// let go (as WKWebView does with no UI delegate), so a load we start into
/// it is never held.
pub unsafe extern "C" fn on_script_dialog(_web: *mut c_void, dialog: *mut c_void, data: *mut c_void) -> Gboolean {
    let wk = &*(data as *const WebKit);
    if (wk.f.webkit_script_dialog_get_dialog_type)(dialog) == WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM {
        (wk.f.webkit_script_dialog_confirm_set_confirmed)(dialog, 1);
    }
    1
}

/// Signals whose default would show a window on the user's screen
/// ("script-dialog", "enter-fullscreen", "print", ...): handled, nothing
/// shown. Two and three argument forms (the data is never read).
pub unsafe extern "C" fn handled2(_a: *mut c_void, _b: *mut c_void) -> Gboolean {
    1
}

pub unsafe extern "C" fn handled3(_a: *mut c_void, _b: *mut c_void, _c: *mut c_void) -> Gboolean {
    1
}

pub unsafe extern "C" fn handled4(_a: *mut c_void, _b: *mut c_void, _c: *mut c_void, _d: *mut c_void) -> Gboolean {
    1
}

pub unsafe extern "C" fn handled5(_a: *mut c_void, _b: *mut c_void, _c: *mut c_void, _d: *mut c_void, _e: *mut c_void) -> Gboolean {
    1
}

/// The first WebKit whose website data can live wholly under one directory
/// (`createWithBaseDirectories`; 2.38 leaves `storage` in the home). It is
/// also the first with the memory store of `store_dir`: an older WebKit
/// stays ephemeral.
pub const STORE_ON_DISK: (u32, u32) = (2, 40);

/// The folders of the two stores: a store has one session, and the views
/// without the network have one of their own ([`WebKit::no_route`]).
pub const STORE: &str = "store";
pub const STORE_NO_NETWORK: &str = "store-no-network";

/// WebKit's store: `name` in the helper's temp dir, made here, gone with
/// the temp dir. WebKit's memory store loses a Cache once the last handle
/// to it goes (a reload of the page is enough) and then drops each `put` of
/// a key it held; on disk a Cache stays as the page left it.
pub fn store_dir(tmp: &std::path::Path, name: &str) -> Result<CString, String> {
    use std::os::unix::ffi::OsStrExt;
    let dir = tmp.join(name);
    std::fs::create_dir_all(&dir).map_err(|e| format!("cannot make WebKit's store {}: {e}", dir.display()))?;
    CString::new(dir.as_os_str().as_bytes()).map_err(|_| "the temp dir's path holds a NUL".to_string())
}

/// A web context (WebKitGTK, WPE API 1) with its website data in `dir`.
///
/// # Safety
/// On the main thread; `manager` is `WebKitWebsiteDataManager`'s type.
pub unsafe fn web_context_in(g: &Glib, manager: GType, new_context: unsafe extern "C" fn(*mut c_void) -> *mut c_void, dir: &std::ffi::CStr) -> *mut c_void {
    let m = (g.g_object_new)(manager, c"base-data-directory".as_ptr(), dir.as_ptr(), c"base-cache-directory".as_ptr(), dir.as_ptr(), std::ptr::null::<c_char>());
    if m.is_null() {
        return m;
    }
    let c = new_context(m);
    (g.g_object_unref)(m);
    c
}

/// "download-started" on the context or session: cancelled at once.
pub unsafe extern "C" fn on_download(_ctx: *mut c_void, download: *mut c_void, data: *mut c_void) {
    let wk = &*(data as *const WebKit);
    (wk.f.webkit_download_cancel)(download);
}

/// Connect `handler` with no data when `instance`'s class has `signal`.
///
/// # Safety
/// As [`connect`].
pub unsafe fn connect_plain(g: &Glib, instance: *mut c_void, type_: GType, signal: &str, handler: *const c_void, data: *mut c_void) {
    let s = cstr(signal);
    if (g.g_signal_lookup)(s.as_ptr(), type_) != 0 {
        (g.g_signal_connect_data)(instance, s.as_ptr(), handler, data, None, 0);
    }
}

/// The WebKit view signals both engines connect, each with a reference to
/// the view's core.
///
/// # Safety
/// `web` is a live `WebKitWebView`.
pub unsafe fn connect_view(core: &Rc<ViewCore>, web: *mut c_void) {
    let g = core.wk.g;
    let t = (core.wk.f.webkit_web_view_get_type)();
    connect(g, web, "load-changed", on_load_changed as *const c_void, core);
    connect(g, web, "load-failed", on_load_failed as *const c_void, core);
    connect(g, web, "web-process-terminated", on_terminated as *const c_void, core);
    connect(g, web, "decide-policy", on_decide_policy as *const c_void, core);
    connect(g, web, "permission-request", on_permission as *const c_void, core);
    connect_plain(g, web, t, "create", on_create as *const c_void, null_mut());
    if (g.g_signal_lookup)(c"run-file-chooser".as_ptr(), t) != 0 {
        connect(g, web, "run-file-chooser", on_file_chooser as *const c_void, core);
    }
    if (g.g_signal_lookup)(c"authenticate".as_ptr(), t) != 0 {
        connect(g, web, "authenticate", on_authenticate as *const c_void, core);
    }
    connect_plain(g, web, t, "script-dialog", on_script_dialog as *const c_void, core.wk as *const WebKit as *mut c_void);
    connect_plain(g, web, t, "enter-fullscreen", handled2 as *const c_void, null_mut());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fragment_of_the_same_url_is_the_same_document() {
        assert!(same_document("https://jupynvim.invalid/doc#part", "https://jupynvim.invalid/doc#part"));
        assert!(same_document("https://jupynvim.invalid/doc", "https://jupynvim.invalid/doc#x"));
        assert!(!same_document("https://jupynvim.invalid/doc#x", "https://jupynvim.invalid/doc"), "no fragment: a load");
        assert!(!same_document("https://jupynvim.invalid/a#x", "https://jupynvim.invalid/b#x"));
        assert!(!same_document("", "https://jupynvim.invalid/doc#x"));
    }

    #[test]
    fn descendants_of_this_process_are_found_by_name() {
        let mut child = std::process::Command::new("/bin/sleep").arg("30").spawn().expect("sleep");
        let pid = child.id() as i32;
        // `spawn` can return before the child's exec gave it its name.
        let t = std::time::Instant::now();
        let mut found = descendants_named(&["sleep"]);
        while !found.contains(&pid) && t.elapsed() < std::time::Duration::from_secs(5) {
            std::thread::sleep(std::time::Duration::from_millis(5));
            found = descendants_named(&["sleep"]);
        }
        // SAFETY: our own child.
        unsafe { libc::kill(pid, libc::SIGKILL) };
        let _ = child.wait();
        assert!(found.contains(&pid), "{found:?} holds {pid}");
        assert!(descendants_named(&["no-such-name"]).is_empty());
    }
}
