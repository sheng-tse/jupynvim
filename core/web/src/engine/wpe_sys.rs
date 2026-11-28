//! WPE WebKit, libwpe, WPEBackend-fdo and wayland-server, loaded with
//! `dlopen`: WPE WebKit's API 2.0 (`libWPEWebKit-2.0.so.1`, WPE 2.40 and
//! later) or API 1.1 / 1.0 (`libWPEWebKit-1.1.so.0`, `libWPEWebKit-1.0.so.3`,
//! WPE 2.38 and 2.36), libwpe 1.x and WPEBackend-fdo 1.8 or later (its
//! shared memory export). The function tables hold the headers' C
//! signatures; the `repr(C)` mirrors copy libwpe 1.16's `wpe/input.h` and
//! `wpe/input-xkb.h`, WPEBackend-fdo 1.16's `wpe/view-backend-exportable.h`
//! and WPE WebKit's `WebKitColor` field for field (the layout test pins
//! their sizes and offsets for 64-bit targets).

use std::ffi::{c_char, c_int, c_void};
use std::sync::OnceLock;

use super::glib::{syms, GAsyncReadyCallback, GDestroyNotify, Gboolean, Lib, Payload, WebKit};

// ----- libwpe (wpe/input.h, wpe/input-xkb.h, wpe/view-backend.h of 1.16.2) -----

/// `wpe_input_pointer_event_type` (wpe/input.h:73 to 77).
pub const WPE_POINTER_MOTION: c_int = 1;
pub const WPE_POINTER_BUTTON: c_int = 2;
/// `wpe_input_axis_event_type` (wpe/input.h:95 to 101).
pub const WPE_AXIS_MOTION_SMOOTH: c_int = 2;
pub const WPE_AXIS_MASK_2D: c_int = 1 << 16;
/// `wpe_input_modifier` (wpe/input.h:51 to 62).
pub const WPE_MOD_CONTROL: u32 = 1 << 0;
pub const WPE_MOD_SHIFT: u32 = 1 << 1;
pub const WPE_MOD_ALT: u32 = 1 << 2;
pub const WPE_MOD_META: u32 = 1 << 3;
pub const WPE_MOD_BUTTON1: u32 = 1 << 20;
pub const WPE_MOD_BUTTON2: u32 = 1 << 21;
pub const WPE_MOD_BUTTON3: u32 = 1 << 22;
/// `wpe_view_activity_state` (wpe/view-backend.h:189 to 193).
pub const WPE_ACTIVITY_VISIBLE: u32 = 1 << 0;
pub const WPE_ACTIVITY_FOCUSED: u32 = 1 << 1;
pub const WPE_ACTIVITY_IN_WINDOW: u32 = 1 << 2;
/// `WL_SHM_FORMAT_ARGB8888` and `WL_SHM_FORMAT_XRGB8888`
/// (wayland-server-protocol.h:1327 and 1331 of wayland 1.23).
pub const WL_SHM_FORMAT_ARGB8888: u32 = 0;
pub const WL_SHM_FORMAT_XRGB8888: u32 = 1;

/// `struct wpe_input_keyboard_event` (wpe/input.h:64).
#[repr(C)]
pub struct WpeKeyboardEvent {
    pub time: u32,
    pub key_code: u32,
    pub hardware_key_code: u32,
    pub pressed: bool,
    pub modifiers: u32,
}

/// `struct wpe_input_pointer_event` (wpe/input.h:79).
#[repr(C)]
pub struct WpePointerEvent {
    pub type_: c_int,
    pub time: u32,
    pub x: c_int,
    pub y: c_int,
    pub button: u32,
    pub state: u32,
    pub modifiers: u32,
}

/// `struct wpe_input_axis_event` (wpe/input.h:103).
#[repr(C)]
#[derive(Clone, Copy)]
pub struct WpeAxisEvent {
    pub type_: c_int,
    pub time: u32,
    pub x: c_int,
    pub y: c_int,
    pub axis: u32,
    pub value: i32,
    pub modifiers: u32,
}

/// `struct wpe_input_axis_2d_event` (wpe/input.h:113).
#[repr(C)]
#[derive(Clone, Copy)]
pub struct WpeAxis2dEvent {
    pub base: WpeAxisEvent,
    pub x_axis: f64,
    pub y_axis: f64,
}

/// `struct wpe_input_xkb_keymap_entry` (wpe/input-xkb.h:61).
#[repr(C)]
pub struct WpeXkbEntry {
    pub hardware_key_code: u32,
    pub layout: i32,
    pub level: i32,
}

/// `struct wpe_view_backend_exportable_fdo_client`
/// (wpe/view-backend-exportable.h:56): every slot, the reserved ones too.
#[repr(C)]
pub struct FdoClient {
    pub export_buffer_resource: Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>,
    pub export_dmabuf_resource: Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>,
    pub export_shm_buffer: Option<unsafe extern "C" fn(*mut c_void, *mut c_void)>,
    pub reserved0: Option<unsafe extern "C" fn()>,
    pub reserved1: Option<unsafe extern "C" fn()>,
}

/// `struct _WebKitColor` (wpe/WebKitColor.h:32 of WPE 2.48).
#[repr(C)]
pub struct WebKitColor {
    pub red: f64,
    pub green: f64,
    pub blue: f64,
    pub alpha: f64,
}

syms! {
    pub struct WpeFns {
        wpe_loader_init: unsafe extern "C" fn(*const c_char) -> bool;
        wpe_view_backend_dispatch_set_size: unsafe extern "C" fn(*mut c_void, u32, u32);
        wpe_view_backend_dispatch_set_device_scale_factor: unsafe extern "C" fn(*mut c_void, f32);
        wpe_view_backend_add_activity_state: unsafe extern "C" fn(*mut c_void, u32);
        wpe_view_backend_remove_activity_state: unsafe extern "C" fn(*mut c_void, u32);
        wpe_view_backend_dispatch_pointer_event: unsafe extern "C" fn(*mut c_void, *mut WpePointerEvent);
        wpe_view_backend_dispatch_keyboard_event: unsafe extern "C" fn(*mut c_void, *mut WpeKeyboardEvent);
        wpe_view_backend_dispatch_axis_event: unsafe extern "C" fn(*mut c_void, *mut WpeAxisEvent);
        wpe_unicode_to_key_code: unsafe extern "C" fn(u32) -> u32;
        wpe_input_xkb_context_get_default: unsafe extern "C" fn() -> *mut c_void;
        wpe_input_xkb_context_get_entries_for_key_code: unsafe extern "C" fn(*mut c_void, u32, *mut *mut WpeXkbEntry, *mut u32);
    }
}

syms! {
    pub struct FdoFns {
        wpe_fdo_initialize_shm: unsafe extern "C" fn() -> bool;
        wpe_view_backend_exportable_fdo_create: unsafe extern "C" fn(*const FdoClient, *mut c_void, u32, u32) -> *mut c_void;
        wpe_view_backend_exportable_fdo_get_view_backend: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        wpe_view_backend_exportable_fdo_dispatch_frame_complete: unsafe extern "C" fn(*mut c_void);
        wpe_view_backend_exportable_fdo_dispatch_release_shm_exported_buffer: unsafe extern "C" fn(*mut c_void, *mut c_void);
        wpe_view_backend_exportable_fdo_destroy: unsafe extern "C" fn(*mut c_void);
        wpe_fdo_shm_exported_buffer_get_shm_buffer: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
    }
}

syms! {
    pub struct WlFns {
        wl_shm_buffer_begin_access: unsafe extern "C" fn(*mut c_void);
        wl_shm_buffer_end_access: unsafe extern "C" fn(*mut c_void);
        wl_shm_buffer_get_data: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        wl_shm_buffer_get_width: unsafe extern "C" fn(*mut c_void) -> i32;
        wl_shm_buffer_get_height: unsafe extern "C" fn(*mut c_void) -> i32;
        wl_shm_buffer_get_stride: unsafe extern "C" fn(*mut c_void) -> i32;
        wl_shm_buffer_get_format: unsafe extern "C" fn(*mut c_void) -> u32;
    }
}

syms! {
    /// What every WPE WebKit API has with WPE's own types.
    pub struct WkWpeFns {
        webkit_web_view_backend_new: unsafe extern "C" fn(*mut c_void, GDestroyNotify, *mut c_void) -> *mut c_void;
        webkit_web_view_set_background_color: unsafe extern "C" fn(*mut c_void, *const WebKitColor);
        webkit_web_view_set_zoom_level: unsafe extern "C" fn(*mut c_void, f64);
    }
}

syms! {
    /// API 2.0 only.
    pub struct Api2Fns {
        webkit_network_session_new: unsafe extern "C" fn(*const c_char, *const c_char) -> *mut c_void;
        webkit_network_session_set_proxy_settings: unsafe extern "C" fn(*mut c_void, c_int, *mut c_void);
        webkit_web_view_evaluate_javascript: unsafe extern "C" fn(*mut c_void, *const c_char, isize, *const c_char, *const c_char, *mut c_void, GAsyncReadyCallback, *mut c_void);
        webkit_user_content_manager_register_script_message_handler: unsafe extern "C" fn(*mut c_void, *const c_char, *const c_char) -> Gboolean;
    }
}

syms! {
    /// API 1.1 and 1.0 only.
    pub struct Api1Fns {
        webkit_web_context_new_ephemeral: unsafe extern "C" fn() -> *mut c_void;
        webkit_web_context_new_with_website_data_manager: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_website_data_manager_get_type: unsafe extern "C" fn() -> usize;
        webkit_web_context_get_website_data_manager: unsafe extern "C" fn(*mut c_void) -> *mut c_void;
        webkit_website_data_manager_set_network_proxy_settings: unsafe extern "C" fn(*mut c_void, c_int, *mut c_void);
        webkit_web_context_set_sandbox_enabled: unsafe extern "C" fn(*mut c_void, Gboolean);
        webkit_web_view_run_javascript: unsafe extern "C" fn(*mut c_void, *const c_char, *mut c_void, GAsyncReadyCallback, *mut c_void);
        webkit_user_content_manager_register_script_message_handler: unsafe extern "C" fn(*mut c_void, *const c_char) -> Gboolean;
    }
}

/// The API generation of the WPE WebKit found.
pub enum Api {
    Two(Api2Fns),
    One(Api1Fns),
}

/// WPE WebKit and what it runs on.
pub struct Wpe {
    pub wk: WebKit,
    pub wpe: WpeFns,
    pub fdo: FdoFns,
    pub wl: WlFns,
    pub wkw: WkWpeFns,
    pub api: Api,
    /// `2.0`, `1.1` or `1.0`.
    pub api_name: &'static str,
}

// Function addresses only; called on the main thread.
unsafe impl Send for Wpe {}
unsafe impl Sync for Wpe {}

static WPE: OnceLock<Result<Wpe, String>> = OnceLock::new();

/// libwayland-server, opened once for every engine that needs it (WPE's
/// shared memory buffers, WebKitGTK's headless displays).
pub fn wayland_server() -> Result<&'static Lib, String> {
    static WL: OnceLock<Result<Lib, String>> = OnceLock::new();
    WL.get_or_init(|| Lib::open(&["libwayland-server.so.0"], false).map_err(|e| format!("wayland-server is not installed: {e}")))
        .as_ref()
        .map_err(Clone::clone)
}

/// The backend library `wpe_loader_init` gets.
pub const FDO_LIB: &str = "libWPEBackend-fdo-1.0.so.1";

/// The libraries, loaded once; nothing is initialized (that is
/// `wpe_loader_init` and `wpe_fdo_initialize_shm`, at the engine's start).
pub fn load() -> Result<&'static Wpe, String> {
    let r = WPE.get_or_init(|| {
        super::glib::glib().map_err(|e| format!("WPE WebKit is not installed (GLib, which it needs, cannot be loaded: {e})"))?;
        let candidates = [("libWPEWebKit-2.0.so.1", "2.0"), ("libWPEWebKit-1.1.so.0", "1.1"), ("libWPEWebKit-1.0.so.3", "1.0")];
        let mut why = Vec::new();
        let mut found = None;
        for (name, api) in candidates {
            match Lib::open(&[name], false) {
                Ok(l) => {
                    found = Some((l, api));
                    break;
                }
                Err(e) => why.push(e),
            }
        }
        let Some((wk, api_name)) = found else {
            return Err(format!("WPE WebKit is not installed (libWPEWebKit-2.0, -1.1 or -1.0): {}", why.join("; ")));
        };
        let wpe = Lib::open(&["libwpe-1.0.so.1"], false).map_err(|e| format!("libwpe is not installed: {e}"))?;
        let fdo = Lib::open(&[FDO_LIB], false).map_err(|e| format!("WPEBackend-fdo is not installed: {e}"))?;
        if fdo.opt("wpe_fdo_initialize_shm").is_none() || fdo.opt("wpe_fdo_shm_exported_buffer_get_shm_buffer").is_none() {
            return Err("WPEBackend-fdo 1.8 or later is needed (this one has no shared memory export)".into());
        }
        let wl = wayland_server()?;
        let (payload, api) = if api_name == "2.0" { (Payload::Value, Api::Two(Api2Fns::load(&wk)?)) } else { (Payload::Result, Api::One(Api1Fns::load(&wk)?)) };
        Ok(Wpe {
            wk: WebKit::load(&wk, &wk, payload)?,
            wpe: WpeFns::load(&wpe)?,
            fdo: FdoFns::load(&fdo)?,
            wl: WlFns::load(wl)?,
            wkw: WkWpeFns::load(&wk)?,
            api,
            api_name,
        })
    });
    r.as_ref().map_err(Clone::clone)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of, size_of_val};

    unsafe extern "C" fn dummy_activity(_: *mut c_void, _: u32) {}

    /// Sizes and field offsets of the mirrors on a 64-bit target, as the
    /// headers lay them out.
    #[test]
    fn input_and_backend_struct_layouts() {
        assert_eq!(size_of::<*mut c_void>(), 8, "the helper is built for 64-bit targets only");
        assert_eq!(size_of::<WpeKeyboardEvent>(), 20);
        assert_eq!(
            [
                offset_of!(WpeKeyboardEvent, key_code),
                offset_of!(WpeKeyboardEvent, hardware_key_code),
                offset_of!(WpeKeyboardEvent, pressed),
                offset_of!(WpeKeyboardEvent, modifiers),
            ],
            [4, 8, 12, 16]
        );
        assert_eq!(size_of::<WpePointerEvent>(), 28);
        assert_eq!(
            [
                offset_of!(WpePointerEvent, time),
                offset_of!(WpePointerEvent, x),
                offset_of!(WpePointerEvent, y),
                offset_of!(WpePointerEvent, button),
                offset_of!(WpePointerEvent, state),
                offset_of!(WpePointerEvent, modifiers),
            ],
            [4, 8, 12, 16, 20, 24]
        );
        assert_eq!(size_of::<WpeAxisEvent>(), 28);
        assert_eq!([offset_of!(WpeAxisEvent, axis), offset_of!(WpeAxisEvent, value), offset_of!(WpeAxisEvent, modifiers)], [16, 20, 24]);
        assert_eq!(size_of::<WpeAxis2dEvent>(), 48);
        assert_eq!([offset_of!(WpeAxis2dEvent, x_axis), offset_of!(WpeAxis2dEvent, y_axis)], [32, 40]);
        assert_eq!(size_of::<WpeXkbEntry>(), 12);
        assert_eq!([offset_of!(WpeXkbEntry, layout), offset_of!(WpeXkbEntry, level)], [4, 8]);
        assert_eq!(size_of::<FdoClient>(), 40);
        assert_eq!(
            [offset_of!(FdoClient, export_dmabuf_resource), offset_of!(FdoClient, export_shm_buffer), offset_of!(FdoClient, reserved1)],
            [8, 16, 32]
        );
        assert_eq!(size_of::<WebKitColor>(), 32);
        assert_eq!(size_of::<bool>(), 1, "C's bool");
        // wpe_view_backend_add_activity_state and its removal take the
        // backend and a uint32_t mask (wpe/view-backend.h:196 to 200).
        let add: unsafe extern "C" fn(*mut c_void, u32) = dummy_activity;
        let remove: unsafe extern "C" fn(*mut c_void, u32) = dummy_activity;
        assert_eq!(size_of_val(&add), size_of_val(&remove));
        assert_eq!(size_of::<u32>(), 4, "the activity mask is a uint32_t");
    }

    #[test]
    fn enum_values_are_the_headers() {
        assert_eq!((WPE_POINTER_MOTION, WPE_POINTER_BUTTON), (1, 2));
        assert_eq!((WPE_AXIS_MOTION_SMOOTH, WPE_AXIS_MASK_2D), (2, 65_536));
        assert_eq!((WPE_MOD_CONTROL, WPE_MOD_SHIFT, WPE_MOD_ALT, WPE_MOD_META), (1, 2, 4, 8));
        assert_eq!((WPE_MOD_BUTTON1, WPE_MOD_BUTTON2, WPE_MOD_BUTTON3), (1 << 20, 1 << 21, 1 << 22));
        assert_eq!((WPE_ACTIVITY_VISIBLE, WPE_ACTIVITY_FOCUSED, WPE_ACTIVITY_IN_WINDOW), (1, 2, 4));
        assert_eq!((WL_SHM_FORMAT_ARGB8888, WL_SHM_FORMAT_XRGB8888), (0, 1));
        assert_eq!((super::super::glib::WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, super::super::glib::WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START), (0, 0));
        assert_eq!((super::super::glib::WEBKIT_LOAD_STARTED, super::super::glib::WEBKIT_LOAD_FINISHED), (0, 3));
        assert_eq!(
            (
                super::super::glib::WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION,
                super::super::glib::WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION,
                super::super::glib::WEBKIT_POLICY_DECISION_TYPE_RESPONSE
            ),
            (0, 1, 2)
        );
    }
}
