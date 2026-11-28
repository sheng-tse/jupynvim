//! Headless Wayland displays of the helper's own, for WebKitGTK on a
//! Wayland session without XWayland, and where `DISPLAY` names an X display
//! that is not on this host (`super::gtk_session`). GDK 3 takes a Wayland
//! window's scale only from the output it is on, so display `n` has one
//! output of scale `n`: display 1 is GDK's default, and each whole device
//! scale of 2 or more has a display for the hidden window that embeds the
//! views of that scale. The helper and its web processes (which take
//! `WAYLAND_DISPLAY`, set to display 1) connect only to these, never to the
//! session's compositor or to an X display.
//!
//! A display is a libwayland-server display (`libwayland-server.so.0`, by
//! `dlopen`) on a thread of its own (`jnv-wl-<n>`), listening on
//! `<dir>/wl-<pid>-<n>` in the helper's temp dir, with the globals GDK
//! binds and nothing more: wl_compositor 4, wl_shm 1, wl_data_device_manager
//! 3, wl_output 2, wl_seat 5, xdg_wm_base 1 and wl_subcompositor 1. Every
//! resource has one dispatcher: a request that makes an object (a `new_id`
//! argument) makes it at its parent's version, a file descriptor a request
//! passes is closed, a frame callback is done at once, and `destroy` and
//! `release` destroy. Nothing is ever shown on a display: the engine's views
//! are offscreen windows and their snapshots WebKit's own.
//!
//! The `repr(C)` mirrors copy `wayland-util.h` of wayland 1.23 field for
//! field (the layout test pins them for 64-bit targets); the xdg-shell
//! tables are version 1 of `xdg-shell.xml`, message for message.

use std::ffi::{c_char, c_int, c_void, CStr};
use std::os::fd::IntoRawFd;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::{mpsc, OnceLock};
use std::time::Duration;

use super::glib::{syms, Lib};
use crate::log::Level;

/// `struct wl_message` (wayland-util.h:71).
#[repr(C)]
pub struct WlMessage {
    pub name: *const c_char,
    pub signature: *const c_char,
    pub types: *const *const WlInterface,
}

/// `struct wl_interface` (wayland-util.h:103).
#[repr(C)]
pub struct WlInterface {
    pub name: *const c_char,
    pub version: c_int,
    pub method_count: c_int,
    pub methods: *const WlMessage,
    pub event_count: c_int,
    pub events: *const WlMessage,
}

/// `union wl_argument` (wayland-util.h:681).
#[repr(C)]
#[derive(Clone, Copy)]
pub union WlArgument {
    pub i: i32,
    pub u: u32,
    pub f: i32,
    pub s: *const c_char,
    pub o: *mut c_void,
    pub n: u32,
    pub a: *mut c_void,
    pub h: i32,
}

/// `wl_dispatcher_func_t` (wayland-util.h:697).
type DispatchFn = unsafe extern "C" fn(*const c_void, *mut c_void, u32, *const WlMessage, *mut WlArgument) -> c_int;
/// `wl_global_bind_func_t` (wayland-server-core.h:243).
type BindFn = unsafe extern "C" fn(*mut c_void, *mut c_void, u32, u32);

syms! {
    pub struct WlServerFns {
        wl_display_create: unsafe extern "C" fn() -> *mut c_void;
        wl_display_add_socket_fd: unsafe extern "C" fn(*mut c_void, c_int) -> c_int;
        wl_display_run: unsafe extern "C" fn(*mut c_void);
        wl_global_create: unsafe extern "C" fn(*mut c_void, *const WlInterface, c_int, *mut c_void, BindFn) -> *mut c_void;
        wl_resource_create: unsafe extern "C" fn(*mut c_void, *const WlInterface, c_int, u32) -> *mut c_void;
        wl_resource_set_dispatcher: unsafe extern "C" fn(*mut c_void, DispatchFn, *const c_void, *mut c_void, Option<unsafe extern "C" fn(*mut c_void)>);
        wl_resource_destroy: unsafe extern "C" fn(*mut c_void);
        wl_resource_get_version: unsafe extern "C" fn(*mut c_void) -> c_int;
        wl_resource_get_client: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        wl_resource_get_class: unsafe extern "C" fn(*mut c_void) -> *const c_char;
        wl_resource_post_event_array: unsafe extern "C" fn(*mut c_void, u32, *mut WlArgument);
        wl_client_post_no_memory: unsafe extern "C" fn(*mut c_void);
    }
}

/// The core interfaces of libwayland-server's own tables: the globals, and
/// every interface a child resource of theirs can have (so a library that
/// lacks one fails the load, naming it).
#[allow(dead_code)]
pub struct Core {
    pub compositor: *const WlInterface,
    pub shm: *const WlInterface,
    pub data_device_manager: *const WlInterface,
    pub output: *const WlInterface,
    pub seat: *const WlInterface,
    pub subcompositor: *const WlInterface,
    pub surface: *const WlInterface,
    pub region: *const WlInterface,
    pub shm_pool: *const WlInterface,
    pub buffer: *const WlInterface,
    pub data_source: *const WlInterface,
    pub data_device: *const WlInterface,
    pub data_offer: *const WlInterface,
    pub pointer: *const WlInterface,
    pub keyboard: *const WlInterface,
    pub touch: *const WlInterface,
    pub callback: *const WlInterface,
    pub subsurface: *const WlInterface,
}

impl Core {
    fn load(lib: &Lib) -> Result<Core, String> {
        let i = |name: &str| lib.sym(name).map(|p| p as *const WlInterface);
        Ok(Core {
            compositor: i("wl_compositor_interface")?,
            shm: i("wl_shm_interface")?,
            data_device_manager: i("wl_data_device_manager_interface")?,
            output: i("wl_output_interface")?,
            seat: i("wl_seat_interface")?,
            subcompositor: i("wl_subcompositor_interface")?,
            surface: i("wl_surface_interface")?,
            region: i("wl_region_interface")?,
            shm_pool: i("wl_shm_pool_interface")?,
            buffer: i("wl_buffer_interface")?,
            data_source: i("wl_data_source_interface")?,
            data_device: i("wl_data_device_interface")?,
            data_offer: i("wl_data_offer_interface")?,
            pointer: i("wl_pointer_interface")?,
            keyboard: i("wl_keyboard_interface")?,
            touch: i("wl_touch_interface")?,
            callback: i("wl_callback_interface")?,
            subsurface: i("wl_subsurface_interface")?,
        })
    }
}

/// The xdg-shell interfaces at version 1, made once (their message tables
/// point at libwayland-server's `wl_surface`, `wl_seat` and `wl_output`).
#[cfg_attr(not(test), allow(dead_code))]
pub struct Xdg {
    pub wm_base: *const WlInterface,
    pub positioner: *const WlInterface,
    pub surface: *const WlInterface,
    pub toplevel: *const WlInterface,
    pub popup: *const WlInterface,
}

/// libwayland-server and the tables a display serves.
pub struct Wl {
    pub f: WlServerFns,
    pub core: Core,
    pub xdg: Xdg,
}

// Function and table addresses only, never written after the load.
unsafe impl Send for Wl {}
unsafe impl Sync for Wl {}

static WL: OnceLock<Result<Wl, String>> = OnceLock::new();

/// libwayland-server (`wpe_sys::wayland_server`, opened once), loaded once.
pub fn load() -> Result<&'static Wl, String> {
    WL.get_or_init(|| {
        let lib = super::wpe_sys::wayland_server()?;
        let core = Core::load(lib)?;
        let xdg = xdg_tables(&core);
        Ok(Wl { f: WlServerFns::load(lib)?, core, xdg })
    })
    .as_ref()
    .map_err(Clone::clone)
}

/// A message of a table: its name, signature and argument types (one per
/// argument, null where the argument is no object), kept for the process.
fn msg(name: &'static CStr, sig: &'static CStr, types: &[*const WlInterface]) -> WlMessage {
    let types: &'static [*const WlInterface] = Box::leak(types.to_vec().into_boxed_slice());
    WlMessage { name: name.as_ptr(), signature: sig.as_ptr(), types: types.as_ptr() }
}

/// The five xdg-shell interfaces of `xdg-shell.xml` at version 1.
fn xdg_tables(core: &Core) -> Xdg {
    let none = std::ptr::null::<WlInterface>();
    let blank = || WlInterface { name: std::ptr::null(), version: 1, method_count: 0, methods: std::ptr::null(), event_count: 0, events: std::ptr::null() };
    // The interfaces first (the tables point at each other), then their
    // messages.
    let ifs: &'static mut [WlInterface; 5] = Box::leak(Box::new([blank(), blank(), blank(), blank(), blank()]));
    let p: [*mut WlInterface; 5] = {
        let base = ifs.as_mut_ptr();
        // SAFETY: indices inside the five-element array.
        unsafe { [base, base.add(1), base.add(2), base.add(3), base.add(4)] }
    };
    let (wm, pos, surf, top, pop) = (p[0] as *const WlInterface, p[1] as *const WlInterface, p[2] as *const WlInterface, p[3] as *const WlInterface, p[4] as *const WlInterface);
    let table = |m: Vec<WlMessage>| -> (c_int, *const WlMessage) {
        let m: &'static [WlMessage] = Box::leak(m.into_boxed_slice());
        (m.len() as c_int, if m.is_empty() { std::ptr::null() } else { m.as_ptr() })
    };
    let fill = |i: *mut WlInterface, name: &'static CStr, methods: Vec<WlMessage>, events: Vec<WlMessage>| {
        let (mc, mp) = table(methods);
        let (ec, ep) = table(events);
        // SAFETY: one of the five leaked interfaces, written once before
        // any display uses it.
        unsafe { *i = WlInterface { name: name.as_ptr(), version: 1, method_count: mc, methods: mp, event_count: ec, events: ep } };
    };
    fill(
        p[0],
        c"xdg_wm_base",
        vec![msg(c"destroy", c"", &[]), msg(c"create_positioner", c"n", &[pos]), msg(c"get_xdg_surface", c"no", &[surf, core.surface]), msg(c"pong", c"u", &[none])],
        vec![msg(c"ping", c"u", &[none])],
    );
    fill(
        p[1],
        c"xdg_positioner",
        vec![
            msg(c"destroy", c"", &[]),
            msg(c"set_size", c"ii", &[none, none]),
            msg(c"set_anchor_rect", c"iiii", &[none, none, none, none]),
            msg(c"set_anchor", c"u", &[none]),
            msg(c"set_gravity", c"u", &[none]),
            msg(c"set_constraint_adjustment", c"u", &[none]),
            msg(c"set_offset", c"ii", &[none, none]),
        ],
        vec![],
    );
    fill(
        p[2],
        c"xdg_surface",
        vec![
            msg(c"destroy", c"", &[]),
            msg(c"get_toplevel", c"n", &[top]),
            msg(c"get_popup", c"n?oo", &[pop, surf, pos]),
            msg(c"set_window_geometry", c"iiii", &[none, none, none, none]),
            msg(c"ack_configure", c"u", &[none]),
        ],
        vec![msg(c"configure", c"u", &[none])],
    );
    fill(
        p[3],
        c"xdg_toplevel",
        vec![
            msg(c"destroy", c"", &[]),
            msg(c"set_parent", c"?o", &[top]),
            msg(c"set_title", c"s", &[none]),
            msg(c"set_app_id", c"s", &[none]),
            msg(c"show_window_menu", c"ouii", &[core.seat, none, none, none]),
            msg(c"move", c"ou", &[core.seat, none]),
            msg(c"resize", c"ouu", &[core.seat, none, none]),
            msg(c"set_max_size", c"ii", &[none, none]),
            msg(c"set_min_size", c"ii", &[none, none]),
            msg(c"set_maximized", c"", &[]),
            msg(c"unset_maximized", c"", &[]),
            msg(c"set_fullscreen", c"?o", &[core.output]),
            msg(c"unset_fullscreen", c"", &[]),
            msg(c"set_minimized", c"", &[]),
        ],
        vec![msg(c"configure", c"iia", &[none, none, none]), msg(c"close", c"", &[])],
    );
    fill(
        p[4],
        c"xdg_popup",
        vec![msg(c"destroy", c"", &[]), msg(c"grab", c"ou", &[core.seat, none])],
        vec![msg(c"configure", c"iiii", &[none, none, none, none]), msg(c"popup_done", c"", &[])],
    );
    Xdg { wm_base: wm, positioner: pos, surface: surf, toplevel: top, popup: pop }
}

/// The globals of a display: interface, version, and what a bind sends.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Kind {
    Compositor,
    Shm,
    DataDeviceManager,
    Output,
    Seat,
    WmBase,
    Subcompositor,
}

const GLOBALS: [(Kind, c_int); 7] = [
    (Kind::Compositor, 4),
    (Kind::Shm, 1),
    (Kind::DataDeviceManager, 3),
    (Kind::Output, 2),
    (Kind::Seat, 5),
    (Kind::WmBase, 1),
    (Kind::Subcompositor, 1),
];

/// What a global's bind gets (kept for the process).
struct Global {
    wl: &'static Wl,
    kind: Kind,
    iface: *const WlInterface,
    scale: i32,
}

/// `WL_SHM_FORMAT_ARGB8888` and `WL_SHM_FORMAT_XRGB8888`.
const SHM_FORMATS: [u32; 2] = [0, 1];
/// `wl_output` events: geometry, mode, done (since 2), scale (since 2).
const OUTPUT_GEOMETRY: u32 = 0;
const OUTPUT_MODE: u32 = 1;
const OUTPUT_DONE: u32 = 2;
const OUTPUT_SCALE: u32 = 3;
/// `WL_OUTPUT_MODE_CURRENT | WL_OUTPUT_MODE_PREFERRED`.
const MODE_CURRENT_PREFERRED: u32 = 3;
/// `wl_seat` events: capabilities, name (since 2); pointer and keyboard.
const SEAT_CAPABILITIES: u32 = 0;
const SEAT_NAME: u32 = 1;
const SEAT_POINTER_KEYBOARD: u32 = 3;

/// The dispatcher of every resource (`wl_dispatcher_func_t`); its
/// implementation pointer is the loaded library ([`Wl`]).
unsafe extern "C" fn dispatch(wl: *const c_void, target: *mut c_void, _opcode: u32, msg: *const WlMessage, args: *mut WlArgument) -> c_int {
    let wl = &*(wl as *const Wl);
    let f = &wl.f;
    let r = target;
    let client = (f.wl_resource_get_client)(r);
    let msg = &*msg;
    let mut made: *mut c_void = std::ptr::null_mut();
    let mut i = 0usize;
    for &c in CStr::from_ptr(msg.signature).to_bytes() {
        match c {
            b'0'..=b'9' | b'?' => continue,
            b'n' => {
                let t = *msg.types.add(i);
                if !t.is_null() {
                    made = (f.wl_resource_create)(client, t, (f.wl_resource_get_version)(r), (*args.add(i)).n);
                    if made.is_null() {
                        (f.wl_client_post_no_memory)(client);
                    } else {
                        (f.wl_resource_set_dispatcher)(made, dispatch, wl as *const Wl as *const c_void, std::ptr::null_mut(), None);
                    }
                }
            }
            b'h' => {
                libc::close((*args.add(i)).h);
            }
            _ => {}
        }
        i += 1;
    }
    let name = CStr::from_ptr(msg.name).to_bytes();
    let class = CStr::from_ptr((f.wl_resource_get_class)(r)).to_bytes();
    if !made.is_null() && class == b"wl_surface" && name == b"frame" {
        // Nothing is shown, so every frame is done at once.
        let mut a = [WlArgument { u: 0 }];
        (f.wl_resource_post_event_array)(made, 0, a.as_mut_ptr());
        (f.wl_resource_destroy)(made);
    }
    if name == b"destroy" || name == b"release" {
        (f.wl_resource_destroy)(r);
    }
    0
}

/// A global's bind (`wl_global_bind_func_t`): the resource, with the
/// events a compositor sends at once.
unsafe extern "C" fn bind(client: *mut c_void, data: *mut c_void, version: u32, id: u32) {
    let g = &*(data as *const Global);
    let f = &g.wl.f;
    let r = (f.wl_resource_create)(client, g.iface, version as c_int, id);
    if r.is_null() {
        (f.wl_client_post_no_memory)(client);
        return;
    }
    (f.wl_resource_set_dispatcher)(r, dispatch, g.wl as *const Wl as *const c_void, std::ptr::null_mut(), None);
    // (An event of no arguments reads none: the empty slice's pointer is
    // never read.)
    let post = |opcode: u32, a: &mut [WlArgument]| (f.wl_resource_post_event_array)(r, opcode, a.as_mut_ptr());
    match g.kind {
        Kind::Shm => {
            for fmt in SHM_FORMATS {
                post(0, &mut [WlArgument { u: fmt }]);
            }
        }
        Kind::Output => {
            let (make, model) = (c"jupynvim", c"headless");
            post(
                OUTPUT_GEOMETRY,
                &mut [
                    WlArgument { i: 0 },
                    WlArgument { i: 0 },
                    WlArgument { i: 600 },
                    WlArgument { i: 340 },
                    WlArgument { i: 0 },
                    WlArgument { s: make.as_ptr() },
                    WlArgument { s: model.as_ptr() },
                    WlArgument { i: 0 },
                ],
            );
            post(OUTPUT_MODE, &mut [WlArgument { u: MODE_CURRENT_PREFERRED }, WlArgument { i: 1920 }, WlArgument { i: 1080 }, WlArgument { i: 60000 }]);
            if version >= 2 {
                post(OUTPUT_SCALE, &mut [WlArgument { i: g.scale }]);
                post(OUTPUT_DONE, &mut []);
            }
        }
        Kind::Seat => {
            post(SEAT_CAPABILITIES, &mut [WlArgument { u: SEAT_POINTER_KEYBOARD }]);
            if version >= 2 {
                post(SEAT_NAME, &mut [WlArgument { s: c"seat0".as_ptr() }]);
            }
        }
        Kind::Compositor | Kind::DataDeviceManager | Kind::WmBase | Kind::Subcompositor => {}
    }
}

/// The longest socket path a display takes (`sun_path` holds 108 bytes).
pub const MAX_PATH: usize = 99;

/// The socket path of display `n` in `dir`, or why it cannot be one.
pub fn socket_path(dir: &Path, n: u32) -> Result<PathBuf, String> {
    let p = dir.join(format!("wl-{}-{n}", std::process::id()));
    if p.as_os_str().len() > MAX_PATH {
        return Err(format!("the temp dir {} is too long for a display's socket ({} bytes; at most {MAX_PATH})", dir.display(), p.as_os_str().len()));
    }
    Ok(p)
}

/// GDK's Wayland backend opens no display without `XDG_RUNTIME_DIR` (a
/// shell can keep `WAYLAND_DISPLAY` and lose it): where it is not set,
/// `dir` (the helper's own 0700 temp dir) stands in. Before GTK starts.
pub fn ensure_runtime_dir(dir: &Path) {
    if std::env::var_os("XDG_RUNTIME_DIR").map_or(true, |v| v.is_empty()) {
        std::env::set_var("XDG_RUNTIME_DIR", dir);
    }
}

/// One headless display, serving until the process ends.
pub struct HeadlessDisplay {
    pub path: PathBuf,
}

impl HeadlessDisplay {
    /// Display `n` (its output at scale `n`), listening on
    /// `<dir>/wl-<pid>-<n>`, ready when this returns.
    pub fn start(dir: &Path, n: u32) -> Result<HeadlessDisplay, String> {
        let wl = load()?;
        let path = socket_path(dir, n)?;
        // One of an earlier engine of this process (a pid is never two
        // live processes).
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).map_err(|e| format!("cannot listen on {}: {e}", path.display()))?;
        let (tx, rx) = mpsc::channel::<Result<(), String>>();
        std::thread::Builder::new()
            .name(format!("jnv-wl-{n}"))
            .spawn(move || serve(wl, listener, n, tx))
            .map_err(|e| format!("cannot start the thread of display {n}: {e}"))?;
        match rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(())) => {
                log!(Level::Debug, "headless Wayland display {n} (output scale {n}) on {}", path.display());
                Ok(HeadlessDisplay { path })
            }
            Ok(Err(why)) => Err(why),
            Err(_) => Err(format!("headless Wayland display {n} did not start")),
        }
    }

    /// Remove the socket (connections made stay).
    pub fn remove_socket(&self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// The display's thread: the display, its socket and globals, ready, then
/// its loop for the process's life.
fn serve(wl: &'static Wl, listener: UnixListener, n: u32, ready: mpsc::Sender<Result<(), String>>) {
    let f = &wl.f;
    // SAFETY: libwayland-server calls on this display's own thread only;
    // the socket's fd passes to the display, which closes it; each global's
    // data is leaked and lives for the process.
    unsafe {
        let d = (f.wl_display_create)();
        if d.is_null() {
            let _ = ready.send(Err(format!("libwayland-server made no display {n}")));
            return;
        }
        if (f.wl_display_add_socket_fd)(d, listener.into_raw_fd()) != 0 {
            let _ = ready.send(Err(format!("display {n} did not take its socket")));
            return;
        }
        for (kind, version) in GLOBALS {
            let iface = match kind {
                Kind::Compositor => wl.core.compositor,
                Kind::Shm => wl.core.shm,
                Kind::DataDeviceManager => wl.core.data_device_manager,
                Kind::Output => wl.core.output,
                Kind::Seat => wl.core.seat,
                Kind::WmBase => wl.xdg.wm_base,
                Kind::Subcompositor => wl.core.subcompositor,
            };
            let g = Box::into_raw(Box::new(Global { wl, kind, iface, scale: n as i32 }));
            if (f.wl_global_create)(d, iface, version, g as *mut c_void, bind).is_null() {
                let _ = ready.send(Err(format!("display {n} made no {kind:?} global")));
                return;
            }
        }
        let _ = ready.send(Ok(()));
        drop(ready);
        (f.wl_display_run)(d);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    /// The mirrors on a 64-bit target, as wayland-util.h lays them out.
    #[test]
    fn wayland_struct_layouts() {
        assert_eq!(size_of::<*mut c_void>(), 8, "the helper is built for 64-bit targets only");
        assert_eq!(size_of::<WlMessage>(), 24);
        assert_eq!([offset_of!(WlMessage, signature), offset_of!(WlMessage, types)], [8, 16]);
        assert_eq!(size_of::<WlInterface>(), 40);
        assert_eq!(
            [
                offset_of!(WlInterface, version),
                offset_of!(WlInterface, method_count),
                offset_of!(WlInterface, methods),
                offset_of!(WlInterface, event_count),
                offset_of!(WlInterface, events)
            ],
            [8, 12, 16, 24, 32]
        );
        assert_eq!(size_of::<WlArgument>(), 8);
    }

    /// Display 2 opened by GDK's Wayland backend: its monitor 0 has the
    /// output's scale, 2, the scale GDK gives the window that embeds the
    /// views of scale 2 (with the runtime dir the engine gives GDK where
    /// none is set, as in the suite's runs). Where GTK does not load it
    /// says so and passes, unless `JNV_WEB_ENGINES` names webkitgtk.
    #[test]
    fn a_headless_display_has_the_outputs_scale() {
        let g = match super::super::gtk_sys::load() {
            Ok(g) => g,
            Err(e) => {
                let named = std::env::var("JNV_WEB_ENGINES").is_ok_and(|v| v.split(',').any(|x| x.trim() == "webkitgtk"));
                assert!(!named, "webkitgtk is named in JNV_WEB_ENGINES but GTK does not load: {e}");
                println!("GTK does not load here ({e}); not run");
                return;
            }
        };
        let dir = std::env::temp_dir().join(format!("jnv-wl-unit-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a temp dir");
        ensure_runtime_dir(&dir);
        let d2 = HeadlessDisplay::start(&dir, 2).expect("display 2");
        let path = super::super::glib::cstr(&d2.path.to_string_lossy());
        // SAFETY: GDK's backend choice before anything of GDK ran in this
        // process (no other test touches GDK), then plain GDK calls.
        let scale = unsafe {
            (g.gdk.gdk_set_allowed_backends)(c"wayland".as_ptr());
            let d = (g.gdk.gdk_display_open)(path.as_ptr());
            assert!(!d.is_null(), "GDK's Wayland backend did not open {}", d2.path.display());
            let m = (g.gdk.gdk_display_get_monitor)(d, 0);
            assert!(!m.is_null(), "display 2 has no monitor 0");
            (g.gdk.gdk_monitor_get_scale_factor)(m)
        };
        d2.remove_socket();
        let _ = std::fs::remove_dir(&dir);
        assert_eq!(scale, 2, "monitor 0 of display 2");
    }

    fn text(p: *const c_char) -> String {
        // SAFETY: a NUL-terminated string of the tables.
        unsafe { CStr::from_ptr(p).to_string_lossy().into_owned() }
    }

    /// An interface's messages as `name signature [types]`, a type by its
    /// interface's name (`-` for none).
    fn messages(m: *const WlMessage, count: c_int) -> Vec<String> {
        (0..count as usize)
            .map(|k| {
                // SAFETY: `count` messages, each with a type per argument.
                let m = unsafe { &*m.add(k) };
                let sig = text(m.signature);
                let args = sig.bytes().filter(|c| !c.is_ascii_digit() && *c != b'?').count();
                let types: Vec<String> = (0..args)
                    .map(|a| {
                        // SAFETY: as above.
                        let t = unsafe { *m.types.add(a) };
                        if t.is_null() {
                            "-".to_string()
                        } else {
                            // SAFETY: an interface of the tables or the library.
                            text(unsafe { (*t).name })
                        }
                    })
                    .collect();
                format!("{} {} [{}]", text(m.name), sig, types.join(" "))
            })
            .collect()
    }

    /// The xdg-shell tables are version 1 of `xdg-shell.xml` (as
    /// wayland-scanner writes them), each pointing at the right
    /// interfaces; the core interfaces are the library's. Where
    /// libwayland-server is not installed it says so and passes.
    #[test]
    fn the_xdg_tables_are_xdg_shell_version_1() {
        let wl = match load() {
            Ok(w) => w,
            Err(e) => {
                println!("libwayland-server does not load here ({e}); not run");
                return;
            }
        };
        // SAFETY: the library's interfaces and the tables, read only.
        let iface = |i: *const WlInterface| unsafe { (text((*i).name), (*i).version, messages((*i).methods, (*i).method_count), messages((*i).events, (*i).event_count)) };
        for (i, name) in [(wl.core.surface, "wl_surface"), (wl.core.seat, "wl_seat"), (wl.core.output, "wl_output"), (wl.core.compositor, "wl_compositor"), (wl.core.callback, "wl_callback")] {
            assert_eq!(iface(i).0, name);
        }
        let v = |m: &[&str]| m.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            iface(wl.xdg.wm_base),
            (
                "xdg_wm_base".into(),
                1,
                v(&["destroy  []", "create_positioner n [xdg_positioner]", "get_xdg_surface no [xdg_surface wl_surface]", "pong u [-]"]),
                v(&["ping u [-]"])
            )
        );
        assert_eq!(
            iface(wl.xdg.positioner),
            (
                "xdg_positioner".into(),
                1,
                v(&[
                    "destroy  []",
                    "set_size ii [- -]",
                    "set_anchor_rect iiii [- - - -]",
                    "set_anchor u [-]",
                    "set_gravity u [-]",
                    "set_constraint_adjustment u [-]",
                    "set_offset ii [- -]"
                ]),
                v(&[])
            )
        );
        assert_eq!(
            iface(wl.xdg.surface),
            (
                "xdg_surface".into(),
                1,
                v(&[
                    "destroy  []",
                    "get_toplevel n [xdg_toplevel]",
                    "get_popup n?oo [xdg_popup xdg_surface xdg_positioner]",
                    "set_window_geometry iiii [- - - -]",
                    "ack_configure u [-]"
                ]),
                v(&["configure u [-]"])
            )
        );
        assert_eq!(
            iface(wl.xdg.toplevel),
            (
                "xdg_toplevel".into(),
                1,
                v(&[
                    "destroy  []",
                    "set_parent ?o [xdg_toplevel]",
                    "set_title s [-]",
                    "set_app_id s [-]",
                    "show_window_menu ouii [wl_seat - - -]",
                    "move ou [wl_seat -]",
                    "resize ouu [wl_seat - -]",
                    "set_max_size ii [- -]",
                    "set_min_size ii [- -]",
                    "set_maximized  []",
                    "unset_maximized  []",
                    "set_fullscreen ?o [wl_output]",
                    "unset_fullscreen  []",
                    "set_minimized  []"
                ]),
                v(&["configure iia [- - -]", "close  []"])
            )
        );
        assert_eq!(
            iface(wl.xdg.popup),
            ("xdg_popup".into(), 1, v(&["destroy  []", "grab ou [wl_seat -]"]), v(&["configure iiii [- - - -]", "popup_done  []"]))
        );
    }

    /// libwayland-client's calls a Wayland client makes, for the
    /// dispatcher's test.
    struct Client {
        connect: unsafe extern "C" fn(*const c_char) -> *mut c_void,
        roundtrip: unsafe extern "C" fn(*mut c_void) -> c_int,
        disconnect: unsafe extern "C" fn(*mut c_void),
        make: unsafe extern "C" fn(*mut c_void, u32, *mut WlArgument, *const WlInterface, u32) -> *mut c_void,
        marshal: unsafe extern "C" fn(*mut c_void, u32, *mut WlArgument),
        listen: unsafe extern "C" fn(*mut c_void, *const c_void, *mut c_void) -> c_int,
        id: unsafe extern "C" fn(*mut c_void) -> u32,
        destroy: unsafe extern "C" fn(*mut c_void),
        registry: *const WlInterface,
        compositor: *const WlInterface,
        surface: *const WlInterface,
        callback: *const WlInterface,
        shm: *const WlInterface,
        shm_pool: *const WlInterface,
    }

    fn client() -> Result<Client, String> {
        let l = Lib::open(&["libwayland-client.so.0"], false)?;
        // SAFETY: each symbol has the C signature of wayland-client-core.h.
        unsafe {
            let f = |n: &str| l.sym(n);
            Ok(Client {
                connect: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*const c_char) -> *mut c_void>(f("wl_display_connect")?),
                roundtrip: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void) -> c_int>(f("wl_display_roundtrip")?),
                disconnect: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void)>(f("wl_display_disconnect")?),
                make: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void, u32, *mut WlArgument, *const WlInterface, u32) -> *mut c_void>(
                    f("wl_proxy_marshal_array_constructor_versioned")?,
                ),
                marshal: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void, u32, *mut WlArgument)>(f("wl_proxy_marshal_array")?),
                listen: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void, *const c_void, *mut c_void) -> c_int>(f("wl_proxy_add_listener")?),
                id: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void) -> u32>(f("wl_proxy_get_id")?),
                destroy: std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void)>(f("wl_proxy_destroy")?),
                registry: f("wl_registry_interface")? as *const WlInterface,
                compositor: f("wl_compositor_interface")? as *const WlInterface,
                surface: f("wl_surface_interface")? as *const WlInterface,
                callback: f("wl_callback_interface")? as *const WlInterface,
                shm: f("wl_shm_interface")? as *const WlInterface,
                shm_pool: f("wl_shm_pool_interface")? as *const WlInterface,
            })
        }
    }

    /// What the registry announced: `(name, interface, version)`.
    type Globals = Vec<(u32, String, u32)>;

    unsafe extern "C" fn on_global(data: *mut c_void, _r: *mut c_void, name: u32, iface: *const c_char, version: u32) {
        (*(data as *mut Globals)).push((name, text(iface), version));
    }
    unsafe extern "C" fn on_global_remove(_d: *mut c_void, _r: *mut c_void, _name: u32) {}
    unsafe extern "C" fn on_done(data: *mut c_void, _cb: *mut c_void, _t: u32) {
        *(data as *mut u32) += 1;
    }

    /// One `wl_shm.create_pool` whose descriptor is a pipe's write end
    /// (close-on-exec, nonblocking), then one roundtrip: `Err` names every
    /// descriptor of this process besides the read end that still links to
    /// the pipe (the server kept the one the request passed). The close is
    /// read in this process's own descriptor table: the pipe's end of file
    /// would also wait for a child another test thread forked meanwhile,
    /// which holds a copy of the write end until its exec.
    unsafe fn pool_round(c: &Client, d: *mut c_void, shm: *mut c_void) -> Result<(), String> {
        let mut fds = [0 as c_int; 2];
        assert_eq!(libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC | libc::O_NONBLOCK), 0);
        let pipe = std::fs::read_link(format!("/proc/self/fd/{}", fds[0])).expect("the read end's link");
        let mut a = [WlArgument { n: 0 }, WlArgument { h: fds[1] }, WlArgument { i: 4096 }];
        let pool = (c.make)(shm, 0, a.as_mut_ptr(), c.shm_pool, 1);
        assert!(!pool.is_null());
        libc::close(fds[1]);
        assert!((c.roundtrip)(d) >= 0);
        let held: Vec<c_int> = std::fs::read_dir("/proc/self/fd")
            .expect("/proc/self/fd")
            .filter_map(|e| e.ok()?.file_name().to_str()?.parse::<c_int>().ok())
            .filter(|&f| f != fds[0] && std::fs::read_link(format!("/proc/self/fd/{f}")).is_ok_and(|l| l == pipe))
            .collect();
        libc::close(fds[0]);
        // wl_shm_pool.destroy.
        (c.marshal)(pool, 1, [WlArgument { u: 0 }].as_mut_ptr());
        (c.destroy)(pool);
        if held.is_empty() {
            Ok(())
        } else {
            Err(format!("the pool's descriptor is still open in the server: descriptors {held:?} of this process hold the pipe"))
        }
    }

    /// The dispatcher, seen by a Wayland client: the globals GDK binds at
    /// their versions; a frame callback is done at once; a file descriptor
    /// a request passes (`wl_shm.create_pool`'s) is closed; `destroy`
    /// destroys (the server deletes the object's id, which the client then
    /// gives the next object). Where libwayland is not installed it says so
    /// and passes.
    #[test]
    fn the_dispatcher_answers_as_a_compositor() {
        let (wl, c) = match (load(), client()) {
            (Ok(w), Ok(c)) => (w, c),
            (Err(e), _) | (_, Err(e)) => {
                println!("libwayland does not load here ({e}); not run");
                return;
            }
        };
        let _ = wl;
        let dir = std::env::temp_dir().join(format!("jnv-wl-disp-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a temp dir");
        let d1 = HeadlessDisplay::start(&dir, 1).expect("display 1");
        let path = super::super::glib::cstr(&d1.path.to_string_lossy());
        let registry_listener: [*const c_void; 2] = [on_global as *const c_void, on_global_remove as *const c_void];
        let callback_listener: [*const c_void; 1] = [on_done as *const c_void];
        // SAFETY: libwayland-client calls on this thread's own connection;
        // every argument array has one entry per argument of the message;
        // the listeners and their data outlive the connection.
        unsafe {
            let d = (c.connect)(path.as_ptr());
            assert!(!d.is_null(), "no connection to {}", d1.path.display());
            let mut globals: Globals = Vec::new();
            let registry = (c.make)(d, 1, [WlArgument { n: 0 }].as_mut_ptr(), c.registry, 1);
            (c.listen)(registry, registry_listener.as_ptr() as *const c_void, &mut globals as *mut Globals as *mut c_void);
            assert!((c.roundtrip)(d) >= 0);
            let mut names: Vec<(String, u32)> = globals.iter().map(|(_, i, v)| (i.clone(), *v)).collect();
            names.sort();
            let want = [("wl_compositor", 4), ("wl_data_device_manager", 3), ("wl_output", 2), ("wl_seat", 5), ("wl_shm", 1), ("wl_subcompositor", 1), ("xdg_wm_base", 1)];
            assert_eq!(names, want.iter().map(|(i, v)| (i.to_string(), *v)).collect::<Vec<_>>(), "the globals");
            let bind = |iface: &str, i: *const WlInterface| {
                let (name, _, v) = globals.iter().find(|g| g.1 == iface).cloned().expect("a global");
                let s = super::super::glib::cstr(iface);
                let mut a = [WlArgument { u: name }, WlArgument { s: s.as_ptr() }, WlArgument { u: v }, WlArgument { n: 0 }];
                (c.make)(registry, 0, a.as_mut_ptr(), i, v)
            };
            let comp = bind("wl_compositor", c.compositor);
            let shm = bind("wl_shm", c.shm);
            // A frame callback: done at once.
            let s1 = (c.make)(comp, 0, [WlArgument { n: 0 }].as_mut_ptr(), c.surface, 4);
            let mut done = 0u32;
            let cb = (c.make)(s1, 3, [WlArgument { n: 0 }].as_mut_ptr(), c.callback, 1);
            (c.listen)(cb, callback_listener.as_ptr() as *const c_void, &mut done as *mut u32 as *mut c_void);
            assert!((c.roundtrip)(d) >= 0);
            assert_eq!(done, 1, "the frame callback was done once");
            (c.destroy)(cb);
            // destroy: the server deletes the surface's id, which one of the
            // next two objects takes (the client reuses a deleted id last in
            // first out, and the roundtrip's own callback is deleted after
            // it; an id the server never deleted is never reused).
            let id1 = (c.id)(s1);
            (c.marshal)(s1, 0, [WlArgument { u: 0 }].as_mut_ptr());
            (c.destroy)(s1);
            assert!((c.roundtrip)(d) >= 0);
            let s2 = (c.make)(comp, 0, [WlArgument { n: 0 }].as_mut_ptr(), c.surface, 4);
            let s3 = (c.make)(comp, 0, [WlArgument { n: 0 }].as_mut_ptr(), c.surface, 4);
            let next = [(c.id)(s2), (c.id)(s3)];
            assert!(next.contains(&id1), "the destroyed surface's id {id1} was deleted and taken again: the next ids are {next:?}");
            // wl_shm.create_pool's descriptor: closed by the server.
            let round = pool_round(&c, d, shm);
            (c.disconnect)(d);
            d1.remove_socket();
            let _ = std::fs::remove_dir(&dir);
            assert_eq!(round, Ok(()));
        }
    }

    /// The server closes each `wl_shm.create_pool` descriptor before the
    /// roundtrip after it is answered, also while another thread of this
    /// process starts processes (as the other tests' threads do): 20000
    /// pools beside a loop of `/bin/true`. Where libwayland is not
    /// installed it says so and passes.
    #[test]
    fn the_pools_descriptor_is_closed_beside_process_starts() {
        use std::sync::atomic::{AtomicBool, Ordering};
        const ROUNDS: usize = 20000;
        let c = match (load(), client()) {
            (Ok(_), Ok(c)) => c,
            (Err(e), _) | (_, Err(e)) => {
                println!("libwayland does not load here ({e}); not run");
                return;
            }
        };
        let stop = std::sync::Arc::new(AtomicBool::new(false));
        let st = stop.clone();
        let starter = std::thread::spawn(move || {
            let mut started = 0u64;
            while !st.load(Ordering::SeqCst) {
                if std::process::Command::new("/bin/true").status().is_ok() {
                    started += 1;
                }
            }
            started
        });
        let dir = std::env::temp_dir().join(format!("jnv-wl-pool-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a temp dir");
        let d1 = HeadlessDisplay::start(&dir, 1).expect("display 1");
        let path = super::super::glib::cstr(&d1.path.to_string_lossy());
        let registry_listener: [*const c_void; 2] = [on_global as *const c_void, on_global_remove as *const c_void];
        let mut failed: Vec<String> = Vec::new();
        // SAFETY: as in the dispatcher's test: this thread's own connection,
        // one entry per argument, the listener and its data outlive it.
        unsafe {
            let d = (c.connect)(path.as_ptr());
            assert!(!d.is_null(), "no connection to {}", d1.path.display());
            let mut globals: Globals = Vec::new();
            let registry = (c.make)(d, 1, [WlArgument { n: 0 }].as_mut_ptr(), c.registry, 1);
            (c.listen)(registry, registry_listener.as_ptr() as *const c_void, &mut globals as *mut Globals as *mut c_void);
            assert!((c.roundtrip)(d) >= 0);
            let (name, _, v) = globals.iter().find(|g| g.1 == "wl_shm").cloned().expect("the wl_shm global");
            let s = super::super::glib::cstr("wl_shm");
            let mut a = [WlArgument { u: name }, WlArgument { s: s.as_ptr() }, WlArgument { u: v }, WlArgument { n: 0 }];
            let shm = (c.make)(registry, 0, a.as_mut_ptr(), c.shm, v);
            for i in 0..ROUNDS {
                if let Err(e) = pool_round(&c, d, shm) {
                    failed.push(format!("round {i}: {e}"));
                }
            }
            (c.disconnect)(d);
        }
        stop.store(true, Ordering::SeqCst);
        let started = starter.join().expect("the thread that starts processes");
        d1.remove_socket();
        let _ = std::fs::remove_dir(&dir);
        println!("{ROUNDS} pools beside {started} process starts: {} kept their descriptor", failed.len());
        assert!(started >= 1, "no process was started beside the rounds");
        assert!(failed.is_empty(), "{} of {ROUNDS} pools: {:?}", failed.len(), &failed[..failed.len().min(5)]);
    }

    /// A temp dir that would make a socket path past `sun_path` is refused
    /// with why; one that fits gives `<dir>/wl-<pid>-<n>`.
    #[test]
    fn a_socket_path_must_fit() {
        let p = socket_path(Path::new("/tmp/jupynvim-web-1-abcdef"), 2).expect("a short path");
        assert_eq!(p, PathBuf::from(format!("/tmp/jupynvim-web-1-abcdef/wl-{}-2", std::process::id())));
        let long = format!("/tmp/{}", "d".repeat(100));
        let e = socket_path(Path::new(&long), 1).expect_err("a path past sun_path");
        assert!(e.contains("too long for a display's socket"), "{e}");
    }
}
