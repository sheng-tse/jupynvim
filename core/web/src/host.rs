//! The host: everything the helper does that does not depend on the engine.
//!
//! It runs on the main thread, fed by one channel ([`HostInput`]: frames
//! from the library, engine events, end of file, SIGTERM), and answers
//! through the writer thread's channel. It never blocks except in
//! [`Host::turn`] waiting for input or the next deadline.
//!
//! Static renders (`RENDER`) wait in a priority queue (visible, normal,
//! background, then arrival) for one of `render_views` pooled engine views.
//! A pooled view is created with its job's spec, resized when the next
//! job's spec differs (the viewport starts one CSS pixel tall, so the
//! document's scroll height is its content height), and destroyed and
//! replaced after a crash, a timeout or a cancel. A job runs: load, then
//! `jupynvim._settle` until the page posts `ready` with its measured size,
//! then the clip and the frame size within the limits (height cut and
//! `truncated` beyond 10000 pixels or 16,777,216 in area), a resize to the
//! clip, `jupynvim._painted` (`Engine::paint`), the snapshot,
//! [`frame::normalize`], and the reply with the frame's descriptor.
//!
//! A render with `content: "svg"` loads [`svg::page`] of its body (the SVG
//! drawn as an image filling the viewport), measured by that image and
//! clipped to the viewport; a page that measures nothing (the SVG could
//! not be decoded) fails code `svg`. A render with `format: "png"` hands
//! its normalized frame to the encoder thread (`jnv-web-png`, started on
//! first use), which sends the reply with the PNG in a region of its own
//! and `F_PNG`, `stride` its length; the view takes its next job at once.
//! Live views take neither.
//!
//! Measuring. An engine applies a view's resize before the next load
//! reaches the page (`Engine::resize`), so a document runs its scripts at
//! its own viewport, and a page is measured only at the viewport its engine
//! gives the view (`Engine::page_viewport`): a page that sees another one
//! (the viewport of the render before has a root at least that tall) is
//! waited for, within its own `timeout_ms`, and measured two animation
//! frames after its viewport came, so what it does when its viewport
//! changes (in a resize listener's frame, a ResizeObserver) is in the
//! measure; a page whose viewport never comes is measured as it is then,
//! `timed_out`, and logged. Under a
//! page zoom (`Engine::page_zoom`) the page measures its height by its
//! boxes, since its scroll size is then the engine's rounding. A measured
//! side's whole CSS pixel is the next one at or above it less 1/64 CSS
//! pixel, the layout's own unit: a box of 93.0000076 is 93 pixels, not 94.
//!
//! Timeouts. The page races its own ready promises against `timeout_ms`
//! and then posts `ready` with its measured size and `timed_out`, a few
//! animation frames after `timeout_ms`; the host waits [`READY_GRACE`]
//! beyond `timeout_ms` for that answer, so a slow page always gets a frame
//! of its measured size. Only a page that never answers at all (its load
//! event never came, or its script is gone) gets the fallback: the full
//! request width by the request's `height`, or [`FALLBACK_CSS_HEIGHT`] CSS
//! pixels without one, with `timed_out` and a null content size. A job's
//! load has `timeout_ms + 2000` from its start; its settle, `painted` and
//! snapshot then have `timeout_ms + 2000` from the load, so however long
//! the load took, the page's own timed-out answer and the fallback both
//! come before that deadline. A resize or capture has one deadline,
//! `timeout_ms + 2000` from its paint. A job that misses its deadline
//! fails `timeout` and its view is destroyed, so a page whose script hangs
//! after load fails at that time, not later. A page crash resends the job
//! once on a new view (a new attempt with its own deadlines), then fails
//! it `crashed`. The resend takes an empty slot, or an idle view's slot
//! after destroying that view, never a pooled view: one may share the dead
//! page process, its own crash still on the way.
//!
//! Live views (`VIEW_OPEN`) are dedicated. After the same load, settle and
//! first frame they run `jupynvim._live(true)`; the page reports changes
//! (`dirty`), and a dirty, visible view is snapshotted at most `max_fps`
//! times a second; a frame goes out (`EV_FRAME`, with the changed
//! rectangle) only when its pixels differ from the last one sent. Hidden
//! views are never snapshotted and stay dirty. A live snapshot carries the
//! view's epoch, clip and scale: one that comes back after the view was
//! hidden, resized or reloaded is dropped (the view stays dirty), so no
//! frame follows the reply to a hide and every frame matches its own head.
//! Requests on a live view run in order; a load blocks everything behind
//! it, a resize or capture blocks the next resize, capture or load.
//!
//! A live view that fails a `VIEW_LOAD` is destroyed and lost
//! (`EV_VIEW_LOST`): reason `page crashed` when its page died, `cancelled`
//! when the load was cancelled, `timeout` when it hit the hard timeout. A
//! resize or capture that hits the hard timeout (its page no longer
//! answers) also destroys the view, lost with reason `timeout`; a
//! cancelled resize or capture leaves the view as it is.
//!
//! Sizes. A width or height whose pixel size (times the scale, rounded)
//! is below one pixel is refused, a content clip is at least one pixel
//! each way and never wider than the view, and every job knows the frame
//! size its snapshot must have: a snapshot of any other size, or outside
//! the limits, fails the job `engine` (a live one is dropped with a
//! warning), so every frame is at least 1 x 1 and matches its own head.
//!
//! Limits. No message the page can influence may break the protocol's
//! limits, since the writer cannot send it: an eval whose value would make
//! the reply's head above 4 MiB fails `script` with a short error, error
//! texts are cut to [`MAX_ERROR_TEXT`], and a page message whose event
//! head would be above 4 MiB is dropped with a warning. [`within_limits`]
//! turns anything else outside the limits into a small error reply, or
//! drops it, both here and in the writer thread.
//!
//! Every timer belongs to one job, live view or eval and is removed when
//! its owner ends, so an idle helper has no timer and sleeps until input.
//! DEBUG names any timer its owner does not hold and any timer key an
//! owner holds that no timer has (`timer_faults`, always empty).

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender, TryRecvError};
use std::time::{Duration, Instant};

use jupynvim::web::proto::{self, Msg, MAX_AREA, MAX_HEAD, MAX_SIDE};
use jupynvim::web::shm::{self, ShmMap, ShmMapMut};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::engine::{Engine, EngineEvent, HostInput, InputEvent, InputKind, Snapshot, ViewId, ViewSpec};
use crate::engine::{MOD_ALT, MOD_CTRL, MOD_META, MOD_SHIFT};
use crate::frame;
use crate::log::Level;
use crate::svg;

/// The document URL when a request names none: a secure context with a
/// stable origin that never resolves (RFC 2606).
pub const DEFAULT_URL: &str = "https://jupynvim.invalid/doc";
/// The viewport height a content-clipped render starts with.
pub const INITIAL_CSS_HEIGHT: f64 = 1.0;
/// The frame height in CSS pixels when the page never answers `ready` and
/// the request has no `height`: the snapshot is the full request width by
/// this height (never the 1 CSS pixel starting viewport), and the reply's
/// `content_width` and `content_height` are null.
pub const FALLBACK_CSS_HEIGHT: f64 = 300.0;
/// Beyond `timeout_ms`, how long the host waits for the page's own
/// timed-out `ready` (posted a few animation frames after `timeout_ms`,
/// with the measured size) before it takes the fallback.
const READY_GRACE: Duration = Duration::from_millis(500);
/// Beyond `timeout_ms`, how long a job's load may take from its start, and
/// its settle, `painted` and snapshot together from the load (a resize's
/// or capture's from its paint), before the view is given up.
const HARD_EXTRA: Duration = Duration::from_millis(2000);
/// After an injected input, when the view is marked dirty (one frame).
const INPUT_SETTLE: Duration = Duration::from_millis(16);
/// How long a live snapshot may take before it is given up.
const LIVE_SNAP_LIMIT: Duration = Duration::from_secs(5);
const DEFAULT_TIMEOUT_MS: u64 = 10_000;
const MAX_TIMEOUT_MS: u64 = 600_000;
/// The most of an error text an `F_ERROR` head carries; the rest is cut,
/// so every error head stays far below [`MAX_HEAD`] even after JSON
/// escaping (at most 6 bytes per byte).
pub const MAX_ERROR_TEXT: usize = 16 << 10;

/// `s` as it is, or its first [`MAX_ERROR_TEXT`] bytes (on a character
/// boundary) and a note that it was cut.
pub fn cut_text(s: &str) -> Cow<'_, str> {
    if s.len() <= MAX_ERROR_TEXT {
        return Cow::Borrowed(s);
    }
    let mut end = MAX_ERROR_TEXT;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    Cow::Owned(format!("{}... (cut: {} bytes in all)", &s[..end], s.len()))
}

/// A message the protocol allows, as it is; otherwise what goes out
/// instead, with a warning in the log: a reply becomes a small `F_ERROR`
/// with code `engine` (so its job is still answered), anything else is
/// dropped. The host's [`Host::send`] and, as a last line, the writer
/// thread run every message through this, so no message can make
/// [`proto::send`] refuse and stop the writer.
pub fn within_limits(m: Msg) -> Option<Msg> {
    let Some(why) = proto::refusal(&m) else { return Some(m) };
    log!(
        Level::Warn,
        "op {} job {} view {}: a message of {} + {} bytes, {} x {} pixels, breaks the protocol's limits ({why}); not sent",
        m.op,
        m.job,
        m.view,
        m.head.len(),
        m.body.len(),
        m.width,
        m.height
    );
    if m.op != proto::REPLY {
        return None;
    }
    let head = json!({ "error": format!("the reply breaks the protocol's limits: {why}"), "code": "engine" });
    Some(Msg { op: proto::REPLY, flags: proto::F_ERROR, job: m.job, view: m.view, head: head.to_string().into_bytes(), ..Msg::default() })
}

/// Whether a frame of `w` x `h` pixels is within the protocol's limits.
fn frame_size_ok(w: u32, h: u32) -> bool {
    w >= 1 && h >= 1 && w <= MAX_SIDE && h <= MAX_SIDE && w as u64 * h as u64 <= MAX_AREA
}

/// The frame size of a clip at a scale: each side rounded.
fn frame_px(css_w: f64, css_h: f64, scale: f64) -> (u32, u32) {
    let px = |c: f64| (c * scale).round().clamp(0.0, u32::MAX as f64) as u32;
    (px(css_w), px(css_h))
}

// No is the native loops' style (Cocoa, GLib).
#[allow(dead_code)]
pub enum Block {
    /// Handle what is queued, never wait.
    No,
    /// Wait for input up to the deadline (forever with `None`).
    Until(Option<Instant>),
}

#[derive(Clone, Debug)]
pub struct HostConfig {
    pub max_fps: u32,
    pub render_views: usize,
    /// The hello's `sums` (tests): each RENDER, VIEW_OPEN and VIEW_LOAD
    /// reply names the FNV-1a 64 of the body received.
    pub sums: bool,
}

/// FNV-1a 64 of `b`, as the `sum` of a reply writes it (16 lowercase hex
/// digits).
fn fnv1a64(b: &[u8]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &x in b {
        h ^= x as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{h:016x}")
}

/// A JSON number, written as an integer when it is one.
fn num(f: f64) -> Value {
    if f.is_finite() && f.fract() == 0.0 && f.abs() < 9.0e15 {
        Value::from(f as i64)
    } else {
        serde_json::Number::from_f64(f).map(Value::Number).unwrap_or(Value::Null)
    }
}

fn ms(d: Duration) -> Value {
    num((d.as_secs_f64() * 1e6).round() / 1e3)
}

fn parse_hex_rgb(s: &str) -> Option<[u8; 3]> {
    let h = s.strip_prefix('#')?;
    if h.len() != 6 || !h.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let b = |i: usize| u8::from_str_radix(&h[i..i + 2], 16).ok();
    Some([b(0)?, b(2)?, b(4)?])
}

/// RENDER, VIEW_OPEN and VIEW_LOAD heads as sent.
#[derive(Deserialize, Debug)]
#[serde(default)]
struct RenderHead {
    width: Option<f64>,
    height: Option<f64>,
    scale: f64,
    background: Option<String>,
    base_url: Option<String>,
    network: Option<bool>,
    javascript: bool,
    measure: String,
    clip: String,
    timeout_ms: u64,
    priority: String,
    max_fps: Option<u32>,
    /// `html`, or `svg`: the body is an SVG, drawn as an image filling the
    /// `width` x `height` viewport ([`svg::page`]).
    content: String,
    /// `rgba`, or `png`: the reply's frame is the PNG of the pixels.
    format: String,
}

impl Default for RenderHead {
    fn default() -> Self {
        RenderHead {
            width: None,
            height: None,
            scale: 1.0,
            background: None,
            base_url: None,
            network: None,
            javascript: true,
            measure: "document".into(),
            clip: "content".into(),
            timeout_ms: DEFAULT_TIMEOUT_MS,
            priority: "normal".into(),
            max_fps: None,
            content: "html".into(),
            format: "rgba".into(),
        }
    }
}

/// A checked render request.
#[derive(Clone, Debug)]
struct Render {
    css_width: f64,
    height: Option<f64>,
    scale: f64,
    background: Option<[u8; 3]>,
    base_url: String,
    network: bool,
    javascript: bool,
    measure: String,
    clip_content: bool,
    timeout: Duration,
    prio: u8,
    max_fps: u32,
    /// The body is an SVG: the job loads [`svg::page`] of it, measured by
    /// its image, clipped to the viewport.
    svg: bool,
    /// The reply's frame is a PNG ([`proto::F_PNG`]), encoded on the
    /// encoder thread.
    png: bool,
}

/// A view side in CSS pixels: positive, and times the scale (rounded) at
/// least one pixel and at most [`MAX_SIDE`].
fn check_side(css: f64, scale: f64, what: &str) -> Result<(), String> {
    if !css.is_finite() || css <= 0.0 {
        return Err(format!("{what} must be a positive number"));
    }
    let px = (css * scale).round();
    if px < 1.0 {
        return Err(format!("{what} x scale is below one pixel"));
    }
    if px > MAX_SIDE as f64 {
        return Err(format!("{what} x scale is above {MAX_SIDE} pixels"));
    }
    Ok(())
}

fn check_scale(scale: f64) -> Result<(), String> {
    if !scale.is_finite() || !(0.1..=8.0).contains(&scale) {
        return Err("scale must be between 0.1 and 8".into());
    }
    Ok(())
}

fn parse_render(head: &[u8], live: bool, default_fps: u32) -> Result<Render, String> {
    let h: RenderHead = serde_json::from_slice(head).map_err(|e| format!("bad head: {e}"))?;
    let svg = match h.content.as_str() {
        "html" => false,
        "svg" => true,
        o => return Err(format!("content must be html or svg, not {o}")),
    };
    let png = match h.format.as_str() {
        "rgba" => false,
        "png" => true,
        o => return Err(format!("format must be rgba or png, not {o}")),
    };
    if live && png {
        return Err("format png is for static renders".into());
    }
    if live && svg {
        return Err("content svg is for static renders".into());
    }
    if svg {
        if h.height.is_none() {
            return Err("content svg needs a height".into());
        }
        if h.measure != "document" || h.clip != "content" {
            return Err("content svg sets its own measure and clip".into());
        }
        // The page's own script builds the image (the SVG's scripts never
        // run either way).
        if !h.javascript {
            return Err("content svg needs javascript".into());
        }
    }
    check_scale(h.scale)?;
    let css_width = h.width.ok_or("width is required")?;
    check_side(css_width, h.scale, "width")?;
    if let Some(ht) = h.height {
        check_side(ht, h.scale, "height")?;
        if (css_width * h.scale).round() * (ht * h.scale).round() > MAX_AREA as f64 {
            return Err(format!("width x height is above {MAX_AREA} pixels"));
        }
    }
    let background = match &h.background {
        None => None,
        Some(s) => Some(parse_hex_rgb(s).ok_or(format!("background must be #rrggbb, not {s}"))?),
    };
    let clip_content = match h.clip.as_str() {
        _ if svg => false,
        "content" => true,
        "viewport" => false,
        o => return Err(format!("clip must be content or viewport, not {o}")),
    };
    if !clip_content && h.height.is_none() {
        return Err("clip viewport needs a height".into());
    }
    let prio = match h.priority.as_str() {
        "visible" => 0,
        "normal" => 1,
        "background" => 2,
        o => return Err(format!("priority must be visible, normal or background, not {o}")),
    };
    if h.measure.is_empty() {
        return Err("measure must be document or a CSS selector".into());
    }
    if h.timeout_ms == 0 || h.timeout_ms > MAX_TIMEOUT_MS {
        return Err(format!("timeout_ms must be between 1 and {MAX_TIMEOUT_MS}"));
    }
    let max_fps = h.max_fps.unwrap_or(default_fps);
    if !(1..=240).contains(&max_fps) {
        return Err("max_fps must be between 1 and 240".into());
    }
    Ok(Render {
        css_width,
        height: h.height,
        scale: h.scale,
        background,
        base_url: h.base_url.unwrap_or_else(|| DEFAULT_URL.to_string()),
        network: h.network.unwrap_or(live),
        javascript: h.javascript,
        measure: if svg { svg::MEASURE.to_string() } else { h.measure },
        clip_content,
        timeout: Duration::from_millis(h.timeout_ms),
        prio,
        max_fps,
        svg,
        png,
    })
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct InputHead {
    #[serde(rename = "type")]
    ty: String,
    x: f64,
    y: f64,
    button: u8,
    buttons: u8,
    clicks: u8,
    mods: Vec<String>,
    dx: f64,
    dy: f64,
    key: String,
    code: String,
    text: String,
}

fn parse_input(head: &[u8]) -> Result<InputEvent, String> {
    #[derive(Deserialize)]
    struct Wrap {
        event: InputHead,
    }
    let w: Wrap = serde_json::from_slice(head).map_err(|e| format!("bad input head: {e}"))?;
    let e = w.event;
    let kind = InputKind::parse(&e.ty).ok_or(format!("unknown input type {:?}", e.ty))?;
    for v in [e.x, e.y, e.dx, e.dy] {
        if !v.is_finite() {
            return Err("input coordinates must be finite".into());
        }
    }
    if e.button > 4 {
        return Err("button must be 0 to 4".into());
    }
    let mut mods = 0u8;
    for m in &e.mods {
        mods |= match m.as_str() {
            "shift" => MOD_SHIFT,
            "ctrl" => MOD_CTRL,
            "alt" => MOD_ALT,
            "meta" => MOD_META,
            o => return Err(format!("unknown modifier {o}")),
        };
    }
    let clicks = if e.clicks == 0 && matches!(kind, InputKind::MouseDown | InputKind::MouseUp | InputKind::Click) { 1 } else { e.clicks };
    Ok(InputEvent {
        kind,
        x: e.x,
        y: e.y,
        button: e.button,
        buttons: e.buttons,
        clicks,
        mods,
        dx: e.dx,
        dy: e.dy,
        key: e.key,
        code: e.code,
        text: e.text,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Queued,
    Loading,
    Settling,
    Painting,
    Snapping,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Render,
    Open,
    Load,
    Resize,
    Capture,
}

/// A request that ends with a frame.
struct Job {
    id: u64,
    kind: Kind,
    /// The caller's view (0 for a static render).
    view: u64,
    req: Option<Render>,
    html: Vec<u8>,
    /// The `sum` of the body received, for the reply (hello `sums`).
    sum: Option<String>,
    ev: ViewId,
    phase: Phase,
    token: u64,
    attempts: u32,
    timeout: Duration,
    timed_out: bool,
    /// The page's measured content size; `None` when it never answered.
    content: Option<(f64, f64)>,
    rect: [f64; 4],
    /// The frame size the snapshot of `rect` must have: each side of
    /// `rect` times the scale, rounded; within the limits.
    px: (u32, u32),
    /// The hard deadline of this attempt's current stretch: the load's,
    /// `timeout_ms + 2000` after its start, then the settle's, `painted`'s
    /// and the snapshot's together, `timeout_ms + 2000` after the load; a
    /// resize or capture has one, `timeout_ms + 2000` after its paint.
    hard: Option<TimerKey>,
    /// The settle's fallback timer, while settling.
    ready: Option<TimerKey>,
    truncated: bool,
    prio: u8,
    seq: u64,
    t_queued: Instant,
    t_start: Instant,
    t_loaded: Instant,
    t_ready: Instant,
    t_snap: Instant,
}

impl Job {
    fn new(id: u64, kind: Kind, view: u64, req: Option<Render>, html: Vec<u8>) -> Job {
        let now = Instant::now();
        let timeout = req.as_ref().map(|r| r.timeout).unwrap_or(Duration::from_millis(DEFAULT_TIMEOUT_MS));
        let prio = req.as_ref().map(|r| r.prio).unwrap_or(1);
        Job {
            id,
            kind,
            view,
            req,
            html,
            sum: None,
            ev: 0,
            phase: Phase::Queued,
            token: 0,
            attempts: 0,
            timeout,
            timed_out: false,
            content: None,
            rect: [0.0; 4],
            px: (0, 0),
            hard: None,
            ready: None,
            truncated: false,
            prio,
            seq: 0,
            t_queued: now,
            t_start: now,
            t_loaded: now,
            t_ready: now,
            t_snap: now,
        }
    }
}

/// What a page or snapshot token stands for.
#[derive(Clone, Copy, Debug)]
enum Use {
    Job(u64),
    LiveSnap(u64),
    Eval { job: u64, view: u64 },
}

/// A timer's key in the host's timer map: its deadline and a sequence
/// number. Owners keep it to remove the timer when they end.
type TimerKey = (Instant, u64);

enum Timer {
    /// The job missed its deadline: its load `timeout_ms + 2000` from its
    /// start, or its settle, `painted` and snapshot `timeout_ms + 2000`
    /// from the load; a resize or capture `timeout_ms + 2000` from its
    /// paint.
    Hard {
        job: u64,
    },
    /// No `ready` in time: take the fallback, `timed_out`.
    Ready {
        job: u64,
    },
    /// A dirty live view may be snapshotted now.
    Live {
        view: u64,
    },
    LiveSnapLimit {
        view: u64,
        token: u64,
    },
    InputDirty {
        view: u64,
    },
    Eval {
        token: u64,
    },
}

struct EView {
    spec: ViewSpec,
    job: Option<u64>,
    /// The caller's view id of a live view.
    live: Option<u64>,
}

/// A live snapshot in flight: what the view was when it was asked for.
struct LiveSnap {
    token: u64,
    epoch: u64,
    rect: [f64; 4],
    scale: f64,
    /// The frame size the snapshot must have.
    px: (u32, u32),
    /// Its `LiveSnapLimit` timer.
    limit: TimerKey,
}

/// What a live view's queue holds, in the order the requests came: a
/// request, or a change of its focus the host decided when a request came
/// (it runs where it was decided, behind what came before it).
enum Op {
    Lib(Msg),
    Focus(bool),
}

/// A live view, by the caller's view id.
struct Live {
    ev: ViewId,
    max_fps: u32,
    visible: bool,
    dirty: bool,
    loading: bool,
    opened: bool,
    busy: Option<u64>,
    snapping: Option<LiveSnap>,
    last_snap: Option<Instant>,
    /// The fps cap's timer, when armed.
    fps_timer: Option<TimerKey>,
    /// `InputDirty` timers not yet fired.
    input_timers: Vec<TimerKey>,
    /// Bumped by every hide, resize and load: a live snapshot of an older
    /// epoch is dropped when it comes back.
    epoch: u64,
    last: Option<(ShmMap, u32, u32)>,
    seq: u64,
    clip: [f64; 4],
    background: Option<[u8; 3]>,
    fifo: VecDeque<Op>,
    /// Evals in flight: token to (job, its timeout timer).
    evals: HashMap<u64, (u64, TimerKey)>,
}

pub struct Host {
    rx: Receiver<HostInput>,
    out: Sender<Msg>,
    cfg: HostConfig,
    pid: u32,
    exit: Option<i32>,
    next_ev: ViewId,
    rng: u64,
    timer_seq: u64,
    timers: BTreeMap<(Instant, u64), Timer>,
    jobs: HashMap<u64, Job>,
    queue: BTreeMap<(u8, u64), u64>,
    arrivals: u64,
    slots: Vec<Option<ViewId>>,
    views: HashMap<ViewId, EView>,
    lives: HashMap<u64, Live>,
    /// The live view that has the focus (the caller's view id): at most
    /// one. A live view is created without it; a `focus` input, or a press,
    /// click, key or text input gives it to that view first and takes it
    /// from the one that had it; a `blur` input takes it away. Nothing else
    /// moves it, so a page never keeps a list open while the user is
    /// elsewhere.
    focus: Option<u64>,
    tokens: HashMap<u64, Use>,
    /// The PNG encoder thread's queue, once a render asked for a PNG.
    png_tx: Option<Sender<PngJob>>,
}

/// A frame for the PNG encoder thread: the job's reply head as it would go
/// with the RGBA frame, and that frame.
struct PngJob {
    job: u64,
    head: Value,
    map: ShmMap,
    w: u32,
    h: u32,
    t_queued: Instant,
}

/// The PNG encoder thread (`jnv-web-png`): each frame encoded, copied into
/// a sealed region of its own and sent as the job's reply with `F_PNG`
/// (`stride` the PNG's length), or the job's error reply. It ends when the
/// host drops its queue, after the frame in hand.
fn png_encoder(rx: Receiver<PngJob>, out: Sender<Msg>) {
    for p in rx {
        let t = Instant::now();
        let m = match encode_frame(&p) {
            Ok((fd, len)) => {
                let mut head = p.head;
                head["format"] = json!("png");
                if let Some(o) = head["ms"].as_object_mut() {
                    o.insert("encode".into(), ms(t.elapsed()));
                    o.insert("total".into(), ms(p.t_queued.elapsed()));
                }
                Msg {
                    op: proto::REPLY,
                    flags: proto::F_PNG,
                    job: p.job,
                    width: p.w,
                    height: p.h,
                    stride: len,
                    head: head.to_string().into_bytes(),
                    fd: Some(fd),
                    ..Msg::default()
                }
            }
            Err(e) => {
                let why = format!("could not encode the PNG: {e}");
                log!(Level::Warn, "job {}: {why}", p.job);
                let head = json!({ "error": cut_text(&why), "code": "engine" });
                Msg { op: proto::REPLY, flags: proto::F_ERROR, job: p.job, head: head.to_string().into_bytes(), ..Msg::default() }
            }
        };
        drop(p.map);
        let Some(m) = within_limits(m) else { continue };
        if out.send(m).is_err() {
            return;
        }
    }
}

/// The PNG of a job's frame in a sealed region: its descriptor and length.
fn encode_frame(p: &PngJob) -> Result<(std::os::fd::OwnedFd, u32), String> {
    let png = svg::encode_png(p.map.as_slice(), p.w, p.h)?;
    let len = u32::try_from(png.len()).ok().filter(|&n| n <= proto::MAX_LEN).ok_or_else(|| format!("{} bytes is above the protocol's limit", png.len()))?;
    let mut region = shm::create(png.len()).map_err(|e| format!("no shared memory for it: {e}"))?;
    region.as_mut_slice().copy_from_slice(&png);
    let (fd, _) = region.freeze().map_err(|e| format!("could not seal it: {e}"))?;
    Ok((fd, len))
}

impl Host {
    pub fn new(cfg: HostConfig, rx: Receiver<HostInput>, out: Sender<Msg>) -> Host {
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(1)
            ^ ((std::process::id() as u64) << 32);
        let slots = vec![None; cfg.render_views.max(1)];
        Host {
            rx,
            out,
            cfg,
            pid: std::process::id(),
            exit: None,
            next_ev: 1,
            rng: seed,
            timer_seq: 0,
            timers: BTreeMap::new(),
            jobs: HashMap::new(),
            queue: BTreeMap::new(),
            arrivals: 0,
            slots,
            views: HashMap::new(),
            lives: HashMap::new(),
            focus: None,
            tokens: HashMap::new(),
            png_tx: None,
        }
    }

    /// Hand a frame to the PNG encoder thread, started on first use. A
    /// thread that cannot start, or is gone, fails the job `engine` (and
    /// the next PNG starts a new one).
    fn encode_png(&mut self, p: PngJob) {
        if self.png_tx.is_none() {
            let (tx, rx) = mpsc::channel::<PngJob>();
            let out = self.out.clone();
            match std::thread::Builder::new().name("jnv-web-png".into()).spawn(move || png_encoder(rx, out)) {
                Ok(_) => self.png_tx = Some(tx),
                Err(e) => return self.fail(p.job, 0, "engine", &format!("could not start the PNG encoder: {e}")),
            }
        }
        if let Err(mpsc::SendError(p)) = self.png_tx.as_ref().expect("started").send(p) {
            self.png_tx = None;
            self.fail(p.job, 0, "engine", "the PNG encoder stopped");
        }
    }

    /// The earliest timer, for the loop's wait.
    pub fn next_deadline(&self) -> Option<Instant> {
        self.timers.keys().next().map(|k| k.0)
    }

    /// Wait as `block` says, handle everything queued, fire due timers and
    /// start queued work. Returns the exit code once the helper must exit.
    pub fn turn(&mut self, en: &mut dyn Engine, block: Block) -> Option<i32> {
        let first = match block {
            Block::No => match self.rx.try_recv() {
                Ok(i) => Some(i),
                Err(TryRecvError::Empty) => None,
                Err(TryRecvError::Disconnected) => Some(HostInput::Eof),
            },
            Block::Until(None) => Some(self.rx.recv().unwrap_or(HostInput::Eof)),
            Block::Until(Some(t)) => match self.rx.recv_timeout(t.saturating_duration_since(Instant::now())) {
                Ok(i) => Some(i),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => Some(HostInput::Eof),
            },
        };
        if let Some(i) = first {
            self.handle(en, i);
        }
        while self.exit.is_none() {
            match self.rx.try_recv() {
                Ok(i) => self.handle(en, i),
                Err(_) => break,
            }
        }
        if self.exit.is_none() {
            self.fire_timers(en);
        }
        if self.exit.is_none() {
            self.schedule(en);
        }
        self.exit
    }

    fn handle(&mut self, en: &mut dyn Engine, i: HostInput) {
        match i {
            HostInput::Lib(m) => self.on_lib(en, m),
            HostInput::Engine(e) => self.on_engine(en, e),
            HostInput::Eof => {
                log!(Level::Info, "the library closed the connection; exiting");
                self.exit = Some(0);
            }
            HostInput::Bad(why) => {
                log!(Level::Error, "protocol error from the library: {why}; exiting");
                self.exit = Some(2);
            }
            HostInput::Term => {
                log!(Level::Info, "SIGTERM; exiting");
                self.exit = Some(0);
            }
        }
    }

    fn token(&mut self, u: Use) -> u64 {
        // splitmix64: random-looking tokens a page cannot guess.
        loop {
            self.rng = self.rng.wrapping_add(0x9E37_79B9_7F4A_7C15);
            let mut z = self.rng;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^= z >> 31;
            if z != 0 && !self.tokens.contains_key(&z) {
                self.tokens.insert(z, u);
                return z;
            }
        }
    }

    fn add_timer(&mut self, at: Instant, t: Timer) -> TimerKey {
        self.timer_seq += 1;
        let k = (at, self.timer_seq);
        self.timers.insert(k, t);
        k
    }

    /// Arm the job's hard deadline, `timeout_ms + 2000` from now, unless
    /// one is armed (a load's settle gets its own: `on_loaded`).
    fn arm_hard(&mut self, jid: u64) {
        let Some(timeout) = self.jobs.get(&jid).filter(|j| j.hard.is_none()).map(|j| j.timeout) else { return };
        let k = self.add_timer(Instant::now() + timeout + HARD_EXTRA, Timer::Hard { job: jid });
        self.jobs.get_mut(&jid).expect("checked").hard = Some(k);
    }

    /// A job that ends (or starts over): its token and timers go.
    fn forget_job(&mut self, j: &mut Job) {
        if j.token != 0 {
            self.tokens.remove(&j.token);
            j.token = 0;
        }
        for k in [j.hard.take(), j.ready.take()].into_iter().flatten() {
            self.timers.remove(&k);
        }
    }

    /// Remove everything a closed live view still has armed or in flight.
    fn forget_live(&mut self, l: &mut Live) {
        if let Some(k) = l.fps_timer.take() {
            self.timers.remove(&k);
        }
        for k in l.input_timers.drain(..) {
            self.timers.remove(&k);
        }
        if let Some(s) = l.snapping.take() {
            self.tokens.remove(&s.token);
            self.timers.remove(&s.limit);
        }
        for (token, (_, k)) in l.evals.iter() {
            self.tokens.remove(token);
            self.timers.remove(k);
        }
    }

    /// Each timer its owner does not hold (`stale`: a job's `Hard` or
    /// `Ready` that is not its `hard` or `ready`, a live view's `Live` that
    /// is not its `fps_timer`, a `LiveSnapLimit` that is not the limit of
    /// its view's snapshot in flight, an `InputDirty` not in its view's
    /// `input_timers`, an `Eval` not in its view's `evals`) and each key an
    /// owner holds that no timer of its kind has (`dangling`). Both hold
    /// between any two inputs, so DEBUG reads them exactly at any load.
    fn timer_faults(&self) -> Vec<String> {
        let mut out = Vec::new();
        for (k, t) in &self.timers {
            let (held, what) = match *t {
                Timer::Hard { job } => (self.jobs.get(&job).is_some_and(|j| j.hard == Some(*k)), format!("Hard job {job}")),
                Timer::Ready { job } => (self.jobs.get(&job).is_some_and(|j| j.ready == Some(*k)), format!("Ready job {job}")),
                Timer::Live { view } => (self.lives.get(&view).is_some_and(|l| l.fps_timer == Some(*k)), format!("Live view {view}")),
                Timer::LiveSnapLimit { view, token } => (
                    self.lives.get(&view).and_then(|l| l.snapping.as_ref()).is_some_and(|s| s.token == token && s.limit == *k),
                    format!("LiveSnapLimit view {view}"),
                ),
                Timer::InputDirty { view } => {
                    (self.lives.get(&view).is_some_and(|l| l.input_timers.contains(k)), format!("InputDirty view {view}"))
                }
                Timer::Eval { token } => {
                    let owner = self.lives.iter().find(|(_, l)| l.evals.get(&token).is_some_and(|(_, e)| e == k));
                    let what = match self.tokens.get(&token) {
                        Some(Use::Eval { job, view }) => format!("Eval job {job} view {view}"),
                        _ => "Eval of no eval in flight".to_string(),
                    };
                    (owner.is_some(), what)
                }
            };
            if !held {
                out.push(format!("stale {what}"));
            }
        }
        let has = |k: &TimerKey, f: &dyn Fn(&Timer) -> bool| self.timers.get(k).is_some_and(f);
        let mut jobs: Vec<(&u64, &Job)> = self.jobs.iter().collect();
        jobs.sort_by_key(|(id, _)| **id);
        for (&id, j) in jobs {
            if j.hard.is_some_and(|k| !has(&k, &|t| matches!(t, Timer::Hard { job } if *job == id))) {
                out.push(format!("dangling hard job {id}"));
            }
            if j.ready.is_some_and(|k| !has(&k, &|t| matches!(t, Timer::Ready { job } if *job == id))) {
                out.push(format!("dangling ready job {id}"));
            }
        }
        let mut lives: Vec<(&u64, &Live)> = self.lives.iter().collect();
        lives.sort_by_key(|(v, _)| **v);
        for (&v, l) in lives {
            if l.fps_timer.is_some_and(|k| !has(&k, &|t| matches!(t, Timer::Live { view } if *view == v))) {
                out.push(format!("dangling fps_timer view {v}"));
            }
            if let Some(s) = &l.snapping {
                if !has(&s.limit, &|t| matches!(t, Timer::LiveSnapLimit { view, token } if *view == v && *token == s.token)) {
                    out.push(format!("dangling snapping view {v}"));
                }
            }
            for k in &l.input_timers {
                if !has(k, &|t| matches!(t, Timer::InputDirty { view } if *view == v)) {
                    out.push(format!("dangling input_timers view {v}"));
                }
            }
            for (&tk, (job, k)) in &l.evals {
                if !has(k, &|t| matches!(t, Timer::Eval { token } if *token == tk)) {
                    out.push(format!("dangling evals view {v} job {job}"));
                }
            }
        }
        out
    }

    fn send(&self, m: Msg) {
        let Some(m) = within_limits(m) else { return };
        // A gone writer means the library is gone; the reader's EOF ends us.
        let _ = self.out.send(m);
    }

    fn reply(&self, job: u64, view: u64, head: Value) {
        self.send(Msg { op: proto::REPLY, job, view, head: head.to_string().into_bytes(), ..Msg::default() });
    }

    /// An error reply; its text is cut to [`MAX_ERROR_TEXT`], so the head
    /// stays small whatever the page or the engine said.
    fn fail(&self, job: u64, view: u64, code: &str, why: &str) {
        let why = cut_text(why);
        log!(Level::Debug, "job {job}: {code}: {why}");
        self.send(Msg {
            op: proto::REPLY,
            flags: proto::F_ERROR,
            job,
            view,
            head: json!({ "error": why, "code": code }).to_string().into_bytes(),
            ..Msg::default()
        });
    }

    // ----- requests -----

    fn on_lib(&mut self, en: &mut dyn Engine, m: Msg) {
        log!(Level::Debug, "request op {} job {} view {} ({} + {} bytes)", m.op, m.job, m.view, m.head.len(), m.body.len());
        match m.op {
            proto::RENDER => self.on_render(en, m),
            proto::VIEW_OPEN => self.on_open(en, m),
            proto::VIEW_LOAD
            | proto::VIEW_RESIZE
            | proto::VIEW_CAPTURE
            | proto::VIEW_INPUT
            | proto::VIEW_POST
            | proto::VIEW_EVAL
            | proto::VIEW_VISIBLE => {
                let view = m.view;
                if view == 0 || !self.lives.contains_key(&view) {
                    return self.fail(m.job, view, "bad_request", &format!("no view {view}"));
                }
                if m.op == proto::VIEW_INPUT {
                    self.focus_rule(en, view, &m.head);
                }
                if let Some(live) = self.lives.get_mut(&view) {
                    live.fifo.push_back(Op::Lib(m));
                }
                self.pump(en, view);
            }
            proto::VIEW_CLOSE => {
                if !self.lives.contains_key(&m.view) {
                    return self.fail(m.job, m.view, "bad_request", &format!("no view {}", m.view));
                }
                self.drop_live(en, m.view, "cancelled", "the view was closed", None);
                self.reply(m.job, m.view, json!({ "ok": true }));
            }
            proto::CANCEL => {
                let target = serde_json::from_slice::<Value>(&m.head).ok().and_then(|v| v["target"].as_u64());
                let Some(target) = target else {
                    return self.fail(m.job, 0, "bad_request", "cancel needs a target job");
                };
                let found = self.cancel(en, target);
                self.reply(m.job, 0, json!({ "ok": true, "found": found }));
            }
            proto::PING => self.reply(m.job, 0, json!({ "ok": true, "pid": self.pid })),
            proto::SHUTDOWN => {
                log!(Level::Info, "shutdown requested");
                self.reply(m.job, 0, json!({ "ok": true }));
                self.exit = Some(0);
            }
            proto::DEBUG => {
                let pooled = self.slots.iter().filter(|s| s.is_some()).count();
                self.reply(
                    m.job,
                    0,
                    json!({
                        "pids": en.pids(),
                        "chromes": en.scales(),
                        "views": self.lives.len(),
                        "pooled": pooled,
                        "queue": self.queue.len(),
                        "timers": self.timers.len(),
                        "timer_faults": self.timer_faults(),
                        "fds": open_fds(),
                        "app": en.app_state(),
                    }),
                );
            }
            proto::HELLO => self.fail(m.job, m.view, "bad_request", "hello was already done"),
            op => self.fail(m.job, m.view, "bad_request", &format!("unknown op {op}")),
        }
    }

    /// The `sum` a reply names for this body, when the hello asked for sums.
    fn sum_of(&self, body: &[u8]) -> Option<String> {
        self.cfg.sums.then(|| fnv1a64(body))
    }

    fn job_in_use(&self, job: u64) -> bool {
        self.jobs.contains_key(&job) || self.tokens.values().any(|u| matches!(u, Use::Eval { job: j, .. } if *j == job))
    }

    fn on_render(&mut self, en: &mut dyn Engine, m: Msg) {
        let r = match parse_render(&m.head, false, self.cfg.max_fps) {
            Ok(r) => r,
            Err(e) => return self.fail(m.job, 0, "bad_request", &e),
        };
        if self.job_in_use(m.job) {
            return self.fail(m.job, 0, "bad_request", &format!("job {} is already in flight", m.job));
        }
        // The sum names the body received, an SVG's included.
        let sum = self.sum_of(&m.body);
        let html = if r.svg { svg::page(&m.body) } else { m.body };
        let mut j = Job::new(m.job, Kind::Render, 0, Some(r), html);
        j.sum = sum;
        j.seq = self.arrivals;
        self.arrivals += 1;
        self.queue.insert((j.prio, j.seq), j.id);
        self.jobs.insert(j.id, j);
        // At once, so a render that finds a free view starts before the
        // requests behind it are even read.
        self.schedule(en);
    }

    fn on_open(&mut self, en: &mut dyn Engine, m: Msg) {
        if m.view == 0 {
            return self.fail(m.job, 0, "bad_request", "a view id must not be 0");
        }
        if self.lives.contains_key(&m.view) {
            return self.fail(m.job, m.view, "bad_request", &format!("view {} is already open", m.view));
        }
        let r = match parse_render(&m.head, true, self.cfg.max_fps) {
            Ok(r) => r,
            Err(e) => return self.fail(m.job, m.view, "bad_request", &e),
        };
        if self.job_in_use(m.job) {
            return self.fail(m.job, m.view, "bad_request", &format!("job {} is already in flight", m.job));
        }
        let spec = ViewSpec {
            css_width: r.css_width,
            css_height: r.height.unwrap_or(INITIAL_CSS_HEIGHT),
            scale: r.scale,
            network: r.network,
            javascript: r.javascript,
            live: true,
        };
        let ev = self.next_ev;
        self.next_ev += 1;
        if let Err(e) = en.create(ev, &spec) {
            return self.fail(m.job, m.view, "engine", &format!("could not create a view: {e}"));
        }
        self.views.insert(ev, EView { spec, job: Some(m.job), live: Some(m.view) });
        self.lives.insert(
            m.view,
            Live {
                ev,
                max_fps: r.max_fps,
                visible: true,
                dirty: false,
                loading: true,
                opened: false,
                busy: Some(m.job),
                snapping: None,
                last_snap: None,
                fps_timer: None,
                input_timers: Vec::new(),
                epoch: 0,
                last: None,
                seq: 0,
                clip: [0.0, 0.0, r.css_width, INITIAL_CSS_HEIGHT],
                background: r.background,
                fifo: VecDeque::new(),
                evals: HashMap::new(),
            },
        );
        let mut j = Job::new(m.job, Kind::Open, m.view, Some(r), m.body);
        j.sum = self.sum_of(&j.html);
        j.ev = ev;
        self.jobs.insert(j.id, j);
        self.begin_load(en, m.job);
    }

    /// The focus rule at the arrival of an input for live view `view`
    /// (its head unparsed: one that does not parse moves no focus and fails
    /// at its turn). A giver into a view without the focus queues the loss
    /// for the view that had it and the gain for this one, ahead of the
    /// input; a `blur` to the view that has it queues its loss.
    fn focus_rule(&mut self, en: &mut dyn Engine, view: u64, head: &[u8]) {
        let Ok(e) = parse_input(head) else { return };
        let gives = matches!(e.kind, InputKind::Focus | InputKind::MouseDown | InputKind::Click | InputKind::KeyDown | InputKind::KeyUp | InputKind::Text);
        if gives && self.focus != Some(view) {
            if let Some(old) = self.focus.take() {
                if let Some(l) = self.lives.get_mut(&old) {
                    l.fifo.push_back(Op::Focus(false));
                }
                self.pump(en, old);
            }
            self.focus = Some(view);
            if let Some(l) = self.lives.get_mut(&view) {
                l.fifo.push_back(Op::Focus(true));
            }
        } else if e.kind == InputKind::Blur && self.focus == Some(view) {
            self.focus = None;
            if let Some(l) = self.lives.get_mut(&view) {
                l.fifo.push_back(Op::Focus(false));
            }
        }
    }

    /// Run what can run of a live view's queued requests, in order.
    fn pump(&mut self, en: &mut dyn Engine, view: u64) {
        loop {
            let Some(live) = self.lives.get_mut(&view) else { return };
            let Some(front) = live.fifo.front() else { break };
            let exclusive = matches!(front, Op::Lib(m) if matches!(m.op, proto::VIEW_LOAD | proto::VIEW_RESIZE | proto::VIEW_CAPTURE));
            if live.loading || (exclusive && live.busy.is_some()) {
                break;
            }
            match live.fifo.pop_front().expect("front exists") {
                Op::Lib(m) => self.run_view_op(en, view, m),
                Op::Focus(on) => self.run_focus(en, view, on),
            }
        }
        self.maybe_snap(en, view);
    }

    /// A focus change of a live view at its turn: to the engine, once, and
    /// the view may have changed (its page redraws its focus); no reply.
    fn run_focus(&mut self, en: &mut dyn Engine, view: u64, on: bool) {
        let Some(live) = self.lives.get(&view) else { return };
        let ev = live.ev;
        let kind = if on { InputKind::Focus } else { InputKind::Blur };
        en.input(ev, &InputEvent { kind, x: 0.0, y: 0.0, button: 0, buttons: 0, clicks: 0, mods: 0, dx: 0.0, dy: 0.0, key: String::new(), code: String::new(), text: String::new() });
        let k = self.add_timer(Instant::now() + INPUT_SETTLE, Timer::InputDirty { view });
        self.lives.get_mut(&view).expect("checked").input_timers.push(k);
    }

    fn run_view_op(&mut self, en: &mut dyn Engine, view: u64, m: Msg) {
        let Some(live) = self.lives.get(&view) else { return };
        let ev = live.ev;
        match m.op {
            proto::VIEW_LOAD => {
                let r = match parse_render(&m.head, true, live.max_fps) {
                    Ok(r) => r,
                    Err(e) => return self.fail(m.job, view, "bad_request", &e),
                };
                if self.job_in_use(m.job) {
                    return self.fail(m.job, view, "bad_request", &format!("job {} is already in flight", m.job));
                }
                let spec = ViewSpec {
                    css_width: r.css_width,
                    css_height: r.height.unwrap_or(INITIAL_CSS_HEIGHT),
                    scale: r.scale,
                    network: r.network,
                    javascript: r.javascript,
                    live: true,
                };
                if let Some(v) = self.views.get_mut(&ev) {
                    if v.spec != spec {
                        en.resize(ev, spec.css_width, spec.css_height, spec.scale);
                        v.spec = spec;
                    }
                    v.job = Some(m.job);
                }
                let live = self.lives.get_mut(&view).expect("checked");
                live.loading = true;
                live.busy = Some(m.job);
                // A live snapshot in flight shows the old document.
                live.epoch += 1;
                live.max_fps = r.max_fps;
                live.background = r.background;
                let mut j = Job::new(m.job, Kind::Load, view, Some(r), m.body);
                j.sum = self.sum_of(&j.html);
                j.ev = ev;
                self.jobs.insert(j.id, j);
                self.begin_load(en, m.job);
            }
            proto::VIEW_RESIZE => {
                let v: Value = serde_json::from_slice(&m.head).unwrap_or(Value::Null);
                let cur_scale = self.views.get(&ev).map(|v| v.spec.scale).unwrap_or(1.0);
                let (w, h) = (v["width"].as_f64(), v["height"].as_f64());
                let scale = v["scale"].as_f64().unwrap_or(cur_scale);
                let (Some(w), Some(h)) = (w, h) else {
                    return self.fail(m.job, view, "bad_request", "resize needs width and height");
                };
                let checked = check_scale(scale)
                    .and_then(|_| check_side(w, scale, "width"))
                    .and_then(|_| check_side(h, scale, "height"))
                    .and_then(|_| {
                        if (w * scale).round() * (h * scale).round() > MAX_AREA as f64 {
                            Err(format!("width x height is above {MAX_AREA} pixels"))
                        } else {
                            Ok(())
                        }
                    });
                if let Err(e) = checked {
                    return self.fail(m.job, view, "bad_request", &e);
                }
                if self.job_in_use(m.job) {
                    return self.fail(m.job, view, "bad_request", &format!("job {} is already in flight", m.job));
                }
                en.resize(ev, w, h, scale);
                if let Some(evw) = self.views.get_mut(&ev) {
                    evw.spec.css_width = w;
                    evw.spec.css_height = h;
                    evw.spec.scale = scale;
                    evw.job = Some(m.job);
                }
                let live = self.lives.get_mut(&view).expect("checked");
                live.clip = [0.0, 0.0, w, h];
                live.busy = Some(m.job);
                // A live snapshot in flight has the old size.
                live.epoch += 1;
                let mut j = Job::new(m.job, Kind::Resize, view, None, Vec::new());
                j.ev = ev;
                j.rect = [0.0, 0.0, w, h];
                j.px = frame_px(w, h, scale);
                j.timeout = Duration::from_millis(v["timeout_ms"].as_u64().unwrap_or(DEFAULT_TIMEOUT_MS).clamp(1, MAX_TIMEOUT_MS));
                self.jobs.insert(j.id, j);
                self.paint(en, m.job);
            }
            proto::VIEW_CAPTURE => {
                let v: Value = serde_json::from_slice(&m.head).unwrap_or(Value::Null);
                let clip: Option<Vec<f64>> = v["clip"].as_array().map(|a| a.iter().filter_map(Value::as_f64).collect());
                let Some(spec) = self.views.get(&ev).map(|v| v.spec.clone()) else { return };
                let rect = match clip.as_deref() {
                    Some(&[x, y, w, h]) => [x, y, w, h],
                    _ => return self.fail(m.job, view, "bad_request", "capture needs clip [x, y, w, h]"),
                };
                let eps = 1e-6;
                let inside = rect.iter().all(|c| c.is_finite())
                    && rect[0] >= 0.0
                    && rect[1] >= 0.0
                    && rect[2] > 0.0
                    && rect[3] > 0.0
                    && rect[0] + rect[2] <= spec.css_width + eps
                    && rect[1] + rect[3] <= spec.css_height + eps;
                if !inside {
                    return self.fail(m.job, view, "bad_request", "the clip is not inside the view");
                }
                let (wp, hp) = ((rect[2] * spec.scale).round(), (rect[3] * spec.scale).round());
                if wp < 1.0 || hp < 1.0 {
                    return self.fail(m.job, view, "bad_request", "the clip x scale is below one pixel");
                }
                if wp > MAX_SIDE as f64 || hp > MAX_SIDE as f64 || wp * hp > MAX_AREA as f64 {
                    return self.fail(m.job, view, "bad_request", "the clip is above the frame size limits");
                }
                if self.job_in_use(m.job) {
                    return self.fail(m.job, view, "bad_request", &format!("job {} is already in flight", m.job));
                }
                if let Some(evw) = self.views.get_mut(&ev) {
                    evw.job = Some(m.job);
                }
                self.lives.get_mut(&view).expect("checked").busy = Some(m.job);
                let mut j = Job::new(m.job, Kind::Capture, view, None, Vec::new());
                j.ev = ev;
                j.rect = rect;
                j.px = frame_px(rect[2], rect[3], spec.scale);
                j.timeout = Duration::from_millis(v["timeout_ms"].as_u64().unwrap_or(DEFAULT_TIMEOUT_MS).clamp(1, MAX_TIMEOUT_MS));
                self.jobs.insert(j.id, j);
                self.paint(en, m.job);
            }
            proto::VIEW_INPUT => match parse_input(&m.head) {
                // The change itself was queued at its arrival.
                Ok(e) if matches!(e.kind, InputKind::Focus | InputKind::Blur) => self.reply(m.job, view, json!({ "ok": true })),
                Ok(e) => {
                    en.input(ev, &e);
                    self.reply(m.job, view, json!({ "ok": true }));
                    let k = self.add_timer(Instant::now() + INPUT_SETTLE, Timer::InputDirty { view });
                    self.lives.get_mut(&view).expect("checked").input_timers.push(k);
                }
                Err(e) => self.fail(m.job, view, "bad_request", &e),
            },
            proto::VIEW_POST => match serde_json::from_slice::<Value>(&m.body) {
                Ok(v) => {
                    en.run_js(ev, &format!("jupynvim._recv({v})"));
                    self.reply(m.job, view, json!({ "ok": true }));
                }
                Err(e) => self.fail(m.job, view, "bad_request", &format!("a post body must be JSON: {e}")),
            },
            proto::VIEW_EVAL => {
                let Ok(src) = String::from_utf8(m.body) else {
                    return self.fail(m.job, view, "bad_request", "the script is not UTF-8");
                };
                if self.job_in_use(m.job) {
                    return self.fail(m.job, view, "bad_request", &format!("job {} is already in flight", m.job));
                }
                let timeout = serde_json::from_slice::<Value>(&m.head)
                    .ok()
                    .and_then(|v| v["timeout_ms"].as_u64())
                    .unwrap_or(DEFAULT_TIMEOUT_MS)
                    .clamp(1, MAX_TIMEOUT_MS);
                let token = self.token(Use::Eval { job: m.job, view });
                let quoted = Value::String(src).to_string();
                en.run_js(ev, &format!("jupynvim._eval(\"{token}\",{quoted})"));
                let k = self.add_timer(Instant::now() + Duration::from_millis(timeout), Timer::Eval { token });
                self.lives.get_mut(&view).expect("checked").evals.insert(token, (m.job, k));
            }
            proto::VIEW_VISIBLE => {
                let vis = serde_json::from_slice::<Value>(&m.head).ok().and_then(|v| v["visible"].as_bool());
                let Some(vis) = vis else {
                    return self.fail(m.job, view, "bad_request", "visible needs a boolean");
                };
                let live = self.lives.get_mut(&view).expect("checked");
                live.visible = vis;
                if !vis {
                    // A live snapshot in flight must not go out after the
                    // reply below.
                    live.epoch += 1;
                }
                self.reply(m.job, view, json!({ "ok": true }));
            }
            _ => {}
        }
    }

    // ----- the render queue -----

    /// Start queued renders on free pooled views, highest priority first.
    /// A resent render (a job with `attempts > 0`) gets a new view.
    fn schedule(&mut self, en: &mut dyn Engine) {
        while let Some((&key, &jid)) = self.queue.iter().next() {
            let Some(spec) = self.jobs.get(&jid).and_then(|j| j.req.as_ref()).map(|r| ViewSpec {
                css_width: r.css_width,
                css_height: r.height.unwrap_or(INITIAL_CSS_HEIGHT),
                scale: r.scale,
                network: r.network,
                javascript: r.javascript,
                live: false,
            }) else {
                self.queue.remove(&key);
                continue;
            };
            let idle = |s: &Option<ViewId>, views: &HashMap<ViewId, EView>| match s {
                Some(v) => views.get(v).is_some_and(|e| e.job.is_none()),
                None => false,
            };
            // A render resent after a page crash never reuses a view: a
            // pooled view may share the dead page process, its own crash
            // still on the way.
            let fresh = self.jobs.get(&jid).is_some_and(|j| j.attempts > 0);
            let slot = if fresh {
                self.slots
                    .iter()
                    .position(|s| s.is_none())
                    .or_else(|| self.slots.iter().position(|s| idle(s, &self.views)))
            } else {
                self.slots
                    .iter()
                    .position(|s| idle(s, &self.views) && s.and_then(|v| self.views.get(&v)).is_some_and(|e| e.spec == spec))
                    .or_else(|| self.slots.iter().position(|s| idle(s, &self.views)))
                    .or_else(|| self.slots.iter().position(|s| s.is_none()))
            };
            let Some(i) = slot else { break };
            self.queue.remove(&key);
            if fresh {
                if let Some(v) = self.slots[i] {
                    en.destroy(v);
                    self.views.remove(&v);
                    self.slots[i] = None;
                }
            }
            let ev = match self.slots[i] {
                Some(v) => {
                    let e = self.views.get_mut(&v).expect("slot view exists");
                    if e.spec.network != spec.network || e.spec.javascript != spec.javascript {
                        en.destroy(v);
                        self.views.remove(&v);
                        self.slots[i] = None;
                        None
                    } else {
                        if e.spec != spec {
                            en.resize(v, spec.css_width, spec.css_height, spec.scale);
                            e.spec = spec.clone();
                        }
                        Some(v)
                    }
                }
                None => None,
            };
            let ev = match ev {
                Some(v) => v,
                None => {
                    let v = self.next_ev;
                    self.next_ev += 1;
                    if let Err(e) = en.create(v, &spec) {
                        self.jobs.remove(&jid);
                        self.fail(jid, 0, "engine", &format!("could not create a view: {e}"));
                        continue;
                    }
                    self.views.insert(v, EView { spec, job: None, live: None });
                    self.slots[i] = Some(v);
                    v
                }
            };
            self.views.get_mut(&ev).expect("view exists").job = Some(jid);
            let j = self.jobs.get_mut(&jid).expect("queued job exists");
            j.ev = ev;
            j.t_start = Instant::now();
            self.begin_load(en, jid);
        }
    }

    fn destroy_pooled(&mut self, en: &mut dyn Engine, ev: ViewId) {
        en.destroy(ev);
        self.views.remove(&ev);
        for s in self.slots.iter_mut() {
            if *s == Some(ev) {
                *s = None;
            }
        }
    }

    // ----- job phases -----

    /// Move a job to its next phase: the old phase's token and the settle
    /// timer go (the hard deadline stays).
    fn set_phase(&mut self, jid: u64, phase: Phase, token: Option<u64>) -> Option<(ViewId, Duration)> {
        let j = self.jobs.get_mut(&jid)?;
        log!(Level::Debug, "job {jid}: {:?} on view {}", phase, j.ev);
        let old = j.token;
        let old_ready = j.ready.take();
        j.phase = phase;
        j.token = token.unwrap_or(0);
        let out = (j.ev, j.timeout);
        if old != 0 {
            self.tokens.remove(&old);
        }
        if let Some(k) = old_ready {
            self.timers.remove(&k);
        }
        Some(out)
    }

    fn begin_load(&mut self, en: &mut dyn Engine, jid: u64) {
        let Some((ev, _)) = self.set_phase(jid, Phase::Loading, None) else { return };
        self.arm_hard(jid);
        let j = self.jobs.get(&jid).expect("job exists");
        let base = j.req.as_ref().map(|r| r.base_url.clone()).unwrap_or_else(|| DEFAULT_URL.to_string());
        en.load(ev, &j.html, &base);
    }

    fn on_loaded(&mut self, en: &mut dyn Engine, ev: ViewId, ok: bool, error: Option<String>) {
        let Some(jid) = self.views.get(&ev).and_then(|v| v.job) else { return };
        if self.jobs.get(&jid).map(|j| j.phase) != Some(Phase::Loading) {
            return;
        }
        if !ok {
            let why = error.unwrap_or_else(|| "the document did not load".into());
            return self.end_fail(en, jid, "engine", &why, false, "");
        }
        let token = self.token(Use::Job(jid));
        let Some((ev, timeout)) = self.set_phase(jid, Phase::Settling, Some(token)) else { return };
        // The settle, paint and snapshot have their own deadline from the
        // load, so a slow load never cuts the page's own timed-out answer
        // or the fallback short.
        if let Some(k) = self.jobs.get_mut(&jid).and_then(|j| j.hard.take()) {
            self.timers.remove(&k);
        }
        self.arm_hard(jid);
        let j = self.jobs.get_mut(&jid).expect("job exists");
        j.t_loaded = Instant::now();
        let r = j.req.as_ref().expect("a loading job has a request");
        let measure = Value::String(r.measure.clone()).to_string();
        // The page is measured at the viewport the engine gives this view
        // (none to wait for: -1), by its boxes under a page zoom.
        let (viewport, zoom) = self.views.get(&ev).map_or((None, 1.0), |v| (en.page_viewport(ev, &v.spec), en.page_zoom(ev, &v.spec)));
        let (vw, vh) = viewport.unwrap_or((-1.0, -1.0));
        // The settle ends with this job's snapshot.
        en.prepare_snapshot(ev);
        en.run_js(ev, &format!("jupynvim._settle(\"{token}\",{measure},{},{vw},{vh},{zoom})", timeout.as_millis()));
        // The page's own timed-out answer comes a few frames after
        // `timeout`; the fallback waits for it.
        let k = self.add_timer(Instant::now() + timeout + READY_GRACE, Timer::Ready { job: jid });
        self.jobs.get_mut(&jid).expect("job exists").ready = Some(k);
    }

    /// The page is ready, or never answered (`measured` is `None`): clip,
    /// frame size, resize. Without a measure the clip is the fallback: the
    /// full width by the request's height, else [`FALLBACK_CSS_HEIGHT`].
    fn layout(&mut self, en: &mut dyn Engine, jid: u64, measured: Option<(f64, f64)>, timed_out: bool) {
        let Some(j) = self.jobs.get_mut(&jid) else { return };
        let Some(r) = j.req.clone() else { return };
        let Some(spec) = self.views.get(&j.ev).map(|v| v.spec.clone()) else { return };
        let scale = spec.scale;
        // A content clip is at least one pixel each way (1 / scale CSS
        // pixels, and 1 CSS pixel) and never wider than the view, which
        // `check_side` keeps at one pixel or more.
        let least = (1.0 / scale).max(1.0);
        // The whole CSS pixel at or above a measured side, less the
        // layout's own unit: a box's float noise adds no pixel.
        let whole = |c: f64| (c - 1.0 / 64.0).ceil();
        let (clip_w, mut clip_h) = match measured {
            Some((cw, ch)) => (
                if r.clip_content { whole(cw).max(least).min(spec.css_width) } else { spec.css_width },
                if r.clip_content { whole(ch).max(least) } else { spec.css_height },
            ),
            None => (spec.css_width, r.height.unwrap_or(FALLBACK_CSS_HEIGHT)),
        };
        let w_px = ((clip_w * scale).round() as u64).max(1);
        let mut h_px = ((clip_h * scale).round() as u64).max(1);
        let mut truncated = false;
        if h_px > MAX_SIDE as u64 {
            h_px = MAX_SIDE as u64;
            truncated = true;
        }
        if w_px * h_px > MAX_AREA {
            h_px = MAX_AREA / w_px;
            truncated = true;
        }
        if truncated {
            clip_h = h_px as f64 / scale;
        }
        j.content = measured;
        j.rect = [0.0, 0.0, clip_w, clip_h];
        j.px = frame_px(clip_w, clip_h, scale);
        j.truncated = truncated;
        j.timed_out |= timed_out;
        j.t_ready = Instant::now();
        let ev = j.ev;
        if spec.css_height != clip_h {
            en.resize(ev, spec.css_width, clip_h, scale);
            if let Some(v) = self.views.get_mut(&ev) {
                v.spec.css_height = clip_h;
            }
        }
        self.paint(en, jid);
    }

    /// Ask the page for `painted` once its viewport is the one the engine
    /// gives the view's size (an engine may apply a resize a little later;
    /// `Engine::paint`) and it has painted.
    fn paint(&mut self, en: &mut dyn Engine, jid: u64) {
        let token = self.token(Use::Job(jid));
        let Some((ev, _)) = self.set_phase(jid, Phase::Painting, Some(token)) else { return };
        // A resize or capture starts here; a load armed it already.
        self.arm_hard(jid);
        let (w, h) = self.views.get(&ev).and_then(|v| en.page_viewport(ev, &v.spec)).unwrap_or((-1.0, -1.0));
        en.paint(ev, &token.to_string(), w, h);
    }

    fn snap(&mut self, en: &mut dyn Engine, jid: u64) {
        let token = self.token(Use::Job(jid));
        let Some((ev, _)) = self.set_phase(jid, Phase::Snapping, Some(token)) else { return };
        let j = self.jobs.get_mut(&jid).expect("job exists");
        j.t_snap = Instant::now();
        let rect = j.rect;
        en.snapshot(ev, rect, token);
    }

    /// A job's frame: check its size, normalize, reply, and move the view
    /// along. A snapshot that is not the job's frame size (or is outside
    /// the limits) fails the job `engine`: no frame may break the
    /// protocol's limits or disagree with its own head.
    fn end_frame(&mut self, en: &mut dyn Engine, jid: u64, s: Snapshot) {
        let (bg, want) = match self.jobs.get(&jid) {
            Some(j) if j.kind == Kind::Capture || j.kind == Kind::Resize => (self.lives.get(&j.view).and_then(|l| l.background), j.px),
            Some(j) => (j.req.as_ref().and_then(|r| r.background), j.px),
            None => return,
        };
        let (w, h) = (s.width, s.height);
        if (w, h) != want || !frame_size_ok(w, h) {
            let why = format!("the engine's snapshot is {w} x {h} pixels, not the frame's {} x {}", want.0, want.1);
            log!(Level::Warn, "job {jid}: {why}");
            return self.end_fail(en, jid, "engine", &why, false, "");
        }
        let region = match frame::normalize(s, bg) {
            Ok(r) => r,
            Err(e) => return self.end_fail(en, jid, "engine", &format!("bad snapshot: {e}"), false, ""),
        };
        let (fd, map) = match region.freeze() {
            Ok(x) => x,
            Err(e) => return self.end_fail(en, jid, "engine", &format!("could not seal the frame: {e}"), false, ""),
        };
        let mut j = self.jobs.remove(&jid).expect("job exists");
        self.forget_job(&mut j);
        let now = Instant::now();
        let [_, _, cw, chh] = j.rect;
        let mut head = json!({ "ok": true, "scale": self.views.get(&j.ev).map(|v| v.spec.scale).unwrap_or(1.0), "width": w, "height": h });
        let o = head.as_object_mut().expect("an object");
        match j.kind {
            Kind::Render | Kind::Open | Kind::Load => {
                o.insert("engine".into(), json!(en.name()));
                o.insert("css_width".into(), num(cw));
                o.insert("css_height".into(), num(chh));
                // Null when the page never answered: no size was measured.
                o.insert("content_width".into(), j.content.map_or(Value::Null, |c| json!(c.0)));
                o.insert("content_height".into(), j.content.map_or(Value::Null, |c| json!(c.1)));
                o.insert("truncated".into(), json!(j.truncated));
                o.insert("timed_out".into(), json!(j.timed_out));
                if let Some(sum) = j.sum.take() {
                    o.insert("sum".into(), json!(sum));
                }
                o.insert(
                    "ms".into(),
                    json!({
                        "queue": ms(j.t_start - j.t_queued),
                        "load": ms(j.t_loaded.saturating_duration_since(j.t_start)),
                        "settle": ms(j.t_ready.saturating_duration_since(j.t_loaded)),
                        "snap": ms(now.saturating_duration_since(j.t_snap)),
                        "total": ms(now - j.t_queued),
                    }),
                );
            }
            Kind::Resize => {
                o.insert("css_width".into(), num(cw));
                o.insert("css_height".into(), num(chh));
            }
            Kind::Capture => {
                o.insert("clip".into(), json!(j.rect.iter().map(|&c| num(c)).collect::<Vec<_>>()));
            }
        }
        let mut map = Some(map);
        let seq = match j.kind {
            Kind::Open | Kind::Load | Kind::Resize => {
                let live = self.lives.get_mut(&j.view).expect("a live job has its view");
                live.seq += 1;
                live.last = map.take().map(|m| (m, w, h));
                live.clip = j.rect;
                live.epoch += 1;
                live.seq
            }
            _ => 0,
        };
        // Only a static render asks for a PNG (`parse_render`).
        if let Some(map) = map.filter(|_| j.req.as_ref().is_some_and(|r| r.png)) {
            // Encoded off this thread from the sealed frame; the view
            // takes its next job meanwhile.
            drop(fd);
            self.encode_png(PngJob { job: j.id, head, map, w, h, t_queued: j.t_queued });
        } else {
            self.send(Msg {
                op: proto::REPLY,
                job: j.id,
                view: j.view,
                width: w,
                height: h,
                stride: w * 4,
                seq,
                head: head.to_string().into_bytes(),
                fd: Some(fd),
                ..Msg::default()
            });
        }
        if let Some(v) = self.views.get_mut(&j.ev) {
            v.job = None;
        }
        match j.kind {
            Kind::Render => self.schedule(en),
            Kind::Open | Kind::Load => {
                en.run_js(j.ev, "jupynvim._live(true)");
                let live = self.lives.get_mut(&j.view).expect("checked");
                live.loading = false;
                live.opened = true;
                live.busy = None;
                self.pump(en, j.view);
            }
            Kind::Resize | Kind::Capture => {
                if let Some(live) = self.lives.get_mut(&j.view) {
                    live.busy = None;
                }
                self.pump(en, j.view);
            }
        }
    }

    /// A job failed. `destroy`: its view is given up (a pooled view is
    /// replaced later; a live view is lost, with an `EV_VIEW_LOST` of
    /// `lost` when it had opened). A live view's resize or capture gives
    /// the view up only with a `lost` reason (the hard timeout: its page no
    /// longer answers); a cancelled one leaves the view as it is.
    fn end_fail(&mut self, en: &mut dyn Engine, jid: u64, code: &str, why: &str, destroy: bool, lost: &str) {
        let Some(mut j) = self.jobs.remove(&jid) else { return };
        self.forget_job(&mut j);
        self.fail(j.id, j.view, code, why);
        match j.kind {
            Kind::Render => {
                if destroy && j.ev != 0 {
                    self.destroy_pooled(en, j.ev);
                } else if let Some(v) = self.views.get_mut(&j.ev) {
                    v.job = None;
                }
                self.schedule(en);
            }
            Kind::Open | Kind::Load => {
                if let Some(live) = self.lives.get_mut(&j.view) {
                    live.busy = None;
                }
                if j.kind == Kind::Open || destroy {
                    let lost = if j.kind == Kind::Load && !lost.is_empty() { Some(lost) } else { None };
                    self.drop_live(en, j.view, code, &format!("the view's document failed: {why}"), lost);
                } else {
                    if let Some(v) = self.views.get_mut(&j.ev) {
                        v.job = None;
                    }
                    if let Some(live) = self.lives.get_mut(&j.view) {
                        live.loading = false;
                    }
                    self.pump(en, j.view);
                }
            }
            Kind::Resize | Kind::Capture => {
                if destroy && !lost.is_empty() {
                    return self.drop_live(en, j.view, code, &format!("the view's page stopped answering: {why}"), Some(lost));
                }
                if let Some(v) = self.views.get_mut(&j.ev) {
                    v.job = None;
                }
                if let Some(live) = self.lives.get_mut(&j.view) {
                    live.busy = None;
                }
                self.pump(en, j.view);
            }
        }
    }

    /// Close a live view: destroy it, fail everything waiting on it with
    /// `code`, and tell the library it is lost when it had opened.
    fn drop_live(&mut self, en: &mut dyn Engine, view: u64, code: &str, why: &str, lost: Option<&str>) {
        let Some(mut live) = self.lives.remove(&view) else { return };
        if self.focus == Some(view) {
            self.focus = None;
        }
        en.destroy(live.ev);
        self.views.remove(&live.ev);
        if let Some(jid) = live.busy {
            if let Some(mut j) = self.jobs.remove(&jid) {
                self.forget_job(&mut j);
                self.fail(j.id, view, code, why);
            }
        }
        for op in &live.fifo {
            if let Op::Lib(m) = op {
                self.fail(m.job, view, code, why);
            }
        }
        for (job, _) in live.evals.values() {
            self.fail(*job, view, code, why);
        }
        self.forget_live(&mut live);
        if let (Some(reason), true) = (lost, live.opened) {
            self.send(Msg {
                op: proto::EV_VIEW_LOST,
                view,
                head: json!({ "view": view, "reason": reason }).to_string().into_bytes(),
                ..Msg::default()
            });
        }
    }

    fn cancel(&mut self, en: &mut dyn Engine, target: u64) -> bool {
        if let Some(j) = self.jobs.get(&target) {
            match (j.kind, j.phase) {
                (Kind::Render, Phase::Queued) => {
                    let key = (j.prio, j.seq);
                    self.queue.remove(&key);
                    self.jobs.remove(&target);
                    self.fail(target, 0, "cancelled", "cancelled");
                }
                (Kind::Load, _) => self.end_fail(en, target, "cancelled", "cancelled", true, "cancelled"),
                _ => self.end_fail(en, target, "cancelled", "cancelled", true, ""),
            }
            return true;
        }
        let queued = self.lives.iter().find_map(|(v, l)| l.fifo.iter().position(|op| matches!(op, Op::Lib(m) if m.job == target)).map(|p| (*v, p)));
        if let Some((view, pos)) = queued {
            if let Some(Op::Lib(m)) = self.lives.get_mut(&view).and_then(|l| l.fifo.remove(pos)) {
                self.fail(m.job, view, "cancelled", "cancelled");
            }
            self.pump(en, view);
            return true;
        }
        let eval = self.tokens.iter().find_map(|(t, u)| match u {
            Use::Eval { job, view } if *job == target => Some((*t, *view)),
            _ => None,
        });
        if let Some((token, view)) = eval {
            self.end_eval(token, view);
            self.fail(target, view, "cancelled", "cancelled");
            return true;
        }
        false
    }

    /// An eval answered, timed out or was cancelled: its token and timer go.
    fn end_eval(&mut self, token: u64, view: u64) {
        self.tokens.remove(&token);
        if let Some((_, k)) = self.lives.get_mut(&view).and_then(|l| l.evals.remove(&token)) {
            self.timers.remove(&k);
        }
    }

    // ----- engine events -----

    fn on_engine(&mut self, en: &mut dyn Engine, e: EngineEvent) {
        if crate::log::enabled(Level::Debug) {
            match &e {
                EngineEvent::Loaded { view, ok, .. } => log!(Level::Debug, "view {view}: loaded ok={ok}"),
                EngineEvent::Page { view, json } => {
                    log!(Level::Debug, "view {view}: page {}", json.chars().take(120).collect::<String>())
                }
                EngineEvent::Snapshot { view, token, result } => {
                    log!(Level::Debug, "view {view}: snapshot {token} ok={}", result.is_ok())
                }
                EngineEvent::Crashed { view, reason } => log!(Level::Debug, "view {view}: crashed: {reason}"),
                EngineEvent::Fatal { reason } => log!(Level::Debug, "engine fatal: {reason}"),
            }
        }
        match e {
            EngineEvent::Loaded { view, ok, error } => self.on_loaded(en, view, ok, error),
            EngineEvent::Page { view, json } => self.on_page(en, view, &json),
            EngineEvent::Snapshot { view, token, result } => self.on_snapshot(en, view, token, result),
            EngineEvent::Crashed { view, reason } => self.on_crash(en, view, &reason),
            EngineEvent::Fatal { reason } => {
                log!(Level::Error, "the engine died: {reason}; exiting");
                self.exit = Some(3);
            }
        }
    }

    fn on_page(&mut self, en: &mut dyn Engine, ev: ViewId, text: &str) {
        let Ok(mut v) = serde_json::from_str::<Value>(text) else {
            log!(Level::Debug, "view {ev}: a page message that is not JSON");
            return;
        };
        let token = match &v["token"] {
            Value::String(s) => s.parse::<u64>().ok(),
            Value::Number(n) => n.as_u64(),
            _ => None,
        };
        match v["t"].as_str().unwrap_or("") {
            "ready" => {
                let Some(Use::Job(jid)) = token.and_then(|t| self.tokens.get(&t).copied()) else { return };
                let ok = self.jobs.get(&jid).is_some_and(|j| j.phase == Phase::Settling && Some(j.token) == token && j.ev == ev);
                if ok {
                    let cw = v["cw"].as_f64().unwrap_or(0.0);
                    let ch = v["ch"].as_f64().unwrap_or(0.0);
                    // An SVG that cannot be decoded hides its image: the
                    // page measures nothing.
                    let svg = self.jobs.get(&jid).and_then(|j| j.req.as_ref()).is_some_and(|r| r.svg);
                    if svg && !(cw > 0.0 && ch > 0.0) {
                        return self.end_fail(en, jid, "svg", "the SVG could not be drawn", false, "");
                    }
                    let timed_out = v["timed_out"].as_bool().unwrap_or(false);
                    // The page's timeout came before its viewport: it was
                    // measured at the one it had.
                    if v["sized"] == false {
                        log!(
                            Level::Info,
                            "view {ev}: the page's viewport stayed {} x {}, not {} x {}, when it was measured",
                            v["vw"],
                            v["vh"],
                            v["w"],
                            v["h"]
                        );
                    }
                    if let Some(n) = v["vframes"].as_u64().filter(|&n| n > 0) {
                        log!(Level::Debug, "view {ev}: the page waited {n} frames for its viewport");
                    }
                    if let Some(t) = v["walk_ms"].as_f64().filter(|&t| t > 0.0) {
                        log!(Level::Debug, "view {ev}: measured under page zoom in {t} ms");
                    }
                    self.layout(en, jid, Some((cw, ch)), timed_out);
                }
            }
            "painted" => {
                let Some(Use::Job(jid)) = token.and_then(|t| self.tokens.get(&t).copied()) else { return };
                let ok = self.jobs.get(&jid).is_some_and(|j| j.phase == Phase::Painting && Some(j.token) == token && j.ev == ev);
                if ok {
                    // The page waited out its frames for a viewport that
                    // never came (the frame is still exact, a second late).
                    if v["sized"] == false {
                        log!(Level::Info, "view {ev}: the page's viewport stayed {} x {}, not {} x {}", v["vw"], v["vh"], v["w"], v["h"]);
                    }
                    self.snap(en, jid);
                }
            }
            "eval" => {
                let Some(t) = token else { return };
                let Some(Use::Eval { job, view }) = self.tokens.get(&t).copied() else { return };
                if self.lives.get(&view).map(|l| l.ev) != Some(ev) {
                    return;
                }
                self.end_eval(t, view);
                if v["ok"].as_bool() == Some(true) {
                    let value = v.get_mut("value").map(Value::take).unwrap_or(Value::Null);
                    let head = json!({ "ok": true, "value": value }).to_string().into_bytes();
                    if head.len() > MAX_HEAD as usize {
                        // Never a head the protocol refuses: a short error.
                        let why = format!("the value is {} bytes of JSON, above the {} MiB limit of a reply", head.len(), MAX_HEAD >> 20);
                        log!(Level::Warn, "view {view}: an eval's {why}");
                        self.fail(job, view, "script", &why);
                    } else {
                        self.send(Msg { op: proto::REPLY, job, view, head, ..Msg::default() });
                    }
                } else {
                    let err = match v.get_mut("error").map(Value::take) {
                        Some(Value::String(e)) => e,
                        other => other.unwrap_or(Value::Null).to_string(),
                    };
                    // `fail` cuts a long text: the head stays small.
                    self.fail(job, view, "script", &err);
                }
            }
            "dirty" => {
                if let Some(view) = self.views.get(&ev).and_then(|e| e.live) {
                    if let Some(l) = self.lives.get_mut(&view) {
                        l.dirty = true;
                    }
                    self.maybe_snap(en, view);
                }
            }
            "msg" => match self.views.get(&ev).and_then(|e| e.live) {
                Some(view) => {
                    let data = v.get_mut("data").map(Value::take).unwrap_or(Value::Null);
                    let head = json!({ "view": view, "data": data }).to_string().into_bytes();
                    if head.len() > MAX_HEAD as usize {
                        // Never a head the protocol refuses: dropped.
                        log!(
                            Level::Warn,
                            "view {view}: a page message of {} bytes is above the {} MiB limit of an event; dropped",
                            head.len(),
                            MAX_HEAD >> 20
                        );
                        return;
                    }
                    self.send(Msg { op: proto::EV_MESSAGE, view, head, ..Msg::default() });
                }
                None => log!(Level::Debug, "view {ev}: a static page posted a message; dropped"),
            },
            "console" => {
                log!(Level::Debug, "page console {}: {}", v["level"].as_str().unwrap_or("log"), cut_text(v["text"].as_str().unwrap_or("")));
            }
            other => log!(Level::Debug, "view {ev}: unknown page message {other:?}"),
        }
    }

    fn on_snapshot(&mut self, en: &mut dyn Engine, ev: ViewId, token: u64, result: Result<Snapshot, String>) {
        let Some(u) = self.tokens.get(&token).copied() else {
            log!(Level::Debug, "view {ev}: a stale snapshot");
            return;
        };
        match u {
            Use::Job(jid) => {
                let ok = self.jobs.get(&jid).is_some_and(|j| j.phase == Phase::Snapping && j.token == token && j.ev == ev);
                if !ok {
                    return;
                }
                match result {
                    Ok(s) => self.end_frame(en, jid, s),
                    Err(e) => self.end_fail(en, jid, "engine", &format!("snapshot failed: {e}"), false, ""),
                }
            }
            Use::LiveSnap(view) => {
                self.tokens.remove(&token);
                self.live_frame(en, view, ev, token, result);
            }
            Use::Eval { .. } => {}
        }
    }

    fn on_crash(&mut self, en: &mut dyn Engine, ev: ViewId, reason: &str) {
        let Some(e) = self.views.get(&ev) else { return };
        log!(Level::Warn, "view {ev}: {reason}");
        if let Some(view) = e.live {
            return self.drop_live(en, view, "crashed", &format!("the page crashed: {reason}"), Some("page crashed"));
        }
        let job = e.job;
        self.destroy_pooled(en, ev);
        if let Some(mut j) = job.and_then(|jid| self.jobs.remove(&jid)) {
            j.attempts += 1;
            self.forget_job(&mut j);
            if j.attempts >= 2 {
                self.fail(j.id, 0, "crashed", &format!("the page crashed twice: {reason}"));
            } else {
                log!(Level::Info, "job {}: resent on a new view after a page crash", j.id);
                j.phase = Phase::Queued;
                j.ev = 0;
                // A new attempt: nothing of the crashed one carries over.
                j.timed_out = false;
                j.content = None;
                j.truncated = false;
                self.queue.insert((j.prio, j.seq), j.id);
                self.jobs.insert(j.id, j);
            }
        }
        self.schedule(en);
    }

    // ----- live frames -----

    /// Snapshot a dirty, visible, idle live view now, or arm the timer for
    /// the next allowed time (`1000 / max_fps` ms after the last one).
    fn maybe_snap(&mut self, en: &mut dyn Engine, view: u64) {
        let Some(l) = self.lives.get_mut(&view) else { return };
        if !l.visible || !l.dirty || l.loading || !l.opened || l.busy.is_some() || l.snapping.is_some() {
            return;
        }
        let now = Instant::now();
        let interval = Duration::from_secs_f64(1.0 / l.max_fps as f64);
        if let Some(t) = l.last_snap {
            if now < t + interval {
                if l.fps_timer.is_none() {
                    let k = self.add_timer(t + interval, Timer::Live { view });
                    self.lives.get_mut(&view).expect("checked").fps_timer = Some(k);
                }
                return;
            }
        }
        l.dirty = false;
        l.last_snap = Some(now);
        let (ev, rect, epoch) = (l.ev, l.clip, l.epoch);
        let scale = self.views.get(&ev).map_or(1.0, |v| v.spec.scale);
        let token = self.token(Use::LiveSnap(view));
        let limit = self.add_timer(now + LIVE_SNAP_LIMIT, Timer::LiveSnapLimit { view, token });
        let px = frame_px(rect[2], rect[3], scale);
        self.lives.get_mut(&view).expect("checked").snapping = Some(LiveSnap { token, epoch, rect, scale, px, limit });
        // A change frame: the latest picture the engine has (the WPE engine
        // follows each of its frames with a dirty mark, so its last frame
        // is always taken).
        en.snapshot_latest(ev, rect, token);
    }

    /// A live snapshot came back. It goes out only if the view is still
    /// visible and still has the epoch, clip and scale it was taken with;
    /// otherwise it is dropped and the view stays dirty, so the current
    /// state is captured when it may be. One that is not the frame size of
    /// its clip (or is outside the limits) is dropped with a warning.
    fn live_frame(&mut self, en: &mut dyn Engine, view: u64, ev: ViewId, token: u64, result: Result<Snapshot, String>) {
        let Some(l) = self.lives.get_mut(&view) else { return };
        if l.ev != ev || l.snapping.as_ref().map(|s| s.token) != Some(token) {
            return;
        }
        let snap = l.snapping.take().expect("checked");
        self.timers.remove(&snap.limit);
        let scale = self.views.get(&ev).map(|v| v.spec.scale);
        let current = l.visible && snap.epoch == l.epoch && snap.rect == l.clip && scale == Some(snap.scale);
        if !current {
            log!(Level::Debug, "view {view}: a live snapshot from before a hide, resize or load; dropped");
            l.dirty = true;
        } else {
            match result {
                Err(e) => log!(Level::Warn, "view {view}: live snapshot failed: {e}"),
                Ok(s) if (s.width, s.height) != snap.px || !frame_size_ok(s.width, s.height) => log!(
                    Level::Warn,
                    "view {view}: the engine's live snapshot is {} x {} pixels, not the frame's {} x {}; dropped",
                    s.width,
                    s.height,
                    snap.px.0,
                    snap.px.1
                ),
                Ok(s) => {
                    let (w, h) = (s.width, s.height);
                    match frame::normalize(s, l.background) {
                        Err(e) => log!(Level::Warn, "view {view}: bad live snapshot: {e}"),
                        Ok(region) => self.send_if_changed(view, region, w, h, snap.rect),
                    }
                }
            }
        }
        self.maybe_snap(en, view);
    }

    /// An EV_FRAME of a live view, when its pixels differ from the last
    /// frame sent; `rect` is the clip the snapshot was taken with.
    fn send_if_changed(&mut self, view: u64, region: ShmMapMut, w: u32, h: u32, rect: [f64; 4]) {
        let Some(l) = self.lives.get_mut(&view) else { return };
        let px = &region.as_slice()[..(w as usize * h as usize * 4).min(region.len())];
        let dirty = match &l.last {
            Some((m, lw, lh)) if *lw == w && *lh == h => frame::diff(m.as_slice(), px, w, h),
            _ => Some([0, 0, w, h]),
        };
        let Some(changed) = dirty else { return };
        let (fd, map) = match region.freeze() {
            Ok(x) => x,
            Err(e) => {
                log!(Level::Warn, "view {view}: could not seal a frame: {e}");
                return;
            }
        };
        l.seq += 1;
        l.last = Some((map, w, h));
        let head = json!({
            "view": view, "seq": l.seq, "width": w, "height": h,
            "css_width": num(rect[2]), "css_height": num(rect[3]), "dirty": changed,
        });
        let seq = l.seq;
        self.send(Msg {
            op: proto::EV_FRAME,
            view,
            width: w,
            height: h,
            stride: w * 4,
            seq,
            head: head.to_string().into_bytes(),
            fd: Some(fd),
            ..Msg::default()
        });
    }

    // ----- timers -----

    fn fire_timers(&mut self, en: &mut dyn Engine) {
        loop {
            let Some((&k, _)) = self.timers.iter().next() else { return };
            if k.0 > Instant::now() {
                return;
            }
            let t = self.timers.remove(&k).expect("key exists");
            self.on_timer(en, k, t);
            if self.exit.is_some() {
                return;
            }
        }
    }

    /// A timer fired; `key` is already out of the map.
    fn on_timer(&mut self, en: &mut dyn Engine, key: TimerKey, t: Timer) {
        match t {
            Timer::Hard { job } => {
                let Some(j) = self.jobs.get_mut(&job) else { return };
                if j.hard != Some(key) {
                    return;
                }
                j.hard = None;
                let why = format!("no answer from the page within {} ms ({:?})", (j.timeout + HARD_EXTRA).as_millis(), j.phase);
                log!(Level::Warn, "job {job}: {why}");
                self.end_fail(en, job, "timeout", &why, true, "timeout");
            }
            Timer::Ready { job } => {
                let Some(j) = self.jobs.get_mut(&job) else { return };
                if j.ready != Some(key) {
                    return;
                }
                j.ready = None;
                if j.phase == Phase::Settling {
                    log!(
                        Level::Info,
                        "job {job}: no answer from the page within {} ms; taking the fallback size",
                        (j.timeout + READY_GRACE).as_millis()
                    );
                    self.layout(en, job, None, true);
                }
            }
            Timer::Live { view } => {
                if let Some(l) = self.lives.get_mut(&view) {
                    if l.fps_timer == Some(key) {
                        l.fps_timer = None;
                    }
                }
                self.maybe_snap(en, view);
            }
            Timer::LiveSnapLimit { view, token } => {
                let stuck = self.lives.get(&view).is_some_and(|l| l.snapping.as_ref().map(|s| s.token) == Some(token));
                if stuck {
                    log!(Level::Warn, "view {view}: a live snapshot got no answer; giving it up");
                    self.tokens.remove(&token);
                    if let Some(l) = self.lives.get_mut(&view) {
                        l.snapping = None;
                        l.dirty = true;
                    }
                    self.maybe_snap(en, view);
                }
            }
            Timer::InputDirty { view } => {
                if let Some(l) = self.lives.get_mut(&view) {
                    l.input_timers.retain(|k| *k != key);
                    l.dirty = true;
                }
                self.maybe_snap(en, view);
            }
            Timer::Eval { token } => {
                if let Some(Use::Eval { job, view }) = self.tokens.get(&token).copied() {
                    self.end_eval(token, view);
                    self.fail(job, view, "timeout", "the script did not finish in time");
                }
            }
        }
    }
}

/// The helper's open descriptors, for DEBUG.
pub fn open_fds() -> Vec<i32> {
    let dir = if cfg!(target_os = "linux") { "/proc/self/fd" } else { "/dev/fd" };
    // The listing's own descriptor is closed when the iterator is dropped
    // at the end of this statement; the check below then drops it.
    let mut fds: Vec<i32> = match std::fs::read_dir(dir) {
        Ok(rd) => rd.filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok()).collect(),
        Err(_) => Vec::new(),
    };
    // SAFETY: fcntl only queries the descriptor flags.
    fds.retain(|&fd| unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0);
    fds.sort_unstable();
    fds.dedup();
    fds
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fnv1a64_gives_the_published_values() {
        assert_eq!(fnv1a64(b""), "cbf29ce484222325");
        assert_eq!(fnv1a64(b"a"), "af63dc4c8601ec8c");
        assert_eq!(fnv1a64(b"foobar"), "85944171f73967e8");
    }

    #[test]
    fn cut_text_keeps_short_texts_and_cuts_on_a_character_boundary() {
        assert!(matches!(cut_text("short"), Cow::Borrowed("short")));
        let exact = "a".repeat(MAX_ERROR_TEXT);
        assert_eq!(cut_text(&exact), exact.as_str());
        // A three-byte character straddles the cut: it is left out whole.
        let long = format!("{}\u{20ac}{}", "a".repeat(MAX_ERROR_TEXT - 1), "b".repeat(100));
        let cut = cut_text(&long);
        assert!(cut.starts_with(&"a".repeat(MAX_ERROR_TEXT - 1)));
        assert!(!cut.contains('\u{20ac}'), "the straddling character is not split");
        assert!(cut.ends_with(&format!("... (cut: {} bytes in all)", long.len())), "{}", &cut[cut.len() - 40..]);
        assert!(cut.len() < MAX_ERROR_TEXT + 64);
    }

    #[test]
    fn within_limits_answers_a_refused_reply_and_drops_a_refused_event() {
        let ok = Msg { op: proto::REPLY, job: 3, head: b"{}".to_vec(), ..Msg::default() };
        assert_eq!(within_limits(ok).map(|m| m.head), Some(b"{}".to_vec()));
        let big = vec![b' '; MAX_HEAD as usize + 1];
        let r = within_limits(Msg { op: proto::REPLY, job: 4, view: 9, head: big.clone(), ..Msg::default() }).expect("an answer");
        assert_eq!((r.op, r.job, r.view, r.flags), (proto::REPLY, 4, 9, proto::F_ERROR));
        let v: Value = serde_json::from_slice(&r.head).unwrap();
        assert_eq!(v["code"], "engine", "{v}");
        assert!(proto::refusal(&r).is_none());
        assert!(within_limits(Msg { op: proto::EV_MESSAGE, view: 9, head: big, ..Msg::default() }).is_none());
        let wide = Msg { op: proto::EV_FRAME, view: 9, width: 10_001, height: 1, stride: 40_004, ..Msg::default() };
        assert!(within_limits(wide).is_none());
    }

    fn host() -> Host {
        let (_tx, rx) = std::sync::mpsc::channel();
        let (out, _out_rx) = std::sync::mpsc::channel();
        Host::new(HostConfig { max_fps: 30, render_views: 1, sums: false }, rx, out)
    }

    fn idle_live() -> Live {
        Live {
            ev: 1,
            max_fps: 30,
            visible: true,
            dirty: false,
            loading: false,
            opened: true,
            busy: None,
            snapping: None,
            last_snap: None,
            fps_timer: None,
            input_timers: Vec::new(),
            epoch: 0,
            last: None,
            seq: 0,
            clip: [0.0; 4],
            background: None,
            fifo: VecDeque::new(),
            evals: HashMap::new(),
        }
    }

    fn snap(token: u64, limit: TimerKey) -> LiveSnap {
        LiveSnap { token, epoch: 0, rect: [0.0; 4], scale: 1.0, px: (1, 1), limit }
    }

    /// Every timer kind held by its owner gives no fault; one its owner
    /// does not hold is `stale`, and an owner's key no timer of its kind
    /// has is `dangling`, each named with its owner.
    #[test]
    fn timer_faults_name_each_timer_no_owner_holds_and_each_key_no_timer_has() {
        let at = Instant::now() + Duration::from_secs(60);
        let mut h = host();
        h.jobs.insert(1, Job::new(1, Kind::Render, 0, None, Vec::new()));
        let (hard, ready) = (h.add_timer(at, Timer::Hard { job: 1 }), h.add_timer(at, Timer::Ready { job: 1 }));
        let j = h.jobs.get_mut(&1).expect("the job");
        (j.hard, j.ready) = (Some(hard), Some(ready));
        let mut l = idle_live();
        l.fps_timer = Some(h.add_timer(at, Timer::Live { view: 3 }));
        l.snapping = Some(snap(77, h.add_timer(at, Timer::LiveSnapLimit { view: 3, token: 77 })));
        l.input_timers.push(h.add_timer(at, Timer::InputDirty { view: 3 }));
        let k = h.add_timer(at, Timer::Eval { token: 88 });
        h.tokens.insert(88, Use::Eval { job: 9, view: 3 });
        l.evals.insert(88, (9, k));
        h.lives.insert(3, l);
        assert_eq!(h.timer_faults(), Vec::<String>::new(), "every timer held");

        for t in [
            Timer::Hard { job: 1 },
            Timer::Ready { job: 1 },
            Timer::Hard { job: 2 },
            Timer::Live { view: 3 },
            Timer::LiveSnapLimit { view: 3, token: 99 },
            Timer::InputDirty { view: 3 },
            Timer::Eval { token: 55 },
            Timer::InputDirty { view: 4 },
        ] {
            h.add_timer(at, t);
        }
        h.add_timer(at, Timer::Eval { token: 66 });
        h.tokens.insert(66, Use::Eval { job: 10, view: 3 });
        let stale = [
            "stale Hard job 1",
            "stale Ready job 1",
            "stale Hard job 2",
            "stale Live view 3",
            "stale LiveSnapLimit view 3",
            "stale InputDirty view 3",
            "stale Eval of no eval in flight",
            "stale InputDirty view 4",
            "stale Eval job 10 view 3",
        ];
        assert_eq!(h.timer_faults(), stale, "timers no owner holds");

        let mut h = host();
        let mut j = Job::new(1, Kind::Render, 0, None, Vec::new());
        // A key of another kind's timer is no deadline of its own.
        let other = h.add_timer(at, Timer::Ready { job: 1 });
        (j.hard, j.ready) = (Some(other), Some((at, 999)));
        h.jobs.insert(1, j);
        let mut l = idle_live();
        l.fps_timer = Some((at, 1000));
        l.snapping = Some(snap(77, (at, 1001)));
        l.input_timers.push((at, 1002));
        l.evals.insert(88, (9, (at, 1003)));
        h.lives.insert(3, l);
        let dangling = [
            "stale Ready job 1",
            "dangling hard job 1",
            "dangling ready job 1",
            "dangling fps_timer view 3",
            "dangling snapping view 3",
            "dangling input_timers view 3",
            "dangling evals view 3 job 9",
        ];
        assert_eq!(h.timer_faults(), dangling, "keys no timer has");
    }

    #[test]
    fn frame_sizes_round_each_side_and_stay_within_the_limits() {
        assert_eq!(frame_px(0.5, 2.0, 1.0), (1, 2));
        assert_eq!(frame_px(10.0, 10.0, 0.1), (1, 1));
        assert_eq!(frame_px(26.0, 10.0, 1.5), (39, 15));
        assert!(frame_size_ok(1, 1) && frame_size_ok(10_000, 1677));
        assert!(!frame_size_ok(0, 5) && !frame_size_ok(5, 0) && !frame_size_ok(10_001, 1) && !frame_size_ok(5000, 5000));
        for (css, scale) in [(1.0, 0.1), (4.0, 0.1), (0.4, 1.0)] {
            assert!(check_side(css, scale, "w").unwrap_err().contains("one pixel"), "{css} at {scale}");
        }
        assert!(check_side(5.0, 0.1, "w").is_ok() && check_side(0.5, 1.0, "w").is_ok());
    }
}
