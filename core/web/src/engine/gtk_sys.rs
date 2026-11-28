//! WebKitGTK, GTK 3, GDK and cairo, loaded with `dlopen`: WebKitGTK 4.1
//! (`libwebkit2gtk-4.1.so.0`, libsoup 3) or else 4.0
//! (`libwebkit2gtk-4.0.so.37`), with the JavaScriptCore of the same API.
//! The function tables hold the C signatures of the headers; the `repr(C)`
//! mirrors of the GDK events the engine fills copy GTK 3.24's
//! `gdk/gdkevents.h` field for field, and `GdkWindowAttr` its
//! `gdk/gdkwindow.h` (the layout test pins their sizes and offsets for
//! 64-bit targets, the only ones the helper is built for). GDK's X11
//! backend is required (`gdk_x11_display_set_window_scale`): with a
//! `DISPLAY` of this host the engine draws at a whole device scale through
//! X11. GDK's Wayland backend (`gdk_wayland_device_get_type`) is what a
//! Wayland session without XWayland, or an X display that is not on this
//! host, needs (`wl_headless`); a GTK built without it leaves
//! [`Gtk::wayland`] empty. Any other missing symbol fails `load`
//! naming it.

use std::ffi::{c_char, c_int, c_uint, c_void};
use std::sync::OnceLock;

use super::glib::{syms, GAsyncReadyCallback, GError, GType, Gboolean, Lib, Payload, WebKit};

// ----- GDK (gdk/gdkevents.h, gdk/gdktypes.h, gdk/gdkkeys.h, gdk/gdkrgba.h of GTK 3.24.49) -----

/// `GdkEventType` (gdk/gdkevents.h:315 to 344).
pub const GDK_MOTION_NOTIFY: c_int = 3;
pub const GDK_BUTTON_PRESS: c_int = 4;
pub const GDK_BUTTON_RELEASE: c_int = 7;
pub const GDK_KEY_PRESS: c_int = 8;
pub const GDK_KEY_RELEASE: c_int = 9;
pub const GDK_FOCUS_CHANGE: c_int = 12;
pub const GDK_SCROLL: c_int = 31;
/// `GDK_SCROLL_SMOOTH` (gdk/gdkevents.h:433, the fifth `GdkScrollDirection`).
pub const GDK_SCROLL_SMOOTH: c_int = 4;
/// `GdkModifierType` (gdk/gdktypes.h:234 to 268).
pub const GDK_SHIFT_MASK: c_uint = 1 << 0;
pub const GDK_CONTROL_MASK: c_uint = 1 << 2;
pub const GDK_MOD1_MASK: c_uint = 1 << 3;
pub const GDK_BUTTON1_MASK: c_uint = 1 << 8;
pub const GDK_BUTTON2_MASK: c_uint = 1 << 9;
pub const GDK_BUTTON3_MASK: c_uint = 1 << 10;
pub const GDK_META_MASK: c_uint = 1 << 28;

/// `struct _GdkEventButton` (gdk/gdkevents.h:751).
#[repr(C)]
pub struct GdkEventButton {
    pub type_: c_int,
    pub window: *mut c_void,
    pub send_event: i8,
    pub time: u32,
    pub x: f64,
    pub y: f64,
    pub axes: *mut f64,
    pub state: c_uint,
    pub button: c_uint,
    pub device: *mut c_void,
    pub x_root: f64,
    pub y_root: f64,
}

/// `struct _GdkEventMotion` (gdk/gdkevents.h:677).
#[repr(C)]
pub struct GdkEventMotion {
    pub type_: c_int,
    pub window: *mut c_void,
    pub send_event: i8,
    pub time: u32,
    pub x: f64,
    pub y: f64,
    pub axes: *mut f64,
    pub state: c_uint,
    pub is_hint: i16,
    pub device: *mut c_void,
    pub x_root: f64,
    pub y_root: f64,
}

/// `struct _GdkEventScroll` (gdk/gdkevents.h:849). `is_stop` is a 1-bit
/// field of a `guint`; the engine leaves the whole word 0.
#[repr(C)]
pub struct GdkEventScroll {
    pub type_: c_int,
    pub window: *mut c_void,
    pub send_event: i8,
    pub time: u32,
    pub x: f64,
    pub y: f64,
    pub state: c_uint,
    pub direction: c_int,
    pub device: *mut c_void,
    pub x_root: f64,
    pub y_root: f64,
    pub delta_x: f64,
    pub delta_y: f64,
    pub is_stop: c_uint,
}

/// `struct _GdkEventKey` (gdk/gdkevents.h:897). `is_modifier` is a 1-bit
/// field that shares the `guint` holding `hardware_keycode` and `group`
/// (its byte after `group`); the engine leaves it 0.
#[repr(C)]
pub struct GdkEventKey {
    pub type_: c_int,
    pub window: *mut c_void,
    pub send_event: i8,
    pub time: u32,
    pub state: c_uint,
    pub keyval: c_uint,
    pub length: c_int,
    pub string: *mut c_char,
    pub hardware_keycode: u16,
    pub group: u8,
    pub is_modifier: u8,
}

/// `struct _GdkEventFocus` (gdk/gdkevents.h:965).
#[repr(C)]
pub struct GdkEventFocus {
    pub type_: c_int,
    pub window: *mut c_void,
    pub send_event: i8,
    pub in_: i16,
}

/// `GDK_SOURCE_TOUCHPAD` (gdk/gdkdevice.h, the seventh `GdkInputSource`).
pub const GDK_SOURCE_TOUCHPAD: c_int = 6;
/// `GDK_DEVICE_TYPE_SLAVE` (gdk/gdkdevice.h, the second `GdkDeviceType`)
/// and `GDK_MODE_SCREEN` (the second `GdkInputMode`).
pub const GDK_DEVICE_TYPE_SLAVE: c_int = 1;
pub const GDK_MODE_SCREEN: c_int = 1;

/// `GDK_WINDOW_TOPLEVEL` (gdk/gdkwindow.h, the second `GdkWindowType`),
/// `GDK_INPUT_OUTPUT` (the first `GdkWindowWindowClass`) and `GDK_WA_VISUAL`
/// (`GdkWindowAttributesType`).
pub const GDK_WINDOW_TOPLEVEL: c_int = 1;
pub const GDK_INPUT_OUTPUT: c_int = 0;
pub const GDK_WA_VISUAL: c_int = 1 << 5;

/// `struct _GdkWindowAttr` (gdk/gdkwindow.h of GTK 3.24).
#[repr(C)]
pub struct GdkWindowAttr {
    pub title: *mut c_char,
    pub event_mask: c_int,
    pub x: c_int,
    pub y: c_int,
    pub width: c_int,
    pub height: c_int,
    pub wclass: c_int,
    pub visual: *mut c_void,
    pub window_type: c_int,
    pub cursor: *mut c_void,
    pub wmclass_name: *mut c_char,
    pub wmclass_class: *mut c_char,
    pub override_redirect: Gboolean,
    pub type_hint: c_int,
}

/// `struct _GdkKeymapKey` (gdk/gdkkeys.h:57).
#[repr(C)]
pub struct GdkKeymapKey {
    pub keycode: c_uint,
    pub group: c_int,
    pub level: c_int,
}

/// `struct _GdkRGBA` (gdk/gdkrgba.h:37).
#[repr(C)]
pub struct GdkRGBA {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
    pub alpha: f64,
}

// ----- WebKitGTK (webkit/WebKitWebView.h of 2.54) -----

/// `WEBKIT_SNAPSHOT_REGION_VISIBLE` (webkit/WebKitWebView.h:195),
/// `WEBKIT_SNAPSHOT_OPTIONS_INCLUDE_SELECTION_HIGHLIGHTING` (:181) and
/// `WEBKIT_SNAPSHOT_OPTIONS_TRANSPARENT_BACKGROUND` (:182).
pub const WEBKIT_SNAPSHOT_REGION_VISIBLE: c_int = 0;
pub const WEBKIT_SNAPSHOT_OPTIONS_INCLUDE_SELECTION_HIGHLIGHTING: c_int = 1 << 0;
pub const WEBKIT_SNAPSHOT_OPTIONS_TRANSPARENT_BACKGROUND: c_int = 1 << 1;
/// `CAIRO_FORMAT_ARGB32` (cairo/cairo.h:433 of cairo 1.18) and
/// `CAIRO_SURFACE_TYPE_IMAGE` (cairo/cairo.h:2564, the first
/// `cairo_surface_type_t`).
pub const CAIRO_FORMAT_ARGB32: c_int = 0;
pub const CAIRO_SURFACE_TYPE_IMAGE: c_int = 0;

syms! {
    pub struct GtkFns {
        gtk_init_check: unsafe extern "C" fn(*mut c_int, *mut *mut *mut c_char) -> Gboolean;
        gtk_offscreen_window_new: unsafe extern "C" fn() -> *mut c_void;
        gtk_container_add: unsafe extern "C" fn(*mut c_void, *mut c_void);
        gtk_widget_set_size_request: unsafe extern "C" fn(*mut c_void, c_int, c_int);
        gtk_window_resize: unsafe extern "C" fn(*mut c_void, c_int, c_int);
        gtk_container_check_resize: unsafe extern "C" fn(*mut c_void);
        gtk_widget_show_all: unsafe extern "C" fn(*mut c_void);
        gtk_widget_realize: unsafe extern "C" fn(*mut c_void);
        gtk_widget_get_window: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gtk_widget_destroy: unsafe extern "C" fn(*mut c_void);
        gtk_widget_event: unsafe extern "C" fn(*mut c_void, *mut c_void) -> Gboolean;
        gtk_widget_grab_focus: unsafe extern "C" fn(*mut c_void);
        gtk_widget_send_focus_change: unsafe extern "C" fn(*mut c_void, *mut c_void) -> Gboolean;
        gtk_widget_set_has_tooltip: unsafe extern "C" fn(*mut c_void, Gboolean);
        gtk_get_major_version: unsafe extern "C" fn() -> c_uint;
        gtk_get_minor_version: unsafe extern "C" fn() -> c_uint;
        // GObject's, found through GTK's handle (GTK depends on it).
        g_type_name: unsafe extern "C" fn(GType) -> *const c_char;
    }
}

syms! {
    pub struct GdkFns {
        gdk_event_new: unsafe extern "C" fn(c_int) -> *mut c_void;
        gdk_event_free: unsafe extern "C" fn(*mut c_void);
        gdk_event_set_device: unsafe extern "C" fn(*mut c_void, *mut c_void);
        gdk_unicode_to_keyval: unsafe extern "C" fn(u32) -> c_uint;
        gdk_keymap_get_for_display: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_keymap_get_entries_for_keyval: unsafe extern "C" fn(*mut c_void, c_uint, *mut *mut GdkKeymapKey, *mut c_int) -> Gboolean;
        gdk_display_get_default: unsafe extern "C" fn() -> *mut c_void;
        gdk_display_get_default_seat: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_seat_get_pointer: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_seat_get_keyboard: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_set_allowed_backends: unsafe extern "C" fn(*const c_char);
        gdk_display_open: unsafe extern "C" fn(*const c_char) -> *mut c_void;
        gdk_display_get_name: unsafe extern "C" fn(*mut c_void) -> *const c_char;
        gdk_display_get_default_screen: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_screen_get_root_window: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_screen_get_system_visual: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        gdk_window_new: unsafe extern "C" fn(*mut c_void, *mut GdkWindowAttr, c_int) -> *mut c_void;
        gdk_offscreen_window_set_embedder: unsafe extern "C" fn(*mut c_void, *mut c_void);
        gdk_x11_display_set_window_scale: unsafe extern "C" fn(*mut c_void, c_int);
        gdk_event_set_source_device: unsafe extern "C" fn(*mut c_void, *mut c_void);
        gdk_x11_device_core_get_type: unsafe extern "C" fn() -> GType;
        gdk_display_get_monitor: unsafe extern "C" fn(*mut c_void, c_int) -> *mut c_void;
        gdk_monitor_get_scale_factor: unsafe extern "C" fn(*mut c_void) -> c_int;
    }
}

syms! {
    /// GDK's Wayland backend.
    pub struct GdkWaylandFns {
        gdk_wayland_device_get_type: unsafe extern "C" fn() -> GType;
    }
}

syms! {
    /// The functions only WebKitGTK has (or has with GTK types).
    pub struct WkGtkFns {
        webkit_web_context_new_with_website_data_manager: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_website_data_manager_get_type: unsafe extern "C" fn() -> usize;
        webkit_web_context_new_ephemeral: unsafe extern "C" fn() -> *mut c_void;
        webkit_web_context_get_website_data_manager: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_website_data_manager_set_network_proxy_settings: unsafe extern "C" fn(*mut c_void, c_int, *mut c_void);
        webkit_web_context_set_sandbox_enabled: unsafe extern "C" fn(*mut c_void, Gboolean);
        webkit_web_view_get_snapshot: unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut c_void, GAsyncReadyCallback, *mut c_void);
        webkit_web_view_get_snapshot_finish: unsafe extern "C" fn(*mut c_void, *mut c_void, *mut *mut GError) -> *mut c_void;
        webkit_web_view_run_javascript: unsafe extern "C" fn(*mut c_void, *const c_char, *mut c_void, GAsyncReadyCallback, *mut c_void);
        webkit_web_view_set_background_color: unsafe extern "C" fn(*mut c_void, *const GdkRGBA);
        webkit_web_view_set_zoom_level: unsafe extern "C" fn(*mut c_void, f64);
        webkit_user_content_manager_register_script_message_handler: unsafe extern "C" fn(*mut c_void, *const c_char) -> Gboolean;
    }
}

syms! {
    pub struct CairoFns {
        cairo_surface_get_type: unsafe extern "C" fn(*mut c_void) -> c_int;
        cairo_image_surface_get_format: unsafe extern "C" fn(*mut c_void) -> c_int;
        cairo_image_surface_get_data: unsafe extern "C" fn(*mut c_void) -> *mut u8;
        cairo_image_surface_get_width: unsafe extern "C" fn(*mut c_void) -> c_int;
        cairo_image_surface_get_height: unsafe extern "C" fn(*mut c_void) -> c_int;
        cairo_image_surface_get_stride: unsafe extern "C" fn(*mut c_void) -> c_int;
        cairo_surface_flush: unsafe extern "C" fn(*mut c_void);
        cairo_surface_destroy: unsafe extern "C" fn(*mut c_void);
    }
}

/// WebKitGTK and what it runs on.
pub struct Gtk {
    pub wk: WebKit,
    pub gtk: GtkFns,
    pub gdk: GdkFns,
    pub wkg: WkGtkFns,
    pub cairo: CairoFns,
    /// GDK's Wayland backend, where this GTK has one.
    pub wayland: Option<GdkWaylandFns>,
    /// `webkit_web_context_add_path_to_sandbox` (WebKitGTK 2.26 on).
    pub add_path_to_sandbox: Option<unsafe extern "C" fn(*mut c_void, *const c_char, Gboolean)>,
    /// `4.1` or `4.0`.
    pub api: &'static str,
}

// Function addresses only; called on the main thread.
unsafe impl Send for Gtk {}
unsafe impl Sync for Gtk {}

static GTK: OnceLock<Result<Gtk, String>> = OnceLock::new();

/// The libraries, loaded once; nothing is initialized (that is
/// `gtk_init_check`, at the engine's start).
pub fn load() -> Result<&'static Gtk, String> {
    let r = GTK.get_or_init(|| {
        super::glib::glib().map_err(|e| format!("WebKitGTK is not installed (GLib, which it needs, cannot be loaded: {e})"))?;
        let (wk, api) = match Lib::open(&["libwebkit2gtk-4.1.so.0"], false) {
            Ok(l) => (l, "4.1"),
            Err(e1) => match Lib::open(&["libwebkit2gtk-4.0.so.37"], false) {
                Ok(l) => (l, "4.0"),
                Err(e2) => return Err(format!("WebKitGTK is not installed (libwebkit2gtk-4.1 or 4.0): {e1}; {e2}")),
            },
        };
        let jsc = Lib::open(&[if api == "4.1" { "libjavascriptcoregtk-4.1.so.0" } else { "libjavascriptcoregtk-4.0.so.18" }], false)?;
        let gtk = Lib::open(&["libgtk-3.so.0"], false)?;
        let gdk = Lib::open(&["libgdk-3.so.0"], false)?;
        let cairo = Lib::open(&["libcairo.so.2"], false)?;
        Ok(Gtk {
            wk: WebKit::load(&wk, &jsc, Payload::Result)?,
            gtk: GtkFns::load(&gtk)?,
            gdk: GdkFns::load(&gdk)?,
            wkg: WkGtkFns::load(&wk)?,
            cairo: CairoFns::load(&cairo)?,
            wayland: GdkWaylandFns::load(&gdk).ok(),
            // SAFETY: the symbol has this C signature (webkit/WebKitWebContext.h).
            add_path_to_sandbox: wk
                .opt("webkit_web_context_add_path_to_sandbox")
                .map(|p| unsafe { std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut c_void, *const c_char, Gboolean)>(p) }),
            api,
        })
    });
    r.as_ref().map_err(Clone::clone)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    /// Sizes and field offsets of the GDK mirrors on a 64-bit target, as
    /// GTK 3.24's headers lay them out (the bit fields of GdkEventScroll
    /// and GdkEventKey included).
    #[test]
    fn event_struct_layouts() {
        assert_eq!(size_of::<*mut c_void>(), 8, "the helper is built for 64-bit targets only");
        assert_eq!(size_of::<GdkEventButton>(), 80);
        assert_eq!(
            [
                offset_of!(GdkEventButton, window),
                offset_of!(GdkEventButton, send_event),
                offset_of!(GdkEventButton, time),
                offset_of!(GdkEventButton, x),
                offset_of!(GdkEventButton, y),
                offset_of!(GdkEventButton, axes),
                offset_of!(GdkEventButton, state),
                offset_of!(GdkEventButton, button),
                offset_of!(GdkEventButton, device),
                offset_of!(GdkEventButton, x_root),
                offset_of!(GdkEventButton, y_root),
            ],
            [8, 16, 20, 24, 32, 40, 48, 52, 56, 64, 72]
        );
        assert_eq!(size_of::<GdkEventMotion>(), 80);
        assert_eq!(
            [offset_of!(GdkEventMotion, state), offset_of!(GdkEventMotion, is_hint), offset_of!(GdkEventMotion, device), offset_of!(GdkEventMotion, y_root)],
            [48, 52, 56, 72]
        );
        assert_eq!(size_of::<GdkEventScroll>(), 96);
        assert_eq!(
            [
                offset_of!(GdkEventScroll, x),
                offset_of!(GdkEventScroll, state),
                offset_of!(GdkEventScroll, direction),
                offset_of!(GdkEventScroll, device),
                offset_of!(GdkEventScroll, x_root),
                offset_of!(GdkEventScroll, delta_x),
                offset_of!(GdkEventScroll, delta_y),
                offset_of!(GdkEventScroll, is_stop),
            ],
            [24, 40, 44, 48, 56, 72, 80, 88]
        );
        assert_eq!(size_of::<GdkEventKey>(), 56);
        assert_eq!(
            [
                offset_of!(GdkEventKey, time),
                offset_of!(GdkEventKey, state),
                offset_of!(GdkEventKey, keyval),
                offset_of!(GdkEventKey, length),
                offset_of!(GdkEventKey, string),
                offset_of!(GdkEventKey, hardware_keycode),
                offset_of!(GdkEventKey, group),
                offset_of!(GdkEventKey, is_modifier),
            ],
            [20, 24, 28, 32, 40, 48, 50, 51]
        );
        assert_eq!(size_of::<GdkEventFocus>(), 24);
        assert_eq!([offset_of!(GdkEventFocus, send_event), offset_of!(GdkEventFocus, in_)], [16, 18]);
        assert_eq!(size_of::<GdkKeymapKey>(), 12);
        assert_eq!(size_of::<GdkWindowAttr>(), 80);
        assert_eq!(
            [
                offset_of!(GdkWindowAttr, event_mask),
                offset_of!(GdkWindowAttr, x),
                offset_of!(GdkWindowAttr, y),
                offset_of!(GdkWindowAttr, width),
                offset_of!(GdkWindowAttr, height),
                offset_of!(GdkWindowAttr, wclass),
                offset_of!(GdkWindowAttr, visual),
                offset_of!(GdkWindowAttr, window_type),
                offset_of!(GdkWindowAttr, cursor),
                offset_of!(GdkWindowAttr, wmclass_name),
                offset_of!(GdkWindowAttr, wmclass_class),
                offset_of!(GdkWindowAttr, override_redirect),
                offset_of!(GdkWindowAttr, type_hint),
            ],
            [8, 12, 16, 20, 24, 28, 32, 40, 48, 56, 64, 72, 76]
        );
        assert_eq!(size_of::<GdkRGBA>(), 32);
        assert_eq!(offset_of!(GdkRGBA, alpha), 24);
    }

    #[test]
    fn enum_values_are_the_headers() {
        assert_eq!((GDK_MOTION_NOTIFY, GDK_BUTTON_PRESS, GDK_BUTTON_RELEASE), (3, 4, 7));
        assert_eq!((GDK_KEY_PRESS, GDK_KEY_RELEASE, GDK_FOCUS_CHANGE, GDK_SCROLL, GDK_SCROLL_SMOOTH), (8, 9, 12, 31, 4));
        assert_eq!((GDK_SHIFT_MASK, GDK_CONTROL_MASK, GDK_MOD1_MASK), (1, 4, 8));
        assert_eq!((GDK_BUTTON1_MASK, GDK_BUTTON2_MASK, GDK_BUTTON3_MASK), (256, 512, 1024));
        assert_eq!(GDK_META_MASK, 268_435_456);
        assert_eq!(
            (WEBKIT_SNAPSHOT_REGION_VISIBLE, WEBKIT_SNAPSHOT_OPTIONS_INCLUDE_SELECTION_HIGHLIGHTING, WEBKIT_SNAPSHOT_OPTIONS_TRANSPARENT_BACKGROUND),
            (0, 1, 2)
        );
        assert_eq!((GDK_WINDOW_TOPLEVEL, GDK_INPUT_OUTPUT, GDK_WA_VISUAL), (1, 0, 32));
        assert_eq!((GDK_SOURCE_TOUCHPAD, GDK_DEVICE_TYPE_SLAVE, GDK_MODE_SCREEN), (6, 1, 1));
    }
}
