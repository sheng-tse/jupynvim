//! The web engine's timing budgets (the plan's section 5): B5, B6 (also at
//! the fractional scales 1.25 and 1.2), B7, B10, B12, B27 and B35 for every engine
//! `JNV_WEB_ENGINES` names (and B15, the Linux WebKit engines' probe child,
//! from B5's helper logs, and B36, the measure of a tall table where the
//! engine zooms the page), and B11 and B10's calls on the test engine,
//! through the library's exported functions as in the engine suite.
//! Sequential, best of three runs per budget (B10's calls and B11 over
//! repeated samples), every measured value printed. Each budget is read by
//! the load (`support::LoadGauge`: the load factor read before its series,
//! between its runs and after it), and B6 on the real engines also by the
//! frame interval of a live view in the same engine around each run; B7,
//! B35, B27 and B11, which wait on the engine's frames and the helper's
//! timers, by the larger of the load factor, the timer factor of their own
//! series (`support::TimerGauge`: a process clamped below the default QoS
//! waits twice as long and more, which the load average does not show) and
//! on a real engine the frame factor of a still view around it; each line
//! prints the value, the budget, the factors and the limit. On a GitHub
//! runner (`GITHUB_ACTIONS=true`) a value over its limit but within 3 times
//! it prints a REPORT line and passes; beyond that, and anywhere else over
//! its limit, it fails (`tests/lib/suite/machine_factor.rs` report). A debug
//! build only says that the budgets are checked in release builds (the
//! suite always runs release) and exits 0.
//!
//! Exit status: 0 when every budget holds, 1 otherwise.

mod support;

use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use jupynvim::runtime::abi::*;
use serde_json::{json, Value};
use support::client::*;
use support::fixtures::{self, Eng};
use support::LoadGauge;

const T: u64 = 20_000;

struct Budgets {
    b5_ms: f64,
    b6_p50: f64,
    b6_p95: f64,
    b7_p50: Option<f64>,
    b35_p50: Option<f64>,
    b10_close_ms: f64,
    b10_gone_ms: f64,
    b12_ms: f64,
}

fn budgets(e: &Eng) -> Budgets {
    match e.name {
        "wkwebview" | "webkitgtk" | "wpe" => Budgets {
            b5_ms: 1500.0,
            b6_p50: 60.0,
            b6_p95: 120.0,
            b7_p50: Some(50.0),
            // What each engine's own capture costs on the slow page, and
            // about half again (the `b35` doc).
            b35_p50: Some(match e.name {
                "webkitgtk" => 500.0,
                "wkwebview" => 200.0,
                _ => 100.0,
            }),
            b10_close_ms: 5.0,
            b10_gone_ms: 2000.0,
            b12_ms: 10.0,
        },
        "chrome" => Budgets {
            b5_ms: 3500.0,
            b6_p50: 150.0,
            b6_p95: 300.0,
            b7_p50: Some(120.0),
            b35_p50: Some(150.0),
            b10_close_ms: 5.0,
            b10_gone_ms: 5000.0,
            b12_ms: 10.0,
        },
        // The test engine: B7 has no budget for it (it cannot repaint on a
        // post); B10's process budget is the system WebKit's.
        _ => Budgets {
            b5_ms: 150.0,
            b6_p50: 5.0,
            b6_p95: 10.0,
            b7_p50: None,
            b35_p50: None,
            b10_close_ms: 5.0,
            b10_gone_ms: 2000.0,
            b12_ms: 10.0,
        },
    }
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

fn pct(v: &[f64], p: f64) -> f64 {
    let mut s = v.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let i = ((p / 100.0) * (s.len() as f64 - 1.0)).round() as usize;
    s[i.min(s.len() - 1)]
}

fn best(v: &[f64]) -> f64 {
    v.iter().cloned().fold(f64::INFINITY, f64::min)
}

/// A document of about 1 KiB (`n` makes each one different).
fn doc_1k(n: usize) -> Vec<u8> {
    let mut s = format!(
        "<!doctype html>\n<!--jnv-fake {{\"w\":400,\"h\":160,\"color\":\"#1a1b26\"}}-->\n<html><head><meta charset=\"utf-8\"><title>doc {n}</title>\
         <style>body{{margin:0;font:14px Helvetica,Arial,sans-serif;color:#c0caf5;background:#1a1b26}}p{{margin:2px 8px}}</style></head><body>"
    );
    let mut k = 0;
    while s.len() < 980 {
        s.push_str(&format!("<p>Document {n}, line {k}: some text</p>"));
        k += 1;
    }
    s.push_str("</body></html>");
    s.into_bytes()
}

fn render(l: &mut Lib, doc: &[u8], head: &Value) -> (Duration, Rec) {
    let t = Instant::now();
    let j = l.send(WEB_RENDER, 0, 0, &head.to_string(), doc);
    let r = l.wait_job(j, T);
    assert_eq!(r.status, OK, "render: {}", r.text);
    (r.at.saturating_duration_since(t), r)
}

struct Report {
    failed: Vec<String>,
}

impl Report {
    /// `value` against `budget` times the load factor of `g` (sampled once
    /// more first, after the series).
    fn check(&mut self, engine: &str, id: &str, what: &str, value: f64, budget: f64, g: &mut LoadGauge) {
        g.sample();
        let (f, lim) = (g.factor(), support::limit(budget, g));
        self.judge(engine, id, what, value, lim, format!("budget {budget} ms, load factor {f:.2}, limit {lim:.2} ms"));
    }

    /// [`Report::check`] for a budget that also scales by the frame
    /// interval measured in the engine around the series: the limit is the
    /// budget times the larger of the load factor and the frame factor.
    fn check_frames(&mut self, engine: &str, id: &str, what: &str, value: f64, budget: f64, g: &mut LoadGauge, interval: f64) {
        g.sample();
        let (f, ff) = (g.factor(), support::frame_factor(interval));
        let lim = budget * f.max(ff);
        self.judge(
            engine,
            id,
            what,
            value,
            lim,
            format!("budget {budget} ms, load factor {f:.2}, frame interval {interval:.2} ms, frame factor {ff:.2}, limit {lim:.2} ms"),
        );
    }

    /// [`Report::check`] for a series paced by this machine's timers, and
    /// on a real engine by its frames: the limit is the budget times the
    /// largest of the load factor, the series' timer factor (`timers`, from
    /// [`support::TimerGauge::stop`]) and the frame factor of the still
    /// view around it (`interval`).
    #[allow(clippy::too_many_arguments)]
    fn check_paced(&mut self, engine: &str, id: &str, what: &str, value: f64, budget: f64, g: &mut LoadGauge, timers: &(f64, String), interval: Option<f64>) {
        g.sample();
        let (f, (tf, ts)) = (g.factor(), timers);
        let ff = interval.map(support::frame_factor).unwrap_or(1.0);
        let lim = budget * f.max(*tf).max(ff);
        let frames = interval.map(|i| format!(", frame interval {i:.2} ms, frame factor {ff:.2}")).unwrap_or_default();
        self.judge(engine, id, what, value, lim, format!("budget {budget} ms, load factor {f:.2}, {ts}{frames}, limit {lim:.2} ms"));
    }

    /// `value` against `lim`. On a GitHub runner a value over the limit
    /// but within 3 times it prints a REPORT line and passes (the runner
    /// rule, `tests/lib/suite/machine_factor.rs` report); anywhere else, or
    /// beyond, it fails.
    fn judge(&mut self, engine: &str, id: &str, what: &str, value: f64, lim: f64, says: String) {
        let within = value <= lim;
        let reported = !within && support::machine_factor::report(&format!("{engine} {id} {what}"), value, lim, " ms", 0.0);
        let verdict = if within {
            "ok"
        } else if reported {
            "ok, over the limit on a GitHub runner, within 3 times it (the REPORT line above)"
        } else {
            "OVER"
        };
        println!("{engine} {id} {what}: {value:.2} ms ({says}) {verdict}");
        if !within && !reported {
            self.failed.push(format!("{engine} {id} {what}: {value:.2} ms above the limit ({says})"));
        }
    }
}

/// A live view on `still.html` (a page that never changes) at `scale` in
/// the helper `l` runs, whose frame interval stands for the engine's own
/// pace around a series (none for the test engine, whose page runs no
/// script). Closed by [`Still::close`].
struct Still {
    view: u64,
    intervals: Vec<f64>,
}

impl Still {
    fn open(l: &mut Lib, e: &Eng, view: u64, scale: f64) -> Option<Still> {
        if !e.real {
            return None;
        }
        let doc = fixtures::fixture("still.html");
        l.ok(l.send(WEB_VIEW_OPEN, view, 0, &json!({ "width": 64, "height": 32, "scale": scale }).to_string(), &doc), T);
        Some(Still { view, intervals: Vec::new() })
    }

    /// Reads the frame interval now.
    fn read(&mut self, l: &mut Lib) {
        let i = support::frame_interval(l, self.view);
        self.intervals.push(i);
    }

    /// The mean of the intervals read before and after `run`.
    fn around(&self, run: usize) -> f64 {
        (self.intervals[run] + self.intervals[run + 1]) / 2.0
    }

    /// The mean of every interval read.
    fn mean(&self) -> f64 {
        self.intervals.iter().sum::<f64>() / self.intervals.len().max(1) as f64
    }

    fn close(self, l: &mut Lib) {
        l.ok(l.send(WEB_VIEW_CLOSE, self.view, 0, "{}", b""), T);
    }
}

/// B15: the Linux WebKit engines' probe child, spawn to verdict.
const B15_MS: f64 = 1000.0;

/// The probe child's time in a helper log: the `probe <kind>: ok (...),
/// sandbox ..., in <ms> ms` line.
fn probe_ms(log: &str, kind: &str) -> Option<f64> {
    let line = log.lines().find(|l| l.contains(&format!("probe {kind}: ok (")))?;
    let tail = line.rsplit_once(", in ")?.1;
    tail.strip_suffix(" ms")?.parse().ok()
}

/// B5: the first render, the helper's start included (1 KiB, width 400,
/// scale 2); for the Linux WebKit engines B15 from the same starts.
fn b5(e: &Eng, rep: &mut Report) {
    let mut v = Vec::new();
    let mut probes = Vec::new();
    let kind = match e.name {
        "webkitgtk" => Some("gtk"),
        "wpe" => Some("wpe"),
        _ => None,
    };
    let mut g = LoadGauge::start();
    for run in 0..3 {
        if run > 0 {
            g.sample();
        }
        let mut l = Lib::open(e.pref, "");
        let (d, r) = render(&mut l, &doc_1k(run), &json!({ "width": 400, "scale": 2 }));
        assert_eq!(r.json()["engine"], e.name);
        println!("{} B5 run {run}: {:.1} ms", e.name, ms(d));
        v.push(ms(d));
        if let Some(k) = kind {
            let log = l.log_text();
            let p = probe_ms(&log, k).unwrap_or_else(|| panic!("{} B15: no probe line in the helper log:\n{}", e.name, l.log_tail()));
            println!("{} B15 run {run}: probe child {p:.1} ms", e.name);
            probes.push(p);
        }
    }
    rep.check(e.name, "B5", "first render with the helper start, best of 3", best(&v), budgets(e).b5_ms, &mut g);
    if !probes.is_empty() {
        rep.check(e.name, "B15", "the probe child, spawn to verdict, best of 3", best(&probes), B15_MS, &mut g);
    }
}

/// The run of a best of three that holds best against its own limit (the
/// load factor or that run's frame factor, the larger): its value and its
/// frame interval (none on the test engine).
fn best_run(values: &[f64], still: &Option<Still>, g: &LoadGauge) -> (f64, Option<f64>) {
    let scale = |run: usize| match still {
        Some(st) => g.factor().max(support::frame_factor(st.around(run))),
        None => g.factor(),
    };
    let run = (0..values.len()).min_by(|&a, &b| (values[a] / scale(a)).total_cmp(&(values[b] / scale(b)))).expect("three runs");
    (values[run], still.as_ref().map(|st| st.around(run)))
}

/// Checks a best of three run by [`best_run`].
#[allow(clippy::too_many_arguments)]
fn check_best(rep: &mut Report, e: &Eng, what: &str, values: &[f64], budget: f64, still: &Option<Still>, g: &mut LoadGauge) {
    g.sample();
    match best_run(values, still, g) {
        (v, Some(interval)) => rep.check_frames(e.name, "B6", what, v, budget, g, interval),
        (v, None) => rep.check(e.name, "B6", what, v, budget, g),
    }
}

/// B6: warm static renders (1 KiB, width 800, scale 2), p50 and p95. On a
/// real engine a live `still.html` view at 2 in the same helper reads the
/// engine's frame interval before and after each run.
fn b6(e: &Eng, rep: &mut Report) {
    let mut l = Lib::open(e.pref, "");
    let head = json!({ "width": 800, "scale": 2 });
    for i in 0..5 {
        render(&mut l, &doc_1k(1000 + i), &head);
    }
    let mut still = Still::open(&mut l, e, 60, 2.0);
    let mut g = LoadGauge::start();
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    let (mut p50s, mut p95s) = (Vec::new(), Vec::new());
    for run in 0..3 {
        let mut phases = Vec::new();
        let v: Vec<f64> = (0..40)
            .map(|i| {
                let (d, r) = render(&mut l, &doc_1k(run * 100 + i), &head);
                phases.push(r.json()["ms"].clone());
                ms(d)
            })
            .collect();
        let (a, b) = (pct(&v, 50.0), pct(&v, 95.0));
        g.sample();
        let around = still.as_mut().map(|st| {
            st.read(&mut l);
            format!(", frame interval {:.2} ms around it", st.around(run))
        });
        println!("{} B6 run {run}: p50 {a:.2} ms, p95 {b:.2} ms, max {:.2} ms{}", e.name, pct(&v, 100.0), around.unwrap_or_default());
        let phase = |k: &str| pct(&phases.iter().filter_map(|m| m[k].as_f64()).collect::<Vec<_>>(), 50.0);
        println!(
            "{} B6 run {run} helper phases p50: load {:.2}, settle {:.2}, snap {:.2}, total {:.2} ms",
            e.name,
            phase("load"),
            phase("settle"),
            phase("snap"),
            phase("total")
        );
        p50s.push(a);
        p95s.push(b);
    }
    let bu = budgets(e);
    check_best(rep, e, "warm render p50, best of 3", &p50s, bu.b6_p50, &still, &mut g);
    check_best(rep, e, "warm render p95, best of 3", &p95s, bu.b6_p95, &still, &mut g);
    if let Some(st) = still {
        st.close(&mut l);
    }
}

/// B6 at fractional scales (`b6f`): B6's method and limits (5 warm-ups,
/// then the best of 3 runs of 20 renders, p50 and p95) with a document
/// whose content is a block `h` CSS pixels high, at width 93 with content
/// 93 high at scale 1.25, then width 90 with content 95 high at 1.2, each
/// in a helper of its own (whose first request's scale is its Chrome's).
/// A size the page lays out otherwise than the host expects (Chrome's
/// viewport at a fractional scale, decision 41) costs each render the
/// second the page waits for it.
fn b6f(e: &Eng, rep: &mut Report) {
    let bu = budgets(e);
    for (s, w, h) in [(1.25f64, 93u32, 93u32), (1.2, 90, 95)] {
        let mut l = Lib::open(e.pref, "");
        let head = json!({ "width": w, "scale": s });
        let doc = |n: usize| {
            format!(
                "<!doctype html>\n<!--jnv-fake {{\"w\":{w},\"h\":{h},\"color\":\"#1a1b26\"}}-->\n<html><head><meta charset=\"utf-8\"><title>doc {n}</title>\
                 <style>html,body{{margin:0;padding:0;background:#1a1b26}}</style></head><body><div style=\"height:{h}px\"></div></body></html>"
            )
            .into_bytes()
        };
        for i in 0..5 {
            render(&mut l, &doc(1000 + i), &head);
        }
        let mut still = Still::open(&mut l, e, 61, s);
        let mut g = LoadGauge::start();
        if let Some(st) = still.as_mut() {
            st.read(&mut l);
        }
        let (mut p50s, mut p95s) = (Vec::new(), Vec::new());
        for run in 0..3 {
            let v: Vec<f64> = (0..20)
                .map(|i| {
                    let (d, r) = render(&mut l, &doc(run * 100 + i), &head);
                    let (fw, fh) = (r.json()["width"].as_u64(), r.json()["height"].as_u64());
                    let want = ((w as f64 * s).round() as u64, (h as f64 * s).round() as u64);
                    assert_eq!((fw, fh), (Some(want.0), Some(want.1)), "{} B6 at {s}: the frame of a {w} x {h} document", e.name);
                    ms(d)
                })
                .collect();
            let (a, b) = (pct(&v, 50.0), pct(&v, 95.0));
            g.sample();
            let around = still.as_mut().map(|st| {
                st.read(&mut l);
                format!(", frame interval {:.2} ms around it", st.around(run))
            });
            println!(
                "{} B6 at {s} (width {w}, content {h} high) run {run}: p50 {a:.2} ms, p95 {b:.2} ms, max {:.2} ms{}",
                e.name,
                pct(&v, 100.0),
                around.unwrap_or_default()
            );
            p50s.push(a);
            p95s.push(b);
        }
        let what = format!("warm render at {s} (width {w}, content {h} high)");
        check_best(rep, e, &format!("{what} p50, best of 3"), &p50s, bu.b6_p50, &still, &mut g);
        check_best(rep, e, &format!("{what} p95, best of 3"), &p95s, bu.b6_p95, &still, &mut g);
        if let Some(st) = still {
            st.close(&mut l);
        }
    }
}

/// B27: the time E34 no longer judges. A new live view on `solid.html` at
/// scale 1.25 (`clip: "viewport"`, widths 90 to 100, the first open left
/// out: it starts the Chrome of its scale), request to reply, p50 and, on
/// Chrome, a view rescaled at one CSS size to 2, 1.5 and 1.25, three times
/// over, p50: a page whose viewport is not the one the host expects spends
/// a second's frames in each.
fn b27(e: &Eng, rep: &mut Report) {
    let doc = fixtures::fixture("solid.html");
    let mut l = Lib::open(e.pref, "");
    let mut still = Still::open(&mut l, e, 2790, 1.25);
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    let mut g = LoadGauge::start();
    let timers = support::TimerGauge::start(50);
    let open = |l: &mut Lib, view: u64, w: u32| {
        let t = Instant::now();
        let j = l.send(WEB_VIEW_OPEN, view, 0, &json!({ "width": w, "height": 40, "scale": 1.25, "clip": "viewport" }).to_string(), &doc);
        let r = l.wait_job(j, T);
        assert_eq!(r.status, OK, "{} B27: {}", e.name, r.text);
        ms(t.elapsed())
    };
    let v: Vec<f64> = (0..=10u32)
        .map(|i| {
            let view = 2700 + i as u64;
            let took = open(&mut l, view, 90 + i);
            l.ok(l.send(WEB_VIEW_CLOSE, view, 0, "{}", b""), T);
            took
        })
        .skip(1)
        .collect();
    let tf = timers.stop();
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    println!("{} B27 opens: p50 {:.2} ms, max {:.2} ms", e.name, pct(&v, 50.0), pct(&v, 100.0));
    rep.check_paced(e.name, "B27", "open of a new live view at 1.25 p50", pct(&v, 50.0), 1000.0, &mut g, &tf, still.as_ref().map(Still::mean));
    if let Some(st) = still {
        st.close(&mut l);
    }
    if e.name == "chrome" {
        let mut g = LoadGauge::start();
        let view = 2799;
        open(&mut l, view, 93);
        let v: Vec<f64> = [2.0f64, 1.5, 1.25, 2.0, 1.5, 1.25, 2.0, 1.5, 1.25]
            .iter()
            .map(|s| {
                let t = Instant::now();
                let j = l.send(WEB_VIEW_RESIZE, view, 0, &json!({ "width": 93, "height": 40, "scale": s }).to_string(), b"");
                let r = l.wait_job(j, T);
                assert_eq!(r.status, OK, "chrome B27: {}", r.text);
                ms(t.elapsed())
            })
            .collect();
        println!("chrome B27 rescales: p50 {:.2} ms, max {:.2} ms", pct(&v, 50.0), pct(&v, 100.0));
        rep.check(e.name, "B27", "rescale of a live view p50", pct(&v, 50.0), 1000.0, &mut g);
        l.ok(l.send(WEB_VIEW_CLOSE, view, 0, "{}", b""), T);
    }
}

/// B11: a helper killed with a render in flight, from the kill to the resent
/// render's reply, less the page's own load. What it measures is the
/// library's and the helper's own (a restart and a resend), so the test
/// engine measures it. Every stage of a restart can stall for tens of ms on
/// a busy machine, each time a different one, so one kill says little: the
/// budget is read over 20, its p50 and its p95.
fn b11(e: &Eng, rep: &mut Report) {
    if e.name != "fake" {
        return;
    }
    const KILLS: u64 = 20;
    const LOAD_MS: u64 = 50;
    let bu = budgets(e);
    let budget = bu.b5_ms + bu.b6_p95;
    let mut l = Lib::open(e.pref, "crash_limit=1000\n");
    l.ok(l.render("{}", 50, false), T);
    let mut v = Vec::new();
    let mut g = LoadGauge::start();
    let timers = support::TimerGauge::start(50);
    for i in 0..KILLS {
        g.sample();
        let pid = l.pid();
        let j = l.render(&format!(r##"{{"load_ms":{LOAD_MS},"w":20,"h":2,"color":"#00ff00"}}"##), 50, false);
        // The kill lands while the render loads (its load is LOAD_MS at
        // least): a fixed sleep before it overslept the load on a machine
        // whose timers come late, so the render was done, the next look at
        // the helper's pid read the one just killed, and a kill was lost.
        l.wait_log(&format!("job {j}: Loading"), T);
        let t = Instant::now();
        // SAFETY: the helper this library started; SIGKILL makes no report.
        unsafe { libc::kill(pid, libc::SIGKILL) };
        let r = l.wait_job(j, T);
        assert_eq!(r.status, OK, "B11 kill {i}: {}", r.text);
        assert!(r.at >= t, "B11 kill {i}: the render answered before the kill: {}", r.text);
        v.push(ms(r.at.saturating_duration_since(t)) - LOAD_MS as f64);
    }
    let tf = timers.stop();
    let s = l.state();
    assert_eq!(s["crashes"], KILLS, "{s}");
    assert_eq!(s["starts"], KILLS + 1, "{s}");
    println!("{} B11 kills: p50 {:.2} ms, p95 {:.2} ms, max {:.2} ms", e.name, pct(&v, 50.0), pct(&v, 95.0), pct(&v, 100.0));
    rep.check_paced(e.name, "B11", "kill to the resent render's reply, above its load, p50", pct(&v, 50.0), budget, &mut g, &tf, None);
    rep.check_paced(e.name, "B11", "kill to the resent render's reply, above its load, p95", pct(&v, 95.0), budget, &mut g, &tf, None);
}

/// B7: a live page change to its EV_FRAME in the library, 1600 x 800
/// device px, p50.
fn b7(e: &Eng, rep: &mut Report) {
    let Some(budget) = budgets(e).b7_p50 else {
        println!("{} B7: no budget for this engine (its page cannot change on a post); not measured", e.name);
        return;
    };
    let page = b"<!doctype html><html><head><meta charset=\"utf-8\"><style>html,body{margin:0}#b{width:800px;height:400px;background:#000000}</style></head>\
<body><div id=\"b\"></div><script>jupynvim.onmessage = function (v) { document.getElementById('b').style.background = v.c; };</script></body></html>";
    let mut l = Lib::open(e.pref, "");
    let view = 7;
    let o = l.ok(l.send(WEB_VIEW_OPEN, view, 0, &json!({ "width": 800, "scale": 2 }).to_string(), page), T);
    assert_eq!((o["width"].as_u64(), o["height"].as_u64()), (Some(1600), Some(800)), "{o}");
    let mut still = Still::open(&mut l, e, 70, 2.0);
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    let mut p50s = Vec::new();
    let mut g = LoadGauge::start();
    let timers = support::TimerGauge::start(50);
    for run in 0..3 {
        g.sample();
        let mut v = Vec::new();
        for i in 0..15 {
            std::thread::sleep(Duration::from_millis(80));
            let c = format!("#{:02x}{:02x}{:02x}", (run * 15 + i) * 5 % 256, 40 + i * 7, 200 - i * 3);
            let t = Instant::now();
            l.ok(l.send(WEB_VIEW_POST, view, 0, "{}", json!({ "c": c }).to_string().as_bytes()), T);
            let ev = l.wait_event(5000, |x| x["event"] == "frame" && x["view"] == view);
            v.push(ms(ev.at.saturating_duration_since(t)));
        }
        let a = pct(&v, 50.0);
        println!("{} B7 run {run}: p50 {a:.2} ms, max {:.2} ms", e.name, pct(&v, 100.0));
        p50s.push(a);
    }
    let tf = timers.stop();
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    l.ok(l.send(WEB_VIEW_CLOSE, view, 0, "{}", b""), T);
    rep.check_paced(e.name, "B7", "live change to frame p50, best of 3", best(&p50s), budget, &mut g, &tf, still.as_ref().map(Still::mean));
    if let Some(st) = still {
        st.close(&mut l);
    }
}

/// B35: a capture of a clip of a live view right after a change. A live
/// 1600 x 400 view of `steps.html` (slow to raster) at scale 2; 40 times an
/// eval changes `#b` and is answered, then a capture of `#b`'s rect is
/// timed from its send to its reply: the p50. The time is the engine's own
/// capture, after at most one live frame in flight (the change made the
/// view take its frame), so each engine has its budget: what that costs on
/// this page, measured on an idle machine, and about half again.
/// - webkitgtk, 500 ms: one WebKit snapshot, which repaints the visible
///   region in software whatever the clip (WebKitGTK 2.54: about 285 ms,
///   350 ms on GDK's Wayland backend);
/// - wkwebview, 200 ms: the live frame's snapshot of the viewport in
///   flight (about 130 ms), then the clip, which WebKit paints alone
///   (about 13 ms);
/// - wpe, 100 ms: the frame the engine exports after the capture's
///   sentinel (about 45 ms);
/// - chrome, 150 ms: one clipped screenshot (about 95 ms).
/// The budgets are there to fail a capture that repaints the view beyond
/// that: two more snapshots of the view for each capture are over every
/// engine's budget. The test engine has no page to change: not measured.
fn b35(e: &Eng, rep: &mut Report) {
    let Some(budget) = budgets(e).b35_p50 else {
        println!("{} B35: no budget for this engine (its page cannot change); not measured", e.name);
        return;
    };
    let mut l = Lib::open(e.pref, "");
    let view = 35;
    let doc = fixtures::fixture("steps.html");
    let o = l.ok(l.send(WEB_VIEW_OPEN, view, 0, &json!({ "width": 1600, "height": 400, "scale": 2, "clip": "viewport" }).to_string(), &doc), T);
    assert_eq!((o["width"].as_u64(), o["height"].as_u64()), (Some(3200), Some(800)), "{o}");
    // The engine's own pace beside it: a still page's frame interval (this
    // page is slow to raster on purpose, so its own frames are not one).
    let mut still = Still::open(&mut l, e, 36, 2.0);
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    let mut g = LoadGauge::start();
    let timers = support::TimerGauge::start(50);
    let mut v = Vec::new();
    for k in 1..=40u32 {
        let change = format!("document.getElementById('b').style.background = 'rgb({k}, 100, 200)', {k}");
        l.ok(l.send(WEB_VIEW_EVAL, view, 0, "{}", change.as_bytes()), T);
        let t = Instant::now();
        let j = l.send(WEB_VIEW_CAPTURE, view, 0, &json!({ "clip": [0, 0, 200, 120] }).to_string(), b"");
        let r = l.wait_job(j, T);
        assert_eq!(r.status, OK, "capture {k}: {}", r.text);
        let c = r.json();
        assert_eq!((c["width"].as_u64(), c["height"].as_u64()), (Some(400), Some(240)), "{c}");
        v.push(ms(r.at.saturating_duration_since(t)));
    }
    let tf = timers.stop();
    if let Some(st) = still.as_mut() {
        st.read(&mut l);
    }
    let a = pct(&v, 50.0);
    println!("{} B35: p50 {a:.2} ms, p95 {:.2} ms, max {:.2} ms", e.name, pct(&v, 95.0), pct(&v, 100.0));
    l.ok(l.send(WEB_VIEW_CLOSE, view, 0, "{}", b""), T);
    rep.check_paced(e.name, "B35", "capture of a clip after a change, p50 of 40", a, budget, &mut g, &tf, still.as_ref().map(Still::mean));
    if let Some(st) = still {
        st.close(&mut l);
    }
}

/// B36: what a tall document's measure costs where the engine zooms the
/// page (WebKitGTK at a fractional scale). There the root's scroll size can
/// read a CSS pixel above the content, so when it is above the root's own
/// box the page looks at every element's box once: on a table of 1000 rows
/// by 10 cells (11002 elements) at 1.5, the p50 over 20 renders of the time
/// the helper logs for it (`measured under page zoom in <ms> ms`, at debug;
/// a measure under a millisecond logs none and counts as 0), within 8 ms.
/// The other engines scale by the device, not by a page zoom: not measured.
fn b36(e: &Eng, rep: &mut Report) {
    if e.name != "webkitgtk" {
        println!("{} B36: no page zoom at 1.5; not measured", e.name);
        return;
    }
    let mut rows = String::new();
    for r in 0..1000 {
        rows.push_str("<tr>");
        for c in 0..10 {
            rows.push_str(&format!("<td>{}</td>", r * 10 + c));
        }
        rows.push_str("</tr>");
    }
    let doc = format!(
        "<!doctype html>\n<html><head><meta charset=\"utf-8\"><style>html,body{{margin:0}}td{{padding:2px 6px;font:13px sans-serif}}</style></head>\
         <body><table>{rows}</table></body></html>"
    );
    let mut l = Lib::open(e.pref, "");
    let head = json!({ "width": 400, "scale": 1.5, "timeout_ms": 20000 });
    render(&mut l, doc.as_bytes(), &head);
    let mut g = LoadGauge::start();
    let mark = l.log_text().lines().count();
    for _ in 0..20 {
        g.sample();
        render(&mut l, doc.as_bytes(), &head);
    }
    let mut v: Vec<f64> = l
        .log_text()
        .lines()
        .skip(mark)
        .filter_map(|x| x.split_once("measured under page zoom in ")?.1.strip_suffix(" ms")?.trim().parse().ok())
        .collect();
    assert!(!v.is_empty() && v.len() <= 20, "{} B36: {} lines of a measure under page zoom for 20 renders of the table at 1.5", e.name, v.len());
    println!("{} B36: {} of 20 measures logged: {v:?}", e.name, v.len());
    v.resize(20, 0.0);
    rep.check(e.name, "B36", "the measure of a 1000 by 10 table at 1.5, p50 of 20", pct(&v, 50.0), 8.0, &mut g);
}

/// B10: `jnv_close` with a helper (a pooled and a live view) running, and
/// the time until the helper and every engine process DEBUG listed are
/// gone.
fn b10(e: &Eng, rep: &mut Report) {
    let (mut closes, mut gones) = (Vec::new(), Vec::new());
    let mut g = LoadGauge::start();
    for run in 0..3 {
        g.sample();
        let mut l = Lib::open(e.pref, "");
        render(&mut l, &doc_1k(run), &json!({ "width": 400 }));
        let page = br#"<!--jnv-fake {"w":100,"h":20}--><div style="width:100px;height:20px;background:#9ece6a"></div>"#;
        l.ok(l.send(WEB_VIEW_OPEN, 9, 0, &json!({ "width": 100 }).to_string(), page), T);
        let pid = l.pid();
        let dbg = l.ok(l.send(WEB_DEBUG, 0, 0, "{}", b""), T);
        let mut pids: Vec<i32> = dbg["pids"].as_array().unwrap().iter().filter_map(|p| p.as_i64()).map(|p| p as i32).collect();
        pids.push(pid);
        let t = Instant::now();
        let c = l.close();
        for &p in &pids {
            assert!(wait_gone(p, 10_000), "{} B10: process {p} still runs 10 s after close", e.name);
        }
        let g = t.elapsed();
        println!("{} B10 run {run}: jnv_close {:.3} ms, {} processes gone in {:.1} ms", e.name, ms(c), pids.len(), ms(g));
        closes.push(ms(c));
        gones.push(ms(g));
    }
    let bu = budgets(e);
    rep.check(e.name, "B10", "jnv_close, best of 3", best(&closes), bu.b10_close_ms, &mut g);
    rep.check(e.name, "B10", "processes gone after close, best of 3", best(&gones), bu.b10_gone_ms, &mut g);
}

/// B10's calls: `jnv_close` and `jnv_web_stop` with a helper running and a
/// render in flight. Neither waits for anything, so what they cost is the
/// library's alone and the test engine measures it. Each makes syscalls that
/// wake other threads, and on a busy machine one of those can stall for a
/// scheduling quantum or more, in a different stage each time and never at
/// a lock, so one call says little: the budget is read over 20, its p50 and
/// its p95.
fn b10_calls(e: &Eng, rep: &mut Report) {
    if e.name != "fake" {
        return;
    }
    const CALLS: usize = 20;
    let budget = budgets(e).b10_close_ms;
    let (mut closes, mut stops) = (Vec::new(), Vec::new());
    let mut g = LoadGauge::start();
    for i in 0..CALLS {
        g.sample();
        {
            let mut l = Lib::open(e.pref, "");
            l.ok(l.render("{}", 50, false), T);
            let pid = l.pid();
            l.pump(20);
            let _j = l.render(r##"{"load_ms":300}"##, 50, false);
            closes.push(ms(l.close()));
            assert!(wait_gone(pid, 10_000), "B10 close {i}: helper {pid} still runs 10 s after it");
        }
        let mut l = Lib::open(e.pref, "");
        l.ok(l.send(WEB_VIEW_OPEN, 9, 0, &head(20, 1.0), &doc("{}")), T);
        let pid = l.pid();
        let _j = l.render(r##"{"load_ms":300}"##, 50, false);
        std::thread::sleep(Duration::from_millis(10));
        let t = Instant::now();
        assert_eq!(l.stop(), OK, "B10 stop {i}");
        stops.push(ms(t.elapsed()));
        assert!(wait_gone(pid, 10_000), "B10 stop {i}: helper {pid} still runs 10 s after it");
    }
    println!("{} B10 calls: jnv_close p50 {:.3} ms, p95 {:.3} ms, max {:.3} ms; jnv_web_stop p50 {:.3} ms, p95 {:.3} ms, max {:.3} ms", e.name,
        pct(&closes, 50.0), pct(&closes, 95.0), pct(&closes, 100.0), pct(&stops, 50.0), pct(&stops, 95.0), pct(&stops, 100.0));
    rep.check(e.name, "B10", "jnv_close with a render in flight, p50", pct(&closes, 50.0), budget, &mut g);
    rep.check(e.name, "B10", "jnv_close with a render in flight, p95", pct(&closes, 95.0), budget, &mut g);
    rep.check(e.name, "B10", "jnv_web_stop with a render in flight, p50", pct(&stops, 50.0), budget, &mut g);
    rep.check(e.name, "B10", "jnv_web_stop with a render in flight, p95", pct(&stops, 95.0), budget, &mut g);
}

/// The time of the helper's last `snapshot ... ok=true` log line, in
/// milliseconds since the epoch.
fn last_snapshot_ms(log: &str) -> Option<f64> {
    let line = log.lines().rev().find(|l| l.contains(": snapshot ") && l.ends_with("ok=true"))?;
    let stamp = line.strip_prefix("[jupynvim-web ")?.split_whitespace().nth(1)?;
    stamp.parse::<f64>().ok().map(|s| s * 1000.0)
}

/// B12: the helper's snapshot done to the frame available in the library,
/// 1600 x 1200.
fn b12(e: &Eng, rep: &mut Report) {
    let page = b"<!doctype html>\n<!--jnv-fake {\"w\":800,\"h\":600,\"color\":\"#7aa2f7\"}-->\n<html><head><meta charset=\"utf-8\">\
<style>html,body{margin:0}#b{width:800px;height:600px;background:linear-gradient(90deg,#7aa2f7,#bb9af7)}</style></head>\
<body><div id=\"b\"></div></body></html>";
    let mut l = Lib::open(e.pref, "");
    let head = json!({ "width": 800, "scale": 2 });
    render(&mut l, page, &head);
    let mut runs = Vec::new();
    let mut g = LoadGauge::start();
    for run in 0..3 {
        g.sample();
        let mut v = Vec::new();
        for _ in 0..5 {
            let (_, r) = render(&mut l, page, &head);
            let at = SystemTime::now() - Instant::now().saturating_duration_since(r.at);
            let lib_ms = at.duration_since(UNIX_EPOCH).unwrap().as_secs_f64() * 1000.0;
            let j = r.json();
            assert_eq!((j["width"].as_u64(), j["height"].as_u64()), (Some(1600), Some(1200)), "{j}");
            let snap = last_snapshot_ms(&l.log_text()).expect("the helper logged its snapshot (log level debug)");
            v.push(lib_ms - snap);
        }
        let b = best(&v);
        println!("{} B12 run {run}: {:?} ms", e.name, v.iter().map(|x| (x * 10.0).round() / 10.0).collect::<Vec<_>>());
        runs.push(b);
    }
    rep.check(e.name, "B12", "snapshot to frame in the library, 1600 x 1200, best of 3", best(&runs), budgets(e).b12_ms, &mut g);
}

fn main() {
    if cfg!(debug_assertions) {
        println!("timing: the budgets are checked in release builds only (cargo test --release --test timing); this debug build measures nothing");
        return;
    }
    let mut rep = Report { failed: Vec::new() };
    for name in fixtures::engine_list() {
        let e = Eng::named(&name);
        e.require();
        println!("== {}", e.name);
        b5(&e, &mut rep);
        b6(&e, &mut rep);
        b6f(&e, &mut rep);
        b7(&e, &mut rep);
        b35(&e, &mut rep);
        b36(&e, &mut rep);
        b27(&e, &mut rep);
        b10(&e, &mut rep);
        b10_calls(&e, &mut rep);
        b11(&e, &mut rep);
        b12(&e, &mut rep);
    }
    if rep.failed.is_empty() {
        println!("timing: every budget holds");
    } else {
        for f in &rep.failed {
            eprintln!("timing: {f}");
        }
        std::process::exit(1);
    }
}
