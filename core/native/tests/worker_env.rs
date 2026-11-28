//! A pool worker never reads the process environment. The editor can call
//! `setenv` on its main thread at any moment (any plugin setting a variable),
//! and C does not allow a `getenv` on another thread to meet it: glibc's
//! `getenv` takes no lock and `setenv` can move the `environ` array under it.
//! Every value a job needs from the environment is read on the submitting
//! thread and handed over, and a worker that was handed nothing reads nothing.
//!
//! This binary defines `getenv` itself (it forwards to the C library's) and
//! records every name asked on a thread whose name starts with `jnv-worker`,
//! without allocating: a fixed table and an atomic index. Then it runs one job
//! of every kind a worker runs through `jnv_submit`, in the steps below, and
//! fails when the table holds anything. The first SVG with text of the process
//! is a step: it is what starts the font search (fontdb reads `HOME`, and on
//! Linux fontconfig's files too), the one read a worker made in ordinary use.
//!
//! Its own binary without the test harness (`harness = false`): the harness
//! runs a test on a thread of its own and a recorder wants none of that.

use std::ffi::{c_char, c_void, CStr};
use std::process::exit;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicPtr, AtomicU8, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use jupynvim::runtime::abi::*;
use jupynvim::*;

const SLOTS: usize = 64;
const NAME_MAX: usize = 48;

/// The names asked on a worker, one slot each, byte by byte (no allocation, no lock).
static NAMES: [AtomicU8; SLOTS * NAME_MAX] = [const { AtomicU8::new(0) }; SLOTS * NAME_MAX];
/// The step each recorded name was asked in.
static STEPS: [AtomicUsize; SLOTS] = [const { AtomicUsize::new(0) }; SLOTS];
/// How many names were asked (it can pass `SLOTS`: the rest is not kept).
static COUNT: AtomicUsize = AtomicUsize::new(0);
/// The step now running.
static STEP: AtomicUsize = AtomicUsize::new(0);
/// The C library's `getenv`, found in `main` before any job.
static REAL: AtomicPtr<c_void> = AtomicPtr::new(null_mut());

#[cfg(target_os = "macos")]
unsafe fn environ_ptr() -> *const *const c_char {
    *libc::_NSGetEnviron() as *const *const c_char
}

#[cfg(not(target_os = "macos"))]
unsafe fn environ_ptr() -> *const *const c_char {
    extern "C" {
        static environ: *const *const c_char;
    }
    environ
}

/// The thread's name starts with `jnv-worker` (the library names its workers so).
fn on_worker() -> bool {
    let mut buf = [0 as c_char; 32];
    // SAFETY: a buffer of 32 bytes for the name of this very thread.
    let rc = unsafe { libc::pthread_getname_np(libc::pthread_self(), buf.as_mut_ptr(), buf.len()) };
    rc == 0 && buf.iter().take(10).map(|c| *c as u8).eq(*b"jnv-worker")
}

/// The C library's `getenv`, recording first when a worker asks. The binary's own definition stands in
/// for the C library's for every caller that binds to the symbol by name: std's, and the library's, which
/// is linked into this binary.
///
/// # Safety
/// `name` is NULL or a C string, as for `getenv`.
#[no_mangle]
pub unsafe extern "C" fn getenv(name: *const c_char) -> *mut c_char {
    if !name.is_null() && on_worker() {
        let at = COUNT.fetch_add(1, Ordering::SeqCst);
        if at < SLOTS {
            STEPS[at].store(STEP.load(Ordering::SeqCst), Ordering::SeqCst);
            let bytes = CStr::from_ptr(name).to_bytes();
            for (slot, b) in NAMES[at * NAME_MAX..(at + 1) * NAME_MAX].iter().zip(bytes.iter().take(NAME_MAX)) {
                slot.store(*b, Ordering::SeqCst);
            }
        }
    }
    let real = REAL.load(Ordering::SeqCst);
    if !real.is_null() {
        let f: unsafe extern "C" fn(*const c_char) -> *mut c_char = std::mem::transmute(real);
        return f(name);
    }
    // before `main` found the real one: what getenv does, over `environ`
    if name.is_null() {
        return null_mut();
    }
    let want = CStr::from_ptr(name).to_bytes();
    let mut p = environ_ptr();
    while !p.is_null() && !(*p).is_null() {
        let entry = CStr::from_ptr(*p).to_bytes();
        if entry.len() > want.len() && entry.starts_with(want) && entry[want.len()] == b'=' {
            return (*p).add(want.len() + 1) as *mut c_char;
        }
        p = p.add(1);
    }
    null_mut()
}

/// What was asked on a worker: the step and the name of each.
fn recorded() -> Vec<(usize, String)> {
    let n = COUNT.load(Ordering::SeqCst).min(SLOTS);
    (0..n)
        .map(|i| {
            let bytes: Vec<u8> = NAMES[i * NAME_MAX..(i + 1) * NAME_MAX].iter().map(|b| b.load(Ordering::SeqCst)).take_while(|b| *b != 0).collect();
            (STEPS[i].load(Ordering::SeqCst), String::from_utf8_lossy(&bytes).into_owned())
        })
        .collect()
}

const PROBE: u32 = 1280;
const PREPARE: u32 = 1281;

fn fixture(name: &str) -> &'static [u8] {
    let p = format!("{}/../../tests/fixtures/images/{}", env!("CARGO_MANIFEST_DIR"), name);
    let bytes = std::fs::read(&p).unwrap_or_else(|e| panic!("fixture {p}: {e}"));
    // submitted jobs read the source in place: it lives to the end of the process
    Box::leak(bytes.into_boxed_slice())
}

/// A PREPARE request: `src` drawn at cols x rows cells of 1 x 1 pixel.
#[allow(clippy::too_many_arguments)]
fn prepare_req(src: &[u8], w: u32, h: u32, mode: u8, medium: u8, flags: u8, ids: &[u32]) -> Vec<u8> {
    let mut r = Vec::new();
    r.extend_from_slice(b"JIQ1");
    r.extend_from_slice(&1u32.to_le_bytes());
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    r.extend_from_slice(&[0, mode, medium, flags, 0, 0]);
    for v in [w as u16, h as u16, 1, 1, 0] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for v in [w, h, 0, 128, ids.len() as u32] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for id in ids {
        r.extend_from_slice(&id.to_le_bytes());
    }
    r
}

fn probe_req(src: &[u8]) -> Vec<u8> {
    let mut r = b"JIP1\0\0\0\0".to_vec();
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    r
}

fn query_req(qid: u32, medium: u8) -> Vec<u8> {
    let mut r = qid.to_le_bytes().to_vec();
    r.extend_from_slice(&[0, medium]);
    r
}

/// The names of a PREPARE answer (JIR1): the objects and files it made.
fn names_of(o: &[u8]) -> Vec<String> {
    if o.len() < 24 || &o[..4] != b"JIR1" {
        return Vec::new();
    }
    let u32at = |at: usize| u32::from_le_bytes(o[at..at + 4].try_into().unwrap()) as usize;
    let nframes = u32at(8);
    let mut at = 24;
    for _ in 0..nframes {
        at += 8 + u32at(at + 4);
    }
    let nn = u32at(at);
    at += 4;
    let mut names = Vec::new();
    for _ in 0..nn {
        let l = o[at] as usize;
        names.push(String::from_utf8_lossy(&o[at + 1..at + 1 + l]).into_owned());
        at += 1 + l;
    }
    names
}

fn unlink_req(names: &[String]) -> Vec<u8> {
    let mut r = (names.len() as u16).to_le_bytes().to_vec();
    for n in names {
        r.push(n.len() as u8);
        r.extend_from_slice(n.as_bytes());
    }
    r
}

/// The jobs of one run, each waited for.
struct Run {
    ctx: *mut JnvCtx,
    failed: Vec<String>,
}

impl Run {
    /// Submit one job and wait for its completion: the status and the result.
    fn job(&mut self, step: usize, label: &str, kind: u32, req: &[u8], want: &[i32]) -> (i32, Vec<u8>) {
        STEP.store(step, Ordering::SeqCst);
        let mut job = 0u64;
        // SAFETY: an open context; the request stays valid until the completion is polled below.
        let st = unsafe { jnv_submit(self.ctx, kind, PRIO_NORMAL, req.as_ptr() as *const c_char, req.len(), &mut job) };
        if st != OK {
            self.failed.push(format!("{label}: jnv_submit answered {st}"));
            return (st, Vec::new());
        }
        let end = Instant::now() + Duration::from_secs(300);
        let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 4];
        loop {
            // SAFETY: an open context and room for 4 completions.
            let n = unsafe { jnv_poll(self.ctx, done.as_mut_ptr(), done.len()) };
            for d in &done[..n] {
                let bytes = if d.result.is_null() {
                    Vec::new()
                } else {
                    // SAFETY: a buffer the library handed out, freed right after the copy.
                    unsafe {
                        let b = std::slice::from_raw_parts((*d.result).ptr, (*d.result).len).to_vec();
                        jnv_buf_free(d.result);
                        b
                    }
                };
                if d.job == job {
                    if !want.contains(&d.status) {
                        self.failed.push(format!("{label}: status {} (wanted {want:?}): {}", d.status, String::from_utf8_lossy(&bytes[..bytes.len().min(160)])));
                    }
                    return (d.status, bytes);
                }
            }
            if Instant::now() > end {
                self.failed.push(format!("{label}: no completion in 300 s"));
                return (-1, Vec::new());
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }
}

fn main() {
    // the C library's getenv, before any job
    // SAFETY: a plain symbol lookup.
    let real = unsafe { libc::dlsym(libc::RTLD_NEXT, c"getenv".as_ptr()) };
    assert!(!real.is_null(), "the C library has a getenv");
    REAL.store(real, Ordering::SeqCst);

    // a folder of the test's own for the file medium, named by TMPDIR on this thread
    let root = std::env::temp_dir().join(format!("jnv-worker-env-{}", std::process::id()));
    std::fs::create_dir_all(&root).expect("a folder for the test");
    let files = root.join("files");
    std::fs::create_dir_all(&files).expect("a folder for the file medium");
    let missing = root.join("missing");
    std::env::set_var("TMPDIR", &files);
    // a home folder of the test's own with one face in each place a font search of a user's home looks:
    // what the search of the first SVG finds there was handed over by the thread that submitted it
    let home = root.join("home");
    let face = format!("{}/vendor/fonts/NotoSansMono-Regular.ttf", env!("CARGO_MANIFEST_DIR"));
    for sub in ["Library/Fonts", ".fonts", ".local/share/fonts"] {
        std::fs::create_dir_all(home.join(sub)).expect("a folder for a face");
        std::fs::copy(&face, home.join(sub).join("NotoSansMono-Regular.ttf")).expect("a face");
    }
    std::env::set_var("HOME", &home);

    let mut err: *mut JnvBuf = null_mut();
    // SAFETY: err is valid for a write.
    let ctx = unsafe { jnv_open(2, &mut err) };
    assert!(!ctx.is_null(), "jnv_open failed");
    let mut run = Run { ctx, failed: Vec::new() };

    let plot = fixture("plot.png");
    let svg = fixture("text.svg");
    let gif = fixture("anim.gif");
    let photo = fixture("photo.jpg");

    let steps = [
        "1 PNG PREPARE, shared memory",
        "2 PNG PREPARE, file medium",
        "3 first SVG with text, PREPARE",
        "4 SVG PROBE",
        "5 GIF PREPARE, animate",
        "6 text-mode PREPARE with blocks",
        "7 QUERY, shared memory and file",
        "8 KIND_PANIC",
        "9 QUERY, folder missing",
        "10 every other kind",
        "11 an SVG that takes the macOS cascade (U+05D0 under sans-serif)",
        "12 FONT_DIR, then an SVG with CJK from the folder",
    ];

    // 1: a canvas in shared memory
    let r = prepare_req(plot, 640, 480, 0, 0, 2, &[0x00ab_cdef]);
    let (_, o) = run.job(1, steps[0], PREPARE, &r, &[OK]);
    let made = names_of(&o);

    // 2: the same in a file under the folder TMPDIR names
    let r = prepare_req(plot, 640, 480, 0, 2, 2, &[0x00ab_cdf0]);
    let (_, o) = run.job(2, steps[1], PREPARE, &r, &[OK]);
    let files_made = names_of(&o);
    if files_made.is_empty() || !files_made.iter().all(|n| n.starts_with(files.to_str().unwrap())) {
        run.failed.push(format!("{}: the file is not under {}: {files_made:?}", steps[1], files.display()));
    }

    // 3 and 4: the first SVG with text of the process starts the font search
    let r = prepare_req(svg, 240, 80, 0, 0, 2, &[0x00ab_cdf1]);
    let (_, o) = run.job(3, steps[2], PREPARE, &r, &[OK]);
    let svg_made = names_of(&o);
    let (_, o) = run.job(4, steps[3], PROBE, &probe_req(svg), &[OK]);
    if o.is_empty() {
        run.failed.push(format!("{}: no answer", steps[3]));
    }

    // the search the worker made found the faces of the HOME the submitting thread saw
    let found = jupynvim::image::fonts::system().db.faces().any(|f| match &f.source {
        resvg::usvg::fontdb::Source::File(p) | resvg::usvg::fontdb::Source::SharedFile(p, _) => p.starts_with(&home),
        _ => false,
    });
    if !found {
        run.failed.push(format!("{}: the font search did not find the face under the HOME the submitter saw", steps[2]));
    }

    // 5: a GIF, animated, one canvas a frame
    let ids: Vec<u32> = (0..40).map(|k| 0x0030_0000 + k).collect();
    let r = prepare_req(gif, 160, 120, 1, 0, 2, &ids);
    let (_, o) = run.job(5, steps[4], PREPARE, &r, &[OK]);
    let gif_made = names_of(&o);

    // 6: text mode with block characters (FLAG_BLOCKS)
    let r = prepare_req(photo, 32, 12, 2, 0, 16, &[]);
    let (_, o) = run.job(6, steps[5], PREPARE, &r, &[OK]);
    if !o.starts_with(b"JIT2") {
        run.failed.push(format!("{}: not a JIT2 answer", steps[5]));
    }

    // 7: the questions of the medium step
    let (_, shm_q) = run.job(7, steps[6], KIND_IMAGE_QUERY, &query_req(701, 0), &[OK]);
    let (_, file_q) = run.job(7, steps[6], KIND_IMAGE_QUERY, &query_req(702, 2), &[OK]);

    // 8: a panic on a worker
    run.job(8, steps[7], KIND_PANIC, b"worker_env", &[PANIC]);

    // 9: a folder that is not there
    std::env::set_var("TMPDIR", &missing);
    let (_, o) = run.job(9, steps[8], KIND_IMAGE_QUERY, &query_req(703, 2), &[ERR]);
    if !String::from_utf8_lossy(&o).starts_with("QUERY: cannot write a temporary file") {
        run.failed.push(format!("{}: answered {:?}", steps[8], String::from_utf8_lossy(&o)));
    }
    std::env::set_var("TMPDIR", &files);

    // 10: one job of every other kind a worker runs
    let pid = std::process::id().to_le_bytes();
    let outtext_text: &'static [u8] = b"\x1b[31mred\x1b[0m plain\n10%|#  | 1/10\r20%|## | 2/10\n";
    let mut window = [0u8; 24];
    window[0..8].copy_from_slice(&(outtext_text.as_ptr() as usize as u64).to_ne_bytes());
    window[8..16].copy_from_slice(&(outtext_text.len() as u64).to_ne_bytes());
    window[16..20].copy_from_slice(&1u32.to_ne_bytes());
    window[20..24].copy_from_slice(&1u32.to_ne_bytes());
    let others: Vec<(&str, u32, Vec<u8>, &[i32])> = vec![
        ("NOP", KIND_NOP, Vec::new(), &[OK]),
        ("ECHO", KIND_ECHO, b"echo".to_vec(), &[OK]),
        ("BYTESUM", KIND_BYTESUM, b"sum".to_vec(), &[OK]),
        ("PTR", KIND_PTR, b"ptr".to_vec(), &[OK]),
        ("SLEEP", KIND_SLEEP, 2u32.to_le_bytes().to_vec(), &[OK]),
        ("FILL", KIND_FILL, 4096u64.to_le_bytes().to_vec(), &[OK]),
        ("TMUX_WRAP", KIND_TMUX_WRAP, b"\x1b_Ga=q;\x1b\\".to_vec(), &[OK]),
        ("B64_ENCODE", KIND_B64_ENCODE, b"base64".to_vec(), &[OK]),
        ("TTY_SIZE", KIND_TTY_SIZE, pid.to_vec(), &[OK, ERR]),
        ("DISPLAY_SCALE", KIND_DISPLAY_SCALE, pid.to_vec(), &[OK]),
        ("IMAGE_SHM_STAT", KIND_IMAGE_SHM_STAT, unlink_req(&[]), &[OK]),
        ("OUTTEXT", KIND_OUTTEXT, outtext_text.to_vec(), &[OK]),
        ("OUTTEXT_WINDOW", KIND_OUTTEXT_WINDOW, window.to_vec(), &[OK]),
        ("PALETTE", KIND_PALETTE, b"JNP 1\nkind dark\nname worker-env\nterm #222436\n".to_vec(), &[OK]),
        ("PALETTE_SCHEMA", KIND_PALETTE_SCHEMA, Vec::new(), &[OK]),
        ("PALETTE_READABLE", KIND_PALETTE_READABLE, b"#808080 #222436".to_vec(), &[OK]),
    ];
    for (name, kind, req, want) in &others {
        // TTY_SIZE of a process with no terminal answers an error, one with a terminal an answer
        run.job(10, &format!("{} {name}", steps[9]), *kind, req, want);
    }

    // 11: a text whose face lacks a character the system's cascade knows a face for. On a Mac the process the
    // SVG is drawn in records the pair, the worker asks CoreText and draws again with the answer; elsewhere
    // the same SVG is drawn from the shipped face. The worker reads no variable of the environment either way
    let hebrew: &'static [u8] = Box::leak(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"40\"><text x=\"5\" y=\"30\" font-size=\"24\" font-family=\"sans-serif\">\u{05D0}\u{05E9}\u{05DC}\u{05D5}\u{05DD}</text></svg>".to_string().into_bytes().into_boxed_slice(),
    );
    let r = prepare_req(hebrew, 120, 40, 0, 0, 2, &[0x00ab_cdf2]);
    let (_, o) = run.job(11, steps[10], PREPARE, &r, &[OK]);
    let cascade_made = names_of(&o);

    // 12: a folder of faces through its kind, then a text that only the folder has the faces for
    let folder = format!("{}/../../tests/fixtures/fonts", env!("CARGO_MANIFEST_DIR"));
    let (_, o) = run.job(12, steps[11], KIND_FONT_DIR, folder.as_bytes(), &[OK]);
    if o.len() != 4 || u32::from_le_bytes(o[..4].try_into().unwrap()) != 3 {
        run.failed.push(format!("{}: FONT_DIR answered {o:?}", steps[11]));
    }
    let cjk: &'static [u8] = Box::leak(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"40\"><text x=\"5\" y=\"30\" font-size=\"24\">\u{65E5}\u{672C}\u{8A9E}</text></svg>".to_string().into_bytes().into_boxed_slice(),
    );
    let r = prepare_req(cjk, 120, 40, 0, 0, 2, &[0x00ab_cdf3]);
    let (_, o) = run.job(12, steps[11], PREPARE, &r, &[OK]);
    let dir_made = names_of(&o);

    // the objects and files the steps made, and the answers of the questions, are the library's to
    // remove through its own kind (one more job on a worker)
    let mut names: Vec<String> = made.iter().chain(&files_made).chain(&svg_made).chain(&gif_made).chain(&cascade_made).chain(&dir_made).cloned().collect();
    for q in [&shm_q, &file_q] {
        if !q.is_empty() && (q[0] as usize) < q.len() {
            names.push(String::from_utf8_lossy(&q[1..1 + q[0] as usize]).into_owned());
        }
    }
    for chunk in names.chunks(200) {
        run.job(10, "UNLINK", KIND_IMAGE_UNLINK, &unlink_req(chunk), &[OK]);
    }

    // SAFETY: an open context, closed once.
    unsafe { jnv_close(ctx) };
    let _ = std::fs::remove_dir_all(&root);

    let reads = recorded();
    let total = COUNT.load(Ordering::SeqCst);
    for f in &run.failed {
        println!("FAIL {f}");
    }
    for (step, name) in &reads {
        let label = steps.iter().find(|s| s.starts_with(&format!("{step} "))).copied().unwrap_or("(before the first step)");
        println!("FAIL a worker read the environment: getenv({name:?}) during step {label}");
    }
    if total > reads.len() {
        println!("FAIL {} more reads on a worker were not kept", total - reads.len());
    }
    if total > 0 || !run.failed.is_empty() {
        println!("worker_env: {} reads on a worker, {} steps failed", total, run.failed.len());
        exit(1);
    }
    println!("worker_env: no job read the environment on a worker");
}
