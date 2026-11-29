//! SVG files that ask the engine for the impossible: chains of thousands of
//! masks that use masks, DAGs that make a drawing visit the same element
//! two to the thirtieth times, a layer for each of hundreds of nested
//! opacity groups, a pattern tile of 3.6 GB, a 20000 x 20000 picture, an
//! entity expanded into gigabytes, a selector that recurses past the end of
//! the stack or backtracks for ever, a drawing that takes hours. Each is a few
//! hundred bytes to a few megabytes of text, in a notebook output or a file
//! opened from the web, and the library runs inside Neovim: whatever the
//! input, the answer is a picture or a message, in seconds, in bounded
//! memory, never a crash, a hang or a killed editor.
//!
//! An SVG is read and drawn in a process of its own, so these cases also say
//! what becomes of that process: it ends with its job, whoever ends the job.
//!
//! Every case runs on a real worker of the library (`jnv_open`, `jnv_submit`,
//! `jnv_poll`: the worker stack, the pool, the C boundary). The cases that
//! measure memory run the case in a child process of this test binary and
//! read its peak resident size.
//!
//! Real SVGs of the kinds notebooks have (matplotlib shapes, soft masks,
//! text) must keep drawing: the limits are for what no drawing needs.

use std::ffi::{c_char, OsStr};
use std::fmt::Write as _;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::ptr::null_mut;
use std::sync::{PoisonError, RwLock};
use std::time::{Duration, Instant};

use base64::Engine;
use jupynvim::runtime::abi::{JnvBuf, JnvDone, CANCELLED, OK};
use jupynvim::image::isolate::{self, last_child};

const PROBE: u32 = 1280;
const PREPARE: u32 = 1281;

const NS: &str = "xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"";

fn fixture(name: &str) -> Vec<u8> {
    let p = format!("{}/../../tests/fixtures/images/{}", env!("CARGO_MANIFEST_DIR"), name);
    std::fs::read(&p).unwrap_or_else(|e| panic!("fixture {p}: {e}"))
}

// ------------------------------------------------------------ the library

/// What a job answered.
struct Answer {
    status: i32,
    bytes: Vec<u8>,
}

impl Answer {
    fn ok(self) -> Vec<u8> {
        assert_eq!(self.status, OK, "the job failed: {}", String::from_utf8_lossy(&self.bytes));
        self.bytes
    }
    fn message(self) -> String {
        assert_ne!(self.status, OK, "the job was expected to fail");
        String::from_utf8_lossy(&self.bytes).into_owned()
    }
    /// The job ran out of time, which says nothing about what else it would have answered.
    fn is_the_clock(&self) -> bool {
        self.status != OK && is_the_clock_text(&self.bytes)
    }
}

/// Every job of this binary holds this shared; a rerun holds it alone.
static JOBS: RwLock<()> = RwLock::new(());
/// How long a case runs again and again, alone, before the test gives up on it.
const RERUN_TIME: Duration = Duration::from_secs(180);

/// A case that depends on a wall clock, in any way. This binary runs the
/// heaviest jobs of the library side by side, on a machine or a runner that
/// may be busy or slow, so a run can come out late with nothing wrong. Such a
/// run (`Err`, and why) has shown nothing about what the test looks for: it
/// neither passes nor fails the test, and the case runs again with no other
/// job of this binary beside it, for as long as a burst of load lasts. Only a
/// case that stays late fails, and then it is the answer that is wrong.
fn rerun<T>(run: impl FnMut() -> Result<T, String>) -> T {
    rerun_for(RERUN_TIME, run)
}

fn rerun_for<T>(time: Duration, mut run: impl FnMut() -> Result<T, String>) -> T {
    let first = {
        let _beside_the_others = JOBS.read().unwrap_or_else(PoisonError::into_inner);
        run()
    };
    let mut why = match first {
        Ok(v) => return v,
        Err(why) => why,
    };
    let mut spent = Duration::ZERO;
    while spent < time {
        println!("JNV_HOSTILE_RERUN {} after {why}", std::thread::current().name().unwrap_or(""));
        let _alone = JOBS.write().unwrap_or_else(PoisonError::into_inner);
        let t = Instant::now();
        match run() {
            Ok(v) => return v,
            Err(e) => why = e,
        }
        spent += t.elapsed();
    }
    panic!("{why}, and so in every run for {time:?}, with no other job beside it");
}

/// A case held to a wall clock limit: `run` says what it answered and how long that took.
fn within<T>(limit: Duration, mut run: impl FnMut() -> (T, Duration)) -> (T, Duration) {
    rerun(|| {
        let (v, took) = run();
        if took < limit {
            Ok((v, took))
        } else {
            Err(format!("took {took:?}, over its limit of {limit:?}"))
        }
    })
}

/// A job held to a wall clock limit, on a worker of a fresh context.
fn job_within(limit: Duration, kind: u32, req: Vec<u8>) -> (Answer, Duration) {
    within(limit, || job_on_worker(kind, req.clone(), LIMIT))
}

/// Run one job on a worker of a fresh context and wait for its answer, with no wall clock limit.
fn on_worker(kind: u32, req: Vec<u8>, limit: Duration) -> (Answer, Duration) {
    let _beside_the_others = JOBS.read().unwrap_or_else(PoisonError::into_inner);
    job_on_worker(kind, req, limit)
}

/// A job whose test looks for any answer but the clock's, within the budget:
/// the job's own clock is wall time too, so it can answer first, rightly.
fn answered(kind: u32, req: Vec<u8>) -> (Answer, Duration) {
    rerun(|| {
        let (a, took) = job_on_worker(kind, req.clone(), LIMIT);
        if a.is_the_clock() {
            Err(format!("out of time after {took:?}"))
        } else if took >= BUDGET {
            Err(format!("took {took:?}, over the budget"))
        } else {
            Ok((a, took))
        }
    })
}

/// The input (and the source it points at) stays valid for the rest of the
/// process: the job reads it in place.
fn job_on_worker(kind: u32, req: Vec<u8>, limit: Duration) -> (Answer, Duration) {
    let req: &'static [u8] = Box::leak(req.into_boxed_slice());
    // SAFETY: the C boundary as the editor uses it; every pointer is valid for the call.
    unsafe {
        let mut err: *mut JnvBuf = null_mut();
        let ctx = jupynvim::jnv_open(1, &mut err);
        assert!(!ctx.is_null(), "jnv_open");
        let mut job = 0u64;
        let st = jupynvim::jnv_submit(ctx, kind, 1, req.as_ptr() as *const c_char, req.len(), &mut job);
        assert_eq!(st, OK, "jnv_submit");
        let t = Instant::now();
        let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 1];
        loop {
            let n = jupynvim::jnv_poll(ctx, done.as_mut_ptr(), 1);
            if n == 1 {
                break;
            }
            assert!(t.elapsed() < limit, "no answer after {limit:?}: the job hangs");
            std::thread::sleep(Duration::from_millis(2));
        }
        let took = t.elapsed();
        let bytes = if done[0].result.is_null() {
            Vec::new()
        } else {
            let b = std::slice::from_raw_parts((*done[0].result).ptr, (*done[0].result).len).to_vec();
            jupynvim::jnv_buf_free(done[0].result);
            b
        };
        jupynvim::jnv_close(ctx);
        (Answer { status: done[0].status, bytes }, took)
    }
}

fn probe_req(src: &[u8]) -> Vec<u8> {
    let mut r = b"JIP1".to_vec();
    r.extend_from_slice(&[0, 0, 0, 0]);
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    r
}

/// A PREPARE of `src` drawn at w x h (one pixel per cell, the direct medium: no shared memory).
fn prepare_req(src: &[u8], w: u32, h: u32) -> Vec<u8> {
    let mut r = b"JIQ1".to_vec();
    r.extend_from_slice(&1u32.to_le_bytes());
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    // enc auto, static mode, direct medium, flags (virtual placement), mime from the bytes
    r.extend_from_slice(&[0, 0, 1, 2, 0, 0]);
    for v in [w.min(65535) as u16, h.min(65535) as u16, 1, 1, 0] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for v in [w, h, 0, 128, 1] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    r.extend_from_slice(&0x00ab_cdefu32.to_le_bytes());
    r
}

/// The sources live for the rest of the process (the jobs read them in place).
fn keep(v: Vec<u8>) -> &'static [u8] {
    Box::leak(v.into_boxed_slice())
}

#[test]
fn a_run_over_its_limit_shows_nothing_and_runs_again_alone() {
    let mut runs = 0;
    let (got, _) = within(Duration::from_millis(200), || {
        runs += 1;
        match runs {
            1 => assert!(JOBS.try_write().is_err(), "the first run is beside the others"),
            _ => assert!(JOBS.try_read().is_err(), "a rerun is alone"),
        }
        (runs, Duration::from_millis(if runs < 3 { 380 } else { 20 }))
    });
    assert_eq!(got, 3);
}

#[test]
#[should_panic(expected = "late, and so in every run for 50ms, with no other job beside it")]
fn a_case_that_stays_over_its_limit_fails() {
    rerun_for(Duration::from_millis(50), || -> Result<(), String> {
        std::thread::sleep(Duration::from_millis(30));
        Err("late".to_string())
    });
}

// ------------------------------------------------------------- the inputs

/// A chain of `n` links of one kind: the first link is used by the drawing,
/// each one uses the next, the last one is plain. Every link names an
/// element that exists, so the converter follows it.
#[derive(Clone, Copy, Debug)]
enum Link {
    MaskChild,
    MaskAttr,
    ClipAttr,
    ClipChild,
    Pattern,
    FeImage,
    Marker,
    MaskCss,
}

const LINKS: [Link; 8] = [Link::MaskChild, Link::MaskAttr, Link::ClipAttr, Link::ClipChild, Link::Pattern, Link::FeImage, Link::Marker, Link::MaskCss];

const PLAIN: &str = "<rect width=\"10\" height=\"10\" fill=\"#00aa00\"/>";

fn chain(kind: Link, n: usize) -> Vec<u8> {
    let mut s = format!("<svg {NS} width=\"10\" height=\"10\" viewBox=\"0 0 10 10\"><defs>");
    match kind {
        Link::MaskChild => {
            for i in 0..n {
                let _ = write!(s, "<mask id=\"m{i}\"><rect width=\"10\" height=\"10\" fill=\"#fff\" mask=\"url(#m{})\"/></mask>", i + 1);
            }
            let _ = write!(s, "<mask id=\"m{n}\"><rect width=\"10\" height=\"10\" fill=\"#fff\"/></mask></defs><rect width=\"10\" height=\"10\" fill=\"#00aa00\" mask=\"url(#m0)\"/>");
        }
        Link::MaskAttr => {
            for i in 0..n {
                let _ = write!(s, "<mask id=\"m{i}\" mask=\"url(#m{})\"><rect width=\"10\" height=\"10\" fill=\"#fff\"/></mask>", i + 1);
            }
            let _ = write!(s, "<mask id=\"m{n}\"><rect width=\"10\" height=\"10\" fill=\"#fff\"/></mask></defs><rect width=\"10\" height=\"10\" fill=\"#00aa00\" mask=\"url(#m0)\"/>");
        }
        Link::ClipAttr => {
            for i in 0..n {
                let _ = write!(s, "<clipPath id=\"c{i}\" clip-path=\"url(#c{})\"><rect width=\"10\" height=\"10\"/></clipPath>", i + 1);
            }
            let _ = write!(s, "<clipPath id=\"c{n}\"><rect width=\"10\" height=\"10\"/></clipPath></defs><rect width=\"10\" height=\"10\" fill=\"#00aa00\" clip-path=\"url(#c0)\"/>");
        }
        Link::ClipChild => {
            for i in 0..n {
                let _ = write!(s, "<clipPath id=\"c{i}\"><rect width=\"10\" height=\"10\" clip-path=\"url(#c{})\"/></clipPath>", i + 1);
            }
            let _ = write!(s, "<clipPath id=\"c{n}\"><rect width=\"10\" height=\"10\"/></clipPath></defs><rect width=\"10\" height=\"10\" fill=\"#00aa00\" clip-path=\"url(#c0)\"/>");
        }
        Link::Pattern => {
            for i in 0..n {
                let _ = write!(
                    s,
                    "<pattern id=\"p{i}\" width=\"10\" height=\"10\" patternUnits=\"userSpaceOnUse\"><rect width=\"10\" height=\"10\" fill=\"url(#p{})\"/></pattern>",
                    i + 1
                );
            }
            let _ = write!(
                s,
                "<pattern id=\"p{n}\" width=\"10\" height=\"10\" patternUnits=\"userSpaceOnUse\">{PLAIN}</pattern></defs><rect width=\"10\" height=\"10\" fill=\"url(#p0)\"/>"
            );
        }
        Link::FeImage => {
            for i in 0..n {
                let _ = write!(s, "<filter id=\"f{i}\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feImage xlink:href=\"#e{i}\"/></filter>");
                let _ = write!(s, "<rect id=\"e{i}\" width=\"10\" height=\"10\" fill=\"#00aa00\" filter=\"url(#f{})\"/>", i + 1);
            }
            let _ = write!(
                s,
                "<filter id=\"f{n}\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feFlood flood-color=\"#00aa00\"/></filter></defs><rect width=\"10\" height=\"10\" fill=\"#00aa00\" filter=\"url(#f0)\"/>"
            );
        }
        Link::Marker => {
            for i in 0..n {
                let _ = write!(
                    s,
                    "<marker id=\"k{i}\" markerWidth=\"4\" markerHeight=\"4\" markerUnits=\"userSpaceOnUse\"><path d=\"M0 0 L4 4\" stroke=\"#00aa00\" marker-end=\"url(#k{})\"/></marker>",
                    i + 1
                );
            }
            let _ = write!(
                s,
                "<marker id=\"k{n}\" markerWidth=\"4\" markerHeight=\"4\" markerUnits=\"userSpaceOnUse\"><path d=\"M0 0 L4 4\" stroke=\"#00aa00\"/></marker></defs><path d=\"M1 1 L9 9\" stroke=\"#00aa00\" marker-end=\"url(#k0)\"/>"
            );
        }
        Link::MaskCss => {
            // the links are made by style rules, not by attributes
            s.push_str("<style>");
            for i in 0..n {
                let _ = write!(s, "#m{i}{{mask:url(#m{})}}", i + 1);
            }
            s.push_str("</style>");
            for i in 0..=n {
                let _ = write!(s, "<mask id=\"m{i}\"><rect width=\"10\" height=\"10\" fill=\"#fff\"/></mask>");
            }
            s.push_str("</defs><rect width=\"10\" height=\"10\" fill=\"#00aa00\" mask=\"url(#m0)\"/>");
        }
    }
    s.push_str("</svg>");
    s.into_bytes()
}

/// A DAG of depth `n`: each link uses the next one twice, so the drawing
/// has two to the n paths. A few kilobytes.
fn dag(kind: &str, n: usize) -> Vec<u8> {
    let mut s = format!("<svg {NS} width=\"100\" height=\"100\" viewBox=\"0 0 100 100\"><defs>");
    match kind {
        "mask" => {
            for i in 0..n {
                let _ = write!(
                    s,
                    "<mask id=\"m{i}\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"100\" height=\"100\"><rect width=\"100\" height=\"50\" fill=\"#fff\" mask=\"url(#m{j})\"/><rect y=\"50\" width=\"100\" height=\"50\" fill=\"#fff\" mask=\"url(#m{j})\"/></mask>",
                    j = i + 1
                );
            }
            let _ = write!(s, "<mask id=\"m{n}\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"100\" height=\"100\"><rect width=\"100\" height=\"100\" fill=\"#fff\"/></mask></defs><rect width=\"100\" height=\"100\" fill=\"#00aa00\" mask=\"url(#m0)\"/>");
        }
        "clip" => {
            for i in 0..n {
                let _ = write!(
                    s,
                    "<clipPath id=\"c{i}\"><rect width=\"100\" height=\"50\" clip-path=\"url(#c{j})\"/><rect y=\"50\" width=\"100\" height=\"50\" clip-path=\"url(#c{j})\"/></clipPath>",
                    j = i + 1
                );
            }
            let _ = write!(s, "<clipPath id=\"c{n}\"><rect width=\"100\" height=\"100\"/></clipPath></defs><rect width=\"100\" height=\"100\" fill=\"#00aa00\" clip-path=\"url(#c0)\"/>");
        }
        "pattern" => {
            for i in 0..n {
                let _ = write!(
                    s,
                    "<pattern id=\"p{i}\" width=\"100\" height=\"100\" patternUnits=\"userSpaceOnUse\"><rect width=\"100\" height=\"50\" fill=\"url(#p{j})\"/><rect y=\"50\" width=\"100\" height=\"50\" fill=\"url(#p{j})\"/></pattern>",
                    j = i + 1
                );
            }
            let _ = write!(s, "<pattern id=\"p{n}\" width=\"100\" height=\"100\" patternUnits=\"userSpaceOnUse\"><rect width=\"100\" height=\"100\" fill=\"#00aa00\"/></pattern></defs><rect width=\"100\" height=\"100\" fill=\"url(#p0)\"/>");
        }
        "marker" => {
            // a marker on each of the three vertices of a path whose markers have markers
            for i in 0..n {
                let _ = write!(
                    s,
                    "<marker id=\"k{i}\" markerWidth=\"4\" markerHeight=\"4\" markerUnits=\"userSpaceOnUse\"><path d=\"M0 0 L2 2 L4 0\" stroke=\"#00aa00\" marker-start=\"url(#k{j})\" marker-mid=\"url(#k{j})\" marker-end=\"url(#k{j})\"/></marker>",
                    j = i + 1
                );
            }
            let _ = write!(s, "<marker id=\"k{n}\" markerWidth=\"4\" markerHeight=\"4\" markerUnits=\"userSpaceOnUse\"><path d=\"M0 0 L4 4\" stroke=\"#00aa00\"/></marker></defs><path d=\"M10 10 L50 50 L90 10\" stroke=\"#00aa00\" marker-start=\"url(#k0)\" marker-mid=\"url(#k0)\" marker-end=\"url(#k0)\"/>");
        }
        other => panic!("no DAG of {other}"),
    }
    s.push_str("</svg>");
    s.into_bytes()
}

/// An SVG with a data URI picture inside (base64 of `inner`).
fn with_picture(mime: &str, inner: &[u8]) -> Vec<u8> {
    let b64 = base64::engine::general_purpose::STANDARD.encode(inner);
    format!(
        "<svg {NS} width=\"20\" height=\"20\" viewBox=\"0 0 20 20\"><rect width=\"20\" height=\"20\" fill=\"#00aa00\"/><image x=\"0\" y=\"0\" width=\"20\" height=\"20\" xlink:href=\"data:{mime};base64,{b64}\"/></svg>"
    )
    .into_bytes()
}

/// A 1-bit gray PNG of `w` x `h` zero pixels: tens of kilobytes for a picture of 400 million pixels.
fn huge_png(w: u32, h: u32) -> Vec<u8> {
    use std::io::Write;
    let chunk = |ty: &[u8; 4], data: &[u8]| {
        let mut c = (data.len() as u32).to_be_bytes().to_vec();
        let mut body = ty.to_vec();
        body.extend_from_slice(data);
        c.extend_from_slice(&body);
        c.extend_from_slice(&crc32(&body).to_be_bytes());
        c
    };
    let mut ihdr = Vec::new();
    ihdr.extend_from_slice(&w.to_be_bytes());
    ihdr.extend_from_slice(&h.to_be_bytes());
    ihdr.extend_from_slice(&[1, 0, 0, 0, 0]);
    let row = vec![0u8; 1 + (w as usize).div_ceil(8)];
    let mut z = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
    for _ in 0..h {
        z.write_all(&row).unwrap();
    }
    let mut out = b"\x89PNG\r\n\x1a\n".to_vec();
    out.extend_from_slice(&chunk(b"IHDR", &ihdr));
    out.extend_from_slice(&chunk(b"IDAT", &z.finish().unwrap()));
    out.extend_from_slice(&chunk(b"IEND", &[]));
    out
}

fn crc32(data: &[u8]) -> u32 {
    let mut c = 0xffff_ffffu32;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { 0xedb8_8320 ^ (c >> 1) } else { c >> 1 };
        }
    }
    !c
}

// -------------------------------------------------------------- the checks

const LIMIT: Duration = Duration::from_secs(60);

const LINKED: &str = "could not read the SVG: the SVG links too many elements into one another";
const RULES: &str = "could not read the SVG: the SVG has too many style rules for its elements";

/// PROBE and PREPARE both refuse `svg` with this message, in time.
fn refused_by_both(svg: &[u8], what: &str, want: &str) {
    let src = keep(svg.to_vec());
    let (a, _) = answered(PROBE, probe_req(src));
    assert_eq!(a.message(), want, "{what}: PROBE");
    let (a, _) = answered(PREPARE, prepare_req(src, 20, 20));
    assert_eq!(a.message(), want, "{what}: PREPARE");
}

/// PROBE and PREPARE both answer (a picture), in time.
fn drawn_by_both(svg: &[u8], what: &str) {
    let src = keep(svg.to_vec());
    let (a, _) = answered(PROBE, probe_req(src));
    let o = a.ok();
    assert_eq!(&o[..4], b"JIO1", "{what}");
    assert_eq!(u32::from_le_bytes(o[8..12].try_into().unwrap()), 10, "{what}: PROBE sees a 10 px wide SVG");
    let (a, _) = answered(PREPARE, prepare_req(src, 20, 20));
    let o = a.ok();
    assert_eq!(&o[..4], b"JIR1", "{what}");
}

#[test]
fn a_chain_of_twenty_thousand_links_is_refused_for_every_kind() {
    for kind in LINKS {
        // (twenty thousand style rules are over the limit of rules of a file, before any link is followed)
        let want = if matches!(kind, Link::MaskCss) { RULES } else { LINKED };
        refused_by_both(&chain(kind, 20_000), &format!("{kind:?}"), want);
    }
    // links made by a style sheet of a size files can have: the converter follows them and stops
    refused_by_both(&chain(Link::MaskCss, 5_000), "MaskCss 5,000", LINKED);
}

/// `n` rules and `n` elements, each element matched by one rule.
fn css_bomb(n: usize) -> Vec<u8> {
    let mut s = format!("<svg {NS} width=\"10\" height=\"10\" viewBox=\"0 0 10 10\"><style>");
    for i in 0..n {
        let _ = write!(s, ".k{i}{{fill:#00aa00}}");
    }
    s.push_str("</style>");
    for i in 0..n {
        let _ = write!(s, "<rect class=\"k{i}\" width=\"1\" height=\"1\"/>");
    }
    s.push_str("</svg>");
    s.into_bytes()
}

/// `rules` rules that name an element nothing is called, over `elements` elements: a test that fails
/// at the first look, so the limit of the tests is reached with the least processor time there is.
fn rules_over_elements(rules: usize, elements: usize) -> Vec<u8> {
    let mut s = format!("<svg {NS} width=\"10\" height=\"10\" viewBox=\"0 0 10 10\"><style>");
    for i in 0..rules {
        let _ = write!(s, "q{i}{{fill:#00aa00}}");
    }
    s.push_str("</style>");
    s.push_str(&"<rect width=\"1\" height=\"1\"/>".repeat(elements));
    s.push_str("</svg>");
    s.into_bytes()
}

#[test]
fn a_style_sheet_of_many_rules_over_many_elements_is_refused_in_time() {
    // every rule is tried on every element: 60,000 rules over 60,000 elements are 3.6 billion tests,
    // and the limit of the rules stops them before they are read; within that limit, 2,000 rules over
    // 50,100 elements are past the limit of 100 million tests, and that limit is what stops them
    for (what, svg) in [("60,000 rules", css_bomb(60_000)), ("2,000 rules", rules_over_elements(2_000, 50_100))] {
        let src = keep(svg);
        for kind in [PROBE, PREPARE] {
            let req = if kind == PROBE { probe_req(src) } else { prepare_req(src, 20, 20) };
            let (a, _) = answered(kind, req);
            assert_eq!(a.message(), RULES, "kind {kind}, {what}");
        }
    }
    // the same rules under that limit are read and drawn
    let src = keep(rules_over_elements(2_000, 40_000));
    let (a, _) = answered(PREPARE, prepare_req(src, 20, 20));
    assert_eq!(&a.ok()[..4], b"JIR1");
    // a style sheet and an SVG of the size real files have is read and drawn
    let mut s = format!("<svg {NS} width=\"10\" height=\"10\" viewBox=\"0 0 10 10\"><style>");
    for i in 0..300 {
        let _ = write!(s, ".k{i}{{fill:#00aa00}}");
    }
    s.push_str("</style>");
    for i in 0..30_000 {
        let _ = write!(s, "<rect class=\"k{}\" width=\"1\" height=\"1\"/>", i % 300);
    }
    s.push_str("</svg>");
    let src = keep(s.into_bytes());
    let (a, _) = answered(PREPARE, prepare_req(src, 20, 20));
    assert_eq!(&a.ok()[..4], b"JIR1");
}

#[test]
fn a_chain_of_four_hundred_links_is_drawn_for_every_kind() {
    for kind in LINKS {
        drawn_by_both(&chain(kind, 400), &format!("{kind:?}"));
    }
}

#[test]
fn a_chain_of_five_hundred_patterns_fits_the_worker_stack() {
    // the deepest links the converter allows (512 levels) of the kind that
    // takes the most stack per link
    for kind in [Link::Pattern, Link::Marker, Link::MaskChild, Link::FeImage] {
        drawn_by_both(&chain(kind, 500), &format!("{kind:?} 500"));
    }
}

#[test]
fn a_dag_of_thirty_levels_answers_within_ten_seconds() {
    for kind in ["mask", "clip", "pattern", "marker"] {
        let src = keep(dag(kind, 30));
        // PROBE reads the SVG and nothing more: a message or a size, fast
        let (a, took) = job_within(BUDGET, PROBE, probe_req(src));
        println!("DAG {kind} PROBE {took:?} {}", if a.status == OK { "ok".into() } else { String::from_utf8_lossy(&a.bytes).into_owned() });
        // PREPARE would draw two to the thirtieth paths: a message, fast
        let (a, took) = job_within(BUDGET, PREPARE, prepare_req(src, 100, 100));
        println!("DAG {kind} PREPARE {took:?} {}", if a.status == OK { "ok".into() } else { String::from_utf8_lossy(&a.bytes).into_owned() });
        let m = a.message();
        assert!(
            m.starts_with("could not read the SVG") || m.contains("takes too long") || m.contains("too much memory"),
            "{kind}: PREPARE said {m:?}"
        );
    }
}

#[test]
fn a_dag_of_ten_levels_is_still_drawn() {
    // 2^10 paths is a drawing, not an attack
    for kind in ["mask", "clip", "pattern", "marker"] {
        let src = keep(dag(kind, 10));
        let (a, _) = answered(PREPARE, prepare_req(src, 100, 100));
        let o = a.ok();
        assert_eq!(&o[..4], b"JIR1", "{kind}");
    }
}

#[test]
fn a_chain_inside_a_picture_leaves_the_outer_svg_drawing() {
    for kind in [Link::MaskChild, Link::Pattern, Link::MaskAttr] {
        let outer = with_picture("image/svg+xml", &chain(kind, 20_000));
        let src = keep(outer);
        let (a, _) = answered(PROBE, probe_req(src));
        assert_eq!(&a.ok()[..4], b"JIO1", "{kind:?}: the outer SVG is read");
        let (a, _) = answered(PREPARE, prepare_req(src, 20, 20));
        assert_eq!(&a.ok()[..4], b"JIR1", "{kind:?}: the outer SVG is drawn");
    }
    // pictures inside pictures inside pictures, each with a chain
    let mut inner = chain(Link::Pattern, 300);
    for _ in 0..12 {
        inner = with_picture("image/svg+xml", &inner);
    }
    let src = keep(inner);
    let (a, _) = answered(PREPARE, prepare_req(src, 20, 20));
    assert_eq!(&a.ok()[..4], b"JIR1", "nested pictures");
}

#[test]
fn a_picture_that_is_refused_does_not_spoil_the_pictures_after_it() {
    // three cells of 4 px: a picture with 20,000 style rules (refused), a plain red square, a picture
    // that is a chain of 20,000 masks (refused), a second red square; the SVG and both squares are drawn
    let red = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\" fill=\"#dd0000\"/></svg>";
    let pics: [Vec<u8>; 4] = [css_bomb(20_000), red.as_bytes().to_vec(), chain(Link::MaskChild, 20_000), red.as_bytes().to_vec()];
    let mut s = format!("<svg {NS} width=\"16\" height=\"4\" viewBox=\"0 0 16 4\"><rect width=\"16\" height=\"4\" fill=\"#00aa00\"/>");
    for (k, p) in pics.iter().enumerate() {
        let b64 = base64::engine::general_purpose::STANDARD.encode(p);
        let _ = write!(s, "<image x=\"{}\" width=\"4\" height=\"4\" xlink:href=\"data:image/svg+xml;base64,{b64}\"/>", k * 4);
    }
    s.push_str("</svg>");
    let src = keep(s.into_bytes());
    let c = drawn_canvas(src, 16, 4);
    let at = |k: usize| -> [u8; 4] { c[(2 * 16 + k * 4 + 2) * 4..][..4].try_into().unwrap() };
    let red = |p: [u8; 4]| p[0] > 200 && p[1] < 60;
    let green = |p: [u8; 4]| p[1] > 150 && p[0] < 60;
    assert!(green(at(0)), "the picture with too many rules is left out: {:?}", at(0));
    assert!(red(at(1)), "the square after it is drawn: {:?}", at(1));
    assert!(green(at(2)), "the picture that is a chain is left out: {:?}", at(2));
    assert!(red(at(3)), "the square after it is drawn: {:?}", at(3));
}

#[test]
fn many_embedded_svg_pictures_share_one_budget_of_bytes() {
    // 40 pictures of one megabyte of SVG each (a red square and a long comment), in a row of cells of
    // 4 px: the budget of 16 MiB for the pictures of one SVG holds fifteen of them, the rest are left
    // out (the green behind them shows) and the SVG is drawn all the same
    let mut picture = String::from("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\" fill=\"#dd0000\"/><!--");
    picture.push_str(&"x".repeat(1 << 20));
    picture.push_str("--></svg>");
    let b64 = base64::engine::general_purpose::STANDARD.encode(picture.as_bytes());
    let mut s = format!("<svg {NS} width=\"160\" height=\"4\" viewBox=\"0 0 160 4\"><rect width=\"160\" height=\"4\" fill=\"#00aa00\"/>");
    for k in 0..40 {
        let _ = write!(s, "<image x=\"{}\" width=\"4\" height=\"4\" xlink:href=\"data:image/svg+xml;base64,{b64}\"/>", k * 4);
    }
    s.push_str("</svg>");
    let src = keep(s.into_bytes());
    let c = drawn_canvas(src, 160, 4);
    let at = |k: usize| -> [u8; 4] { c[(2 * 160 + k * 4 + 2) * 4..][..4].try_into().unwrap() };
    let red = |p: [u8; 4]| p[0] > 200 && p[1] < 60;
    let green = |p: [u8; 4]| p[1] > 150 && p[0] < 60;
    for k in 0..15 {
        assert!(red(at(k)), "picture {k} is drawn: {:?}", at(k));
    }
    for k in 15..40 {
        assert!(green(at(k)), "picture {k} is over the budget and left out: {:?}", at(k));
    }
}

// ---------------------------------------------------------------- memory

/// A case of the memory kind: the SVG and the size it is drawn at.
fn memory_case(name: &str) -> (Vec<u8>, u32, u32) {
    let mut s = format!("<svg {NS} width=\"1024\" height=\"1024\" viewBox=\"0 0 1024 1024\">");
    let size = (1024, 1024);
    match name {
        "opacity_nest" => {
            for _ in 0..500 {
                s.push_str("<g opacity=\"0.999\">");
            }
            s.push_str("<rect width=\"1024\" height=\"1024\" fill=\"#00aa00\"/>");
            for _ in 0..500 {
                s.push_str("</g>");
            }
        }
        "flood_primitives" => {
            s.push_str("<defs><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\">");
            for _ in 0..5000 {
                s.push_str("<feFlood flood-color=\"#00aa00\"/>");
            }
            s.push_str("</filter></defs><rect width=\"1024\" height=\"1024\" fill=\"#fff\" filter=\"url(#f)\"/>");
        }
        "pattern_tile" => {
            s.push_str("<defs><pattern id=\"p\" width=\"30000\" height=\"30000\" patternUnits=\"userSpaceOnUse\"><rect width=\"30000\" height=\"30000\" fill=\"#00aa00\"/></pattern></defs><rect width=\"1024\" height=\"1024\" fill=\"url(#p)\"/>");
        }
        "huge_picture" => {
            let png = huge_png(20_000, 20_000);
            let b64 = base64::engine::general_purpose::STANDARD.encode(&png);
            let _ = write!(s, "<image width=\"1024\" height=\"1024\" xlink:href=\"data:image/png;base64,{b64}\"/>");
        }
        "mask_chain" => {
            s.push_str("<defs>");
            for i in 0..300 {
                let _ = write!(s, "<mask id=\"m{i}\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"1024\" height=\"1024\" mask=\"url(#m{})\"><rect width=\"1024\" height=\"1024\" fill=\"#fff\"/></mask>", i + 1);
            }
            s.push_str("<mask id=\"m300\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"1024\" height=\"1024\"><rect width=\"1024\" height=\"1024\" fill=\"#fff\"/></mask></defs><rect width=\"1024\" height=\"1024\" fill=\"#00aa00\" mask=\"url(#m0)\"/>");
        }
        "clip_chain" => {
            s.push_str("<defs>");
            for i in 0..300 {
                let _ = write!(s, "<clipPath id=\"c{i}\" clip-path=\"url(#c{})\"><rect width=\"1024\" height=\"1024\"/></clipPath>", i + 1);
            }
            s.push_str("<clipPath id=\"c300\"><rect width=\"1024\" height=\"1024\"/></clipPath></defs><rect width=\"1024\" height=\"1024\" fill=\"#00aa00\" clip-path=\"url(#c0)\"/>");
        }
        "wide_filter_stack" => {
            // three hundred nested filter groups, each with a blur, a flood and a blend over the whole canvas
            s.push_str("<defs><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feGaussianBlur stdDeviation=\"3\"/><feFlood flood-color=\"#00aa00\"/><feBlend in2=\"SourceGraphic\"/></filter></defs>");
            for _ in 0..300 {
                s.push_str("<g filter=\"url(#f)\">");
            }
            s.push_str("<rect width=\"1024\" height=\"1024\" fill=\"#00aa00\"/>");
            for _ in 0..300 {
                s.push_str("</g>");
            }
        }
        "time_siblings" => {
            return (time_siblings(), 4000, 4000);
        }
        c if c.starts_with("chain_") => {
            let mut it = c[6..].splitn(2, '_');
            let kind = it.next().unwrap();
            let n: usize = it.next().unwrap().parse().unwrap();
            let link = LINKS.iter().copied().find(|l| format!("{l:?}") == kind).unwrap_or_else(|| panic!("no link kind {kind}"));
            return (chain(link, n), 20, 20);
        }
        c if c.starts_with("cssrules_") => {
            let n: usize = c[9..].parse().unwrap();
            let mut s = format!("<svg {NS} width=\"10\" height=\"10\"><style>");
            for i in 0..n {
                let _ = write!(s, ".k{i}{{fill:#00aa00}}");
            }
            s.push_str("</style><rect class=\"k0\" width=\"1\" height=\"1\"/></svg>");
            return (s.into_bytes(), 20, 20);
        }
        c if c.starts_with("csselems_") => {
            let n: usize = c[9..].parse().unwrap();
            let mut s = format!("<svg {NS} width=\"10\" height=\"10\"><style>.k0{{fill:#00aa00}}</style>");
            for _ in 0..n {
                s.push_str("<rect class=\"k0\" width=\"1\" height=\"1\"/>");
            }
            s.push_str("</svg>");
            return (s.into_bytes(), 20, 20);
        }
        c if c.starts_with("css_") => {
            return (css_bomb(c[4..].parse().unwrap()), 20, 20);
        }
        c if c.starts_with("dag_") => {
            return (dag(&c[4..], 30), 100, 100);
        }
        other => panic!("no case {other}"),
    }
    s.push_str("</svg>");
    (s.into_bytes(), size.0, size.1)
}

/// 2,000 full-canvas translucent rectangles at 4000 x 4000: each one is a
/// layer of 64 MB that is drawn and given back, so the memory is fine and
/// the time is not.
fn time_siblings() -> Vec<u8> {
    let mut s = format!("<svg {NS} width=\"4000\" height=\"4000\" viewBox=\"0 0 4000 4000\">");
    for _ in 0..2000 {
        s.push_str("<rect width=\"4000\" height=\"4000\" fill=\"#00aa00\" opacity=\"0.5\"/>");
    }
    s.push_str("</svg>");
    s.into_bytes()
}

/// The child of the memory cases: run the case named by `JNV_HOSTILE_CASE` and say what came back.
#[test]
#[ignore]
fn child_case() {
    let Ok(name) = std::env::var("JNV_HOSTILE_CASE") else { return };
    // a case that hangs is killed by the alarm and reported by the parent
    // SAFETY: alarm has no preconditions.
    unsafe { libc::alarm(120) };
    if name.starts_with("process_") {
        process_case(&name);
        return;
    }
    if name == "fonts_draw" {
        fonts_case();
        return;
    }
    let (svg, w, h) = if name.starts_with("big_") { big_case(&name) } else { memory_case(&name) };
    let src = keep(svg);
    let req = if std::env::var("JNV_HOSTILE_KIND").as_deref() == Ok("probe") { (PROBE, probe_req(src)) } else { (PREPARE, prepare_req(src, w, h)) };
    let (a, took) = on_worker(req.0, req.1, Duration::from_secs(100));
    let msg = if a.status == OK { "OK".to_string() } else { String::from_utf8_lossy(&a.bytes).into_owned() };
    println!("JNV_HOSTILE_RESULT status={} took_ms={} message={}", a.status, took.as_millis(), msg.replace('\n', " "));
    use std::io::Write;
    let _ = std::io::stdout().flush();
}

/// The result line of the child and its peak resident size in bytes.
struct ChildRun {
    status: i32,
    took_ms: u64,
    message: String,
    peak_rss: u64,
    exit: i32,
}

fn in_child(case: &str) -> ChildRun {
    in_child_as(case, "prepare")
}

fn in_child_as(case: &str, kind: &str) -> ChildRun {
    let _beside_the_others = JOBS.read().unwrap_or_else(PoisonError::into_inner);
    child_run(case, kind)
}

/// A case in a child, held to a wall clock limit on what the child measured.
fn in_child_within(limit: Duration, case: &str, kind: &str) -> ChildRun {
    let (r, _) = within(limit, || {
        let r = child_run(case, kind);
        let took = Duration::from_millis(r.took_ms);
        (r, took)
    });
    r
}

fn child_run(case: &str, kind: &str) -> ChildRun {
    child_run_env(case, kind, &[])
}

/// A case in a child that has these variables of the environment besides the case's own.
// (wait4 below reaps it, with the rusage the memory cases read)
#[allow(clippy::zombie_processes)]
fn child_run_env(case: &str, kind: &str, env: &[(&str, &OsStr)]) -> ChildRun {
    use std::io::Read;
    let exe = std::env::current_exe().unwrap();
    let mut child = Command::new(exe)
        .args(["--exact", "child_case", "--ignored", "--nocapture", "--test-threads=1"])
        .env("JNV_HOSTILE_CASE", case)
        .env("JNV_HOSTILE_KIND", kind)
        .envs(env.iter().copied())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn the test binary");
    let pid = child.id() as libc::pid_t;
    let mut out = child.stdout.take().unwrap();
    let mut text = String::new();
    let _ = out.read_to_string(&mut text);
    // SAFETY: wait4 on our own child, with an rusage to fill.
    let (exit, ru) = unsafe {
        let mut status = 0;
        let mut ru: libc::rusage = std::mem::zeroed();
        libc::wait4(pid, &mut status, 0, &mut ru);
        (if libc::WIFEXITED(status) { libc::WEXITSTATUS(status) } else { -libc::WTERMSIG(status) }, ru)
    };
    // macOS reports bytes, Linux kilobytes
    #[cfg(target_os = "macos")]
    let peak_rss = ru.ru_maxrss as u64;
    #[cfg(not(target_os = "macos"))]
    let peak_rss = ru.ru_maxrss as u64 * 1024;
    let line = text.split("JNV_HOSTILE_RESULT ").nth(1).unwrap_or_else(|| panic!("case {case}: the child gave no answer (exit {exit}, peak {} MB): {text}", peak_rss >> 20));
    let line = line.lines().next().unwrap();
    let field = |k: &str| line.split(&format!("{k}=")).nth(1).and_then(|v| v.split(' ').next()).unwrap_or("").to_string();
    ChildRun {
        status: field("status").parse().unwrap(),
        took_ms: field("took_ms").parse().unwrap(),
        message: line.split("message=").nth(1).unwrap_or("").to_string(),
        peak_rss,
        exit,
    }
}

const RSS_LIMIT: u64 = 1 << 30;

#[test]
fn memory_bombs_give_the_memory_error_in_bounded_memory() {
    for case in ["opacity_nest", "flood_primitives", "pattern_tile", "huge_picture", "mask_chain", "clip_chain", "wide_filter_stack"] {
        let r = in_child_within(BUDGET, case, "prepare");
        assert_eq!(r.exit, 0, "{case}: the child ended with {}", r.exit);
        assert_ne!(r.status, OK, "{case}: drawn instead of refused");
        assert!(r.message.starts_with("the SVG needs too much memory to draw: "), "{case}: {:?}", r.message);
        assert!(r.message.contains("MB (the limit is 768 MB)"), "{case}: {:?}", r.message);
        assert!(r.peak_rss < RSS_LIMIT, "{case}: the peak resident size was {} MB", r.peak_rss >> 20);
    }
}

#[test]
fn two_thousand_full_canvas_siblings_give_the_time_error() {
    let r = in_child_within(BUDGET, "time_siblings", "prepare");
    assert_eq!(r.exit, 0);
    assert_ne!(r.status, OK, "drawn instead of refused");
    assert_eq!(r.message, "the SVG takes too long to draw");
    assert!(r.peak_rss < RSS_LIMIT, "the peak resident size was {} MB", r.peak_rss >> 20);
}

// ------------------------------------- what only a limit on the whole job sees

// Parsing runs before the converter and its guard: the XML reader expands
// entities, the selector matcher recurses and backtracks, the text and
// filter passes compare every element with every other, and drawing has more
// dimensions (dashes, gradient stops, shaders, octaves) than any estimate
// made before it knows of. None of these reports to anything, so the answer to
// all of them is one limit around the whole job: a stack overflow, a heap
// past its limit or a clock past its limit end the job and become a message.

const LONG_READ: &str = "the SVG takes too long to read";
const LONG_DRAW: &str = "the SVG takes too long to draw";
const LONG_DECODE: &str = "the image takes too long to decode";

/// The message of a job its clock ended.
fn is_the_clock_text(m: &[u8]) -> bool {
    m == LONG_READ.as_bytes() || m == LONG_DRAW.as_bytes() || m == LONG_DECODE.as_bytes()
}
const COMPLEX_READ: &str = "the SVG is too complex to read";
const COMPLEX_DRAW: &str = "the SVG is too complex to draw";
const HEAP_READ: &str = "the SVG needs too much memory to read (the limit is 768 MB)";
const HEAP_DRAW: &str = "the SVG needs too much memory to draw (the limit is 768 MB)";
/// Any SVG answers within this on a worker.
const BUDGET: Duration = Duration::from_secs(10);
/// A refusal that needs no drawing is at once.
const AT_ONCE: Duration = Duration::from_secs(2);

fn plain(w: u32, h: u32, body: &str) -> Vec<u8> {
    format!("<svg {NS} width=\"{w}\" height=\"{h}\">{body}</svg>").into_bytes()
}

fn wide(body: &str) -> Vec<u8> {
    plain(1000, 600, body)
}

/// `n` adjacent sibling steps: only the last element matches the last step,
/// so matching starts there and recurses back over every sibling.
fn sibling_selector(n: usize) -> Vec<u8> {
    let mut s = format!("<style>{}rect{{fill:red}}</style>", "g+".repeat(n));
    s.push_str(&"<g/>".repeat(n));
    s.push_str("<rect width=\"10\" height=\"10\"/>");
    plain(100, 100, &s)
}

/// A descendant selector whose leftmost step never matches, over more
/// ancestors than steps: every way of choosing them is tried.
fn backtracking_selector() -> Vec<u8> {
    let mut s = format!("<style>x {}{{fill:red}}</style>", "g ".repeat(30));
    s.push_str(&"<g>".repeat(60));
    s.push_str("<rect width=\"10\" height=\"10\"/>");
    s.push_str(&"</g>".repeat(60));
    plain(100, 100, &s)
}

/// One entity of 64 KiB referenced 65,536 times: 262 KB of file ask for 4 GiB.
fn entity_bomb(form: &str) -> Vec<u8> {
    let v = if form == "nodes" { "<g/>".repeat(16 << 10) } else { "A".repeat(64 << 10) };
    let refs = "&a;".repeat(64 << 10);
    let b = match form {
        "attr" => format!("<rect id=\"{refs}\" width=\"10\" height=\"10\"/>"),
        "nodes" => format!("<g>{refs}</g>"),
        _ => format!("<text>{refs}</text>"),
    };
    format!("<!DOCTYPE svg [<!ENTITY a \"{v}\">]><svg {NS} width=\"100\" height=\"100\">{b}</svg>").into_bytes()
}

fn turbulence(octaves: u64) -> Vec<u8> {
    plain(400, 300, &format!("<filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feTurbulence baseFrequency=\"0.05\" numOctaves=\"{octaves}\"/></filter><rect width=\"400\" height=\"300\" filter=\"url(#f)\"/>"))
}

fn morphology(radius: u32) -> Vec<u8> {
    plain(700, 700, &format!("<filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feMorphology operator=\"dilate\" radius=\"{radius}\"/></filter><rect width=\"700\" height=\"700\" fill=\"#aa0000\" filter=\"url(#f)\"/>"))
}

fn dashes(uses: usize) -> Vec<u8> {
    let mut s = String::from("<path id=\"p\" d=\"M0 5L360000 5\" fill=\"none\" stroke=\"#000\" stroke-dasharray=\".2 .2\"/>");
    s.push_str(&"<use href=\"#p\"/>".repeat(uses));
    wide(&s)
}

fn many_stops(stops: usize, fills: usize) -> Vec<u8> {
    let mut s = String::from("<defs><linearGradient id=\"g\">");
    for i in 0..stops {
        let _ = write!(s, "<stop offset=\"{}\" stop-color=\"#{:06x}\"/>", i as f64 / stops as f64, (i * 167) & 0xff_ffff);
    }
    s.push_str("</linearGradient></defs><rect id=\"r\" width=\"1000\" height=\"600\" fill=\"url(#g)\"/>");
    s.push_str(&"<use href=\"#r\"/>".repeat(fills));
    wide(&s)
}

fn gradient_fills(fills: usize) -> Vec<u8> {
    let mut s = String::from("<defs><radialGradient id=\"g\" gradientUnits=\"userSpaceOnUse\" cx=\"500\" cy=\"300\" r=\"400\"><stop offset=\"0\" stop-color=\"#f00\" stop-opacity=\".5\"/><stop offset=\".3\" stop-color=\"#0f0\" stop-opacity=\".5\"/><stop offset=\".6\" stop-color=\"#00f\" stop-opacity=\".5\"/><stop offset=\"1\" stop-color=\"#ff0\" stop-opacity=\".5\"/></radialGradient></defs><rect id=\"r\" width=\"1000\" height=\"600\" fill=\"url(#g)\" transform=\"rotate(.01)\"/>");
    s.push_str(&"<use href=\"#r\"/>".repeat(fills));
    wide(&s)
}

fn pattern_fills(fills: usize) -> Vec<u8> {
    let mut s = String::from("<defs><pattern id=\"p\" width=\"7\" height=\"7\" patternUnits=\"userSpaceOnUse\" patternTransform=\"rotate(10)\"><rect width=\"3\" height=\"3\" fill=\"#f00\"/></pattern></defs><rect id=\"r\" width=\"1000\" height=\"600\" fill=\"url(#p)\"/>");
    s.push_str(&"<use href=\"#r\"/>".repeat(fills));
    wide(&s)
}

/// One element with `n` attributes: the XML reader compares each with those before it.
fn many_attributes(n: usize) -> Vec<u8> {
    let mut s = String::from("<g ");
    for i in 0..n {
        let _ = write!(s, "a{i}=\"\" ");
    }
    s.push_str("><rect width=\"10\" height=\"10\"/></g>");
    wide(&s)
}

/// `n` `tref` elements: each one searches all the descendants of the document.
fn many_trefs(n: usize) -> Vec<u8> {
    let mut s = "<g/>".repeat(n * 2);
    s.push_str("<text id=\"a\">x</text><text>");
    s.push_str(&"<tref href=\"#a\"/>".repeat(n));
    s.push_str("</text>");
    wide(&s)
}

/// `n` filter primitives in a chain: each result is looked up among all of them.
fn many_primitives(n: usize) -> Vec<u8> {
    let mut s = String::from("<filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\">");
    for i in 0..n {
        let input = if i == 0 { "SourceGraphic".to_string() } else { format!("r{}", i - 1) };
        let _ = write!(s, "<feOffset dx=\"0\" in=\"{input}\" result=\"r{i}\"/>");
    }
    s.push_str("</filter><rect width=\"2\" height=\"2\" filter=\"url(#f)\"/>");
    plain(4, 4, &s)
}

fn one_long_path(segments: usize) -> Vec<u8> {
    let mut d = String::with_capacity(segments * 6);
    d.push_str("M0 0");
    for i in 0..segments {
        let _ = write!(d, "L{} {}", i % 100, i % 7);
    }
    wide(&format!("<path d=\"{d}\" fill=\"none\" stroke=\"#000\" stroke-width=\"2\" stroke-linejoin=\"round\"/>"))
}

fn empty_groups(n: usize) -> Vec<u8> {
    let mut s = format!("<svg {NS} width=\"100\" height=\"100\">");
    s.reserve(n * 4 + 16);
    for _ in 0..n {
        s.push_str("<g/>");
    }
    s.push_str("</svg>");
    s.into_bytes()
}

/// The cases of this section that run in a child, for their peak memory.
fn big_case(name: &str) -> (Vec<u8>, u32, u32) {
    match name {
        "big_siblings" => (sibling_selector(300_000), 100, 100),
        "big_entity_text" => (entity_bomb("text"), 100, 100),
        "big_entity_attr" => (entity_bomb("attr"), 100, 100),
        "big_entity_nodes" => (entity_bomb("nodes"), 100, 100),
        "big_tref_text" => {
            let mut s = format!("<defs><text id=\"a\">{}</text></defs><text>", "A".repeat(1 << 20));
            s.push_str(&"<tref href=\"#a\"/>".repeat(5000));
            s.push_str("</text>");
            (wide(&s), 1000, 600)
        }
        "big_path_3m" => (one_long_path(3_000_000), 1000, 600),
        "big_path_12m" => (one_long_path(12_000_000), 1000, 600),
        "big_groups" => (empty_groups(60_000_000), 100, 100),
        other => panic!("no case {other}"),
    }
}

/// `msg` is the answer of a job stopped for its memory or its time.
fn stopped(msg: &str, read: bool) -> bool {
    let (heap, long) = if read { (HEAP_READ, LONG_READ) } else { (HEAP_DRAW, LONG_DRAW) };
    msg == heap || msg == long
}

#[test]
fn a_selector_over_a_hundred_thousand_siblings_answers() {
    // the stack of a worker ends somewhere under 300,000 steps on every machine
    let src = keep(sibling_selector(300_000));
    let (a, _) = answered(PROBE, probe_req(src));
    assert_eq!(a.message(), COMPLEX_READ);
    let (a, _) = answered(PREPARE, prepare_req(src, 100, 100));
    assert_eq!(a.message(), COMPLEX_DRAW);
    // the size that ended Neovim: drawn or refused, it answers
    let src = keep(sibling_selector(100_000));
    job_within(BUDGET, PROBE, probe_req(src));
}

#[test]
fn a_selector_that_backtracks_answers_in_time() {
    let src = keep(backtracking_selector());
    let (a, _) = job_within(BUDGET, PROBE, probe_req(src));
    assert_eq!(a.message(), LONG_READ);
    let (a, _) = job_within(BUDGET, PREPARE, prepare_req(src, 100, 100));
    assert_eq!(a.message(), LONG_DRAW);
}

/// Stopped by a limit of the job, in time, under 1 GiB, and nothing killed.
fn stays_bounded(case: &str, kind: &str) {
    let r = in_child_within(BUDGET, case, kind);
    assert_eq!(r.exit, 0, "{case} {kind}: the child ended with {}", r.exit);
    assert_ne!(r.status, OK, "{case} {kind}: drawn instead of refused");
    assert!(stopped(&r.message, kind == "probe"), "{case} {kind}: {:?}", r.message);
    assert!(r.peak_rss < RSS_LIMIT, "{case} {kind}: the peak resident size was {} MB", r.peak_rss >> 20);
}

#[test]
fn an_entity_expanded_into_text_is_stopped_in_bounded_memory() {
    stays_bounded("big_entity_text", "probe");
    stays_bounded("big_entity_text", "prepare");
}

#[test]
fn an_entity_expanded_into_an_attribute_is_stopped_in_bounded_memory() {
    stays_bounded("big_entity_attr", "probe");
}

#[test]
fn an_entity_expanded_into_elements_is_stopped_in_bounded_memory() {
    stays_bounded("big_entity_nodes", "probe");
}

#[test]
fn tref_copies_of_a_long_text_are_stopped_in_bounded_memory() {
    stays_bounded("big_tref_text", "probe");
}

#[test]
fn a_flat_file_of_sixty_million_elements_is_stopped_in_bounded_memory() {
    stays_bounded("big_groups", "probe");
}

#[test]
fn one_path_of_twelve_million_segments_is_stopped_in_bounded_memory() {
    stays_bounded("big_path_12m", "prepare");
}

#[test]
fn one_path_of_three_million_segments_answers_in_bounded_memory() {
    // drawn or stopped, depending on the machine: the budget holds either way
    let r = in_child_within(BUDGET, "big_path_3m", "prepare");
    assert_eq!(r.exit, 0, "the child ended with {}", r.exit);
    assert!(r.status == OK || stopped(&r.message, false), "{:?}", r.message);
    assert!(r.peak_rss < RSS_LIMIT, "the peak resident size was {} MB", r.peak_rss >> 20);
}

#[test]
fn a_noise_of_two_billion_octaves_is_refused_at_once() {
    let src = keep(turbulence(2_000_000_000));
    let (a, _) = job_within(AT_ONCE, PREPARE, prepare_req(src, 400, 300));
    assert_eq!(a.message(), LONG_DRAW);
}

#[test]
fn a_noise_of_a_few_octaves_is_drawn() {
    let src = keep(turbulence(4));
    let (a, _) = answered(PREPARE, prepare_req(src, 400, 300));
    assert_eq!(&a.ok()[..4], b"JIR1");
}

#[test]
fn a_morphology_of_a_huge_radius_is_refused_at_once() {
    let src = keep(morphology(300));
    let (a, _) = job_within(AT_ONCE, PREPARE, prepare_req(src, 700, 700));
    assert_eq!(a.message(), LONG_DRAW);
}

#[test]
fn a_morphology_of_a_small_radius_is_drawn() {
    let src = keep(morphology(5));
    let (a, _) = answered(PREPARE, prepare_req(src, 700, 700));
    assert_eq!(&a.ok()[..4], b"JIR1");
}

/// PREPARE at 1000 x 600 answers the time error within the budget.
fn stopped_by_the_clock(svg: Vec<u8>, what: &str) {
    let src = keep(svg);
    let (a, _) = job_within(BUDGET, PREPARE, prepare_req(src, 1000, 600));
    assert_eq!(a.message(), LONG_DRAW, "{what}");
}

#[test]
fn two_thousand_dashed_lines_stop_at_the_time_limit() {
    stopped_by_the_clock(dashes(2000), "dashes");
}

#[test]
fn a_hundred_thousand_gradient_stops_stop_at_the_time_limit() {
    stopped_by_the_clock(many_stops(100_000, 20), "gradient stops");
}

#[test]
fn fifteen_thousand_gradient_fills_stop_at_the_time_limit() {
    stopped_by_the_clock(gradient_fills(15_000), "gradient fills");
}

#[test]
fn fifteen_thousand_pattern_fills_stop_at_the_time_limit() {
    stopped_by_the_clock(pattern_fills(15_000), "pattern fills");
}

/// PROBE answers the time error within the budget: the file is too slow to read.
fn too_slow_to_read(svg: Vec<u8>, what: &str) {
    let src = keep(svg);
    let (a, _) = job_within(BUDGET, PROBE, probe_req(src));
    assert_eq!(a.message(), LONG_READ, "{what}");
}

#[test]
fn one_element_of_a_million_attributes_stops_at_the_time_limit() {
    too_slow_to_read(many_attributes(1_000_000), "attributes");
}

#[test]
fn three_hundred_thousand_trefs_stop_at_the_time_limit() {
    too_slow_to_read(many_trefs(300_000), "tref");
}

#[test]
fn half_a_million_chained_primitives_stop_at_the_time_limit() {
    too_slow_to_read(many_primitives(500_000), "primitives");
}

#[test]
fn an_illustrator_file_with_entities_keeps_drawing() {
    // what Adobe Illustrator writes: namespaces, and with "preserve" options styles, declared as entities
    let mut s = String::from(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<!-- Generator: Adobe Illustrator 16.0.0, SVG Export Plug-In . SVG Version: 6.00 Build 0)  -->\n\
         <!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\" \"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd\" [\n\
         \t<!ENTITY ns_extend \"http://ns.adobe.com/Extensibility/1.0/\">\n\
         \t<!ENTITY ns_ai \"http://ns.adobe.com/AdobeIllustrator/10.0/\">\n\
         \t<!ENTITY ns_graphs \"http://ns.adobe.com/Graphs/1.0/\">\n\
         \t<!ENTITY ns_vars \"http://ns.adobe.com/Variables/1.0/\">\n\
         \t<!ENTITY ns_imrep \"http://ns.adobe.com/ImageReplacement/1.0/\">\n\
         \t<!ENTITY ns_sfw \"http://ns.adobe.com/SaveForWeb/1.0/\">\n\
         \t<!ENTITY ns_custom \"http://ns.adobe.com/GenericCustomNamespace/1.0/\">\n\
         \t<!ENTITY ns_adobe_xpath \"http://ns.adobe.com/XPath/1.0/\">\n\
         \t<!ENTITY ns_svg \"http://www.w3.org/2000/svg\">\n\
         \t<!ENTITY ns_xlink \"http://www.w3.org/1999/xlink\">\n\
         \t<!ENTITY st0 \"fill:#00AA00;\">\n\
         ]>\n\
         <svg version=\"1.1\" xmlns:x=\"&ns_extend;\" xmlns:i=\"&ns_ai;\" xmlns:graph=\"&ns_graphs;\" xmlns=\"&ns_svg;\" xmlns:xlink=\"&ns_xlink;\" width=\"100\" height=\"60\" viewBox=\"0 0 100 60\">\n\
         <switch><g i:extraneous=\"self\">\n",
    );
    for y in 0..60 {
        for x in 0..50 {
            let _ = writeln!(s, "<rect x=\"{}\" y=\"{y}\" width=\"2\" height=\"1\" style=\"&st0;\"/>", x * 2);
        }
    }
    s.push_str("</g></switch></svg>\n");
    let src = keep(s.into_bytes());
    let (a, _) = answered(PROBE, probe_req(src));
    let o = a.ok();
    assert_eq!(u32::from_le_bytes(o[8..12].try_into().unwrap()), 100, "PROBE sees its width");
    let c = drawn_canvas(src, 100, 60);
    let green = count_pixels(&c, |p| p[0] == 0 && p[1] == 170 && p[2] == 0 && p[3] == 255);
    assert_eq!(green, 100 * 60, "every entity-styled rectangle is drawn");
}

#[test]
fn a_real_plot_of_thousands_of_clipped_lines_keeps_drawing() {
    // the shape matplotlib writes for plt.plot: a clipped path in a group for each line
    let mut s = String::from("<defs><clipPath id=\"c\"><rect x=\"144\" y=\"69\" width=\"892\" height=\"443\"/></clipPath></defs>");
    let mut x: u64 = 88172645463325252;
    for i in 0..1500 {
        let _ = write!(s, "<g id=\"line2d_{i}\"><path clip-path=\"url(#c)\" style=\"fill:none;stroke:#1f77b4;stroke-linecap:square;stroke-width:1.5\" d=\"M144 290");
        let mut y = 290.0f64;
        for k in 1..200 {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            y += ((x % 1000) as f64 / 1000.0 - 0.5) * 18.0;
            let _ = write!(s, " L{:.2} {:.2}", 144.0 + k as f64 * 4.48, y);
        }
        s.push_str("\"/></g>");
    }
    let src = keep(plain(1152, 576, &s));
    let (a, _) = answered(PREPARE, prepare_req(src, 1152, 576));
    assert_eq!(&a.ok()[..4], b"JIR1");
}

#[test]
fn a_heap_limit_of_the_parser_says_memory_not_links() {
    // no link at all: one path of 50,000 segments used 3,000 times, in the shortest words a segment
    // has and with no stroke to measure: the heap is what grows, for as little processor as it can
    let d = "h1v1".repeat(25_000);
    let mut s = format!("<path id=\"p\" d=\"M0 0{d}\"/>");
    s.push_str(&"<use href=\"#p\"/>".repeat(3000));
    let src = keep(wide(&s));
    let (a, _) = answered(PROBE, probe_req(src));
    let m = a.message();
    assert!(m.contains("memory"), "{m}");
    assert!(!m.contains("links"), "{m}");
}

/// A GIF with a logical screen of `side` x `side` and `n` frames of one
/// pixel at the corner: black in the first frame, white in the others.
fn tiny_frames_gif(side: u16, n: usize) -> Vec<u8> {
    let mut g = b"GIF89a".to_vec();
    g.extend_from_slice(&side.to_le_bytes());
    g.extend_from_slice(&side.to_le_bytes());
    g.extend_from_slice(&[0x80, 0, 0, 0, 0, 0, 255, 255, 255]);
    g.extend_from_slice(b"\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00");
    for k in 0..n {
        g.extend_from_slice(&[0x21, 0xf9, 4, 0, 2, 0, 0, 0]);
        g.extend_from_slice(&[0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0]);
        // the codes clear, the palette index, end
        g.extend_from_slice(&[2, 2, if k == 0 { 0x44 } else { 0x4c }, 1, 0]);
    }
    g.push(0x3b);
    g
}

/// A still picture in the answer of a PREPARE that asked for an animation.
fn assert_one_still(o: &[u8]) {
    assert_eq!(&o[..4], b"JIR1");
    assert_eq!(o[4], 0, "kind: a still picture");
    assert_eq!(u32::from_le_bytes(o[8..12].try_into().unwrap()), 1, "one frame");
}

#[test]
fn a_gif_of_a_hundred_thousand_huge_frames_shows_its_first_frame_at_once() {
    let src = keep(tiny_frames_gif(4000, 100_000));
    let mut req = prepare_req(src, 1000, 1000);
    req[25] = 1; // animate
    let (a, _) = job_within(AT_ONCE, PREPARE, req);
    assert_one_still(&a.ok());
}

#[test]
fn a_real_gif_past_the_limit_of_an_animation_shows_its_first_frame() {
    // the size of a screen recording, a little past what one animation may composite
    let (side, frames) = (1440u32, 8000);
    let src = keep(tiny_frames_gif(side as u16, frames));
    let mut req = prepare_req(src, side, side);
    req[25] = 1; // animate
    let (a, _) = on_worker(PREPARE, req.clone(), LIMIT);
    assert_one_still(&a.ok());
    req[26] = 0; // the shared-memory medium, to read the canvas back
    let c = canvas_of(req, side, side);
    assert_eq!(c[..4], [0, 0, 0, 255], "the first frame's pixel");
    assert_eq!(count_pixels(&c, |p| p[3] != 0), 1, "and nothing of the other frames");
}

#[test]
fn a_long_gif_of_real_size_keeps_animating() {
    // thirty seconds of a small animation at 60 frames a second
    let src = keep(tiny_frames_gif(100, 1800));
    let mut req = prepare_req(src, 100, 100);
    req[25] = 1; // animate
    let (a, _) = job_within(BUDGET, PREPARE, req);
    assert_eq!(&a.ok()[..4], b"JIR1");
}

// ------------------------------------------------- the process of a job

/// How long a child waits for what must come before it calls it a hang. What
/// a test holds to a limit is measured and reported: this only ends the case.
const HANG: Duration = Duration::from_secs(30);

/// A job started on a fresh context of `workers`, and its process, once there is one.
struct Stuck {
    ctx: *mut jupynvim::JnvCtx,
    job: u64,
    pid: i32,
}

/// Submit a PROBE that never ends by itself and wait for its process. The
/// process-wide id of the last child is only read here because each of these
/// cases runs alone in a process of the test binary.
fn stuck_job() -> Stuck {
    let req = keep(probe_req(keep(backtracking_selector())));
    // SAFETY: the C boundary as the editor uses it; the input lives for the rest of the process.
    unsafe {
        let mut err: *mut JnvBuf = null_mut();
        let ctx = jupynvim::jnv_open(1, &mut err);
        assert!(!ctx.is_null());
        let mut job = 0u64;
        assert_eq!(jupynvim::jnv_submit(ctx, PROBE, 1, req.as_ptr() as *const c_char, req.len(), &mut job), OK);
        let t = Instant::now();
        while last_child() == 0 {
            assert!(t.elapsed() < HANG, "no process was started");
            std::thread::sleep(Duration::from_millis(1));
        }
        Stuck { ctx, job, pid: last_child() }
    }
}

/// Whether `pid` still runs (a zombie has ended: only its parent has not looked yet).
fn runs(pid: i32) -> bool {
    // SAFETY: signal 0 only asks.
    if unsafe { libc::kill(pid, 0) } != 0 {
        return false;
    }
    match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
        Ok(stat) => stat.rsplit(") ").next().is_some_and(|rest| !rest.starts_with('Z')),
        Err(_) => true,
    }
}

fn wait_gone(pid: i32, limit: Duration) -> Option<Duration> {
    let t = Instant::now();
    while runs(pid) {
        if t.elapsed() > limit {
            return None;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    Some(t.elapsed())
}

fn say(status: i32, took: Duration, message: &str) {
    use std::io::Write;
    println!("JNV_HOSTILE_RESULT status={status} took_ms={} message={message}", took.as_millis());
    let _ = std::io::stdout().flush();
}

/// The cases about the process itself, each alone in a process of the test binary.
fn process_case(name: &str) {
    match name {
        "process_cancel" => {
            let j = stuck_job();
            assert!(runs(j.pid), "the job's process runs");
            std::thread::sleep(Duration::from_millis(100));
            let t = Instant::now();
            // SAFETY: an open context and its job.
            unsafe {
                assert_eq!(jupynvim::jnv_cancel(j.ctx, j.job), OK);
                let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 1];
                while jupynvim::jnv_poll(j.ctx, done.as_mut_ptr(), 1) == 0 {
                    assert!(t.elapsed() < HANG, "cancel got no answer");
                    std::thread::sleep(Duration::from_millis(1));
                }
                let took = t.elapsed();
                say(done[0].status, took, if runs(j.pid) { "the process runs on" } else { "gone" });
            }
        }
        "process_close" => {
            let j = stuck_job();
            std::thread::sleep(Duration::from_millis(100));
            let t = Instant::now();
            // SAFETY: an open context, closed once.
            unsafe { jupynvim::jnv_close(j.ctx) };
            let gone = wait_gone(j.pid, HANG);
            say(0, t.elapsed(), if gone.is_some() { "gone" } else { "the process runs on" });
        }
        "process_exit" => {
            // the host ends with the job running and no close
            let j = stuck_job();
            std::thread::sleep(Duration::from_millis(100));
            say(0, Duration::ZERO, &format!("pid {}", j.pid));
            // SAFETY: ends this process.
            unsafe { libc::_exit(0) };
        }
        "process_kill" => {
            let j = stuck_job();
            // SAFETY: the job's own process: this is what a memory killer does to it.
            unsafe { libc::kill(j.pid, libc::SIGKILL) };
            let t = Instant::now();
            // SAFETY: an open context.
            unsafe {
                let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 1];
                while jupynvim::jnv_poll(j.ctx, done.as_mut_ptr(), 1) == 0 {
                    assert!(t.elapsed() < HANG, "no answer");
                    std::thread::sleep(Duration::from_millis(1));
                }
                let b = std::slice::from_raw_parts((*done[0].result).ptr, (*done[0].result).len);
                say(done[0].status, t.elapsed(), &String::from_utf8_lossy(b));
            }
        }
        "process_no_fork" => {
            let src = keep(fixture("shapes.svg"));
            let req = keep(probe_req(src));
            // SAFETY: the C boundary as the editor uses it; the limit only touches this process.
            unsafe {
                let mut err: *mut JnvBuf = null_mut();
                let ctx = jupynvim::jnv_open(1, &mut err);
                assert!(!ctx.is_null());
                let none = libc::rlimit { rlim_cur: 1, rlim_max: 1 };
                assert_eq!(libc::setrlimit(libc::RLIMIT_NPROC, &none), 0);
                let mut job = 0u64;
                assert_eq!(jupynvim::jnv_submit(ctx, PROBE, 1, req.as_ptr() as *const c_char, req.len(), &mut job), OK);
                let t = Instant::now();
                let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 1];
                while jupynvim::jnv_poll(ctx, done.as_mut_ptr(), 1) == 0 {
                    assert!(t.elapsed() < HANG, "no answer");
                    std::thread::sleep(Duration::from_millis(1));
                }
                let b = std::slice::from_raw_parts((*done[0].result).ptr, (*done[0].result).len);
                say(done[0].status, t.elapsed(), &String::from_utf8_lossy(b));
            }
        }
        "process_gigapixel" => {
            // a_gigapixel_png_of_zeros_answers_within_the_budget: the one job of this process, so the last child
            // made here is its process ("none" when it made none); then the answer
            let src = keep(huge_png(32768, 32768));
            let (a, took) = job_on_worker(PREPARE, prepare_req(src, 100, 100), LIMIT);
            let pid = last_child();
            // SAFETY: signal 0 only asks whether the process exists.
            let process = if pid == 0 { "none" } else if unsafe { libc::kill(pid, 0) } != 0 { "gone" } else { "there" };
            let answer = if a.status == OK { format!("a picture ({} bytes)", a.bytes.len()) } else { String::from_utf8_lossy(&a.bytes).into_owned() };
            say(a.status, took, &format!("{process} {answer}"));
        }
        "process_settled" => {
            // nothing of the library ran in this process yet: what a child would
            // wait for, had another thread been in the middle of it, is done here
            assert!(!jupynvim::runtime::panic::installed(), "a guard ran before this case");
            let cancel = std::sync::atomic::AtomicBool::new(false);
            let cx = jupynvim::runtime::jobs::JobCx { cancel: &cancel, on_worker: true, shm: None };
            let r = isolate::run(&cx, isolate::Task::Read, Instant::now() + isolate::MAX_TIME, 0, |_| Ok(isolate::Reply::default()));
            assert!(r.is_ok());
            say(0, Duration::ZERO, if jupynvim::runtime::panic::installed() { "settled" } else { "left to the child" });
        }
        #[cfg(target_os = "macos")]
        "process_slots" => {
            let held = once::table();
            if held[0] != 0 {
                say(0, Duration::ZERO, "precondition: slot 0 was held before anything ran");
                return;
            }
            // one PREPARE of an SVG that holds no text (so no font lookup and no CoreText
            // call can take slot 0 in this process, only the settle before the fork),
            // through the ABI: a worker, and an isolate that forks
            let src = keep(format!("<svg {NS} width=\"20\" height=\"20\"><rect width=\"10\" height=\"10\" fill=\"#00aa00\"/></svg>").into_bytes());
            let (a, _) = on_worker(PREPARE, prepare_req(src, 20, 20), HANG);
            a.ok();
            if once::table()[0] == 0 {
                say(0, Duration::ZERO, "slot 0 is not held in the parent after the isolate forked");
                return;
            }
            // a plain fork: its child pipes the slots it holds and ends
            let mut fds = [0 as libc::c_int; 2];
            // SAFETY: a valid array of two descriptors; the child only reads the table, writes and `_exit`s.
            let child = unsafe {
                assert_eq!(libc::pipe(fds.as_mut_ptr()), 0);
                match libc::fork() {
                    0 => {
                        let mine = once::table();
                        libc::write(fds[1], mine.as_ptr().cast(), std::mem::size_of_val(&mine));
                        libc::_exit(0)
                    }
                    pid => {
                        assert!(pid > 0, "fork");
                        let mut table = [0isize; once::SLOTS];
                        let want = std::mem::size_of_val(&table);
                        let got = libc::read(fds[0], table.as_mut_ptr().cast(), want);
                        assert_eq!(got as usize, want, "the child's table");
                        libc::waitpid(pid, std::ptr::null_mut(), 0);
                        libc::close(fds[0]);
                        libc::close(fds[1]);
                        table
                    }
                }
            };
            let parent = once::table();
            let only_in_the_child: Vec<usize> = (0..once::SLOTS).filter(|&i| child[i] != 0 && parent[i] == 0).collect();
            say(0, Duration::ZERO, &if only_in_the_child.is_empty() { "settled".to_string() } else { format!("taken only in the child: {only_in_the_child:?}") });
        }
        "process_many" => {
            let n = many_jobs_beside_each_other();
            // SAFETY: waitpid on any child, not waiting.
            let left = unsafe { libc::waitpid(-1, std::ptr::null_mut(), libc::WNOHANG) };
            let e = std::io::Error::last_os_error().raw_os_error();
            say(0, Duration::ZERO, &format!("{n} jobs, waitpid {left} errno {}", e.unwrap_or(0)));
        }
        other => panic!("no case {other}"),
    }
}

/// SVG jobs (each a fork) and raster jobs (which allocate on the other
/// workers the whole time) side by side on four workers: every fork happens
/// with the other threads in the middle of something.
fn many_jobs_beside_each_other() -> usize {
    let shapes = keep(fixture("shapes.svg"));
    let text = keep(fixture("text.svg"));
    let plot = keep(fixture("plot.png"));
    let mut reqs: Vec<(u32, &'static [u8])> = Vec::new();
    for _ in 0..100 {
        reqs.push((PROBE, keep(probe_req(shapes))));
        reqs.push((PREPARE, keep(prepare_req(plot, 640, 480))));
        reqs.push((PREPARE, keep(prepare_req(shapes, 100, 60))));
        reqs.push((PREPARE, keep(prepare_req(text, 120, 40))));
    }
    // SAFETY: the C boundary as the editor uses it; the inputs live for the rest of the process.
    unsafe {
        let mut err: *mut JnvBuf = null_mut();
        let ctx = jupynvim::jnv_open(4, &mut err);
        assert!(!ctx.is_null());
        for (kind, req) in &reqs {
            let mut job = 0u64;
            assert_eq!(jupynvim::jnv_submit(ctx, *kind, 1, req.as_ptr() as *const c_char, req.len(), &mut job), OK);
        }
        let t = Instant::now();
        let mut got = 0;
        let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 16];
        while got < reqs.len() {
            let n = jupynvim::jnv_poll(ctx, done.as_mut_ptr(), done.len());
            for d in &done[..n] {
                let b = if d.result.is_null() { &[][..] } else { std::slice::from_raw_parts((*d.result).ptr, (*d.result).len) };
                assert_eq!(d.status, OK, "{}", String::from_utf8_lossy(b));
                jupynvim::jnv_buf_free(d.result);
            }
            got += n;
            assert!(t.elapsed() < Duration::from_secs(60), "{got} of {} jobs after a minute: a fork hangs", reqs.len());
            std::thread::sleep(Duration::from_millis(1));
        }
        jupynvim::jnv_close(ctx);
        got
    }
}

#[test]
fn cancelling_a_stuck_svg_answers_and_ends_its_process_at_once() {
    let r = in_child_within(Duration::from_millis(200), "process_cancel", "");
    assert_eq!(r.exit, 0);
    assert_eq!(r.status, CANCELLED);
    assert_eq!(r.message, "gone");
}

#[test]
fn closing_a_context_ends_the_process_of_its_job() {
    let r = in_child_within(Duration::from_millis(500), "process_close", "");
    assert_eq!(r.exit, 0);
    assert_eq!(r.message, "gone");
}

#[test]
fn the_process_of_a_job_does_not_outlive_the_host() {
    let limit = Duration::from_secs(2);
    within(limit, || {
        let r = child_run("process_exit", "");
        let pid: i32 = r.message.strip_prefix("pid ").unwrap_or_else(|| panic!("{:?}", r.message)).parse().unwrap();
        ((), wait_gone(pid, limit).unwrap_or(limit))
    });
}

/// The alloc-once table of libSystem on a Mac: the slots in which its libraries keep what
/// they set up once for the process. The handlers a fork child runs take some of them.
#[cfg(target_os = "macos")]
mod once {
    use std::ffi::c_void;

    pub const SLOTS: usize = 100;

    #[repr(C)]
    pub struct Slot {
        once: isize,
        _ptr: *mut c_void,
    }

    extern "C" {
        static _os_alloc_once_table: [Slot; SLOTS];
    }

    /// The `once` word of each slot: 0 until something has taken the slot.
    pub fn table() -> [isize; SLOTS] {
        let mut out = [0isize; SLOTS];
        for (i, v) in out.iter_mut().enumerate() {
            // SAFETY: the table of libSystem is a static of 100 slots; a racy read of a word is fine here.
            *v = unsafe { std::ptr::read_volatile(&raw const _os_alloc_once_table[i].once) };
        }
        out
    }
}

#[test]
#[cfg(target_os = "macos")]
fn every_once_a_fork_child_takes_is_settled_before_the_isolate_forks() {
    // libnotify keeps its globals in alloc-once slot 0. The first `localtime_r`, DNS
    // or notify call on any thread takes it, and so does every fork child, in the
    // handler it runs first (`_notify_fork_child`): a fork while another thread is
    // taking that slot aborts the child ("os_once_t is corrupt"). The isolate settles
    // it before it forks, so a child finds it done. This runs in a process of its own:
    // no earlier test can have taken the slot.
    let r = in_child_as("process_slots", "");
    assert_eq!(r.exit, 0, "the case ended with {}", r.exit);
    assert_eq!(r.message, "settled");
}

#[test]
fn what_is_set_up_once_is_settled_before_the_fork() {
    let r = in_child_as("process_settled", "");
    assert_eq!(r.exit, 0);
    assert_eq!(r.message, "settled");
}

#[test]
fn a_process_killed_from_outside_is_answered_at_once() {
    let r = in_child_within(Duration::from_millis(500), "process_kill", "");
    assert_eq!(r.exit, 0);
    assert_eq!(r.message, "could not read the SVG: the system ended its process");
}

/// What a job of `task` that this `body` makes of itself answers with, and when, on this thread.
fn in_process(task: isolate::Task, clock: Duration, cancel: &std::sync::atomic::AtomicBool, body: impl Fn(&mut [u8]) -> Result<isolate::Reply, jupynvim::runtime::jobs::JobErr>) -> (String, Duration) {
    let cx = jupynvim::runtime::jobs::JobCx { cancel, on_worker: true, shm: None };
    let t = Instant::now();
    let r = isolate::run(&cx, task, t + clock, 0, body);
    let took = t.elapsed();
    let message = match r {
        Err(jupynvim::runtime::jobs::JobErr::Err(m)) => m,
        Err(jupynvim::runtime::jobs::JobErr::Cancelled) => "cancelled".into(),
        Ok(_) => "answered".into(),
    };
    (message, took)
}

// The limits of `isolate::run` itself, in the unit tests of that file as a message and a lower bound
// only: the exact upper bound is a wall clock sample, which is held here, where a late run runs again.

#[test]
fn a_job_that_only_waits_ends_on_the_clock() {
    let cancel = std::sync::atomic::AtomicBool::new(false);
    let (m, _) = within(Duration::from_secs(3), || {
        in_process(isolate::Task::Read, Duration::from_secs(2), &cancel, |_| loop {
            std::thread::sleep(Duration::from_secs(1));
        })
    });
    assert_eq!(m, "the SVG takes too long to read");
}

#[test]
fn the_clock_counts_from_the_start_of_the_job() {
    let cancel = std::sync::atomic::AtomicBool::new(false);
    let (m, _) = within(Duration::from_secs(2), || {
        in_process(isolate::Task::Draw, Duration::from_millis(50), &cancel, |_| loop {
            std::hint::black_box(0);
        })
    });
    assert_eq!(m, "the SVG takes too long to draw");
}

#[test]
fn a_cancel_ends_a_job_that_would_never_answer() {
    let (m, _) = within(Duration::from_secs(2), || {
        let cancel = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let c2 = cancel.clone();
        let t = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(50));
            c2.store(true, std::sync::atomic::Ordering::Relaxed);
        });
        let r = in_process(isolate::Task::Read, isolate::MAX_TIME, &cancel, |_| loop {
            std::hint::black_box(0);
        });
        t.join().unwrap();
        r
    });
    assert_eq!(m, "cancelled");
}

#[test]
fn a_lock_held_at_the_fork_costs_a_moment_not_the_job() {
    static HELD: std::sync::Mutex<u32> = std::sync::Mutex::new(5);
    let cancel = std::sync::atomic::AtomicBool::new(false);
    let (answer, _) = within(Duration::from_secs(3), || {
        let (tx, rx) = std::sync::mpsc::channel();
        let holder = std::thread::spawn(move || {
            let g = HELD.lock().unwrap();
            tx.send(()).unwrap();
            std::thread::sleep(Duration::from_millis(200));
            drop(g);
        });
        rx.recv().unwrap();
        let t = Instant::now();
        // the first child has a copy of the lock that nobody will ever open
        let cx = jupynvim::runtime::jobs::JobCx { cancel: &cancel, on_worker: true, shm: None };
        let a = isolate::run(&cx, isolate::Task::Read, t + isolate::MAX_TIME, 0, |_| Ok(isolate::Reply { w: *HELD.lock().unwrap(), ..Default::default() }));
        let took = t.elapsed();
        holder.join().unwrap();
        (a.map(|a| a.reply.w).map_err(|_| ()), took)
    });
    assert_eq!(answer, Ok(5));
}

#[test]
fn a_system_with_no_room_for_a_process_is_answered_in_words() {
    // SAFETY: a plain question.
    if unsafe { libc::geteuid() } == 0 {
        // the limit on processes does not bind root
        return;
    }
    let r = in_child_as("process_no_fork", "");
    assert_eq!(r.exit, 0);
    assert_ne!(r.status, OK);
    assert!(r.message.starts_with("cannot read the SVG: no process to do it in: "), "{:?}", r.message);
}

#[test]
fn every_job_beside_busy_workers_answers_and_leaves_no_process() {
    let r = in_child_as("process_many", "");
    assert_eq!(r.exit, 0);
    let (jobs, rest) = r.message.split_once(" jobs, ").unwrap_or_else(|| panic!("{:?}", r.message));
    assert_eq!(jobs, "400");
    assert_eq!(rest, format!("waitpid -1 errno {}", libc::ECHILD), "a job left a process to reap");
}

#[test]
fn a_crash_in_a_job_prints_nothing() {
    use std::io::Read;
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "child_case", "--ignored", "--nocapture", "--test-threads=1"])
        .env("JNV_HOSTILE_CASE", "big_siblings")
        .env("JNV_HOSTILE_KIND", "probe")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn the test binary");
    let mut text = String::new();
    child.stderr.take().unwrap().read_to_string(&mut text).unwrap();
    assert!(child.wait().unwrap().success());
    assert_eq!(text, "", "Neovim's stderr is the terminal");
}

/// When a job that never ends by itself is answered, on a canvas of `w` x `h` in `medium`.
fn clock_of(src: &'static [u8], w: u32, h: u32, medium: u8) -> Duration {
    let mut req = prepare_req(src, w, h);
    req[26] = medium;
    let (a, took) = job_on_worker(PREPARE, req, LIMIT);
    assert_eq!(a.message(), LONG_DRAW);
    took
}

#[test]
fn the_clock_of_a_job_leaves_room_for_the_work_after_it() {
    // what follows a draw is the worker's: a direct transmit of 70 MB of noise takes it more than a
    // second, and the answer must still come within the budget; a clock that did not know would let
    // such a draw run up to its last moment
    let src = keep(backtracking_selector());
    let (shm, direct) = (0, 1);
    let (w, h) = (3000, 5940);
    rerun(|| {
        let [small, big_direct, big_shm] = std::thread::scope(|s| {
            [(100, 100, direct), (w, h, direct), (w, h, shm)].map(|(w, h, m)| s.spawn(move || clock_of(src, w, h, m))).map(|t| t.join().unwrap())
        });
        // no load makes a clock end early, so these two hold in any run: a job with no work after it
        // gets the whole clock, and through shared memory no work follows
        assert!(small > Duration::from_millis(8500), "{small:?}");
        assert!(big_shm > Duration::from_millis(8000), "{big_shm:?}");
        // the rest of the budget is for the worker, and the same draw, ending as late as it can, leaves
        // it what its answer takes
        if small >= BUDGET - Duration::from_millis(500) {
            return Err(format!("the small job answered at {small:?}"));
        }
        if big_direct + isolate::transmit_time(w as u64 * h as u64 * 4) >= BUDGET {
            return Err(format!("the direct job answered at {big_direct:?}"));
        }
        if big_direct >= small - Duration::from_millis(800) {
            return Err(format!("the direct job answered at {big_direct:?} beside {small:?}"));
        }
        Ok(())
    });
}

// ------------------------------------------------------------ real content

/// The canvas of a PREPARE through shared memory, read back, and removed.
fn drawn_canvas(src: &[u8], w: u32, h: u32) -> Vec<u8> {
    let mut req = prepare_req(src, w, h);
    // the shared-memory medium
    req[26] = 0;
    canvas_of(req, w, h)
}

/// The canvas of this PREPARE, which asks for the shared-memory medium.
fn canvas_of(req: Vec<u8>, w: u32, h: u32) -> Vec<u8> {
    let (a, _) = answered(PREPARE, req);
    let o = a.ok();
    assert_eq!(&o[..4], b"JIR1");
    let u32at = |at: usize| u32::from_le_bytes(o[at..at + 4].try_into().unwrap()) as usize;
    let nframes = u32at(8);
    let mut at = 24;
    for _ in 0..nframes {
        at += 8 + u32at(at + 4);
    }
    let nn = u32at(at);
    assert_eq!(nn, 1, "one object");
    at += 4;
    let l = o[at] as usize;
    let name = String::from_utf8(o[at + 1..at + 1 + l].to_vec()).unwrap();
    let len = w as usize * h as usize * 4;
    let c = std::ffi::CString::new(name.clone()).unwrap();
    // SAFETY: opens the object the answer names, maps it read-only, copies, and removes it.
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_RDONLY, 0);
        assert!(fd >= 0, "shm_open({name})");
        let m = libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ, libc::MAP_SHARED, fd, 0);
        assert_ne!(m, libc::MAP_FAILED);
        let v = std::slice::from_raw_parts(m as *const u8, len).to_vec();
        libc::munmap(m, len);
        libc::close(fd);
        libc::shm_unlink(c.as_ptr());
        v
    }
}

fn count_pixels(canvas: &[u8], f: impl Fn(&[u8]) -> bool) -> usize {
    canvas.chunks_exact(4).filter(|p| f(p)).count()
}

const TEXT_AT: &str = "x=\"5\" y=\"40\" font-size=\"30\" fill=\"#000\"";

/// An SVG of 200 x 60 that says Hello, written the plain way.
fn hello() -> String {
    format!("<svg {NS} width=\"200\" height=\"60\"><text {TEXT_AT}>Hello</text></svg>")
}

/// The pixels of ink in a drawing of `svg`, with the MIME type the editor passes for an SVG output.
fn ink(svg: &[u8]) -> usize {
    let mut req = prepare_req(keep(svg.to_vec()), 200, 60);
    req[26] = 0; // the shared-memory medium
    req[28] = 6; // image/svg+xml
    count_pixels(&canvas_of(req, 200, 60), |p| p[3] > 100)
}

/// Text found by another route than the plain one draws what the plain one
/// draws, and there is ink: fonts ship with the library for a machine that has none.
fn same_ink_as_plain_text(svg: &[u8], what: &str) {
    same_ink_as(svg, hello().as_bytes(), what);
}

fn same_ink_as(svg: &[u8], plain: &[u8], what: &str) {
    let want = ink(plain);
    assert!(want > 0, "no ink in plain text");
    assert_eq!(ink(svg), want, "{what}");
}

/// A node as graphviz writes it, in the font it names unless told otherwise.
fn graph_node(label: &str) -> Vec<u8> {
    format!(
        "<svg width=\"200pt\" height=\"60pt\" viewBox=\"0.00 0.00 200.00 60.00\" {NS}>\n\
         <g id=\"graph0\" class=\"graph\" transform=\"scale(1 1) rotate(0) translate(4 56)\">\n<title>G</title>\n\
         <g id=\"node1\" class=\"node\">\n<title>a</title>\n\
         <ellipse fill=\"none\" stroke=\"black\" cx=\"96\" cy=\"-26\" rx=\"90\" ry=\"24\"/>\n\
         {label}\n</g>\n</g>\n</svg>\n"
    )
    .into_bytes()
}

/// `label` in the family a text element names, at the place of the first letter of [`hello`].
fn in_family(attrs: &str, label: &str) -> Vec<u8> {
    format!("<svg {NS} width=\"200\" height=\"60\"><text {TEXT_AT} {attrs}>{label}</text></svg>").into_bytes()
}

#[test]
fn the_label_of_a_graph_node_is_drawn() {
    let bare = ink(&graph_node(""));
    let label = "<text xml:space=\"preserve\" text-anchor=\"middle\" x=\"96\" y=\"-22.3\" font-family=\"Times,serif\" font-size=\"14.00\">a label</text>";
    let with = ink(&graph_node(label));
    assert!(with > bare + 40, "the label added {} pixels of ink to the {bare} of the node", with - bare);
}

#[test]
fn text_is_drawn_whatever_family_it_names() {
    // what the tools write: a generic, a stack that ends in one, a family no machine has, and nothing
    let matplotlib = "style=\"font: 30px 'DejaVu Sans', 'Bitstream Vera Sans', 'Computer Modern Sans Serif', 'Lucida Grande', 'Verdana', 'Geneva', 'Lucid', 'Arial', 'Helvetica', 'Avant Garde', sans-serif\"";
    for attrs in [
        "",
        "font-family=\"sans-serif\"",
        "font-family=\"serif\"",
        "font-family=\"monospace\"",
        "font-family=\"cursive\"",
        "font-family=\"fantasy\"",
        "font-family=\"Times,serif\"",
        "font-family=\"Helvetica Neue, Helvetica, Arial, sans-serif\"",
        "font-family=\"No Such Family\"",
        matplotlib,
    ] {
        let n = ink(&in_family(attrs, "Hello"));
        assert!(n > 100, "{attrs:?}: {n} pixels of ink");
    }
}

#[test]
fn bold_and_italic_text_look_it() {
    // A machine whose sans family has a bold and an italic face. On Linux that is a fontconfig file of its
    // own that names Noto Sans in its three looks, the faces of the library: a machine that has only the
    // regular face of its sans family (Debian with fonts-dejavu-core) has no italic to draw, and the
    // library does not make one up, where a browser slants the regular face (see the ledger). A Mac has them.
    let sans = "font-family=\"sans-serif\"";
    let looks = [format!("@{sans}"), format!("@{sans} font-weight=\"bold\""), format!("@{sans} font-style=\"italic\"")];
    let looks: Vec<&str> = looks.iter().map(String::as_str).collect();
    #[cfg(target_os = "linux")]
    let drawn = {
        let dir = FontDir::new("looks");
        let conf = fontconfig_of(&dir, &["NotoSans-Regular.ttf", "NotoSans-Bold.ttf", "NotoSans-Italic.ttf"]);
        // no fc-match answers: its sans-serif is what the fixed list gives, Noto Sans
        let nothing = FontDir::new("looks-none").path().join("fc-match");
        drawn_in_child(&looks, &[(FC_MATCH, nothing.as_os_str()), ("FONTCONFIG_FILE", conf.as_os_str()), ("HOME", dir.path().as_os_str())])
    };
    #[cfg(not(target_os = "linux"))]
    let drawn = drawn_in_child(&looks, &[]);
    let (regular, bold, italic) = (ink_of(&drawn[0]), ink_of(&drawn[1]), &drawn[2]);
    assert!(bold > regular + regular / 5, "bold has {bold} pixels of ink, regular {regular}");
    assert_ne!(drawn[0], *italic, "italic text is drawn as upright text");
}

/// The rightmost column with ink on the canvas of `label`.
fn right_edge(attrs: &str, label: &str) -> usize {
    let mut req = prepare_req(keep(in_family(attrs, label)), 200, 60);
    req[26] = 0;
    req[28] = 6;
    let c = canvas_of(req, 200, 60);
    (0..200).rev().find(|x| (0..60).any(|y| c[(y * 200 + x) * 4 + 3] > 100)).expect("no ink")
}

#[test]
fn monospace_text_keeps_its_columns() {
    let mono = "font-family=\"monospace\"";
    let (narrow, wide) = (right_edge(mono, "lllllllll"), right_edge(mono, "WWWWWWWWW"));
    assert!(narrow.abs_diff(wide) <= 8, "the same count of letters ends at column {narrow} and at {wide}");
}

/// The canvas `Hello` is drawn on in the families `families` (a `font-family` attribute), through a
/// real worker.
fn said(families: &str) -> Vec<u8> {
    written(&format!("font-family=\"{families}\""))
}

fn written(attrs: &str) -> Vec<u8> {
    let mut req = prepare_req(keep(in_family(attrs, "Hello")), 200, 60);
    req[26] = 0;
    req[28] = 6;
    let c = canvas_of(req, 200, 60);
    assert!(count_pixels(&c, |p| p[3] > 100) > 100, "{attrs:?} drew no text");
    c
}

#[test]
fn family_names_and_generic_keywords_are_read_as_css_reads_them() {
    // `dot` writes what graphviz was told, and sklearn's export_graphviz tells it helvetica: the
    // attribute of a decision tree is `Helvetica,sans-Serif`. CSS compares both a family name and a
    // generic keyword without regard to ASCII case, so each pair is one drawing. The first pair is a
    // machine that has Helvetica or that has no fonts; the others tell a machine that has Arial and
    // Times apart from one that falls to the serif face.
    for (written, lower) in [
        ("Helvetica,sans-Serif", "Helvetica,sans-serif"),
        ("NoSuchFace,sans-Serif", "NoSuchFace,sans-serif"),
        ("NoSuchFace,Monospace", "NoSuchFace,monospace"),
        ("NoSuchFace,SANS-SERIF", "NoSuchFace,sans-serif"),
        ("arial", "Arial"),
        ("ARIAL,sans-serif", "Arial,sans-serif"),
        ("courier new", "Courier New"),
        ("noto sans mono", "Noto Sans Mono"),
    ] {
        assert!(said(written) == said(lower), "{written:?} is not drawn as {lower:?}");
    }
    // not the same thing under another name: the keyword is the generic, not the serif that a name nobody has falls to
    assert!(said("NoSuchFace,sans-Serif") != said("NoSuchFace,serif") || said("sans-serif") == said("serif"), "sans-Serif drawn as serif");
}

#[test]
#[cfg(target_os = "macos")]
fn on_a_mac_a_generic_is_the_face_a_browser_draws_it_in() {
    // Chrome and Electron draw these, though a Mac has the second of each too: `dot` writes
    // font-family="monospace" for what torchviz gives it, and GitHub's stack names Menlo
    for (family, face, other) in [
        ("monospace", "Menlo", "Courier New"),
        ("sans-serif", "Helvetica", "Arial"),
        ("serif", "Times", "Times New Roman"),
        ("cursive", "Apple Chancery", "Comic Sans MS"),
        ("ui-monospace, SFMono-Regular, Menlo, Consolas, monospace", "Menlo", "Courier New"),
    ] {
        assert!(said(family) == said(face), "{family:?} is not drawn in {face}");
        assert!(said(family) != said(other), "{family:?} is drawn in {other}");
    }
    // and text that names no family is the browser's default, the serif one
    assert!(written("") == said("Times"), "no family is not drawn in Times");
}

#[test]
#[cfg(target_os = "macos")]
fn on_a_mac_a_metric_family_it_lacks_is_what_a_browser_makes_of_it() {
    // a Mac has no fontconfig, so nothing stands in for these: Chrome skips the name like any other
    // it lacks, and the next in the list decides
    for (family, face) in [("Liberation Sans", "serif"), ("Liberation Sans, monospace", "monospace"), ("Arimo, Georgia", "Georgia")] {
        assert!(said(family) == said(face), "{family:?} is not drawn as {face:?}");
    }
}

#[test]
#[cfg(target_os = "macos")]
fn on_a_mac_the_ui_words_of_css_are_skipped_as_a_browser_skips_them() {
    // Tailwind's font-serif and font-mono stacks: Chrome has no face for these words, which name the
    // fonts of Safari
    for (family, face) in [("ui-serif, Georgia, Cambria, Times New Roman, Times, serif", "Georgia"), ("ui-sans-serif, Georgia", "Georgia"), ("ui-monospace", "Times")] {
        assert!(said(family) == said(face), "{family:?} is not drawn in {face}");
    }
}

// ----------------------------------------------------- the fonts a process finds

/// The variable of a child of the font cases that names the program it asks in place of the one of the machine.
const FC_MATCH: &str = "JNV_FC_MATCH";

/// A folder of its own for a case, gone after it, with scripts in it that stand for `fc-match`.
struct FontDir(PathBuf);

impl FontDir {
    fn new(label: &str) -> FontDir {
        static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!("jnv-hostile-{label}-{}-{}", std::process::id(), N.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
        std::fs::create_dir_all(&dir).expect("a folder for the case");
        FontDir(dir)
    }

    #[cfg(target_os = "linux")]
    fn path(&self) -> &std::path::Path {
        &self.0
    }

    /// An executable script. It answers `--settle` at once: a file just written can be busy for an
    /// exec while another thread's fork still holds it open, and the first exec waits that out here,
    /// before any child of the case runs it.
    fn script(&self, name: &str, body: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = self.0.join(name);
        std::fs::write(&path, format!("#!/bin/sh\n[ \"$1\" = --settle ] && exit 0\n{body}\n")).expect("the script");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("its mode");
        for _ in 0..400 {
            match Command::new(&path).arg("--settle").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status() {
                Err(e) if e.kind() == std::io::ErrorKind::ExecutableFileBusy => std::thread::sleep(Duration::from_millis(5)),
                other => {
                    other.expect("the script runs");
                    break;
                }
            }
        }
        path
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.0.join(name)).unwrap_or_default()
    }

    /// A PATH that starts here, for the process of a case.
    fn path_first(&self) -> std::ffi::OsString {
        let mut dirs = vec![self.0.clone()];
        dirs.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
        std::env::join_paths(dirs).expect("a PATH")
    }
}

impl Drop for FontDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The child of the font cases: `Hello` drawn in each family of `JNV_FONTS_FAMILIES` (separated by `;`,
/// an empty one is a text with no family, and one that starts with `@` is a string of attributes of the
/// text) through a worker, and the hash of each canvas with its pixels of ink, as `hash:ink`. The
/// fonts of a process are found once, so a case that sets up another machine runs in a child; there
/// [`FC_MATCH`] names the program that stands in for the `fc-match` of that machine.
fn fonts_case() {
    use std::hash::{DefaultHasher, Hash, Hasher};
    if let Some(program) = std::env::var_os(FC_MATCH) {
        jupynvim::image::fonts::system_asking(&program);
    }
    let list = std::env::var("JNV_FONTS_FAMILIES").unwrap_or_default();
    let hashes: Vec<String> = list
        .split(';')
        .map(|family| {
            let attrs = match family.strip_prefix('@') {
                Some(attrs) => attrs.to_string(),
                None if family.is_empty() => String::new(),
                None => format!("font-family=\"{family}\""),
            };
            let mut req = prepare_req(keep(in_family(&attrs, "Hello")), 200, 60);
            req[26] = 0;
            req[28] = 6;
            let canvas = canvas_of(req, 200, 60);
            let ink = count_pixels(&canvas, |p| p[3] > 100);
            assert!(ink > 100, "{family:?} drew no text");
            let mut h = DefaultHasher::new();
            canvas.hash(&mut h);
            format!("{:016x}:{ink}", h.finish())
        })
        .collect();
    println!("JNV_HOSTILE_RESULT status=0 took_ms=0 message={}", hashes.join(","));
    use std::io::Write;
    let _ = std::io::stdout().flush();
}

/// What `Hello` looks like in each of `families` (see [`fonts_case`]) in a process of its own with these
/// variables of the environment: the hash of each drawing and its ink, as `hash:ink`.
fn drawn_in_child(families: &[&str], env: &[(&str, &OsStr)]) -> Vec<String> {
    let list = families.join(";");
    let mut all: Vec<(&str, &OsStr)> = vec![("JNV_FONTS_FAMILIES", OsStr::new(&list))];
    all.extend_from_slice(env);
    let _beside_the_others = JOBS.read().unwrap_or_else(PoisonError::into_inner);
    let r = child_run_env("fonts_draw", "prepare", &all);
    assert_eq!((r.exit, r.status), (0, OK), "the child drew nothing: exit {}, {}", r.exit, r.message);
    let drawn: Vec<String> = r.message.split(',').map(String::from).collect();
    assert_eq!(drawn.len(), families.len());
    drawn
}

/// The pixels of ink of a drawing of [`drawn_in_child`].
fn ink_of(drawn: &str) -> usize {
    drawn.rsplit(':').next().and_then(|n| n.parse().ok()).expect("hash:ink")
}

/// A fontconfig file in `dir` that names a folder holding these faces of the library (`vendor/fonts`), so
/// that a process with `FONTCONFIG_FILE` set to it has no other system fonts than these.
#[cfg(target_os = "linux")]
fn fontconfig_of(dir: &FontDir, faces: &[&str]) -> PathBuf {
    let fonts = dir.path().join("fonts");
    std::fs::create_dir_all(&fonts).unwrap();
    for face in faces {
        std::fs::copy(format!("{}/vendor/fonts/{face}", env!("CARGO_MANIFEST_DIR")), fonts.join(face)).unwrap();
    }
    let conf = dir.path().join("fonts.conf");
    std::fs::write(&conf, format!("<?xml version=\"1.0\"?>\n<fontconfig><dir>{}</dir></fontconfig>\n", fonts.display())).unwrap();
    conf
}

#[test]
#[cfg(target_os = "macos")]
fn on_a_mac_fontconfig_is_not_asked() {
    // Chrome on a Mac uses no fontconfig, a Homebrew one included: a text through a real worker, with
    // an `fc-match` first on the PATH of the process, leaves no record of a question
    let dir = FontDir::new("mac");
    dir.script("fc-match", "printf '%s\\n' \"$3\" >> \"${0%/*}/calls\"\nprintf 'Noto Sans'");
    let path = dir.path_first();
    let drawn = drawn_in_child(&["monospace", "serif", ""], &[("PATH", path.as_os_str())]);
    assert_eq!(drawn.len(), 3);
    assert_eq!(dir.read("calls"), "", "a Mac asked fontconfig");
}

#[test]
#[cfg(target_os = "linux")]
fn on_linux_an_fc_match_first_on_the_path_is_not_asked_where_the_machine_has_its_own() {
    // A conda, Pixi or Homebrew environment puts a fontconfig of its own first on PATH, with files of its
    // own, and a browser on the machine reads the files of the machine. Where the machine has no program
    // of its own (NixOS, a bare container) the name goes by PATH, and it keeps LD_LIBRARY_PATH.
    let dir = FontDir::new("env");
    dir.script("fc-match", "printf '%s\\n' \"$LD_LIBRARY_PATH\" >> \"${0%/*}/calls\"\nprintf 'Noto Sans'");
    let path = dir.path_first();
    let drawn = drawn_in_child(&["monospace"], &[("PATH", path.as_os_str()), ("LD_LIBRARY_PATH", OsStr::new("/nonexistent/lib"))]);
    assert_eq!(drawn.len(), 1);
    if std::path::Path::new("/usr/bin/fc-match").exists() {
        assert_eq!(dir.read("calls"), "", "the program first on PATH was asked, and the machine has its own");
    } else {
        assert_eq!(dir.read("calls"), "/nonexistent/lib\n".repeat(7), "the machine has no program of its own: PATH is asked, with the variable it has");
    }
}

#[test]
#[cfg(target_os = "linux")]
fn on_linux_the_library_folder_of_an_environment_does_not_reach_the_program_of_the_machine() {
    // LD_LIBRARY_PATH with the folder of a conda environment, which setup guides of GPU libraries ask for,
    // makes the program of the machine load the fontconfig of that environment
    let dir = FontDir::new("libs");
    let program = dir.script("fc-match", "printf '[%s]\\n' \"$LD_LIBRARY_PATH\" >> \"${0%/*}/calls\"\nprintf 'Noto Sans'");
    drawn_in_child(&["monospace"], &[(FC_MATCH, program.as_os_str()), ("LD_LIBRARY_PATH", OsStr::new("/nonexistent/lib"))]);
    assert_eq!(dir.read("calls"), "[]\n".repeat(7), "a question kept the variable");
}

#[test]
#[cfg(target_os = "linux")]
fn on_linux_a_generic_is_what_fontconfig_answers() {
    // A machine whose only face is Noto Sans, named by a fontconfig file of its own (the faces of the
    // library are Noto Sans and Noto Sans Mono), and whose `fc-match` answers Noto Sans to every
    // question, monospace included. A text in monospace is drawn in that face, where the fixed list
    // has the monospace face of the library: that is what the same machine draws when no `fc-match`
    // answers.
    let dir = FontDir::new("linux");
    let conf = fontconfig_of(&dir, &["NotoSans-Regular.ttf"]);
    let program = dir.script("fc-match", "printf '%s\\n' \"$3\" >> \"${0%/*}/calls\"\nprintf 'Noto Sans'");
    let nothing = FontDir::new("linux-none").path().join("fc-match");
    let families = ["monospace", "Noto Sans", "Noto Sans Mono", "sans-serif", ""];
    let on = |program: &OsStr| drawn_in_child(&families, &[(FC_MATCH, program), ("FONTCONFIG_FILE", conf.as_os_str()), ("HOME", dir.path().as_os_str())]);
    let asked = on(program.as_os_str());
    assert!(asked[0] == asked[1], "monospace is not drawn in the family fontconfig answers for it: {asked:?}, the questions: {:?}", dir.read("calls"));
    assert!(asked[3] == asked[1] && asked[4] == asked[1], "sans-serif or a text with no family is not drawn in what fontconfig answers");
    let mut calls: Vec<String> = dir.read("calls").lines().map(String::from).collect();
    calls.sort();
    let mut want: Vec<String> = ["", "sans-serif", "serif", "monospace", "Arial", "Times New Roman", "Courier New"].iter().map(|q| format!("{q}:scalable=true")).collect();
    want.sort();
    assert_eq!(calls, want, "the questions fontconfig was asked, once each");
    // no fc-match at all, as in a bare container: the fixed lists, so monospace is the face of the library
    let bare = on(nothing.as_os_str());
    assert!(bare[0] == bare[2] && bare[0] != bare[1], "with no answers monospace is not the monospace face of the library");
    assert!(asked[0] != bare[0], "the answers changed nothing");
    // a text asks once: five drawings, and the record of the first run holds seven lines
    assert_eq!(dir.read("calls").lines().count(), 7, "fontconfig was asked more than once");
}

#[test]
#[cfg(target_os = "linux")]
fn on_linux_monospace_is_what_the_program_of_the_machine_prints() {
    // the same against the program of this machine: the family it prints for monospace, where the
    // machine has a face by that name (a container with no fonts has neither)
    let Some(answer) = Command::new(jupynvim::image::fonts::fc_match()).args(["-f", "%{family}", "monospace:scalable=true"]).stdin(Stdio::null()).stderr(Stdio::null()).output().ok().filter(|o| o.status.success()) else {
        println!("no fc-match on this machine: the case of its own program is not run");
        return;
    };
    let answer = String::from_utf8_lossy(&answer.stdout).into_owned();
    let family = answer.split(',').next().unwrap_or("").trim().to_string();
    let system = jupynvim::image::fonts::system();
    if family.is_empty() || !system.db.faces().any(|f| f.families.iter().any(|(n, _)| n.eq_ignore_ascii_case(&family))) {
        println!("fc-match answers {family:?} for monospace and the library has no face by that name: the case is not run");
        return;
    }
    let drawn = drawn_in_child(&["monospace", &family], &[]);
    assert!(drawn[0] == drawn[1], "monospace is not drawn in {family}, what fc-match prints for it");
}

#[test]
fn text_no_face_holds_is_not_left_out() {
    // a machine with few fonts has no face for it, and the box a browser would show says so
    assert!(ink(&in_family("", "\u{4e2d}\u{6587}")) > 40, "the text left no mark");
}

#[test]
fn text_behind_a_namespace_prefix_is_drawn() {
    // what xml.etree.ElementTree writes unless a namespace was registered: a notebook that edits an
    // SVG with it and shows IPython.display.SVG(ET.tostring(root)) has no "<text" in its bytes
    let et = format!("<ns0:svg xmlns:ns0=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"60\"><ns0:text {TEXT_AT}>Hello</ns0:text></ns0:svg>");
    same_ink_as_plain_text(et.as_bytes(), "ns0:text");
    let other = format!("<svg:svg xmlns:svg=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"60\"><svg:text {TEXT_AT}>Hello</svg:text></svg:svg>");
    same_ink_as_plain_text(other.as_bytes(), "svg:text");
}

#[test]
fn text_in_a_picture_inside_an_svg_is_drawn() {
    // what a drawing tool writes for an embedded SVG: its text is base64 in the bytes of the outer one
    let b64 = base64::engine::general_purpose::STANDARD.encode(hello());
    // (a URL's scheme has any case, and any character of an attribute may be a reference)
    for url in ["data:image/svg+xml", "data:text/plain", "DATA:image/svg+xml", "&#100;ata:image/svg+xml"] {
        let outer = format!("<svg {NS} width=\"200\" height=\"60\"><image width=\"200\" height=\"60\" xlink:href=\"{url};base64,{b64}\"/></svg>");
        same_ink_as_plain_text(outer.as_bytes(), url);
    }
}

#[test]
fn text_in_a_picture_of_a_filter_is_drawn() {
    let b64 = base64::engine::general_purpose::STANDARD.encode(hello());
    let outer = format!(
        "<svg {NS} width=\"200\" height=\"60\"><filter id=\"f\" filterUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"200\" height=\"60\">\
         <feImage x=\"0\" y=\"0\" width=\"200\" height=\"60\" xlink:href=\"DATA:image/svg+xml;base64,{b64}\"/></filter>\
         <rect width=\"200\" height=\"60\" filter=\"url(#f)\"/></svg>"
    );
    same_ink_as_plain_text(outer.as_bytes(), "feImage");
}

#[test]
fn real_svgs_keep_drawing() {
    // shapes.svg: viewBox 100 x 60, three coloured shapes on white
    let c = drawn_canvas(keep(fixture("shapes.svg")), 100, 60);
    assert!(count_pixels(&c, |p| p[0] > 200 && p[1] < 80 && p[2] < 80) > 500, "the red rectangle");
    assert!(count_pixels(&c, |p| p[2] > 180 && p[0] < 80) > 500, "the blue circle");
    // text.svg: dark text on a light field
    let c = drawn_canvas(keep(fixture("text.svg")), 120, 40);
    assert!(count_pixels(&c, |p| p[0] > 230 && p[1] > 230) > 3000, "the light field");
    assert!(count_pixels(&c, |p| p[0] < 100 && p[1] < 100 && p[3] == 255) > 40, "the text");
    // mpl_scatter.svg: 5,000 markers under a clip path
    let c = drawn_canvas(keep(fixture("mpl_scatter.svg")), 614, 461);
    let blue = count_pixels(&c, |p| p[2] > 150 && p[0] < 100 && p[1] > 80 && p[1] < 160 && p[3] == 255);
    assert!(blue > 3000, "{blue} marker pixels");
    let white = count_pixels(&c, |p| p[0] == 255 && p[1] == 255 && p[2] == 255);
    assert!(white > 30_000, "{white} white pixels around the points");
    // soft_mask.svg: a gradient mask over dots, a blurred circle mask
    let c = drawn_canvas(keep(fixture("soft_mask.svg")), 200, 120);
    if let Ok(dir) = std::env::var("JNV_DUMP_DIR") {
        std::fs::write(format!("{dir}/soft_mask.rgba"), &c).unwrap();
    }
    let dots = count_pixels(&c, |p| p[1] > 150 && p[0] < 120 && p[2] < 160 && p[3] == 255);
    assert!(dots > 40, "{dots} dot pixels");
    let red = count_pixels(&c, |p| p[0] > 200 && p[1] < 120 && p[2] < 120);
    assert!(red > 100, "{red} pixels of the masked red rectangle");
    // the gradient mask fades the dots out to the right: centres of the top row at x = 5, 95 and 175
    let diff = |x: usize, y: usize| {
        let p = &c[(y * 200 + x) * 4..][..4];
        p[1] as i32 - p[0] as i32
    };
    let (d0, d1, d2) = (diff(5, 5), diff(95, 5), diff(175, 5));
    assert!(d0 > 100 && d0 > d1 + 30 && d1 > d2 + 30 && d2 < 40, "the dots fade out: {d0} {d1} {d2}");
}

/// Not a check: where the time of a DAG goes (`JNV_DAG_KIND=marker JNV_DAG_N=8 cargo test --release
/// -p libjupynvim --test image_hostile dag_timing -- --ignored --nocapture`).
#[test]
#[ignore]
fn dag_timing() {
    let (Ok(kind), Ok(n)) = (std::env::var("JNV_DAG_KIND"), std::env::var("JNV_DAG_N")) else { return };
    let src = keep(dag(&kind, n.parse().unwrap()));
    let (a, probe) = on_worker(PROBE, probe_req(src), Duration::from_secs(300));
    println!("{kind} {n}: PROBE {probe:?} {}", if a.status == OK { "ok".into() } else { String::from_utf8_lossy(&a.bytes).into_owned() });
    let (a, prep) = on_worker(PREPARE, prepare_req(src, 100, 100), Duration::from_secs(300));
    println!("{kind} {n}: PREPARE {prep:?} {}", if a.status == OK { "ok".into() } else { String::from_utf8_lossy(&a.bytes).into_owned() });
}

/// Not a check: the time and peak memory of cases, each in a child process (`JNV_CASES=dag_mask,dag_clip cargo
/// test --release -p libjupynvim --test image_hostile report_cases -- --ignored --nocapture`).
#[test]
#[ignore]
fn report_cases() {
    let Ok(list) = std::env::var("JNV_CASES") else { return };
    for case in list.split(',') {
        let r = in_child(case);
        println!("CASE {case}: status {} took {} ms peak {} MB exit {} :: {}", r.status, r.took_ms, r.peak_rss >> 20, r.exit, &r.message[..r.message.len().min(120)]);
    }
}

/// Not a check: PROBE and PREPARE of every `.svg` file under the folders of `JNV_SVG_DIRS` (separated by
/// `:`), real files of real programs, to see that no limit refuses one (`JNV_SVG_DIRS=/usr/share cargo
/// test --release -p libjupynvim --test image_hostile real_svg_sweep -- --ignored --nocapture`).
#[test]
#[ignore]
fn real_svg_sweep() {
    let Ok(dirs) = std::env::var("JNV_SVG_DIRS") else { return };
    let mut files = Vec::new();
    let mut stack: Vec<std::path::PathBuf> = dirs.split(':').filter(|d| !d.is_empty()).map(Into::into).collect();
    while let Some(p) = stack.pop() {
        let Ok(md) = std::fs::symlink_metadata(&p) else { continue };
        if md.is_dir() {
            if let Ok(rd) = std::fs::read_dir(&p) {
                stack.extend(rd.flatten().map(|e| e.path()));
            }
        } else if md.is_file() && p.extension().is_some_and(|e| e == "svg") {
            files.push(p);
        }
    }
    files.sort();
    let (mut drawn, mut refused, mut unreadable) = (0, 0, 0);
    let mut slowest = (Duration::ZERO, String::new());
    for f in &files {
        let Ok(bytes) = std::fs::read(f) else { continue };
        let src = keep(bytes);
        // as the editor asks: the MIME of the output is known
        let mut req = probe_req(src);
        req[5] = 6;
        let (a, t0) = on_worker(PROBE, req, LIMIT);
        if a.status != OK {
            let m = String::from_utf8_lossy(&a.bytes).into_owned();
            if m.contains("links too many") || m.contains("too many style") || m.contains("too much memory") || m.contains("too long") || m.contains("too large") || m.contains("too complex") || m.contains("its process") {
                refused += 1;
                println!("REFUSED {}: {m}", f.display());
            } else {
                unreadable += 1;
                println!("UNREADABLE {}: {m}", f.display());
            }
            continue;
        }
        let o = a.bytes;
        let (w, h) = (u32::from_le_bytes(o[8..12].try_into().unwrap()), u32::from_le_bytes(o[12..16].try_into().unwrap()));
        let (dw, dh) = (w.clamp(1, 1600), h.clamp(1, 1600));
        let mut req = prepare_req(src, dw, dh);
        req[28] = 6;
        let (a, t1) = on_worker(PREPARE, req, LIMIT);
        if a.status == OK {
            drawn += 1;
        } else {
            refused += 1;
            println!("REFUSED {} ({w}x{h}): {}", f.display(), String::from_utf8_lossy(&a.bytes));
        }
        if t0 + t1 > slowest.0 {
            slowest = (t0 + t1, f.display().to_string());
        }
    }
    println!("SWEEP {} files: {drawn} drawn, {refused} refused by a limit, {unreadable} not readable as SVG; slowest {:?} {}", files.len(), slowest.0, slowest.1);
}

// ------------------------------------------------- CSS values and HTML in SVG

/// A rectangle whose fill is this value, under this declaration on the root.
fn css_value_svg(root_style: &str, fill: &str) -> Vec<u8> {
    format!("<svg {NS} width=\"20\" height=\"20\" style=\"{root_style}\"><rect width=\"20\" height=\"20\" style=\"fill:{fill}\"/></svg>").into_bytes()
}

/// The SVG is drawn, at once: what it asks for has come to no value, and the
/// rest of the picture stands.
fn drawn_in_time(svg: Vec<u8>, what: &str) {
    let src = keep(svg);
    for (kind, req) in [(PROBE, probe_req(src)), (PREPARE, prepare_req(src, 20, 20))] {
        let (a, _) = job_within(BUDGET, kind, req);
        assert_eq!(a.status, OK, "{what}: {}", String::from_utf8_lossy(&a.bytes));
    }
}

#[test]
fn custom_properties_that_double_themselves_end_at_a_limit() {
    // each one is the one before it twice: two to the fortieth bytes if it were followed
    let mut style = String::from("--v0:xxxxxxxxxxxxxxxx;");
    for i in 1..=40 {
        let _ = write!(style, "--v{i}:var(--v{p})var(--v{p});", p = i - 1);
    }
    drawn_in_time(css_value_svg(&style, "var(--v40, #00ff00)"), "doubling on one element");

    // the same over nested elements, each settling its own
    let mut g = String::from("<g style=\"--v0:xxxxxxxxxxxxxxxx\">");
    let mut end = String::from("</g>");
    for i in 1..=40 {
        let _ = write!(g, "<g style=\"--v{i}:var(--v{p})var(--v{p})\">", p = i - 1);
        end.push_str("</g>");
    }
    let svg = format!("<svg {NS} width=\"20\" height=\"20\">{g}<rect width=\"20\" height=\"20\" fill=\"var(--v40, #00ff00)\"/>{end}</svg>");
    drawn_in_time(svg.into_bytes(), "doubling down a tree");
}

#[test]
fn a_value_made_again_and_again_is_refused_in_time() {
    // a value of half a megabyte, used by 2,000 elements: a gigabyte of attributes if it were kept
    let long = "x".repeat(500_000);
    let mut s = format!("<svg {NS} width=\"20\" height=\"20\" style=\"--v:{long}\">");
    for _ in 0..2_000 {
        s.push_str("<rect width=\"1\" height=\"1\" fill=\"var(--v)\" stroke=\"var(--v)\"/>");
    }
    s.push_str("</svg>");
    let src = keep(s.into_bytes());
    let (a, _) = job_within(BUDGET, PROBE, probe_req(src));
    // what the style sheets cause goes by the budget of the style sheets
    assert_eq!(a.message(), RULES);
}

#[test]
fn functions_nested_past_any_use_end_at_a_limit() {
    let n = 200_000;
    drawn_in_time(css_value_svg("", &format!("{}#000{}", "var(--a, ".repeat(n), ")".repeat(n))), "var in var");
    drawn_in_time(css_value_svg("", &format!("{}#000{}", "light-dark(".repeat(n), ", #fff)".repeat(n))), "light-dark in light-dark");
    drawn_in_time(css_value_svg("", &format!("{}red{}", "color-mix(in srgb, ".repeat(n), ", blue)".repeat(n))), "color-mix in color-mix");
    drawn_in_time(css_value_svg("", &format!("{}red", "var(--a, ".repeat(n))), "left open");
    let calc = format!("<svg {NS} width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\" style=\"stroke-width:{}1px{}\"/></svg>", "calc(".repeat(n), ")".repeat(n));
    drawn_in_time(calc.into_bytes(), "calc in calc");
    let paren = format!("<svg {NS} width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\" style=\"stroke-width:calc({}1px{})\"/></svg>", "(".repeat(n), ")".repeat(n));
    drawn_in_time(paren.into_bytes(), "brackets in calc");
}

#[test]
fn a_long_chain_and_a_long_cycle_of_custom_properties_end() {
    let n = 20_000;
    let mut chain = String::new();
    let mut cycle = String::new();
    for i in 0..n {
        let _ = write!(chain, "--a{i}:var(--a{});", i + 1);
        let _ = write!(cycle, "--a{i}:var(--a{});", (i + 1) % n);
    }
    drawn_in_time(css_value_svg(&chain, "var(--a0, #0f0)"), "a chain");
    drawn_in_time(css_value_svg(&cycle, "var(--a0, #0f0)"), "a cycle");
}

#[test]
fn a_broken_style_sheet_ends() {
    let n = 500_000;
    for (what, css) in [
        ("an open string", format!("a{{fill:'{}", "x".repeat(n))),
        ("an open comment", format!("a{{fill:/*{}", "x".repeat(n))),
        ("open brackets", format!("a{{fill:{}", "(".repeat(n))),
        ("stray closers", format!("a{{{}}}", ")]".repeat(n))),
        ("bad names", format!("a{{{}}}", "1:;".repeat(n))),
        ("nothing but bangs", format!("a{{{}}}", "fill:red!".repeat(n / 8))),
        ("nothing but semicolons", format!("a{{{}}}", ";".repeat(n))),
        ("media in media", format!("{}a{{fill:red}}", "@media all{".repeat(9_900))),
        ("an open media rule", "@media all{a{fill:red}".repeat(4_000)),
        ("an escape at the end", "a{fill:\\".to_string()),
        ("a split character", "a{fill:\\\u{e9}\\\u{e9};stroke:'\\\u{e9}'}".to_string()),
    ] {
        let svg = format!("<svg {NS} width=\"20\" height=\"20\"><style>{}</style><rect width=\"20\" height=\"20\"/></svg>", what_is_xml(&css));
        drawn_in_time(svg.into_bytes(), what);
        // the same in a `style` attribute, where a closing brace ends nothing
        let svg = format!("<svg {NS} width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\" style=\"{}\"/></svg>", what_is_xml(&css).replace('"', "&quot;"));
        drawn_in_time(svg.into_bytes(), what);
    }
}

fn what_is_xml(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;")
}

/// `inner` in a `foreignObject`: the job answers with a picture or says why not, in time.
fn html_answers(inner: &str, what: &str) {
    let svg = format!("<svg {NS} width=\"200\" height=\"60\"><foreignObject width=\"200\" height=\"60\"><div xmlns=\"http://www.w3.org/1999/xhtml\">{inner}</div></foreignObject></svg>");
    let src = keep(svg.into_bytes());
    let mut req = prepare_req(src, 200, 60);
    req[26] = 0;
    req[28] = 6;
    let (a, _) = answered(PREPARE, req);
    if a.status != OK {
        let m = String::from_utf8_lossy(&a.bytes).into_owned();
        assert!(m != COMPLEX_READ && m != COMPLEX_DRAW, "{what}: a process that ended by itself says {m}");
    }
}

#[test]
fn html_past_any_use_ends() {
    html_answers(&format!("{}x{}", "<div>".repeat(1_000), "</div>".repeat(1_000)), "deep blocks");
    html_answers(&format!("{}x{}", "<span>".repeat(1_000), "</span>".repeat(1_000)), "deep inline elements");
    html_answers(&"<p>x</p>".repeat(30_000), "many paragraphs");
    html_answers(&"<br/>".repeat(30_000), "many breaks");
    html_answers(&"<span>x </span>".repeat(5_000), "many runs on many lines");
    html_answers(&format!("<div style=\"width:1px\">{}</div>", "a ".repeat(100_000)), "a word on each line");
    html_answers(&format!("<div style=\"width:0;overflow-wrap:anywhere\">{}</div>", "a".repeat(100_000)), "a letter on each line");
    html_answers(&"x".repeat(2_000_000), "one long word");
    html_answers(&"<li>x</li>".repeat(20_000), "many items out of a list");
    html_answers("<div style=\"font-size:1e39px;line-height:1e39;margin:1e39px;width:1e39px;height:1e39px\">x</div>", "numbers past a float");
    html_answers("<div style=\"font-size:0\">x</div><div style=\"line-height:0\">y</div><div style=\"width:-5px\">z</div>", "sizes of nothing");
}

#[test]
fn many_foreign_objects_end() {
    let mut s = format!("<svg {NS} width=\"200\" height=\"60\">");
    for _ in 0..30_000 {
        s.push_str("<foreignObject width=\"200\" height=\"60\"><div xmlns=\"http://www.w3.org/1999/xhtml\">x</div></foreignObject>");
    }
    s.push_str("</svg>");
    let src = keep(s.into_bytes());
    let (a, _) = answered(PROBE, probe_req(src));
    if a.status != OK {
        let m = String::from_utf8_lossy(&a.bytes).into_owned();
        assert_ne!(m, COMPLEX_READ);
    }
}

// ------------------------------------------------------ pictures past 64 Mpx (D23)

/// A PNG that says it has a billion pixels and holds a few bytes of them: the process the picture is read in
/// finds the end of the data at once. (Before D23 the header was refused for its size.)
#[test]
fn a_png_header_of_a_gigapixel_with_a_short_stream_errors_within_the_budget() {
    let mut ihdr = Vec::new();
    ihdr.extend_from_slice(&32768u32.to_be_bytes());
    ihdr.extend_from_slice(&32768u32.to_be_bytes());
    ihdr.extend_from_slice(&[8, 2, 0, 0, 0]);
    let chunk = |ty: &[u8; 4], data: &[u8]| {
        let mut c = (data.len() as u32).to_be_bytes().to_vec();
        let mut body = ty.to_vec();
        body.extend_from_slice(data);
        c.extend_from_slice(&body);
        c.extend_from_slice(&crc32(&body).to_be_bytes());
        c
    };
    let mut src = b"\x89PNG\r\n\x1a\n".to_vec();
    src.extend_from_slice(&chunk(b"IHDR", &ihdr));
    src.extend_from_slice(&chunk(b"IDAT", &[0x78, 0x01, 0, 0, 0, 0xff, 0xff]));
    src.extend_from_slice(&chunk(b"IEND", &[]));
    let src = keep(src);
    let (a, took) = job_within(BUDGET, PREPARE, prepare_req(src, 100, 100));
    println!("1 Gpx PNG header, short stream: {took:?} {}", String::from_utf8_lossy(&a.bytes));
    let m = a.message();
    assert!(m.starts_with("could not decode the image"), "{m}");
}

/// A valid picture of a billion pixels (1 << 30, the limit), 32 KB of file, is read at the size it is shown at
/// within the budget, or stopped by the clock of its process: never a hang, never more heap than the process's
/// limit, and its process is gone with its job.
///
/// The job runs in a process of the test binary of its own (`process_gigapixel`): in this one the id of the last
/// child made is that of whichever job of the other cases forked last, a process that may well still run, so only
/// there does it name this job's process. As `answered` does, a run that is late or that the job's own clock ended
/// runs again with no other job of this binary beside it.
#[test]
fn a_gigapixel_png_of_zeros_answers_within_the_budget() {
    let r = rerun(|| {
        let r = child_run("process_gigapixel", "");
        let took = Duration::from_millis(r.took_ms);
        let answer = r.message.split_once(' ').map_or("", |(_, a)| a);
        if r.status != OK && is_the_clock_text(answer.as_bytes()) {
            Err(format!("out of time after {took:?}"))
        } else if took >= BUDGET {
            Err(format!("took {took:?}, over the budget"))
        } else {
            Ok(r)
        }
    });
    let (process, answer) = r.message.split_once(' ').unwrap_or((r.message.as_str(), ""));
    println!("1 Gpx PNG of zeros: {} ms, {answer}, its process {process}", r.took_ms);
    assert_eq!(r.exit, 0, "the child ended with {}", r.exit);
    if r.status != OK {
        assert!(answer.contains("takes too long to decode") || answer.contains("too much memory"), "{answer}");
    }
    assert_ne!(process, "there", "the process of the job is still there");
}
