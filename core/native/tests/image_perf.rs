//! Time budgets of the image engine (its Rust parts):
//!
//! - PROBE of a 5 MB PNG, hash included: under 0.8 ms (it runs on the main thread)
//! - PREPARE of a 640x480 plot PNG: under 8 ms; of a 5 MB PNG: under 30 ms; shared memory
//!   and the temporary file (medium 2) alike
//! - PREPARE of the 60 frame 500x320 GIF of the demo notebook: under 150 ms, in either
//! - PREPARE of a 640x480 plot as text runs: under 5 ms; with the block characters
//!   asked for (flags bit 4): under 8 ms
//! - tmux wrapping of a 5 MB transmit: under 1 ms; chunking of 5 MB: under 1 ms
//! - the settle before an isolate's fork, after the first: under 5 microseconds
//! - an SVG's process of its own, from the fork to the answer: under 5 ms of wall clock;
//!   with text, the system fonts found once for all of them: under 8 ms (finding
//!   them again in each process takes 14 ms here, and longer with more fonts)
//! - the seven questions to `fc-match`, asked at once and warm (Linux, where the program is
//!   installed, once per process): under 50 ms
//! - the environment of the process read for the font search, once per process, on the thread
//!   that submits a job: 200 variables in under 100 microseconds
//! - the worker's part of a direct PREPARE of a canvas of noise: what the clock of the
//!   job leaves it (`isolate::transmit_time`)
//!
//! Decided like `math_grammar_perf.rs`: one test measures everything in
//! sequence, prints a table, and times each run with the CPU time of the
//! calling thread (the work is single threaded, and a wall clock also counts
//! the moments the thread waits for a core). A number is the minimum of
//! several runs; a number over its limit is measured again in more rounds
//! (a real regression stays over the limit in every round). The budgets are
//! for a release build on the machine they were measured on; another
//! machine gets them multiplied by how much slower it runs a fixed workload
//! that has nothing to do with images (`Calibration`), never by less than 1,
//! and a debug build three times as much.

use std::hint::black_box;
use std::sync::atomic::AtomicBool;
use std::time::Instant;

use jupynvim::image::{encode, isolate};
use jupynvim::runtime::jobs::{run, JobCx};

const PROBE: u32 = 1280;
const PREPARE: u32 = 1281;
const UNLINK: u32 = 1282;

const ROUNDS: usize = 5;
const RUNS: usize = 7;
const MAX_FACTOR: f64 = 8.0;
/// The calibration workload's time on the machine the budgets were measured
/// on (an Apple silicon Mac, release build), in milliseconds: five readings
/// of `calibration_time` gave 1.189 to 1.193.
const NOMINAL_CALIBRATION_MS: f64 = 1.19;

fn scale() -> f64 {
    if cfg!(debug_assertions) {
        3.0
    } else {
        1.0
    }
}

fn thread_cpu_ms() -> Option<f64> {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: a valid timespec for clock_gettime to write.
    let rc = unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) };
    (rc == 0).then(|| ts.tv_sec as f64 * 1000.0 + ts.tv_nsec as f64 / 1e6)
}

fn now_ms() -> f64 {
    use std::sync::OnceLock;
    static START: OnceLock<Instant> = OnceLock::new();
    thread_cpu_ms().unwrap_or_else(|| START.get_or_init(Instant::now).elapsed().as_secs_f64() * 1000.0)
}

/// The median wall clock of `n` runs, in milliseconds, for work that is not
/// this thread's alone. A busy machine stretches a wall clock, so a median
/// over `limit` is measured again, as `measure` does, and the best one counts.
fn wall_ms<F: FnMut()>(n: usize, limit: Option<f64>, f: &mut F) -> f64 {
    let mut best = f64::INFINITY;
    for _ in 0..ROUNDS {
        let mut all: Vec<f64> = (0..n)
            .map(|_| {
                let t = Instant::now();
                f();
                t.elapsed().as_secs_f64() * 1000.0
            })
            .collect();
        all.sort_by(f64::total_cmp);
        best = best.min(all[n / 2]);
        if limit.is_none_or(|l| best <= l) {
            break;
        }
    }
    best
}

fn time_ms<F: FnMut()>(f: &mut F) -> f64 {
    let t = now_ms();
    f();
    now_ms() - t
}

/// A fixed workload that has nothing to do with images: a scan over bytes with
/// a data dependent branch, a copy and a table of counts.
fn calibration_workload(bytes: &[u8], copy: &mut Vec<u8>) -> u64 {
    let mut counts = [0u64; 256];
    let mut x = 0u64;
    for &b in bytes {
        counts[b as usize] += 1;
        if b > 200 {
            x = x.wrapping_mul(31).wrapping_add(b as u64);
        }
    }
    copy.clear();
    copy.extend_from_slice(bytes);
    counts.iter().enumerate().fold(x, |a, (i, &c)| a.wrapping_add(c.wrapping_mul(i as u64)))
}

fn calibration_best_ms() -> f64 {
    let mut s = 0x2545_f491_4f6c_dd1du64;
    let bytes: Vec<u8> = (0..1 << 20)
        .map(|_| {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            s as u8
        })
        .collect();
    let mut copy = Vec::with_capacity(bytes.len());
    let mut best = f64::MAX;
    for _ in 0..25 {
        best = best.min(time_ms(&mut || {
            black_box(calibration_workload(black_box(&bytes), &mut copy));
        }));
    }
    best
}

fn calibration_factor() -> f64 {
    (calibration_best_ms() / NOMINAL_CALIBRATION_MS).clamp(1.0, MAX_FACTOR)
}

/// Prints the workload's time on this machine (run with --ignored --nocapture
/// to set `NOMINAL_CALIBRATION_MS` on a quiet machine).
#[test]
#[ignore]
fn calibration_time() {
    let v: Vec<f64> = (0..5).map(|_| calibration_best_ms()).collect();
    println!("calibration workload, best of 25, five times: {v:?}");
}

struct Row {
    name: String,
    ms: f64,
    budget: Option<f64>,
}

/// The fastest of `RUNS` runs; if over `limit`, up to `ROUNDS` times more.
fn measure<F: FnMut()>(limit: Option<f64>, f: &mut F) -> f64 {
    let mut best = f64::MAX;
    for round in 0..ROUNDS {
        for _ in 0..RUNS {
            best = best.min(time_ms(f));
        }
        match limit {
            Some(l) if best > l && round + 1 < ROUNDS => continue,
            _ => break,
        }
    }
    best
}

// ----------------------------------------------------------------- inputs

fn fixture(name: &str) -> Vec<u8> {
    let p = format!("{}/../../tests/fixtures/images/{}", env!("CARGO_MANIFEST_DIR"), name);
    std::fs::read(&p).unwrap_or_else(|e| panic!("fixture {p}: {e}"))
}

/// A photograph-like picture: smooth colour fields with seeded noise, tuned so
/// that the PNG is about 5 MB.
fn big_png() -> (Vec<u8>, u32, u32) {
    let (w, h) = (1900u32, 1300u32);
    let mut s = 0x9e37_79b9_7f4a_7c15u64;
    let mut rgb = Vec::with_capacity((w * h * 3) as usize);
    for y in 0..h {
        for x in 0..w {
            let fx = x as f64 / 97.0;
            let fy = y as f64 / 71.0;
            let base = [
                128.0 + 100.0 * (fx.sin() * fy.cos()),
                128.0 + 90.0 * ((fx + fy).sin()),
                128.0 + 100.0 * ((fx - fy).cos()),
            ];
            for b in base {
                s ^= s << 13;
                s ^= s >> 7;
                s ^= s << 17;
                let noise = (s % 25) as f64 - 12.0;
                rgb.push((b + noise).clamp(0.0, 255.0) as u8);
            }
        }
    }
    let im = image::RgbImage::from_raw(w, h, rgb).unwrap();
    let mut out = std::io::Cursor::new(Vec::new());
    im.write_to(&mut out, image::ImageFormat::Png).unwrap();
    (out.into_inner(), w, h)
}

fn probe_req(src: &[u8]) -> Vec<u8> {
    let mut r = b"JIP1".to_vec();
    r.extend_from_slice(&[0, 0, 0, 0]);
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    r
}

#[allow(clippy::too_many_arguments)]
fn prep_req(src: &[u8], mode: u8, medium: u8, cols: u16, rows: u16, cell: (u16, u16), disp: (u32, u32), ids: u32) -> Vec<u8> {
    let mut r = b"JIQ1".to_vec();
    r.extend_from_slice(&1u32.to_le_bytes());
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    r.extend_from_slice(&[0, mode, medium, 2, 0, 0]);
    for v in [cols, rows, cell.0, cell.1, 0] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for v in [disp.0, disp.1, 0x00ff_ffffu32, 128, ids] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for i in 0..ids {
        r.extend_from_slice(&(0x0010_0000 + i).to_le_bytes());
    }
    r
}

fn call(kind: u32, input: &[u8], on_worker: bool) -> Vec<u8> {
    let cancel = AtomicBool::new(false);
    run(kind, input, &JobCx { cancel: &cancel, on_worker, shm: None }).expect("job").unwrap_or_default()
}

/// The shared-memory names of a JIR1 answer.
fn names_of(o: &[u8]) -> Vec<String> {
    let n = u32::from_le_bytes(o[8..12].try_into().unwrap()) as usize;
    let mut at = 24;
    for _ in 0..n {
        let len = u32::from_le_bytes(o[at + 4..at + 8].try_into().unwrap()) as usize;
        at += 8 + len;
    }
    let nn = u32::from_le_bytes(o[at..at + 4].try_into().unwrap()) as usize;
    at += 4;
    let mut v = Vec::new();
    for _ in 0..nn {
        let l = o[at] as usize;
        v.push(String::from_utf8(o[at + 1..at + 1 + l].to_vec()).unwrap());
        at += 1 + l;
    }
    v
}

fn unlink_all(o: &[u8]) {
    let names = names_of(o);
    let mut r = (names.len() as u16).to_le_bytes().to_vec();
    for n in &names {
        r.push(n.len() as u8);
        r.extend_from_slice(n.as_bytes());
    }
    call(UNLINK, &r, false);
}

/// `mpl_scatter.svg` (5,000 markers under a clip path) with ten times the markers.
fn scatter_50k() -> Vec<u8> {
    let text = String::from_utf8(fixture("mpl_scatter.svg")).unwrap();
    let uses: Vec<&str> = text.lines().filter(|l| l.contains("<use xlink:href=\"#mdot\"")).collect();
    assert_eq!(uses.len(), 5000, "mpl_scatter.svg has 5,000 markers");
    let mut out = String::with_capacity(text.len() * 10);
    let mut done = false;
    for l in text.lines() {
        out.push_str(l);
        out.push('\n');
        if !done && std::ptr::eq(l, *uses.last().unwrap()) {
            for _ in 0..9 {
                for u in &uses {
                    out.push_str(u);
                    out.push('\n');
                }
            }
            done = true;
        }
    }
    assert!(done);
    out.into_bytes()
}

// ------------------------------------------------------------------- test

#[test]
fn image_budgets() {
    let k = calibration_factor() * scale();
    let mut rows: Vec<Row> = Vec::new();
    let mut fails: Vec<String> = Vec::new();
    let add = |name: &str, budget: Option<f64>, ms: f64, rows: &mut Vec<Row>, fails: &mut Vec<String>| {
        if let Some(b) = budget {
            if ms > b * k {
                fails.push(format!("{name}: {ms:.3} ms over its budget of {b} ms (x{k:.2})"));
            }
        }
        rows.push(Row { name: name.to_string(), ms, budget });
    };

    let (big, bw, bh) = big_png();
    println!("big png: {} bytes, {bw}x{bh}", big.len());
    assert!(big.len() > 4_500_000 && big.len() < 6_000_000, "the 5 MB PNG is {} bytes", big.len());

    // PROBE of the 5 MB PNG, as the main thread calls it
    let req = probe_req(&big);
    let ms = measure(Some(0.8 * k), &mut || {
        black_box(call(PROBE, black_box(&req), false));
    });
    add("PROBE 5 MB PNG", Some(0.8), ms, &mut rows, &mut fails);

    // PREPARE of a 640x480 plot, shared memory (the local case)
    let plot = fixture("plot.png");
    let req = prep_req(&plot, 0, 0, 640, 480, (1, 1), (640, 480), 1);
    let ms = measure(Some(8.0 * k), &mut || {
        let o = call(PREPARE, black_box(&req), true);
        unlink_all(&o);
    });
    add("PREPARE plot 640x480 (shm)", Some(8.0), ms, &mut rows, &mut fails);
    // the same through the control channel (remote): reported
    let req = prep_req(&plot, 0, 1, 64, 24, (10, 20), (640, 480), 1);
    let ms = measure(None, &mut || {
        black_box(call(PREPARE, black_box(&req), true));
    });
    add("PREPARE plot 640x480 (direct)", None, ms, &mut rows, &mut fails);

    // PREPARE of the 5 MB PNG scaled to a 1000 px wide display (100 columns of 10 px)
    let dh = (1000.0 * bh as f64 / bw as f64).round() as u32;
    let req = prep_req(&big, 0, 0, 100, dh.div_ceil(20) as u16, (10, 20), (1000, dh), 1);
    let ms = measure(Some(30.0 * k), &mut || {
        let o = call(PREPARE, black_box(&req), true);
        unlink_all(&o);
    });
    add("PREPARE 5 MB PNG (shm)", Some(30.0), ms, &mut rows, &mut fails);

    // PREPARE of the demo notebook's GIF: 60 frames of 500x320, every frame its own image
    let gif = fixture("demo.gif");
    let req = prep_req(&gif, 1, 0, 50, 16, (10, 20), (500, 320), 60);
    let ms = measure(Some(150.0 * k), &mut || {
        let o = call(PREPARE, black_box(&req), true);
        unlink_all(&o);
    });
    add("PREPARE demo GIF 60 frames (shm)", Some(150.0), ms, &mut rows, &mut fails);

    // the same three through the temporary file (medium 2): the canvas is drawn in memory and written
    // under the temp folder, one file an image; the removal is the terminal's, so it is out of the clock
    let req = prep_req(&plot, 0, 2, 640, 480, (1, 1), (640, 480), 1);
    let ms = measure(Some(8.0 * k), &mut || {
        let o = call(PREPARE, black_box(&req), true);
        assert_eq!(names_of(&o).len(), 1, "a file medium answer names its file");
        unlink_all(&o);
    });
    add("PREPARE plot 640x480 (file)", Some(8.0), ms, &mut rows, &mut fails);
    let req = prep_req(&big, 0, 2, 100, dh.div_ceil(20) as u16, (10, 20), (1000, dh), 1);
    let ms = measure(Some(30.0 * k), &mut || {
        let o = call(PREPARE, black_box(&req), true);
        unlink_all(&o);
    });
    add("PREPARE 5 MB PNG (file)", Some(30.0), ms, &mut rows, &mut fails);
    let req = prep_req(&gif, 1, 2, 50, 16, (10, 20), (500, 320), 60);
    let ms = measure(Some(150.0 * k), &mut || {
        let o = call(PREPARE, black_box(&req), true);
        assert_eq!(names_of(&o).len(), 60, "a file a frame");
        unlink_all(&o);
    });
    add("PREPARE demo GIF 60 frames (file)", Some(150.0), ms, &mut rows, &mut fails);

    // text mode, 640x480 into 64 columns of 10x20 cells
    let req = prep_req(&plot, 2, 0, 64, 24, (10, 20), (640, 480), 1);
    let ms = measure(Some(5.0 * k), &mut || {
        black_box(call(PREPARE, black_box(&req), true));
    });
    add("PREPARE plot as text 640x480", Some(5.0), ms, &mut rows, &mut fails);

    // the same with the block characters asked for (PREPARE flags bit 4): one more scale, the field of 8 x 8
    // samples a cell, each its colour over the canvas, and the cells read on brightness and both colour axes
    let mut req_blocks = req.clone();
    req_blocks[27] |= 16;
    let o = call(PREPARE, &req_blocks, true);
    assert_eq!(&o[..4], b"JIT2", "the flag asks for the characters");
    let ms = measure(Some(8.0 * k), &mut || {
        black_box(call(PREPARE, black_box(&req_blocks), true));
    });
    add("PREPARE plot as text with block characters 640x480", Some(8.0), ms, &mut rows, &mut fails);

    // what a process of its own adds to an SVG: nothing in it, all of its cost is the
    // fork, its set-up and its end (a wall clock: the child's time is not this thread's)
    let empty = wall_ms(50, Some(5.0 * k), &mut || {
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        assert!(isolate::run(&cx, isolate::Task::Read, Instant::now() + isolate::MAX_TIME, 0, |_| Ok(isolate::Reply::default())).is_ok());
    });
    add("a process of its own, empty", Some(5.0), empty, &mut rows, &mut fails);
    let shapes = fixture("shapes.svg");
    let req = probe_req(&shapes);
    let ms = wall_ms(50, None, &mut || {
        black_box(call(PROBE, black_box(&req), true));
    });
    add("PROBE shapes.svg", None, ms, &mut rows, &mut fails);
    let req = prep_req(&shapes, 0, 1, 64, 24, (10, 20), (640, 384), 1);
    let ms = wall_ms(50, None, &mut || {
        black_box(call(PREPARE, black_box(&req), true));
    });
    add("PREPARE shapes.svg 640x384 (direct)", None, ms, &mut rows, &mut fails);
    // the system fonts are found once, not once for each job's process
    let words = fixture("text.svg");
    let req = probe_req(&words);
    call(PROBE, &req, true);
    let ms = wall_ms(10, Some(8.0 * k), &mut || {
        black_box(call(PROBE, black_box(&req), true));
    });
    add("PROBE text.svg, the fonts known", Some(8.0), ms, &mut rows, &mut fails);

    // the seven questions to fontconfig, asked at once, once per process, before the first SVG with text is
    // drawn on a machine that has it; a wall clock, as the questions are processes of their own
    #[cfg(target_os = "linux")]
    {
        use jupynvim::image::fonts;
        let program = fonts::fc_match();
        let env = fonts::FontEnv::read();
        let present = std::process::Command::new(program)
            .arg("--version")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if present {
            // the first run reads the font cache from disk
            assert!(fonts::ask(program, std::time::Duration::from_secs(2), &env).answered(), "fc-match is on this machine and did not answer");
            let mut unanswered = 0;
            let ms = wall_ms(10, Some(50.0 * k), &mut || {
                if !black_box(fonts::ask(black_box(program), std::time::Duration::from_secs(2), &env)).answered() {
                    unanswered += 1;
                }
            });
            assert_eq!(unanswered, 0, "a run of the seven questions gave no answers");
            add("fc-match, seven questions at once", Some(50.0), ms, &mut rows, &mut fails);
        } else {
            println!("fc-match is not installed on this machine: the seven questions are not timed");
        }
    }

    // the environment of the process is read once, on the thread that submits the first job that needs the
    // font search (the editor's main thread), over 200 variables; the later submissions pay an atomic load
    {
        let names: Vec<String> = (0..200).map(|i| format!("JNV_PERF_ENV_{i:03}")).collect();
        for name in &names {
            std::env::set_var(name, "x".repeat(40));
        }
        let have = jupynvim::image::fonts::FontEnv::read().vars().count();
        assert!(have >= 200, "an environment of {have} variables");
        let ms = measure(Some(0.1 * k), &mut || {
            black_box(jupynvim::image::fonts::FontEnv::read());
        });
        for name in &names {
            std::env::remove_var(name);
        }
        add("font_env_read, 200 variables", Some(0.1), ms, &mut rows, &mut fails);
    }

    // what the worker does with the pixels of a direct PREPARE is what the clock of a draw leaves it:
    // noise is the worst a canvas can be, and the processor time of this thread leaves out the child
    let (nw, nh) = (1600u32, 3000u32);
    let noise = format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{nw}\" height=\"{nh}\"><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\">\
         <feTurbulence baseFrequency=\"0.9\" numOctaves=\"1\"/></filter><rect width=\"{nw}\" height=\"{nh}\" filter=\"url(#f)\"/></svg>"
    );
    let req = prep_req(noise.as_bytes(), 0, 1, nw as u16, nh as u16, (1, 1), (nw, nh), 1);
    let room = isolate::transmit_time(nw as u64 * nh as u64 * 4).as_secs_f64() * 1000.0;
    let ms = (0..3).map(|_| time_ms(&mut || drop(black_box(call(PREPARE, black_box(&req), true))))).fold(f64::MAX, f64::min);
    add("direct PREPARE 1600x3000 of noise, the worker's part", Some(room), ms, &mut rows, &mut fails);

    // past 64 MiB a canvas is compressed at the fastest level
    let (nw, nh) = (4200u32, 4200u32);
    let mut canvas = vec![255u8; nw as usize * nh as usize * 4];
    let mut x = 0x9e37_79b9_7f4a_7c15u64;
    for p in canvas.chunks_exact_mut(4) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        p[..3].copy_from_slice(&x.to_le_bytes()[..3]);
    }
    let room = isolate::transmit_time(canvas.len() as u64).as_secs_f64() * 1000.0;
    let ms = (0..2).map(|_| time_ms(&mut || drop(black_box(encode::direct_transmit(black_box(&canvas), nw, nh, 1, false, None).unwrap())))).fold(f64::MAX, f64::min);
    add("direct transmit 4200x4200 of noise", Some(room), ms, &mut rows, &mut fails);
    drop(canvas);

    // the walk of the SVG draw limits over a drawing of 50,000 elements: mpl_scatter.svg, ten times the points
    let svg = scatter_50k();
    let tree = resvg::usvg::Tree::from_data(&svg, &resvg::usvg::Options::default()).expect("the scatter SVG parses");
    let (sw, sh) = (614u32, 461u32);
    let ts = resvg::tiny_skia::Transform::from_scale(sw as f32 / tree.size().width(), sh as f32 / tree.size().height());
    assert!(jupynvim::image::svg_limits::check(&tree, ts, sw, sh).is_ok(), "the scatter plot is within the limits");
    let ms = measure(Some(5.0 * k), &mut || {
        black_box(jupynvim::image::svg_limits::check(black_box(&tree), ts, sw, sh).is_ok());
    });
    add("svg_limits::check 50,000 elements", Some(5.0), ms, &mut rows, &mut fails);

    // what each isolate settles before its fork, after the first: on a Mac a question to libnotify
    isolate::settle();
    let ms = measure(Some(0.005 * 1000.0 * k), &mut || {
        for _ in 0..1000 {
            isolate::settle();
        }
    }) / 1000.0;
    add("isolate::settle after the first", Some(0.005), ms, &mut rows, &mut fails);

    // tmux wrap and chunking of 5 MB (base64 text has no ESC; a few are mixed in)
    let b64: Vec<u8> = (0..5 * 1024 * 1024).map(|i| b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef"[i % 32]).collect();
    let ms = measure(Some(1.0 * k), &mut || {
        black_box(encode::tmux_wrap(black_box(&b64)));
    });
    add("tmux_wrap 5 MB", Some(1.0), ms, &mut rows, &mut fails);
    let mut with_esc = b64.clone();
    for i in (0..with_esc.len()).step_by(100_003) {
        with_esc[i] = 0x1b;
    }
    let ms = measure(None, &mut || {
        black_box(encode::tmux_wrap(black_box(&with_esc)));
    });
    add("tmux_wrap 5 MB with 52 ESC", None, ms, &mut rows, &mut fails);
    let ms = measure(Some(1.0 * k), &mut || {
        black_box(encode::chunk_b64("a=t,f=32,s=1000,v=1000,o=z,i=1,q=2", black_box(&b64), false));
    });
    add("chunk 5 MB (4096 byte APCs)", Some(1.0), ms, &mut rows, &mut fails);
    let ms = measure(None, &mut || {
        black_box(encode::chunk_b64("a=t,f=32,s=1000,v=1000,o=z,i=1,q=2", black_box(&b64), true));
    });
    add("chunk 5 MB wrapped for tmux", None, ms, &mut rows, &mut fails);

    println!("{:<38} {:>10} {:>10} {:>8}", "case", "cpu ms", "budget ms", "x");
    for r in &rows {
        println!(
            "{:<38} {:>10.3} {:>10} {:>8.2}",
            r.name,
            r.ms,
            r.budget.map(|b| format!("{b}")).unwrap_or_else(|| "-".into()),
            k / scale()
        );
    }
    assert!(fails.is_empty(), "over budget:\n{}", fails.join("\n"));
}

// ---------------------------------------------------------------- calibration

/// Not a budget: what resvg costs per operation, in nanoseconds, to set the
/// weights of `svg_limits` (`cargo test --release -p libjupynvim --test
/// image_perf calibration_svg -- --ignored --nocapture`). One line per kind of work.
#[test]
#[ignore]
fn calibration_svg() {
    use std::fmt::Write;
    const W: u32 = 512;
    let header = format!("<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"{W}\" height=\"{W}\" viewBox=\"0 0 {W} {W}\">");
    let render_ms = |svg: &str| -> f64 {
        let tree = resvg::usvg::Tree::from_data(svg.as_bytes(), &resvg::usvg::Options::default()).expect("parse");
        let mut best = f64::MAX;
        for _ in 0..3 {
            let mut pm = resvg::tiny_skia::Pixmap::new(W, W).unwrap();
            let t = now_ms();
            resvg::render(&tree, resvg::tiny_skia::Transform::identity(), &mut pm.as_mut());
            best = best.min(now_ms() - t);
        }
        best
    };
    let full = "<rect width=\"512\" height=\"512\" fill=\"#00aa00\"/>";
    let base = render_ms(&format!("{header}</svg>"));
    let mpx = (W * W) as f64 / 1e6;
    let report = |name: &str, svg: String, n: f64, per_px: bool| {
        let ms = render_ms(&svg) - base;
        if per_px {
            println!("{name:<44} {:>10.1} ns per op   {:>8.2} ns per pixel per op", ms * 1e6 / n, ms * 1e6 / n / (mpx * 1e6));
        } else {
            println!("{name:<44} {:>10.1} ns per op", ms * 1e6 / n);
        }
    };
    let repeat = |n: usize, s: &str| s.repeat(n);
    // per op overhead (small layers)
    let small = |extra: &str| format!("<rect x=\"10\" y=\"10\" width=\"8\" height=\"8\" fill=\"#00aa00\" {extra}/>");
    let n = 3000usize;
    report("plain small rect", format!("{header}{}</svg>", repeat(n, &small(""))), n as f64, false);
    report("small rect with opacity", format!("{header}{}</svg>", repeat(n, &small("opacity=\"0.5\""))), n as f64, false);
    report(
        "small rect with clip-path",
        format!("{header}<defs><clipPath id=\"c\"><rect width=\"512\" height=\"512\"/></clipPath></defs>{}</svg>", repeat(n, &small("clip-path=\"url(#c)\""))),
        n as f64,
        false,
    );
    report(
        "small rect with mask",
        format!("{header}<defs><mask id=\"m\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"512\" height=\"512\"><rect width=\"512\" height=\"512\" fill=\"#fff\"/></mask></defs>{}</svg>", repeat(n, &small("mask=\"url(#m)\""))),
        n as f64,
        false,
    );
    report(
        "small rect with blur filter",
        format!("{header}<defs><filter id=\"f\" x=\"-1\" y=\"-1\" width=\"3\" height=\"3\"><feGaussianBlur stdDeviation=\"2\"/></filter></defs>{}</svg>", repeat(n, &small("filter=\"url(#f)\""))),
        n as f64,
        false,
    );
    report(
        "small rect filled with a pattern",
        format!("{header}<defs><pattern id=\"p\" width=\"8\" height=\"8\" patternUnits=\"userSpaceOnUse\"><rect width=\"4\" height=\"4\" fill=\"#a00\"/></pattern></defs>{}</svg>", repeat(n, "<rect x=\"10\" y=\"10\" width=\"8\" height=\"8\" fill=\"url(#p)\"/>")),
        n as f64,
        false,
    );
    // per pixel
    let k = 40usize;
    report("full canvas rect, plain", format!("{header}{}</svg>", repeat(k, full)), k as f64, true);
    report("full canvas rect, opacity .5", format!("{header}{}</svg>", repeat(k, "<rect width=\"512\" height=\"512\" fill=\"#00aa00\" opacity=\"0.5\"/>")), k as f64, true);
    report(
        "full canvas rect, linear gradient",
        format!("{header}<defs><linearGradient id=\"g\"><stop offset=\"0\" stop-color=\"#f00\"/><stop offset=\"1\" stop-color=\"#00f\"/></linearGradient></defs>{}</svg>", repeat(k, "<rect width=\"512\" height=\"512\" fill=\"url(#g)\"/>")),
        k as f64,
        true,
    );
    report(
        "full canvas rect, clip-path",
        format!("{header}<defs><clipPath id=\"c\"><rect width=\"512\" height=\"512\"/></clipPath></defs>{}</svg>", repeat(k, "<rect width=\"512\" height=\"512\" fill=\"#00aa00\" clip-path=\"url(#c)\"/>")),
        k as f64,
        true,
    );
    report(
        "full canvas rect, mask",
        format!("{header}<defs><mask id=\"m\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"512\" height=\"512\"><rect width=\"512\" height=\"512\" fill=\"#fff\"/></mask></defs>{}</svg>", repeat(k, "<rect width=\"512\" height=\"512\" fill=\"#00aa00\" mask=\"url(#m)\"/>")),
        k as f64,
        true,
    );
    report(
        "full canvas rect, pattern 64x64 tile",
        format!("{header}<defs><pattern id=\"p\" width=\"64\" height=\"64\" patternUnits=\"userSpaceOnUse\"><rect width=\"32\" height=\"32\" fill=\"#a00\"/></pattern></defs>{}</svg>", repeat(k, "<rect width=\"512\" height=\"512\" fill=\"url(#p)\"/>")),
        k as f64,
        true,
    );
    report(
        "pattern tile 512x512 (one pattern, rect fill)",
        format!("{header}<defs><pattern id=\"p\" width=\"512\" height=\"512\" patternUnits=\"userSpaceOnUse\"><rect width=\"512\" height=\"512\" fill=\"#a00\"/></pattern></defs>{}</svg>", repeat(k, "<rect width=\"512\" height=\"512\" fill=\"url(#p)\"/>")),
        k as f64,
        true,
    );
    let prims: [(&str, &str); 17] = [
        ("feFlood", "<feFlood flood-color=\"#00aa00\"/>"),
        ("feOffset", "<feOffset dx=\"3\" dy=\"3\"/>"),
        ("feGaussianBlur 2", "<feGaussianBlur stdDeviation=\"2\"/>"),
        ("feGaussianBlur 20", "<feGaussianBlur stdDeviation=\"20\"/>"),
        ("feColorMatrix saturate", "<feColorMatrix type=\"saturate\" values=\"0.3\"/>"),
        ("feComponentTransfer table", "<feComponentTransfer><feFuncR type=\"table\" tableValues=\"0 1 0 1\"/></feComponentTransfer>"),
        ("feComposite arithmetic", "<feComposite in2=\"SourceGraphic\" operator=\"arithmetic\" k1=\"0.5\" k2=\"0.5\"/>"),
        ("feBlend multiply", "<feBlend in2=\"SourceGraphic\" mode=\"multiply\"/>"),
        ("feMerge", "<feMerge><feMergeNode in=\"SourceGraphic\"/><feMergeNode in=\"SourceAlpha\"/></feMerge>"),
        ("feTile", "<feOffset dx=\"3\" dy=\"3\" result=\"o\"/><feTile in=\"o\"/>"),
        ("feConvolveMatrix 3x3", "<feConvolveMatrix order=\"3\" kernelMatrix=\"0 1 0 1 -4 1 0 1 0\"/>"),
        ("feConvolveMatrix 9x9", "<feConvolveMatrix order=\"9\" kernelMatrix=\"1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1\"/>"),
        ("feMorphology 1", "<feMorphology operator=\"dilate\" radius=\"1\"/>"),
        ("feMorphology 10", "<feMorphology operator=\"dilate\" radius=\"10\"/>"),
        ("feTurbulence 1 octave", "<feTurbulence baseFrequency=\"0.05\" numOctaves=\"1\"/>"),
        ("feTurbulence 4 octaves", "<feTurbulence baseFrequency=\"0.05\" numOctaves=\"4\"/>"),
        ("feDiffuseLighting", "<feDiffuseLighting surfaceScale=\"2\"><feDistantLight azimuth=\"45\" elevation=\"45\"/></feDiffuseLighting>"),
    ];
    for (name, p) in prims {
        let svg = format!(
            "{header}<defs><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\" color-interpolation-filters=\"sRGB\">{p}</filter></defs><rect width=\"512\" height=\"512\" fill=\"#fff\" filter=\"url(#f)\"/></svg>"
        );
        report(&format!("filter: {name}"), svg, 1.0, true);
    }
    let mut dm = String::new();
    let _ = write!(dm, "{header}<defs><filter id=\"f\" x=\"0\" y=\"0\" width=\"1\" height=\"1\"><feTurbulence baseFrequency=\"0.05\" result=\"t\"/><feDisplacementMap in=\"SourceGraphic\" in2=\"t\" scale=\"20\"/></filter></defs><rect width=\"512\" height=\"512\" fill=\"#fff\" filter=\"url(#f)\"/></svg>");
    report("filter: feTurbulence + feDisplacementMap", dm, 1.0, true);
}

// ------------------------------------------------------- pictures past 64 Mpx

/// A photograph-like picture of `w x h` pixels: smooth colour fields with seeded noise, the rows made one at a
/// time (the picture is never held whole).
fn photo_row(y: u32, w: u32, h: u32, s: &mut u64) -> Vec<u8> {
    let mut row = Vec::with_capacity(w as usize * 3);
    let fy = y as f64 / 701.0;
    for x in 0..w {
        let fx = x as f64 / 977.0;
        let base = [128.0 + 100.0 * (fx.sin() * fy.cos()), 128.0 + 90.0 * (fx + fy).sin(), 128.0 + 100.0 * (fx - fy).cos()];
        let _ = h;
        for b in base {
            *s ^= *s << 13;
            *s ^= *s >> 7;
            *s ^= *s << 17;
            row.push((b + (*s % 25) as f64 - 12.0).clamp(0.0, 255.0) as u8);
        }
    }
    row
}

/// The budgets of D23: a PNG of 100 million pixels is shown within 4 s with the heap of its process under 128
/// MiB beyond the source (the limit is enforced there, by the counting allocator: a job that needed more ends
/// with the memory error), a JPEG of 100 million pixels within 2 s. The wall clock of the whole job on a worker
/// (the fork, the decode, the draw of the canvas): the median of three runs, measured again in more rounds when
/// over its limit (`wall_ms`), with the limit of this machine's calibration.
#[test]
fn large_pictures_decode_within_their_budgets() {
    use std::io::Write;
    let k = calibration_factor() * scale();
    // a PNG of 11520 x 8700 (100.2 million pixels) from the png crate's stream writer, noise and all
    let (w, h) = (11520u32, 8700u32);
    let mut s = 0x9e37_79b9_7f4a_7c15u64;
    let mut png_bytes = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut png_bytes, w, h);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_compression(png::Compression::Fast);
        let mut wr = enc.write_header().unwrap();
        let mut sw = wr.stream_writer().unwrap();
        for y in 0..h {
            sw.write_all(&photo_row(y, w, h, &mut s)).unwrap();
        }
        sw.finish().unwrap();
    }
    // a JPEG of 11648 x 8736 (101.8 million pixels) from the image crate's encoder
    let (jw, jh) = (11648u32, 8736u32);
    let mut rgb = Vec::with_capacity(jw as usize * jh as usize * 3);
    for y in 0..jh {
        rgb.extend_from_slice(&photo_row(y, jw, jh, &mut s));
    }
    let mut jpg_bytes = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpg_bytes, 85).encode(&rgb, jw, jh, image::ExtendedColorType::Rgb8).unwrap();
    drop(rgb);
    println!("large png: {} bytes {w}x{h}; large jpeg: {} bytes {jw}x{jh}; k {k:.2}", png_bytes.len(), jpg_bytes.len());
    let mut fails = Vec::new();
    for (name, src, limit_ms) in [("PNG", &png_bytes, 4000.0), ("JPEG", &jpg_bytes, 2000.0)] {
        // 1000 x 750 cells of one pixel: the picture shown at 1000 x 750
        let req = prep_req(src, 0, 0, 1000, 750, (1, 1), (1000, 750), 1);
        let ms = wall_ms(3, Some(limit_ms * k), &mut || {
            let o = call(PREPARE, black_box(&req), true);
            unlink_all(&o);
        });
        println!("PREPARE 100 Mpx {name}: {ms:.0} ms (limit {limit_ms} ms x{k:.2})");
        if ms > limit_ms * k {
            fails.push(format!("{name}: {ms:.0} ms over {limit_ms} ms x{k:.2}"));
        }
    }
    assert!(fails.is_empty(), "{fails:?}");
}
