//! The job kinds: what a worker (or `jnv_call`) runs for a kind number.
//!
//! Kinds 0x0001 to 0x00ff are diagnostics, always built: the release check
//! and the tests use them to prove the boundary, the worker pool and the
//! wake path. 0x0500 to 0x0509 are the images' (see `image`), 0x0600 and
//! 0x0601 the output text builder's (see `outtext`; 0x0602 is the window over
//! a growing store), 0x0800 to 0x0802 the palette's (see `palette`). Later
//! features add their kinds in their own ranges (see the header) and extend
//! [`supported`] and [`run`].

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use crate::runtime::abi::{
    KIND_B64_ENCODE, KIND_BYTESUM, KIND_DISPLAY_SCALE, KIND_ECHO, KIND_FILL, KIND_FONT_DIR, KIND_IMAGE_PREPARE,
    KIND_IMAGE_PROBE, KIND_IMAGE_QUERY, KIND_IMAGE_SHM_STAT, KIND_IMAGE_UNLINK, KIND_NOP, KIND_OUTTEXT,
    KIND_OUTTEXT_STORE_WINDOW, KIND_OUTTEXT_WINDOW, KIND_PALETTE, KIND_PALETTE_READABLE, KIND_PALETTE_SCHEMA,
    KIND_PANIC, KIND_PTR, KIND_SLEEP, KIND_TMUX_WRAP, KIND_TTY_SIZE,
};
use crate::image;
use crate::{outtext, palette};

/// The most bytes a FILL job makes (1 GiB).
pub const FILL_MAX: u64 = 1 << 30;

/// What a job can see besides its input.
pub struct JobCx<'a> {
    /// Set by `jnv_cancel` (or `jnv_close`) while the job runs; long jobs
    /// check it and stop with [`JobErr::Cancelled`].
    pub cancel: &'a AtomicBool,
    /// The job runs on a worker thread (`jnv_submit`), not inside `jnv_call`
    /// on the caller's thread: work that may take long is only done here.
    pub on_worker: bool,
    /// On a worker: the context and job that own the shared-memory objects
    /// the job makes until the caller polls its completion
    /// ([`image::shm`]). `None` inside `jnv_call`, whose answer hands the
    /// names over at once.
    pub shm: Option<image::shm::Scope>,
}

/// How a job fails.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JobErr {
    /// Status ERR with this message as the result.
    Err(String),
    /// Status CANCELLED with the message "cancelled".
    Cancelled,
}

/// Whether this library runs `kind`.
pub fn supported(kind: u32) -> bool {
    (KIND_NOP..=KIND_FILL).contains(&kind)
        || (KIND_IMAGE_PROBE..=KIND_FONT_DIR).contains(&kind)
        || kind == KIND_OUTTEXT
        || kind == KIND_OUTTEXT_WINDOW
        || kind == KIND_OUTTEXT_STORE_WINDOW
        || (KIND_PALETTE..=KIND_PALETTE_READABLE).contains(&kind)
}

/// Whether a job of `kind` may write a temporary file (the file medium): its
/// submitter reads `$TMPDIR` for it ([`image::shm::JobTemp`]).
pub fn writes_files(kind: u32) -> bool {
    kind == KIND_IMAGE_PREPARE || kind == KIND_IMAGE_QUERY
}

/// Whether a job of `kind` may need the font search of the process (an SVG with text): its submitter
/// reads the environment the search takes its variables from ([`image::fonts::FontEnv`]).
pub fn reads_fonts(kind: u32) -> bool {
    kind == KIND_IMAGE_PREPARE || kind == KIND_IMAGE_PROBE
}

/// An OS error told as text on a worker: what Rust knows of it, `<kind> (os error N)`. The C library's
/// own text for the number (`strerror`, which glibc translates through gettext, and gettext reads
/// `LANGUAGE` with `getenv` whenever the locale is not C, which Neovim sets from the user's) is never
/// asked for. An error that is not an OS error says what its maker wrote.
pub fn os_error_text(e: &std::io::Error) -> String {
    match e.raw_os_error() {
        Some(n) => format!("{} (os error {n})", e.kind()),
        None => e.to_string(),
    }
}

/// Run `kind` on `input`. `Ok(None)` is success without a result. Callers
/// reject unsupported kinds before this; it still answers them with an error.
pub fn run(kind: u32, input: &[u8], cx: &JobCx) -> Result<Option<Vec<u8>>, JobErr> {
    match kind {
        KIND_NOP => Ok(None),
        KIND_ECHO => copy_of(input).map(Some),
        KIND_BYTESUM => {
            let sum = input.iter().fold(0u64, |a, &b| a.wrapping_add(b as u64));
            Ok(Some(sum.to_le_bytes().to_vec()))
        }
        KIND_PTR => Ok(Some((input.as_ptr() as usize as u64).to_le_bytes().to_vec())),
        KIND_SLEEP => sleep(input, cx),
        KIND_PANIC => panic!("jnv test panic: {}", String::from_utf8_lossy(input)),
        KIND_FILL => fill(input),
        KIND_IMAGE_PROBE => image::run_probe(input, cx).map(Some),
        KIND_IMAGE_PREPARE => image::run_prepare(input, cx).map(Some),
        KIND_IMAGE_UNLINK => image::run_unlink(input).map(Some),
        KIND_IMAGE_QUERY => image::run_query(input, cx).map(Some),
        KIND_TMUX_WRAP => Ok(Some(image::encode::tmux_wrap(input))),
        KIND_TTY_SIZE => image::run_tty_size(input).map(Some),
        KIND_B64_ENCODE => Ok(Some(image::run_b64_encode(input))),
        KIND_IMAGE_SHM_STAT => image::run_shm_stat(input).map(Some),
        KIND_DISPLAY_SCALE => image::display::run_scale(input).map(Some),
        KIND_FONT_DIR => image::run_font_dir(input).map(Some),
        KIND_OUTTEXT => outtext::build(input).map(Some).map_err(JobErr::Err),
        // The request holds the address of the caller's text, which the
        // caller keeps alive and unchanged while the job can read it (the
        // header's memory rule), so a worker runs it as `jnv_call` does.
        KIND_OUTTEXT_WINDOW => outtext::window::run_request(input).map(Some).map_err(JobErr::Err),
        // The request holds the address of the caller's store (a `jnv_text`),
        // which the caller keeps alive until the completion is polled; the
        // job reads the length the request gives, whatever is appended.
        KIND_OUTTEXT_STORE_WINDOW => outtext::store::run_request(input).map(Some).map_err(JobErr::Err),
        KIND_PALETTE => palette::run_derive(input).map(Some).map_err(JobErr::Err),
        KIND_PALETTE_SCHEMA => Ok(Some(palette::run_schema())),
        KIND_PALETTE_READABLE => palette::run_readable(input).map(Some).map_err(JobErr::Err),
        _ => Err(JobErr::Err(format!("unknown kind {kind}"))),
    }
}

/// A fallible copy: an allocation failure becomes an error, never an abort
/// of the host process.
fn copy_of(input: &[u8]) -> Result<Vec<u8>, JobErr> {
    let mut v = Vec::new();
    v.try_reserve_exact(input.len())
        .map_err(|_| JobErr::Err(format!("out of memory copying {} bytes", input.len())))?;
    v.extend_from_slice(input);
    Ok(v)
}

/// SLEEP: exactly 4 bytes, u32 LE milliseconds. Sleeps in slices of at most
/// 1 ms and checks the cancel flag before each one, so a cancel is noticed
/// within about a millisecond. The result is the milliseconds actually slept
/// (u32 LE), measured on the monotonic clock.
fn sleep(input: &[u8], cx: &JobCx) -> Result<Option<Vec<u8>>, JobErr> {
    let ms = match <[u8; 4]>::try_from(input) {
        Ok(b) => u32::from_le_bytes(b),
        Err(_) => return Err(JobErr::Err("SLEEP wants 4 bytes (u32 milliseconds)".to_string())),
    };
    let total = Duration::from_millis(ms as u64);
    let slice = Duration::from_millis(1);
    let start = Instant::now();
    let mut slept = Duration::ZERO;
    while slept < total {
        if cx.cancel.load(Ordering::Relaxed) {
            return Err(JobErr::Cancelled);
        }
        std::thread::sleep(slice.min(total - slept));
        slept = start.elapsed();
    }
    let ms_slept = u32::try_from(slept.as_millis()).unwrap_or(u32::MAX);
    Ok(Some(ms_slept.to_le_bytes().to_vec()))
}

/// FILL: exactly 8 bytes, u64 LE n with n at most [`FILL_MAX`]; the result is
/// n bytes where byte i is i % 251. One period is written, then the filled
/// prefix (always a whole number of periods) is doubled, so the work is a
/// few large copies at memory speed.
fn fill(input: &[u8]) -> Result<Option<Vec<u8>>, JobErr> {
    let n = match <[u8; 8]>::try_from(input) {
        Ok(b) => u64::from_le_bytes(b),
        Err(_) => return Err(JobErr::Err("FILL wants 8 bytes (u64 length)".to_string())),
    };
    if n > FILL_MAX {
        return Err(JobErr::Err(format!(
            "FILL wants at most 1 GiB ({FILL_MAX} bytes), got {n}"
        )));
    }
    let n = n as usize;
    let mut v = Vec::new();
    v.try_reserve_exact(n)
        .map_err(|_| JobErr::Err(format!("out of memory making {n} bytes")))?;
    let period: [u8; 251] = std::array::from_fn(|i| i as u8);
    v.extend_from_slice(&period[..n.min(period.len())]);
    while v.len() < n {
        // v.len() is a multiple of 251 here, so v[len + j] = v[j] keeps
        // byte i equal to i % 251.
        let take = v.len().min(n - v.len());
        v.extend_from_within(..take);
    }
    Ok(Some(v))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    fn run_free(kind: u32, input: &[u8]) -> Result<Option<Vec<u8>>, JobErr> {
        let cancel = AtomicBool::new(false);
        run(kind, input, &JobCx { cancel: &cancel, on_worker: false, shm: None })
    }

    fn u64le(v: &[u8]) -> u64 {
        u64::from_le_bytes(v.try_into().expect("8 bytes"))
    }

    #[test]
    fn supported_kinds() {
        assert!(!supported(0));
        for k in 1..=7 {
            assert!(supported(k), "{k}");
        }
        assert!(!supported(8));
        assert!(!supported(0x100));
        assert!(!supported(0x700));
        // the image kinds, 0x0500 to 0x0508
        for k in 1280..=1289 {
            assert!(supported(k), "{k}");
        }
        assert!(!supported(1279));
        assert!(!supported(1290));
        assert!(!supported(u32::MAX));
        assert_eq!(KIND_FILL, 7);
        // Output text, 0x0600 and 0x0601 (ABI 1.2): 1536 here, the window kind below.
        assert_eq!(KIND_OUTTEXT, 1536);
        assert!(supported(1536));
        assert!(!supported(1535));
        // The window kind, 1537 (ABI 1.2), and the one over a growing store,
        // 1538 (ABI 1.3): the next one up is not a kind.
        assert_eq!(KIND_OUTTEXT_WINDOW, 1537);
        assert!(supported(1537));
        assert_eq!(KIND_OUTTEXT_STORE_WINDOW, 1538);
        assert!(supported(1538));
        assert!(!supported(1539));
        // The palette kinds, 0x0800 to 0x0802.
        assert_eq!((KIND_PALETTE, KIND_PALETTE_SCHEMA, KIND_PALETTE_READABLE), (2048, 2049, 2050));
        for k in 2048..=2050 {
            assert!(supported(k), "{k}");
        }
        assert!(!supported(2047));
        assert!(!supported(2051));
        assert!(!supported(0x0800 + 3));
    }

    #[test]
    fn palette_kinds_run_the_palette_functions() {
        let out = run_free(KIND_PALETTE, b"JNP 1\nkind dark\n").unwrap().unwrap();
        let text = String::from_utf8(out).unwrap();
        assert!(text.starts_with("JNP 1\ntheme "), "{text}");
        assert!(text.contains("\nt canvas #1e1e1e "), "{text}");
        let schema = run_free(KIND_PALETTE_SCHEMA, b"ignored").unwrap().unwrap();
        assert_eq!(schema, crate::palette::wire::schema().into_bytes());
        let c = run_free(KIND_PALETTE_READABLE, b"#000000 #ffffff").unwrap().unwrap();
        assert_eq!(c, b"#000000\n");
    }

    #[test]
    fn palette_kinds_report_bad_input_as_job_errors() {
        match run_free(KIND_PALETTE, b"JNP 1\nkind dark\nx y\n") {
            Err(JobErr::Err(m)) => assert!(m.starts_with("palette input line 3: "), "{m}"),
            other => panic!("expected an error, got {other:?}"),
        }
        match run_free(KIND_PALETTE_READABLE, b"red blue") {
            Err(JobErr::Err(m)) => assert!(m.starts_with("palette readable: "), "{m}"),
            other => panic!("expected an error, got {other:?}"),
        }
    }

    fn window_request(text: &[u8], head: u32, tail: u32) -> Vec<u8> {
        let mut r = Vec::new();
        r.extend_from_slice(&(text.as_ptr() as usize as u64).to_ne_bytes());
        r.extend_from_slice(&(text.len() as u64).to_ne_bytes());
        r.extend_from_slice(&head.to_ne_bytes());
        r.extend_from_slice(&tail.to_ne_bytes());
        r
    }

    /// Kind 1537's request holds the address of the caller's text, which the
    /// caller keeps alive and unchanged (the header's rule for a call and for
    /// a submit), so it runs the same way on every path: a worker reads the
    /// text as `jnv_call` does, and the doc is `build_window`'s.
    #[test]
    fn the_window_kind_runs_on_a_worker_and_in_call() {
        let text = b"a\n\x1b[31mb\nc\nd";
        let req = window_request(text, 1, 1);
        let want = crate::outtext::window::build_window(text, 1, 1).unwrap();
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        assert_eq!(run(KIND_OUTTEXT_WINDOW, &req, &cx), Ok(Some(want)));
        assert_eq!(run_free(KIND_OUTTEXT_WINDOW, &req), run(KIND_OUTTEXT_WINDOW, &req, &cx));
        // The full build runs the same on both paths too.
        assert_eq!(run(KIND_OUTTEXT, text, &cx), run_free(KIND_OUTTEXT, text));
        // A bad request is an error.
        assert!(matches!(run(KIND_OUTTEXT_WINDOW, &req[..23], &cx), Err(JobErr::Err(_))));
        assert!(matches!(run_free(KIND_OUTTEXT_WINDOW, &[0u8; 25]), Err(JobErr::Err(_))));
    }

    #[test]
    fn nop_gives_no_result() {
        assert_eq!(run_free(KIND_NOP, b"anything"), Ok(None));
        assert_eq!(run_free(KIND_NOP, b""), Ok(None));
    }

    #[test]
    fn echo_copies_the_input() {
        assert_eq!(run_free(KIND_ECHO, b"a\0b"), Ok(Some(b"a\0b".to_vec())));
        assert_eq!(run_free(KIND_ECHO, b""), Ok(Some(Vec::new())));
    }

    #[test]
    fn bytesum_is_a_wrapping_u64_le_sum() {
        let r = run_free(KIND_BYTESUM, &[1, 2, 255]).unwrap().unwrap();
        assert_eq!(r.len(), 8);
        assert_eq!(u64le(&r), 258);
        assert_eq!(u64le(&run_free(KIND_BYTESUM, b"").unwrap().unwrap()), 0);
        let big = vec![200u8; 1 << 20];
        assert_eq!(
            u64le(&run_free(KIND_BYTESUM, &big).unwrap().unwrap()),
            200 * (1 << 20)
        );
    }

    #[test]
    fn ptr_reports_the_address_read() {
        let data = vec![9u8; 64];
        let r = run_free(KIND_PTR, &data).unwrap().unwrap();
        assert_eq!(u64le(&r), data.as_ptr() as u64);
        let r = run_free(KIND_PTR, &data[5..]).unwrap().unwrap();
        assert_eq!(u64le(&r), data.as_ptr() as u64 + 5);
    }

    #[test]
    fn sleep_sleeps_and_reports_milliseconds() {
        let t = Instant::now();
        let r = run_free(KIND_SLEEP, &20u32.to_le_bytes()).unwrap().unwrap();
        let el = t.elapsed();
        assert!(el >= Duration::from_millis(20), "{el:?}");
        assert!(el < Duration::from_millis(500), "{el:?}");
        let slept = u32::from_le_bytes(r.as_slice().try_into().unwrap());
        assert!((20..500).contains(&slept), "{slept}");
        assert_eq!(run_free(KIND_SLEEP, &0u32.to_le_bytes()), Ok(Some(0u32.to_le_bytes().to_vec())));
    }

    #[test]
    fn sleep_cancelled_from_another_thread_within_50ms() {
        let cancel = Arc::new(AtomicBool::new(false));
        let c2 = cancel.clone();
        let setter = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            let at = Instant::now();
            c2.store(true, Ordering::Relaxed);
            at
        });
        let start = Instant::now();
        let r = run(KIND_SLEEP, &5000u32.to_le_bytes(), &JobCx { cancel: &cancel, on_worker: false, shm: None });
        let done = Instant::now();
        let set_at = setter.join().unwrap();
        assert_eq!(r, Err(JobErr::Cancelled));
        let lag = done.duration_since(set_at);
        assert!(lag < Duration::from_millis(50), "noticed after {lag:?}");
        assert!(done.duration_since(start) < Duration::from_millis(1000));
    }

    #[test]
    fn sleep_with_cancel_already_set_returns_at_once() {
        let cancel = AtomicBool::new(true);
        let t = Instant::now();
        let r = run(KIND_SLEEP, &5000u32.to_le_bytes(), &JobCx { cancel: &cancel, on_worker: false, shm: None });
        assert_eq!(r, Err(JobErr::Cancelled));
        assert!(t.elapsed() < Duration::from_millis(50));
    }

    #[test]
    fn sleep_rejects_wrong_input_lengths() {
        let want = Err(JobErr::Err("SLEEP wants 4 bytes (u32 milliseconds)".to_string()));
        assert_eq!(run_free(KIND_SLEEP, b""), want);
        assert_eq!(run_free(KIND_SLEEP, &[1, 0, 0]), want);
        assert_eq!(run_free(KIND_SLEEP, &[1, 0, 0, 0, 0]), want);
    }

    #[test]
    fn panic_kind_panics_and_guard_catches_it() {
        let m = crate::runtime::panic::guard(|| run_free(KIND_PANIC, b"boom")).unwrap_err();
        assert!(m.contains("jnv test panic: boom"), "{m}");
        assert!(m.contains("jobs.rs"), "{m}");
        let m = crate::runtime::panic::guard(|| run_free(KIND_PANIC, &[0xff, b'x'])).unwrap_err();
        assert!(m.contains("jnv test panic: \u{fffd}x"), "{m}");
    }

    #[test]
    fn fill_pattern() {
        let n: u64 = 1000;
        let v = run_free(KIND_FILL, &n.to_le_bytes()).unwrap().unwrap();
        assert_eq!(v.len(), 1000);
        for i in [0usize, 1, 249, 250, 251, 252, 501, 502, 753, 999] {
            assert_eq!(v[i] as usize, i % 251, "index {i}");
        }
        assert!(v.iter().enumerate().all(|(i, &b)| b as usize == i % 251));
        let v = run_free(KIND_FILL, &(251u64 * 3).to_le_bytes()).unwrap().unwrap();
        assert_eq!(v.len(), 753);
        assert_eq!(v[752], 250);
        assert_eq!(run_free(KIND_FILL, &0u64.to_le_bytes()), Ok(Some(Vec::new())));
        let v = run_free(KIND_FILL, &1u64.to_le_bytes()).unwrap().unwrap();
        assert_eq!(v, vec![0u8]);
        let v = run_free(KIND_FILL, &(64u64 << 20).to_le_bytes()).unwrap().unwrap();
        assert_eq!(v.len(), 64 << 20);
        assert_eq!(v[12345] as usize, 12345 % 251);
        assert_eq!(v[(64 << 20) - 1] as usize, ((64 << 20) - 1) % 251);
    }

    #[test]
    fn fill_rejects_bad_input() {
        let want_len = Err(JobErr::Err("FILL wants 8 bytes (u64 length)".to_string()));
        assert_eq!(run_free(KIND_FILL, b""), want_len);
        assert_eq!(run_free(KIND_FILL, &[0; 7]), want_len);
        assert_eq!(run_free(KIND_FILL, &[0; 9]), want_len);
        let over = (1u64 << 30) + 1;
        match run_free(KIND_FILL, &over.to_le_bytes()) {
            Err(JobErr::Err(m)) => assert!(m.contains("1 GiB"), "{m}"),
            other => panic!("expected an error, got {other:?}"),
        }
        assert!(matches!(run_free(KIND_FILL, &u64::MAX.to_le_bytes()), Err(JobErr::Err(_))));
    }

    #[test]
    fn only_a_prepare_or_a_probe_asks_for_the_fonts_of_the_process() {
        use crate::runtime::abi::*;
        let asking: Vec<u32> = (0..0x1000).filter(|k| reads_fonts(*k)).collect();
        assert_eq!(asking, [KIND_IMAGE_PROBE, KIND_IMAGE_PREPARE], "an SVG with text starts the font search, and nothing else does");
        // every kind that writes a file is told apart from them
        assert!(!reads_fonts(KIND_IMAGE_QUERY) && writes_files(KIND_IMAGE_QUERY));
    }

    #[test]
    fn an_os_error_is_told_by_its_kind_and_number_and_never_by_the_c_librarys_text() {
        use std::io::{Error, ErrorKind};
        assert_eq!(os_error_text(&Error::from_raw_os_error(libc::ENOENT)), "entity not found (os error 2)");
        assert_eq!(os_error_text(&Error::from_raw_os_error(libc::EACCES)), "permission denied (os error 13)");
        assert_eq!(os_error_text(&Error::from_raw_os_error(libc::EEXIST)), "entity already exists (os error 17)");
        assert_eq!(os_error_text(&Error::from_raw_os_error(libc::ENOMEM)), "out of memory (os error 12)");
        // a code Rust has no kind for still says its number, and the C library's words are not in it
        let e = Error::from_raw_os_error(libc::EMFILE);
        let told = os_error_text(&e);
        assert_eq!(told, format!("{} (os error {})", e.kind(), libc::EMFILE));
        let c_text = e.to_string().replace(&format!(" (os error {})", libc::EMFILE), "");
        assert!(!told.contains(&c_text), "{told:?} holds the text of the C library, {c_text:?}");
        // an error that is no OS error says what its maker wrote
        assert_eq!(os_error_text(&Error::new(ErrorKind::InvalidInput, "workers must be 1 to 64")), "workers must be 1 to 64");
        assert_eq!(os_error_text(&Error::from(ErrorKind::WriteZero)), ErrorKind::WriteZero.to_string());
    }

    #[test]
    fn unknown_kind_is_an_error() {
        for k in [0u32, 8, 0x100, 2047, 2051, u32::MAX] {
            assert_eq!(
                run_free(k, b"x"),
                Err(JobErr::Err(format!("unknown kind {k}")))
            );
        }
    }
}
