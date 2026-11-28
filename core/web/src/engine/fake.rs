//! The test engine: a deterministic stand-in for a browser, chosen only by
//! `engine = "fake"` (never by `auto`). It lets the protocol and the host
//! be tested exactly, with no browser on the machine.
//!
//! A document's first `<!--jnv-fake {json}-->` comment holds its behavior:
//!
//! - `w`, `h`: the content size in CSS pixels the page "measures" (100, 20).
//! - `color`: `#rrggbb` or `#rrggbbaa`, the color every snapshot is filled
//!   with (`#ff00ff`), as straight RGBA so the host's normalizing runs.
//! - `load_ms`: delay of the load; `ready_ms`: delay of the `ready` message
//!   (capped by the settle timeout, then `timed_out`); `never_ready`: no
//!   `ready` message at all; `stuck`: the page's script hangs after load,
//!   so no page call is ever answered (no `ready`, `painted` or eval).
//! - `stale_frames`: the page's viewport comes that many frames late (a
//!   page that sees its viewport late, as `stale_viewport.html`): `ready`
//!   comes 16 ms a frame later and says so (`vframes`). `stale_viewport`:
//!   it never comes: the viewport stays that many CSS pixels tall, so
//!   `ready` comes at the settle timeout (`timed_out`, `sized` false) and
//!   the page "measures" at least that height.
//! - `crash`: `"page"` the page crashes on every load, `"page_once"` on the
//!   first load of this document in this helper only, `"shared_once"` the
//!   first load of this document crashes its page and, 50 ms later, every
//!   other open view, as pages sharing one page process do; a later load on
//!   such a view crashes too, `"abort"` the process aborts, `"exit"` the
//!   process exits 9, `"hang"` the main thread sleeps forever.
//! - `message`: a value the page posts right after load.
//! - `frames`, `frame_ms`: a list of colors; a live view starts with the
//!   first and moves to the next every `frame_ms`, marking itself dirty each
//!   time, and stops at the last.
//! - `echo`: every posted value comes back as a message.
//! - `eval_value`: what every eval returns; without it an eval returns
//!   `{"inputs":[...]}`, the input events received so far, in order (the
//!   host's focus changes among them, as `focus` and `blur`). A
//!   source starting with `throw ` fails with the rest as the error. The
//!   source `while(true){}` hangs the page's script from then on, as
//!   `stuck` does, until the next load (the eval itself never answers).
//! - `snap_px`: `[w, h]`, the pixel size of every snapshot whatever its
//!   clip; `snap_px_live`: the same for snapshots of a live page only
//!   (after `_live(true)`). They stand for an engine that answers with a
//!   wrong size, which the host must refuse.
//! - `orphan`: the load starts a child process that leaves the helper's
//!   process group and writes `<the helper's temp dir>/orphan` every 50 ms
//!   (for at most 30 s), as a browser's own helper process that outlives
//!   its browser would. Its pid is logged.
//!
//! The page script's calls (`jupynvim._settle(`, `_painted(`, `_eval(`,
//! `_recv(`, `_live(`) are answered by pattern; their arguments are JSON.
//! Delayed events run on a timer thread of the engine's own and are dropped
//! when their view was destroyed or reloaded in the meantime.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::{json, Value};

use super::{mod_names, Engine, EngineEvent, HostTx, InputEvent, PixelFormat, Pixels, Snapshot, ViewId, ViewSpec};
use crate::log::Level;

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
struct Directive {
    w: Option<f64>,
    h: Option<f64>,
    color: Option<String>,
    load_ms: u64,
    ready_ms: u64,
    never_ready: bool,
    stale_frames: u64,
    stale_viewport: Option<f64>,
    stuck: bool,
    crash: Option<String>,
    message: Option<Value>,
    frames: Vec<String>,
    frame_ms: u64,
    echo: bool,
    eval_value: Option<Value>,
    snap_px: Option<[u32; 2]>,
    snap_px_live: Option<[u32; 2]>,
    orphan: bool,
}

/// What `orphan` runs: it ends itself after 30 s, leaves the helper's
/// process group, then writes `$JNV_FAKE_DIR/orphan` every 50 ms.
const ORPHAN: &str = r#"alarm 30; setpgrp(0, 0); while (1) { open my $f, ">", "$ENV{JNV_FAKE_DIR}/orphan"; select undef, undef, undef, 0.05 }"#;

/// Start the `orphan` child with the helper's temp dir as `JNV_FAKE_DIR`.
/// Nothing keeps it: it is the helper's to end before its temp dir goes.
fn start_orphan() {
    let Some(dir) = super::tmpdir() else {
        log!(Level::Warn, "fake engine: no temp dir for the orphan the document asks for");
        return;
    };
    let child = std::process::Command::new("/usr/bin/perl")
        .args(["-e", ORPHAN])
        .env("JNV_FAKE_DIR", dir)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn();
    match child {
        Ok(c) => log!(Level::Info, "fake engine: started an orphan (pid {}) as the document asks", c.id()),
        Err(e) => log!(Level::Warn, "fake engine: cannot start the orphan the document asks for: {e}"),
    }
}

const DEFAULT_COLOR: [u8; 4] = [0xff, 0x00, 0xff, 0xff];

fn parse_color(s: &str) -> Option<[u8; 4]> {
    let h = s.strip_prefix('#')?;
    if !(h.len() == 6 || h.len() == 8) || !h.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let byte = |i: usize| u8::from_str_radix(&h[i..i + 2], 16).ok();
    Some([byte(0)?, byte(2)?, byte(4)?, if h.len() == 8 { byte(6)? } else { 255 }])
}

/// The directive of a document; an error names what is wrong.
fn directive(html: &[u8]) -> Result<Directive, String> {
    let text = String::from_utf8_lossy(html);
    let Some(at) = text.find("<!--jnv-fake") else {
        return Ok(Directive::default());
    };
    let rest = &text[at + "<!--jnv-fake".len()..];
    let end = rest.find("-->").ok_or("unterminated jnv-fake directive")?;
    let d: Directive = serde_json::from_str(rest[..end].trim()).map_err(|e| format!("bad jnv-fake directive: {e}"))?;
    if let Some(c) = &d.color {
        parse_color(c).ok_or(format!("bad color {c}"))?;
    }
    for c in &d.frames {
        parse_color(c).ok_or(format!("bad frame color {c}"))?;
    }
    Ok(d)
}

struct FView {
    spec: ViewSpec,
    /// Bumped by every load and by destroy: delayed events of an older
    /// generation are dropped.
    gen: u64,
    doc: Directive,
    color: [u8; 4],
    frame: usize,
    live: bool,
    ticking: bool,
    inputs: Vec<Value>,
    /// An eval of `while(true){}` hung the page's script.
    hung: bool,
    /// Its page process died with another view's (`crash: "shared_once"`):
    /// every later load crashes.
    dead: bool,
}

enum Sched {
    Loaded { view: ViewId, gen: u64 },
    Crash { view: ViewId, gen: u64 },
    Message { view: ViewId, gen: u64, data: Value },
    Ready { view: ViewId, gen: u64, token: String, timed_out: bool, sized: bool, want: (f64, f64) },
    Tick { view: ViewId, gen: u64 },
}

#[derive(Default)]
struct State {
    views: HashMap<ViewId, FView>,
    timers: BTreeMap<(Instant, u64), Sched>,
    seq: u64,
    stop: bool,
}

struct Shared {
    state: Mutex<State>,
    cv: Condvar,
}

fn lock(s: &Shared) -> MutexGuard<'_, State> {
    s.state.lock().unwrap_or_else(|e| e.into_inner())
}

pub struct FakeEngine {
    tx: HostTx,
    shared: Arc<Shared>,
    timer: Option<JoinHandle<()>>,
    /// Documents that already crashed once (`crash: "page_once"` and
    /// `"shared_once"`).
    crashed: HashSet<u64>,
}

impl FakeEngine {
    pub fn new(tx: HostTx) -> FakeEngine {
        let shared = Arc::new(Shared { state: Mutex::new(State::default()), cv: Condvar::new() });
        let (s2, tx2) = (shared.clone(), tx.clone());
        let timer = std::thread::Builder::new().name("jnv-fake-timer".into()).spawn(move || timer_loop(&s2, &tx2)).ok();
        FakeEngine { tx, shared, timer, crashed: HashSet::new() }
    }

    fn schedule(&self, st: &mut State, after: Duration, s: Sched) {
        st.seq += 1;
        let k = (Instant::now() + after, st.seq);
        st.timers.insert(k, s);
        self.shared.cv.notify_one();
    }

    fn page(&self, view: ViewId, v: Value) {
        self.tx.event(EngineEvent::Page { view, json: v.to_string() });
    }
}

fn timer_loop(sh: &Shared, tx: &HostTx) {
    let mut st = lock(sh);
    loop {
        if st.stop {
            return;
        }
        let now = Instant::now();
        let first = st.timers.keys().next().copied();
        match first {
            Some(k) if k.0 <= now => {
                if let Some(s) = st.timers.remove(&k) {
                    fire(&mut st, s, tx);
                }
            }
            Some(k) => {
                st = sh.cv.wait_timeout(st, k.0 - now).map(|r| r.0).unwrap_or_else(|e| e.into_inner().0);
            }
            None => {
                st = sh.cv.wait(st).unwrap_or_else(|e| e.into_inner());
            }
        }
    }
}

/// A delayed event, if its view is still at the same generation.
fn fire(st: &mut State, s: Sched, tx: &HostTx) {
    let (view, gen) = match &s {
        Sched::Loaded { view, gen }
        | Sched::Crash { view, gen }
        | Sched::Message { view, gen, .. }
        | Sched::Ready { view, gen, .. }
        | Sched::Tick { view, gen } => (*view, *gen),
    };
    let Some(v) = st.views.get_mut(&view) else { return };
    if v.gen != gen {
        return;
    }
    match s {
        Sched::Loaded { .. } => tx.event(EngineEvent::Loaded { view, ok: true, error: None }),
        Sched::Crash { .. } => {
            tx.event(EngineEvent::Crashed { view, reason: "the fake page crashed".into() });
        }
        Sched::Message { data, .. } => {
            tx.event(EngineEvent::Page { view, json: json!({ "t": "msg", "data": data }).to_string() });
        }
        Sched::Ready { token, timed_out, sized, want, .. } => {
            let cw = v.doc.w.unwrap_or(100.0);
            let ch = v.doc.h.unwrap_or(20.0);
            // A viewport that never came: the page is as tall as it.
            let (vh, ch) = match v.doc.stale_viewport {
                Some(stale) => (stale, ch.max(stale)),
                None => (v.spec.css_height, ch),
            };
            let msg = json!({
                "t": "ready", "token": token, "cw": cw, "ch": ch,
                "vw": whole(v.spec.css_width), "vh": whole(vh), "timed_out": timed_out,
                "sized": sized, "vframes": v.doc.stale_frames, "w": whole(want.0), "h": whole(want.1),
            });
            tx.event(EngineEvent::Page { view, json: msg.to_string() });
        }
        Sched::Tick { .. } => {
            if !v.live {
                v.ticking = false;
                return;
            }
            v.frame += 1;
            if let Some(c) = v.doc.frames.get(v.frame).and_then(|c| parse_color(c)) {
                v.color = c;
            }
            tx.event(EngineEvent::Page { view, json: json!({ "t": "dirty" }).to_string() });
            let more = v.frame + 1 < v.doc.frames.len();
            v.ticking = more;
            let ms = v.doc.frame_ms;
            if more {
                st.seq += 1;
                let k = (Instant::now() + Duration::from_millis(ms), st.seq);
                st.timers.insert(k, Sched::Tick { view, gen });
            }
        }
    }
}

/// The JSON arguments of a call `name(args)`.
fn call_args(source: &str, name: &str) -> Option<Vec<Value>> {
    let rest = source.trim().strip_prefix(name)?;
    let inner = rest.strip_suffix(')')?;
    serde_json::from_str::<Vec<Value>>(&format!("[{inner}]")).ok()
}

/// A length as a page's script prints it: a whole number without a
/// fraction.
fn whole(f: f64) -> Value {
    if f.fract() == 0.0 && f.abs() < 1e15 {
        json!(f as i64)
    } else {
        json!(f)
    }
}

fn token_of(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

impl Engine for FakeEngine {
    fn name(&self) -> &'static str {
        "fake"
    }

    fn version(&self) -> String {
        format!("fake {}", env!("CARGO_PKG_VERSION"))
    }

    fn pids(&self) -> Vec<i32> {
        Vec::new()
    }

    fn create(&mut self, view: ViewId, spec: &ViewSpec) -> Result<(), String> {
        let mut st = lock(&self.shared);
        st.views.insert(
            view,
            FView {
                spec: spec.clone(),
                gen: 0,
                doc: Directive::default(),
                color: DEFAULT_COLOR,
                frame: 0,
                live: false,
                ticking: false,
                inputs: Vec::new(),
                hung: false,
                dead: false,
            },
        );
        Ok(())
    }

    fn load(&mut self, view: ViewId, html: &[u8], _base_url: &str) {
        {
            // A view whose page process is gone runs no document: the load
            // crashes at once.
            let me = &*self;
            let mut st = lock(&me.shared);
            if let Some(v) = st.views.get_mut(&view).filter(|v| v.dead) {
                v.gen += 1;
                let gen = v.gen;
                me.schedule(&mut st, Duration::ZERO, Sched::Crash { view, gen });
                return;
            }
        }
        let doc = match directive(html) {
            Ok(d) => d,
            Err(e) => {
                self.tx.event(EngineEvent::Loaded { view, ok: false, error: Some(e) });
                return;
            }
        };
        if doc.orphan {
            start_orphan();
        }
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        html.hash(&mut hasher);
        let hash = hasher.finish();
        let crash = match doc.crash.as_deref() {
            Some("abort") => {
                log!(Level::Info, "fake engine: aborting as the document asks");
                std::process::abort();
            }
            Some("exit") => {
                log!(Level::Info, "fake engine: exiting 9 as the document asks");
                std::process::exit(9);
            }
            Some("hang") => {
                log!(Level::Info, "fake engine: hanging the main thread as the document asks");
                loop {
                    std::thread::sleep(Duration::from_secs(3600));
                }
            }
            Some("page") => true,
            Some("page_once") | Some("shared_once") => self.crashed.insert(hash),
            _ => false,
        };
        let shared = crash && doc.crash.as_deref() == Some("shared_once");
        let me = &*self;
        let mut st = lock(&me.shared);
        let Some(v) = st.views.get_mut(&view) else { return };
        v.gen += 1;
        let gen = v.gen;
        v.color = doc.frames.first().or(doc.color.as_ref()).and_then(|c| parse_color(c)).unwrap_or(DEFAULT_COLOR);
        v.frame = 0;
        v.live = false;
        v.ticking = false;
        v.inputs.clear();
        v.hung = false;
        let load = Duration::from_millis(doc.load_ms);
        let message = doc.message.clone();
        v.doc = doc;
        if crash {
            me.schedule(&mut st, load, Sched::Crash { view, gen });
            if shared {
                // The page process every other view shares dies with it.
                let others: Vec<(ViewId, u64)> = st
                    .views
                    .iter_mut()
                    .filter(|(k, _)| **k != view)
                    .map(|(k, o)| {
                        o.dead = true;
                        (*k, o.gen)
                    })
                    .collect();
                for (other, gen) in others {
                    me.schedule(&mut st, load + Duration::from_millis(50), Sched::Crash { view: other, gen });
                }
            }
            return;
        }
        me.schedule(&mut st, load, Sched::Loaded { view, gen });
        if let Some(data) = message {
            me.schedule(&mut st, load, Sched::Message { view, gen, data });
        }
    }

    fn resize(&mut self, view: ViewId, css_w: f64, css_h: f64, scale: f64) {
        let mut st = lock(&self.shared);
        if let Some(v) = st.views.get_mut(&view) {
            v.spec.css_width = css_w;
            v.spec.css_height = css_h;
            v.spec.scale = scale;
        }
    }

    fn run_js(&mut self, view: ViewId, source: &str) {
        if lock(&self.shared).views.get(&view).is_some_and(|v| v.doc.stuck || v.hung) {
            log!(Level::Debug, "fake engine: the page is stuck; ignoring {}", source.chars().take(40).collect::<String>());
            return;
        }
        if let Some(a) = call_args(source, "jupynvim._settle(") {
            let token = a.first().map(token_of).unwrap_or_default();
            let timeout = a.get(2).and_then(Value::as_u64).unwrap_or(10_000);
            // The viewport the host has the page wait for (-1: none; a
            // call of three arguments names none).
            let side = |i: usize| a.get(i).and_then(Value::as_f64).unwrap_or(-1.0);
            let want = (side(3), side(4));
            let mut st = lock(&self.shared);
            let Some(v) = st.views.get(&view) else { return };
            if v.doc.never_ready {
                return;
            }
            let gen = v.gen;
            // The page is ready, then waits for its viewport, both within
            // the timeout.
            let late = v.doc.ready_ms + v.doc.stale_frames * 16;
            let (delay, timed_out, sized) = match v.doc.stale_viewport {
                Some(_) => (timeout, true, false),
                None => (late.min(timeout), late > timeout, v.doc.stale_frames == 0 || late <= timeout),
            };
            self.schedule(&mut st, Duration::from_millis(delay), Sched::Ready { view, gen, token, timed_out, sized, want });
        } else if let Some(a) = call_args(source, "jupynvim._painted(") {
            let token = a.first().map(token_of).unwrap_or_default();
            if lock(&self.shared).views.contains_key(&view) {
                // Its viewport is always the size asked.
                self.page(view, json!({ "t": "painted", "token": token, "sized": true, "frames": 0 }));
            }
        } else if let Some(a) = call_args(source, "jupynvim._eval(") {
            let token = a.first().map(token_of).unwrap_or_default();
            let src = a.get(1).and_then(Value::as_str).unwrap_or("").to_string();
            let mut st = lock(&self.shared);
            let Some(v) = st.views.get_mut(&view) else { return };
            if src.trim() == "while(true){}" {
                log!(Level::Debug, "fake engine: the page's script hangs from now on");
                v.hung = true;
                return;
            }
            let reply = if let Some(err) = src.strip_prefix("throw ") {
                json!({ "t": "eval", "token": token, "ok": false, "error": err })
            } else if let Some(val) = &v.doc.eval_value {
                json!({ "t": "eval", "token": token, "ok": true, "value": val })
            } else {
                json!({ "t": "eval", "token": token, "ok": true, "value": { "inputs": v.inputs } })
            };
            drop(st);
            self.page(view, reply);
        } else if let Some(a) = call_args(source, "jupynvim._recv(") {
            let echo = lock(&self.shared).views.get(&view).is_some_and(|v| v.doc.echo);
            if echo {
                self.page(view, json!({ "t": "msg", "data": a.into_iter().next().unwrap_or(Value::Null) }));
            }
        } else if let Some(a) = call_args(source, "jupynvim._live(") {
            let on = a.first().and_then(Value::as_bool).unwrap_or(false);
            let mut st = lock(&self.shared);
            let Some(v) = st.views.get_mut(&view) else { return };
            v.live = on;
            let start = on && !v.ticking && v.doc.frame_ms > 0 && v.frame + 1 < v.doc.frames.len();
            if start {
                v.ticking = true;
                let (gen, ms) = (v.gen, v.doc.frame_ms);
                self.schedule(&mut st, Duration::from_millis(ms), Sched::Tick { view, gen });
            }
        } else {
            log!(Level::Debug, "fake engine: ignoring script {}", source.chars().take(60).collect::<String>());
        }
    }

    fn snapshot(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        let st = lock(&self.shared);
        let result = match st.views.get(&view) {
            None => Err(format!("no view {view}")),
            Some(v) => {
                let forced = if v.live { v.doc.snap_px_live.or(v.doc.snap_px) } else { v.doc.snap_px };
                let [w, h] =
                    forced.unwrap_or([(rect[2] * v.spec.scale).round().max(0.0) as u32, (rect[3] * v.spec.scale).round().max(0.0) as u32]);
                let mut data = Vec::with_capacity(w as usize * h as usize * 4);
                for _ in 0..w as usize * h as usize {
                    data.extend_from_slice(&v.color);
                }
                Ok(Snapshot { width: w, height: h, stride: w * 4, format: PixelFormat::RgbaStraight, data: Pixels::Vec(data) })
            }
        };
        drop(st);
        self.tx.event(EngineEvent::Snapshot { view, token, result });
    }

    fn input(&mut self, view: ViewId, ev: &InputEvent) {
        let mut st = lock(&self.shared);
        if let Some(v) = st.views.get_mut(&view) {
            v.inputs.push(json!({
                "type": ev.kind.name(), "x": ev.x, "y": ev.y, "button": ev.button, "buttons": ev.buttons,
                "clicks": ev.clicks, "mods": mod_names(ev.mods), "dx": ev.dx, "dy": ev.dy,
                "key": ev.key, "code": ev.code, "text": ev.text,
            }));
        }
    }

    fn destroy(&mut self, view: ViewId) {
        lock(&self.shared).views.remove(&view);
    }

    fn shutdown(&mut self) {
        {
            let mut st = lock(&self.shared);
            st.stop = true;
            st.views.clear();
        }
        self.shared.cv.notify_all();
        if let Some(t) = self.timer.take() {
            let _ = t.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn directives_parse() {
        let d = directive(br##"<!--jnv-fake {"w":5,"color":"#ff000080","frames":["#111111"]}--><p>"##).unwrap();
        assert_eq!(d.w, Some(5.0));
        assert_eq!(parse_color(d.color.as_deref().unwrap()), Some([255, 0, 0, 128]));
        assert!(directive(b"<p>no directive</p>").unwrap().frames.is_empty());
        assert!(!directive(b"<p>no directive</p>").unwrap().orphan);
        assert!(directive(br#"<!--jnv-fake {"orphan":true}-->"#).unwrap().orphan);
        assert!(directive(br#"<!--jnv-fake {"w":}-->"#).is_err());
        assert!(directive(br##"<!--jnv-fake {"color":"#12"}-->"##).is_err());
    }

    /// The `ready` answer of a view 93 by 1 CSS px, loaded with a document
    /// of `directive`, to the call `settle`, and how long it took.
    fn ready_of(directive: &str, settle: &str) -> (Value, Duration) {
        use super::super::HostInput;
        let (tx, rx) = std::sync::mpsc::channel();
        let mut en = FakeEngine::new(HostTx::new(tx, Arc::new(|| {})));
        let spec = ViewSpec { css_width: 93.0, css_height: 1.0, scale: 1.0, network: false, javascript: true, live: false };
        en.create(1, &spec).expect("a view");
        en.load(1, format!("<!--jnv-fake {directive}-->").as_bytes(), "https://jupynvim.invalid/doc");
        let next = |what: &str| match rx.recv_timeout(Duration::from_secs(5)) {
            Ok(HostInput::Engine(e)) => e,
            _ => panic!("no {what} within 5 s"),
        };
        assert!(matches!(next("load"), EngineEvent::Loaded { ok: true, .. }), "the document loaded");
        let t = Instant::now();
        en.run_js(1, settle);
        let EngineEvent::Page { json, .. } = next("ready") else { panic!("the settle's answer is no page message") };
        let took = t.elapsed();
        en.shutdown();
        (serde_json::from_str(&json).expect("the page message is JSON"), took)
    }

    /// A settle with the viewport and zoom (six arguments) and one without
    /// (three) both answer `ready` with the directive's size.
    #[test]
    fn a_settle_takes_three_or_six_arguments() {
        let (v, _) = ready_of(r#"{"w":93,"h":40}"#, r#"jupynvim._settle("7","document",200)"#);
        assert_eq!((&v["t"], &v["token"], v["cw"].as_f64(), v["ch"].as_f64(), &v["timed_out"]), (&json!("ready"), &json!("7"), Some(93.0), Some(40.0), &json!(false)), "{v}");
        let (v, _) = ready_of(r#"{"w":93,"h":40}"#, r#"jupynvim._settle("8","document",200,93,1,1)"#);
        assert_eq!((&v["token"], v["ch"].as_f64(), &v["sized"], v["vframes"].as_u64(), v["w"].as_f64(), v["h"].as_f64()), (&json!("8"), Some(40.0), &json!(true), Some(0), Some(93.0), Some(1.0)), "{v}");
    }

    /// `stale_frames`: the page waited that many frames for its viewport.
    #[test]
    fn stale_frames_holds_the_ready_for_its_frames() {
        let (v, took) = ready_of(r#"{"w":93,"h":93,"stale_frames":12}"#, r#"jupynvim._settle("7","document",3000,93,1,1)"#);
        assert_eq!((v["vframes"].as_u64(), &v["sized"], &v["timed_out"], v["ch"].as_f64(), v["vh"].as_f64()), (Some(12), &json!(true), &json!(false), Some(93.0), Some(1.0)), "{v}");
        assert!(took >= Duration::from_millis(12 * 16), "the answer came after {took:?}, before 12 frames");
        // A timeout before the viewport: the page answers then, unsized.
        let (v, _) = ready_of(r#"{"w":93,"h":93,"stale_frames":12}"#, r#"jupynvim._settle("7","document",100,93,1,1)"#);
        assert_eq!((&v["sized"], &v["timed_out"]), (&json!(false), &json!(true)), "{v}");
    }

    /// `stale_viewport`: the viewport never comes, so the page answers at
    /// its timeout with the viewport it has and what it measures there.
    #[test]
    fn stale_viewport_answers_at_the_timeout_unsized() {
        let (v, took) = ready_of(r#"{"w":93,"h":93,"stale_viewport":300}"#, r#"jupynvim._settle("7","document",150,93,1,1)"#);
        assert_eq!((&v["sized"], &v["timed_out"], v["vh"].as_f64(), v["ch"].as_f64(), v["h"].as_f64()), (&json!(false), &json!(true), Some(300.0), Some(300.0), Some(1.0)), "{v}");
        assert!(took >= Duration::from_millis(150), "the answer came after {took:?}, before the timeout");
    }

    #[test]
    fn call_arguments_are_json() {
        let a = call_args(r#"jupynvim._settle("123","document",200)"#, "jupynvim._settle(").unwrap();
        assert_eq!(a, vec![json!("123"), json!("document"), json!(200)]);
        let a = call_args(r#"jupynvim._eval("9","a(\")\")")"#, "jupynvim._eval(").unwrap();
        assert_eq!(a[1], json!("a(\")\")"));
        assert!(call_args("other()", "jupynvim._live(").is_none());
    }
}
