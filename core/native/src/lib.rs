//! libjupynvim: the in-process library of jupynvim. Neovim loads it through
//! LuaJIT's FFI and calls the small C ABI of `include/jupynvim.h`, so Rust
//! computes and Lua only paints. Threads: every function is called from one
//! thread (Neovim's main thread); submitted jobs run on the library's own
//! worker threads, and a finished batch writes one byte to the wake fd
//! (coalesced however many jobs finish) so the caller knows to collect the
//! results with `jnv_poll`. Memory: every `jnv_buf` the library hands out
//! belongs to the caller until it calls `jnv_buf_free`; input passed to a
//! submit without the copy flag, and a web request's head and body, are
//! read in place and stay the caller's. The
//! library never writes to stdout or stderr and never unwinds into the
//! caller: a panic is caught and becomes a status with its message.
//!
//! The exports below are the header's functions, one each, in header order.
//! Each body runs inside [`runtime::panic::guard`] and answers a safe default (NULL,
//! 0, -1 or `JNV_PANIC`) should anything inside panic. A NULL context is
//! accepted everywhere: `jnv_wake_fd` -1, `jnv_workers` 0, `jnv_close` does
//! nothing, `jnv_call`, `jnv_submit`, `jnv_cancel` and the `jnv_web_*`
//! functions `JNV_EINVAL`, `jnv_poll` 0. A context pointer after `jnv_close` is
//! freed memory and is never passed again. The frame reader (`jnv_frames_*`,
//! [`rpc::Frames`]) is a handle of its own, not a job: it needs no context,
//! runs on the caller's thread and answers -1 for a NULL handle or a NULL out
//! pointer. The text store (`jnv_text_*`, [`outtext::store::Text`]) is a handle
//! of its own too: the caller appends to it on its thread, and window jobs of
//! kind 1538 (`JNV_KIND_OUTTEXT_STORE_WINDOW`) read it on the workers.
//!
//! The web engine (`jnv_web_*`, [`web::client`]) is made by a context's
//! first valid `jnv_web_config`; until then its state is `unconfigured`.

pub mod image;
pub mod mathgrammar;
pub mod outtext;
pub mod palette;
pub mod rpc;
pub mod runtime;
pub mod web;

use std::ffi::c_char;
use std::os::fd::{IntoRawFd, OwnedFd};
use std::ptr::{null, null_mut};
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;

/// Counts the heap each thread grows by, for the SVG guard (see `image::budget`).
#[global_allocator]
static ALLOC: image::budget::Counting = image::budget::Counting;

use outtext::store::{Text, Tuning};
use rpc::Frames;
use runtime::abi::{JnvBuf, JnvDone, CANCELLED, EINVAL, EKIND, ENOJOB, ERR, OK, PANIC, SIZEOF_BUF, SIZEOF_DONE};
use runtime::jobs::{JobCx, JobErr};
use runtime::panic::guard;
use runtime::pool::{lock, Pool};
use web::client::{Config, WebClient};

/// `jnv_ctx`: a worker pool, the wake socket's read end until the caller
/// takes it with `jnv_wake_fd` (closed with the context otherwise), and
/// the web client once configured.
pub struct JnvCtx {
    pool: Pool,
    wake_fd: Mutex<Option<OwnedFd>>,
    web: Mutex<Option<WebClient>>,
}

/// The bytes at `p` for `len`, copied: an empty Vec for NULL with length
/// 0, `None` for NULL with a length or a copy that cannot be allocated
/// (refused, never an abort of the host).
///
/// # Safety
/// `p` is NULL or valid for `len` bytes during the call.
unsafe fn copy_in(p: *const c_char, len: usize) -> Option<Vec<u8>> {
    if p.is_null() {
        return (len == 0).then(Vec::new);
    }
    let mut v = Vec::new();
    v.try_reserve_exact(len).ok()?;
    // SAFETY: non-null and valid for len bytes (the caller's contract).
    v.extend_from_slice(unsafe { std::slice::from_raw_parts(p as *const u8, len) });
    Some(v)
}

/// The library's version, NUL-terminated for C; one address for the life
/// of the process.
static VERSION: &str = concat!(env!("CARGO_PKG_VERSION"), "\0");

/// `(major << 16) | minor`: ABI 1.5.
#[no_mangle]
pub extern "C" fn jnv_abi_version() -> u32 {
    guard(|| (runtime::abi::ABI_MAJOR << 16) | runtime::abi::ABI_MINOR).unwrap_or(0)
}

/// The library's version (the plugin's), a static NUL-terminated string.
#[no_mangle]
pub extern "C" fn jnv_version() -> *const c_char {
    guard(|| VERSION.as_ptr() as *const c_char).unwrap_or(null())
}

/// The size of `jnv_buf` (`JNV_SIZEOF_BUF`) or `jnv_done`
/// (`JNV_SIZEOF_DONE`) as this library lays them out; 0 for anything else.
#[no_mangle]
pub extern "C" fn jnv_sizeof(which: u32) -> usize {
    guard(|| match which {
        SIZEOF_BUF => std::mem::size_of::<JnvBuf>(),
        SIZEOF_DONE => std::mem::size_of::<JnvDone>(),
        _ => 0,
    })
    .unwrap_or(0)
}

/// 1 when this library runs `kind`, else 0.
#[no_mangle]
pub extern "C" fn jnv_kind_supported(kind: u32) -> i32 {
    guard(|| runtime::jobs::supported(kind) as i32).unwrap_or(0)
}

/// Buffers handed out and not yet freed, process wide.
#[no_mangle]
pub extern "C" fn jnv_live_buffers() -> u64 {
    guard(runtime::abi::live).unwrap_or(0)
}

/// Free a buffer the library returned. NULL does nothing.
///
/// # Safety
/// `buf` is NULL or a buffer from this library that was not freed yet.
#[no_mangle]
pub unsafe extern "C" fn jnv_buf_free(buf: *mut JnvBuf) {
    // SAFETY: the caller's contract above.
    let _ = guard(|| unsafe { runtime::abi::buf_free(buf) });
}

/// Open a context with `workers` worker threads (0: automatic, 1 to 64
/// exact). `*err` is set to NULL first; on failure returns NULL and, when
/// `err` is not NULL, puts a message buffer in `*err`.
///
/// # Safety
/// `err` is NULL or valid for one pointer write.
#[no_mangle]
pub unsafe extern "C" fn jnv_open(workers: u32, err: *mut *mut JnvBuf) -> *mut JnvCtx {
    let r = guard(|| {
        if !err.is_null() {
            // SAFETY: valid for a write (the caller's contract).
            unsafe { *err = null_mut() };
        }
        match Pool::new(workers) {
            Ok((pool, fd)) => Ok(Box::into_raw(Box::new(JnvCtx {
                pool,
                wake_fd: Mutex::new(Some(fd)),
                web: Mutex::new(None),
            }))),
            Err(e) => Err(format!("cannot start the worker pool: {e}")),
        }
    });
    match r {
        Ok(Ok(ctx)) => ctx,
        Ok(Err(msg)) | Err(msg) => {
            if !err.is_null() {
                // SAFETY: as above.
                unsafe { *err = runtime::abi::error_buf(&msg) };
            }
            null_mut()
        }
    }
}

/// Hand the wake socket's read end (close-on-exec) to the caller, who
/// watches it and closes it. The first call returns it, later calls -1.
///
/// # Safety
/// `ctx` is NULL or an open context.
#[no_mangle]
pub unsafe extern "C" fn jnv_wake_fd(ctx: *mut JnvCtx) -> i32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return -1 };
        lock(&c.wake_fd).take().map(IntoRawFd::into_raw_fd).unwrap_or(-1)
    })
    .unwrap_or(-1)
}

/// The number of worker threads.
///
/// # Safety
/// `ctx` is NULL or an open context.
#[no_mangle]
pub unsafe extern "C" fn jnv_workers(ctx: *const JnvCtx) -> u32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        unsafe { ctx.as_ref() }.map(|c| c.pool.workers() as u32).unwrap_or(0)
    })
    .unwrap_or(0)
}

/// Close a context without waiting: the web engine is shut down first (its
/// helper's connection ends and it exits by itself), then queued jobs are
/// dropped without completions, running jobs are told to stop, idle
/// workers exit, the wake socket's write end is closed and the handle is
/// freed. NULL does nothing.
///
/// # Safety
/// `ctx` is NULL or an open context, which is never used again.
#[no_mangle]
pub unsafe extern "C" fn jnv_close(ctx: *mut JnvCtx) {
    let _ = guard(|| {
        if ctx.is_null() {
            return;
        }
        // SAFETY: a handle from jnv_open, closed once (the caller's contract).
        let c = unsafe { Box::from_raw(ctx) };
        if let Some(w) = lock(&c.web).take() {
            w.shutdown();
        }
        c.pool.close();
        drop(c);
    });
}

/// Run `kind` on the calling thread (bounded work only). `*out` is set to
/// NULL first; the result or an error message goes to `*out` (dropped when
/// `out` is NULL). Returns the job's status; `JNV_EINVAL` for a NULL
/// context or NULL data with a length; `JNV_EKIND` with a message for a kind
/// this library does not run; `JNV_PANIC` with the panic's message.
///
/// # Safety
/// `ctx` is NULL or an open context; `data` is NULL or valid for `len`
/// bytes during the call; `out` is NULL or valid for one pointer write.
#[no_mangle]
pub unsafe extern "C" fn jnv_call(
    ctx: *mut JnvCtx,
    kind: u32,
    data: *const c_char,
    len: usize,
    out: *mut *mut JnvBuf,
) -> i32 {
    // SAFETY: the caller's contract above.
    match guard(|| unsafe { call(ctx, kind, data, len, out) }) {
        Ok(status) => status,
        Err(msg) => {
            if !out.is_null() {
                // SAFETY: valid for a write (the caller's contract).
                unsafe { *out = runtime::abi::error_buf(&msg) };
            }
            PANIC
        }
    }
}

/// The body of `jnv_call`, run inside its guard.
///
/// # Safety
/// The contract of `jnv_call`.
unsafe fn call(ctx: *mut JnvCtx, kind: u32, data: *const c_char, len: usize, out: *mut *mut JnvBuf) -> i32 {
    if !out.is_null() {
        // SAFETY: valid for a write (the caller's contract).
        unsafe { *out = null_mut() };
    }
    let put = |bytes: Vec<u8>| {
        if !out.is_null() {
            // SAFETY: as above.
            unsafe { *out = runtime::abi::buf_from_vec(bytes) };
        }
    };
    if ctx.is_null() || (data.is_null() && len > 0) {
        return EINVAL;
    }
    if !runtime::jobs::supported(kind) {
        put(format!("unsupported job kind {kind}").into_bytes());
        return EKIND;
    }
    let input: &[u8] = if data.is_null() {
        &[]
    } else {
        // SAFETY: non-null and valid for len bytes during the call.
        unsafe { std::slice::from_raw_parts(data as *const u8, len) }
    };
    let cancel = AtomicBool::new(false);
    match runtime::jobs::run(kind, input, &JobCx { cancel: &cancel, on_worker: false, shm: None }) {
        Ok(Some(v)) => {
            put(v);
            OK
        }
        Ok(None) => OK,
        Err(JobErr::Err(m)) => {
            put(m.into_bytes());
            ERR
        }
        Err(JobErr::Cancelled) => {
            put(b"cancelled".to_vec());
            CANCELLED
        }
    }
}

/// Queue a job for the workers. `flags`: a priority (`JNV_PRIO_*`) plus
/// optionally `JNV_FLAG_COPY`. On success `*job` is the new id (from 1,
/// increasing). `JNV_EINVAL` for a NULL context or `job`, NULL data with a
/// length, an unknown flag bit or priority 3; `JNV_EKIND` for a kind this
/// library does not run; `JNV_ESHUTDOWN` after close.
///
/// # Safety
/// `ctx` is NULL or an open context; `job` is NULL or valid for a write;
/// `data` is NULL with `len` 0 or valid for `len` bytes, and without
/// `JNV_FLAG_COPY` stays valid and unchanged until `jnv_poll` returned the
/// job's completion, or for the rest of the process after `jnv_close`.
#[no_mangle]
pub unsafe extern "C" fn jnv_submit(
    ctx: *mut JnvCtx,
    kind: u32,
    flags: u32,
    data: *const c_char,
    len: usize,
    job: *mut u64,
) -> i32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        if job.is_null() {
            return EINVAL;
        }
        // SAFETY: the data contract above is the pool's.
        match unsafe { c.pool.submit(kind, flags, data as *const u8, len) } {
            Ok(id) => {
                // SAFETY: non-null and valid for a write.
                unsafe { *job = id };
                OK
            }
            Err(status) => status,
        }
    })
    .unwrap_or(PANIC)
}

/// Cancel a job: a queued one completes `JNV_CANCELLED` at once, a running
/// one is told to stop. A web request (unknown to the pool) is cancelled
/// by the web client: queued, it completes `JNV_CANCELLED` at once; with
/// the helper, it is cancelled there and completes when the helper
/// answers. `JNV_ENOJOB` when the id is neither the pool's nor the web
/// client's, `JNV_EINVAL` for a NULL context.
///
/// # Safety
/// `ctx` is NULL or an open context.
#[no_mangle]
pub unsafe extern "C" fn jnv_cancel(ctx: *mut JnvCtx, job: u64) -> i32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        match c.pool.cancel(job) {
            ENOJOB => lock(&c.web).as_ref().map(|w| w.cancel(job)).unwrap_or(ENOJOB),
            status => status,
        }
    })
    .unwrap_or(PANIC)
}

/// Move up to `cap` completions into `out`, in completion order, and return
/// how many. Each `result` (NULL when the job has none) now belongs to the
/// caller. Re-arms the wake first. A NULL context, a NULL `out` or a `cap`
/// of 0 moves nothing and returns 0.
///
/// # Safety
/// `ctx` is NULL or an open context; `out` is NULL or valid for `cap`
/// writes of `jnv_done`.
#[no_mangle]
pub unsafe extern "C" fn jnv_poll(ctx: *mut JnvCtx, out: *mut JnvDone, cap: usize) -> usize {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return 0 };
        if out.is_null() || cap == 0 {
            return 0;
        }
        let done = c.pool.poll(cap);
        let n = done.len();
        for (i, d) in done.into_iter().enumerate() {
            let result = d.result.map(runtime::abi::buf_from_vec).unwrap_or(null_mut());
            // SAFETY: i < n <= cap, and out is valid for cap writes.
            unsafe { out.add(i).write(JnvDone { job: d.job, kind: d.kind, status: d.status, result }) };
        }
        n
    })
    .unwrap_or(0)
}

/// A new frame reader (see `rpc::Frames`), or NULL if it could not be made.
/// Free it with `jnv_frames_free`; it needs no context.
#[no_mangle]
pub extern "C" fn jnv_frames_new() -> *mut Frames {
    guard(|| Box::into_raw(Box::new(Frames::new()))).unwrap_or(null_mut())
}

/// Add `len` bytes the backend wrote (copied at once, so `data` may be
/// reused when the call returns). Returns 0, or -1 for a NULL handle or NULL
/// data with a length. Any payload `jnv_frames_next` gave is no longer valid.
///
/// # Safety
/// `f` is NULL or a reader from `jnv_frames_new` not freed yet; `data` is
/// NULL with `len` 0 or valid for `len` bytes during the call.
#[no_mangle]
pub unsafe extern "C" fn jnv_frames_push(f: *mut Frames, data: *const c_char, len: usize) -> i32 {
    guard(|| {
        // SAFETY: NULL or a live reader (the caller's contract).
        let Some(fr) = (unsafe { f.as_mut() }) else { return -1 };
        if data.is_null() {
            return if len == 0 { 0 } else { -1 };
        }
        // SAFETY: non-null and valid for len bytes during the call.
        fr.push(unsafe { std::slice::from_raw_parts(data as *const u8, len) });
        0
    })
    .unwrap_or(-1)
}

/// The next whole frame's payload: returns 1 with `*ptr` and `*len` set
/// (the payload stays valid, read only, until the next `jnv_frames_push` or
/// `jnv_frames_next` on this reader), 0 with `*ptr` NULL and `*len` 0 when no
/// frame is complete yet, -1 for a NULL handle, `ptr` or `len`.
///
/// # Safety
/// `f` is NULL or a reader from `jnv_frames_new` not freed yet; `ptr` and
/// `len` are NULL or valid for one write each.
#[no_mangle]
pub unsafe extern "C" fn jnv_frames_next(f: *mut Frames, ptr: *mut *const u8, len: *mut usize) -> i32 {
    guard(|| {
        // SAFETY: NULL or a live reader (the caller's contract).
        let Some(fr) = (unsafe { f.as_mut() }) else { return -1 };
        if ptr.is_null() || len.is_null() {
            return -1;
        }
        let (p, n, got) = match fr.next() {
            Some(payload) => (payload.as_ptr(), payload.len(), 1),
            None => (null(), 0, 0),
        };
        // SAFETY: both are non-null and valid for a write.
        unsafe {
            *ptr = p;
            *len = n;
        }
        got
    })
    .unwrap_or(-1)
}

/// Free a frame reader. NULL does nothing.
///
/// # Safety
/// `f` is NULL or a reader from `jnv_frames_new`, which is never used again.
#[no_mangle]
pub unsafe extern "C" fn jnv_frames_free(f: *mut Frames) {
    let _ = guard(|| {
        if !f.is_null() {
            // SAFETY: a handle from jnv_frames_new, freed once (the caller's contract).
            drop(unsafe { Box::from_raw(f) });
        }
    });
}

/// A new text store (see `outtext::store::Text`) over `len` bytes at
/// `borrowed`, or empty when `len` is 0. The bytes are lent, not copied: they
/// stay alive and unchanged until `jnv_text_free`, or until the first
/// `jnv_text_append` and every job submitted before it are done. Returns NULL
/// when `borrowed` is NULL with a length, the length is past `u32::MAX`, or
/// the allocation fails. Free it with `jnv_text_free`; it needs no context.
///
/// # Safety
/// `borrowed` is NULL with `len` 0, or valid for `len` bytes as above.
#[no_mangle]
pub unsafe extern "C" fn jnv_text_new(borrowed: *const c_char, len: usize) -> *mut Text {
    guard(|| {
        // SAFETY: the caller's contract above.
        match unsafe { Text::borrowed(borrowed as *const u8, len, Tuning::default()) } {
            Ok(t) => Box::into_raw(Box::new(t)),
            Err(_) => null_mut(),
        }
    })
    .unwrap_or(null_mut())
}

/// Add `len` bytes at the end of the text (copied during the call). Returns
/// 0; -1 for a NULL store or NULL data with a length; -2 when the text would
/// pass `u32::MAX` bytes or memory ran out, in which case nothing was added.
/// Jobs running over the text are not disturbed.
///
/// # Safety
/// `t` is NULL or a store from `jnv_text_new` not freed yet; `data` is NULL
/// with `len` 0 or valid for `len` bytes during the call.
#[no_mangle]
pub unsafe extern "C" fn jnv_text_append(t: *mut Text, data: *const c_char, len: usize) -> i32 {
    guard(|| {
        // SAFETY: NULL or a live store (the caller's contract).
        let Some(text) = (unsafe { t.as_ref() }) else { return -1 };
        if data.is_null() {
            return if len == 0 { 0 } else { -1 };
        }
        // SAFETY: non-null and valid for len bytes during the call.
        match text.append(unsafe { std::slice::from_raw_parts(data as *const u8, len) }) {
            Ok(()) => 0,
            Err(_) => -2,
        }
    })
    .unwrap_or(-1)
}

/// The bytes the text holds; 0 for a NULL store.
///
/// # Safety
/// `t` is NULL or a store from `jnv_text_new` not freed yet.
#[no_mangle]
pub unsafe extern "C" fn jnv_text_len(t: *const Text) -> u64 {
    guard(|| {
        // SAFETY: NULL or a live store (the caller's contract).
        unsafe { t.as_ref() }.map(|x| x.len() as u64).unwrap_or(0)
    })
    .unwrap_or(0)
}

/// Free a text store. NULL does nothing. A job of kind 1538 that points at it
/// must have been polled done first.
///
/// # Safety
/// `t` is NULL or a store from `jnv_text_new`, which is never used again.
#[no_mangle]
pub unsafe extern "C" fn jnv_text_free(t: *mut Text) {
    let _ = guard(|| {
        if !t.is_null() {
            // SAFETY: a handle from jnv_text_new, freed once (the caller's contract).
            drop(unsafe { Box::from_raw(t) });
        }
    });
}

/// Configure the web engine with `key=value` lines (see the header). Never
/// starts anything. `JNV_EINVAL` for a NULL context, NULL text with a
/// length, or a config the header's rules refuse.
///
/// # Safety
/// `ctx` is NULL or an open context; `text` is NULL or valid for `len`
/// bytes during the call.
#[no_mangle]
pub unsafe extern "C" fn jnv_web_config(ctx: *mut JnvCtx, text: *const c_char, len: usize) -> i32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        // SAFETY: the text contract above.
        let Some(bytes) = (unsafe { copy_in(text, len) }) else { return EINVAL };
        let Ok(cfg) = Config::parse(&bytes) else { return EINVAL };
        let mut web = lock(&c.web);
        web.get_or_insert_with(|| WebClient::new(c.pool.handle())).configure(cfg);
        OK
    })
    .unwrap_or(PANIC)
}

/// Queue a web request; `head` and `body` are read in place, never
/// copied. On success `*job` is its id. `JNV_EINVAL` as the header lists,
/// `JNV_ESHUTDOWN` once the web engine is shut down.
///
/// # Safety
/// `ctx` is NULL or an open context; `job` is NULL or valid for a write;
/// `head` and `body` are each NULL with length 0 or valid for its length,
/// and stay valid and unchanged until `jnv_poll` returned the request's
/// completion, or for the rest of the process after `jnv_close` (a refused
/// call keeps neither).
#[no_mangle]
pub unsafe extern "C" fn jnv_web_send(
    ctx: *mut JnvCtx,
    op: u32,
    view: u64,
    flags: u32,
    head: *const c_char,
    head_len: usize,
    body: *const c_char,
    body_len: usize,
    job: *mut u64,
) -> i32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        if job.is_null() {
            return EINVAL;
        }
        let web = lock(&c.web);
        let Some(w) = web.as_ref() else { return EINVAL };
        // SAFETY: the data contract above is the client's.
        match unsafe { w.send_borrowed(op, view, flags, head as *const u8, head_len, body as *const u8, body_len) } {
            Ok(id) => {
                // SAFETY: non-null and valid for a write.
                unsafe { *job = id };
                OK
            }
            Err(status) => status,
        }
    })
    .unwrap_or(PANIC)
}

/// A buffer over a frame's pixels, read in place (see the header). `*out`
/// is set to NULL first. `JNV_ENOJOB` for a frame unknown or evicted,
/// `JNV_EINVAL` for a NULL context or `out`.
///
/// # Safety
/// `ctx` is NULL or an open context; `out` is NULL or valid for one
/// pointer write.
#[no_mangle]
pub unsafe extern "C" fn jnv_web_frame(ctx: *mut JnvCtx, frame: u64, out: *mut *mut JnvBuf) -> i32 {
    guard(|| {
        if out.is_null() {
            return EINVAL;
        }
        // SAFETY: valid for a write (the caller's contract).
        unsafe { *out = null_mut() };
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        let f = lock(&c.web).as_ref().and_then(|w| w.frame(frame));
        match f {
            Some(f) => {
                // SAFETY: as above.
                unsafe { *out = runtime::abi::buf_from_frame(f) };
                OK
            }
            None => ENOJOB,
        }
    })
    .unwrap_or(PANIC)
}

/// The web engine's state as JSON in `*out` (set to NULL first; see the
/// header). `JNV_EINVAL` for a NULL context or `out`.
///
/// # Safety
/// `ctx` is NULL or an open context; `out` is NULL or valid for one
/// pointer write.
#[no_mangle]
pub unsafe extern "C" fn jnv_web_state(ctx: *mut JnvCtx, out: *mut *mut JnvBuf) -> i32 {
    guard(|| {
        if out.is_null() {
            return EINVAL;
        }
        // SAFETY: valid for a write (the caller's contract).
        unsafe { *out = null_mut() };
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        let text = match lock(&c.web).as_ref() {
            Some(w) => w.state_json(),
            None => web::client::UNCONFIGURED.to_vec(),
        };
        // SAFETY: as above.
        unsafe { *out = runtime::abi::buf_from_vec(text) };
        OK
    })
    .unwrap_or(PANIC)
}

/// Stop the web helper now, never waiting (see the header). `JNV_OK` also
/// when nothing runs, `JNV_EINVAL` for a NULL context.
///
/// # Safety
/// `ctx` is NULL or an open context.
#[no_mangle]
pub unsafe extern "C" fn jnv_web_stop(ctx: *mut JnvCtx) -> i32 {
    guard(|| {
        // SAFETY: NULL or an open context (the caller's contract).
        let Some(c) = (unsafe { ctx.as_ref() }) else { return EINVAL };
        if let Some(w) = lock(&c.web).as_ref() {
            w.stop();
        }
        OK
    })
    .unwrap_or(PANIC)
}
