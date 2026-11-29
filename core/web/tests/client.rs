//! The library's web client, end to end: the exported `jnv_web_*`
//! functions on a real `jnv_open` context drive the freshly built
//! `jupynvim-web` with its test engine (`fake`), and every completion and
//! event comes back through `jnv_poll` after a wake byte, as in Neovim.
//!
//! The cases follow the plan's C1 to C22 (C0 is the argument checking);
//! C23 to C25 add an open view's frame at any cache size, the `no_reply`
//! path and a stop during the hello; C26 to C28 cache hits while a start
//! is in progress and when it ends refused or crashed; C29 a frame a reply
//! names kept until the reply is handled; and, for the send that reads its
//! request in place (decision 36), C30 (a resend after a crash reads the
//! caller's bytes; the plan's `c23_a_resend_...`), C31 (no request's
//! bytes are read after its completion; the plan's `c24_no_borrowed_...`)
//! and C32 (an open's and a load's reply name the sum of the caller's
//! bytes). C33: an animating view's replaced frames leave the store, so a
//! cached render stays a hit. C34: a render asked as a PNG (`format`) is the
//! RGBA render's pixels, cached as one, and the heads that ask for a PNG or
//! an SVG where they cannot be had are refused. The `spawn` module at the end tests how the library starts
//! processes (`jupynvim::web::spawn`).
//! Documents crash with `crash: "exit"` (the helper exits 9) rather than
//! `"abort"`: both are a dead helper to the library, and an abort would
//! make the system write a crash report into the user's home.

mod support;

use std::os::unix::process::ExitStatusExt;
use std::ptr::null_mut;
use std::time::{Duration, Instant};

use jupynvim::runtime::abi::*;
use jupynvim::*;
use serde_json::{json, Value};
use support::client::*;
use support::raw::{core_version, BIN};

/// The default wait for a completion.
const T: u64 = 10_000;

fn solid(px: &[u8], rgba: [u8; 4]) -> bool {
    !px.is_empty() && px.chunks_exact(4).all(|p| p == rgba)
}

fn frame_id(v: &Value) -> u64 {
    v["frame"].as_u64().unwrap_or_else(|| panic!("no frame in {v}"))
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

#[test]
fn c0_arguments_are_checked() {
    let mut l = Lib::bare();
    // A fresh context: unconfigured, nothing to send, no frame.
    let s = l.state();
    let fresh = s.clone();
    assert_eq!(s["state"], "unconfigured", "{s}");
    assert_eq!(s["dropped_events"], 0, "{s}");
    assert_eq!(s["starts"], 0);
    assert_eq!(l.try_send(WEB_RENDER, 0, 0, &head(10, 1.0), &doc("{}")).0, EINVAL, "send before a config");
    assert_eq!(l.frame(1).unwrap_err(), ENOJOB);
    assert_eq!(l.stop(), OK, "stop with nothing to stop");

    // Config refusals: each leaves the context unconfigured.
    let good_tail = format!("hello={{\"want\":\"{}\",\"engine\":\"fake\"}}\n", core_version());
    let bad = [
        String::new(),
        good_tail.clone(),                                      // no helper
        format!("helper={BIN}\n"),                              // no hello
        format!("helper=relative/jupynvim-web\n{good_tail}"),   // relative helper
        format!("helper={BIN}\n{good_tail}color=1\n"),          // unknown key
        format!("helper={BIN}\0x\n{good_tail}"),                // a NUL
        format!("helper={BIN}\n{good_tail}cache_bytes=many\n"), // not a number
        format!("helper={BIN}\n{good_tail}just words\n"),       // no =
        format!("helper={BIN}\n{good_tail}helper={BIN}\n"),     // a key twice
        format!("helper={BIN}\n{good_tail}crash_limit=0\n"),    // a zero limit
        format!("helper={BIN}\n{good_tail}request_timeout_ms=0\n"),
        format!("helper={BIN}\n{good_tail}crash_window_ms=0\n"),
        format!("helper={BIN}\nhello=\n"), // an empty hello
    ];
    for b in &bad {
        assert_eq!(l.configure(b), EINVAL, "config {b:?}");
        assert_eq!(l.state()["state"], "unconfigured", "after {b:?}");
    }
    unsafe {
        assert_eq!(jnv_web_config(l.ctx, std::ptr::null(), 5), EINVAL, "NULL text with a length");
        // NULL context: every web export refuses or answers nothing.
        let ctx: *mut JnvCtx = null_mut();
        let t = format!("helper={BIN}\n{good_tail}");
        assert_eq!(jnv_web_config(ctx, t.as_ptr() as *const _, t.len()), EINVAL);
        let mut job = 0u64;
        let h = head(10, 1.0);
        assert_eq!(jnv_web_send(ctx, WEB_RENDER, 0, 0, h.as_ptr() as *const _, h.len(), std::ptr::null(), 0, &mut job), EINVAL);
        let mut out: *mut JnvBuf = null_mut();
        assert_eq!(jnv_web_frame(ctx, 1, &mut out), EINVAL);
        assert!(out.is_null());
        assert_eq!(jnv_web_state(ctx, &mut out), EINVAL);
        assert!(out.is_null());
        assert_eq!(jnv_web_stop(ctx), EINVAL);
        assert_eq!(jnv_web_frame(l.ctx, 1, std::ptr::null_mut()), EINVAL, "NULL out");
        assert_eq!(jnv_web_state(l.ctx, std::ptr::null_mut()), EINVAL, "NULL out");
    }

    // A good config: stopped, nothing started.
    assert_eq!(l.reconfigure(&core_version(), ""), OK);
    let s = l.state();
    assert_eq!(s["state"], "stopped", "{s}");
    let keys = |v: &Value| v.as_object().unwrap().keys().cloned().collect::<Vec<_>>();
    assert_eq!(keys(&fresh), keys(&s), "an unconfigured state has every member of a configured one");
    let h = head(10, 1.0);
    for op in [0u32, 1, 12, 14, 16, 128, 129, u32::MAX] {
        assert_eq!(l.try_send(op, 1, 0, &h, b"").0, EINVAL, "op {op}");
    }
    for op in [
        WEB_VIEW_OPEN,
        WEB_VIEW_LOAD,
        WEB_VIEW_RESIZE,
        WEB_VIEW_INPUT,
        WEB_VIEW_POST,
        WEB_VIEW_EVAL,
        WEB_VIEW_CAPTURE,
        WEB_VIEW_VISIBLE,
        WEB_VIEW_CLOSE,
    ] {
        assert_eq!(l.try_send(op, 0, 0, &h, b"").0, EINVAL, "view op {op} with view 0");
        assert_eq!(l.try_send(op, 3, WEB_CACHE, &h, b"").0, EINVAL, "cache flag on op {op}");
    }
    for op in [WEB_PING, WEB_DEBUG] {
        assert_eq!(l.try_send(op, 0, WEB_CACHE, "{}", b"").0, EINVAL, "cache flag on op {op}");
    }
    assert_eq!(l.try_send(WEB_RENDER, 0, 8, &h, b"x").0, EINVAL, "an unknown flag bit");
    assert_eq!(l.try_send(WEB_RENDER, 0, 1 << 20, &h, b"x").0, EINVAL, "an unknown flag bit");
    unsafe {
        let b = doc("{}");
        assert_eq!(
            jnv_web_send(l.ctx, WEB_RENDER, 0, 0, h.as_ptr() as *const _, h.len(), b.as_ptr() as *const _, b.len(), null_mut()),
            EINVAL,
            "NULL job"
        );
        let mut job = 0u64;
        assert_eq!(jnv_web_send(l.ctx, WEB_RENDER, 0, 0, std::ptr::null(), 4, b.as_ptr() as *const _, b.len(), &mut job), EINVAL);
        assert_eq!(jnv_web_send(l.ctx, WEB_RENDER, 0, 0, h.as_ptr() as *const _, h.len(), std::ptr::null(), 4, &mut job), EINVAL);
        assert_eq!(job, 0, "no job id on a refusal");
        // A head above the protocol's 4 MiB limit.
        let big = vec![b' '; (4 << 20) + 1];
        assert_eq!(jnv_web_send(l.ctx, WEB_RENDER, 0, 0, big.as_ptr() as *const _, big.len(), std::ptr::null(), 0, &mut job), EINVAL);
    }
    assert_eq!(jnv_kind_supported(KIND_WEB), 0, "web kinds are completions, not pool jobs");
    assert_eq!(jnv_kind_supported(KIND_WEB_EVENT), 0);
    let s = l.state();
    assert_eq!(s["starts"], 0, "{s}");
    assert!(s["pid"].is_null(), "{s}");
    assert!(!l.log.exists(), "nothing was started");
}

#[test]
fn c1_nothing_runs_before_the_first_send() {
    let mut l = Lib::open("fake", "");
    std::thread::sleep(Duration::from_millis(200));
    let s = l.state();
    assert_eq!(s["state"], "stopped", "{s}");
    assert!(s["pid"].is_null(), "{s}");
    assert!(s["hello"].is_null(), "{s}");
    assert_eq!(s["starts"], 0);
    assert_eq!(s["log"], json!(l.log.display().to_string()));
    assert!(!l.log.exists(), "no helper ran, so no log was opened");
    assert_eq!(l.pump(50), 0, "nothing completes");
}

#[test]
fn c2_the_first_send_starts_exactly_one_helper() {
    let mut l = Lib::open("fake", "");
    let j = l.render(r##"{"w":50,"h":10,"color":"#7aa2f7"}"##, 80, false);
    let rr = l.wait_job(j, T);
    assert_eq!(rr.status, OK, "{}", rr.text);
    let r = rr.json();
    assert_eq!(r["cached"], false, "{r}");
    assert_eq!(r["width"], 50, "{r}");
    assert_eq!(r["height"], 10, "{r}");
    assert_eq!(r["engine"], "fake", "{r}");
    let started = l.events.iter().find(|e| e.json()["state"] == "started").cloned().expect("a started event");
    assert_eq!(started.kind, KIND_WEB_EVENT);
    assert_eq!(started.job, 0);
    assert_eq!(started.status, OK);
    let ev = started.json();
    assert_eq!(ev["event"], "engine", "{ev}");
    assert_eq!(ev["engine"], "fake", "{ev}");
    assert!(ev.as_object().unwrap().contains_key("reason") && ev["reason"].is_null(), "{ev}");
    let s = l.state();
    assert_eq!(s["state"], "running", "{s}");
    assert_eq!(s["starts"], 1, "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
    assert_eq!(s["hello"]["engine"], "fake", "{s}");
    assert_eq!(s["hello"]["version"], json!(core_version()), "{s}");
    let pid = s["pid"].as_i64().unwrap() as i32;
    assert_eq!(ev["pid"], pid, "{ev}");
    assert_eq!(s["hello"]["pid"], pid, "{s}");
    // The event came before the reply.
    assert!(started.seq < rr.seq, "started event after the reply");
    // Its own process group.
    assert_eq!(unsafe { libc::getpgid(pid) }, pid, "the helper leads its own process group");
    let px = l.pixels(frame_id(&r));
    assert_eq!(px.len(), 50 * 10 * 4);
    assert!(solid(&px, [122, 162, 247, 255]), "pixels {:?}", &px[..8]);
    assert_eq!(l.events.iter().filter(|e| e.json()["state"] == "started").count(), 1);
}

#[test]
fn c3_one_helper_serves_every_request() {
    let mut l = Lib::open("fake", "");
    let mut pid = None;
    for i in 0..20 {
        let j = l.render(&format!(r##"{{"w":{},"h":4}}"##, 10 + i), 100, false);
        l.ok(j, T);
        let p = l.pid();
        assert_eq!(*pid.get_or_insert(p), p, "render {i} ran on another helper");
    }
    let s = l.state();
    assert_eq!(s["starts"], 1, "{s}");
    assert_eq!(l.requests_logged(2), 20);
}

#[test]
fn c4_fifty_requests_in_flight_complete_with_their_own_ids() {
    let mut l = Lib::open("fake", "");
    let jobs: Vec<(u64, u32)> = (0..50u32)
        .map(|i| {
            let w = 10 + i;
            (l.render(&format!(r##"{{"w":{w},"h":3,"color":"#{:02x}0000"}}"##, i * 5), 200, false), w)
        })
        .collect();
    let mut ids: Vec<u64> = jobs.iter().map(|j| j.0).collect();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), 50, "distinct job ids");
    let mut frames = Vec::new();
    for (i, &(j, w)) in jobs.iter().enumerate() {
        let r = l.ok(j, T);
        assert_eq!(r["width"], w, "job {j}: {r}");
        assert_eq!(r["height"], 3, "job {j}: {r}");
        let px = l.pixels(frame_id(&r));
        assert_eq!(px.len(), (w * 3 * 4) as usize);
        assert!(solid(&px, [(i * 5) as u8, 0, 0, 255]), "job {j} pixels");
        frames.push(frame_id(&r));
    }
    frames.sort_unstable();
    frames.dedup();
    assert_eq!(frames.len(), 50, "distinct frames");
    assert_eq!(l.state()["starts"], 1);
}

#[test]
fn c5_a_killed_helper_is_replaced_and_the_render_resent() {
    let mut l = Lib::open("fake", "");
    let j = l.render("{}", 50, false);
    l.ok(j, T);
    l.ok(l.send(WEB_VIEW_OPEN, 4, 0, &head(20, 1.0), &doc("{}")), T);
    assert_eq!(l.state()["views"], 1);
    let pid1 = l.pid();
    let j = l.render(r##"{"load_ms":300,"w":20,"h":2,"color":"#00ff00"}"##, 50, false);
    std::thread::sleep(Duration::from_millis(100));
    let t0 = Instant::now();
    unsafe { libc::kill(pid1, libc::SIGKILL) };
    let r = l.ok(j, T);
    let dt = t0.elapsed();
    // One kill's time says little on a busy machine; B11 is `timing`'s.
    println!("C5: kill to resent render done {:.1} ms (load_ms 300)", ms(dt));
    assert!(solid(&l.pixels(frame_id(&r)), [0, 255, 0, 255]));
    let s = l.state();
    assert_eq!(s["starts"], 2, "{s}");
    assert_eq!(s["crashes"], 1, "{s}");
    let pid2 = s["pid"].as_i64().unwrap() as i32;
    assert_ne!(pid1, pid2);
    let crashed = l.wait_engine("crashed", 100);
    assert_eq!(crashed["pid"], pid1, "{crashed}");
    assert_eq!(crashed["engine"], "fake", "{crashed}");
    assert!(crashed["reason"].as_str().unwrap().contains("signal 9"), "{crashed}");
    assert!(wait_gone(pid1, 1000), "the killed helper was reaped");
    // The open view went with the helper.
    let lost = l.wait_event(1000, |v| v["event"] == "view_lost").json();
    assert_eq!(lost["view"], 4, "{lost}");
    assert_eq!(lost["reason"], "engine restarted", "{lost}");
    assert_eq!(s["views"], 0, "{s}");
    let r = l.wait_job(l.send(WEB_VIEW_EVAL, 4, 0, "{}", b"1"), T);
    assert_eq!(r.code(), "bad_request", "the lost view is unknown to the new helper: {}", r.text);
    drop(l);
    // The lost view's pinned frame goes with it: with no budget, nothing
    // is kept once the helper died (its open reply was handled, so only
    // the pin kept the frame).
    let mut l = Lib::open("fake", "cache_bytes=0\n");
    let o = l.ok(l.send(WEB_VIEW_OPEN, 4, 0, &head(200, 1.0), &doc(r##"{"w":200,"h":100}"##)), T);
    let fv = frame_id(&o);
    l.pump(1);
    assert_eq!(l.pixels(fv).len(), 200 * 100 * 4);
    assert_eq!(l.state()["cache_bytes"], 200 * 100 * 4);
    let pid = l.pid();
    unsafe { libc::kill(pid, libc::SIGKILL) };
    l.wait_event(3000, |v| v["event"] == "view_lost");
    let s = l.state();
    assert_eq!(s["views"], 0, "{s}");
    assert_eq!(s["cache_bytes"], 0, "the lost view's frame is released: {s}");
    assert_eq!(l.frame(fv).unwrap_err(), ENOJOB);
}

#[test]
fn c6_a_document_that_kills_two_helpers_fails_crashed() {
    let mut l = Lib::open("fake", "");
    let j = l.render(r##"{"crash":"exit"}"##, 50, false);
    let r = l.wait_job(j, T);
    assert_eq!(r.status, ERR, "{}", r.text);
    assert_eq!(r.code(), "crashed", "{}", r.text);
    let s = l.state();
    assert_eq!(s["starts"], 2, "{s}");
    assert_eq!(s["crashes"], 2, "{s}");
    let crashed: Vec<Value> = l.events.iter().map(|e| e.json()).filter(|v| v["state"] == "crashed").collect();
    assert_eq!(crashed.len(), 2, "{crashed:?}");
    assert!(crashed[0]["reason"].as_str().unwrap().contains("status 9"), "{crashed:?}");
    let j = l.render(r##"{"color":"#0000ff"}"##, 50, false);
    let r = l.ok(j, T);
    assert!(solid(&l.pixels(frame_id(&r)), [0, 0, 255, 255]));
    assert_eq!(l.state()["starts"], 3);
}

#[test]
fn c7_the_crash_loop_guard_pauses_restarts_for_one_window() {
    let mut l = Lib::open("fake", "crash_limit=3\ncrash_window_ms=2000\n");
    let j1 = l.render(r##"{"crash":"exit"}"##, 50, false);
    assert_eq!(l.wait_job(j1, T).code(), "crashed");
    let j2 = l.render(r##"{"crash":"exit","w":7}"##, 50, false);
    let r2 = l.wait_job(j2, T);
    assert_eq!(r2.code(), "failing", "{}", r2.text);
    let failing = l.wait_event(1000, |v| v["event"] == "engine" && v["state"] == "failing");
    let reason = failing.json()["reason"].as_str().unwrap().to_string();
    assert_eq!(failing.json()["engine"], "fake", "{}", failing.text);
    assert!(reason.contains("3 times"), "{reason}");
    assert!(reason.contains(&l.log.display().to_string()), "the reason names the log: {reason}");
    let s = l.state();
    assert_eq!(s["state"], "failing", "{s}");
    assert_eq!(s["crashes"], 3, "{s}");
    assert_eq!(s["starts"], 3, "{s}");
    // At once, with the reason, and nothing started.
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    let j3 = l.render("{}", 50, false);
    let r3 = l.wait_job(j3, T);
    support::assert_within(t.elapsed(), 100.0, &mut g, "C7: a request while failing fails");
    assert_eq!(r3.status, ERR);
    assert_eq!(r3.code(), "failing", "{}", r3.text);
    assert!(r3.json()["error"].as_str().unwrap().contains("3 times"), "{}", r3.text);
    assert_eq!(l.state()["starts"], 3);
    // After the window a render works.
    let until = failing.at + Duration::from_millis(2100);
    std::thread::sleep(until.saturating_duration_since(Instant::now()));
    let s = l.state();
    assert_eq!(s["state"], "stopped", "the window passed, before any request: {s}");
    assert!(s["reason"].is_null(), "{s}");
    let j4 = l.render("{}", 50, false);
    l.ok(j4, T);
    let s = l.state();
    assert_eq!(s["state"], "running", "{s}");
    assert_eq!(s["starts"], 4, "{s}");
}

#[test]
fn c8_a_hung_helper_is_pinged_then_killed() {
    let mut l = Lib::open("fake", "request_timeout_ms=500\n");
    let j = l.render("{}", 50, false);
    l.ok(j, T);
    let pid1 = l.pid();
    let t0 = Instant::now();
    let mut g = support::LoadGauge::start();
    let j = l.render(r##"{"crash":"hang"}"##, 50, false);
    let first = l.wait_event(6000, |v| v["event"] == "engine" && v["state"] == "crashed");
    let dt = first.at.duration_since(t0);
    println!("C8: send to the first kill {:.1} ms", ms(dt));
    support::assert_within(dt, (500 + 3000 + 500) as f64, &mut g, "C8: a hung helper's kill");
    let v = first.json();
    assert_eq!(v["pid"], pid1, "{v}");
    assert!(v["reason"].as_str().unwrap().contains("stopped answering"), "{v}");
    assert!(wait_gone(pid1, 1000));
    let r = l.wait_job(j, 12_000);
    assert_eq!(r.code(), "crashed", "{}", r.text);
    let j = l.render("{}", 50, false);
    l.ok(j, T);
    let s = l.state();
    assert_eq!(s["crashes"], 2, "{s}");
    assert_eq!(s["starts"], 3, "{s}");
}

#[test]
fn c9_a_pong_extends_the_deadline() {
    let mut l = Lib::open("fake", "request_timeout_ms=500\n");
    // From before the send: the reply comes at least the load after it.
    let t = Instant::now();
    let j = l.render(r##"{"load_ms":1500}"##, 50, false);
    l.ok(j, T);
    assert!(t.elapsed() >= Duration::from_millis(1400), "{:?}", t.elapsed());
    let s = l.state();
    assert_eq!(s["starts"], 1, "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
    let pings = l.requests_logged(13);
    assert!((2..=3).contains(&pings), "{pings} pings logged");
}

#[test]
fn c10_the_same_render_twice_is_served_from_the_cache() {
    let mut l = Lib::open("fake", "");
    let d = r##"{"w":30,"h":5,"color":"#123456"}"##;
    let r1 = l.ok(l.render(d, 60, true), T);
    assert_eq!(r1["cached"], false, "{r1}");
    let r2 = l.ok(l.render(d, 60, true), T);
    assert_eq!(r2["cached"], true, "{r2}");
    assert_eq!(frame_id(&r2), frame_id(&r1));
    let strip = |v: &Value| {
        let mut v = v.clone();
        v.as_object_mut().unwrap().remove("cached");
        v
    };
    assert_eq!(strip(&r1), strip(&r2), "the cached reply is the first one");
    assert_eq!(l.requests_logged(2), 1, "the helper saw one render");
    // Another head, or no cache flag: rendered again.
    let r3 = l.ok(l.render(d, 61, true), T);
    assert_eq!(r3["cached"], false);
    let r4 = l.ok(l.render(d, 60, false), T);
    assert_eq!(r4["cached"], false);
    assert_ne!(frame_id(&r4), frame_id(&r1));
    assert_eq!(l.requests_logged(2), 3);
    assert!(solid(&l.pixels(frame_id(&r2)), [0x12, 0x34, 0x56, 255]));
    let s = l.state();
    assert!(s["cache_entries"].as_u64().unwrap() >= 2, "{s}");
}

#[test]
fn c11_a_cache_hit_while_stopped_does_not_start_the_helper() {
    let mut l = Lib::open("fake", "");
    let d = r##"{"w":8,"h":8,"color":"#abcdef"}"##;
    let r1 = l.ok(l.render(d, 60, true), T);
    let pid = l.pid();
    assert_eq!(l.stop(), OK);
    l.wait_engine("stopped", 1000);
    assert!(wait_gone(pid, 1000));
    let r2 = l.ok(l.render(d, 60, true), T);
    assert_eq!(r2["cached"], true, "{r2}");
    assert_eq!(frame_id(&r2), frame_id(&r1));
    let s = l.state();
    assert_eq!(s["state"], "stopped", "{s}");
    assert_eq!(s["starts"], 1, "{s}");
    assert!(s["pid"].is_null(), "{s}");
}

#[test]
fn c12_eviction_keeps_buffers_already_taken() {
    let mut l = Lib::open("fake", "cache_bytes=1048576\n");
    let first = r##"{"w":200,"h":100,"color":"#010203"}"##;
    let r = l.ok(l.render(first, 200, true), T);
    let f1 = frame_id(&r);
    let held = l.frame(f1).expect("frame");
    for i in 0..20 {
        let j = l.render(&format!(r##"{{"w":200,"h":100,"color":"#{i:02x}ffff"}}"##), 200, true);
        l.ok(j, T);
    }
    assert_eq!(l.frame(f1).unwrap_err(), ENOJOB, "the oldest frame was evicted");
    let px = unsafe { std::slice::from_raw_parts((*held).ptr, (*held).len) };
    assert_eq!(px.len(), 200 * 100 * 4);
    assert!(solid(px, [1, 2, 3, 255]), "a buffer taken before the eviction still reads its pixels");
    unsafe { jnv_buf_free(held) };
    let s = l.state();
    assert!(s["cache_bytes"].as_u64().unwrap() <= 1 << 20, "{s}");
    assert!(s["frames"].as_u64().unwrap() <= 13, "{s}");
    // Its cache entry went with it: the same render is drawn again.
    let r = l.ok(l.render(first, 200, true), T);
    assert_eq!(r["cached"], false, "{r}");
}

#[test]
fn c13_a_live_views_latest_frame_is_pinned_while_open() {
    let mut l = Lib::open("fake", "cache_bytes=1048576\n");
    let o = l.ok(l.send(WEB_VIEW_OPEN, 7, 0, &head(200, 1.0), &doc(r##"{"w":200,"h":100,"color":"#0a0b0c"}"##)), T);
    let fv = frame_id(&o);
    // The view's frame is not looked at until the end: a lookup would make
    // it the youngest frame and keep it without any pin.
    let mut first = 0;
    for i in 0..20 {
        let j = l.render(&format!(r##"{{"w":200,"h":100,"color":"#{i:02x}0000"}}"##), 200, true);
        let r = l.ok(j, T);
        if i == 0 {
            first = frame_id(&r);
        }
    }
    assert_eq!(l.frame(first).unwrap_err(), ENOJOB, "the budget evicted the oldest renders");
    assert!(solid(&l.pixels(fv), [0x0a, 0x0b, 0x0c, 255]), "the pinned frame stayed although it is the oldest");
    let s = l.state();
    assert_eq!(s["views"], 1, "{s}");
    assert!(s["cache_bytes"].as_u64().unwrap() <= (1 << 20) + 200 * 100 * 4, "the budget plus the pinned frame: {s}");
    l.ok(l.send(WEB_VIEW_CLOSE, 7, 0, "{}", b""), T);
    assert_eq!(l.state()["views"], 0);
    for i in 0..20 {
        let j = l.render(&format!(r##"{{"w":200,"h":100,"color":"#00{i:02x}00"}}"##), 200, true);
        l.ok(j, T);
    }
    assert_eq!(l.frame(fv).unwrap_err(), ENOJOB, "evictable after the close");
}

#[test]
fn c14_helper_events_arrive_as_job_zero_records() {
    let mut l = Lib::open("fake", "");
    let d = r##"{"w":40,"h":10,"frames":["#111111","#222222"],"frame_ms":50,"message":{"hi":1},"echo":true}"##;
    let o = l.ok(l.send(WEB_VIEW_OPEN, 5, 0, &head(40, 1.0), &doc(d)), T);
    assert!(solid(&l.pixels(frame_id(&o)), [0x11, 0x11, 0x11, 255]));
    let m = l.wait_event(T, |v| v["event"] == "message" && v["view"] == 5).json();
    assert_eq!(m["data"], json!({"hi":1}), "{m}");
    let f = l.wait_event(T, |v| v["event"] == "frame" && v["view"] == 5).json();
    let fid = frame_id(&f);
    assert_ne!(fid, frame_id(&o));
    assert_eq!(f["width"], 40, "{f}");
    assert!(f["seq"].as_u64().is_some(), "{f}");
    assert!(solid(&l.pixels(fid), [0x22, 0x22, 0x22, 255]));
    l.ok(l.send(WEB_VIEW_POST, 5, 0, "{}", br#"{"x":2}"#), T);
    let e = l.wait_event(T, |v| v["event"] == "message" && v["data"] == json!({"x":2})).json();
    assert_eq!(e["view"], 5);
    let eval = l.ok(l.send(WEB_VIEW_EVAL, 5, 0, "{}", b"1+1"), T);
    assert!(eval["value"].is_object(), "{eval}");
    l.ok(l.send(WEB_VIEW_CLOSE, 5, 0, "{}", b""), T);
}

#[test]
fn c15_close_returns_at_once_and_the_helper_goes() {
    let mut l = Lib::open("fake", "");
    let r = l.ok(l.render(r##"{"w":30,"h":4,"color":"#102030"}"##, 50, false), T);
    // A frame buffer taken before the close (read after the helper is gone).
    let held = l.frame(frame_id(&r)).expect("frame");
    let pid = l.pid();
    l.pump(20);
    let _j = l.render(r##"{"load_ms":300}"##, 50, false);
    let mut g = support::LoadGauge::start();
    let d = l.close();
    println!("C15: jnv_close took {:.3} ms", ms(d));
    // One close's time says little on a busy machine; B10 is `timing`'s. A
    // close that waited for the render in flight, 300 ms, fails here.
    support::assert_within(d, 250.0, &mut g, "C15: jnv_close with a render in flight");
    let t = Instant::now();
    assert!(wait_gone(pid, 1000), "the helper is gone within 1 s");
    println!("C15: helper gone {:.1} ms after close", ms(t.elapsed()));
    // No completion after close: the wake fd reaches end of file with no
    // byte (the render in flight never completes).
    let mut pfd = libc::pollfd { fd: l.wake, events: libc::POLLIN, revents: 0 };
    assert!(unsafe { libc::poll(&mut pfd, 1, 1000) } > 0);
    let mut b = [0u8; 16];
    let n = unsafe { libc::read(l.wake, b.as_mut_ptr() as *mut libc::c_void, b.len()) };
    assert_eq!(n, 0, "end of file, no wake byte after close");
    std::thread::sleep(Duration::from_millis(400));
    let n = unsafe { libc::read(l.wake, b.as_mut_ptr() as *mut libc::c_void, b.len()) };
    assert_eq!(n, 0);
    // The buffer stays valid after jnv_close, with the helper gone.
    let px = unsafe { std::slice::from_raw_parts((*held).ptr, (*held).len) };
    assert_eq!(px.len(), 30 * 4 * 4);
    assert!(solid(px, [0x10, 0x20, 0x30, 255]), "the buffer reads its pixels after jnv_close: {:?}", &px[..8]);
    unsafe { jnv_buf_free(held) };
}

#[test]
fn c16_the_helper_inherits_nothing_and_exits_although_a_child_of_the_editor_runs() {
    let mut l = Lib::open("fake", "");
    // A pipe that is not close-on-exec, open while the helper starts.
    let mut p = [0i32; 2];
    assert_eq!(unsafe { libc::pipe(p.as_mut_ptr()) }, 0);
    l.ok(l.render("{}", 50, false), T);
    let pid = l.pid();
    let dbg = l.ok(l.send(WEB_DEBUG, 0, 0, "{}", b""), T);
    let fds: Vec<i64> = dbg["fds"].as_array().unwrap().iter().filter_map(|v| v.as_i64()).collect();
    assert!(fds.contains(&3), "{dbg}");
    // The helper holds no copy of the write end: closing ours ends the pipe.
    unsafe { libc::close(p[1]) };
    let mut pfd = libc::pollfd { fd: p[0], events: libc::POLLIN, revents: 0 };
    assert!(unsafe { libc::poll(&mut pfd, 1, 1000) } > 0, "the pipe's read end sees end of file");
    let mut b = [0u8; 4];
    assert_eq!(unsafe { libc::read(p[0], b.as_mut_ptr() as *mut libc::c_void, 4) }, 0);
    unsafe { libc::close(p[0]) };
    // A child of the editor that inherits whatever is inheritable.
    let mut sleeper = std::process::Command::new("sleep").arg("30").spawn().expect("sleep");
    l.close();
    let gone = wait_gone(pid, 1000);
    let still = sleeper.try_wait().unwrap().is_none();
    sleeper.kill().unwrap();
    let st = sleeper.wait().unwrap();
    assert!(gone, "the helper exited although the editor's child runs");
    assert!(still, "sleep was still running when the helper had gone");
    assert_eq!(st.signal(), Some(libc::SIGKILL));
}

#[test]
fn c17_ten_start_stop_cycles_leak_no_descriptor() {
    let mut l = Lib::open("fake", "");
    let before = stable_fds();
    for i in 0..10 {
        l.ok(l.render("{}", 50, false), T);
        let pid = l.pid();
        assert_eq!(l.stop(), OK);
        assert!(wait_gone(pid, 2000), "cycle {i}");
    }
    let after = stable_fds();
    assert_eq!(after, before, "descriptors before {before}, after 10 cycles {after}");
    assert_eq!(l.state()["starts"], 10);
}

#[test]
fn c18_stop_fails_what_is_in_flight_and_loses_the_views() {
    let mut l = Lib::open("fake", "");
    l.ok(l.send(WEB_VIEW_OPEN, 9, 0, &head(20, 1.0), &doc("{}")), T);
    let pid = l.pid();
    let j = l.render(r##"{"load_ms":2000}"##, 50, false);
    std::thread::sleep(Duration::from_millis(50));
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    assert_eq!(l.stop(), OK);
    let d = t.elapsed();
    println!("C18: jnv_web_stop took {:.3} ms", ms(d));
    // As in C15: the budget is `timing`'s, this says it did not wait.
    support::assert_within(d, 250.0, &mut g, "C18: jnv_web_stop with a render in flight");
    let r = l.wait_job(j, 1000);
    assert_eq!(r.status, ERR);
    assert_eq!(r.code(), "stopped", "{}", r.text);
    let lost = l.wait_event(1000, |v| v["event"] == "view_lost").json();
    assert_eq!(lost["view"], 9, "{lost}");
    assert_eq!(lost["reason"], "stopped", "{lost}");
    let ev = l.wait_engine("stopped", 1000);
    assert_eq!(ev["pid"], pid, "{ev}");
    assert_eq!(ev["engine"], "fake", "{ev}");
    assert_eq!(ev["reason"], "stop", "{ev}");
    assert!(wait_gone(pid, 1000));
    let s = l.state();
    assert_eq!(s["state"], "stopped", "{s}");
    assert_eq!(s["views"], 0, "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
    // A view op on the lost view is refused without starting a helper.
    let r = l.wait_job(l.send(WEB_VIEW_EVAL, 9, 0, "{}", b"1"), 1000);
    assert_eq!(r.code(), "bad_request", "{}", r.text);
    assert_eq!(l.state()["starts"], 1);
    drop(l);
    // The stopped view's pinned frame goes with it: with no budget, nothing
    // is kept after the stop (its open reply was handled, so only the pin
    // kept the frame).
    let mut l = Lib::open("fake", "cache_bytes=0\n");
    let o = l.ok(l.send(WEB_VIEW_OPEN, 4, 0, &head(200, 1.0), &doc(r##"{"w":200,"h":100}"##)), T);
    let fv = frame_id(&o);
    l.pump(1);
    assert_eq!(l.pixels(fv).len(), 200 * 100 * 4);
    assert_eq!(l.state()["cache_bytes"], 200 * 100 * 4);
    assert_eq!(l.stop(), OK);
    let s = l.state();
    assert_eq!(s["views"], 0, "{s}");
    assert_eq!(s["cache_bytes"], 0, "the stopped view's frame is released: {s}");
    assert_eq!(l.frame(fv).unwrap_err(), ENOJOB);
    l.wait_event(3000, |v| v["event"] == "view_lost" && v["view"] == 4);
}

#[test]
fn c19_cancel_of_queued_and_running_web_jobs() {
    let mut l = Lib::open("fake", "");
    // The first send starts the helper; the second waits in the queue.
    let ja = l.render("{}", 50, false);
    let jb = l.render(r##"{"w":3}"##, 50, false);
    assert_eq!(l.cancel(jb), OK);
    let rb = l.wait_job(jb, 1000);
    assert_eq!(rb.status, CANCELLED, "{}", rb.text);
    assert_eq!(rb.json(), json!({"error":"cancelled","code":"cancelled"}));
    let ra = l.wait_job(ja, T);
    assert_eq!(ra.status, OK);
    assert!(rb.seq < ra.seq, "the queued job completed at once, before the first");
    // Running in the helper: completes when the helper answers.
    let jc = l.render(r##"{"load_ms":1000}"##, 50, false);
    std::thread::sleep(Duration::from_millis(150));
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    assert_eq!(l.cancel(jc), OK);
    let rc = l.wait_job(jc, 2000);
    assert_eq!(rc.status, CANCELLED, "{}", rc.text);
    assert_eq!(rc.code(), "cancelled");
    support::assert_within(t.elapsed(), 500.0, &mut g, "C19: a cancel of a job running in the helper");
    assert_eq!(l.cancel(jc), ENOJOB, "done already");
    assert_eq!(l.cancel(987_654_321), ENOJOB);
    // Pool jobs still cancel through the pool.
    let input = 2000u32.to_le_bytes();
    let mut job = 0u64;
    assert_eq!(unsafe { jnv_submit(l.ctx, KIND_SLEEP, PRIO_NORMAL | FLAG_COPY, input.as_ptr() as *const _, 4, &mut job) }, OK);
    std::thread::sleep(Duration::from_millis(20));
    assert_eq!(l.cancel(job), OK);
    let mut lim = support::Within::new(2000);
    loop {
        if let Some(i) = l.recs.iter().position(|r| r.job == job) {
            let r = l.recs.remove(i).unwrap();
            assert_eq!(r.kind, KIND_SLEEP);
            assert_eq!(r.status, CANCELLED);
            break;
        }
        assert!(!lim.out(), "the sleep job never completed");
        l.pump(50);
    }
    assert_eq!(l.state()["starts"], 1);
}

#[test]
fn c20_a_refused_hello_or_a_missing_helper_is_unavailable_without_a_retry_loop() {
    let mut l = Lib::bare();
    assert_eq!(l.reconfigure("0.0.0-wrong", ""), OK);
    let r = l.wait_job(l.render("{}", 50, false), T);
    assert_eq!(r.status, ERR);
    assert_eq!(r.code(), "failing", "{}", r.text);
    assert!(r.text.contains("version"), "{}", r.text);
    let ev = l.wait_engine("unavailable", 1000);
    assert!(ev["reason"].as_str().unwrap().contains("version"), "{ev}");
    let s = l.state();
    assert_eq!(s["state"], "unavailable", "{s}");
    assert_eq!(s["starts"], 1, "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
    assert!(s["reason"].as_str().unwrap().contains("0.0.0-wrong"), "{s}");
    assert_eq!(s["hello"]["code"], "version", "{s}");
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    let r = l.wait_job(l.render("{}", 50, false), T);
    assert_eq!(r.code(), "failing");
    support::assert_within(t.elapsed(), 100.0, &mut g, "C20: a request after a refused hello fails");
    assert_eq!(l.state()["starts"], 1, "no restart");
    // A new config clears it.
    assert_eq!(l.reconfigure(&core_version(), ""), OK);
    assert_eq!(l.state()["state"], "stopped");
    l.ok(l.render("{}", 50, false), T);
    assert_eq!(l.state()["starts"], 2);
    // A helper path that does not exist.
    assert_eq!(l.stop(), OK);
    let missing = l.dir.path().join("no-such-dir").join("jupynvim-web");
    let text = format!("helper={}\nhello={{\"want\":\"{}\",\"engine\":\"fake\"}}\n", missing.display(), core_version());
    assert_eq!(l.configure(&text), OK);
    let r = l.wait_job(l.render("{}", 50, false), T);
    assert_eq!(r.code(), "failing", "{}", r.text);
    let s = l.state();
    assert_eq!(s["state"], "unavailable", "{s}");
    assert!(s["reason"].as_str().unwrap().contains(&missing.display().to_string()), "{s}");
    assert_eq!(s["starts"], 2, "{s}");
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    let r = l.wait_job(l.render("{}", 50, false), T);
    assert_eq!(r.code(), "failing");
    support::assert_within(t.elapsed(), 100.0, &mut g, "C20: a request with a missing helper fails");
    assert_eq!(l.state()["starts"], 2, "no retry");
    // A log whose directory does not exist: the reason names the log, not
    // the helper, and nothing starts.
    let log = l.dir.path().join("no-such-dir").join("web.log");
    let text = format!("helper={BIN}\nlog={}\nhello={{\"want\":\"{}\",\"engine\":\"fake\"}}\n", log.display(), core_version());
    assert_eq!(l.configure(&text), OK);
    let r = l.wait_job(l.render("{}", 50, false), T);
    assert_eq!(r.code(), "failing", "{}", r.text);
    let s = l.state();
    assert_eq!(s["state"], "unavailable", "{s}");
    let reason = s["reason"].as_str().unwrap();
    assert!(reason.contains(&format!("cannot open the web helper's log {}", log.display())), "{s}");
    assert!(!reason.contains("cannot start the web helper"), "the helper is not blamed: {s}");
    assert_eq!(s["starts"], 2, "{s}");
    let ev = l.wait_engine("unavailable", 1000);
    assert!(ev["pid"].is_null() && ev["engine"].is_null(), "{ev}");
}

/// B1: what `jnv_web_send` costs the calling thread, which never copies
/// the request: the test's own buffers are read in place (alive until
/// every job completed), 1 KiB and 1 MiB 200 times, 32 MiB 40 times, no
/// cache.
#[test]
fn c21_b1_send_cost_on_the_calling_thread() {
    let mut l = Lib::open("fake", "");
    l.ok(l.render("{}", 50, false), T);
    let h = head(50, 1.0);
    let mut report = Vec::new();
    let mut g = support::LoadGauge::start();
    for (size, n) in [(1usize << 10, 200usize), (1 << 20, 200), (32 << 20, 40)] {
        g.sample();
        let body = big_doc(r##"{"w":5,"h":5}"##, size, size as u64);
        let mut times = Vec::with_capacity(n);
        let mut jobs = Vec::with_capacity(n);
        for _ in 0..n {
            let t = Instant::now();
            // SAFETY: `body` and `h` outlive every job: each completion is
            // waited for below, before they go.
            let (st, job) = unsafe { l.send_borrowed(WEB_RENDER, 0, 0, h.as_bytes(), &body) };
            times.push(t.elapsed());
            assert_eq!(st, OK);
            jobs.push(job);
        }
        for j in jobs {
            l.ok(j, 60_000);
        }
        times.sort_unstable();
        let (p50, p95, max) = (ms(times[n / 2 - 1]), ms(times[n * 95 / 100 - 1]), ms(times[n - 1]));
        println!("B1: jnv_web_send {size} bytes x{n}: p50 {p50:.4} ms, p95 {p95:.4} ms, max {max:.4} ms (budget p95 0.05 ms)");
        report.push((size, p95));
    }
    for (size, p95) in report {
        support::assert_ms_within(p95, 0.05, &mut g, &format!("B1: jnv_web_send {size} bytes p95"));
    }
}

#[test]
fn c22_the_library_stops_an_idle_helper() {
    let mut l = Lib::open("fake", "idle_exit_ms=300\n");
    // The idle time runs from the reply's arrival in the library, which is
    // after the request was sent and before the test collects it: the stop
    // comes at least the idle time after the send, and within the limit of
    // the collection.
    let sent = Instant::now();
    let j = l.render("{}", 50, false);
    l.ok(j, T);
    let done = Instant::now();
    let mut g = support::LoadGauge::start();
    let pid = l.pid();
    let ev = l.wait_event(3000, |v| v["event"] == "engine" && v["state"] == "stopped");
    let idle = ev.at.duration_since(done);
    let since_sent = ev.at.duration_since(sent);
    println!("C22: idle exit {:.1} ms after the last reply, {:.1} ms after its request", ms(idle), ms(since_sent));
    assert!(since_sent >= Duration::from_millis(280), "the idle stop {:.1} ms after the request", ms(since_sent));
    support::assert_within(idle, 800.0, &mut g, "C22: the idle exit after the last reply");
    assert_eq!(ev.json()["reason"], "idle");
    assert_eq!(ev.json()["engine"], "fake", "{}", ev.text);
    assert!(wait_gone(pid, 1000));
    let s = l.state();
    assert_eq!(s["state"], "stopped", "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
    assert!(s["pid"].is_null());
    l.ok(l.render("{}", 50, false), T);
    let s = l.state();
    assert_eq!(s["starts"], 2, "{s}");
    assert_eq!(s["state"], "running", "{s}");
    // An open view keeps the helper running past the idle time; once it is
    // closed the idle stop follows.
    l.ok(l.send(WEB_VIEW_OPEN, 3, 0, &head(20, 1.0), &doc("{}")), T);
    let pid = l.pid();
    std::thread::sleep(Duration::from_millis(900));
    l.pump(10);
    let s = l.state();
    assert_eq!(s["state"], "running", "an open view, 900 ms after its open: {s}");
    assert_eq!(s["pid"], pid, "{s}");
    assert!(!pid_gone(pid));
    let stopped = l.events.iter().filter(|e| e.json()["state"] == "stopped").count();
    assert_eq!(stopped, 1, "only the first idle stop: {:?}", l.events);
    let close_sent = Instant::now();
    l.ok(l.send(WEB_VIEW_CLOSE, 3, 0, "{}", b""), T);
    let closed = Instant::now();
    let mut g = support::LoadGauge::start();
    let ev = l.wait_event(3000, |v| v["event"] == "engine" && v["state"] == "stopped");
    let idle = ev.at.duration_since(closed);
    let since_sent = ev.at.duration_since(close_sent);
    println!("C22: idle exit {:.1} ms after the view closed, {:.1} ms after the close was sent", ms(idle), ms(since_sent));
    assert!(since_sent >= Duration::from_millis(280), "the idle stop {:.1} ms after the close was sent", ms(since_sent));
    support::assert_within(idle, 800.0, &mut g, "C22: the idle exit after the view closed");
    assert_eq!(ev.json()["reason"], "idle");
    assert!(wait_gone(pid, 1000));
    assert_eq!(l.state()["crashes"], 0);
}

#[test]
fn c23_an_open_views_latest_frame_stays_whatever_the_budget() {
    for budget in [0usize, 1000] {
        let mut l = Lib::open("fake", &format!("cache_bytes={budget}\n"));
        // A view's open frame (80000 bytes, over either budget) stays while
        // the view is open.
        let o = l.ok(l.send(WEB_VIEW_OPEN, 7, 0, &head(200, 1.0), &doc(r##"{"w":200,"h":100,"color":"#0a0b0c"}"##)), T);
        let fv = frame_id(&o);
        assert!(solid(&l.pixels(fv), [0x0a, 0x0b, 0x0c, 255]), "budget {budget}: the open frame while the view is open");
        // A render over the budget: the consumer can fetch the frame its
        // reply names while it handles that reply (until its next
        // jnv_poll); after that only the budget keeps it.
        let r = l.ok(l.render(r##"{"w":200,"h":100,"color":"#405060"}"##, 200, false), T);
        let fr = frame_id(&r);
        assert!(solid(&l.pixels(fr), [0x40, 0x50, 0x60, 255]), "budget {budget}: the reply's frame while its reply is handled");
        assert!(solid(&l.pixels(fv), [0x0a, 0x0b, 0x0c, 255]), "budget {budget}: still there");
        let s = l.state();
        assert_eq!(s["views"], 1, "{s}");
        assert_eq!(s["cache_bytes"], 2 * 200 * 100 * 4, "the pinned frame and the one its reply holds: {s}");
        l.pump(1);
        // A live view's frame event: its frame stays while the view is open.
        // The first frame stored after that poll lets the handled render's
        // frame go.
        let d = r##"{"w":40,"h":10,"frames":["#111111","#222222"],"frame_ms":50}"##;
        l.ok(l.send(WEB_VIEW_OPEN, 8, 0, &head(40, 1.0), &doc(d)), T);
        assert_eq!(l.frame(fr).unwrap_err(), ENOJOB, "budget {budget}: the handled render's frame, over the budget");
        let ev = l.wait_event(T, |v| v["event"] == "frame" && v["view"] == 8).json();
        let fe = frame_id(&ev);
        assert!(solid(&l.pixels(fe), [0x22, 0x22, 0x22, 255]), "budget {budget}: the frame event's frame while the view is open");
        assert!(solid(&l.pixels(fv), [0x0a, 0x0b, 0x0c, 255]), "budget {budget}: the other view's frame too");
        // Closed: evictable, and over the budget, so gone at once.
        l.ok(l.send(WEB_VIEW_CLOSE, 7, 0, "{}", b""), T);
        assert_eq!(l.frame(fv).unwrap_err(), ENOJOB, "budget {budget}: gone after the close");
        assert!(solid(&l.pixels(fe), [0x22, 0x22, 0x22, 255]), "budget {budget}: the open view's frame stays");
        l.ok(l.send(WEB_VIEW_CLOSE, 8, 0, "{}", b""), T);
        assert_eq!(l.frame(fe).unwrap_err(), ENOJOB, "budget {budget}: gone after the close");
        let s = l.state();
        assert_eq!(s["views"], 0, "{s}");
        assert_eq!(s["cache_bytes"], 0, "{s}");
    }
}

#[test]
fn c24_a_request_the_helper_never_answers_fails_no_reply() {
    let mut l = Lib::open("fake", "request_timeout_ms=300\n");
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    let j = l.render(r##"{"load_ms":5000}"##, 50, false);
    let r = l.wait_job(j, 8000);
    let dt = t.elapsed();
    println!("C24: no_reply after {:.1} ms (the timeout 300 ms, extended three times)", ms(dt));
    assert_eq!(r.status, ERR, "{}", r.text);
    assert_eq!(r.code(), "no_reply", "{}", r.text);
    assert!(r.json()["error"].as_str().unwrap().contains("1200 ms"), "{}", r.text);
    assert!(dt >= Duration::from_millis(1200), "{:.1} ms", ms(dt));
    support::assert_within(dt, 2500.0, &mut g, "C24: no_reply of a request the helper never answers");
    // A busy but healthy helper: three pings, each answered, no kill.
    assert_eq!(l.requests_logged(13), 3, "pings");
    let s = l.state();
    assert_eq!(s["state"], "running", "{s}");
    assert_eq!(s["starts"], 1, "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
    assert_eq!(s["inflight"], 0, "{s}");
    // The helper is told to cancel it, and still serves.
    let mut lim = support::Within::new(2000);
    while l.requests_logged(12) == 0 {
        assert!(!lim.out(), "no CANCEL reached the helper; log:\n{}", l.log_tail());
        l.pump(20);
    }
    l.ok(l.render("{}", 50, false), T);
    assert!(l.events.iter().all(|e| e.json()["state"] != "crashed"), "{:?}", l.events);
}

#[test]
fn c25_a_stop_during_the_hello_posts_no_engine_event() {
    let mut l = Lib::bare();
    // A helper that never answers the hello.
    let script = l.dir.path().join("silent-helper");
    std::fs::write(&script, "#!/bin/sh\nexec /bin/sleep 30\n").unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let text = format!("helper={}\nlog={}\nhello={{\"want\":\"{}\"}}\n", script.display(), l.log.display(), core_version());
    assert_eq!(l.configure(&text), OK);
    let j = l.render("{}", 50, false);
    let mut lim = support::Within::new(5000);
    let pid = loop {
        let s = l.state();
        if s["state"] == "starting" {
            break s["pid"].as_i64().unwrap() as i32;
        }
        assert!(!lim.out(), "never starting: {s}");
        std::thread::sleep(Duration::from_millis(5));
    };
    assert_eq!(l.stop(), OK);
    let r = l.wait_job(j, 3000);
    assert_eq!(r.code(), "stopped", "{}", r.text);
    assert!(wait_gone(pid, 3000), "the silent helper was told to go and reaped");
    l.pump(200);
    let engine: Vec<String> = l.events.iter().filter(|e| e.json()["event"] == "engine").map(|e| e.text.clone()).collect();
    assert!(engine.is_empty(), "no started, so no stopped: {engine:?}");
    let s = l.state();
    assert_eq!(s["state"], "stopped", "{s}");
    assert!(s["pid"].is_null(), "{s}");
    assert_eq!(s["starts"], 1, "{s}");
    assert_eq!(s["crashes"], 0, "{s}");
}

/// An executable shell script `name` in the test's folder.
fn script(l: &Lib, name: &str, body: &str) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = l.dir.path().join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// Wait until the state is `starting` (a helper spawned, its hello not
/// answered); its pid.
fn wait_starting(l: &mut Lib) -> i32 {
    let mut lim = support::Within::new(5000);
    loop {
        let s = l.state();
        if s["state"] == "starting" {
            return s["pid"].as_i64().unwrap() as i32;
        }
        assert!(!lim.out(), "never starting: {s}");
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// Until the writer reads job `j`'s bytes (the state's `held`), for at most
/// 5 s: a loaded machine can take any time to get there.
fn wait_held(l: &mut Lib, j: u64) {
    let mut lim = support::Within::new(5000);
    while l.state()["held"].as_u64() != Some(j) && !lim.out() {
        std::thread::sleep(Duration::from_micros(200));
    }
}

/// A render of `d` cached by the real helper, then stopped: the frame
/// cache holds it and no helper runs. The cached frame's id.
fn cache_one(l: &mut Lib, d: &str) -> u64 {
    let r = l.ok(l.render(d, 60, true), T);
    assert_eq!(r["cached"], false, "{r}");
    let pid = l.pid();
    assert_eq!(l.stop(), OK);
    assert!(wait_gone(pid, 2000));
    frame_id(&r)
}

#[test]
fn c26_a_queued_cache_hit_is_answered_although_the_start_is_refused() {
    let mut l = Lib::open("fake", "");
    let d = r##"{"w":8,"h":8,"color":"#abcdef"}"##;
    let f1 = cache_one(&mut l, d);
    // The real helper, started half a second late with a stale want: the
    // start in progress ends refused (unavailable).
    let late = script(&l, "late-helper", &format!("sleep 0.5\nexec {BIN} \"$@\""));
    let text = format!("helper={}\nlog={}\nhello={{\"want\":\"0.0.0-wrong\",\"engine\":\"fake\"}}\n", late.display(), l.log.display());
    assert_eq!(l.configure(&text), OK);
    let slow = l.render(r##"{"w":9}"##, 60, false);
    let miss = l.render(r##"{"w":10}"##, 60, true);
    wait_starting(&mut l);
    // A cache hit sent now is answered at once, while the start goes on.
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    let hit = l.render(d, 60, true);
    let r = l.wait_job(hit, 10_000);
    let dt = t.elapsed();
    println!("C26: cache hit during a start answered in {:.2} ms", ms(dt));
    assert_eq!(r.status, OK, "{}", r.text);
    assert_eq!(r.json()["cached"], true, "{}", r.text);
    assert_eq!(frame_id(&r.json()), f1);
    support::assert_within(dt, 100.0, &mut g, "C26: a cache hit during a start");
    assert_eq!(l.state()["state"], "starting", "answered while the start was in progress");
    // The refusal fails what needs the helper, and only that.
    let rs = l.wait_job(slow, 10_000);
    assert_eq!(rs.code(), "failing", "{}", rs.text);
    assert!(rs.text.contains("version"), "{}", rs.text);
    assert_eq!(l.wait_job(miss, 10_000).code(), "failing");
    let s = l.state();
    assert_eq!(s["state"], "unavailable", "{s}");
    assert_eq!(s["starts"], 2, "{s}");
    let again = l.ok(l.render(d, 60, true), T);
    assert_eq!(again["cached"], true, "{again}");
    assert!(solid(&l.pixels(frame_id(&again)), [0xab, 0xcd, 0xef, 255]));
}

#[test]
fn c27_a_cache_hit_never_waits_for_a_hello() {
    let mut l = Lib::open("fake", "");
    let d = r##"{"w":8,"h":8,"color":"#abcdef"}"##;
    let f1 = cache_one(&mut l, d);
    // A helper that never answers the hello (the library would wait 15 s).
    let silent = script(&l, "silent-helper", "exec /bin/sleep 30");
    let text = format!("helper={}\nlog={}\nhello={{\"want\":\"x\"}}\ncrash_limit=1\n", silent.display(), l.log.display());
    assert_eq!(l.configure(&text), OK);
    let slow = l.render(r##"{"w":9}"##, 60, false);
    let pid = wait_starting(&mut l);
    l.note_pid(pid);
    for i in 0..5 {
        let t = Instant::now();
        let mut g = support::LoadGauge::start();
        let r = l.wait_job(l.render(d, 60, true), 2000);
        let dt = t.elapsed();
        assert_eq!(r.status, OK, "hit {i}: {}", r.text);
        assert_eq!(r.json()["cached"], true, "{}", r.text);
        assert_eq!(frame_id(&r.json()), f1);
        support::assert_within(dt, 100.0, &mut g, &format!("cache hit {i} while a start hangs"));
    }
    let s = l.state();
    assert_eq!(s["state"], "starting", "{s}");
    assert_eq!(s["starts"], 2, "{s}");
    assert_eq!(s["queued"], 1, "the render that started it still waits: {s}");
    // That render cancelled: done at once, the start goes on.
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    assert_eq!(l.cancel(slow), OK);
    let r = l.wait_job(slow, 2000);
    assert_eq!(r.status, CANCELLED, "{}", r.text);
    support::assert_within(t.elapsed(), 100.0, &mut g, "the cancel of a render waiting for a start");
    let s = l.state();
    assert_eq!((s["state"].as_str(), s["queued"].as_u64()), (Some("starting"), Some(0)), "{s}");
    assert_eq!(l.stop(), OK);
    assert!(wait_gone(pid, 3000), "the silent helper was told to go and reaped");
    l.pump(50);
    assert!(l.recs.iter().all(|r| r.job == 0), "nothing completes after the stop: {:?}", l.recs);
    let engine: Vec<String> = l.events.iter().filter(|e| e.json()["event"] == "engine").map(|e| e.json()["state"].to_string()).collect();
    assert_eq!(engine, ["\"started\"", "\"stopped\""], "only the first helper's events: {engine:?}");
}

#[test]
fn c28_the_crash_loop_guard_fails_only_what_needs_the_helper() {
    let mut l = Lib::open("fake", "");
    let d = r##"{"w":8,"h":8,"color":"#abcdef"}"##;
    let f1 = cache_one(&mut l, d);
    // A helper that dies in its hello: with crash_limit 1 the first death
    // pauses restarts.
    let dying = script(&l, "dying-helper", "sleep 0.4\nexit 3");
    let text = format!("helper={}\nlog={}\nhello={{\"want\":\"x\"}}\ncrash_limit=1\n", dying.display(), l.log.display());
    assert_eq!(l.configure(&text), OK);
    let slow = l.render(r##"{"w":9}"##, 60, false);
    let pid = wait_starting(&mut l);
    l.note_pid(pid);
    let other = l.render(r##"{"w":10}"##, 60, false);
    let t = Instant::now();
    let mut g = support::LoadGauge::start();
    let hit = l.render(d, 60, true);
    let r = l.wait_job(hit, 5000);
    let dt = t.elapsed();
    assert_eq!(r.status, OK, "{}", r.text);
    assert_eq!(r.json()["cached"], true, "{}", r.text);
    assert_eq!(frame_id(&r.json()), f1);
    support::assert_within(dt, 100.0, &mut g, "a cache hit while the start crashes");
    for j in [slow, other] {
        let r = l.wait_job(j, 5000);
        assert_eq!(r.code(), "failing", "{}", r.text);
        assert!(r.text.contains("crashed 1 times"), "{}", r.text);
    }
    let failing = l.wait_engine("failing", 1000);
    assert!(failing["reason"].as_str().unwrap().contains("crashed 1 times"), "{failing}");
    let s = l.state();
    assert_eq!(s["state"], "failing", "{s}");
    assert_eq!(s["crashes"], 1, "{s}");
    assert_eq!(s["starts"], 2, "{s}");
    assert!(wait_gone(pid, 2000));
    // Paused, a hit is still answered and a miss fails at once.
    let again = l.ok(l.render(d, 60, true), T);
    assert_eq!(again["cached"], true, "{again}");
    assert_eq!(l.wait_job(l.render(r##"{"w":11}"##, 60, true), 1000).code(), "failing");
    assert_eq!(l.state()["starts"], 2);
}

#[test]
fn c29_a_frame_a_reply_names_stays_until_the_reply_is_handled() {
    // Room for one 200 x 100 frame.
    let mut l = Lib::open("fake", "cache_bytes=80000\n");
    let a = r##"{"w":200,"h":100,"color":"#0000aa"}"##;
    let fa = frame_id(&l.ok(l.render(a, 200, true), T));
    l.pump(1);
    // A cache hit and a new render whose replies are not polled for a
    // while: the new frame would take the only room, but the hit's reply
    // names the cached frame.
    let hit = l.render(a, 200, true);
    let other = l.render(r##"{"w":200,"h":100,"color":"#00aa00"}"##, 200, false);
    std::thread::sleep(Duration::from_millis(300));
    let rh = l.ok(hit, T);
    assert_eq!(rh["cached"], true, "{rh}");
    assert_eq!(frame_id(&rh), fa);
    assert!(solid(&l.pixels(fa), [0, 0, 0xaa, 255]), "the hit's frame while its reply is handled");
    let ro = l.ok(other, T);
    assert!(solid(&l.pixels(frame_id(&ro)), [0, 0xaa, 0, 255]), "the new frame while its reply is handled");
    assert_eq!(l.state()["cache_bytes"], 2 * 80000, "both held, over the budget");
    // Both handled: the budget rules again from the next eviction on.
    l.pump(1);
    let rr = l.ok(l.render(r##"{"w":200,"h":100,"color":"#aa0000"}"##, 200, false), T);
    let s = l.state();
    assert_eq!(s["cache_bytes"], 80000, "only the newest, held by its reply: {s}");
    assert_eq!(l.frame(fa).unwrap_err(), ENOJOB);
    assert_eq!(l.frame(frame_id(&ro)).unwrap_err(), ENOJOB);
    assert!(solid(&l.pixels(frame_id(&rr)), [0xaa, 0, 0, 255]));
}

/// A request the library reads in place (`jnv_web_send` borrows): a
/// render the helper has when it dies is resent to the next helper from
/// the caller's own bytes, and the helper received exactly those bytes
/// (hello `"sums":true` makes it name their FNV-1a 64 in its reply).
#[test]
fn c30_a_resend_after_a_crash_reads_the_borrowed_bytes() {
    let mut l = Lib::open_hello("fake", ",\"sums\":true", "");
    l.ok(l.render("{}", 50, false), T);
    let pid = l.pid();
    let body = big_doc(r##"{"ready_ms":3000,"w":4,"h":4,"color":"#00aa00"}"##, 4 << 20, 23);
    let want = fnv1a64(&body);
    let j = l.send(WEB_RENDER, 0, 0, &head(50, 1.0), &body);
    drop(body);
    let mut lim = support::Within::new(10000);
    while !l.logged_job(jupynvim::web::proto::RENDER, j) {
        assert!(!lim.out(), "the helper never logged the render; log tail:\n{}", l.log_tail());
        l.pump(5);
    }
    unsafe { libc::kill(pid, libc::SIGKILL) };
    let r = l.ok(j, 20_000);
    assert_eq!(r["sum"], want.as_str(), "the resend carried the borrowed bytes: {r}");
    assert!(solid(&l.pixels(frame_id(&r)), [0, 0xaa, 0, 255]));
    let s = l.state();
    assert_eq!(s["starts"], 2, "{s}");
    assert_eq!(s["crashes"], 1, "{s}");
    assert_eq!(s["late_reads"], 0, "{s}");
    l.pump(100);
    assert_eq!(l.completions_of(j), 1, "one completion");
}

/// A helper this test saw, signalled by pid (SIGSTOP and SIGCONT here;
/// neither ends it, so neither makes a crash report).
fn signal_helper(l: &Lib, pid: i32, sig: i32) {
    assert!(l.pids.contains(&pid) && is_helper(pid), "pid {pid} is not one of this test's helpers");
    // SAFETY: a helper of this test, checked just above.
    unsafe { libc::kill(pid, sig) };
}

/// Wait until the library's queue is empty and `n` requests are with the
/// helper (the writer takes a request out of its queue and starts reading
/// its bytes for the send under one lock), at most 10 s.
fn wait_with_helper(l: &mut Lib, n: u64) {
    let mut lim = support::Within::new(10000);
    loop {
        let s = l.state();
        if s["queued"] == 0 && s["inflight"] == n {
            return;
        }
        assert!(!lim.out(), "never {n} in flight with nothing queued: {s}");
        l.pump(2);
    }
}

/// Wait until the helper's log holds `text` at least `n` times.
fn wait_logged(l: &mut Lib, text: &str, n: usize) {
    let mut lim = support::Within::new(10000);
    while l.log_text().matches(text).count() < n {
        assert!(!lim.out(), "the log never held {text:?} {n} times; tail:\n{}", l.log_tail());
        l.pump(5);
    }
}

fn num_of(v: &Value, key: &str) -> u64 {
    v[key].as_u64().unwrap_or_else(|| panic!("no {key} in {v}"))
}

/// Decision 36: no completion of a request is posted while the library
/// reads that request's bytes (they are the caller's, who may free them
/// once the completion is polled). A completion that comes during such a
/// read waits until it ends (`deferred` counts it; a helper reply kept
/// back meanwhile is counted in `kept`, never here), and `late_reads`
/// counts a request found completed past that rule (always 0). The bytes
/// a completion frees are overwritten with 0xA5 by the test support, so a
/// late read could only see that pattern. The writer is held in its send
/// by stopping the helper's process (SIGSTOP: its reader then takes
/// nothing), each time behind a view on a hanging document.
#[test]
fn c31_no_borrowed_bytes_are_read_after_their_completion() {
    const HANG: &str = "fake engine: hanging the main thread";
    let mut l = Lib::open_hello("fake", ",\"sums\":true", "");
    let mut hangs = 0;

    // H1: jnv_web_stop while the writer sends 32 MiB.
    l.ok(l.render("{}", 50, false), T);
    let pid = l.pid();
    let jh = l.send(WEB_VIEW_OPEN, 1, 0, &head(20, 1.0), &doc(r#"{"crash":"hang"}"#));
    hangs += 1;
    wait_logged(&mut l, HANG, hangs);
    signal_helper(&l, pid, libc::SIGSTOP);
    let jr = l.send(WEB_RENDER, 0, 0, &head(50, 1.0), &big_doc(r##"{"w":4,"h":4}"##, 32 << 20, 241));
    wait_with_helper(&mut l, 2);
    std::thread::sleep(Duration::from_millis(100));
    let d0 = num_of(&l.state(), "deferred");
    assert_eq!(l.stop(), OK);
    let rr = l.wait_job(jr, T);
    assert_eq!((rr.status, rr.code()), (ERR, "stopped".to_string()), "H1 the render: {}", rr.text);
    let rh = l.wait_job(jh, T);
    assert_eq!(rh.code(), "stopped", "H1 the hanging view: {}", rh.text);
    signal_helper(&l, pid, libc::SIGCONT);
    assert!(wait_gone(pid, 3000), "H1: the stopped helper went");
    l.pump(100);
    let s = l.state();
    println!("C31 H1: {s}");
    assert_eq!(s["late_reads"], 0, "H1: {s}");
    assert_eq!(num_of(&s, "deferred") - d0, 1, "H1: the render's completion waited for its send: {s}");
    assert_eq!((l.completions_of(jr), l.completions_of(jh)), (1, 1), "H1: one completion each");

    // H2: the helper killed while the writer sends 32 MiB: resent from the
    // caller's bytes, which the next helper receives exactly.
    l.ok(l.render("{}", 50, false), T);
    let pid = l.pid();
    let jh = l.send(WEB_VIEW_OPEN, 2, 0, &head(20, 1.0), &doc(r#"{"crash":"hang"}"#));
    hangs += 1;
    wait_logged(&mut l, HANG, hangs);
    signal_helper(&l, pid, libc::SIGSTOP);
    let big = big_doc(r##"{"w":4,"h":4,"color":"#0000aa"}"##, 32 << 20, 242);
    let want = fnv1a64(&big);
    let jr = l.send(WEB_RENDER, 0, 0, &head(50, 1.0), &big);
    drop(big);
    wait_with_helper(&mut l, 2);
    std::thread::sleep(Duration::from_millis(100));
    let d0 = num_of(&l.state(), "deferred");
    assert!(is_helper(pid));
    // SAFETY: SIGKILL of this test's helper (checked), which makes no report.
    unsafe { libc::kill(pid, libc::SIGKILL) };
    let r = l.ok(jr, 30_000);
    assert_eq!(r["sum"], want.as_str(), "H2: the resend carried the borrowed bytes: {r}");
    assert!(solid(&l.pixels(frame_id(&r)), [0, 0, 0xaa, 255]));
    let rh = l.wait_job(jh, T);
    assert_eq!(rh.code(), "crashed", "H2 the hanging view: {}", rh.text);
    l.pump(100);
    let s = l.state();
    println!("C31 H2: {s}");
    assert_eq!(s["late_reads"], 0, "H2: {s}");
    assert_eq!((s["starts"].as_u64(), s["crashes"].as_u64()), (Some(3), Some(1)), "H2: {s}");
    // Nothing completed it while it was read: the death path keeps a render
    // whose bytes are out for a resend.
    assert_eq!(num_of(&s, "deferred"), d0, "H2: {s}");
    assert!(num_of(&s, "deferred") >= 1, "{s}");
    assert_eq!((l.completions_of(jr), l.completions_of(jh)), (1, 1), "H2: one completion each");

    // H3: a 32 MiB VIEW_LOAD to a healthy view while the writer is held,
    // then the helper killed: crashed, once. The kill ends the send at once
    // and the death path runs after the helper is reaped, so whether its
    // completion came during the send (deferred) is the scheduler's choice;
    // H4 is the same load completed during its send for certain.
    l.ok(l.send(WEB_VIEW_OPEN, 3, 0, &head(20, 1.0), &doc("{}")), T);
    let pid = l.pid();
    let jh = l.send(WEB_VIEW_OPEN, 4, 0, &head(20, 1.0), &doc(r#"{"crash":"hang"}"#));
    hangs += 1;
    wait_logged(&mut l, HANG, hangs);
    signal_helper(&l, pid, libc::SIGSTOP);
    let jl = l.send(WEB_VIEW_LOAD, 3, 0, &head(20, 1.0), &big_doc("{}", 32 << 20, 243));
    wait_with_helper(&mut l, 2);
    std::thread::sleep(Duration::from_millis(100));
    let d0 = num_of(&l.state(), "deferred");
    assert!(is_helper(pid));
    // SAFETY: as above.
    unsafe { libc::kill(pid, libc::SIGKILL) };
    let rl = l.wait_job(jl, T);
    assert_eq!((rl.status, rl.code()), (ERR, "crashed".to_string()), "H3 the load: {}", rl.text);
    let rh = l.wait_job(jh, T);
    assert_eq!(rh.code(), "crashed", "H3 the hanging view: {}", rh.text);
    let lost = l.wait_event(T, |v| v["event"] == "view_lost" && v["view"] == 3).json();
    assert_eq!(lost["reason"], "engine restarted", "{lost}");
    l.pump(100);
    let s = l.state();
    println!("C31 H3: {s}");
    assert_eq!(s["late_reads"], 0, "H3: {s}");
    let d = num_of(&s, "deferred") - d0;
    assert!(d <= 1, "H3: {s}");
    println!("C31 H3: the death path came {} the send ended", if d == 1 { "before" } else { "after" });
    assert_eq!(s["crashes"], 2, "H3: {s}");
    assert_eq!((l.completions_of(jl), l.completions_of(jh)), (1, 1), "H3: one completion each");

    // H4: the same 32 MiB VIEW_LOAD while the writer is held, then
    // jnv_web_stop: stopped, once, posted after the send (a completion
    // of a request that is not a render, kept for the writer).
    l.ok(l.send(WEB_VIEW_OPEN, 5, 0, &head(20, 1.0), &doc("{}")), T);
    let pid = l.pid();
    let jh = l.send(WEB_VIEW_OPEN, 6, 0, &head(20, 1.0), &doc(r#"{"crash":"hang"}"#));
    hangs += 1;
    wait_logged(&mut l, HANG, hangs);
    signal_helper(&l, pid, libc::SIGSTOP);
    let jl = l.send(WEB_VIEW_LOAD, 5, 0, &head(20, 1.0), &big_doc("{}", 32 << 20, 244));
    wait_with_helper(&mut l, 2);
    std::thread::sleep(Duration::from_millis(100));
    let d0 = num_of(&l.state(), "deferred");
    assert_eq!(l.stop(), OK);
    let rl = l.wait_job(jl, T);
    assert_eq!((rl.status, rl.code()), (ERR, "stopped".to_string()), "H4 the load: {}", rl.text);
    let rh = l.wait_job(jh, T);
    assert_eq!(rh.code(), "stopped", "H4 the hanging view: {}", rh.text);
    let lost = l.wait_event(T, |v| v["event"] == "view_lost" && v["view"] == 5).json();
    assert_eq!(lost["reason"], "stopped", "{lost}");
    signal_helper(&l, pid, libc::SIGCONT);
    assert!(wait_gone(pid, 3000), "H4: the stopped helper went");
    l.pump(100);
    let s = l.state();
    println!("C31 H4: {s}");
    assert_eq!(s["late_reads"], 0, "H4: {s}");
    assert_eq!(num_of(&s, "deferred") - d0, 1, "H4: the load's completion waited for its send: {s}");
    assert_eq!((l.completions_of(jl), l.completions_of(jh)), (1, 1), "H4: one completion each");

    // H5: a cacheable 64 MiB render cancelled while the writer hashes it
    // (a start in progress: hello delay_ms 500). The cancel waits until the
    // state says the writer holds its bytes; one that still misses the hash
    // is no deferral, and the case is run again, at most five times.
    let text = config_text_hello(&l.log, "fake", &core_version(), ",\"sums\":true,\"delay_ms\":500", "");
    assert_eq!(l.configure(&text), OK);
    let mut inside = 0;
    for attempt in 1..=5u64 {
        if l.state()["pid"].is_i64() {
            let p = l.pid();
            assert_eq!(l.stop(), OK);
            assert!(wait_gone(p, 3000));
        }
        // Made before the start: on a busy machine making it can outlast
        // the hello's delay, and a hash after the start is another path.
        let big = big_doc("{}", 64 << 20, 250 + attempt);
        let js = l.render(&format!(r##"{{"w":{attempt},"h":3}}"##), 50, true);
        wait_starting(&mut l);
        let jb = l.send(WEB_RENDER, 0, WEB_CACHE, &head(50, 1.0), &big);
        let d0 = num_of(&l.state(), "deferred");
        wait_held(&mut l, jb);
        assert_eq!(l.cancel(jb), OK);
        let rb = l.wait_job(jb, T);
        assert_eq!(rb.status, CANCELLED, "H5 attempt {attempt}: {}", rb.text);
        let rs = l.ok(js, T);
        assert_eq!(rs["cached"], false, "{rs}");
        l.pump(100);
        let s = l.state();
        println!("C31 H5 attempt {attempt}: {s}");
        assert_eq!(s["late_reads"], 0, "H5 attempt {attempt}: {s}");
        assert_eq!((l.completions_of(jb), l.completions_of(js)), (1, 1), "H5 attempt {attempt}: one completion each");
        let d = num_of(&s, "deferred") - d0;
        assert!(d <= 1, "H5 attempt {attempt}: {s}");
        if d == 1 {
            inside = attempt;
            break;
        }
        println!("C31 H5 attempt {attempt}: the cancel came before the hash; again");
    }
    assert!(inside > 0, "H5: no cancel landed inside the hash in five attempts");
    let s = l.state();
    assert_eq!(s["late_reads"], 0, "{s}");
    println!("C31: replies kept back during a send: {}", num_of(&s, "kept"));
}

/// The other two requests that carry a document read it in place too: an
/// open view's reply and a load's reply name the FNV-1a 64 of the bytes
/// the helper received (hello `"sums":true`), which are the caller's own;
/// without `sums` (the default) no reply has a `sum`.
#[test]
fn c32_open_and_load_replies_name_the_sum_of_their_bytes() {
    let mut l = Lib::open_hello("fake", ",\"sums\":true", "");
    let open = big_doc(r##"{"w":3,"h":2,"color":"#aa0000"}"##, 1 << 20, 321);
    let want_open = fnv1a64(&open);
    let jo = l.send(WEB_VIEW_OPEN, 1, 0, &head(20, 1.0), &open);
    drop(open);
    let ro = l.ok(jo, T);
    assert_eq!(ro["sum"], want_open.as_str(), "the open's reply: {ro}");
    assert!(solid(&l.pixels(frame_id(&ro)), [0xaa, 0, 0, 255]));
    let load = big_doc(r##"{"w":3,"h":2,"color":"#00aa00"}"##, 3 << 20, 322);
    let want_load = fnv1a64(&load);
    assert_ne!(want_load, want_open);
    let jl = l.send(WEB_VIEW_LOAD, 1, 0, &head(20, 1.0), &load);
    drop(load);
    let rl = l.ok(jl, T);
    assert_eq!(rl["sum"], want_load.as_str(), "the load's reply: {rl}");
    assert!(solid(&l.pixels(frame_id(&rl)), [0, 0xaa, 0, 255]));
    let s = l.state();
    assert_eq!(s["late_reads"], 0, "{s}");
    assert_eq!((l.completions_of(jo), l.completions_of(jl)), (1, 1), "one completion each");

    // The default hello: no sum in any reply.
    let p = l.pid();
    assert_eq!(l.stop(), OK);
    assert!(wait_gone(p, 3000));
    let text = config_text_hello(&l.log, "fake", &core_version(), "", "");
    assert_eq!(l.configure(&text), OK);
    let ro = l.ok(l.send(WEB_VIEW_OPEN, 2, 0, &head(20, 1.0), &doc(r##"{"w":3,"h":2}"##)), T);
    assert!(ro.get("sum").is_none(), "no sum without the hello's sums: {ro}");
    let rl = l.ok(l.send(WEB_VIEW_LOAD, 2, 0, &head(20, 1.0), &doc(r##"{"w":3,"h":2}"##)), T);
    assert!(rl.get("sum").is_none(), "no sum without the hello's sums: {rl}");
    let rr = l.ok(l.render(r##"{"w":3,"h":2}"##, 20, false), T);
    assert!(rr.get("sum").is_none(), "no sum without the hello's sums: {rr}");
}

#[test]
fn c33_an_animating_view_keeps_the_cached_renders() {
    // A frame of fake_anim.html at scale 1 is 800 x 400 pixels; the cache
    // has room for four of them.
    let frame = 800 * 400 * 4;
    let budget = 4 * frame;
    let mut l = Lib::open("fake", &format!("cache_bytes={budget}\n"));
    let red = support::fixtures::fixture("fake_red.html");
    let render = |l: &Lib| l.send(WEB_RENDER, 0, WEB_CACHE, &head(80, 1.0), &red);
    let r1 = l.ok(render(&l), T);
    assert_eq!(r1["cached"], false, "{r1}");
    l.pump(1);
    // A live view animates, its events polled as Neovim's pump does.
    let anim = support::fixtures::fixture("fake_anim.html");
    l.ok(l.send(WEB_VIEW_OPEN, 9, 0, r#"{"width":800,"scale":1,"max_fps":30}"#, &anim), T);
    let end = Instant::now() + Duration::from_millis(1500);
    let mut g = support::LoadGauge::start();
    // The pacer waits 33 ms between frames: frames come as late as this
    // machine's timed waits (a process clamped below the default QoS, as
    // the GitHub macOS runner's jobs are, waits twice as long and more).
    let timers = support::TimerGauge::start(33);
    let mut frames = 0;
    let mut peak = 0;
    while Instant::now() < end {
        l.pump(20);
        while let Some(i) = l.recs.iter().position(|r| r.job == 0 && r.json()["event"] == "frame" && r.json()["view"] == 9) {
            l.recs.remove(i);
            frames += 1;
        }
        peak = peak.max(l.state()["cache_bytes"].as_u64().unwrap() as usize);
    }
    g.sample();
    let (tf, tsays) = timers.stop();
    // At least 20 in 1.5 s at max_fps 30, divided by the larger of the
    // load factor and the timer factor of the same 1.5 s.
    let min = (20.0 / g.factor().max(tf)).ceil() as usize;
    println!("{frames} frame events in 1.5 s at max_fps 30 (at least {min}: 20 at load factor {:.2}, {tsays})", g.factor());
    assert!(frames >= min, "{frames} frame events in 1.5 s (at least {min}: 20 at load factor {:.2}, {tsays})", g.factor());
    // The static render is still a hit, and the superseded live frames
    // left the store: it holds the render and the view's latest frame.
    let r2 = l.ok(render(&l), T);
    assert_eq!(r2["cached"], true, "the render after {frames} live frames: {r2}");
    assert_eq!(frame_id(&r2), frame_id(&r1));
    assert!(solid(&l.pixels(frame_id(&r2)), [0xf7, 0x76, 0x8e, 255]));
    let s = l.state();
    assert!(s["cache_bytes"].as_u64().unwrap() as usize <= budget + frame, "{s}");
    assert!(peak <= budget + frame, "at most the budget plus one frame all along: {peak}");
    l.ok(l.send(WEB_VIEW_CLOSE, 9, 0, "{}", b""), T);
}

/// The PNG of a frame: decoded, its size and RGBA pixels.
fn decode_png(bytes: &[u8]) -> (u32, u32, Vec<u8>) {
    assert!(bytes.starts_with(b"\x89PNG\r\n\x1a\n"), "not a PNG: {:?}", &bytes[..bytes.len().min(16)]);
    let mut r = png::Decoder::new(std::io::Cursor::new(bytes)).read_info().expect("a PNG");
    let mut px = vec![0u8; r.output_buffer_size().expect("a size")];
    let info = r.next_frame(&mut px).expect("its pixels");
    assert_eq!((info.color_type, info.bit_depth), (png::ColorType::Rgba, png::BitDepth::Eight));
    px.truncate(info.buffer_size());
    (info.width, info.height, px)
}

#[test]
fn c34_a_png_render_and_the_heads_it_refuses() {
    let mut l = Lib::open("fake", "");
    let red = support::fixtures::fixture("fake_red.html");
    // The same render as RGBA and as a PNG: the PNG's bytes are a frame of
    // the reply's size whose pixels are the RGBA render's.
    let rgba = l.ok(l.send(WEB_RENDER, 0, 0, r#"{"width":80,"scale":2}"#, &red), T);
    assert!(rgba.get("format").is_none(), "an RGBA reply is as it was: {rgba}");
    let want = l.pixels(frame_id(&rgba));
    let png_head = r#"{"width":80,"scale":2,"format":"png"}"#;
    let p1 = l.ok(l.send(WEB_RENDER, 0, WEB_CACHE, png_head, &red), T);
    assert_eq!(p1["format"], "png", "{p1}");
    assert_eq!(p1["cached"], false, "{p1}");
    assert_eq!((p1["width"].as_u64(), p1["height"].as_u64()), (Some(160), Some(40)), "{p1}");
    assert!(p1["ms"]["encode"].as_f64().is_some(), "the encode time: {p1}");
    let bytes = l.pixels(frame_id(&p1));
    assert_ne!(bytes.len(), 160 * 40 * 4, "the frame holds the PNG, not the pixels");
    let (w, h, px) = decode_png(&bytes);
    assert_eq!((w, h), (160, 40));
    assert_eq!(px, want, "the PNG's pixels are the RGBA render's");
    assert!(solid(&px, [0xf7, 0x76, 0x8e, 255]));
    // Again: a cache hit with the same PNG.
    let p2 = l.ok(l.send(WEB_RENDER, 0, WEB_CACHE, png_head, &red), T);
    assert_eq!(p2["cached"], true, "{p2}");
    assert_eq!(p2["format"], "png", "{p2}");
    assert_eq!(frame_id(&p2), frame_id(&p1));
    assert_eq!(l.pixels(frame_id(&p2)), bytes);
    assert_eq!(l.requests_logged(2), 2, "the helper saw the RGBA render and one PNG render");
    // An SVG through the fake (which runs no page script): a PNG of the
    // asked size.
    let svg = support::fixtures::fixture("svg_table.svg");
    let s1 = l.ok(l.send(WEB_RENDER, 0, 0, r#"{"width":400,"height":200,"content":"svg","format":"png"}"#, &svg), T);
    let (w, h, _) = decode_png(&l.pixels(frame_id(&s1)));
    assert_eq!((w, h, s1["css_width"].as_u64(), s1["css_height"].as_u64()), (400, 200, Some(400), Some(200)), "{s1}");

    // The heads a render, an open or a load refuses, with their messages.
    let refused = |l: &mut Lib, op: u32, view: u64, head: &str, body: &[u8], msg: &str| {
        let r = l.wait_job(l.send(op, view, 0, head, body), T);
        assert_ne!(r.status, OK, "{head} was taken: {}", r.text);
        assert_eq!(r.code(), "bad_request", "{head}: {}", r.text);
        assert_eq!(r.json()["error"], msg, "{head}: {}", r.text);
    };
    let fake = doc(r##"{"w":10,"h":10}"##);
    refused(&mut l, WEB_VIEW_OPEN, 4, r#"{"width":80,"format":"png"}"#, &fake, "format png is for static renders");
    refused(&mut l, WEB_VIEW_OPEN, 4, r#"{"width":80,"height":40,"content":"svg"}"#, &svg, "content svg is for static renders");
    refused(&mut l, WEB_RENDER, 0, r#"{"width":80,"content":"svg"}"#, &svg, "content svg needs a height");
    refused(&mut l, WEB_RENDER, 0, r#"{"width":80,"content":"pdf"}"#, &fake, "content must be html or svg, not pdf");
    refused(&mut l, WEB_RENDER, 0, r#"{"width":80,"format":"jpeg"}"#, &fake, "format must be rgba or png, not jpeg");
    refused(&mut l, WEB_RENDER, 0, r#"{"width":80,"height":40,"content":"svg","measure":"svg"}"#, &svg, "content svg sets its own measure and clip");
    refused(&mut l, WEB_RENDER, 0, r#"{"width":80,"height":40,"content":"svg","clip":"viewport"}"#, &svg, "content svg sets its own measure and clip");
    refused(&mut l, WEB_RENDER, 0, r#"{"width":80,"height":40,"content":"svg","javascript":false}"#, &svg, "content svg needs javascript");
    l.ok(l.send(WEB_VIEW_OPEN, 5, 0, &head(20, 1.0), &fake), T);
    refused(&mut l, WEB_VIEW_LOAD, 5, r#"{"width":80,"format":"png"}"#, &fake, "format png is for static renders");
    // The view is as it was: a load of its own kind still works.
    l.ok(l.send(WEB_VIEW_LOAD, 5, 0, &head(20, 1.0), &fake), T);
    l.ok(l.send(WEB_VIEW_CLOSE, 5, 0, "{}", b""), T);
}

/// The library's spawning of the helper (`jupynvim::web::spawn`): these
/// start processes, so they are here and not unit tests of the library.
mod spawn {

    use std::ffi::CString;
    use std::io;
    use std::sync::MutexGuard;
    use std::time::{Duration, Instant};

    use jupynvim::web::spawn::{reap, spawn, spawn_helper, try_reap};

    use super::support::client::TEST_LOCK;

    /// Spawning tests run one at a time with the client's, which count
    /// descriptors and start helpers.
    fn one_at_a_time() -> MutexGuard<'static, ()> {
        TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn log_path(tag: &str) -> (CString, std::path::PathBuf) {
        let p = std::env::temp_dir().join(format!("jnv-spawn-test-{}-{tag}.log", std::process::id()));
        let _ = std::fs::remove_file(&p);
        (CString::new(p.to_str().unwrap()).unwrap(), p)
    }

    #[test]
    fn a_missing_helper_is_enoent() {
        let _g = one_at_a_time();
        let e = spawn_helper(c"/nonexistent/jupynvim-web", None).map(|c| c.pid).unwrap_err();
        assert_eq!(e.raw_os_error(), Some(libc::ENOENT), "{e}");
    }

    #[test]
    fn spawn_then_reap_gives_the_exit_status() {
        let _g = one_at_a_time();
        // `true --serve` exits 0 at once.
        let c = spawn_helper(c"/usr/bin/true", None).unwrap();
        assert!(c.pid > 0);
        let st = reap(c.pid, 2000).expect("reaped");
        assert!(libc::WIFEXITED(st) && libc::WEXITSTATUS(st) == 0, "status {st:#x}");
        assert!(try_reap(c.pid).is_err(), "reaped once: no longer a child");
    }

    #[test]
    fn the_child_leads_its_own_group_and_reap_kills_it_at_the_limit() {
        let _g = one_at_a_time();
        let c = spawn(&[c"/bin/sleep", c"30"], None).unwrap();
        assert_eq!(unsafe { libc::getpgid(c.pid) }, c.pid, "its own process group");
        let t = Instant::now();
        let mut g = super::support::LoadGauge::start();
        let st = reap(c.pid, 100).expect("reaped");
        assert!(t.elapsed() >= Duration::from_millis(100), "{:?}", t.elapsed());
        super::support::assert_within(t.elapsed(), 2000.0, &mut g, "the reap of a child at its 100 ms limit");
        assert!(libc::WIFSIGNALED(st) && libc::WTERMSIG(st) == libc::SIGKILL, "status {st:#x}");
    }

    #[test]
    fn the_socket_is_fd_3_and_stderr_is_the_log() {
        let _g = one_at_a_time();
        let (log, path) = log_path("fd3");
        // fd 3 is a socket: the shell writes into it and the test reads it.
        let c = spawn(&[c"/bin/sh", c"-c", c"echo to-the-log >&2; echo on-fd-3 >&3"], Some(&log)).unwrap();
        let st = reap(c.pid, 5000).expect("reaped");
        assert!(libc::WIFEXITED(st) && libc::WEXITSTATUS(st) == 0, "status {st:#x}");
        let mut b = [0u8; 64];
        let n = unsafe { libc::read(std::os::fd::AsRawFd::as_raw_fd(&c.sock), b.as_mut_ptr() as *mut libc::c_void, 64) };
        assert_eq!(&b[..n.max(0) as usize], b"on-fd-3\n");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "to-the-log\n");
        // Appended, never truncated.
        let c = spawn(&[c"/bin/sh", c"-c", c"echo again >&2"], Some(&log)).unwrap();
        reap(c.pid, 5000).unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "to-the-log\nagain\n");
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn signals_start_unblocked_and_at_their_defaults() {
        let _g = one_at_a_time();
        // An ignored SIGUSR2 in this process and a blocked SIGUSR1 in this
        // thread must not reach the child: each kill ends the shell.
        unsafe {
            let old = libc::signal(libc::SIGUSR2, libc::SIG_IGN);
            let mut set: libc::sigset_t = std::mem::zeroed();
            let mut prev: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut set);
            libc::sigaddset(&mut set, libc::SIGUSR1);
            libc::pthread_sigmask(libc::SIG_BLOCK, &set, &mut prev);
            let a = spawn(&[c"/bin/sh", c"-c", c"kill -USR2 $$; sleep 2"], None).unwrap();
            let b = spawn(&[c"/bin/sh", c"-c", c"kill -USR1 $$; sleep 2"], None).unwrap();
            libc::pthread_sigmask(libc::SIG_SETMASK, &prev, std::ptr::null_mut());
            libc::signal(libc::SIGUSR2, old);
            let sa = reap(a.pid, 5000).unwrap();
            let sb = reap(b.pid, 5000).unwrap();
            assert!(libc::WIFSIGNALED(sa) && libc::WTERMSIG(sa) == libc::SIGUSR2, "SIGUSR2 at its default: {sa:#x}");
            assert!(libc::WIFSIGNALED(sb) && libc::WTERMSIG(sb) == libc::SIGUSR1, "SIGUSR1 unblocked: {sb:#x}");
        }
    }

    #[test]
    fn a_log_that_cannot_be_opened_is_named() {
        let _g = one_at_a_time();
        // posix_spawn's own open of a log in a missing directory fails the
        // whole spawn with a bare ENOENT, which reads like a missing helper.
        let e = spawn_helper(c"/usr/bin/true", Some(c"/nonexistent-jnv-dir/web.log")).map(|c| c.pid).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotFound, "{e}");
        let text = e.to_string();
        assert!(text.contains("log /nonexistent-jnv-dir/web.log"), "the error names the log: {text}");
        // The log is created private to the user.
        let (log, path) = log_path("mode");
        let c = spawn_helper(c"/usr/bin/true", Some(&log)).unwrap();
        reap(c.pid, 5000).unwrap();
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o077, 0, "mode {mode:o}");
        let _ = std::fs::remove_file(&path);
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn nothing_but_0_to_3_is_inherited() {
        let _g = one_at_a_time();
        let (log, path) = log_path("fds");
        // A pipe that is not close-on-exec, moved to numbers from 200 up
        // (F_DUPFD keeps it inheritable): POSIX_SPAWN_CLOEXEC_DEFAULT must
        // keep it out of the child.
        let mut p = [0i32; 2];
        assert_eq!(unsafe { libc::pipe(p.as_mut_ptr()) }, 0);
        let hi: Vec<i32> = p.iter().map(|&fd| unsafe { libc::fcntl(fd, libc::F_DUPFD, 200) }).collect();
        unsafe {
            libc::close(p[0]);
            libc::close(p[1]);
        }
        assert!(hi.iter().all(|&fd| fd >= 200), "{hi:?}");
        assert!(hi.iter().all(|&fd| unsafe { libc::fcntl(fd, libc::F_GETFD) } & libc::FD_CLOEXEC == 0), "inheritable");
        // The probe makes no redirection that saves a descriptor (a shell
        // saves one it redirects on a higher number for the time of the
        // command, and a probe would find that copy): `exec 1>&2` is
        // permanent, and `[ -e /dev/fd/N ]` is a stat. Every descriptor it
        // reports is one the child was given.
        let limit = hi.iter().max().unwrap() + 8;
        let script = CString::new(format!(
            "exec 1>&2; f=4; while [ $f -le {limit} ]; do if [ -e /dev/fd/$f ]; then echo open $f; fi; f=$((f+1)); done; \
             for f in 0 1 2 3; do [ -e /dev/fd/$f ] || echo closed $f; done; echo done"
        ))
        .unwrap();
        let c = spawn(&[c"/bin/sh", c"-c", &script], Some(&log)).unwrap();
        let st = reap(c.pid, 10_000).unwrap();
        for fd in hi {
            unsafe { libc::close(fd) };
        }
        assert!(libc::WIFEXITED(st) && libc::WEXITSTATUS(st) == 0, "status {st:#x}");
        let text = std::fs::read_to_string(&path).unwrap();
        assert_eq!(text, "done\n", "inherited: {text}");
        let _ = std::fs::remove_file(&path);
    }
}
