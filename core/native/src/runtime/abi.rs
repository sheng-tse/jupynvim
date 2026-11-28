//! The C ABI types and constants of `include/jupynvim.h`, and the result
//! buffers handed to the caller.
//!
//! Every value here mirrors the header. Adding a constant or a function bumps
//! [`ABI_MINOR`] (1.3 added the frame reader, `jnv_frames_*`, and the text
//! store, `jnv_text_*`, with job kind 1538); changing or removing one bumps
//! [`ABI_MAJOR`].

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use crate::web::store::Frame;

/// ABI major version: a loader requires an equal major.
pub const ABI_MAJOR: u32 = 1;
/// ABI minor version: a loader requires at least the minor it was built for.
/// 4 added the web engine's functions, kinds and ops; 5 the image kinds
/// (1280 to 1289).
pub const ABI_MINOR: u32 = 5;

// Status codes (`int32_t`), returned by functions and in `jnv_done.status`.
/// Success.
pub const OK: i32 = 0;
/// The job failed; the result holds the message.
pub const ERR: i32 = 1;
/// The job panicked; the result holds the panic message.
pub const PANIC: i32 = 2;
/// The job was cancelled; the result holds "cancelled".
pub const CANCELLED: i32 = 3;
/// An argument is invalid (NULL handle, NULL data with a length, bad flags).
pub const EINVAL: i32 = 4;
/// The job kind is not supported by this library.
pub const EKIND: i32 = 5;
/// The context is closed.
pub const ESHUTDOWN: i32 = 6;
/// No queued or running job has that id.
pub const ENOJOB: i32 = 7;

// Submit flags: a priority in the low two bits, plus option bits.
/// Work for what is on screen now; runs first.
pub const PRIO_VISIBLE: u32 = 0;
/// The default lane.
pub const PRIO_NORMAL: u32 = 1;
/// Work nobody waits for; runs last.
pub const PRIO_BACKGROUND: u32 = 2;
/// Copy the input during `jnv_submit` instead of reading it in place.
pub const FLAG_COPY: u32 = 256;
/// The bits of the flags that hold the priority (not part of the header).
pub const PRIO_MASK: u32 = 3;

// Job kinds. 0x0001 to 0x00ff are the diagnostics in `jobs`, 0x0500 to
// 0x0509 the images' (ABI 1.5), 0x0600 to 0x0602 the output text builder's
// (ABI 1.2, and 0x0602 in 1.3), 0x0800 to 0x08ff the palette's (ABI 1.1).
/// No work, no result.
pub const KIND_NOP: u32 = 1;
/// A copy of the input.
pub const KIND_ECHO: u32 = 2;
/// The wrapping u64 sum of the input bytes, little endian.
pub const KIND_BYTESUM: u32 = 3;
/// The address the job read its input from, u64 little endian.
pub const KIND_PTR: u32 = 4;
/// Sleep for a u32 little endian number of milliseconds, honoring cancel.
pub const KIND_SLEEP: u32 = 5;
/// Panic with the input in the message.
pub const KIND_PANIC: u32 = 6;
/// n bytes (u64 little endian input) where byte i is i % 251.
pub const KIND_FILL: u32 = 7;
/// Look at an image: format, size, frames, loops, hash (see `image::wire`).
pub const KIND_IMAGE_PROBE: u32 = 1280;
/// Decode, scale and write an image for the terminal, or as text runs.
pub const KIND_IMAGE_PREPARE: u32 = 1281;
/// Remove shared-memory objects by name; the answer counts the ones that existed.
pub const KIND_IMAGE_UNLINK: u32 = 1282;
/// Make a three-byte shared-memory object and the escape that asks the
/// terminal to read it.
pub const KIND_IMAGE_QUERY: u32 = 1283;
/// `ESC P tmux ; <input with every ESC doubled> ESC \`.
pub const KIND_TMUX_WRAP: u32 = 1284;
/// The rows, columns and pixel size of the terminal a process is attached to.
pub const KIND_TTY_SIZE: u32 = 1285;
/// Standard base64 of the input.
pub const KIND_B64_ENCODE: u32 = 1286;
/// How many of the library's own shared-memory names still exist: the
/// request is the names of IMAGE_UNLINK, nothing is removed, the answer is a
/// u32 count. A terminal that read an object unlinked it, so a name that is
/// gone was read.
pub const KIND_IMAGE_SHM_STAT: u32 = 1287;
/// The device scale of the display a process's window is on: a u32 pid in,
/// a u16 scale times 100 out (see `image::display`); 100 where it is not asked.
pub const KIND_DISPLAY_SCALE: u32 = 1288;
/// A folder whose font faces join the ones SVG text is drawn with: a UTF-8 absolute path in, a u32 count of
/// the font files in it out. The faces are read by the next job that needs the fonts, on its worker.
pub const KIND_FONT_DIR: u32 = 1289;
/// Output text: text in, the doc of `outtext` out (rows with their color
/// spans, escape sequences and carriage returns resolved).
pub const KIND_OUTTEXT: u32 = 1536;
/// Output text, only the rows a capped output shows: a request that points
/// at the caller's text in, the window doc of `outtext::window` out. The text
/// stays with the caller while the job can read it (a call: until it
/// returns; a submit, with or without `JNV_FLAG_COPY`, which copies the
/// request only: until the completion is polled).
pub const KIND_OUTTEXT_WINDOW: u32 = 1537;
/// Output text over a growing store: a request that points at a `jnv_text`
/// (a store the caller appends to) and a length in, the window doc of
/// `outtext::store` out, the doc kind 1537 gives over the store's first
/// `len` bytes. The store stays with the caller until the job's completion
/// is polled; appends while the job runs are allowed.
pub const KIND_OUTTEXT_STORE_WINDOW: u32 = 1538;
/// Derive the palette's color tokens from a colorscheme's highlight groups
/// (text in, text out; see `palette::wire`).
pub const KIND_PALETTE: u32 = 2048;
/// The highlight groups the palette rules read and the token names, as text.
pub const KIND_PALETTE_SCHEMA: u32 = 2049;
/// `#rrggbb #rrggbb [target]` in; out, the first color if it reads on the
/// second at the target contrast, else the palette's text or canvas color.
pub const KIND_PALETTE_READABLE: u32 = 2050;


// Selectors of `jnv_sizeof`.
/// `jnv_sizeof(SIZEOF_BUF)` is the size of [`JnvBuf`].
pub const SIZEOF_BUF: u32 = 1;
/// `jnv_sizeof(SIZEOF_DONE)` is the size of [`JnvDone`].
pub const SIZEOF_DONE: u32 = 2;

// Web engine completion kinds (range 0x0900, ABI 1.4). They are never pool jobs:
// `jnv_kind_supported` answers 0 for them.
/// The completion of a `jnv_web_send` request: its reply or error JSON.
pub const KIND_WEB: u32 = 2304;
/// A web engine event (job 0): the engine's state or a view's frame,
/// message or loss.
pub const KIND_WEB_EVENT: u32 = 2305;

// `jnv_web_send` ops: the wire protocol's request ops (`web::proto`).
/// Render a document to one frame.
pub const WEB_RENDER: u32 = 2;
/// Open a live view (the caller chooses its id).
pub const WEB_VIEW_OPEN: u32 = 3;
/// Load another document into a live view.
pub const WEB_VIEW_LOAD: u32 = 4;
/// Resize a live view.
pub const WEB_VIEW_RESIZE: u32 = 5;
/// Send an input event to a live view.
pub const WEB_VIEW_INPUT: u32 = 6;
/// Post a JSON value to a live view's page.
pub const WEB_VIEW_POST: u32 = 7;
/// Run a script in a live view's page.
pub const WEB_VIEW_EVAL: u32 = 8;
/// Capture a part of a live view.
pub const WEB_VIEW_CAPTURE: u32 = 9;
/// Show or hide a live view.
pub const WEB_VIEW_VISIBLE: u32 = 10;
/// Close a live view.
pub const WEB_VIEW_CLOSE: u32 = 11;
/// Ask the helper's main loop for a sign of life.
pub const WEB_PING: u32 = 13;
/// The helper's diagnostics.
pub const WEB_DEBUG: u32 = 15;
/// `jnv_web_send` flag: a RENDER the library may answer from its frame
/// cache (the wire protocol's `F_CACHE`).
pub const WEB_CACHE: u32 = 4;

/// Every enum name and value of the header, in header order.
pub const C_CONSTANTS: &[(&str, i64)] = &[
    ("JNV_OK", OK as i64),
    ("JNV_ERR", ERR as i64),
    ("JNV_PANIC", PANIC as i64),
    ("JNV_CANCELLED", CANCELLED as i64),
    ("JNV_EINVAL", EINVAL as i64),
    ("JNV_EKIND", EKIND as i64),
    ("JNV_ESHUTDOWN", ESHUTDOWN as i64),
    ("JNV_ENOJOB", ENOJOB as i64),
    ("JNV_PRIO_VISIBLE", PRIO_VISIBLE as i64),
    ("JNV_PRIO_NORMAL", PRIO_NORMAL as i64),
    ("JNV_PRIO_BACKGROUND", PRIO_BACKGROUND as i64),
    ("JNV_FLAG_COPY", FLAG_COPY as i64),
    ("JNV_KIND_NOP", KIND_NOP as i64),
    ("JNV_KIND_ECHO", KIND_ECHO as i64),
    ("JNV_KIND_BYTESUM", KIND_BYTESUM as i64),
    ("JNV_KIND_PTR", KIND_PTR as i64),
    ("JNV_KIND_SLEEP", KIND_SLEEP as i64),
    ("JNV_KIND_PANIC", KIND_PANIC as i64),
    ("JNV_KIND_FILL", KIND_FILL as i64),
    ("JNV_KIND_IMAGE_PROBE", KIND_IMAGE_PROBE as i64),
    ("JNV_KIND_IMAGE_PREPARE", KIND_IMAGE_PREPARE as i64),
    ("JNV_KIND_IMAGE_UNLINK", KIND_IMAGE_UNLINK as i64),
    ("JNV_KIND_IMAGE_QUERY", KIND_IMAGE_QUERY as i64),
    ("JNV_KIND_TMUX_WRAP", KIND_TMUX_WRAP as i64),
    ("JNV_KIND_TTY_SIZE", KIND_TTY_SIZE as i64),
    ("JNV_KIND_B64_ENCODE", KIND_B64_ENCODE as i64),
    ("JNV_KIND_IMAGE_SHM_STAT", KIND_IMAGE_SHM_STAT as i64),
    ("JNV_KIND_DISPLAY_SCALE", KIND_DISPLAY_SCALE as i64),
    ("JNV_KIND_FONT_DIR", KIND_FONT_DIR as i64),
    ("JNV_KIND_OUTTEXT", KIND_OUTTEXT as i64),
    ("JNV_KIND_OUTTEXT_WINDOW", KIND_OUTTEXT_WINDOW as i64),
    ("JNV_KIND_OUTTEXT_STORE_WINDOW", KIND_OUTTEXT_STORE_WINDOW as i64),
    ("JNV_KIND_PALETTE", KIND_PALETTE as i64),
    ("JNV_KIND_PALETTE_SCHEMA", KIND_PALETTE_SCHEMA as i64),
    ("JNV_KIND_PALETTE_READABLE", KIND_PALETTE_READABLE as i64),
    ("JNV_SIZEOF_BUF", SIZEOF_BUF as i64),
    ("JNV_SIZEOF_DONE", SIZEOF_DONE as i64),
    ("JNV_KIND_WEB", KIND_WEB as i64),
    ("JNV_KIND_WEB_EVENT", KIND_WEB_EVENT as i64),
    ("JNV_WEB_RENDER", WEB_RENDER as i64),
    ("JNV_WEB_VIEW_OPEN", WEB_VIEW_OPEN as i64),
    ("JNV_WEB_VIEW_LOAD", WEB_VIEW_LOAD as i64),
    ("JNV_WEB_VIEW_RESIZE", WEB_VIEW_RESIZE as i64),
    ("JNV_WEB_VIEW_INPUT", WEB_VIEW_INPUT as i64),
    ("JNV_WEB_VIEW_POST", WEB_VIEW_POST as i64),
    ("JNV_WEB_VIEW_EVAL", WEB_VIEW_EVAL as i64),
    ("JNV_WEB_VIEW_CAPTURE", WEB_VIEW_CAPTURE as i64),
    ("JNV_WEB_VIEW_VISIBLE", WEB_VIEW_VISIBLE as i64),
    ("JNV_WEB_VIEW_CLOSE", WEB_VIEW_CLOSE as i64),
    ("JNV_WEB_PING", WEB_PING as i64),
    ("JNV_WEB_DEBUG", WEB_DEBUG as i64),
    ("JNV_WEB_CACHE", WEB_CACHE as i64),
];

/// `jnv_buf`: bytes owned by the library until the caller frees them with
/// `jnv_buf_free`.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct JnvBuf {
    pub ptr: *const u8,
    pub len: usize,
}

/// `jnv_done`: one completion returned by `jnv_poll`. `result` is NULL when
/// the job has no result; otherwise the caller owns it.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct JnvDone {
    pub job: u64,
    pub kind: u32,
    pub status: i32,
    pub result: *mut JnvBuf,
}

/// The allocation behind every [`JnvBuf`] pointer. `head` comes first, so a
/// pointer to an `OwnedBuf` is a valid pointer to its `JnvBuf`. A Vec is
/// kept whole (no `into_boxed_slice`), so handing over a result never
/// shrinks or copies it; a frame is its shared memory mapping, read in
/// place, kept mapped by the buffer's reference however the frame store
/// evicts it or the context closes.
#[repr(C)]
pub(crate) struct OwnedBuf {
    head: JnvBuf,
    // Never read: it owns the bytes `head` points at and frees them on drop.
    #[allow(dead_code)]
    data: Backing,
}

/// What a buffer's bytes live in.
#[allow(dead_code)]
enum Backing {
    Vec(Vec<u8>),
    Map(Arc<Frame>),
}

static LIVE: AtomicU64 = AtomicU64::new(0);

/// Hand a Vec to the caller as a `jnv_buf`. Never returns NULL; an empty Vec
/// gives a dangling, non-null, never read pointer with length 0.
pub fn buf_from_vec(data: Vec<u8>) -> *mut JnvBuf {
    let head = JnvBuf { ptr: data.as_ptr(), len: data.len() };
    let p = Box::into_raw(Box::new(OwnedBuf { head, data: Backing::Vec(data) })) as *mut JnvBuf;
    LIVE.fetch_add(1, Ordering::Relaxed);
    p
}

/// Hand a frame's pixels to the caller as a `jnv_buf`, read in place: the
/// buffer holds a reference to the frame, so its mapping stays until the
/// buffer is freed. Never returns NULL.
pub fn buf_from_frame(frame: Arc<Frame>) -> *mut JnvBuf {
    let px = frame.pixels();
    let head = JnvBuf { ptr: px.as_ptr(), len: px.len() };
    let p = Box::into_raw(Box::new(OwnedBuf { head, data: Backing::Map(frame) })) as *mut JnvBuf;
    LIVE.fetch_add(1, Ordering::Relaxed);
    p
}

/// Free a buffer made by [`buf_from_vec`] or [`buf_from_frame`]. NULL is a
/// no-op.
///
/// # Safety
/// `p` is NULL or a pointer returned by [`buf_from_vec`] or
/// [`buf_from_frame`] that was not freed.
pub unsafe fn buf_free(p: *mut JnvBuf) {
    if p.is_null() {
        return;
    }
    drop(Box::from_raw(p as *mut OwnedBuf));
    LIVE.fetch_sub(1, Ordering::Relaxed);
}

/// A buffer holding an error message.
pub fn error_buf(msg: &str) -> *mut JnvBuf {
    buf_from_vec(msg.as_bytes().to_vec())
}

/// Buffers handed out and not yet freed, process wide.
pub fn live() -> u64 {
    LIVE.load(Ordering::Relaxed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};
    use std::ptr::null_mut;
    use std::sync::Mutex;

    // The live-buffer counter is process wide; tests that read it run one at a time.
    static LIVE_LOCK: Mutex<()> = Mutex::new(());

    fn lock() -> std::sync::MutexGuard<'static, ()> {
        LIVE_LOCK.lock().unwrap_or_else(|e| e.into_inner())
    }

    #[test]
    fn struct_layout_matches_the_header() {
        assert_eq!(size_of::<JnvBuf>(), 16);
        assert_eq!(size_of::<JnvDone>(), 24);
        assert_eq!(offset_of!(JnvBuf, ptr), 0);
        assert_eq!(offset_of!(JnvBuf, len), 8);
        assert_eq!(offset_of!(JnvDone, job), 0);
        assert_eq!(offset_of!(JnvDone, kind), 8);
        assert_eq!(offset_of!(JnvDone, status), 12);
        assert_eq!(offset_of!(JnvDone, result), 16);
        assert_eq!(offset_of!(OwnedBuf, head), 0);
    }

    #[test]
    fn abi_version_is_one_five() {
        assert_eq!(ABI_MAJOR, 1);
        assert_eq!(ABI_MINOR, 5);
    }

    #[test]
    fn c_constants_list_every_header_enum() {
        let expected: &[(&str, i64)] = &[
            ("JNV_OK", OK as i64),
            ("JNV_ERR", ERR as i64),
            ("JNV_PANIC", PANIC as i64),
            ("JNV_CANCELLED", CANCELLED as i64),
            ("JNV_EINVAL", EINVAL as i64),
            ("JNV_EKIND", EKIND as i64),
            ("JNV_ESHUTDOWN", ESHUTDOWN as i64),
            ("JNV_ENOJOB", ENOJOB as i64),
            ("JNV_PRIO_VISIBLE", PRIO_VISIBLE as i64),
            ("JNV_PRIO_NORMAL", PRIO_NORMAL as i64),
            ("JNV_PRIO_BACKGROUND", PRIO_BACKGROUND as i64),
            ("JNV_FLAG_COPY", FLAG_COPY as i64),
            ("JNV_KIND_NOP", KIND_NOP as i64),
            ("JNV_KIND_ECHO", KIND_ECHO as i64),
            ("JNV_KIND_BYTESUM", KIND_BYTESUM as i64),
            ("JNV_KIND_PTR", KIND_PTR as i64),
            ("JNV_KIND_SLEEP", KIND_SLEEP as i64),
            ("JNV_KIND_PANIC", KIND_PANIC as i64),
            ("JNV_KIND_FILL", KIND_FILL as i64),
            ("JNV_KIND_IMAGE_PROBE", KIND_IMAGE_PROBE as i64),
            ("JNV_KIND_IMAGE_PREPARE", KIND_IMAGE_PREPARE as i64),
            ("JNV_KIND_IMAGE_UNLINK", KIND_IMAGE_UNLINK as i64),
            ("JNV_KIND_IMAGE_QUERY", KIND_IMAGE_QUERY as i64),
            ("JNV_KIND_TMUX_WRAP", KIND_TMUX_WRAP as i64),
            ("JNV_KIND_TTY_SIZE", KIND_TTY_SIZE as i64),
            ("JNV_KIND_B64_ENCODE", KIND_B64_ENCODE as i64),
            ("JNV_KIND_IMAGE_SHM_STAT", KIND_IMAGE_SHM_STAT as i64),
            ("JNV_KIND_DISPLAY_SCALE", KIND_DISPLAY_SCALE as i64),
            ("JNV_KIND_FONT_DIR", KIND_FONT_DIR as i64),
            ("JNV_KIND_OUTTEXT", KIND_OUTTEXT as i64),
            ("JNV_KIND_OUTTEXT_WINDOW", KIND_OUTTEXT_WINDOW as i64),
            ("JNV_KIND_OUTTEXT_STORE_WINDOW", KIND_OUTTEXT_STORE_WINDOW as i64),
            ("JNV_KIND_PALETTE", KIND_PALETTE as i64),
            ("JNV_KIND_PALETTE_SCHEMA", KIND_PALETTE_SCHEMA as i64),
            ("JNV_KIND_PALETTE_READABLE", KIND_PALETTE_READABLE as i64),
            ("JNV_SIZEOF_BUF", SIZEOF_BUF as i64),
            ("JNV_SIZEOF_DONE", SIZEOF_DONE as i64),
            ("JNV_KIND_WEB", KIND_WEB as i64),
            ("JNV_KIND_WEB_EVENT", KIND_WEB_EVENT as i64),
            ("JNV_WEB_RENDER", WEB_RENDER as i64),
            ("JNV_WEB_VIEW_OPEN", WEB_VIEW_OPEN as i64),
            ("JNV_WEB_VIEW_LOAD", WEB_VIEW_LOAD as i64),
            ("JNV_WEB_VIEW_RESIZE", WEB_VIEW_RESIZE as i64),
            ("JNV_WEB_VIEW_INPUT", WEB_VIEW_INPUT as i64),
            ("JNV_WEB_VIEW_POST", WEB_VIEW_POST as i64),
            ("JNV_WEB_VIEW_EVAL", WEB_VIEW_EVAL as i64),
            ("JNV_WEB_VIEW_CAPTURE", WEB_VIEW_CAPTURE as i64),
            ("JNV_WEB_VIEW_VISIBLE", WEB_VIEW_VISIBLE as i64),
            ("JNV_WEB_VIEW_CLOSE", WEB_VIEW_CLOSE as i64),
            ("JNV_WEB_PING", WEB_PING as i64),
            ("JNV_WEB_DEBUG", WEB_DEBUG as i64),
            ("JNV_WEB_CACHE", WEB_CACHE as i64),
        ];
        assert_eq!(C_CONSTANTS, expected);
        // The values the header spells out.
        let values: Vec<i64> = C_CONSTANTS.iter().map(|c| c.1).collect();
        assert_eq!(
            values,
            vec![
                0, 1, 2, 3, 4, 5, 6, 7, 0, 1, 2, 256, 1, 2, 3, 4, 5, 6, 7, 1280, 1281, 1282, 1283, 1284, 1285, 1286,
                1287, 1288, 1289, 1536, 1537, 1538, 2048, 2049, 2050, 1, 2, 2304, 2305, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11,
                13, 15, 4
            ]
        );
        // The web ops are the wire protocol's request ops, and the cache
        // flag is its F_CACHE.
        use crate::web::proto;
        let ops = [
            (WEB_RENDER, proto::RENDER),
            (WEB_VIEW_OPEN, proto::VIEW_OPEN),
            (WEB_VIEW_LOAD, proto::VIEW_LOAD),
            (WEB_VIEW_RESIZE, proto::VIEW_RESIZE),
            (WEB_VIEW_INPUT, proto::VIEW_INPUT),
            (WEB_VIEW_POST, proto::VIEW_POST),
            (WEB_VIEW_EVAL, proto::VIEW_EVAL),
            (WEB_VIEW_CAPTURE, proto::VIEW_CAPTURE),
            (WEB_VIEW_VISIBLE, proto::VIEW_VISIBLE),
            (WEB_VIEW_CLOSE, proto::VIEW_CLOSE),
            (WEB_PING, proto::PING),
            (WEB_DEBUG, proto::DEBUG),
        ];
        for (abi, wire) in ops {
            assert_eq!(abi, wire as u32);
        }
        assert_eq!(WEB_CACHE, proto::F_CACHE as u32);
        let mut names: Vec<&str> = C_CONSTANTS.iter().map(|c| c.0).collect();
        names.sort_unstable();
        names.dedup();
        assert_eq!(names.len(), C_CONSTANTS.len(), "duplicate names");
        assert_eq!(PRIO_MASK, 3);
    }

    #[test]
    fn buffer_round_trip_keeps_bytes_and_counts_live() {
        let _g = lock();
        let base = live();
        let mut v = Vec::with_capacity(100);
        v.extend_from_slice(&[1u8, 0, 255]);
        let data_ptr = v.as_ptr();
        let p = buf_from_vec(v);
        assert!(!p.is_null());
        assert_eq!(live(), base + 1);
        unsafe {
            assert_eq!((*p).len, 3);
            // The Vec is kept as is: no shrink, no copy.
            assert_eq!((*p).ptr, data_ptr);
            assert_eq!(std::slice::from_raw_parts((*p).ptr, (*p).len), &[1u8, 0, 255]);
            buf_free(p);
        }
        assert_eq!(live(), base);
        unsafe { buf_free(null_mut()) };
        assert_eq!(live(), base);
    }

    #[test]
    fn empty_vec_gives_a_non_null_pointer() {
        let _g = lock();
        let base = live();
        let p = buf_from_vec(Vec::new());
        assert!(!p.is_null());
        unsafe {
            assert!(!(*p).ptr.is_null());
            assert_eq!((*p).len, 0);
        }
        assert_eq!(live(), base + 1);
        unsafe { buf_free(p) };
        assert_eq!(live(), base);
    }

    #[test]
    fn error_buf_holds_the_message() {
        let _g = lock();
        let base = live();
        let p = error_buf("unknown kind 9");
        unsafe {
            assert_eq!(
                std::slice::from_raw_parts((*p).ptr, (*p).len),
                b"unknown kind 9"
            );
            buf_free(p);
        }
        assert_eq!(live(), base);
    }

    #[test]
    fn a_frame_buffer_reads_the_mapping_in_place_and_keeps_it_alive() {
        use crate::web::{shm, store::Frame};
        use std::sync::Arc;
        let _g = lock();
        let base = live();
        let mut m = shm::create(3 * 2 * 4).unwrap();
        for (i, b) in m.as_mut_slice().iter_mut().enumerate() {
            *b = i as u8;
        }
        let (_fd, map) = m.freeze().unwrap();
        let f = Arc::new(Frame { id: 9, view: 0, width: 3, height: 2, stride: 12, png: false, map });
        let p = buf_from_frame(f.clone());
        assert_eq!(live(), base + 1);
        assert_eq!(Arc::strong_count(&f), 2, "the buffer holds the frame");
        unsafe {
            assert_eq!((*p).ptr, f.pixels().as_ptr(), "no copy");
            assert_eq!((*p).len, 24);
            assert_eq!(std::slice::from_raw_parts((*p).ptr, (*p).len), (0..24u8).collect::<Vec<_>>().as_slice());
        }
        drop(f.clone());
        let weak = Arc::downgrade(&f);
        drop(f);
        assert!(weak.upgrade().is_some(), "alive while the buffer is");
        unsafe { buf_free(p) };
        assert!(weak.upgrade().is_none(), "freed with the buffer");
        assert_eq!(live(), base);
    }

    #[test]
    fn many_buffers_balance() {
        let _g = lock();
        let base = live();
        let ps: Vec<*mut JnvBuf> = (0..1000).map(|i| buf_from_vec(vec![i as u8; i])).collect();
        assert_eq!(live(), base + 1000);
        for (i, p) in ps.into_iter().enumerate() {
            unsafe {
                assert_eq!((*p).len, i);
                buf_free(p);
            }
        }
        assert_eq!(live(), base);
    }
}
