//! The helper against the raw wire protocol, with the fake engine: every
//! engine independent behavior of the host (hello, the render queue,
//! frames, live views, timeouts, crashes, cancel, messages, exit paths and
//! process hygiene), checked on the freshly built binary.

mod support;

use std::time::{Duration, Instant};

use serde_json::{json, Value};
use support::raw::*;
use support::{assert_within, LoadGauge};

/// A wait's length read by the load the gauge holds (`support::limit`).
fn lim(d: Duration, g: &LoadGauge) -> Duration {
    d.mul_f64(g.factor())
}

const T: Duration = Duration::from_secs(5);

fn render(h: &mut RawHelper, doc: Value, head: Value) -> u64 {
    h.request(proto::RENDER, 0, &head, &fake_doc(&doc))
}

fn is_frame_event(m: &Msg, view: u64) -> bool {
    m.op == proto::EV_FRAME && m.view == view
}

#[test]
fn p01_version_is_cores() {
    let out = run_helper(&["--version"]);
    assert!(out.status.success(), "{}", exit_desc(out.status));
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    assert_eq!(text.trim_end(), format!("jupynvim-web {}", core_version()));
    assert_eq!(env!("CARGO_PKG_VERSION"), core_version(), "core/web/Cargo.toml's version equals core's");
    assert!(out.stderr.is_empty(), "--version writes nothing to stderr");
}

#[test]
fn p02_hello_answers_engine_version_pid() {
    let mut h = RawHelper::spawn();
    let r = h.hello(&json!({ "want": core_version(), "engine": "fake" }));
    assert_eq!(r.op, proto::REPLY);
    assert_eq!(r.job, 0, "hello is job 0");
    assert_eq!(r.flags & proto::F_ERROR, 0);
    let v = head_json(&r);
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(v["engine"], "fake", "{v}");
    assert_eq!(v["version"], core_version(), "{v}");
    assert_eq!(v["pid"], h.pid, "{v}");
    assert_eq!(v["proto"], 1, "{v}");
    assert!(v["engine_version"].is_string(), "{v}");
    h.shutdown();
}

#[test]
fn p03_wrong_want_is_refused_with_exit_5() {
    let mut h = RawHelper::spawn();
    let r = h.hello(&json!({ "want": "0.0.1", "engine": "fake" }));
    let v = assert_error(&r, "version");
    assert!(v["error"].as_str().unwrap().contains("0.0.1"), "{v}");
    let st = h.wait_exit(T).expect("exits");
    assert_eq!(st.code(), Some(5), "{}", exit_desc(st));
}

/// The hello compares the whole version, a pre-release suffix included:
/// a plugin at this release without its suffix (0.5.0 for a helper at
/// 0.5.0-beta.2), or at a longer one that starts with it (0.5.0-beta.20),
/// is refused like any other.
#[test]
fn p03b_hello_wants_the_whole_version() {
    let v = core_version();
    let mut wants = vec![format!("{v}0")];
    if let Some((base, _)) = v.split_once('-') {
        wants.push(base.to_string());
    }
    for want in wants {
        let mut h = RawHelper::spawn();
        let r = h.hello(&json!({ "want": want, "engine": "fake" }));
        let e = assert_error(&r, "version");
        assert!(e["error"].as_str().unwrap().contains(&format!("{want:?}")), "{want}: {e}");
        let st = h.wait_exit(T).expect("exits");
        assert_eq!(st.code(), Some(5), "{want}: {}", exit_desc(st));
    }
}

#[test]
fn p04_first_message_must_be_hello() {
    let mut h = RawHelper::spawn();
    render(&mut h, json!({}), json!({ "width": 10 }));
    let st = h.wait_exit(T).expect("exits");
    assert_eq!(st.code(), Some(2), "{}", exit_desc(st));
    let log = h.log_text();
    assert!(log.contains("hello"), "the log says why: {log}");
}

#[test]
fn p05_render_pixels_exact_at_scale_2() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 50, "h": 10, "color": "#7aa2f7" }), json!({ "width": 80, "scale": 2, "clip": "content" }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&r.head));
    let v = head_json(&r);
    assert_eq!(v["ok"], true);
    assert_eq!(v["engine"], "fake");
    assert_eq!(v["css_height"], 10, "{v}");
    assert_eq!(v["css_width"], 50, "{v}");
    assert_eq!(v["content_width"], 50.0, "{v}");
    assert_eq!(v["content_height"], 10.0, "{v}");
    assert_eq!(v["width"], 100, "{v}");
    assert_eq!(v["height"], 20, "{v}");
    assert_eq!(v["scale"], 2.0, "{v}");
    assert_eq!(v["truncated"], false, "{v}");
    assert_eq!(v["timed_out"], false, "{v}");
    for k in ["queue", "load", "settle", "snap", "total"] {
        assert!(v["ms"][k].is_number(), "ms.{k}: {v}");
    }
    assert_eq!(r.seq, 0, "a static render is not part of a view's sequence");
    let (px, w, hh, stride) = frame_pixels(r);
    assert_eq!((w, hh, stride), (100, 20, 400));
    assert_eq!(px.len(), 100 * 20 * 4);
    assert_solid(px.as_slice(), [122, 162, 247, 255], "#7aa2f7");
    h.shutdown();
}

#[test]
fn p06_background_is_composited() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 4, "h": 3, "color": "#ff000080" }), json!({ "width": 10, "background": "#222436" }));
    let (r, _) = h.reply(job, T);
    let (px, w, hh, _) = frame_pixels(r);
    assert_eq!((w, hh), (4, 3));
    // c = c_premul + bg x (255 - a) / 255, rounded; alpha 255.
    let a = 128u32;
    let ch = |c: u32, bg: u32| (((c * a + bg * (255 - a)) as f64) / 255.0).round() as u8;
    let want = [ch(255, 0x22), ch(0, 0x24), ch(0, 0x36), 255];
    assert_eq!(want, [145, 18, 27, 255]);
    assert_solid(px.as_slice(), want, "composited");
    h.shutdown();
}

#[test]
fn p07_transparency_is_kept_without_background() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 4, "h": 3, "color": "#ff000080" }), json!({ "width": 10 }));
    let (r, _) = h.reply(job, T);
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [255, 0, 0, 128], "straight alpha");
    h.shutdown();
}

#[test]
fn p08_visible_renders_go_first() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({ "render_views": 1 }));
    let doc = |n: u32| json!({ "load_ms": 100, "w": 10 + n, "h": 5 });
    let a = render(&mut h, doc(1), json!({ "width": 40, "priority": "background" }));
    let b = render(&mut h, doc(2), json!({ "width": 40, "priority": "background" }));
    let c = render(&mut h, doc(3), json!({ "width": 40, "priority": "visible" }));
    let mut order = Vec::new();
    while order.len() < 3 {
        let m = h.expect(T);
        if m.op == proto::REPLY {
            assert_eq!(m.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&m.head));
            order.push(m.job);
        }
    }
    assert_eq!(order, vec![a, c, b], "first the running one, then visible, then the other");
    h.shutdown();
}

fn open(h: &mut RawHelper, view: u64, doc: Value, head: Value) -> (Msg, Vec<Msg>) {
    let job = h.request(proto::VIEW_OPEN, view, &head, &fake_doc(&doc));
    let (r, skipped) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "open failed: {}", String::from_utf8_lossy(&r.head));
    (r, skipped)
}

#[test]
fn p09_live_frames_only_on_change() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let (r, _) =
        open(&mut h, 5, json!({ "w": 40, "h": 10, "frames": ["#111111", "#111111", "#222222"], "frame_ms": 50 }), json!({ "width": 40 }));
    assert_eq!(r.seq, 1, "the open's frame starts the view's sequence");
    let (px, w, hh, _) = frame_pixels(r);
    assert_eq!((w, hh), (40, 10));
    assert_solid(px.as_slice(), [0x11, 0x11, 0x11, 255], "first frame");
    let mut g = LoadGauge::start();
    let got = h.collect(lim(Duration::from_millis(700), &g));
    let frames: Vec<&(Duration, Msg)> = got.iter().filter(|(_, m)| is_frame_event(m, 5)).collect();
    assert_eq!(frames.len(), 1, "one change, one frame: {:?}", got.iter().map(|(t, m)| (t, m.op)).collect::<Vec<_>>());
    let (t, m) = frames[0];
    assert_within(*t, 400.0, &mut g, "the frame of the change");
    let v = head_json(m);
    assert_eq!(v["view"], 5);
    assert_eq!(v["seq"], 2);
    assert_eq!(m.seq, 2);
    assert_eq!(v["dirty"], json!([0, 0, 40, 10]), "{v}");
    assert_eq!(v["width"], 40);
    assert_eq!(v["css_width"], 40.0);
    let m = got.into_iter().map(|(_, m)| m).find(|m| is_frame_event(m, 5)).unwrap();
    let (px, _, _, _) = frame_pixels(m);
    assert_solid(px.as_slice(), [0x22, 0x22, 0x22, 255], "changed frame");
    h.shutdown();
}

#[test]
fn p10_hidden_views_send_nothing() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 6, json!({ "w": 20, "h": 10, "frames": ["#111111", "#222222"], "frame_ms": 300 }), json!({ "width": 20 }));
    let job = h.request(proto::VIEW_VISIBLE, 6, &json!({ "visible": false }), b"");
    let (r, skipped) = h.reply(job, T);
    assert_eq!(head_json(&r)["ok"], true);
    assert!(skipped.iter().all(|m| !is_frame_event(m, 6)));
    let got = h.collect(Duration::from_millis(700));
    assert!(got.iter().all(|(_, m)| !is_frame_event(m, 6)), "no frame while hidden");
    let job = h.request(proto::VIEW_VISIBLE, 6, &json!({ "visible": true }), b"");
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let (f, _) = h.wait_for(T, |m| is_frame_event(m, 6));
    assert_within(t0.elapsed(), 500.0, &mut g, "the frame after visible");
    let (px, _, _, _) = frame_pixels(f);
    assert_solid(px.as_slice(), [0x22, 0x22, 0x22, 255], "the change made while hidden");
    let _ = job;
    h.shutdown();
}

#[test]
fn p11_fps_cap() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    // A new color every 5 ms, never one seen before, so every snapshot the
    // cap allows differs from the last frame sent and goes out. (With two
    // alternating colors a snapshot 50 ms = 10 changes after the last one
    // usually finds the same color, and the count is down to timing luck.)
    let frames: Vec<String> = (0..400u32).map(|i| format!("#{:02x}{:02x}40", i & 0xff, i >> 8)).collect();
    open(&mut h, 7, json!({ "w": 8, "h": 8, "frames": frames, "frame_ms": 5 }), json!({ "width": 8, "max_fps": 20 }));
    let got = h.collect(Duration::from_secs(1));
    let n = got.iter().filter(|(_, m)| is_frame_event(m, 7)).count();
    assert!(n <= 21, "at most max_fps + 1 frames in a second: {n}");
    assert!(n >= 5, "frames do keep coming: {n}");
    // Sequence numbers rise by one per frame sent.
    let seqs: Vec<u64> = got.iter().filter(|(_, m)| is_frame_event(m, 7)).map(|(_, m)| m.seq).collect();
    for w in seqs.windows(2) {
        assert_eq!(w[1], w[0] + 1, "{seqs:?}");
    }
    h.shutdown();
}

#[test]
fn p12_page_crash_is_resent_once() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#00ff00", "crash": "page_once" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "resent on a new view: {}", String::from_utf8_lossy(&r.head));
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0, 255, 0, 255], "the resent render");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "crash": "page" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    assert_error(&r, "crashed");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#0000ff" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0, 0, 255, 255], "the next render works");
    h.shutdown();
}

#[test]
fn p13_timeouts() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    // A page that never answers: after timeout_ms and the grace for the
    // page's own late answer, the host takes the documented fallback, the
    // full width by FALLBACK_CSS_HEIGHT (300) CSS px, never the 1 CSS px
    // viewport the content measure starts with, and reports no content size.
    let job =
        render(&mut h, json!({ "w": 10, "h": 5, "never_ready": true, "color": "#445566" }), json!({ "width": 20, "timeout_ms": 200 }));
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let (r, _) = h.reply(job, T);
    let el = t0.elapsed();
    assert_eq!(r.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&r.head));
    let v = head_json(&r);
    assert_eq!(v["timed_out"], true, "{v}");
    assert_eq!((r.width, r.height), (20, 300), "the fallback frame: {v}");
    assert_eq!((v["width"].as_u64(), v["height"].as_u64()), (Some(20), Some(300)), "{v}");
    assert_eq!((v["css_width"].as_f64(), v["css_height"].as_f64()), (Some(20.0), Some(300.0)), "{v}");
    assert!(v["content_width"].is_null() && v["content_height"].is_null(), "no measure, no content size: {v}");
    assert!(el >= Duration::from_millis(690), "waited for the timeout and the grace: {el:?}");
    assert_within(el, 1500.0, &mut g, "the fallback after the timeout and the grace");
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0x44, 0x55, 0x66, 255], "what was there is still a frame");
    // With a height, the fallback is that height.
    let job = render(
        &mut h,
        json!({ "w": 10, "h": 5, "never_ready": true }),
        json!({ "width": 20, "height": 40, "scale": 2, "timeout_ms": 200 }),
    );
    let (r, _) = h.reply(job, T);
    let v = head_json(&r);
    assert_eq!(v["timed_out"], true, "{v}");
    assert_eq!((r.width, r.height), (40, 80), "the request's height: {v}");
    assert_eq!((v["css_width"].as_f64(), v["css_height"].as_f64()), (Some(20.0), Some(40.0)), "{v}");
    assert!(v["content_width"].is_null() && v["content_height"].is_null(), "{v}");
    // A page that answers late (its own timeout) keeps its measure.
    let job = render(&mut h, json!({ "w": 10, "h": 5, "ready_ms": 1000 }), json!({ "width": 20, "timeout_ms": 200 }));
    let (r, _) = h.reply(job, T);
    let v = head_json(&r);
    assert_eq!(v["timed_out"], true, "{v}");
    assert_eq!((r.width, r.height), (10, 5), "the measured size: {v}");
    assert_eq!((v["content_width"].as_f64(), v["content_height"].as_f64()), (Some(10.0), Some(5.0)), "{v}");

    let job = render(&mut h, json!({ "w": 10, "h": 5, "load_ms": 5000 }), json!({ "width": 20, "timeout_ms": 200 }));
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let (r, _) = h.reply(job, T);
    let el = t0.elapsed();
    assert_error(&r, "timeout");
    assert_within(el, 2500.0, &mut g, "the timeout of a load that never comes");
    assert!(el >= Duration::from_millis(2100), "after timeout_ms + 2000: {el:?}");

    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#123456" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0x12, 0x34, 0x56, 255], "the next render works");
    h.shutdown();
}

#[test]
fn p14_cancel_queued_and_running() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({ "render_views": 1 }));
    let running = render(&mut h, json!({ "w": 10, "h": 5, "load_ms": 3000 }), json!({ "width": 20 }));
    let queued = render(&mut h, json!({ "w": 11, "h": 5 }), json!({ "width": 20 }));
    let c1 = h.request(proto::CANCEL, 0, &json!({ "target": queued }), b"");
    let (r, _) = h.reply(queued, T);
    assert_error(&r, "cancelled");
    let (r, _) = h.reply(c1, T);
    assert_eq!(head_json(&r)["ok"], true);
    let c2 = h.request(proto::CANCEL, 0, &json!({ "target": running }), b"");
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let mut got = std::collections::HashMap::new();
    while got.len() < 2 {
        let m = h.expect(T);
        if m.op == proto::REPLY {
            got.insert(m.job, m);
        }
    }
    assert_within(t0.elapsed(), 1000.0, &mut g, "a running job cancelled");
    assert_error(&got[&running], "cancelled");
    assert_eq!(head_json(&got[&c2])["ok"], true);
    // The slot is free again: a new render does not wait for the cancelled load.
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let job = render(&mut h, json!({ "w": 12, "h": 5, "color": "#010203" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    assert_within(t0.elapsed(), 1000.0, &mut g, "a render after the cancels");
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [1, 2, 3, 255], "after the cancels");
    h.shutdown();
}

#[test]
fn p15_eval_post_and_messages() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let doc = json!({ "w": 10, "h": 5, "message": { "hello": "world" }, "echo": true, "eval_value": { "a": 1 } });
    let (_, mut before) = open(&mut h, 9, doc, json!({ "width": 10 }));
    // The page's message after load: before or after the open's reply.
    let has_msg =
        |ms: &[Msg]| ms.iter().any(|m| m.op == proto::EV_MESSAGE && head_json(m) == json!({ "view": 9, "data": { "hello": "world" } }));
    if !has_msg(&before) {
        let (m, _) = h.wait_for(T, |m| m.op == proto::EV_MESSAGE);
        before.push(m);
    }
    assert!(has_msg(&before), "the page's message arrives as EV_MESSAGE");
    let job = h.request(proto::VIEW_EVAL, 9, &json!({}), b"1 + 1");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r), json!({ "ok": true, "value": { "a": 1 } }));
    let job = h.request(proto::VIEW_POST, 9, &json!({}), br#"{"x":[1,2,"three"]}"#);
    let (r, skipped) = h.reply(job, T);
    assert_eq!(head_json(&r)["ok"], true);
    let echoed = skipped.into_iter().find(|m| m.op == proto::EV_MESSAGE).unwrap_or_else(|| h.wait_for(T, |m| m.op == proto::EV_MESSAGE).0);
    assert_eq!(head_json(&echoed), json!({ "view": 9, "data": { "x": [1, 2, "three"] } }));
    // A post body that is not JSON is refused.
    let job = h.request(proto::VIEW_POST, 9, &json!({}), b"alert(1)");
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    h.shutdown();
}

#[test]
fn p16_exit_on_eof_and_on_sigterm() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 3, json!({ "w": 10, "h": 5 }), json!({ "width": 10 }));
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    h.close_sock();
    let st = h.wait_exit(lim(Duration::from_millis(500), &g)).unwrap_or_else(|| panic!("no exit 500 ms (load factor {:.2}) after EOF\n{}", g.factor(), h.log_text()));
    assert_eq!(st.code(), Some(0), "{}", exit_desc(st));
    assert_within(t0.elapsed(), 500.0, &mut g, "the exit on EOF");

    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 10, "h": 5, "load_ms": 5000 }), json!({ "width": 10 }));
    let _ = job;
    std::thread::sleep(Duration::from_millis(50));
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    h.signal(libc::SIGTERM);
    let st = h.wait_exit(lim(Duration::from_millis(500), &g)).unwrap_or_else(|| panic!("no exit 500 ms (load factor {:.2}) after SIGTERM\n{}", g.factor(), h.log_text()));
    assert_eq!(st.code(), Some(0), "{}", exit_desc(st));
    assert_within(t0.elapsed(), 500.0, &mut g, "the exit on SIGTERM");
    assert!(h.log_text().contains("SIGTERM"), "{}", h.log_text());
}

#[test]
fn p17_a_stray_inherited_fd_is_closed() {
    let o = Spawn {
        extra_fd: Some(Box::new(|| {
            let mut p = [0i32; 2];
            // SAFETY: pipe into a 2-int array; both ends are made
            // close-on-exec at once, under the spawn lock.
            unsafe {
                assert_eq!(libc::pipe(p.as_mut_ptr()), 0);
                libc::fcntl(p[0], libc::F_SETFD, libc::FD_CLOEXEC);
                libc::fcntl(p[1], libc::F_SETFD, libc::FD_CLOEXEC);
                (owned(p[1]), 7, owned(p[0]))
            }
        })),
        ..Spawn::default()
    };
    let mut h = RawHelper::spawn_with(o);
    h.hello_fake(json!({}));
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    let v = head_json(&r);
    let fds: Vec<i64> = v["fds"].as_array().expect("fds").iter().map(|x| x.as_i64().unwrap()).collect();
    assert!(fds.contains(&3), "the socket is open: {fds:?}");
    assert!(!fds.contains(&7), "the inherited fd 7 was closed: {fds:?}");
    // Every write end is gone: the read end sees EOF.
    let rd = h.kept_fd.take().unwrap();
    use std::os::fd::AsRawFd;
    let mut p = libc::pollfd { fd: rd.as_raw_fd(), events: libc::POLLIN, revents: 0 };
    // SAFETY: one valid pollfd.
    let rc = unsafe { libc::poll(&mut p, 1, 2000) };
    assert_eq!(rc, 1, "the read end is readable (EOF)");
    let mut b = [0u8; 8];
    // SAFETY: read into a live buffer.
    let n = unsafe { libc::read(rd.as_raw_fd(), b.as_mut_ptr() as *mut libc::c_void, b.len()) };
    assert_eq!(n, 0, "EOF: no writer is left");
    h.shutdown();
}

#[test]
fn p18_stdout_stays_empty() {
    let mut h =
        RawHelper::spawn_with(Spawn { stdout_pipe: true, env: vec![("JUPYNVIM_WEB_LOG".into(), "debug".into())], ..Spawn::default() });
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 10, "h": 5 }), json!({ "width": 10 }));
    h.reply(job, T);
    open(&mut h, 4, json!({ "w": 10, "h": 5, "message": "hi" }), json!({ "width": 10 }));
    let job = h.request(proto::VIEW_EVAL, 4, &json!({}), b"x");
    h.reply(job, T);
    h.shutdown();
    let out = h.read_stdout();
    assert!(out.is_empty(), "the helper wrote {} bytes to stdout: {:?}", out.len(), String::from_utf8_lossy(&out));
    assert!(h.log_text().contains("DEBUG"), "debug logging went to stderr");
}

#[test]
fn p19_oversize_header_exits_2() {
    let header = |len: u32| {
        let mut b = proto::encode_header(&Msg { op: proto::RENDER, job: 1, ..Msg::default() });
        b[0..4].copy_from_slice(&len.to_le_bytes());
        b
    };
    // After a hello.
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    h.send_raw(&header(proto::MAX_LEN + 1));
    let st = h.wait_exit(T).expect("exits");
    assert_eq!(st.code(), Some(2), "{}", exit_desc(st));
    let log = h.log_text();
    assert!(!log.contains("panicked"), "{log}");
    assert!(log.contains("protocol"), "the log says why: {log}");
    // As the first message.
    let mut h = RawHelper::spawn();
    h.send_raw(&header(u32::MAX));
    let st = h.wait_exit(T).expect("exits");
    assert_eq!(st.code(), Some(2), "{}", exit_desc(st));
    assert!(!h.log_text().contains("panicked"), "{}", h.log_text());
}

#[test]
fn p20_ping_and_debug() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = h.request(proto::PING, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r), json!({ "ok": true, "pid": h.pid }));
    open(&mut h, 2, json!({ "w": 10, "h": 5 }), json!({ "width": 10 }));
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    let v = head_json(&r);
    assert_eq!(v["views"], 1, "{v}");
    assert_eq!(v["queue"], 0, "{v}");
    assert!(v["pids"].is_array(), "{v}");
    let fds: Vec<i64> = v["fds"].as_array().unwrap().iter().map(|x| x.as_i64().unwrap()).collect();
    assert!(fds.contains(&0) && fds.contains(&1) && fds.contains(&2) && fds.contains(&3), "{fds:?}");
    h.shutdown();
}

#[test]
fn p21_resize_and_capture() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let (r, _) = open(&mut h, 8, json!({ "w": 40, "h": 10, "color": "#00ff00" }), json!({ "width": 40 }));
    assert_eq!((r.width, r.height), (40, 10));
    let job = h.request(proto::VIEW_RESIZE, 8, &json!({ "width": 60, "height": 30, "scale": 2 }), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&r.head));
    assert_eq!(r.seq, 2, "a resize frame becomes the view's last frame");
    let v = head_json(&r);
    assert_eq!((v["width"].as_u64(), v["height"].as_u64()), (Some(120), Some(60)), "{v}");
    let (px, w, hh, _) = frame_pixels(r);
    assert_eq!((w, hh), (120, 60));
    assert_solid(px.as_slice(), [0, 255, 0, 255], "resized");
    let job = h.request(proto::VIEW_CAPTURE, 8, &json!({ "clip": [10, 5, 20, 10] }), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(r.seq, 0, "a capture is not part of the view's sequence");
    let (px, w, hh, _) = frame_pixels(r);
    assert_eq!((w, hh), (40, 20), "the clip times the scale");
    assert_solid(px.as_slice(), [0, 255, 0, 255], "captured");
    let job = h.request(proto::VIEW_CAPTURE, 8, &json!({ "clip": [50, 0, 20, 10] }), b"");
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    // No live frame came out of any of this: nothing changed.
    let got = h.collect(Duration::from_millis(200));
    assert!(got.iter().all(|(_, m)| !is_frame_event(m, 8)));
    h.shutdown();
}

#[test]
fn p22_input_is_forwarded_in_order() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 11, json!({ "w": 30, "h": 10 }), json!({ "width": 30 }));
    let click = json!({ "type": "click", "x": 10.5, "y": 5, "button": 0, "clicks": 1, "mods": ["shift"] });
    let key = json!({ "type": "keydown", "key": "a", "code": "KeyA", "mods": ["ctrl", "alt"] });
    let text = json!({ "type": "text", "text": "hi" });
    for ev in [&click, &key, &text] {
        let job = h.request(proto::VIEW_INPUT, 11, &json!({ "event": ev }), b"");
        let (r, _) = h.reply(job, T);
        assert_eq!(head_json(&r)["ok"], true);
    }
    let job = h.request(proto::VIEW_EVAL, 11, &json!({}), b"jupynvim.inputs");
    let (r, _) = h.reply(job, T);
    let v = head_json(&r);
    let inputs = v["value"]["inputs"].as_array().unwrap_or_else(|| panic!("{v}"));
    // First the focus the click gave the new live view (the host's focus
    // rule), then the events as sent.
    assert_eq!(inputs.len(), 4, "{v}");
    assert_eq!(inputs[0]["type"], "focus");
    assert_eq!(inputs[1]["type"], "click");
    assert_eq!(inputs[1]["x"], 10.5);
    assert_eq!(inputs[1]["clicks"], 1);
    assert_eq!(inputs[1]["mods"], json!(["shift"]));
    assert_eq!(inputs[2]["type"], "keydown");
    assert_eq!(inputs[2]["key"], "a");
    assert_eq!(inputs[2]["code"], "KeyA");
    assert_eq!(inputs[2]["mods"], json!(["ctrl", "alt"]));
    assert_eq!(inputs[3]["type"], "text");
    assert_eq!(inputs[3]["text"], "hi");
    // A malformed event is refused.
    let job = h.request(proto::VIEW_INPUT, 11, &json!({ "event": { "type": "teleport" } }), b"");
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    h.shutdown();
}

#[test]
fn p23_bad_requests_are_answered_not_fatal() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = h.request(99, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    let job = h.job();
    h.send(&Msg { op: proto::RENDER, job, head: b"{not json".to_vec(), ..Msg::default() }).unwrap();
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    let job = render(&mut h, json!({}), json!({ "scale": 2 }));
    let (r, _) = h.reply(job, T);
    let v = assert_error(&r, "bad_request");
    assert!(v["error"].as_str().unwrap().contains("width"), "{v}");
    let job = render(&mut h, json!({}), json!({ "width": 6000, "scale": 2 }));
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    let job = h.request(proto::VIEW_EVAL, 1234, &json!({}), b"1");
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    open(&mut h, 1, json!({ "w": 5, "h": 5 }), json!({ "width": 5 }));
    let job = h.request(proto::VIEW_OPEN, 1, &json!({ "width": 5 }), &fake_doc(&json!({})));
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    let job = h.request(proto::PING, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r)["ok"], true, "still serving");
    h.shutdown();
}

#[test]
fn p24_a_large_log_is_rotated_at_start() {
    let dir = TempDir::new("rot");
    let log = dir.path().join("web.log");
    std::fs::write(&log, vec![b'x'; 6 << 20]).unwrap();
    let mut h = RawHelper::spawn_with(Spawn { log: Some(log.clone()), ..Spawn::default() });
    h.hello_fake(json!({}));
    h.shutdown();
    let old = dir.path().join("web.log.1");
    assert_eq!(std::fs::metadata(&old).expect("web.log.1").len(), 6 << 20, "the old log moved aside");
    let new = std::fs::read_to_string(&log).unwrap();
    assert!(new.len() < 1 << 20, "a fresh log");
    assert!(new.contains("jupynvim-web"), "the helper writes to the fresh log: {new}");
}

#[test]
fn p25_eval_errors_and_close() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 12, json!({ "w": 5, "h": 5 }), json!({ "width": 5 }));
    let job = h.request(proto::VIEW_EVAL, 12, &json!({}), b"throw boom");
    let (r, _) = h.reply(job, T);
    let v = assert_error(&r, "script");
    assert!(v["error"].as_str().unwrap().contains("boom"), "{v}");
    let job = h.request(proto::VIEW_CLOSE, 12, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r)["ok"], true);
    let job = h.request(proto::VIEW_EVAL, 12, &json!({}), b"1");
    let (r, _) = h.reply(job, T);
    assert_error(&r, "bad_request");
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r)["views"], 0);
    h.shutdown();
}

#[test]
fn p26_pipelined_requests_after_hello_are_served() {
    let mut h = RawHelper::spawn();
    let hello =
        Msg { op: proto::HELLO, head: json!({ "want": core_version(), "engine": "fake" }).to_string().into_bytes(), ..Msg::default() };
    let r1 = Msg {
        op: proto::RENDER,
        job: 41,
        head: br#"{"width":6}"#.to_vec(),
        body: fake_doc(&json!({ "w": 6, "h": 2, "color": "#ffffff" })),
        ..Msg::default()
    };
    let r2 = Msg { op: proto::PING, job: 42, head: b"{}".to_vec(), ..Msg::default() };
    // All three in one write: the helper keeps what came after the hello.
    let mut all = Vec::new();
    for m in [&hello, &r1, &r2] {
        all.extend_from_slice(&proto::encode_header(m));
        all.extend_from_slice(&m.head);
        all.extend_from_slice(&m.body);
    }
    h.send_raw(&all);
    let first = h.expect(T);
    assert_eq!((first.op, first.job), (proto::REPLY, 0), "the hello's reply comes first");
    let (r, skipped) = h.reply(41, T);
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [255, 255, 255, 255], "pipelined render");
    // The ping is answered at once, so its reply may come first.
    if !skipped.iter().any(|m| m.op == proto::REPLY && m.job == 42) {
        h.reply(42, T);
    }
    h.shutdown();
}

#[test]
fn p27_live_view_crash_is_lost_and_others_survive() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 20, json!({ "w": 5, "h": 5, "color": "#ffffff" }), json!({ "width": 5 }));
    // A view whose document crashes on load: the open fails.
    let job = h.request(proto::VIEW_OPEN, 21, &json!({ "width": 5 }), &fake_doc(&json!({ "crash": "page" })));
    let (r, _) = h.reply(job, T);
    assert_error(&r, "crashed");
    // Loading a crashing document into an open view loses it.
    let job = h.request(proto::VIEW_LOAD, 20, &json!({ "width": 5 }), &fake_doc(&json!({ "crash": "page" })));
    let (r, skipped) = h.reply(job, T);
    assert_error(&r, "crashed");
    let lost =
        skipped.into_iter().find(|m| m.op == proto::EV_VIEW_LOST).unwrap_or_else(|| h.wait_for(T, |m| m.op == proto::EV_VIEW_LOST).0);
    assert_eq!(head_json(&lost), json!({ "view": 20, "reason": "page crashed" }));
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r)["views"], 0);
    // A new view loads fine after.
    let (r, _) = open(&mut h, 22, json!({ "w": 5, "h": 5, "color": "#ff0000" }), json!({ "width": 5 }));
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [255, 0, 0, 255], "new view");
    h.shutdown();
}

#[test]
fn p28_view_load_replaces_the_document() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 30, json!({ "w": 5, "h": 5, "color": "#ff0000" }), json!({ "width": 5 }));
    let job = h.request(
        proto::VIEW_LOAD,
        30,
        &json!({ "width": 5 }),
        &fake_doc(&json!({ "w": 5, "h": 5, "color": "#0000ff", "frames": ["#0000ff", "#00ff00"], "frame_ms": 50 })),
    );
    let (r, _) = h.reply(job, T);
    assert_eq!(r.seq, 2);
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0, 0, 255, 255], "the new document");
    // The new document is live too.
    let (f, _) = h.wait_for(T, |m| is_frame_event(m, 30));
    assert_eq!(f.seq, 3);
    let (px, _, _, _) = frame_pixels(f);
    assert_solid(px.as_slice(), [0, 255, 0, 255], "live after load");
    h.shutdown();
}

/// Helper-level timings of the fake engine (the library's own B5 and B6
/// measurements come with the client and the timing harness). The numbers
/// go to stderr (`--nocapture` shows them); the bounds only catch a gross
/// regression and leave room for a loaded machine.
#[test]
fn p29_fake_render_timing() {
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let started = t0.elapsed();
    let job = render(&mut h, json!({ "w": 400, "h": 40 }), json!({ "width": 400, "scale": 2 }));
    h.reply(job, T);
    let first = t0.elapsed();
    let mut warm = Vec::new();
    for i in 0..50 {
        let t = Instant::now();
        let job = render(&mut h, json!({ "w": 800, "h": 30 + i % 3 }), json!({ "width": 800, "scale": 2 }));
        let (r, _) = h.reply(job, T);
        warm.push(t.elapsed());
        assert!(r.fd.is_some());
    }
    warm.sort();
    let (p50, p95) = (warm[warm.len() / 2], warm[warm.len() * 95 / 100]);
    eprintln!("fake timing: start+hello {started:?}, first render incl. start {first:?}, warm p50 {p50:?} p95 {p95:?}");
    assert_within(first, 2000.0, &mut g, "the fake's first render with its start");
    assert_within(p95, 200.0, &mut g, "the fake's warm render p95");
    h.shutdown();
}

/// The page's own late `ready` (it measured, then said it timed out) comes
/// at the same moment as `timeout_ms`; the host waits a grace period for
/// it, so the frame is the measured size every time, never the fallback.
#[test]
fn p30_a_timed_out_ready_always_keeps_its_measure() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let mut got = Vec::new();
    for _ in 0..20 {
        let job =
            render(&mut h, json!({ "w": 10, "h": 5, "ready_ms": 1000, "color": "#336699" }), json!({ "width": 20, "timeout_ms": 200 }));
        let (r, _) = h.reply(job, T);
        assert_eq!(r.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&r.head));
        let v = head_json(&r);
        got.push((r.width, r.height, v["timed_out"].clone(), v["content_width"].clone(), v["content_height"].clone()));
    }
    for (i, g) in got.iter().enumerate() {
        assert_eq!(*g, (10, 5, json!(true), json!(10.0), json!(5.0)), "run {i} of {got:?}");
    }
    h.shutdown();
}

/// No EV_FRAME of a view follows the reply to its `visible: false`, even
/// when a snapshot of it was in flight at that moment (frames change every
/// millisecond and the fps cap is 240, so one usually is).
#[test]
fn p31_no_frame_after_a_hide_is_answered() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let frames: Vec<&str> = (0..12_000).map(|i| if i % 2 == 0 { "#000000" } else { "#ffffff" }).collect();
    open(
        &mut h,
        7,
        json!({ "w": 400, "h": 300, "frames": frames, "frame_ms": 1 }),
        json!({ "width": 400, "height": 300, "scale": 2, "max_fps": 240, "clip": "viewport" }),
    );
    let mut late = Vec::new();
    let mut flowing = 0;
    for round in 0..40u64 {
        // Frames are flowing right before every hide: one has just come.
        h.wait_for(T, |m| is_frame_event(m, 7));
        flowing += 1;
        let flow = h.collect(Duration::from_millis(3 + (round % 5) * 3));
        flowing += flow.iter().filter(|(_, m)| is_frame_event(m, 7)).count();
        drop(flow);
        let job = h.request(proto::VIEW_VISIBLE, 7, &json!({ "visible": false }), b"");
        let (r, _) = h.reply(job, T);
        assert_eq!(head_json(&r)["ok"], true);
        let after = h.collect(Duration::from_millis(40));
        let n = after.iter().filter(|(_, m)| is_frame_event(m, 7)).count();
        if n > 0 {
            late.push((round, n));
        }
        let job = h.request(proto::VIEW_VISIBLE, 7, &json!({ "visible": true }), b"");
        h.reply(job, T);
    }
    eprintln!("p31: {flowing} frames while visible over 40 rounds; late after a hide: {late:?}");
    assert!(flowing >= 40, "frames flowed while visible: {flowing}");
    assert!(late.is_empty(), "EV_FRAMEs after the reply to visible false, as (round, count): {late:?}");
    h.shutdown();
}

/// While frames flow, rapid resizes: every frame's pixel size is its own
/// head's CSS size times the scale, for the resize replies and for every
/// EV_FRAME (a snapshot taken before a resize is never sent after it).
#[test]
fn p32_live_frames_always_match_their_own_size() {
    /// What the test has seen so far.
    #[derive(Default)]
    struct Seen {
        events: usize,
        replies: usize,
        /// EV_FRAMEs per view since the last checkpoint.
        since: std::collections::HashMap<u64, usize>,
        pending: std::collections::HashSet<u64>,
        bad: Vec<String>,
    }
    let scales = [(8u64, 1.0f64), (9u64, 2.0f64)];
    let scale_of = |view: u64| scales.iter().find(|(v, _)| *v == view).map(|(_, s)| *s).unwrap();
    let check = |m: &Msg, seen: &mut Seen| {
        let v = head_json(m);
        let s = scale_of(m.view);
        let (cw, ch) = (v["css_width"].as_f64().unwrap(), v["css_height"].as_f64().unwrap());
        let want = ((cw * s).round() as u32, (ch * s).round() as u32);
        if (m.width, m.height) != want || v["width"].as_u64() != Some(m.width as u64) || v["height"].as_u64() != Some(m.height as u64) {
            seen.bad.push(format!("op {} view {} seq {}: {}x{} px for css {cw}x{ch} at scale {s}", m.op, m.view, m.seq, m.width, m.height));
        }
        assert_eq!(m.stride, m.width * 4);
    };
    let handle = |m: Msg, seen: &mut Seen| {
        if m.op == proto::EV_FRAME {
            seen.events += 1;
            *seen.since.entry(m.view).or_default() += 1;
            check(&m, seen);
        } else if m.op == proto::REPLY && seen.pending.remove(&m.job) {
            seen.replies += 1;
            assert_eq!(m.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&m.head));
            check(&m, seen);
        }
    };
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let frames: Vec<&str> = (0..8000).map(|i| if i % 2 == 0 { "#000000" } else { "#ffffff" }).collect();
    for (view, scale) in scales {
        open(
            &mut h,
            view,
            json!({ "w": 20, "h": 10, "frames": frames, "frame_ms": 1 }),
            json!({ "width": 20, "scale": scale, "max_fps": 240 }),
        );
    }
    let mut seen = Seen::default();
    for k in 1..=300u64 {
        for (view, scale) in scales {
            let head = json!({ "width": 20 + k % 7, "height": 10 + k % 5, "scale": scale });
            seen.pending.insert(h.request(proto::VIEW_RESIZE, view, &head, b""));
        }
        for (_, m) in h.collect(Duration::from_millis(2)) {
            handle(m, &mut seen);
        }
        // Every 50 resizes, frames of both views have flowed meanwhile.
        if k % 50 == 0 {
            for (view, _) in scales {
                while seen.since.get(&view).copied().unwrap_or(0) == 0 {
                    let m = h.expect(T);
                    handle(m, &mut seen);
                }
                seen.since.insert(view, 0);
            }
        }
    }
    let end = Instant::now() + T;
    while !seen.pending.is_empty() && Instant::now() < end {
        let m = h.expect(T);
        handle(m, &mut seen);
    }
    assert!(seen.pending.is_empty(), "every resize was answered");
    for (_, m) in h.collect(Duration::from_millis(100)) {
        handle(m, &mut seen);
    }
    let (events, replies, bad) = (seen.events, seen.replies, &seen.bad);
    eprintln!("p32: {events} EV_FRAMEs and {replies} resize replies; {} do not match their head", bad.len());
    assert_eq!(replies, 600);
    assert!(events >= 12, "frames flowed during the resizes: {events}");
    assert!(
        bad.is_empty(),
        "{} of {events} EV_FRAMEs and {replies} replies do not match their head: {:?}",
        bad.len(),
        &bad[..bad.len().min(8)]
    );
    h.shutdown();
}

/// The number of host timers DEBUG reports, once DEBUG's `timer_faults`
/// is checked empty: no timer its owner (a job, a live view, an eval) no
/// longer holds, and no key an owner holds that no timer has. That holds
/// at every call, whatever the load.
fn timers(h: &mut RawHelper) -> u64 {
    timers_seen(h).0
}

/// [`timers`], with the messages that came before DEBUG's answer.
fn timers_seen(h: &mut RawHelper) -> (u64, Vec<Msg>) {
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, seen) = h.reply(job, T);
    let v = head_json(&r);
    let n = v["timers"].as_u64().unwrap_or_else(|| panic!("DEBUG reports its timers: {v}"));
    let faults = v["timer_faults"].as_array().unwrap_or_else(|| panic!("DEBUG reports its timer faults: {v}"));
    assert!(faults.is_empty(), "timer faults {faults:?} with {n} timers");
    (n, seen)
}

/// Once the work is done no timer is left, so the helper sleeps until the
/// next input: a job's timers end with the job, a live snapshot's limit
/// with the snapshot, an eval's timeout with its answer, the fps cap's
/// timer when it fires; and no timer or key is ever left behind meanwhile.
#[test]
fn p33_no_timer_is_left_once_idle() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    assert_eq!(timers(&mut h), 0, "none at start");
    let job = render(&mut h, json!({ "w": 10, "h": 5 }), json!({ "width": 20 }));
    h.reply(job, T);
    assert_eq!(timers(&mut h), 0, "after a render with the default 10 s timeout");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "ready_ms": 1000 }), json!({ "width": 20, "timeout_ms": 100 }));
    h.reply(job, T);
    assert_eq!(timers(&mut h), 0, "after a render the page answered late");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "never_ready": true }), json!({ "width": 20, "timeout_ms": 100 }));
    h.reply(job, T);
    assert_eq!(timers(&mut h), 0, "after a render the page never answered");
    // Changes 30 ms apart under a cap of 5 frames a second: a later one
    // waits for the cap's timer. The last change is #333333.
    let end = Instant::now() + T;
    let doc = json!({ "w": 10, "h": 5, "frames": ["#111111", "#222222", "#333333"], "frame_ms": 30 });
    let (_, mut seen) = open(&mut h, 3, doc, json!({ "width": 10, "max_fps": 5 }));
    let mut last = false;
    let look = |ms: Vec<Msg>, last: &mut bool| {
        for m in ms.into_iter().filter(|m| is_frame_event(m, 3)) {
            let (px, _, _, _) = frame_pixels(m);
            *last |= px.as_slice()[..4] == [0x33, 0x33, 0x33, 255];
        }
    };
    let job = h.request(proto::VIEW_EVAL, 3, &json!({}), b"1");
    seen.extend(h.reply(job, T).1);
    let job = h.request(proto::VIEW_INPUT, 3, &json!({ "event": { "type": "click", "x": 1, "y": 1 } }), b"");
    seen.extend(h.reply(job, T).1);
    look(seen, &mut last);
    while !last {
        let (f, skipped) = h.wait_for(end.saturating_duration_since(Instant::now()), |m| is_frame_event(m, 3));
        look(skipped, &mut last);
        look(vec![f], &mut last);
        let (_, seen) = timers_seen(&mut h);
        look(seen, &mut last);
    }
    // Then every 20 ms until none is left.
    let mut n = timers(&mut h);
    while n != 0 && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(20));
        n = timers(&mut h);
    }
    assert_eq!(n, 0, "an idle live view keeps no timer (within {T:?} of its open)");
    h.shutdown();
}

/// A socket handed over with O_NONBLOCK set is served like a blocking one.
#[test]
fn p34_a_nonblocking_socket_is_served() {
    let mut h = RawHelper::spawn_with(Spawn { nonblocking: true, ..Spawn::default() });
    h.hello_fake(json!({}));
    // The reader waits with nothing to read for a while first.
    std::thread::sleep(Duration::from_millis(100));
    let job = render(&mut h, json!({ "w": 6, "h": 2, "color": "#ffffff" }), json!({ "width": 6 }));
    let (r, _) = h.reply(job, T);
    let (px, w, hh, _) = frame_pixels(r);
    assert_eq!((w, hh), (6, 2));
    assert_solid(px.as_slice(), [255, 255, 255, 255], "served over a nonblocking socket");
    h.shutdown();
}

/// A view whose VIEW_LOAD fails is lost with the reason: `cancelled` when
/// the load was cancelled, `timeout` when it hit the hard timeout.
#[test]
fn p35_view_lost_reasons_of_a_failed_load() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 40, json!({ "w": 5, "h": 5 }), json!({ "width": 5 }));
    let load = h.request(proto::VIEW_LOAD, 40, &json!({ "width": 5 }), &fake_doc(&json!({ "load_ms": 3000 })));
    let cancel = h.request(proto::CANCEL, 0, &json!({ "target": load }), b"");
    let (r, mut seen) = h.reply(load, T);
    assert_error(&r, "cancelled");
    let (r, more) = h.reply(cancel, T);
    seen.extend(more);
    assert_eq!(head_json(&r), json!({ "ok": true, "found": true }));
    let lost = seen.into_iter().find(|m| m.op == proto::EV_VIEW_LOST).unwrap_or_else(|| h.wait_for(T, |m| m.op == proto::EV_VIEW_LOST).0);
    assert_eq!(head_json(&lost), json!({ "view": 40, "reason": "cancelled" }));

    open(&mut h, 41, json!({ "w": 5, "h": 5 }), json!({ "width": 5 }));
    let load = h.request(proto::VIEW_LOAD, 41, &json!({ "width": 5, "timeout_ms": 100 }), &fake_doc(&json!({ "load_ms": 5000 })));
    let (r, seen) = h.reply(load, T);
    assert_error(&r, "timeout");
    let lost = seen.into_iter().find(|m| m.op == proto::EV_VIEW_LOST).unwrap_or_else(|| h.wait_for(T, |m| m.op == proto::EV_VIEW_LOST).0);
    assert_eq!(head_json(&lost), json!({ "view": 41, "reason": "timeout" }));
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r)["views"], 0);
    h.shutdown();
}

/// Lines of the pid log never merge, even when many writers append at once
/// (the test processes of one run share the log): one write per line.
#[test]
fn pid_log_lines_never_merge() {
    let dir = TempDir::new("pidlog");
    let path = dir.path().join("pids.log");
    let threads: Vec<_> = (0..8u32)
        .map(|t| {
            let p = path.clone();
            std::thread::spawn(move || {
                for i in 0..500u32 {
                    append_pid_line(&p, 100_000 + t * 1000 + i).expect("append");
                }
            })
        })
        .collect();
    for t in threads {
        t.join().unwrap();
    }
    let text = std::fs::read_to_string(&path).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    let bad: Vec<&&str> = lines.iter().filter(|l| l.len() != 6 || l.parse::<u32>().is_err()).collect();
    assert!(bad.is_empty(), "{} merged or broken lines of {}: {:?}", bad.len(), lines.len(), &bad[..bad.len().min(5)]);
    assert_eq!(lines.len(), 8 * 500);
}

/// A page whose script hangs right after load (no `ready`, no `painted`):
/// the hard deadline runs from the job's start for every phase together,
/// so the render fails `timeout` at `timeout_ms + 2000`, and the next one
/// works on a new view. (The shape of the engine suite's `hang.html`.)
#[test]
fn p36_a_page_stuck_after_load_fails_at_the_hard_deadline() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({ "render_views": 1 }));
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let job = render(&mut h, json!({ "w": 10, "h": 5, "stuck": true }), json!({ "width": 20, "timeout_ms": 1000 }));
    let (r, _) = h.reply(job, T);
    let el = t0.elapsed();
    let v = assert_error(&r, "timeout");
    assert!(el >= Duration::from_millis(2950), "not before timeout_ms + 2000: {el:?} {v}");
    assert_within(el, 3500.0, &mut g, "a stuck page's timeout at timeout_ms + 2000 from the load, not per phase");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#0a0b0c" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [10, 11, 12, 255], "the next render works");
    // An open of a page stuck after load: the same deadline, from the
    // open's load (the resize and capture deadline is p42's).
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let job =
        h.request(proto::VIEW_OPEN, 50, &json!({ "width": 10, "timeout_ms": 200 }), &fake_doc(&json!({ "w": 10, "h": 5, "stuck": true })));
    let (r, _) = h.reply(job, T);
    let el = t0.elapsed();
    assert_error(&r, "timeout");
    assert!(el >= Duration::from_millis(2150), "at timeout_ms + 2000 from the open: {el:?}");
    assert_within(el, 2700.0, &mut g, "a stuck open's timeout at timeout_ms + 2000 from the open");
    h.shutdown();
}

/// A PING is answered: the helper still serves. Returns what came
/// before the answer.
fn ping(h: &mut RawHelper, what: &str) -> Vec<Msg> {
    let job = h.request(proto::PING, 0, &json!({}), b"");
    let (r, seen) = h.reply(job, T);
    assert_eq!(head_json(&r), json!({ "ok": true, "pid": h.pid }), "{what}");
    seen
}

/// The largest head an error reply may have: its text is cut well below
/// the protocol's 4 MiB head limit.
const SMALL_HEAD: usize = 64 << 10;

/// No single reply can silence the helper: an eval whose value would make
/// the reply's head above the 4 MiB limit fails `script`, with a short
/// error, and the helper keeps answering.
#[test]
fn p37_an_eval_value_above_the_head_limit_fails_small() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let big = "v".repeat(5 << 20);
    open(&mut h, 70, json!({ "w": 10, "h": 5, "eval_value": big }), json!({ "width": 10 }));
    let job = h.request(proto::VIEW_EVAL, 70, &json!({}), b"big()");
    let r = h.reply(job, T).0;
    let v = assert_error(&r, "script");
    assert!(r.head.len() < SMALL_HEAD, "a small error: {} bytes", r.head.len());
    let why = v["error"].as_str().unwrap();
    assert!(why.contains("4 MiB"), "the error names the limit: {why}");
    ping(&mut h, "after the oversize eval");
    // The view and the engine still work.
    let job = h.request(proto::VIEW_EVAL, 70, &json!({}), b"throw small");
    let r = h.reply(job, T).0;
    assert_eq!(assert_error(&r, "script")["error"], "small");
    let job = render(&mut h, json!({ "w": 4, "h": 2, "color": "#010203" }), json!({ "width": 4 }));
    let r = h.reply(job, T).0;
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [1, 2, 3, 255], "a render after the oversize eval");
    // A value within the limit still comes back whole.
    let fits = "f".repeat(3 << 20);
    open(&mut h, 78, json!({ "w": 10, "h": 5, "eval_value": fits }), json!({ "width": 10 }));
    let job = h.request(proto::VIEW_EVAL, 78, &json!({}), b"fits()");
    let r = h.reply(job, T).0;
    assert_eq!(r.flags & proto::F_ERROR, 0);
    assert_eq!(head_json(&r)["value"].as_str().map(str::len), Some(3 << 20));
    h.shutdown();
}

/// A page message whose EV_MESSAGE head would be above the 4 MiB limit is
/// dropped with a warning in the log, never sent, and the helper and the
/// view keep working.
#[test]
fn p38_a_page_message_above_the_head_limit_is_dropped() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 71, json!({ "w": 10, "h": 5, "echo": true }), json!({ "width": 10 }));
    let body = json!({ "blob": "m".repeat(5 << 20) }).to_string();
    let job = h.request(proto::VIEW_POST, 71, &json!({}), body.as_bytes());
    let r = h.reply(job, T).0;
    assert_eq!(head_json(&r), json!({ "ok": true }));
    let mut seen = ping(&mut h, "after the oversize message");
    seen.extend(h.collect(Duration::from_millis(300)).into_iter().map(|(_, m)| m));
    assert!(seen.iter().all(|m| m.op != proto::EV_MESSAGE), "no EV_MESSAGE for the oversize post");
    let log = h.log_text();
    assert!(
        log.lines().any(|l| l.contains(" WARN]") && l.contains("view 71") && l.contains("above the 4 MiB") && l.contains("dropped")),
        "a WARN line says the message was dropped\n--- log ---\n{log}"
    );
    // A small post after it still comes back.
    let job = h.request(proto::VIEW_POST, 71, &json!({}), br#"{"small":1}"#);
    let (r, skipped) = h.reply(job, T);
    assert_eq!(head_json(&r), json!({ "ok": true }));
    let echoed = skipped.into_iter().find(|m| m.op == proto::EV_MESSAGE).unwrap_or_else(|| h.wait_for(T, |m| m.op == proto::EV_MESSAGE).0);
    assert_eq!(head_json(&echoed), json!({ "view": 71, "data": { "small": 1 } }));
    h.shutdown();
}

/// An exception text above the head limit gives a small F_ERROR: the text
/// is cut, keeping its start.
#[test]
fn p39_a_huge_exception_text_is_cut() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    open(&mut h, 72, json!({ "w": 10, "h": 5 }), json!({ "width": 10 }));
    let src = format!("throw {}", "e".repeat(5 << 20));
    let job = h.request(proto::VIEW_EVAL, 72, &json!({}), src.as_bytes());
    let r = h.reply(job, T).0;
    let v = assert_error(&r, "script");
    assert!(r.head.len() < SMALL_HEAD, "a small error: {} bytes", r.head.len());
    let why = v["error"].as_str().unwrap();
    assert!(why.starts_with("eeee"), "the text keeps its start: {}", &why[..why.len().min(80)]);
    assert!(why.contains("cut"), "the text says it was cut: {}", &why[why.len().saturating_sub(120)..]);
    ping(&mut h, "after the huge exception");
    h.shutdown();
}

/// An engine snapshot whose size is not the frame size the host computed,
/// or is above the frame limits, fails its job `engine` (a live one is
/// dropped with a warning), and the helper keeps answering.
#[test]
fn p40_a_snapshot_of_the_wrong_size_is_refused() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({ "render_views": 1 }));
    let job = render(&mut h, json!({ "w": 10, "h": 5, "snap_px": [11, 5] }), json!({ "width": 20 }));
    let r = h.reply(job, T).0;
    let v = assert_error(&r, "engine");
    assert!(v["error"].as_str().unwrap().contains("11 x 5"), "{v}");
    assert_eq!(r.flags & proto::F_FD, 0, "no frame travels");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "snap_px": [10001, 1] }), json!({ "width": 20 }));
    let r = h.reply(job, T).0;
    assert_error(&r, "engine");
    ping(&mut h, "after the oversize snapshot");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#040506" }), json!({ "width": 20 }));
    let r = h.reply(job, T).0;
    let (px, w, hh, _) = frame_pixels(r);
    assert_eq!((w, hh), (10, 5));
    assert_solid(px.as_slice(), [4, 5, 6, 255], "the next render");
    // Live: the open's frame is right; the live snapshots are not.
    let doc = json!({ "w": 10, "h": 5, "frames": ["#111111", "#222222", "#333333"], "frame_ms": 40, "snap_px_live": [10001, 1] });
    let (_, _) = open(&mut h, 73, doc, json!({ "width": 10 }));
    let mut seen = h.collect(Duration::from_millis(400)).into_iter().map(|(_, m)| m).collect::<Vec<_>>();
    seen.extend(ping(&mut h, "after the wrong live snapshots"));
    assert!(seen.iter().all(|m| !is_frame_event(m, 73)), "no EV_FRAME from a wrong live snapshot");
    let log = h.log_text();
    assert!(
        log.lines().any(|l| l.contains(" WARN]") && l.contains("view 73") && l.contains("10001 x 1")),
        "a WARN line for the dropped live snapshot\n--- log ---\n{log}"
    );
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    assert_eq!(head_json(&r)["views"], 1, "the live view stays");
    h.shutdown();
}

/// Sizes below one pixel are refused, and a frame is never wider than its
/// view or empty: every side is at least one pixel and equals the head's
/// CSS size times the scale, rounded.
#[test]
fn p41_no_empty_frame_and_none_wider_than_its_view() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    for (head, what) in [
        (json!({ "width": 1, "scale": 0.1 }), "width 1 at scale 0.1"),
        (json!({ "width": 4, "scale": 0.1 }), "width 4 at scale 0.1"),
        (json!({ "width": 100, "height": 0.4, "scale": 1, "clip": "viewport" }), "height 0.4 at scale 1"),
    ] {
        let job = render(&mut h, json!({ "w": 10, "h": 5 }), head.clone());
        let r = h.reply(job, T).0;
        let v = assert_error(&r, "bad_request");
        assert!(v["error"].as_str().unwrap().contains("one pixel"), "{what}: {v}");
        let job = h.request(proto::VIEW_OPEN, 74, &head, &fake_doc(&json!({ "w": 10, "h": 5 })));
        let r = h.reply(job, T).0;
        assert_error(&r, "bad_request");
    }
    let check = |r: &Msg, what: &str, max_css_w: f64| {
        assert_eq!(r.flags & proto::F_ERROR, 0, "{what}: {}", String::from_utf8_lossy(&r.head));
        let v = head_json(r);
        let (cw, ch, s) = (v["css_width"].as_f64().unwrap(), v["css_height"].as_f64().unwrap(), v["scale"].as_f64().unwrap());
        assert!(r.width >= 1 && r.height >= 1, "{what}: an empty frame {v}");
        assert!(cw <= max_css_w + 1e-9, "{what}: the clip is wider than the view: {v}");
        assert_eq!((r.width, r.height), ((cw * s).round() as u32, (ch * s).round() as u32), "{what}: {v}");
    };
    // Half a CSS pixel wide at scale 1: the clip stays inside the view.
    let job = render(&mut h, json!({ "w": 10, "h": 5 }), json!({ "width": 0.5 }));
    let r = h.reply(job, T).0;
    check(&r, "width 0.5 at scale 1", 0.5);
    assert_eq!((r.width, r.height), (1, 5));
    // Content smaller than a pixel at scale 0.1: the clip grows to one
    // pixel, never more than the view.
    let job = render(&mut h, json!({ "w": 2, "h": 2 }), json!({ "width": 100, "scale": 0.1 }));
    let r = h.reply(job, T).0;
    check(&r, "content 2 x 2 at scale 0.1", 100.0);
    assert_eq!((r.width, r.height), (1, 1));
    let job = render(&mut h, json!({ "w": 2, "h": 2 }), json!({ "width": 5, "scale": 0.1 }));
    let r = h.reply(job, T).0;
    check(&r, "content 2 x 2 in a view of half a pixel", 5.0);
    assert_eq!((r.width, r.height), (1, 1));
    // A live view: resize and capture refuse sizes below a pixel.
    open(&mut h, 75, json!({ "w": 10, "h": 5 }), json!({ "width": 10 }));
    for (head, what) in [
        (json!({ "width": 1, "height": 10, "scale": 0.1 }), "resize width 1 at scale 0.1"),
        (json!({ "width": 10, "height": 0.4, "scale": 1 }), "resize height 0.4 at scale 1"),
    ] {
        let job = h.request(proto::VIEW_RESIZE, 75, &head, b"");
        let r = h.reply(job, T).0;
        let v = assert_error(&r, "bad_request");
        assert!(v["error"].as_str().unwrap().contains("one pixel"), "{what}: {v}");
    }
    let job = h.request(proto::VIEW_CAPTURE, 75, &json!({ "clip": [0, 0, 0.3, 2] }), b"");
    let r = h.reply(job, T).0;
    let v = assert_error(&r, "bad_request");
    assert!(v["error"].as_str().unwrap().contains("one pixel"), "capture 0.3 wide at scale 1: {v}");
    let job = h.request(proto::VIEW_CAPTURE, 75, &json!({ "clip": [0, 0, 0.5, 2] }), b"");
    let r = h.reply(job, T).0;
    assert_eq!((r.width, r.height), (1, 2), "{}", String::from_utf8_lossy(&r.head));
    h.shutdown();
}

/// A live view whose page hangs after it opened: a resize or capture
/// fails `timeout` at `timeout_ms + 2000` from its own start (the deadline
/// armed when its paint begins), and the view is destroyed and lost with
/// reason `timeout`.
#[test]
fn p42_a_resize_or_capture_of_a_stuck_page_fails_at_the_hard_deadline() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    for (view, op, head) in [
        (76, proto::VIEW_RESIZE, json!({ "width": 20, "height": 10, "timeout_ms": 500 })),
        (77, proto::VIEW_CAPTURE, json!({ "clip": [0, 0, 5, 5], "timeout_ms": 500 })),
    ] {
        open(&mut h, view, json!({ "w": 10, "h": 5 }), json!({ "width": 10 }));
        let job = h.request(proto::VIEW_EVAL, view, &json!({ "timeout_ms": 100 }), b"while(true){}");
        let (r, _) = h.reply(job, T);
        assert_error(&r, "timeout");
        let t0 = Instant::now();
        let mut g = LoadGauge::start();
        let job = h.request(op, view, &head, b"");
        let (r, mut seen) = h.reply(job, T);
        let el = t0.elapsed();
        let v = assert_error(&r, "timeout");
        assert!(el >= Duration::from_millis(2450), "view {view}: not before timeout_ms + 2000: {el:?} {v}");
        assert_within(el, 3000.0, &mut g, &format!("view {view}: the timeout at timeout_ms + 2000 from its start"));
        seen.extend(h.collect(Duration::from_millis(100)).into_iter().map(|(_, m)| m));
        let lost: Vec<Value> = seen.iter().filter(|m| m.op == proto::EV_VIEW_LOST).map(head_json).collect();
        assert_eq!(lost, vec![json!({ "view": view, "reason": "timeout" })], "view {view}");
        let job = h.request(proto::VIEW_EVAL, view, &json!({}), b"1");
        let (r, _) = h.reply(job, T);
        assert_error(&r, "bad_request");
    }
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let (r, _) = h.reply(job, T);
    let v = head_json(&r);
    assert_eq!((v["views"].as_u64(), v["timers"].as_u64()), (Some(0), Some(0)), "{v}");
    h.shutdown();
}

/// Two pooled views whose pages share one page process: its death reaches
/// the host as one crash event per view, the second one later. A render
/// resent after the first crash must go to a new view, never to the other
/// pooled view, whose own crash is still on its way (it would fail the job
/// as crashed twice). The fake's `crash: "shared_once"` stands for that.
#[test]
fn p43_a_resent_render_never_reuses_a_view() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    // Two renders at once fill both slots of the default pool of 2.
    let a = render(&mut h, json!({ "w": 10, "h": 5, "color": "#ff0000", "load_ms": 300 }), json!({ "width": 20 }));
    let b = render(&mut h, json!({ "w": 10, "h": 5, "color": "#ff00ff", "load_ms": 300 }), json!({ "width": 20 }));
    for (job, rgba, what) in [(a, [255, 0, 0, 255], "the first pooled render"), (b, [255, 0, 255, 255], "the second pooled render")] {
        let (r, _) = h.reply(job, T);
        assert_eq!(r.flags & proto::F_ERROR, 0, "{what}: {}", String::from_utf8_lossy(&r.head));
        let (px, _, _, _) = frame_pixels(r);
        assert_solid(px.as_slice(), rgba, what);
    }
    let job = h.request(proto::DEBUG, 0, &json!({}), b"");
    let v = head_json(&h.reply(job, T).0);
    assert_eq!(v["pooled"], 2, "both slots hold a view: {v}");
    // The shared page process dies: this view now, the other 50 ms later.
    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#00ff00", "crash": "shared_once" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "resent on a new view: {}", String::from_utf8_lossy(&r.head));
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0, 255, 0, 255], "the resent render");
    let log = h.log_text();
    assert_eq!(log.matches("resent on a new view after a page crash").count(), 1, "one resend: {log}");
    // The other pooled view's crash arrives and that view is dropped.
    let mut w = support::Within::new(2000);
    let mut last = Value::Null;
    while !w.out() {
        let job = h.request(proto::DEBUG, 0, &json!({}), b"");
        last = head_json(&h.reply(job, T).0);
        if last["pooled"] == 1 {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(last["pooled"], 1, "the other pooled view crashed and was dropped within 2 s ({}): {last}", w.says());
    let job = render(&mut h, json!({ "w": 10, "h": 5, "color": "#0000ff" }), json!({ "width": 20 }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "the next render: {}", String::from_utf8_lossy(&r.head));
    let (px, _, _, _) = frame_pixels(r);
    assert_solid(px.as_slice(), [0, 0, 255, 255], "the next render works");
    h.shutdown();
}

/// A load that takes long leaves the page its whole `timeout_ms` after it:
/// the settle, `painted` and snapshot have `timeout_ms + 2000` from the
/// load, so the page's own timed-out answer (with its measure) and the
/// fallback (a page that never answers) both come before that deadline.
/// The load itself still has `timeout_ms + 2000` from the request, and a
/// page stuck after a quick load fails at `timeout_ms + 2000` from it.
#[test]
fn p44_a_slow_load_leaves_the_page_its_whole_timeout() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 10, "h": 5, "load_ms": 2600, "ready_ms": 5000 }), json!({ "width": 20, "timeout_ms": 1000 }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "the page's own timed-out answer: {}", String::from_utf8_lossy(&r.head));
    let v = head_json(&r);
    assert_eq!(v["timed_out"], true, "{v}");
    assert_eq!((r.width, r.height), (10, 5), "the measured size: {v}");
    assert_eq!((v["content_width"].as_f64(), v["content_height"].as_f64()), (Some(10.0), Some(5.0)), "{v}");
    let job = render(&mut h, json!({ "w": 10, "h": 5, "load_ms": 2600, "never_ready": true }), json!({ "width": 20, "timeout_ms": 1000 }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "the fallback: {}", String::from_utf8_lossy(&r.head));
    let v = head_json(&r);
    assert_eq!(v["timed_out"], true, "{v}");
    assert_eq!((r.width, r.height), (20, 300), "the fallback frame: {v}");
    assert!(v["content_width"].is_null() && v["content_height"].is_null(), "no measure, no content size: {v}");
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let job = render(&mut h, json!({ "w": 10, "h": 5, "load_ms": 5000 }), json!({ "width": 20, "timeout_ms": 100 }));
    let (r, _) = h.reply(job, T);
    let el = t0.elapsed();
    assert_error(&r, "timeout");
    assert_within(el, 2600.0, &mut g, "a load that never comes fails at timeout_ms + 2000 from the request");
    let t0 = Instant::now();
    let mut g = LoadGauge::start();
    let job = render(&mut h, json!({ "w": 10, "h": 5, "stuck": true }), json!({ "width": 20, "timeout_ms": 300 }));
    let (r, _) = h.reply(job, T);
    let el = t0.elapsed();
    assert_error(&r, "timeout");
    assert!(el >= Duration::from_millis(2300), "a page stuck after a quick load fails at timeout_ms + 2000 from it: {el:?}");
    assert_within(el, 2900.0, &mut g, "a page stuck after a quick load fails at timeout_ms + 2000 from it");
    assert_eq!(timers(&mut h), 0, "nothing left armed");
    h.shutdown();
}

/// A process the engine started that left the helper's process group (the
/// test engine's `orphan`, standing for a browser's own helper process
/// that outlives its browser) ends before the helper's temp dir goes: once
/// the helper has exited the orphan is gone, and the temp dir it wrote
/// into is gone and stays gone for 2 s.
#[test]
fn p45_an_orphan_of_the_engine_ends_with_the_helper() {
    let mut h = RawHelper::spawn();
    h.hello_fake(json!({}));
    let job = render(&mut h, json!({ "w": 10, "h": 5, "orphan": true }), json!({ "width": 10 }));
    let (r, _) = h.reply(job, T);
    assert_eq!(r.flags & proto::F_ERROR, 0, "{}", String::from_utf8_lossy(&r.head));
    let dirs = support::helper_tmpdirs(h.pid);
    assert_eq!(dirs.len(), 1, "the helper's temp dir: {dirs:?}");
    let tmp = dirs[0].clone();
    // The orphan writes its file once it has left the helper's group.
    let mut w = support::Within::new(2000);
    while !tmp.join("orphan").exists() {
        assert!(!w.out(), "the orphan never wrote {} ({})\n{}", tmp.join("orphan").display(), w.says(), h.log_text());
        std::thread::sleep(Duration::from_millis(10));
    }
    let log = h.log_text();
    let orphan: i32 = log
        .split("started an orphan (pid ")
        .nth(1)
        .and_then(|rest| rest.split(')').next())
        .and_then(|n| n.parse().ok())
        .unwrap_or_else(|| panic!("the log names no orphan pid:\n{log}"));
    // SAFETY: getpgid only reads a process's group.
    let (group, helpers) = unsafe { (libc::getpgid(orphan), libc::getpgid(h.pid)) };
    assert_eq!(group, orphan, "the orphan leads a process group of its own (the helper's is {helpers})");
    h.shutdown();
    let mut w = support::Within::new(500);
    let mut gone = support::client::pid_gone(orphan);
    while !gone && !w.out() {
        std::thread::sleep(Duration::from_millis(10));
        gone = support::client::pid_gone(orphan);
    }
    if !gone {
        // SAFETY: the orphan this test's helper started (its pid from the
        // helper's log, its group checked above), still running; it holds
        // no state, so SIGKILL leaves nothing behind.
        unsafe { libc::kill(orphan, libc::SIGKILL) };
    }
    assert!(gone, "the orphan {orphan} outlives the helper ({})\n{}", w.says(), h.log_text());
    let end = Instant::now() + Duration::from_secs(2);
    while Instant::now() < end {
        assert!(!tmp.exists(), "the helper's temp dir {} is there after the helper's end\n{}", tmp.display(), h.log_text());
        std::thread::sleep(Duration::from_millis(50));
    }
}
