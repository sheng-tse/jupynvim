//! The output text builder (job kind 1536, ABI 1.2) through the C boundary,
//! called the way LuaJIT's FFI calls it: `jnv_open`, `jnv_call`,
//! `jnv_submit` and `jnv_poll`, with raw pointers. The row rule, the escape
//! grammar and the doc format are tested in the module's own unit tests;
//! this file checks what only the boundary shows: the kind is supported,
//! the result is a 4-byte aligned buffer that decodes to what `build`
//! returns, no buffer outlives its use (B7), the speed budget (B1), and that
//! styles chosen to collide in a hash table cannot make the build slow.
//!
//! Every test holds `LOCK` for its whole run, so the process-wide buffer
//! counter (`jnv_live_buffers`) only moves for the test that reads it.

use std::ffi::c_char;
use std::hint::black_box;
use std::ptr::null_mut;
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

use jupynvim::runtime::abi::*;
use jupynvim::outtext::window::{build_window, decode_window};
use jupynvim::outtext::{self, decode, Style};
use jupynvim::*;

static LOCK: Mutex<()> = Mutex::new(());

/// Holds the lock and checks, when the test ends without a failure, that
/// every buffer it was handed was freed.
struct Live {
    _g: MutexGuard<'static, ()>,
    base: u64,
}

fn start() -> Live {
    let g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    Live { _g: g, base: jnv_live_buffers() }
}

impl Drop for Live {
    fn drop(&mut self) {
        if !std::thread::panicking() {
            assert_eq!(jnv_live_buffers(), self.base, "a buffer was not freed");
        }
    }
}

fn open(workers: u32) -> *mut JnvCtx {
    let mut err: *mut JnvBuf = null_mut();
    let ctx = unsafe { jnv_open(workers, &mut err) };
    assert!(!ctx.is_null(), "jnv_open failed");
    ctx
}

/// `jnv_call` of kind 1536; returns the status, the bytes and the address
/// of the result, and frees the buffer.
fn call_outtext(ctx: *mut JnvCtx, data: &[u8]) -> (i32, Vec<u8>, usize) {
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT, data.as_ptr() as *const c_char, data.len(), &mut out) };
    assert!(!out.is_null(), "a call always sets *out here");
    let (bytes, addr) = unsafe {
        let b = &*out;
        assert!(!b.ptr.is_null());
        (std::slice::from_raw_parts(b.ptr, b.len).to_vec(), b.ptr as usize)
    };
    unsafe { jnv_buf_free(out) };
    (st, bytes, addr)
}

/// Rows of 60 bytes (59 characters and a newline), at least `n` bytes.
fn plain_log(n: usize) -> Vec<u8> {
    let text = b"INFO 2026-11-01 12:00:00 worker 7 finished task 000123 ok ok";
    let mut v = Vec::with_capacity(n + 60);
    while v.len() < n {
        v.extend_from_slice(&text[..59]);
        v.push(b'\n');
    }
    v
}

/// A colored log: 3 SGR sequences per row, rows of about 70 bytes.
fn colored_log(n: usize) -> Vec<u8> {
    let mut v = Vec::with_capacity(n + 100);
    let mut i = 0u32;
    while v.len() < n {
        v.extend_from_slice(b"\x1b[1;32mINFO\x1b[0m 2026-11-01 12:00:00 worker 7 task ");
        v.extend_from_slice(format!("{:06}", i % 1_000_000).as_bytes());
        v.extend_from_slice(b" \x1b[38;5;208mdone ok\n");
        i += 1;
    }
    v
}

const SAMPLE: &[u8] = concat!(
    "\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m\n",
    " 10%|#         | 1/10\r 20%|##        | 2/10\n",
    "plain \u{e9} \u{6f22} \u{1f600}\n",
    "\x1b]8;;http://x\x07link\x1b]8;;\x07 \x1b[38;2;1;2;3mrgb\x1b[4:3munder\n",
)
.as_bytes();

#[test]
fn kind_1536_is_supported_and_its_neighbors_are_not() {
    let _l = start();
    assert_eq!(KIND_OUTTEXT, 0x0600);
    assert_eq!(jnv_kind_supported(1536), 1);
    for k in [0x05ff, 0x0603, 0x0700, 0x0100, 0x0600 + 0x10000] {
        assert_eq!(jnv_kind_supported(k), 0, "kind {k}");
    }
}

#[test]
fn a_call_returns_an_aligned_doc_equal_to_build() {
    let _l = start();
    let ctx = open(1);
    let inputs: Vec<&[u8]> = vec![b"", b"a", b"\n", b"a\nb\n", SAMPLE, b"\x1b[31", b"\x1b", b"\r\r\r"];
    for data in inputs {
        let (st, doc, addr) = call_outtext(ctx, data);
        assert_eq!(st, OK, "input {data:?}");
        assert_eq!(addr % 4, 0, "the doc starts at a 4-byte aligned address ({addr:#x}) for {data:?}");
        assert_eq!(doc, outtext::build(data).unwrap(), "input {data:?}");
        assert_eq!(&doc[..4], b"JNO1");
        let d = decode(&doc).unwrap_or_else(|e| panic!("input {data:?}: {e}"));
        assert!(!d.rows.is_empty());
    }
    // The sample decodes to the rows and colors the docs promise.
    let (_, doc, _) = call_outtext(ctx, SAMPLE);
    let d = decode(&doc).unwrap();
    let rows: Vec<String> = d.rows.iter().map(|r| String::from_utf8_lossy(r).into_owned()).collect();
    assert_eq!(rows[0], "red and bold green");
    assert_eq!(rows[1], " 20%|##        | 2/10");
    assert_eq!(rows[2], "plain \u{e9} \u{6f22} \u{1f600}");
    assert_eq!(rows[3], "link rgbunder");
    assert_eq!(rows.len(), 5);
    assert_eq!(rows[4], "");
    let red = Style { fg: 0x0100_0001, ..Style::default() };
    assert_eq!(d.spans[0][0], (0, 3, red));
    unsafe { jnv_close(ctx) };
}

#[test]
fn null_data_with_length_zero_is_the_empty_text() {
    let _l = start();
    let ctx = open(1);
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT, std::ptr::null(), 0, &mut out) };
    assert_eq!(st, OK);
    let doc = unsafe { std::slice::from_raw_parts((*out).ptr, (*out).len).to_vec() };
    unsafe { jnv_buf_free(out) };
    let d = decode(&doc).unwrap();
    assert_eq!(d.rows, vec![Vec::<u8>::new()]);
    assert!(d.blank);
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT, std::ptr::null(), 1, &mut out) };
    assert_eq!(st, EINVAL, "NULL data with a length is invalid");
    unsafe { jnv_close(ctx) };
}

#[test]
fn an_error_is_never_an_abort_and_a_context_less_call_is_einval() {
    let _l = start();
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(null_mut(), KIND_OUTTEXT, b"a".as_ptr() as *const c_char, 1, &mut out) };
    assert_eq!(st, EINVAL);
    assert!(out.is_null());
}

/// A size past `u32::MAX` is an error, never an abort: 2^28 line feeds make
/// 2^28 + 1 rows of 16 bytes, which no 32-bit length holds. The library says
/// so before it allocates anything, and the context works afterwards.
#[test]
fn an_output_past_u32_is_an_error_not_an_abort() {
    let _l = start();
    let ctx = open(1);
    let input = vec![b'\n'; 1 << 28];
    let (st, msg, _) = call_outtext(ctx, &input);
    assert_eq!(st, ERR);
    let msg = String::from_utf8_lossy(&msg).into_owned();
    assert!(msg.starts_with("outtext: ") && msg.contains("too large"), "{msg}");
    drop(input);
    let (st, doc, _) = call_outtext(ctx, b"ok");
    assert_eq!(st, OK);
    assert_eq!(decode(&doc).unwrap().rows, vec![b"ok".to_vec()]);
    unsafe { jnv_close(ctx) };
}

#[test]
fn a_submit_completes_with_the_same_bytes() {
    let _l = start();
    let ctx = open(2);
    let want = outtext::build(SAMPLE).unwrap();
    let mut jobs = Vec::new();
    for flags in [PRIO_NORMAL, PRIO_VISIBLE | FLAG_COPY, PRIO_BACKGROUND] {
        let mut job = 0u64;
        let st = unsafe { jnv_submit(ctx, KIND_OUTTEXT, flags, SAMPLE.as_ptr() as *const c_char, SAMPLE.len(), &mut job) };
        assert_eq!(st, OK);
        jobs.push(job);
    }
    let end = Instant::now() + Duration::from_secs(5);
    let mut got = Vec::new();
    let empty = JnvDone { job: 0, kind: 0, status: -1, result: null_mut() };
    while got.len() < jobs.len() {
        let mut out = [empty; 8];
        let k = unsafe { jnv_poll(ctx, out.as_mut_ptr(), out.len()) };
        got.extend_from_slice(&out[..k]);
        assert!(Instant::now() < end, "only {} of {} jobs came back", got.len(), jobs.len());
        std::thread::sleep(Duration::from_millis(1));
    }
    for d in got {
        assert!(jobs.contains(&d.job));
        assert_eq!(d.kind, KIND_OUTTEXT);
        assert_eq!(d.status, OK);
        let bytes = unsafe { std::slice::from_raw_parts((*d.result).ptr, (*d.result).len).to_vec() };
        assert_eq!(bytes, want);
        unsafe { jnv_buf_free(d.result) };
    }
    unsafe { jnv_close(ctx) };
}

/// B7: no doc outlives its build. 1,000 calls (each freed) leave the live
/// buffer count where it was, and a call that holds a result keeps exactly
/// one buffer live until it is freed.
#[test]
fn b7_live_buffers_return_to_the_baseline_after_1000_calls() {
    let _l = start();
    let ctx = open(1);
    let base = jnv_live_buffers();
    for i in 0..1000u32 {
        let data = format!("\x1b[3{}mrow {i}\x1b[0m\nsecond\r\nthird", i % 8);
        let (st, doc, _) = call_outtext(ctx, data.as_bytes());
        assert_eq!(st, OK);
        assert!(decode(&doc).is_ok());
    }
    assert_eq!(jnv_live_buffers(), base, "after 1,000 calls");
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT, b"x".as_ptr() as *const c_char, 1, &mut out) };
    assert_eq!(st, OK);
    assert_eq!(jnv_live_buffers(), base + 1);
    unsafe { jnv_buf_free(out) };
    assert_eq!(jnv_live_buffers(), base);
    unsafe { jnv_close(ctx) };
}

/// The best of `n` runs of a closure, in milliseconds.
fn best_ms(n: usize, mut f: impl FnMut()) -> f64 {
    let mut best = f64::MAX;
    for _ in 0..n {
        let t = Instant::now();
        f();
        best = best.min(t.elapsed().as_secs_f64() * 1e3);
    }
    best
}

fn one_call(ctx: *mut JnvCtx, data: &[u8]) -> usize {
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT, data.as_ptr() as *const c_char, data.len(), &mut out) };
    assert_eq!(st, OK);
    let len = unsafe { (*out).len };
    unsafe { jnv_buf_free(out) };
    len
}

/// B1: at most 2 ms per MiB of plain text and 4 ms per MiB of a colored log
/// on a quiet machine; this guard allows 40 ms for 1 MiB of either (the best
/// of 5), and a linear cost: 8 MiB at most 16 times the 1 MiB time plus
/// 5 ms (a linear build measures about 8; a quadratic one would be 64, so a
/// load spike during the 8 MiB runs has room and a real regression has
/// none). The numbers are in the messages (and printed with --nocapture).
/// The budget is for the release build the suite runs.
#[test]
fn b1_one_mebibyte_takes_at_most_40_ms_and_cost_is_linear() {
    let _l = start();
    if cfg!(debug_assertions) {
        eprintln!("B1 is a release budget; this is a debug build, timings not checked");
        return;
    }
    let ctx = open(1);
    let mut over = Vec::new();
    for (name, make) in [("plain", plain_log as fn(usize) -> Vec<u8>), ("colored", colored_log)] {
        let one = make(1 << 20);
        let eight = make(8 << 20);
        black_box(one_call(ctx, &one));
        let t1 = best_ms(5, || {
            black_box(one_call(ctx, black_box(&one)));
        });
        let t8 = best_ms(5, || {
            black_box(one_call(ctx, black_box(&eight)));
        });
        eprintln!(
            "B1 {name}: 1 MiB best of 5 {t1:.3} ms ({} bytes), 8 MiB best of 5 {t8:.3} ms, ratio {:.2}",
            one.len(),
            t8 / t1
        );
        if t1 > 40.0 {
            over.push(format!("{name} 1 MiB took {t1:.3} ms (ceiling 40 ms)"));
        }
        if t8 > 16.0 * t1 + 5.0 {
            over.push(format!("{name} 8 MiB took {t8:.3} ms, not linear with 1 MiB at {t1:.3} ms"));
        }
    }
    unsafe { jnv_close(ctx) };
    assert!(over.is_empty(), "B1: {}", over.join("; "));
}

/// The mixing step of the hasher the style table used to have: a fixed,
/// unkeyed multiply-rotate over the four `u32` of a style (fg, bg, ul,
/// attrs). The test below crafts styles against it: a table whose hash an
/// input can predict goes quadratic. The table now uses a keyed hash chosen
/// at random per process, so these constants no longer match anything, and
/// that is the point.
const OLD_K: u64 = 0x517c_c1b7_2722_0a95;

fn old_step(s: u64, v: u32) -> u64 {
    (s.rotate_left(5) ^ v as u64).wrapping_mul(OLD_K)
}

fn old_hash(fg: u32, bg: u32, ul: u32) -> u64 {
    old_step(old_step(old_step(old_step(0, fg), bg), ul), 0)
}

/// `ESC[38;2;..;48;2;..;58;2;..m` and one visible byte: a style of three
/// rgb colors (the low 24 bits of each argument).
fn rgb_style_run(out: &mut Vec<u8>, fg: u32, bg: u32, ul: u32) {
    let c = |v: u32| format!("2;{};{};{}", (v >> 16) & 255, (v >> 8) & 255, v & 255);
    out.extend_from_slice(format!("\x1b[38;{};48;{};58;{}mx", c(fg), c(bg), c(ul)).as_bytes());
}

/// `n` distinct styles whose old hashes all share their low 22 bits, which
/// is the bucket index of every table up to four million buckets: fix the
/// foreground and the background, pick the low bits of the underline color
/// so that the state before the last step cancels, and keep the candidates
/// that agree on the rest. Every lookup then walks one long probe chain.
fn crafted_styles(n: usize) -> Vec<u8> {
    const BITS: u32 = 22;
    let mask = (1u64 << BITS) - 1;
    let low = BITS - 5;
    let lowmask = (1u64 << low) - 1;
    let mut out = Vec::new();
    let mut count = 0usize;
    let mut target: Option<u64> = None;
    for k in 0u32..(1 << 24) {
        let fg = k.wrapping_mul(2_654_435_761) & 0xff_ffff;
        let bg = k.wrapping_mul(40_503) & 0xff_ffff;
        let s2 = old_step(old_step(0, 0x0200_0000 | fg), 0x0200_0000 | bg);
        let c = s2.rotate_left(5);
        for hi in 0u32..(1 << (24 - low)) {
            let ul = (((hi << low) as u64 | ((c ^ 0x155) & lowmask)) as u32) & 0xff_ffff;
            let h = old_hash(0x0200_0000 | fg, 0x0200_0000 | bg, 0x0200_0000 | ul);
            if h & mask == *target.get_or_insert(h & mask) {
                rgb_style_run(&mut out, fg, bg, ul);
                count += 1;
                if count == n {
                    return out;
                }
            }
        }
    }
    panic!("only {count} of {n} crafted styles found");
}

/// `n` distinct styles of the same size and shape that collide with nothing
/// in particular.
fn ordinary_styles(n: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for k in 0..n as u32 {
        rgb_style_run(&mut out, k.wrapping_mul(2_654_435_761), k.wrapping_mul(40_503), k.wrapping_mul(97));
    }
    out
}

/// The number of styles in a doc, from its header.
fn style_count(doc: &[u8]) -> u32 {
    u32::from_le_bytes(doc[12..16].try_into().unwrap())
}

/// A notebook from an untrusted source can hold any output. A hundred
/// thousand distinct styles crafted to land in one hash bucket must cost
/// what the same number of ordinary styles costs (best of 3, both
/// directions through `jnv_call`): the style table's worst case does not
/// depend on keys the input chooses. With the old unkeyed hasher this input
/// takes over two seconds against 30 ms.
#[test]
fn crafted_styles_cannot_make_the_build_quadratic() {
    let _l = start();
    let ctx = open(1);
    const N: usize = 100_000;
    let crafted = crafted_styles(N);
    let ordinary = ordinary_styles(N);
    for (name, input) in [("crafted", &crafted), ("ordinary", &ordinary)] {
        let (st, doc, _) = call_outtext(ctx, input);
        assert_eq!(st, OK);
        assert_eq!(style_count(&doc) as usize, N, "{name} input holds {N} distinct styles");
    }
    let to = best_ms(3, || {
        black_box(one_call(ctx, black_box(&ordinary)));
    });
    let tc = best_ms(3, || {
        black_box(one_call(ctx, black_box(&crafted)));
    });
    eprintln!(
        "crafted styles: {N} styles, crafted {} bytes {tc:.1} ms, ordinary {} bytes {to:.1} ms",
        crafted.len(),
        ordinary.len()
    );
    unsafe { jnv_close(ctx) };
    assert!(
        tc <= 4.0 * to + 10.0,
        "crafted styles took {tc:.1} ms against {to:.1} ms for ordinary ones of the same size"
    );
}

// ---- (T1w) the window kind, 1537 ----

/// The 24-byte request of kind 1537 for `text`, the way the header lays it
/// out: the address and length of the text, then head and tail.
fn window_request(text: &[u8], head: u32, tail: u32) -> [u8; 24] {
    let mut r = [0u8; 24];
    r[0..8].copy_from_slice(&(text.as_ptr() as usize as u64).to_ne_bytes());
    r[8..16].copy_from_slice(&(text.len() as u64).to_ne_bytes());
    r[16..20].copy_from_slice(&head.to_ne_bytes());
    r[20..24].copy_from_slice(&tail.to_ne_bytes());
    r
}

/// `jnv_call` of kind 1537 over `req`; the status, the bytes and the
/// address of the result (the buffer is freed).
fn call_window_req(ctx: *mut JnvCtx, req: &[u8]) -> (i32, Vec<u8>, usize) {
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT_WINDOW, req.as_ptr() as *const c_char, req.len(), &mut out) };
    assert!(!out.is_null(), "a call always sets *out here");
    let (bytes, addr) = unsafe {
        let b = &*out;
        assert!(!b.ptr.is_null());
        (std::slice::from_raw_parts(b.ptr, b.len).to_vec(), b.ptr as usize)
    };
    unsafe { jnv_buf_free(out) };
    (st, bytes, addr)
}

fn call_window(ctx: *mut JnvCtx, text: &[u8], head: u32, tail: u32) -> (i32, Vec<u8>, usize) {
    call_window_req(ctx, &window_request(text, head, tail))
}

#[test]
fn kinds_1537_and_1538_are_supported_and_1539_is_not() {
    let _l = start();
    assert_eq!(KIND_OUTTEXT_WINDOW, 0x0601);
    assert_eq!(KIND_OUTTEXT_STORE_WINDOW, 0x0602);
    assert_eq!(jnv_kind_supported(1537), 1);
    assert_eq!(jnv_kind_supported(1538), 1);
    assert_eq!(jnv_kind_supported(1536), 1);
    for k in [1539u32, 0x0603 + 0x10000, 1535] {
        assert_eq!(jnv_kind_supported(k), 0, "kind {k}");
    }
}

#[test]
fn a_window_call_returns_an_aligned_doc_equal_to_build_window() {
    let _l = start();
    let ctx = open(1);
    let inputs: Vec<&[u8]> = vec![b"", b"a", b"a\nb\nc", SAMPLE, b"\x1b[31", b"\x1b", b"\r\r\r", b"\n\n\n"];
    for data in inputs {
        for (head, tail) in [(0u32, 0u32), (1, 1), (2, 3), (0, 2), (u32::MAX, u32::MAX)] {
            let (st, doc, addr) = call_window(ctx, data, head, tail);
            assert_eq!(st, OK, "input {data:?}");
            assert_eq!(addr % 4, 0, "the doc starts at a 4-byte aligned address ({addr:#x}) for {data:?}");
            assert_eq!(doc, build_window(data, head, tail).unwrap(), "input {data:?} head {head} tail {tail}");
            assert_eq!(&doc[..4], b"JNOW");
            decode_window(&doc).unwrap_or_else(|e| panic!("input {data:?}: {e}"));
        }
    }
    // The documented example: "a\nb\nc" with head 1 and tail 1.
    let (st, doc, _) = call_window(ctx, b"a\nb\nc", 1, 1);
    assert_eq!(st, OK);
    assert_eq!(doc.len(), 74);
    let (d, w) = decode_window(&doc).unwrap();
    assert_eq!((w.npieces, w.head_rows, w.tail_first, w.last), (3, 1, 3, 3));
    assert_eq!(d.rows, vec![b"a".to_vec(), b"c".to_vec()]);
    // A window over the sample has the sample's colors on the rows it shows.
    let (_, doc, _) = call_window(ctx, SAMPLE, 1, 1);
    let (d, w) = decode_window(&doc).unwrap();
    assert_eq!((w.npieces, w.head_rows, w.tail_first, w.last), (5, 1, 4, 4));
    assert_eq!(d.rows[0], b"red and bold green");
    assert_eq!(d.rows[1], b"link rgbunder");
    assert_eq!(d.spans[0][0], (0, 3, Style { fg: 0x0100_0001, ..Style::default() }));
    unsafe { jnv_close(ctx) };
}

#[test]
fn a_bad_window_request_is_an_error_and_never_a_read() {
    let _l = start();
    let ctx = open(1);
    let good = window_request(b"abc", 1, 1);
    for (name, req) in [
        ("empty", Vec::new()),
        ("23 bytes", good[..23].to_vec()),
        ("25 bytes", [good.as_slice(), &[0u8]].concat()),
    ] {
        let (st, msg, _) = call_window_req(ctx, &req);
        assert_eq!(st, ERR, "{name}");
        let msg = String::from_utf8_lossy(&msg).into_owned();
        assert!(msg.starts_with("outtext"), "{name}: {msg}");
    }
    // A null text with a length: an error; with no length: the empty text.
    let mut null_text = [0u8; 24];
    null_text[8] = 1;
    let (st, msg, _) = call_window_req(ctx, &null_text);
    assert_eq!(st, ERR, "{}", String::from_utf8_lossy(&msg));
    let (st, doc, _) = call_window_req(ctx, &[0u8; 24]);
    assert_eq!(st, OK);
    assert_eq!(doc, build_window(b"", 0, 0).unwrap());
    // A length past u32 is refused before the (invalid) address is touched.
    let mut huge = [0u8; 24];
    huge[0] = 0x10;
    huge[8..16].copy_from_slice(&(u32::MAX as u64 + 1).to_ne_bytes());
    let (st, msg, _) = call_window_req(ctx, &huge);
    assert_eq!(st, ERR);
    assert!(String::from_utf8_lossy(&msg).contains("too large"));
    // NULL data with a length is the boundary's EINVAL, as for every kind.
    let mut out: *mut JnvBuf = null_mut();
    assert_eq!(unsafe { jnv_call(ctx, KIND_OUTTEXT_WINDOW, std::ptr::null(), 24, &mut out) }, EINVAL);
    // NULL data with length 0 is a request of the wrong size: an error.
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT_WINDOW, std::ptr::null(), 0, &mut out) };
    assert_eq!(st, ERR);
    unsafe { jnv_buf_free(out) };
    // And the context works afterwards.
    let (st, doc, _) = call_window(ctx, b"ok", 1, 1);
    assert_eq!(st, OK);
    assert_eq!(decode_window(&doc).unwrap().0.rows, vec![b"ok".to_vec()]);
    unsafe { jnv_close(ctx) };
}

/// Poll until `n` completions have come back (within 10 s), their records.
fn collect(ctx: *mut JnvCtx, n: usize) -> Vec<JnvDone> {
    let end = Instant::now() + Duration::from_secs(10);
    let mut got = Vec::new();
    let empty = JnvDone { job: 0, kind: 0, status: -1, result: null_mut() };
    while got.len() < n {
        let mut out = [empty; 64];
        let k = unsafe { jnv_poll(ctx, out.as_mut_ptr(), out.len()) };
        got.extend_from_slice(&out[..k]);
        assert!(Instant::now() < end, "only {} of {n} jobs came back", got.len());
        if k == 0 {
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    got
}

/// The bytes of a completion's result; the buffer is freed.
fn take_result(d: &JnvDone) -> Vec<u8> {
    assert!(!d.result.is_null(), "job {} has a result", d.job);
    let bytes = unsafe { std::slice::from_raw_parts((*d.result).ptr, (*d.result).len).to_vec() };
    unsafe { jnv_buf_free(d.result) };
    bytes
}

/// Kind 1537 through `jnv_submit`: the request points at the caller's text,
/// which the caller keeps alive and unchanged until the completion is
/// polled (the header's rule for a submit), and a worker reads it. The doc
/// is `jnv_call`'s, with and without `JNV_FLAG_COPY`, which copies the
/// request only: the request buffer is overwritten right after the submit
/// of the copied one, the text stays.
#[test]
fn a_window_submit_completes_with_the_bytes_of_jnv_call() {
    let _l = start();
    let ctx = open(2);
    let text = b"a\n\x1b[31mb\nc\nd\ne".to_vec();
    let req = window_request(&text, 1, 1);
    let (cst, want, _) = call_window_req(ctx, &req);
    assert_eq!(cst, OK);
    assert_eq!(&want[..4], b"JNOW");
    assert_eq!(want, build_window(&text, 1, 1).unwrap());
    let mut jobs = Vec::new();
    // Not copied: the request stays where it is until the completion.
    let mut job = 0u64;
    let st = unsafe { jnv_submit(ctx, KIND_OUTTEXT_WINDOW, PRIO_VISIBLE, req.as_ptr() as *const c_char, req.len(), &mut job) };
    assert_eq!(st, OK);
    jobs.push((job, "not copied"));
    // Copied: the library owns its copy of the request at once.
    let mut scratch = window_request(&text, 1, 1);
    let mut job = 0u64;
    let st = unsafe {
        jnv_submit(ctx, KIND_OUTTEXT_WINDOW, PRIO_VISIBLE | FLAG_COPY, scratch.as_ptr() as *const c_char, scratch.len(), &mut job)
    };
    assert_eq!(st, OK);
    scratch.fill(0xaa);
    jobs.push((job, "copied"));
    for d in collect(ctx, jobs.len()) {
        let (_, how) = jobs.iter().find(|(j, _)| *j == d.job).unwrap_or_else(|| panic!("unknown job {}", d.job));
        assert_eq!(d.kind, KIND_OUTTEXT_WINDOW, "{how}");
        assert_eq!(d.status, OK, "{how}: kind 1537 runs on a worker");
        assert_eq!(take_result(&d), want, "{how}");
    }
    drop(text);
    unsafe { jnv_close(ctx) };
}

/// A submitted request that is wrong completes with the error `jnv_call`
/// gives, and an address is read only when the request is well formed.
#[test]
fn a_bad_window_submit_completes_with_an_error() {
    let _l = start();
    let ctx = open(1);
    let good = window_request(b"abc", 1, 1);
    let mut null_text = [0u8; 24];
    null_text[8] = 5;
    let mut huge = [0u8; 24];
    huge[0] = 0x10;
    huge[8..16].copy_from_slice(&(u32::MAX as u64 + 1).to_ne_bytes());
    let cases: Vec<(&str, Vec<u8>)> = vec![
        ("23 bytes", good[..23].to_vec()),
        ("25 bytes", [good.as_slice(), &[0u8]].concat()),
        ("a null text with a length", null_text.to_vec()),
        ("a length past u32", huge.to_vec()),
    ];
    let mut jobs = Vec::new();
    for (name, req) in &cases {
        let mut job = 0u64;
        let st = unsafe { jnv_submit(ctx, KIND_OUTTEXT_WINDOW, PRIO_VISIBLE, req.as_ptr() as *const c_char, req.len(), &mut job) };
        assert_eq!(st, OK, "{name}");
        jobs.push((job, name, call_window_req(ctx, req)));
    }
    for d in collect(ctx, jobs.len()) {
        let (_, name, (cst, cmsg, _)) = jobs.iter().find(|(j, _, _)| *j == d.job).unwrap();
        assert_eq!(d.status, ERR, "{name}");
        assert_eq!(d.status, *cst, "{name}");
        assert_eq!(&take_result(&d), cmsg, "{name}: the message of jnv_call");
    }
    unsafe { jnv_close(ctx) };
}

/// 200 submits at once over 200 distinct live texts, with and without
/// `JNV_FLAG_COPY`, each completing with its own `jnv_call` doc; every
/// buffer is freed at the end.
#[test]
fn two_hundred_concurrent_window_submits_equal_their_own_jnv_call() {
    let _l = start();
    let ctx = open(4);
    let base = jnv_live_buffers();
    let texts: Vec<Vec<u8>> = (0..200usize)
        .map(|i| {
            stream_of(3 + i % 11, |r| {
                format!("\x1b[3{}mrow {i} {r}\x1b[0m {}", (i + r) % 8, "x".repeat((i * 7 + r) % 40))
            })
        })
        .collect();
    let heads: Vec<u32> = (0..200u32).map(|i| i % 4).collect();
    let tails: Vec<u32> = (0..200u32).map(|i| (i / 4) % 4).collect();
    let reqs: Vec<[u8; 24]> = (0..200).map(|i| window_request(&texts[i], heads[i], tails[i])).collect();
    let mut want = Vec::new();
    for req in &reqs {
        let (st, doc, _) = call_window_req(ctx, req);
        assert_eq!(st, OK);
        want.push(doc);
    }
    let mut by_job = std::collections::HashMap::new();
    for (i, req) in reqs.iter().enumerate() {
        let flags = if i % 2 == 0 { PRIO_VISIBLE } else { PRIO_VISIBLE | FLAG_COPY };
        let mut job = 0u64;
        let st = unsafe { jnv_submit(ctx, KIND_OUTTEXT_WINDOW, flags, req.as_ptr() as *const c_char, req.len(), &mut job) };
        assert_eq!(st, OK, "submit {i}");
        by_job.insert(job, i);
    }
    for d in collect(ctx, 200) {
        let i = *by_job.get(&d.job).unwrap_or_else(|| panic!("unknown job {}", d.job));
        assert_eq!(d.status, OK, "job for text {i}");
        assert_eq!(take_result(&d), want[i], "text {i} head {} tail {}", heads[i], tails[i]);
        by_job.remove(&d.job);
    }
    assert!(by_job.is_empty());
    assert_eq!(jnv_live_buffers(), base, "every doc was freed");
    drop(reqs);
    drop(texts);
    unsafe { jnv_close(ctx) };
}

/// B7 for the window kind: 1,000 calls (each freed) leave the live buffer
/// count where it was.
#[test]
fn b7_window_live_buffers_return_to_the_baseline_after_1000_calls() {
    let _l = start();
    let ctx = open(1);
    let base = jnv_live_buffers();
    for i in 0..1000u32 {
        let data = format!("\x1b[3{}mrow {i}\x1b[0m\nsecond\r\nthird\nfourth\nfifth", i % 8);
        let (st, doc, _) = call_window(ctx, data.as_bytes(), 1 + i % 3, 1 + i % 2);
        assert_eq!(st, OK);
        assert!(decode_window(&doc).is_ok());
    }
    assert_eq!(jnv_live_buffers(), base, "after 1,000 calls");
    let text = b"x";
    let req = window_request(text, 1, 1);
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT_WINDOW, req.as_ptr() as *const c_char, req.len(), &mut out) };
    assert_eq!(st, OK);
    assert_eq!(jnv_live_buffers(), base + 1);
    unsafe { jnv_buf_free(out) };
    assert_eq!(jnv_live_buffers(), base);
    // An error buffer is freed too.
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT_WINDOW, req.as_ptr() as *const c_char, 5, &mut out) };
    assert_eq!(st, ERR);
    assert_eq!(jnv_live_buffers(), base + 1);
    unsafe { jnv_buf_free(out) };
    assert_eq!(jnv_live_buffers(), base);
    unsafe { jnv_close(ctx) };
}

fn one_window_call(ctx: *mut JnvCtx, text: &[u8], head: u32, tail: u32) -> usize {
    let req = window_request(text, head, tail);
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT_WINDOW, req.as_ptr() as *const c_char, req.len(), &mut out) };
    assert_eq!(st, OK);
    let len = unsafe { (*out).len };
    unsafe { jnv_buf_free(out) };
    len
}

/// `rows` rows from `row(i)`, joined by line feeds (no trailing one).
fn stream_of(rows: usize, row: impl Fn(usize) -> String) -> Vec<u8> {
    let mut v = Vec::with_capacity(rows * 40);
    for i in 0..rows {
        if i > 0 {
            v.push(b'\n');
        }
        v.extend_from_slice(row(i).as_bytes());
    }
    v
}

/// A progress line redrawn in place, as a training loop
/// (`print(f"\r\033[K epoch {e} batch {b}", end="")`) or a `!pip install`
/// through IPython's pty writes it: per epoch a line, then `updates` redraws
/// of `CR ESC [ K` and a text, then a line feed. The escapes are not SGR, so
/// the carry reads every one of them and never finds the style set: the
/// whole hidden range is read, and a piece holds thousands of escapes.
fn progress_epochs(epochs: usize, updates: usize) -> Vec<u8> {
    let mut v = Vec::new();
    for e in 0..epochs {
        v.extend_from_slice(format!("Epoch {e}\n").as_bytes());
        for u in 0..updates {
            v.extend_from_slice(format!("\r\x1b[Kbatch {u}/{updates} loss 0.{u:04}").as_bytes());
        }
        v.push(b'\n');
    }
    v.extend_from_slice(b"done");
    v
}

/// One long hidden piece of `updates` redraws between a head line and three
/// short lines (so that `head 1, tail 1` hides the piece): each redraw is
/// `CR`, the escape `esc` and a text. For escapes the carry reads through
/// the escape grammar (an OSC title, a hyperlink, `ESC 7`), not the readers
/// of SGR and of CSI.
fn one_long_piece(updates: usize, esc: &str) -> Vec<u8> {
    let mut v = b"head\n".to_vec();
    for u in 0..updates {
        v.extend_from_slice(format!("\r{esc}step {u}").as_bytes());
    }
    v.extend_from_slice(b"\nmid\nmid\ntail");
    v
}

/// `!pip install` through the pty: per package two lines, then `redraws`
/// of rich's download bar (`CR ESC [ 2 K`, colored segments each ending in a
/// reset), a line feed, and at the end the install lines.
fn pip_like(packages: usize, redraws: usize) -> Vec<u8> {
    let mut v = Vec::new();
    for pkg in 0..packages {
        v.extend_from_slice(
            format!("Collecting pkg{pkg}\n  Downloading pkg{pkg}-1.0-py3-none-any.whl (750.0 MB)\n").as_bytes(),
        );
        for r in 0..redraws {
            v.extend_from_slice(
                format!(
                    "\r\x1b[2K   \x1b[38;2;249;38;114m{bar}\x1b[0m\x1b[38;5;237m\u{257a}{rest}\x1b[0m \x1b[32m{r}.0/750.0 MB\x1b[0m \x1b[31m20.1 MB/s\x1b[0m eta \x1b[36m0:00:{:02}\x1b[0m",
                    r % 60,
                    bar = "\u{2501}".repeat(12),
                    rest = "\u{2501}".repeat(6),
                )
                .as_bytes(),
            );
        }
        v.push(b'\n');
    }
    for i in 0..20 {
        v.extend_from_slice(format!("Requirement already satisfied: dep{i} in ./venv/lib/python3.12/site-packages\n").as_bytes());
    }
    v.extend_from_slice(b"Successfully installed all");
    v
}

/// B1w: the window of a long colored stream costs a fraction of its full
/// build. The B2 stream (every row resets) at most a fifth and at most
/// 0.5 ms; the streams that never reset (the carry reads every hidden
/// escape) at most half, among them logs whose colors are 256-color and
/// 24-bit codes (`38;5;n`, `38;2;r;g;b`), which the carry reads on its fast
/// path too. The streams that redraw a progress line in place, whose pieces
/// hold thousands of escapes each: with `CR ESC [ K` and `CR ESC [ 2 K`
/// (not SGR) at most 0.6 to 1.0 of the full build, and with escapes that go
/// through the escape grammar one by one (an OSC title, an OSC 8 hyperlink,
/// `ESC 7`) at most 0.8: the carry finds a piece's end once, not once per
/// escape, which would cost a piece of 20,000 redraws 20,000 times its
/// length (30 ms against 0.4 ms). And the carry is linear: 160,000 rows of
/// the no-reset stream take at most 10 times the 20,000-row window plus
/// 0.5 ms.
/// Best of 15 for the windows (the work is sub-millisecond, a spike on a
/// loaded machine would decide a best of 5), best of 5 for the full builds;
/// the numbers are in the messages.
#[test]
fn b1w_the_window_costs_a_fraction_of_the_full_build() {
    let _l = start();
    if cfg!(debug_assertions) {
        eprintln!("B1w is a release budget; this is a debug build, timings not checked");
        return;
    }
    let ctx = open(1);
    let b2 = stream_of(20_000, |i| format!("\x1b[38;5;33mline {i}\x1b[0m"));
    let noreset = stream_of(20_000, |i| format!("\x1b[31mline {i}\x1b[39m"));
    let julia = stream_of(20_000, |i| {
        format!("\x1b[36m\x1b[1m[ \x1b[22m\x1b[39m\x1b[36m\x1b[1mInfo: \x1b[22m\x1b[39mstep {i}")
    });
    // A Julia `printstyled(...; color = 208, bold = true)` log: 256-color.
    let julia256 = stream_of(20_000, |i| format!("\x1b[38;5;208m\x1b[1mWarning: \x1b[22m\x1b[39mstep {i}"));
    // A log in 24-bit color with a gradient.
    let rgb = stream_of(20_000, |i| format!("\x1b[38;2;255;{};0mline {i}\x1b[39m", i % 256));
    let noreset160 = stream_of(160_000, |i| format!("\x1b[31mline {i}\x1b[39m"));
    // Progress lines redrawn in place: 40 epochs of 4,000 redraws (4.9 MB),
    // 10 epochs of 20,000 (6.6 MB), one hidden piece of 20,000, and the
    // `!pip install` shape.
    let epochs40 = progress_epochs(40, 4000);
    let epochs10 = progress_epochs(10, 20_000);
    let one_piece = one_long_piece(20_000, "\x1b[K");
    // The escapes that go through the escape grammar (esc_at) one by one: a
    // piece end searched again for each of them makes a piece of 20,000 cost
    // 20,000 times its length.
    let one_piece_osc = one_long_piece(20_000, "\x1b]0;job\x07");
    let one_piece_link = one_long_piece(20_000, "\x1b]8;;http://x/y\x1b\\");
    let one_piece_esc7 = one_long_piece(20_000, "\x1b7");
    let pip = pip_like(4, 1500);
    let mut over = Vec::new();
    let mut window_ms = std::collections::HashMap::new();
    for (name, text, head, tail, ratio, abs) in [
        ("B2 stream", &b2, 507, 5, 0.2, Some(0.5)),
        ("no-reset stream", &noreset, 507, 5, 0.5, None),
        ("Julia log", &julia, 507, 5, 0.5, None),
        ("Julia 256-color log", &julia256, 507, 5, 0.5, None),
        ("24-bit color log", &rgb, 507, 5, 0.5, None),
        ("no-reset stream, 160,000 rows", &noreset160, 507, 5, f64::MAX, None),
        ("progress redraws, 40 epochs x 4,000", &epochs40, 3, 5, 0.8, None),
        ("progress redraws, 10 epochs x 20,000", &epochs10, 3, 5, 1.0, None),
        ("progress redraws, one hidden piece of 20,000", &one_piece, 1, 1, 0.6, None),
        ("OSC title redraws, one hidden piece of 20,000", &one_piece_osc, 1, 1, 0.8, None),
        ("OSC hyperlink redraws, one hidden piece of 20,000", &one_piece_link, 1, 1, 0.8, None),
        ("ESC 7 redraws, one hidden piece of 20,000", &one_piece_esc7, 1, 1, 0.8, None),
        ("pip install bars, 4 x 1,500 redraws", &pip, 4, 5, 0.6, None),
    ] {
        black_box(one_window_call(ctx, text, head, tail));
        black_box(one_call(ctx, text));
        let tw = best_ms(15, || {
            black_box(one_window_call(ctx, black_box(text), head, tail));
        });
        let tf = best_ms(5, || {
            black_box(one_call(ctx, black_box(text)));
        });
        eprintln!(
            "B1w {name}: {} bytes, window best of 15 {tw:.3} ms, full best of 5 {tf:.3} ms, window/full {:.3}",
            text.len(),
            tw / tf
        );
        window_ms.insert(name, tw);
        if tw > tf * ratio {
            over.push(format!("{name}: window {tw:.3} ms is over {ratio} of the full build's {tf:.3} ms"));
        }
        if let Some(a) = abs {
            if tw > a {
                over.push(format!("{name}: window {tw:.3} ms is over {a} ms"));
            }
        }
    }
    let t20 = window_ms["no-reset stream"];
    let t160 = window_ms["no-reset stream, 160,000 rows"];
    if t160 > 10.0 * t20 + 0.5 {
        over.push(format!("the carry is not linear: 160,000 rows {t160:.3} ms against 20,000 rows {t20:.3} ms"));
    }
    unsafe { jnv_close(ctx) };
    assert!(over.is_empty(), "B1w: {}", over.join("; "));
}
