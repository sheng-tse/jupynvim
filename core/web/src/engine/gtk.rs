//! The WebKitGTK engine (Linux desktops): two web contexts, for the views
//! with and without the network (`glib::WebKit::no_route`), each with its
//! store in the helper's temp dir (`glib::store_dir`), and per view a
//! `GtkOffscreenWindow` holding a `WebKitWebView`. The page script (with
//! the input acknowledgements on) goes into every frame at document start.
//!
//! A view's device scale comes in two ways (decision 38). A whole scale
//! `n` of 2 or more is real: canvas widgets size their backing store by the
//! ratio the page sees, `resolution` media queries match it. GTK 3 takes a
//! window's scale from its display, and an offscreen window takes its
//! embedder's, so the view's offscreen window is embedded in a hidden 1 x 1
//! toplevel window on a display connection of window scale `n` (one per
//! `n`, kept for the engine's life). With a `DISPLAY` of this host (X11, or
//! a Wayland session's XWayland) GDK's X11 backend draws, and that
//! connection is another one to the X display, opened with window scale
//! `n`. On a Wayland session without XWayland (`DISPLAY` unset,
//! `WAYLAND_DISPLAY` set), and where `DISPLAY` names an X display that is
//! not on this host (ssh's X forwarding: `localhost:10.0`; see
//! `super::gtk_session`), GDK's Wayland backend draws on headless Wayland
//! displays of the helper's own (`wl_headless`), never on the session's
//! compositor or the forwarded display, where every repaint of a view would
//! cross the connection (there is no shared memory with that X server):
//! `DISPLAY` is then taken out of the helper's environment before GTK
//! starts, so neither GDK nor a web process connects to it. Display 1 is
//! the default (`WAYLAND_DISPLAY` is set to it before GTK starts, so the
//! web processes connect to it too), and the connection for `n` is to
//! display `n`, whose one output has scale `n`, which GDK 3 gives a Wayland
//! window. Any other scale
//! `s` stays on the default display (`GDK_SCALE=1`, `n = 1`) with page zoom
//! `z = s / n`: a device scale above `s` could not give every width its
//! exact frame and viewport. The widget is `ceil(css x s / n)` logical
//! pixels: WebKit's snapshot covers the frame and the viewport truncates to
//! the CSS size, at every width. Where the page is zoomed it still sees the
//! ratio `s`: the page script overrides `devicePixelRatio` (2.50.x reports
//! 1 there); `resolution` media queries stay at 1. A scale change of a live
//! view swaps the embedder and tells the window and the view their scale
//! changed; the page script is told too (`_scales`), and later documents
//! get a script of the new scale.
//!
//! Snapshots are WebKit's own (`webkit_web_view_get_snapshot` of the
//! visible region with a transparent background: the page as it is, laid
//! out and painted for the call, in device pixels), cropped to the rect as
//! premultiplied BGRA. WebKit's call takes a region kind and no rect, so a
//! snapshot repaints the whole visible region whatever the rect: a capture
//! of a small clip costs what a frame of the view costs. The view's own
//! picture (what its widget draws, what GTK keeps of the offscreen window)
//! is never a frame, live or captured, because it is not the page's
//! picture: composited, WebKitGTK 2.54 cuts a blurred layer at the viewport
//! and blurs it at half its radius at device scale 2, and with compositing
//! off the view holds nothing of the page's first paint.
//!
//! Input goes through the family queue of
//! `linux_input` as GDK events delivered to the view, at CSS positions
//! times `z`. A wheel comes from a touchpad-like pointer of the engine's
//! own, whose smooth deltas WebKit takes as precise pixels (a line of 40):
//! a mouse wheel's step grows with the view's size instead. Where the page
//! is zoomed WebKit's DOM deltas are `z` times the CSS ones, a constant the
//! page script undoes (decision 39). Runs on the GLib loop of `glib`.
//!
//! The view refuses what a hidden page must not do: navigating its main
//! frame away, opening windows, downloads, permissions, and every dialog,
//! menu, chooser or tooltip GTK would show on the user's screen.

use std::collections::HashMap;
use std::ffi::{c_int, c_void, CString};
use std::ptr::null_mut;
use std::rc::Rc;
use std::time::{Duration, Instant};

use super::glib::{self, connect, connect_plain, cstr, take_error, Gboolean, ViewCore, GError};
use super::gtk_sys::*;
use super::linux_input::{key_char, named_keysym, Ack, Family};
use super::wl_headless::HeadlessDisplay;
use super::{Engine, EngineEvent, HostTx, InputEvent, InputKind, LoopKind, PixelFormat, Pixels, Snapshot, ViewId, ViewSpec};
use super::{MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT};
use crate::log::Level;

/// The transport prelude: the page's handler, taken before any of the
/// document's scripts can replace `window.webkit`.
const TRANSPORT: &str = "(function (h) { return function (m) { h.postMessage(m); }; })(window.webkit.messageHandlers.jupynvim)";

/// How many times GTK tries to open the X display, and the wait between.
const DISPLAY_TRIES: u32 = 6;
const DISPLAY_RETRY: Duration = Duration::from_millis(40);

/// The processes of WebKitGTK (`comm` keeps 15 bytes).
pub const PROCESS_NAMES: &[&str] = &["WebKitWebProces", NETWORK_NAME, "WebKitGPUProces"];
const NETWORK_NAME: &str = "WebKitNetworkPr";

struct View {
    core: Rc<ViewCore>,
    win: *mut c_void,
    web: *mut c_void,
    /// Its user content manager (the view holds a reference).
    ucm: *mut c_void,
    spec: ViewSpec,
    /// The whole device scale it is drawn at (`device_scale`, or the one
    /// before when a scale change found no display connection).
    n: u32,
}

impl View {
    /// The page zoom: the rest of the scale after the device scale.
    fn zoom(&self) -> f64 {
        self.spec.scale / self.n as f64
    }
}

/// The GDK backend the engine draws through.
enum Backend {
    /// X11 (an X server of this host, or a Wayland session's XWayland).
    X11,
    /// The helper's own headless displays, by device scale (1 is the
    /// default display): a Wayland session without XWayland, or an X
    /// display that is not on this host.
    Wayland(HashMap<u32, HeadlessDisplay>),
}

pub struct GtkEngine {
    g: &'static Gtk,
    backend: Backend,
    ctx: *mut c_void,
    /// The context of the views without the network.
    no_network: *mut c_void,
    filter: *mut c_void,
    /// The shared part of the page script (a view's starts with its
    /// `page_script`).
    script: String,
    views: HashMap<ViewId, View>,
    tx: HostTx,
    version: String,
    keymap: *mut c_void,
    pointer: *mut c_void,
    keyboard: *mut c_void,
    /// The pointer wheels come from: a touchpad, so WebKit takes their
    /// deltas as precise pixels.
    precise: *mut c_void,
    clock: Instant,
    /// The default display.
    display: *mut c_void,
    /// Per whole device scale of 2 or more: the display connection of that
    /// window scale (to the X display, or to the headless Wayland display
    /// of that scale) and the hidden toplevel window on it that embeds the
    /// views of that scale.
    scaled: HashMap<u32, (*mut c_void, *mut c_void)>,
}

/// The device pixels of a CSS length at a scale (at least one).
#[cfg(test)]
fn px(css: f64, scale: f64) -> c_int {
    ((css * scale).round() as c_int).max(1)
}

/// The whole device scale a view of scale `s` is drawn at (decision 38):
/// `s` when it is whole (within a rounding error), else 1, where only page
/// zoom scales it.
pub fn device_scale(s: f64) -> u32 {
    let n = s.round();
    if (s - n).abs() < 1e-9 && n >= 1.0 {
        n as u32
    } else {
        1
    }
}

/// The logical pixels of a CSS length at scale `s` drawn at device scale
/// `n` (at least one): rounded up, so the snapshot covers `round(css x s)`
/// device pixels while the CSS viewport, which truncates, is the length;
/// one more where WebKit's viewport ([`zoomed`]) would fall a hair short of
/// it (a 100 CSS px view at 1.2 is 120 pixels, which WebKit lays out at 99:
/// 120 over 1.2 is 99.99999 in f32, measured on WebKitGTK 2.50 and 2.54).
fn logical(css: f64, s: f64, n: u32) -> c_int {
    let (l, z) = (((css * s / n as f64 - 1e-9).ceil() as c_int).max(1), s / n as f64);
    // (Below a zoom of 1 a pixel is more than a CSS pixel: one more could
    // land past the length, and some lengths have no exact widget at all.)
    if zoomed(l, z) < css.floor() && zoomed(l + 1, z) == css.floor() {
        l + 1
    } else {
        l
    }
}

/// The CSS viewport side WebKit lays a widget side of `l` logical pixels
/// out at under page zoom `z`: `l / z` in f32 (WebKit keeps the zoom as a
/// float), truncated.
fn zoomed(l: c_int, z: f64) -> f64 {
    ((l as f32) / (z as f32)).floor() as f64
}

/// The viewport (CSS px) WebKit lays a view of `spec` drawn at device
/// scale `n` out at: its widget's logical pixels over the page zoom
/// `scale / n`, truncated. From 1 up that is the CSS size; below 1 a
/// logical pixel is more than a CSS pixel and the viewport is the next size
/// the widget can have (93 by 1 at 0.5 is 94 by 2).
fn viewport_at(spec: &ViewSpec, n: u32) -> (f64, f64) {
    let (s, z) = (spec.scale, spec.scale / n as f64);
    (zoomed(logical(spec.css_width, s, n), z), zoomed(logical(spec.css_height, s, n), z))
}

/// What the page script gets of a view of scale `s` at device scale `n`:
/// `[wheel, ratio]` (`_scales`). Where the page is zoomed by `z`, WebKit's
/// DOM deltas are `z` times the CSS ones and the page sees the ratio `s`
/// only through the override.
fn page_scales(s: f64, n: u32) -> (f64, f64) {
    let z = s / n as f64;
    if (z - 1.0).abs() < 1e-9 {
        (1.0, 0.0)
    } else {
        (1.0 / z, s)
    }
}

/// Open the X display (`try_open`: GTK's `gtk_init_check`). An X server
/// resets when its last client leaves (an Xvfb with no other client, once
/// the probe child left), and a connection made meanwhile fails: it is
/// tried [`DISPLAY_TRIES`] times, [`DISPLAY_RETRY`] apart (`sleep`).
fn open_display(try_open: &mut dyn FnMut() -> bool, sleep: &mut dyn FnMut(Duration)) -> Result<(), String> {
    for i in 1..=DISPLAY_TRIES {
        if try_open() {
            return Ok(());
        }
        if i < DISPLAY_TRIES {
            sleep(DISPLAY_RETRY);
        }
    }
    Err("GTK could not open the X display (DISPLAY names none that answers)".into())
}

/// The page script of a view of scale `s` at device scale `n`.
fn page_script(shared: &str, s: f64, n: u32) -> CString {
    let (wheel, ratio) = page_scales(s, n);
    cstr(&format!("window.__jnvScales = [{wheel}, {ratio}];\n{shared}"))
}

/// The type name of a GObject (`G_OBJECT_TYPE_NAME`); "none" for none.
unsafe fn type_name(g: &Gtk, object: *mut c_void) -> String {
    if object.is_null() {
        return "none".into();
    }
    // An instance starts with its class, and a class with its type.
    let class = *(object as *const *const glib::GType);
    glib::text((g.gtk.g_type_name)(*class)).unwrap_or_else(|| "unnamed".into())
}

unsafe extern "C" fn no_tooltip(w: *mut c_void, _x: c_int, _y: c_int, _k: Gboolean, _t: *mut c_void, data: *mut c_void) -> Gboolean {
    // Stopped before WebKit's own handler can ask GTK to show one.
    let g = &*(data as *const glib::Glib);
    (g.g_signal_stop_emission_by_name)(w, c"query-tooltip".as_ptr());
    0
}

impl GtkEngine {
    /// Start WebKitGTK on the main thread (`gtk_init_check` first), on
    /// GDK's X11 backend with an X display of this host, or on its Wayland
    /// backend with display 1 of the helper's own on a Wayland session
    /// without XWayland or where the X display is not on this host
    /// (`super::gtk_session`).
    pub fn new(tx: HostTx) -> Result<GtkEngine, String> {
        let g = load()?;
        let tmp = super::tmpdir().ok_or("the helper has no temp dir for WebKit's rule store")?;
        let t = Instant::now();
        // Device pixels are the view's own business: GDK must not scale
        // the default display (a view's scale comes from its embedder's).
        std::env::set_var("GDK_SCALE", "1");
        std::env::set_var("GDK_DPI_SCALE", "1");
        // The backend is the one chosen here: GDK_BACKEND (a session's
        // own choice for its applications) would override it, and could
        // take GDK to the session's compositor.
        std::env::remove_var("GDK_BACKEND");
        // libwayland-client takes an inherited socket (WAYLAND_SOCKET, a
        // file descriptor number) before any display name: GDK, and every
        // web process, would go where that socket leads instead of the
        // helper's own display, or nowhere when the number is not open here.
        std::env::remove_var("WAYLAND_SOCKET");
        let backend = if let super::GtkSession::OwnWayland { forwarded } = super::gtk_session_here() {
            if g.wayland.is_none() {
                return Err(match forwarded {
                    None => "this GTK has no Wayland backend, which WebKitGTK needs on a Wayland session without XWayland".into(),
                    Some(d) => format!("{}, and this GTK has no Wayland backend to draw on displays of the helper's own instead", super::forwarded_note(&d)),
                });
            }
            if let Some(d) = &forwarded {
                // Nothing of the engine may draw on, or connect to, an X
                // display that is not on this host: GDK is held to its
                // Wayland backend below, and the web processes (which take
                // this environment) must not see it either.
                std::env::remove_var("DISPLAY");
                log!(Level::Info, "{}: WebKitGTK draws on headless Wayland displays of the helper's own", super::forwarded_note(d));
            }
            let one = HeadlessDisplay::start(tmp, 1)?;
            // GDK, and every web process after it, connects to display 1.
            std::env::set_var("WAYLAND_DISPLAY", &one.path);
            super::wl_headless::ensure_runtime_dir(tmp);
            // SAFETY: GDK's backend choice and GTK's start on the main
            // thread, before anything of GDK ran, with no arguments.
            unsafe { (g.gdk.gdk_set_allowed_backends)(c"wayland".as_ptr()) };
            // SAFETY: as above.
            if unsafe { (g.gtk.gtk_init_check)(null_mut(), null_mut()) } == 0 {
                one.remove_socket();
                return Err(format!("GTK could not open the helper's own Wayland display {}", one.path.display()));
            }
            Backend::Wayland(HashMap::from([(1, one)]))
        } else {
            // SAFETY: GDK's backend choice and GTK's start on the main
            // thread, before anything of GDK ran, with no arguments.
            unsafe { (g.gdk.gdk_set_allowed_backends)(c"x11".as_ptr()) };
            // SAFETY: GTK's start on the main thread, with no arguments
            // (and again after a failed try, which leaves GTK unstarted).
            open_display(&mut || unsafe { (g.gtk.gtk_init_check)(null_mut(), null_mut()) } != 0, &mut std::thread::sleep)?;
            Backend::X11
        };
        let filters = tmp.join("filters");
        std::fs::create_dir_all(&filters).map_err(|e| format!("cannot make WebKit's rule store {}: {e}", filters.display()))?;
        let filter = g.wk.compile_filter(&filters)?;
        // WebKitGTK 4.x leaves its sandbox to the application: on, unless
        // web.sandbox = false (before any page process starts).
        let sandbox = glib::sandbox_wanted();
        let (major, minor) = glib::STORE_ON_DISK;
        let on_disk = g.wk.at_least(major, minor);
        let context = |store: &str| -> Result<*mut c_void, String> {
            let ctx = if on_disk {
                let dir = glib::store_dir(tmp, store)?;
                // SAFETY: a plain call on the main thread after gtk_init_check.
                unsafe { glib::web_context_in(g.wk.g, (g.wkg.webkit_website_data_manager_get_type)(), g.wkg.webkit_web_context_new_with_website_data_manager, &dir) }
            } else {
                // SAFETY: as above.
                unsafe { (g.wkg.webkit_web_context_new_ephemeral)() }
            };
            if ctx.is_null() {
                return Err("WebKitGTK made no web context".into());
            }
            // SAFETY: a fresh context, no page process yet; the download
            // handler's data is the 'static API.
            unsafe {
                (g.wkg.webkit_web_context_set_sandbox_enabled)(ctx, sandbox as Gboolean);
                // The web processes connect to display 1 (WAYLAND_DISPLAY),
                // which the sandbox, a /tmp of its own, would hide from them.
                if let (Backend::Wayland(d), true) = (&backend, sandbox) {
                    let Some(add) = g.add_path_to_sandbox else {
                        return Err("this WebKitGTK cannot give its sandbox the helper's own Wayland display (it needs 2.26 or later)".into());
                    };
                    add(ctx, cstr(&d[&1].path.to_string_lossy()).as_ptr(), 0);
                }
                connect_plain(g.wk.g, ctx, (g.wk.g.g_type_from_name)(c"WebKitWebContext".as_ptr()), "download-started", glib::on_download as *const c_void, &g.wk as *const glib::WebKit as *mut c_void);
            }
            Ok(ctx)
        };
        let ctx = context(glib::STORE)?;
        let no_network = context(glib::STORE_NO_NETWORK)?;
        // SAFETY: a fresh context, no view yet; the setter copies the settings.
        unsafe {
            let manager = (g.wkg.webkit_web_context_get_website_data_manager)(no_network);
            g.wk.no_route(|mode, settings| (g.wkg.webkit_website_data_manager_set_network_proxy_settings)(manager, mode, settings));
        }
        // SAFETY: a plain call on the main thread after gtk_init_check.
        let display = unsafe { (g.gdk.gdk_display_get_default)() };
        if display.is_null() {
            return Err("WebKitGTK has no display".into());
        }
        // SAFETY: as above.
        let (keymap, seat) = unsafe { ((g.gdk.gdk_keymap_get_for_display)(display), (g.gdk.gdk_display_get_default_seat)(display)) };
        // SAFETY: plain queries.
        let (pointer, keyboard) = if seat.is_null() { (null_mut(), null_mut()) } else { unsafe { ((g.gdk.gdk_seat_get_pointer)(seat), (g.gdk.gdk_seat_get_keyboard)(seat)) } };
        // A device of the engine's own, used only as the source of its
        // wheel events: WebKitGTK takes the smooth deltas of any source
        // but a mouse as precise (a delta of 1 is 40 pixels); a mouse's
        // step is the view's height to the power 2/3 instead. Never
        // registered with GDK; kept for the engine's life. (A Wayland seat
        // lists only its mouse until a real axis event makes GDK's own
        // touchpad device, so the engine makes one as GDK makes it.)
        // SAFETY: a new GObject of the backend's device type, every
        // construct property given with its C type.
        let precise = unsafe {
            match (&backend, g.wayland.as_ref()) {
                (Backend::Wayland(_), Some(gw)) => (g.wk.g.g_object_new)(
                    (gw.gdk_wayland_device_get_type)(),
                    c"name".as_ptr(),
                    c"jupynvim precise pointer".as_ptr(),
                    c"type".as_ptr(),
                    GDK_DEVICE_TYPE_SLAVE,
                    c"input-source".as_ptr(),
                    GDK_SOURCE_TOUCHPAD,
                    c"input-mode".as_ptr(),
                    GDK_MODE_SCREEN,
                    c"has-cursor".as_ptr(),
                    0 as Gboolean,
                    c"display".as_ptr(),
                    display,
                    c"seat".as_ptr(),
                    seat,
                    std::ptr::null::<std::ffi::c_char>(),
                ),
                _ => (g.wk.g.g_object_new)(
                    (g.gdk.gdk_x11_device_core_get_type)(),
                    c"name".as_ptr(),
                    c"jupynvim precise pointer".as_ptr(),
                    c"type".as_ptr(),
                    GDK_DEVICE_TYPE_SLAVE,
                    c"input-source".as_ptr(),
                    GDK_SOURCE_TOUCHPAD,
                    c"input-mode".as_ptr(),
                    GDK_MODE_SCREEN,
                    c"has-cursor".as_ptr(),
                    0 as Gboolean,
                    c"display".as_ptr(),
                    display,
                    std::ptr::null::<std::ffi::c_char>(),
                ),
            }
        };
        if precise.is_null() {
            return Err("GDK made no pointer device for the engine's wheel input".into());
        }
        let script = super::page_script_ack(TRANSPORT, 1);
        super::set_wake(glib::post_turn);
        // SAFETY: plain queries.
        let gtkv = unsafe { format!("{}.{}", (g.gtk.gtk_get_major_version)(), (g.gtk.gtk_get_minor_version)()) };
        let version = format!("WebKitGTK {} ({})", g.wk.version(), g.api);
        let on = match &backend {
            Backend::X11 => "GDK's X11 backend".to_string(),
            Backend::Wayland(d) => format!("GDK's Wayland backend on the helper's own headless display {}", d[&1].path.display()),
        };
        log!(Level::Info, "{version} on GTK {gtkv}, {on}, set up in {:.1} ms, sandbox {sandbox}", t.elapsed().as_secs_f64() * 1000.0);
        Ok(GtkEngine {
            g,
            backend,
            ctx,
            no_network,
            filter,
            script,
            views: HashMap::new(),
            tx,
            version,
            keymap,
            pointer,
            keyboard,
            precise,
            clock: Instant::now(),
            display,
            scaled: HashMap::new(),
        })
    }

    /// The hidden toplevel window that embeds the views of whole device
    /// scale `n` (2 or more), on first use: on X11 another connection to the
    /// X display, opened with window scale `n`; on Wayland a connection to
    /// the helper's own headless display `n`, whose output has scale `n`
    /// (GDK gives a window the scale of its output). Then a 1 x 1 window
    /// under its root, never shown. Both are kept for the engine's life
    /// (`gdk_offscreen_window_get_scale_factor` returns the embedder's
    /// scale).
    fn embedder(&mut self, n: u32) -> Result<*mut c_void, String> {
        if let Some(&(_, e)) = self.scaled.get(&n) {
            return Ok(e);
        }
        let gd = &self.g.gdk;
        // SAFETY: GDK calls on the main thread; the display name is GDK's
        // own string (or the socket path's), read during the call.
        let d = unsafe {
            match &mut self.backend {
                Backend::X11 => {
                    let cannot = || format!("cannot open another connection to the X display for scale {n}");
                    let name = (gd.gdk_display_get_name)(self.display);
                    if name.is_null() {
                        return Err(cannot());
                    }
                    let d = (gd.gdk_display_open)(name);
                    if d.is_null() {
                        return Err(cannot());
                    }
                    (gd.gdk_x11_display_set_window_scale)(d, n as c_int);
                    log!(Level::Debug, "an X display connection with window scale {n} for the views of that scale");
                    d
                }
                Backend::Wayland(displays) => {
                    let tmp = super::tmpdir().ok_or("the helper has no temp dir for its Wayland displays")?;
                    let hd = HeadlessDisplay::start(tmp, n)?;
                    let path = cstr(&hd.path.to_string_lossy());
                    let d = (gd.gdk_display_open)(path.as_ptr());
                    if d.is_null() {
                        hd.remove_socket();
                        return Err(format!("GDK could not open the helper's own Wayland display for scale {n}"));
                    }
                    let monitor = (gd.gdk_display_get_monitor)(d, 0);
                    let ms = if monitor.is_null() { 0 } else { (gd.gdk_monitor_get_scale_factor)(monitor) };
                    log!(Level::Debug, "the helper's own Wayland display {} for the views of scale {n} (monitor scale {ms})", hd.path.display());
                    displays.insert(n, hd);
                    d
                }
            }
        };
        // SAFETY: as above; the attributes live for the call and name only
        // the fields GDK_WA_VISUAL says plus the required ones.
        unsafe {
            let screen = (gd.gdk_display_get_default_screen)(d);
            let mut at: GdkWindowAttr = std::mem::zeroed();
            at.width = 1;
            at.height = 1;
            at.wclass = GDK_INPUT_OUTPUT;
            at.window_type = GDK_WINDOW_TOPLEVEL;
            at.visual = (gd.gdk_screen_get_system_visual)(screen);
            let e = (gd.gdk_window_new)((gd.gdk_screen_get_root_window)(screen), &mut at, GDK_WA_VISUAL);
            if e.is_null() {
                return Err(format!("GDK made no window on the display connection for scale {n}"));
            }
            self.scaled.insert(n, (d, e));
            Ok(e)
        }
    }

    fn time(&self) -> u32 {
        self.clock.elapsed().as_millis() as u32
    }

    /// The device scale `view` is drawn at (`View::n`); a view the engine
    /// has not, the one of `spec`'s scale.
    fn drawn_at(&self, view: ViewId, spec: &ViewSpec) -> u32 {
        self.views.get(&view).map_or_else(|| device_scale(spec.scale), |v| v.n)
    }

    /// Size the view's widget and window to its CSS size at its scale, in
    /// logical pixels of its device scale, and allocate them now: GTK would
    /// allocate them in its next frame, and WebKit sends the page process
    /// the new size only then, after a load sent meanwhile, so the next
    /// document would run its scripts at the old viewport (a chart drawn at
    /// its load would keep the old width). Allocated here, the size reaches
    /// the page process before anything the engine sends after it. (A
    /// window not shown yet is allocated when it is shown.)
    fn size(&self, v: &View) {
        let (w, h) = (logical(v.spec.css_width, v.spec.scale, v.n), logical(v.spec.css_height, v.spec.scale, v.n));
        // SAFETY: live widgets of this view.
        unsafe {
            (self.g.gtk.gtk_widget_set_size_request)(v.web, w, h);
            (self.g.gtk.gtk_window_resize)(v.win, w, h);
            (self.g.gtk.gtk_container_check_resize)(v.win);
        }
    }

    /// A live view gets (`on`) or loses the focus, in order with its input
    /// (a family of its own, acknowledged by the page's window `focus` or
    /// `blur`): what a browser window's view gets when the window gains or
    /// loses the keyboard focus.
    fn focus_change(&self, v: &View, on: bool) {
        let (g, web, keyboard) = (self.g, v.web, self.keyboard);
        let core = v.core.clone();
        let c2 = core.clone();
        // SAFETY: the view's own widget while it is not `dead`.
        let f = move || {
            if !c2.dead.get() {
                unsafe { send_focus(g, web, keyboard, on) }
            }
        };
        core.input(Box::new(f), Family::Focus, Some(if on { Ack::Focus } else { Ack::Blur }));
    }

    /// The GDK modifier state of a protocol mask (and the pressed buttons).
    fn state(mods: u8, buttons: u8) -> u32 {
        let mut s = 0;
        if mods & MOD_SHIFT != 0 {
            s |= GDK_SHIFT_MASK;
        }
        if mods & MOD_CTRL != 0 {
            s |= GDK_CONTROL_MASK;
        }
        if mods & MOD_ALT != 0 {
            s |= GDK_MOD1_MASK;
        }
        if mods & MOD_META != 0 {
            s |= GDK_META_MASK;
        }
        // DOM buttons: 1 left, 2 right, 4 middle; X: 1 left, 2 middle, 3 right.
        if buttons & 1 != 0 {
            s |= GDK_BUTTON1_MASK;
        }
        if buttons & 4 != 0 {
            s |= GDK_BUTTON2_MASK;
        }
        if buttons & 2 != 0 {
            s |= GDK_BUTTON3_MASK;
        }
        s
    }

    /// X button numbers: protocol 0 left, 1 middle, 2 right.
    fn button(b: u8) -> u32 {
        match b {
            1 => 2,
            2 => 3,
            _ => 1,
        }
    }

    /// The keyval and hardware keycode of a key, and whether it is the
    /// shifted level of its key.
    fn keyval(&self, key: &str) -> (u32, u16, bool) {
        let kv = match (named_keysym(key), key_char(key)) {
            (Some(k), _) => k,
            (None, Some('\n')) | (None, Some('\r')) => 0xff0d,
            (None, Some('\t')) => 0xff09,
            // SAFETY: a plain conversion.
            (None, Some(c)) => unsafe { (self.g.gdk.gdk_unicode_to_keyval)(c as u32) },
            (None, None) => 0,
        };
        let (code, level) = self.hardware(kv);
        (kv, code, level == 1)
    }

    fn hardware(&self, kv: u32) -> (u16, i32) {
        if self.keymap.is_null() || kv == 0 {
            return (0, 0);
        }
        let mut keys: *mut GdkKeymapKey = null_mut();
        let mut n: c_int = 0;
        // SAFETY: GDK fills a list we free with g_free.
        unsafe {
            if (self.g.gdk.gdk_keymap_get_entries_for_keyval)(self.keymap, kv, &mut keys, &mut n) == 0 || keys.is_null() || n <= 0 {
                return (0, 0);
            }
            let k = &*keys;
            let r = (k.keycode as u16, k.level);
            (self.g.wk.g.g_free)(keys as *mut c_void);
            r
        }
    }
}

/// The view's keyboard focus given (`on`) or taken: the focus widget of
/// its window and a focus-change event of its own, as a browser window's
/// view gets them. (A focus change sent to the offscreen window itself
/// makes GDK ask the X server about a window it has not, a fatal X error.)
///
/// # Safety
/// `web` is a live WebKitWebView of `g`; `keyboard` a GDK device or null.
unsafe fn send_focus(g: &'static Gtk, web: *mut c_void, keyboard: *mut c_void, on: bool) {
    let gt = &g.gtk;
    // SAFETY: a focus-change event for the view's own GdkWindow, freed after
    // it was delivered (gdk_event_free drops the window's reference taken
    // here).
    unsafe {
        if on {
            (gt.gtk_widget_grab_focus)(web);
        }
        let gw = (gt.gtk_widget_get_window)(web);
        if gw.is_null() {
            return;
        }
        let ev = (g.gdk.gdk_event_new)(GDK_FOCUS_CHANGE);
        let f = &mut *(ev as *mut GdkEventFocus);
        f.window = (g.wk.g.g_object_ref)(gw);
        f.send_event = 1;
        f.in_ = on as i16;
        if !keyboard.is_null() {
            (g.gdk.gdk_event_set_device)(ev, keyboard);
        }
        (gt.gtk_widget_send_focus_change)(web, ev);
        (g.gdk.gdk_event_free)(ev);
    }
}

/// A GDK event for the view, ready to deliver: what an input closure
/// holds.
struct Ev {
    g: &'static Gtk,
    web: *mut c_void,
    ev: *mut c_void,
}

impl Ev {
    /// Deliver it (unless the view went) and free it.
    fn send(self, core: &ViewCore) {
        // SAFETY: the event is ours; the view is live while not `dead`.
        unsafe {
            if !core.dead.get() {
                (self.g.gtk.gtk_widget_event)(self.web, self.ev);
            }
            (self.g.gdk.gdk_event_free)(self.ev);
        }
    }
}

impl GtkEngine {
    fn new_event(&self, v: &View, kind: c_int, device: *mut c_void) -> *mut c_void {
        // SAFETY: a new event whose window holds a reference of its own
        // (gdk_event_free drops it).
        unsafe {
            let ev = (self.g.gdk.gdk_event_new)(kind);
            let w = (self.g.gtk.gtk_widget_get_window)(v.web);
            if !w.is_null() {
                // The window is the second field of every GdkEvent kind.
                (*(ev as *mut GdkEventFocus)).window = (self.g.wk.g.g_object_ref)(w);
            }
            (*(ev as *mut GdkEventFocus)).send_event = 1;
            if !device.is_null() {
                (self.g.gdk.gdk_event_set_device)(ev, device);
            }
            ev
        }
    }

    fn queue(&self, v: &View, ev: *mut c_void, family: Family, ack: Option<Ack>) {
        let e = Ev { g: self.g, web: v.web, ev };
        let core = v.core.clone();
        let c2 = core.clone();
        core.input(Box::new(move || e.send(&c2)), family, ack);
    }

    fn mouse(&self, v: &View, ev: &InputEvent, press: Option<bool>) {
        let (x, y) = (ev.x * v.zoom(), ev.y * v.zoom());
        match press {
            Some(down) => {
                let e = self.new_event(v, if down { GDK_BUTTON_PRESS } else { GDK_BUTTON_RELEASE }, self.pointer);
                // SAFETY: a button event of GDK's own allocation.
                unsafe {
                    let b = &mut *(e as *mut GdkEventButton);
                    b.time = self.time();
                    b.x = x;
                    b.y = y;
                    b.x_root = x;
                    b.y_root = y;
                    b.button = Self::button(ev.button);
                    // The state is the one before this event, as X has it.
                    let held = if down { ev.buttons & !dom_bit(ev.button) } else { ev.buttons | dom_bit(ev.button) };
                    b.state = Self::state(ev.mods, held);
                }
                self.queue(v, e, Family::Mouse, Some(if down { Ack::MouseDown } else { Ack::MouseUp }));
            }
            None => {
                let e = self.new_event(v, GDK_MOTION_NOTIFY, self.pointer);
                // SAFETY: a motion event of GDK's own allocation.
                unsafe {
                    let m = &mut *(e as *mut GdkEventMotion);
                    m.time = self.time();
                    m.x = x;
                    m.y = y;
                    m.x_root = x;
                    m.y_root = y;
                    m.state = Self::state(ev.mods, ev.buttons);
                }
                self.queue(v, e, Family::Mouse, None);
            }
        }
    }

    fn key(&self, v: &View, down: bool, kv: u32, code: u16, state: u32) {
        let e = self.new_event(v, if down { GDK_KEY_PRESS } else { GDK_KEY_RELEASE }, self.keyboard);
        // SAFETY: a key event of GDK's own allocation.
        unsafe {
            let k = &mut *(e as *mut GdkEventKey);
            k.time = self.time();
            k.state = state;
            k.keyval = kv;
            k.hardware_keycode = code;
        }
        self.queue(v, e, Family::Key, Some(if down { Ack::KeyDown } else { Ack::KeyUp }));
    }
}

/// The DOM `buttons` bit of a protocol button (0 left, 1 middle, 2 right).
fn dom_bit(b: u8) -> u8 {
    match b {
        1 => 4,
        2 => 2,
        _ => 1,
    }
}

/// What a snapshot is for (named in its log line).
#[derive(Clone, Copy)]
enum Kind {
    /// A live view's change frame.
    Live,
    /// A request's frame of a live view (its open, a capture, a resize).
    Capture,
    /// A static render's one frame.
    Render,
}

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Kind::Live => "live",
            Kind::Capture => "capture",
            Kind::Render => "render",
        }
    }
}

struct Shot {
    core: Rc<ViewCore>,
    g: &'static Gtk,
    token: u64,
    rect: [f64; 4],
    scale: f64,
    kind: Kind,
    /// When it was asked for.
    asked: Instant,
}

unsafe extern "C" fn snapshot_done(web: *mut c_void, res: *mut c_void, data: *mut c_void) {
    let s = Box::from_raw(data as *mut Shot);
    let mut err: *mut GError = null_mut();
    let surface = (s.g.wkg.webkit_web_view_get_snapshot_finish)(web, res, &mut err);
    let result = if surface.is_null() {
        Err(format!("WebKit took no snapshot: {}", take_error(s.g.wk.g, err)))
    } else {
        let r = crop(s.g, surface, s.rect, s.scale);
        (s.g.cairo.cairo_surface_destroy)(surface);
        r
    };
    if let Ok(shot) = &result {
        // Where a capture's time goes: WebKit paints the whole visible
        // region for each snapshot, whatever the rect.
        log!(Level::Debug, "snapshot {}x{} took {:.1} ms ({})", shot.width, shot.height, s.asked.elapsed().as_secs_f64() * 1000.0, s.kind.name());
    }
    if !s.core.dead.get() {
        s.core.tx.event(EngineEvent::Snapshot { view: s.core.id, token: s.token, result });
    }
}

/// The clip `rect` (CSS px) of a cairo image surface (ARGB32: premultiplied
/// BGRA on a little-endian machine), cut in device pixels
/// (`super::device_clip`), tightly packed.
unsafe fn crop(g: &Gtk, surface: *mut c_void, rect: [f64; 4], scale: f64) -> Result<Snapshot, String> {
    let c = &g.cairo;
    if (c.cairo_surface_get_type)(surface) != CAIRO_SURFACE_TYPE_IMAGE || (c.cairo_image_surface_get_format)(surface) != CAIRO_FORMAT_ARGB32 {
        return Err("WebKit's snapshot is not an ARGB32 image".into());
    }
    (c.cairo_surface_flush)(surface);
    let (sw, sh, stride) =
        ((c.cairo_image_surface_get_width)(surface), (c.cairo_image_surface_get_height)(surface), (c.cairo_image_surface_get_stride)(surface));
    let data = (c.cairo_image_surface_get_data)(surface);
    if data.is_null() || sw < 1 || sh < 1 || stride < sw * 4 {
        return Err(format!("WebKit's snapshot of {sw} x {sh} pixels has no pixels to read"));
    }
    let clip = super::device_clip(rect, scale, (sw as u32, sh as u32)).map_err(|e| format!("WebKit's snapshot: {e}"))?;
    // SAFETY: an image surface holds `stride` bytes for each of its rows.
    let src = std::slice::from_raw_parts(data as *const u8, stride as usize * sh as usize);
    let mut out = vec![0u8; clip.w as usize * clip.h as usize * 4];
    super::copy_clip(src, stride as usize, &clip, &mut out);
    Ok(Snapshot { width: clip.w, height: clip.h, stride: clip.w * 4, format: PixelFormat::BgraPremul, data: Pixels::Vec(out) })
}

impl GtkEngine {
    /// Take WebKit's snapshot of the view's `rect` for `token`.
    fn shoot(&mut self, view: ViewId, rect: [f64; 4], token: u64, kind: Kind) {
        let Some(v) = self.views.get(&view) else {
            self.tx.event(EngineEvent::Snapshot { view, token, result: Err("no such view".into()) });
            return;
        };
        let shot = Box::new(Shot { core: v.core.clone(), g: self.g, token, rect, scale: v.spec.scale, kind, asked: Instant::now() });
        // SAFETY: snapshot_done gets the box back once; GTask keeps the
        // view alive until it ran. Without the selection's option WebKit
        // leaves a text selection out of the snapshot, which is every
        // frame of the view.
        unsafe {
            (self.g.wkg.webkit_web_view_get_snapshot)(
                v.web,
                WEBKIT_SNAPSHOT_REGION_VISIBLE,
                WEBKIT_SNAPSHOT_OPTIONS_TRANSPARENT_BACKGROUND | WEBKIT_SNAPSHOT_OPTIONS_INCLUDE_SELECTION_HIGHLIGHTING,
                null_mut(),
                Some(snapshot_done),
                Box::into_raw(shot) as *mut c_void,
            )
        };
    }
}

impl Engine for GtkEngine {
    fn name(&self) -> &'static str {
        "webkitgtk"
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

    /// What WebKit lays the view out at ([`viewport_at`]), at the device
    /// scale the view is drawn at: the one before when a scale change found
    /// no display connection for its own.
    fn page_viewport(&self, view: ViewId, spec: &ViewSpec) -> Option<(f64, f64)> {
        Some(viewport_at(spec, self.drawn_at(view, spec)))
    }

    /// The rest of the scale after the device scale the view is drawn at.
    fn page_zoom(&self, view: ViewId, spec: &ViewSpec) -> f64 {
        spec.scale / self.drawn_at(view, spec) as f64
    }

    fn create(&mut self, view: ViewId, spec: &ViewSpec) -> Result<(), String> {
        if self.views.contains_key(&view) {
            return Err(format!("view {view} exists"));
        }
        let n = device_scale(spec.scale);
        // The embedder first: a view it cannot have fails before anything
        // of it exists.
        let embedder = if n >= 2 { self.embedder(n)? } else { null_mut() };
        let g = self.g;
        let gl = g.wk.g;
        let f = &g.wk.f;
        let core = ViewCore::new(view, self.tx.clone(), &g.wk);
        core.live.set(spec.live);
        // SAFETY: GObjects made and wired on the main thread; every signal
        // handler has the signal's C signature; the view keeps the content
        // manager and the window keeps the view.
        unsafe {
            let ucm = (f.webkit_user_content_manager_new)();
            if (g.wkg.webkit_user_content_manager_register_script_message_handler)(ucm, c"jupynvim".as_ptr()) == 0 {
                (gl.g_object_unref)(ucm);
                return Err("WebKitGTK refused the page script's message handler".into());
            }
            connect(gl, ucm, "script-message-received::jupynvim", glib::on_script_message as *const c_void, &core);
            g.wk.add_content(ucm, &page_script(&self.script, spec.scale, n), self.filter, spec.network);
            let web = (gl.g_object_new)(
                (f.webkit_web_view_get_type)(),
                c"web-context".as_ptr(),
                if spec.network { self.ctx } else { self.no_network },
                c"user-content-manager".as_ptr(),
                ucm,
                std::ptr::null::<std::ffi::c_char>(),
            );
            (gl.g_object_unref)(ucm);
            if web.is_null() {
                return Err("WebKitGTK made no view".into());
            }
            g.wk.set_up(web, spec.javascript, spec.network);
            let clear = GdkRGBA { red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0 };
            (g.wkg.webkit_web_view_set_background_color)(web, &clear);
            core.web.set(web);
            glib::connect_view(&core, web);
            let t = (f.webkit_web_view_get_type)();
            // What GTK would show on the user's screen: nothing.
            connect_plain(gl, web, t, "context-menu", glib::handled5 as *const c_void, null_mut());
            connect_plain(gl, web, t, "print", glib::handled3 as *const c_void, null_mut());
            connect_plain(gl, web, t, "show-option-menu", glib::handled5 as *const c_void, null_mut());
            connect_plain(gl, web, t, "run-color-chooser", glib::handled3 as *const c_void, null_mut());
            connect_plain(gl, web, t, "query-tooltip", no_tooltip as *const c_void, gl as *const glib::Glib as *mut c_void);
            (g.gtk.gtk_widget_set_has_tooltip)(web, 0);
            // The window realized first, so its GdkWindow takes the
            // embedder (and with it the device scale) before the view
            // is drawn.
            let win = (g.gtk.gtk_offscreen_window_new)();
            (g.gtk.gtk_widget_realize)(win);
            if !embedder.is_null() {
                (g.gdk.gdk_offscreen_window_set_embedder)((g.gtk.gtk_widget_get_window)(win), embedder);
            }
            (g.gtk.gtk_container_add)(win, web);
            (gl.g_object_notify)(web, c"scale-factor".as_ptr());
            log!(Level::Debug, "view {view}: pointer devices: seat {}, precise {}", type_name(g, self.pointer), type_name(g, self.precise));
            let v = View { core, win, web, ucm, spec: spec.clone(), n };
            (g.wkg.webkit_web_view_set_zoom_level)(web, v.zoom());
            self.size(&v);
            (g.gtk.gtk_widget_show_all)(win);
            // A static view has the focus, as the focused view of a browser
            // window has it; a live one gets it only from the host.
            if !spec.live {
                send_focus(g, web, self.keyboard, true);
            }
            self.views.insert(view, v);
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
        let Some(old) = self.views.get(&view).map(|v| v.n) else { return };
        let want = device_scale(scale);
        // A new device scale moves the view to its embedder (none for 1).
        // Without a display connection for it the view stays at its device
        // scale, zoomed by the rest: its size and layout stay exact.
        let moved = if want == old {
            None
        } else if want == 1 {
            Some(null_mut())
        } else {
            match self.embedder(want) {
                Ok(e) => Some(e),
                Err(why) => {
                    log!(Level::Warn, "view {view}: {why}; it stays at device scale {old}");
                    None
                }
            }
        };
        let Some(v) = self.views.get_mut(&view) else { return };
        let rescale = v.spec.scale != scale;
        v.spec.css_width = css_w;
        v.spec.css_height = css_h;
        v.spec.scale = scale;
        // SAFETY: a live view's window and widget.
        unsafe {
            if let Some(e) = moved {
                v.n = want;
                (self.g.gdk.gdk_offscreen_window_set_embedder)((self.g.gtk.gtk_widget_get_window)(v.win), e);
                // The window, then the view, learn their new scale (WebKit
                // keeps the old one, and draws nothing, without it).
                (self.g.wk.g.g_object_notify)(v.win, c"scale-factor".as_ptr());
                (self.g.wk.g.g_object_notify)(v.web, c"scale-factor".as_ptr());
            }
            if rescale {
                (self.g.wkg.webkit_web_view_set_zoom_level)(v.web, v.zoom());
                // Later documents, then this one.
                (self.g.wk.f.webkit_user_content_manager_remove_all_scripts)(v.ucm);
                self.g.wk.add_script(v.ucm, &page_script(&self.script, scale, v.n));
            }
        }
        let (wheel, ratio) = page_scales(scale, self.views[&view].n);
        let v = &self.views[&view];
        self.size(v);
        if rescale {
            self.run_js(view, &format!("jupynvim._scales({wheel}, {ratio})"));
        }
    }

    fn run_js(&mut self, view: ViewId, source: &str) {
        let Some(v) = self.views.get(&view) else { return };
        let s = cstr(source);
        // SAFETY: fire and forget; WebKit copies the script.
        unsafe { (self.g.wkg.webkit_web_view_run_javascript)(v.web, s.as_ptr(), null_mut(), None, null_mut()) };
    }

    fn snapshot(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        let live = self.views.get(&view).is_some_and(|v| v.spec.live);
        self.shoot(view, rect, token, if live { Kind::Capture } else { Kind::Render });
    }

    fn snapshot_latest(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        self.shoot(view, rect, token, Kind::Live);
    }

    fn input(&mut self, view: ViewId, ev: &InputEvent) {
        let Some(v) = self.views.get(&view) else { return };
        match ev.kind {
            InputKind::MouseDown => self.mouse(v, ev, Some(true)),
            InputKind::MouseUp => self.mouse(v, ev, Some(false)),
            InputKind::Click => {
                for _ in 0..ev.clicks.max(1) {
                    self.mouse(v, ev, Some(true));
                    self.mouse(v, ev, Some(false));
                }
            }
            InputKind::MouseMove => self.mouse(v, ev, None),
            InputKind::Wheel => {
                let e = self.new_event(v, GDK_SCROLL, self.pointer);
                let z = v.zoom();
                let (x, y) = (ev.x * z, ev.y * z);
                // SAFETY: a scroll event of GDK's own allocation, from the
                // precise pointer: WebKitGTK scrolls a smooth delta of 1 by
                // 40 logical pixels (a line), `40 / z` CSS pixels.
                unsafe {
                    (self.g.gdk.gdk_event_set_source_device)(e, self.precise);
                    let s = &mut *(e as *mut GdkEventScroll);
                    s.time = self.time();
                    s.x = x;
                    s.y = y;
                    s.x_root = x;
                    s.y_root = y;
                    s.state = Self::state(ev.mods, ev.buttons);
                    s.direction = GDK_SCROLL_SMOOTH;
                    s.delta_x = ev.dx * z / 40.0;
                    s.delta_y = ev.dy * z / 40.0;
                }
                self.queue(v, e, Family::Wheel, Some(Ack::Wheel));
            }
            InputKind::KeyDown | InputKind::KeyUp => {
                let name = if ev.key.is_empty() { ev.code.as_str() } else { ev.key.as_str() };
                let (kv, code, _) = self.keyval(name);
                self.key(v, ev.kind == InputKind::KeyDown, kv, code, Self::state(ev.mods, 0));
            }
            InputKind::Focus | InputKind::Blur => self.focus_change(v, ev.kind == InputKind::Focus),
            InputKind::Text => {
                for c in ev.text.chars() {
                    let (kv, code, shifted) = self.keyval(&c.to_string());
                    let st = Self::state(if shifted { ev.mods | MOD_SHIFT } else { ev.mods }, 0);
                    self.key(v, true, kv, code, st);
                    self.key(v, false, kv, code, st);
                }
            }
        }
    }

    fn destroy(&mut self, view: ViewId) {
        let Some(v) = self.views.remove(&view) else { return };
        v.core.dead.set(true);
        // SAFETY: the view's own widgets. Its page process goes now (a
        // hung page would not end by itself); the window takes the view
        // with it, and the view's handlers drop their data as it goes.
        unsafe {
            (self.g.wk.f.webkit_web_view_terminate_web_process)(v.web);
            (self.g.gtk.gtk_widget_destroy)(v.win);
        }
        drop(v.core);
    }

    fn shutdown(&mut self) {
        let network = glib::descendants_named(&[NETWORK_NAME]);
        let ids: Vec<ViewId> = self.views.keys().copied().collect();
        for v in ids {
            self.destroy(v);
        }
        glib::end_network_processes(&network, NETWORK_NAME);
        // The sockets go (a probe child's temp dir outlives it).
        if let Backend::Wayland(displays) = &self.backend {
            for d in displays.values() {
                d.remove_socket();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn buttons_and_modifiers_map_to_x() {
        assert_eq!((GtkEngine::button(0), GtkEngine::button(1), GtkEngine::button(2)), (1, 2, 3));
        assert_eq!(GtkEngine::state(MOD_SHIFT | MOD_CTRL, 0), GDK_SHIFT_MASK | GDK_CONTROL_MASK);
        assert_eq!(GtkEngine::state(MOD_ALT | MOD_META, 1 | 2 | 4), GDK_MOD1_MASK | GDK_META_MASK | GDK_BUTTON1_MASK | GDK_BUTTON2_MASK | GDK_BUTTON3_MASK);
        assert_eq!((dom_bit(0), dom_bit(1), dom_bit(2)), (1, 4, 2));
        assert_eq!((px(120.0, 2.0), px(101.0, 1.5), px(0.2, 1.0)), (240, 152, 1));
    }

    /// Decision 38: only a whole scale of at least 1 is a device scale;
    /// any other stays on the default display, page zoom alone.
    #[test]
    fn only_a_whole_scale_is_a_device_scale() {
        for (s, n) in [(0.5, 1), (1.0, 1), (1.25, 1), (1.5, 1), (2.5, 1), (2.0, 2), (3.0, 3), (8.0, 8)] {
            assert_eq!(device_scale(s), n, "scale {s}");
        }
        assert_eq!(device_scale(1.9999999999), 2, "a scale a rounding error below a whole one");
        assert_eq!(device_scale(2.0 + 1e-12), 2, "a scale a rounding error above a whole one");
    }

    /// The widget's logical pixels cover the frame (`round(css x s)` device
    /// pixels) and the viewport they give truncates to the CSS size, at
    /// every width.
    #[test]
    fn a_views_widget_covers_its_frame_and_truncates_to_its_css_size() {
        assert_eq!(logical(93.0, 1.25, 1), 117);
        assert_eq!(logical(99.0, 1.5, 1), 149);
        assert_eq!(logical(40.0, 2.5, 1), 100);
        assert_eq!(logical(64.0, 2.0, 2), 64);
        assert_eq!(logical(64.0, 3.0, 3), 64);
        assert_eq!(logical(120.0, 1.0, 1), 120);
        assert_eq!(logical(0.2, 1.0, 1), 1);
        // At 1.2 WebKit's f32 division leaves 120 / 1.2 a hair below 100
        // (measured: the views of 100, 105 and 110 laid out one short),
        // while 108 / 1.2 and 114 / 1.2 round to 90 and 95.
        assert_eq!(zoomed(120, 1.2), 99.0);
        assert_eq!((logical(100.0, 1.2, 1), logical(105.0, 1.2, 1), logical(110.0, 1.2, 1)), (121, 127, 133));
        assert_eq!((logical(90.0, 1.2, 1), logical(95.0, 1.2, 1), logical(91.0, 1.2, 1)), (108, 114, 110));
        for s in [1.25f64, 1.5, 1.75, 2.5, 1.2, 1.1, 1.15, 1.3333333, 1.6, 2.25] {
            for css in 1..=2000 {
                let css = css as f64;
                let l = logical(css, s, 1);
                assert!(l as f64 >= (css * s).round(), "{css} at {s}: {l} logical pixels");
                assert_eq!(zoomed(l, s), css, "{css} at {s}: {l} logical pixels");
            }
        }
    }

    /// The viewport a page is measured at follows the device scale its view
    /// is drawn at: a view of scale 2 kept at device scale 1 (no display
    /// connection for 2) is zoomed by 2 and lays a width of 364.5 out at
    /// 364, where one drawn at 2 lays it out at 365; below 1 the viewport is
    /// the next size the widget can have.
    #[test]
    fn a_views_viewport_follows_the_device_scale_it_is_drawn_at() {
        let spec = |w: f64, h: f64, scale: f64| ViewSpec { css_width: w, css_height: h, scale, network: false, javascript: true, live: false };
        assert_eq!(viewport_at(&spec(364.5, 1.0, 2.0), 2), (365.0, 1.0));
        assert_eq!(viewport_at(&spec(364.5, 1.0, 2.0), 1), (364.0, 1.0));
        assert_eq!(viewport_at(&spec(93.0, 1.0, 3.0), 2), (93.0, 1.0));
        assert_eq!(viewport_at(&spec(93.0, 1.0, 0.5), 1), (94.0, 2.0));
        assert_eq!(viewport_at(&spec(93.0, 300.0, 1.25), 1), (93.0, 300.0));
    }

    /// What the page script is told (decision 39): where the page is
    /// zoomed, WebKit's DOM deltas are `z` times the CSS ones and the ratio
    /// is overridden; nothing where it is not.
    #[test]
    fn a_zoomed_page_is_told_its_wheel_factor_and_its_ratio() {
        assert_eq!(page_scales(1.0, 1), (1.0, 0.0));
        assert_eq!(page_scales(2.0, 2), (1.0, 0.0));
        assert_eq!(page_scales(1.5, 1), (1.0 / 1.5, 1.5));
        assert_eq!(page_scales(0.5, 1), (2.0, 0.5));
        // No display connection for 3: the view stayed at device scale 2.
        assert_eq!(page_scales(3.0, 2), (2.0 / 3.0, 3.0));
    }

    /// An X server resets when its last client leaves (an Xvfb with no
    /// other client, once the probe child left), and a connection made
    /// meanwhile fails: the display is tried 6 times, 40 ms apart.
    #[test]
    fn the_display_is_tried_again_while_the_server_resets() {
        let (mut calls, mut sleeps) = (0, Vec::new());
        let r = open_display(
            &mut || {
                calls += 1;
                calls > 5
            },
            &mut |d| sleeps.push(d),
        );
        assert_eq!(r, Ok(()), "a display that answers at the sixth try");
        assert_eq!(calls, 6);
        assert_eq!(sleeps, vec![Duration::from_millis(40); 5]);
        let (mut calls, mut sleeps) = (0, 0);
        let r = open_display(
            &mut || {
                calls += 1;
                false
            },
            &mut |_| sleeps += 1,
        );
        let why = r.expect_err("a display that never answers");
        assert!(why.contains("GTK could not open the X display"), "{why}");
        assert_eq!((calls, sleeps), (6, 5));
    }
}
