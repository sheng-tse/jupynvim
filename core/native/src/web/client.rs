//! The web client: the library's side of the web engine, one per context.
//!
//! The caller's thread (Neovim's main thread) only queues a request and
//! returns ([`WebClient::send`], [`WebClient::send_borrowed`]); it never
//! copies the request and never waits for the helper. Two kinds of threads
//! of the library's own do the rest:
//!
//! - The writer (`jnv-web-w`, one per client, started by the first send)
//!   owns every write to the helper's socket. It takes requests in order,
//!   answers a cacheable render whose key is in the frame cache without
//!   the helper (and without starting it) whatever the state, spawns the
//!   helper when one is needed, sends, and stops an idle helper
//!   (`idle_exit_ms` with nothing in flight and no open view: a
//!   `SHUTDOWN`, then the connection is closed). While a helper starts it
//!   never blocks: it answers the queued cache hits (hashing them with no
//!   lock held) and waits for the start's outcome. The library serializes
//!   every request, so no request can race an idle exit.
//! - A reader (`jnv-web-r`, one per helper) owns every read: the hello
//!   (its reply within 15 s, before the writer sends anything), replies
//!   and events, the frames they carry (mapped and put in the store), the
//!   deadlines of the requests in flight, and the helper's end.
//!
//! A frame a reply names (a cache hit's too) is held in the store until
//! the caller has handled that reply, that is until its next `jnv_poll`
//! (the pool counts what it hands out), whatever the budget: the caller
//! fetches it while it handles the reply.
//!
//! Every completion goes through the pool's completion queue and wake
//! byte, so `jnv_poll` returns web replies (kind `KIND_WEB`) and events
//! (job 0, kind `KIND_WEB_EVENT`) with the pool's own jobs.
//!
//! Deadlines. A request not answered within `request_timeout_ms` makes
//! the reader ping the helper's main loop. A pong extends every expired
//! deadline by the timeout again, at most three times per request, after
//! which the request fails `no_reply` (and the helper is told to cancel
//! it). No pong within 3 s means the helper is stuck: it is killed and the
//! death path runs.
//!
//! The death path (the helper ended while it was the current one, not by
//! a stop, a close or an idle exit): it is reaped and counted; each render
//! in flight that was not resent yet is resent once to a new helper, every
//! other request in flight fails `crashed`, each open view gets
//! `view_lost` reason `engine restarted`, and the engine event `crashed`
//! is posted. `crash_limit` deaths within `crash_window_ms` pause restarts
//! for one window (state `failing`): requests that need the helper fail at
//! once with code `failing`, the reason and the log path. A hello the
//! helper refuses (a stale build, no engine) or a helper that cannot be
//! started makes the state `unavailable` until the next config: no restart
//! loop. Either way every queued request still goes through the writer, so
//! a cache hit is answered whenever it was sent.
//!
//! Processes. Each helper is signalled by its pid only, and only until it
//! is reaped (the reaped flag and every signal share one lock, and a
//! reaper never blocks while holding it), so a pid the system has reused
//! is never signalled. A stop or a close shuts the socket down (both ways,
//! for every descriptor of it) and sends SIGTERM: the helper sees end of
//! file and exits, and its reader reaps it (SIGKILL after 2 s).
//!
//! Borrowed bytes (`jnv_web_send`). A request's head and body are the
//! caller's, read in place until its completion is polled, so no completion
//! of a request is ever posted while the writer reads that request's bytes
//! with no lock held (the cache hash, the send): the writer marks the
//! request `held` under the lock before such a read and clears the mark
//! under the lock after it. Every completion goes through
//! [`State::complete`], which keeps a held request's outcome (`deferred`)
//! for the writer to post once its read ended and it dropped the bytes;
//! the helper's reply to a held request waits in its reader, with every
//! message after it, until the writer is done (so the order stays the
//! helper's; `kept` counts such replies). `late_reads` counts a request the
//! writer finds completed past that rule (never, unless the rule is
//! broken).
//!
//! Locks: `st`, then `store`, then the pool's completion queue (a post);
//! never the other way round. The caller's thread takes `st` only for
//! short bookkeeping and `store` only to look a frame up; nothing slow (a
//! spawn, a send, a hash, a mapping, an unmapping) runs under either.

use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::{CStr, CString};
use std::hash::{DefaultHasher, Hasher};
use std::io;
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::proto::{self, Msg, Reader};
use super::shm;
use super::spawn;
use super::store::{CacheInfo, Frame, Store};
use super::{is_object, json_string, splice_head, splice_tail, top_level_number, top_level_string};
use crate::runtime::abi::{CANCELLED, EINVAL, ENOJOB, ERR, ESHUTDOWN, KIND_WEB, KIND_WEB_EVENT, OK, WEB_CACHE, WEB_DEBUG, WEB_PING, WEB_RENDER};
use crate::runtime::panic::guard;
use crate::runtime::pool::{lock, Done, PoolHandle};

/// How long the helper has to answer the hello.
const HELLO_WAIT: Duration = Duration::from_secs(15);
/// How long a ping may go unanswered before the helper counts as stuck.
const PONG_WAIT: Duration = Duration::from_secs(3);
/// How many times a pong may extend one request's deadline.
const MAX_EXTENSIONS: u32 = 3;

/// The stack of the writer and reader threads: std's own default, given here
/// so that std does not read `RUST_MIN_STACK` to find it. The reader starts
/// on the writer, and a thread other than the caller's reads nothing of the
/// environment, which Neovim's main thread may be changing at that moment.
const THREAD_STACK: usize = 2 << 20;
/// How long a helper that was told to go (stop, close, idle) has before
/// SIGKILL.
const GO_WAIT: Duration = Duration::from_secs(2);
/// How long a helper whose connection ended has to finish exiting before
/// SIGKILL, when it was not told to go.
const END_WAIT: Duration = Duration::from_millis(500);

const CANCELLED_JSON: &[u8] = br#"{"error":"cancelled","code":"cancelled"}"#;

/// How many dropped helper events are logged, one line each; later ones
/// are only counted, so a helper that keeps sending them cannot fill the
/// log.
const DROP_LOG_LIMIT: u64 = 100;

/// `jnv_web_state` of a context that has no web client yet.
pub const UNCONFIGURED: &[u8] = concat!(
    r#"{"state":"unconfigured","reason":null,"pid":null,"hello":null,"starts":0,"crashes":0,"inflight":0,"#,
    r#""queued":0,"views":0,"cache_bytes":0,"cache_budget":0,"cache_entries":0,"frames":0,"dropped_events":0,"late_reads":0,"#,
    r#""deferred":0,"kept":0,"held":null,"log":null}"#
)
.as_bytes();

/// The library-side configuration, from `jnv_web_config`'s text.
#[derive(Clone, Debug)]
pub struct Config {
    pub helper: CString,
    pub log: Option<CString>,
    pub cache_bytes: usize,
    pub idle_exit_ms: u64,
    pub request_timeout_ms: u64,
    pub crash_limit: u32,
    pub crash_window_ms: u64,
    /// The hello's head, sent to the helper untouched but for the first
    /// request's scale ([`hello_with_scale`]).
    pub hello: Vec<u8>,
    /// The environment the helper gets: this process's, as it was when the
    /// config was parsed (on the caller's thread).
    pub env: Vec<CString>,
}

impl Config {
    /// Parse `key=value` lines (see the header). The error names the key
    /// or the line at fault.
    pub fn parse(text: &[u8]) -> Result<Config, String> {
        if text.contains(&0) {
            return Err("the config holds a NUL byte".into());
        }
        let mut seen: HashSet<&[u8]> = HashSet::new();
        let mut helper: Option<CString> = None;
        let mut log = None;
        let mut hello: Option<Vec<u8>> = None;
        let mut c = Config {
            helper: CString::default(),
            log: None,
            cache_bytes: 96 << 20,
            idle_exit_ms: 600_000,
            request_timeout_ms: 30_000,
            crash_limit: 3,
            crash_window_ms: 60_000,
            hello: Vec::new(),
            env: Vec::new(),
        };
        for raw in text.split(|&b| b == b'\n') {
            let line = raw.strip_suffix(b"\r").unwrap_or(raw);
            if line.is_empty() {
                continue;
            }
            let Some(eq) = line.iter().position(|&b| b == b'=') else {
                return Err(format!("a config line without =: {:?}", String::from_utf8_lossy(line)));
            };
            let (key, value) = (&line[..eq], &line[eq + 1..]);
            let name = String::from_utf8_lossy(key).into_owned();
            if !seen.insert(key) {
                return Err(format!("{name} is given twice"));
            }
            let number = |min: u64| -> Result<u64, String> {
                let v = std::str::from_utf8(value).ok().filter(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()));
                let n = v
                    .and_then(|v| v.parse::<u64>().ok())
                    .ok_or_else(|| format!("{name} must be a whole number, not {:?}", String::from_utf8_lossy(value)))?;
                if n < min {
                    return Err(format!("{name} must be at least {min}"));
                }
                Ok(n)
            };
            match key {
                b"helper" => {
                    if value.first() != Some(&b'/') {
                        return Err(format!("helper must be an absolute path, not {:?}", String::from_utf8_lossy(value)));
                    }
                    helper = CString::new(value).ok();
                }
                b"log" => log = if value.is_empty() { None } else { CString::new(value).ok() },
                b"cache_bytes" => c.cache_bytes = usize::try_from(number(0)?).map_err(|_| "cache_bytes is too large")?,
                b"idle_exit_ms" => c.idle_exit_ms = number(0)?,
                b"request_timeout_ms" => c.request_timeout_ms = number(1)?,
                b"crash_limit" => {
                    c.crash_limit = u32::try_from(number(1)?).map_err(|_| "crash_limit is too large")?;
                }
                b"crash_window_ms" => c.crash_window_ms = number(1)?,
                b"hello" => {
                    if value.is_empty() {
                        return Err("hello= is required and cannot be empty".into());
                    }
                    hello = Some(value.to_vec());
                }
                _ => return Err(format!("unknown config key {name}")),
            }
        }
        c.helper = helper.ok_or("helper= is required")?;
        c.hello = hello.ok_or("hello= is required")?;
        c.log = log;
        c.env = spawn::environment();
        Ok(c)
    }

    fn timeout(&self) -> Duration {
        Duration::from_millis(self.request_timeout_ms)
    }

    fn see_log(&self) -> String {
        match &self.log {
            Some(l) => format!("; see {}", l.to_string_lossy()),
            None => String::new(),
        }
    }
}

/// The request cache key: SipHash-1-3 (the standard library's hasher, with
/// its fixed keys) run twice with two different prefixes over the op, the
/// flags and the length-prefixed head and body: 128 bits.
pub fn cache_key(op: u16, flags: u16, head: &[u8], body: &[u8]) -> [u64; 2] {
    let mut out = [0u64; 2];
    for (i, prefix) in [&b"jnv-web-cache-a"[..], &b"jnv-web-cache-b"[..]].into_iter().enumerate() {
        let mut h = DefaultHasher::new();
        h.write(prefix);
        h.write_u16(op);
        h.write_u16(flags);
        h.write_u64(head.len() as u64);
        h.write(head);
        h.write_u64(body.len() as u64);
        h.write(body);
        out[i] = h.finish();
    }
    out
}

fn error_json(code: &str, msg: &str) -> Vec<u8> {
    format!("{{\"error\":{},\"code\":\"{code}\"}}", json_string(msg)).into_bytes()
}

/// Whether `op` addresses a live view.
fn is_view_op(op: u16) -> bool {
    (proto::VIEW_OPEN..=proto::VIEW_CLOSE).contains(&op)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Phase {
    Stopped,
    Starting,
    Running,
    Failing,
    Unavailable,
    Closed,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Phase::Stopped => "stopped",
            Phase::Starting => "starting",
            Phase::Running => "running",
            Phase::Failing => "failing",
            Phase::Unavailable => "unavailable",
            Phase::Closed => "closed",
        }
    }
}

/// What the library itself sends.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Own {
    Ping,
    Cancel,
}

/// The caller's pointer and length (see [`Bytes::Borrowed`]).
struct SendPtr(*const u8, usize);
// SAFETY: the bytes are only read, and stay valid and unchanged until the
// request's completion is polled (or for the rest of the process after
// close): the contract of `jnv_web_send` that `WebClient::send_borrowed`
// passes on. The library never reads them after posting that completion.
unsafe impl Send for SendPtr {}

/// A request's head or body: the library's own, or the caller's, read in
/// place (as the pool's borrowed input).
enum Bytes {
    Owned(Vec<u8>),
    Borrowed(SendPtr),
}

impl Bytes {
    /// The bytes. A borrowed NULL (only with length 0) is the empty slice.
    fn as_slice(&self) -> &[u8] {
        match self {
            Bytes::Owned(v) => v,
            Bytes::Borrowed(p) if p.0.is_null() => &[],
            // SAFETY: non-null and valid for p.1 bytes until the request's
            // completion is polled (`SendPtr`); for p.1 == 0 any non-null
            // pointer is valid.
            Bytes::Borrowed(p) => unsafe { std::slice::from_raw_parts(p.0, p.1) },
        }
    }

    fn len(&self) -> usize {
        match self {
            Bytes::Owned(v) => v.len(),
            Bytes::Borrowed(p) => p.1,
        }
    }
}

impl Default for Bytes {
    fn default() -> Bytes {
        Bytes::Owned(Vec::new())
    }
}

/// A request waiting for the writer.
struct Out {
    job: u64,
    op: u16,
    view: u64,
    flags: u16,
    head: Bytes,
    body: Bytes,
    key: Option<[u64; 2]>,
    retried: bool,
    /// The library's own message, for the helper of this generation only.
    own: Option<(Own, u64)>,
}

impl Out {
    fn own(job: u64, kind: Own, gen: u64, head: Vec<u8>) -> Out {
        let op = match kind {
            Own::Ping => proto::PING,
            Own::Cancel => proto::CANCEL,
        };
        Out { job, op, view: 0, flags: 0, head: Bytes::Owned(head), body: Bytes::default(), key: None, retried: false, own: Some((kind, gen)) }
    }
}

/// The request the writer is working on (between the queue and the
/// helper), and what happened to it meanwhile.
struct Current {
    job: u64,
    abort: Option<Abort>,
}

#[derive(Clone, Copy)]
enum Abort {
    Cancelled,
    Stopped,
}

/// A request the helper has.
struct Inflight {
    gen: u64,
    op: u16,
    view: u64,
    flags: u16,
    key: Option<[u64; 2]>,
    head_len: usize,
    body_len: usize,
    deadline: Instant,
    extensions: u32,
    retried: bool,
    cancel_sent: bool,
    /// A render's bytes, for a resend; `None` while the writer still holds
    /// them (it hands them back after the send).
    keep: Option<(Bytes, Bytes)>,
}

/// One started helper.
struct Gen {
    id: u64,
    pid: i32,
    sock: OwnedFd,
    /// The reader's wake: written when a deadline earlier than the one it
    /// sleeps until appears.
    wake_r: OwnedFd,
    wake_w: OwnedFd,
    /// Reaped already; every signal checks it under this lock.
    reaped: Mutex<bool>,
    /// Killed by the library for not answering a ping.
    hung: AtomicBool,
    /// The engine's name as JSON (a string or `null`), once the hello
    /// succeeded: set exactly when the `started` event is posted.
    engine: OnceLock<String>,
}

impl Gen {
    fn new(id: u64, c: spawn::Child) -> io::Result<Gen> {
        let (wake_r, wake_w) = proto::socketpair_cloexec()?;
        // SAFETY: fcntl on a descriptor just made.
        unsafe {
            let fl = libc::fcntl(wake_w.as_raw_fd(), libc::F_GETFL);
            libc::fcntl(wake_w.as_raw_fd(), libc::F_SETFL, fl | libc::O_NONBLOCK);
        }
        Ok(Gen {
            id,
            pid: c.pid,
            sock: c.sock,
            wake_r,
            wake_w,
            reaped: Mutex::new(false),
            hung: AtomicBool::new(false),
            engine: OnceLock::new(),
        })
    }

    /// Signal the helper, unless it is reaped already.
    fn signal(&self, sig: i32) {
        let g = lock(&self.reaped);
        if !*g {
            spawn::kill(self.pid, sig);
        }
    }

    /// End the connection both ways, for every descriptor of the socket:
    /// the helper reads end of file, and so does this side's reader.
    fn shut(&self) {
        // SAFETY: shutdown of a socket this value owns.
        unsafe { libc::shutdown(self.sock.as_raw_fd(), libc::SHUT_RDWR) };
    }

    fn wake(&self) {
        let b = [1u8];
        // SAFETY: a one-byte send on a nonblocking socket this value owns; a
        // full socket already holds a wake.
        unsafe { libc::send(self.wake_w.as_raw_fd(), b.as_ptr() as *const libc::c_void, 1, libc::MSG_NOSIGNAL) };
    }

    /// Reap the helper, SIGKILL after `wait`. Never blocks while holding the
    /// reaped lock, so a signal from another thread waits at most for one
    /// `waitpid(WNOHANG)`. The raw wait status, when this call reaped it.
    fn reap(&self, wait: Duration) -> Option<i32> {
        let start = Instant::now();
        let mut killed = false;
        loop {
            {
                let mut g = lock(&self.reaped);
                if *g {
                    return None;
                }
                match spawn::try_reap(self.pid) {
                    Ok(Some(st)) => {
                        *g = true;
                        return Some(st);
                    }
                    Err(_) => {
                        *g = true;
                        return None;
                    }
                    Ok(None) => {}
                }
                if !killed && start.elapsed() >= wait {
                    spawn::kill(self.pid, libc::SIGKILL);
                    killed = true;
                }
            }
            thread::sleep(spawn::step(start.elapsed()));
        }
    }
}

struct State {
    cfg: Option<Config>,
    phase: Phase,
    reason: Option<String>,
    child: Option<Arc<Gen>>,
    next_gen: u64,
    writer: bool,
    queue: VecDeque<Out>,
    current: Option<Current>,
    inflight: HashMap<u64, Inflight>,
    /// Renders to resend whose bytes the writer still holds.
    orphans: HashMap<u64, Inflight>,
    /// The library's own messages in flight: job to (kind, generation).
    own: HashMap<u64, (Own, u64)>,
    /// The ping in flight and when its pong is due.
    ping: Option<(u64, Instant)>,
    /// The deadline the current reader sleeps until (`None`: none).
    armed: Option<Instant>,
    views: HashSet<u64>,
    starts: u64,
    crashes: u64,
    deaths: VecDeque<Instant>,
    failing_until: Option<Instant>,
    hello: Option<Vec<u8>>,
    last_activity: Instant,
    /// Helper events that could not be passed on (see `on_event`).
    dropped_events: u64,
    /// The request whose bytes the writer is reading with no lock held (a
    /// hash or a send); its completion waits (see the module).
    held: Option<u64>,
    /// The held request's completion, posted by the writer once its read
    /// ended.
    deferred: HashMap<u64, (i32, Vec<u8>)>,
    /// The held request whose reply its reader keeps back meanwhile.
    paused: Option<u64>,
    /// Completions that waited for a read of their request's bytes.
    deferred_total: u64,
    /// Helper replies kept back in the reader until the writer's send of
    /// their request returned (`paused`).
    kept_total: u64,
    /// Requests found completed past that rule after a read (always 0).
    late_reads: u64,
}

/// Where the writer left a request whose bytes it read with no lock held.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Place {
    /// The request it works on (`current`).
    Current,
    /// Still in the queue (its bytes out of the entry meanwhile).
    Queued,
    /// With the helper (`inflight`), or kept for a resend (`orphans`).
    Sent,
}

impl State {
    /// Complete web request `job`: posted now, or, while the writer reads
    /// its bytes (`held`), kept for the writer to post once that read
    /// ended. The completion's place in the pool's order when posted now.
    fn complete(&mut self, sh: &Shared, job: u64, status: i32, json: Vec<u8>) -> Option<u64> {
        if self.held == Some(job) {
            self.deferred_total += 1;
            self.deferred.insert(job, (status, json));
            return None;
        }
        sh.post_job(job, status, json)
    }

    /// The writer's read of `job`'s bytes ended: the hold ends. Its
    /// completion if one came meanwhile (the writer posts it after dropping
    /// the bytes); a request neither completed that way nor still at
    /// `place` is counted in `late_reads`.
    fn release(&mut self, job: u64, place: Place) -> Option<(i32, Vec<u8>)> {
        self.held = None;
        if let Some(d) = self.deferred.remove(&job) {
            return Some(d);
        }
        let there = match place {
            Place::Current => self.current.as_ref().is_some_and(|c| c.job == job),
            Place::Queued => self.queue.iter().any(|o| o.job == job && o.own.is_none()),
            Place::Sent => self.inflight.contains_key(&job) || self.orphans.contains_key(&job),
        };
        if !there {
            self.late_reads += 1;
        }
        None
    }

    fn is_current(&self, gen: &Gen) -> bool {
        self.child.as_ref().is_some_and(|c| c.id == gen.id)
    }

    /// A crash-loop pause whose window has passed ends: stopped, and the
    /// next request starts a helper.
    fn settle(&mut self, now: Instant) {
        if self.phase == Phase::Failing && self.failing_until.is_some_and(|t| now >= t) {
            self.phase = Phase::Stopped;
            self.failing_until = None;
            self.reason = None;
            self.deaths.clear();
        }
    }

    fn take_abort(&mut self, job: u64) -> Option<Abort> {
        match &self.current {
            Some(c) if c.job == job => c.abort,
            _ => None,
        }
    }

    /// When an idle helper is to be stopped, if it is idle.
    fn idle_deadline(&self) -> Option<Instant> {
        let cfg = self.cfg.as_ref()?;
        let idle = self.phase == Phase::Running
            && self.child.is_some()
            && cfg.idle_exit_ms > 0
            && self.queue.is_empty()
            && self.current.is_none()
            && self.inflight.is_empty()
            && self.orphans.is_empty()
            && self.views.is_empty();
        idle.then(|| self.last_activity + Duration::from_millis(cfg.idle_exit_ms))
    }
}

struct Shared {
    pool: PoolHandle,
    st: Mutex<State>,
    /// The writer waits on it.
    cv: Condvar,
    store: Mutex<Store>,
}

impl Shared {
    /// Post a request's completion; its place in the pool's order (`None`:
    /// the pool is closed).
    fn post_job(&self, job: u64, status: i32, result: Vec<u8>) -> Option<u64> {
        self.pool.post(Done { job, kind: KIND_WEB, status, result: Some(result) })
    }

    fn post_event(&self, text: String) {
        let _ = self.pool.post(Done { job: 0, kind: KIND_WEB_EVENT, status: OK, result: Some(text.into_bytes()) });
    }

    /// The library's own engine event about `gen` (none: no helper ran):
    /// its pid, and its engine's name once its hello succeeded (`null`
    /// before).
    fn engine_event(&self, state: &str, gen: Option<&Gen>, reason: Option<&str>) {
        let pid = gen.map(|g| g.pid.to_string()).unwrap_or_else(|| "null".into());
        let engine = gen.and_then(|g| g.engine.get()).map(String::as_str).unwrap_or("null");
        let reason = reason.map(json_string).unwrap_or_else(|| "null".into());
        self.post_event(format!(r#"{{"event":"engine","state":"{state}","pid":{pid},"engine":{engine},"reason":{reason}}}"#));
    }

    fn view_lost(&self, view: u64, reason: &str) {
        self.post_event(format!(r#"{{"event":"view_lost","view":{view},"reason":{}}}"#, json_string(reason)));
    }

    fn lock_st(&self) -> MutexGuard<'_, State> {
        lock(&self.st)
    }
}

/// The web client of one context. Dropping it does not stop the helper;
/// [`WebClient::shutdown`] does.
pub struct WebClient {
    sh: Arc<Shared>,
}

impl WebClient {
    /// A client completing through `pool`; nothing starts until the first
    /// send after a config.
    pub fn new(pool: PoolHandle) -> WebClient {
        let st = State {
            cfg: None,
            phase: Phase::Stopped,
            reason: None,
            child: None,
            next_gen: 0,
            writer: false,
            queue: VecDeque::new(),
            current: None,
            inflight: HashMap::new(),
            orphans: HashMap::new(),
            own: HashMap::new(),
            ping: None,
            armed: None,
            views: HashSet::new(),
            starts: 0,
            crashes: 0,
            deaths: VecDeque::new(),
            failing_until: None,
            hello: None,
            last_activity: Instant::now(),
            dropped_events: 0,
            held: None,
            deferred: HashMap::new(),
            paused: None,
            deferred_total: 0,
            kept_total: 0,
            late_reads: 0,
        };
        let handled = pool.clone();
        let store = Store::with_handled(96 << 20, move || handled.handled());
        let sh = Shared { pool, st: Mutex::new(st), cv: Condvar::new(), store: Mutex::new(store) };
        WebClient { sh: Arc::new(sh) }
    }

    /// Replace the config for the next start; the cache budget and the
    /// library's timers apply at once, and a stop with a reason
    /// (`unavailable`, `failing`) is cleared. A running helper keeps running.
    pub fn configure(&self, cfg: Config) {
        let sh = &*self.sh;
        let mut st = sh.lock_st();
        if st.phase == Phase::Closed {
            return;
        }
        let budget = cfg.cache_bytes;
        st.cfg = Some(cfg);
        if matches!(st.phase, Phase::Unavailable | Phase::Failing) {
            st.phase = Phase::Stopped;
            st.reason = None;
            st.failing_until = None;
            st.deaths.clear();
        }
        let dropped = {
            let mut store = lock(&sh.store);
            store.set_budget(budget);
            store.take_dropped()
        };
        drop(st);
        drop(dropped);
        sh.cv.notify_all();
    }

    /// Queue a request whose bytes the library owns: its job id, or EINVAL
    /// (bad op, view, flags or size; no config yet) or ESHUTDOWN (closed).
    pub fn send(&self, op: u32, view: u64, flags: u32, head: Vec<u8>, body: Vec<u8>) -> Result<u64, i32> {
        self.queue_request(op, view, flags, Bytes::Owned(head), Bytes::Owned(body))
    }

    /// Queue a request read in place (`jnv_web_send`), as [`WebClient::send`].
    ///
    /// # Safety
    /// `head` and `body` are each NULL with its length 0, or valid for its
    /// length, and stay valid and unchanged until `jnv_poll` returned the
    /// request's completion, or for the rest of the process after the
    /// client is shut down. On an error nothing is kept.
    #[allow(clippy::too_many_arguments)] // jnv_web_send's arguments, as they come
    pub unsafe fn send_borrowed(
        &self,
        op: u32,
        view: u64,
        flags: u32,
        head: *const u8,
        head_len: usize,
        body: *const u8,
        body_len: usize,
    ) -> Result<u64, i32> {
        if (head.is_null() && head_len > 0) || (body.is_null() && body_len > 0) {
            return Err(EINVAL);
        }
        let (h, b) = (Bytes::Borrowed(SendPtr(head, head_len)), Bytes::Borrowed(SendPtr(body, body_len)));
        self.queue_request(op, view, flags, h, b)
    }

    fn queue_request(&self, op: u32, view: u64, flags: u32, head: Bytes, body: Bytes) -> Result<u64, i32> {
        let known = matches!(op, 2..=11) || op == WEB_PING || op == WEB_DEBUG;
        if !known || (is_view_op(op as u16) && view == 0) {
            return Err(EINVAL);
        }
        if flags & !WEB_CACHE != 0 || (flags & WEB_CACHE != 0 && op != WEB_RENDER) {
            return Err(EINVAL);
        }
        if head.len() as u64 > proto::MAX_HEAD as u64
            || proto::LEN_MIN as u64 + head.len() as u64 + body.len() as u64 > proto::MAX_LEN as u64
        {
            return Err(EINVAL);
        }
        let sh = &self.sh;
        let mut st = sh.lock_st();
        if st.phase == Phase::Closed {
            return Err(ESHUTDOWN);
        }
        if st.cfg.is_none() {
            return Err(EINVAL);
        }
        let job = sh.pool.reserve_id();
        st.queue.push_back(Out { job, op: op as u16, view, flags: flags as u16, head, body, key: None, retried: false, own: None });
        if st.writer {
            drop(st);
            sh.cv.notify_one();
            return Ok(job);
        }
        st.writer = true;
        drop(st);
        let w = sh.clone();
        let spawned = thread::Builder::new().name("jnv-web-w".into()).stack_size(THREAD_STACK).spawn(move || writer(w));
        if spawned.is_err() {
            let mut st = sh.lock_st();
            st.writer = false;
            st.queue.retain(|o| o.job != job);
            return Err(EINVAL);
        }
        Ok(job)
    }

    /// Cancel a web request: OK when it was queued (it completes
    /// CANCELLED now) or the helper has it (it is cancelled there), ENOJOB
    /// otherwise.
    pub fn cancel(&self, job: u64) -> i32 {
        let sh = &*self.sh;
        let mut st = sh.lock_st();
        if job == 0 || st.phase == Phase::Closed {
            return ENOJOB;
        }
        if let Some(i) = st.queue.iter().position(|o| o.job == job && o.own.is_none()) {
            let o = st.queue.remove(i);
            st.complete(sh, job, CANCELLED, CANCELLED_JSON.to_vec());
            drop(st);
            drop(o);
            return OK;
        }
        if let Some(c) = st.current.as_mut().filter(|c| c.job == job) {
            c.abort.get_or_insert(Abort::Cancelled);
            // The writer may be waiting for a start with it.
            drop(st);
            sh.cv.notify_all();
            return OK;
        }
        if let Some(f) = st.orphans.get_mut(&job) {
            f.cancel_sent = true;
            return OK;
        }
        let Some(f) = st.inflight.get_mut(&job) else { return ENOJOB };
        if !f.cancel_sent {
            f.cancel_sent = true;
            let gen = f.gen;
            let cj = sh.pool.reserve_id();
            st.own.insert(cj, (Own::Cancel, gen));
            st.queue.push_front(Out::own(cj, Own::Cancel, gen, format!("{{\"target\":{job}}}").into_bytes()));
            drop(st);
            sh.cv.notify_one();
        }
        OK
    }

    /// A frame by id, or `None` when unknown or evicted.
    pub fn frame(&self, id: u64) -> Option<Arc<Frame>> {
        lock(&self.sh.store).get(id)
    }

    /// `jnv_web_state`'s JSON.
    pub fn state_json(&self) -> Vec<u8> {
        let sh = &*self.sh;
        let mut st = sh.lock_st();
        st.settle(Instant::now());
        let stats = lock(&sh.store).stats();
        let null = || "null".to_string();
        let state = if st.cfg.is_none() && st.phase != Phase::Closed { "unconfigured" } else { st.phase.name() };
        let hello = match &st.hello {
            Some(h) if h.first() == Some(&b'{') && h.last() == Some(&b'}') => String::from_utf8_lossy(h).into_owned(),
            Some(h) => json_string(&String::from_utf8_lossy(h)),
            None => null(),
        };
        let own_queued = st.queue.iter().filter(|o| o.own.is_some()).count();
        format!(
            concat!(
                r#"{{"state":"{}","reason":{},"pid":{},"hello":{},"starts":{},"crashes":{},"inflight":{},"#,
                r#""queued":{},"views":{},"cache_bytes":{},"cache_budget":{},"cache_entries":{},"frames":{},"dropped_events":{},"#,
                r#""late_reads":{},"deferred":{},"kept":{},"held":{},"log":{}}}"#
            ),
            state,
            st.reason.as_deref().map(json_string).unwrap_or_else(null),
            st.child.as_ref().map(|c| c.pid.to_string()).unwrap_or_else(null),
            hello,
            st.starts,
            st.crashes,
            st.inflight.len() + st.orphans.len(),
            st.queue.len() - own_queued + st.current.is_some() as usize,
            st.views.len(),
            stats.bytes,
            stats.budget,
            stats.entries,
            stats.frames,
            st.dropped_events,
            st.late_reads,
            st.deferred_total,
            st.kept_total,
            st.held.map(|j| j.to_string()).unwrap_or_else(null),
            st.cfg.as_ref().and_then(|c| c.log.as_ref()).map(|l| json_string(&l.to_string_lossy())).unwrap_or_else(null),
        )
        .into_bytes()
    }

    /// Stop the helper now, never waiting: every request not answered yet
    /// fails `stopped`, every open view is lost (`stopped`). The next
    /// request starts a new helper.
    pub fn stop(&self) {
        let sh = &*self.sh;
        let mut st = sh.lock_st();
        if st.phase == Phase::Closed {
            return;
        }
        let gen = st.child.take();
        // Only a helper that posted `started` gets `stopped`: one still in
        // its hello never started.
        let started = gen.as_ref().is_some_and(|g| g.engine.get().is_some());
        let queued: Vec<Out> = st.queue.drain(..).collect();
        let mut failed: Vec<u64> = queued.iter().filter(|o| o.own.is_none()).map(|o| o.job).collect();
        let mut inflight: Vec<(u64, Inflight)> = st.inflight.drain().collect();
        inflight.extend(st.orphans.drain());
        failed.extend(inflight.iter().map(|(j, _)| *j));
        failed.sort_unstable();
        if let Some(c) = st.current.as_mut() {
            c.abort = Some(Abort::Stopped);
        }
        st.own.clear();
        st.ping = None;
        st.armed = None;
        let mut views: Vec<u64> = st.views.drain().collect();
        views.sort_unstable();
        if matches!(st.phase, Phase::Running | Phase::Starting | Phase::Stopped) {
            st.phase = Phase::Stopped;
            st.reason = None;
        }
        for j in failed {
            st.complete(sh, j, ERR, error_json("stopped", "the web helper was stopped"));
        }
        for v in views {
            sh.view_lost(v, "stopped");
        }
        if let Some(g) = gen.as_deref().filter(|_| started) {
            sh.engine_event("stopped", Some(g), Some("stop"));
        }
        let dropped = {
            let mut store = lock(&sh.store);
            store.unpin_all();
            store.take_dropped()
        };
        drop(st);
        drop(dropped);
        drop((queued, inflight));
        if let Some(g) = gen {
            g.shut();
            g.signal(libc::SIGTERM);
        }
        sh.cv.notify_all();
    }

    /// Close: the helper is told to go (its connection ends, SIGTERM) and
    /// nothing completes any more. Never waits; the threads end by
    /// themselves (the reader after reaping the helper).
    pub fn shutdown(&self) {
        let sh = &*self.sh;
        let mut st = sh.lock_st();
        if st.phase == Phase::Closed {
            return;
        }
        st.phase = Phase::Closed;
        let gen = st.child.take();
        drop(st);
        if let Some(g) = gen {
            g.shut();
            g.signal(libc::SIGTERM);
        }
        sh.cv.notify_all();
    }
}

impl Drop for WebClient {
    fn drop(&mut self) {
        self.shutdown();
    }
}

// ----- the writer -----

fn writer(sh: Arc<Shared>) {
    let r = guard(|| loop {
        let Some(o) = next_item(&sh) else { break };
        process(&sh, o);
    });
    let mut st = sh.lock_st();
    st.writer = false;
    if r.is_err() {
        // A bug: its hold ends (the bytes went with the unwinding), a
        // completion that waited for it is posted, a reply its reader keeps
        // back is let go.
        st.held = None;
        let waiting: Vec<(u64, (i32, Vec<u8>))> = st.deferred.drain().collect();
        for (j, (status, json)) in waiting {
            sh.post_job(j, status, json);
        }
        if st.paused.take().is_some() {
            if let Some(g) = &st.child {
                g.wake();
            }
        }
    }
    if r.is_err() && st.phase != Phase::Closed {
        // What this writer worked on fails, and the next send starts a new
        // writer.
        let jobs: Vec<u64> = st.current.take().map(|c| c.job).into_iter().collect();
        for j in jobs {
            st.complete(&sh, j, ERR, error_json("engine", "internal error in the web client"));
        }
    }
    if st.phase == Phase::Closed {
        // Free what is left here, not on the caller's thread.
        let q = std::mem::take(&mut st.queue);
        let f = std::mem::take(&mut st.inflight);
        let o = std::mem::take(&mut st.orphans);
        drop(st);
        drop((q, f, o));
    }
}

/// The next request, or `None` once closed. Stops an idle helper while it
/// waits.
fn next_item(sh: &Shared) -> Option<Out> {
    let mut st = sh.lock_st();
    loop {
        if st.phase == Phase::Closed {
            return None;
        }
        if let Some(o) = st.queue.pop_front() {
            if o.own.is_none() {
                st.current = Some(Current { job: o.job, abort: None });
            }
            return Some(o);
        }
        let now = Instant::now();
        match st.idle_deadline() {
            Some(d) if now >= d => {
                let gen = st.child.take();
                st.phase = Phase::Stopped;
                st.reason = None;
                st.ping = None;
                st.armed = None;
                if let Some(g) = &gen {
                    sh.engine_event("stopped", Some(g), Some("idle"));
                }
                drop(st);
                if let Some(g) = gen {
                    let m = Msg { op: proto::SHUTDOWN, job: sh.pool.reserve_id(), ..Msg::default() };
                    let _ = proto::send(g.sock.as_fd(), &m);
                    g.shut();
                }
                st = sh.lock_st();
            }
            Some(d) => st = sh.cv.wait_timeout(st, d - now).unwrap_or_else(|e| e.into_inner()).0,
            None => st = sh.cv.wait(st).unwrap_or_else(|e| e.into_inner()),
        }
    }
}

/// Whether `o` is a render the frame cache may answer.
fn is_cacheable(o: &Out) -> bool {
    o.own.is_none() && o.op == proto::RENDER && o.flags & proto::F_CACHE != 0
}

/// Answer request `job` from the frame cache when its key and lengths hit:
/// its reply with `"cached":true` is posted and the frame held until the
/// caller has handled it. Called with `st` locked (the order is `st`, then
/// `store`); false on a miss.
fn answer_hit(sh: &Shared, st: &mut State, job: u64, key: &[u64; 2], head_len: usize, body_len: usize) -> bool {
    let mut store = lock(&sh.store);
    let Some((frame, reply)) = store.lookup(key, head_len, body_len) else { return false };
    let text = splice_tail(&reply, &format!("\"frame\":{frame},\"cached\":true")).unwrap_or(reply);
    if let Some(place) = st.complete(sh, job, OK, text) {
        store.hold(frame, place);
    }
    true
}

fn process(sh: &Arc<Shared>, mut o: Out) {
    if let Some((_, gen)) = o.own {
        return send_own(sh, o, gen);
    }
    if is_cacheable(&o) {
        // Hashed here, with no lock held, the request held meanwhile; a hit
        // never needs the helper, whatever the state.
        let mut st = sh.lock_st();
        let key = match o.key {
            Some(k) => k,
            None => {
                if st.phase == Phase::Closed {
                    return;
                }
                st.held = Some(o.job);
                drop(st);
                let k = cache_key(o.op, o.flags, o.head.as_slice(), o.body.as_slice());
                st = sh.lock_st();
                if let Some((status, json)) = st.release(o.job, Place::Current) {
                    // Completed while it was read: posted now that the read
                    // ended, after its bytes are dropped.
                    st.current = None;
                    let job = o.job;
                    drop(st);
                    drop(o);
                    sh.post_job(job, status, json);
                    return;
                }
                o.key = Some(k);
                k
            }
        };
        if st.phase == Phase::Closed {
            return;
        }
        if let Some(a) = st.take_abort(o.job) {
            st.current = None;
            return finish_abort(sh, &mut st, o.job, a);
        }
        if answer_hit(sh, &mut st, o.job, &key, o.head.len(), o.body.len()) {
            st.current = None;
            return;
        }
    }
    loop {
        let mut st = sh.lock_st();
        if st.phase == Phase::Closed {
            return;
        }
        if let Some(a) = st.take_abort(o.job) {
            st.current = None;
            return finish_abort(sh, &mut st, o.job, a);
        }
        let now = Instant::now();
        st.settle(now);
        match st.phase {
            Phase::Unavailable | Phase::Failing => {
                let why = st.reason.clone().unwrap_or_else(|| "the web helper is not available".into());
                st.current = None;
                st.complete(sh, o.job, ERR, error_json("failing", &why));
                return;
            }
            Phase::Running if st.child.is_some() => {
                let g = st.child.clone().expect("checked above");
                let deadline = now + st.cfg.as_ref().map(|c| c.timeout()).unwrap_or(Duration::from_secs(30));
                st.inflight.insert(
                    o.job,
                    Inflight {
                        gen: g.id,
                        op: o.op,
                        view: o.view,
                        flags: o.flags,
                        key: o.key,
                        head_len: o.head.len(),
                        body_len: o.body.len(),
                        deadline,
                        extensions: 0,
                        retried: o.retried,
                        cancel_sent: false,
                        keep: None,
                    },
                );
                if st.armed.is_none_or(|a| deadline < a) {
                    st.armed = Some(deadline);
                    g.wake();
                }
                st.current = None;
                st.last_activity = now;
                // Its bytes are read by the send, with no lock held.
                st.held = Some(o.job);
                drop(st);
                let m = Msg { op: o.op, flags: o.flags, job: o.job, view: o.view, ..Msg::default() };
                let r = proto::send_with(g.sock.as_fd(), &m, o.head.as_slice(), o.body.as_slice());
                return after_send(sh, &g, o.job, o.op, (o.head, o.body), r);
            }
            Phase::Starting => {
                // The hello is the reader's. Meanwhile the queued cache hits
                // are answered, then this waits for the start's outcome
                // (or a new request, a cancel or a stop).
                let mut st = serve_queued_hits(sh, st);
                if st.phase == Phase::Starting && st.take_abort(o.job).is_none() {
                    drop(sh.cv.wait(st).unwrap_or_else(|e| e.into_inner()));
                }
            }
            _ if is_view_op(o.op) && o.op != proto::VIEW_OPEN && st.child.is_none() => {
                // No helper, so no view: it was lost or never opened.
                st.current = None;
                let why = format!("no view {}: no web helper is running", o.view);
                st.complete(sh, o.job, ERR, error_json("bad_request", &why));
                return;
            }
            _ => {
                drop(st);
                start(sh, &o);
            }
        }
    }
}

/// While a start is in progress, answer every queued request the frame
/// cache can: each queued cacheable render not hashed yet is hashed with
/// no lock held (held, and its bytes out of the queue entry meanwhile, so
/// a cancel or a stop frees nothing the hash reads) and answered on a hit.
/// Returns with `st` locked again and no cacheable render left unhashed in
/// the queue.
fn serve_queued_hits<'a>(sh: &'a Shared, mut st: MutexGuard<'a, State>) -> MutexGuard<'a, State> {
    loop {
        if st.phase == Phase::Closed {
            return st;
        }
        let Some(i) = st.queue.iter().position(|o| is_cacheable(o) && o.key.is_none()) else { return st };
        let q = &mut st.queue[i];
        let (job, op, flags) = (q.job, q.op, q.flags);
        let (head, body) = (std::mem::take(&mut q.head), std::mem::take(&mut q.body));
        st.held = Some(job);
        drop(st);
        let key = cache_key(op, flags, head.as_slice(), body.as_slice());
        st = sh.lock_st();
        if let Some((status, json)) = st.release(job, Place::Queued) {
            // Cancelled or stopped while it was read: posted now that the
            // read ended, after its bytes are dropped (unlocked).
            drop(st);
            drop((head, body));
            sh.post_job(job, status, json);
            st = sh.lock_st();
            continue;
        }
        let Some(i) = st.queue.iter().position(|o| o.job == job && o.own.is_none()) else {
            // Gone past the rule (counted in late_reads): its bytes go here.
            drop(st);
            drop((head, body));
            st = sh.lock_st();
            continue;
        };
        let (head_len, body_len) = (head.len(), body.len());
        let q = &mut st.queue[i];
        (q.head, q.body, q.key) = (head, body, Some(key));
        if st.phase != Phase::Closed && answer_hit(sh, &mut st, job, &key, head_len, body_len) {
            let o = st.queue.remove(i);
            drop(st);
            drop(o);
            st = sh.lock_st();
        }
    }
}

fn finish_abort(sh: &Shared, st: &mut State, job: u64, a: Abort) {
    let _ = match a {
        Abort::Cancelled => st.complete(sh, job, CANCELLED, CANCELLED_JSON.to_vec()),
        Abort::Stopped => st.complete(sh, job, ERR, error_json("stopped", "the web helper was stopped")),
    };
}

/// After a request's send: a failed send ends the connection (the reader
/// runs the death path); the hold ends (a completion that came during the
/// send is posted once the bytes are dropped, and a reply its reader kept
/// back is let go); a render's bytes go back to its entry for a resend, or
/// to the queue when the helper died while they were out.
fn after_send(sh: &Shared, g: &Gen, job: u64, op: u16, bytes: (Bytes, Bytes), r: io::Result<()>) {
    if r.is_err() {
        g.shut();
    }
    let mut st = sh.lock_st();
    let done = st.release(job, Place::Sent);
    if st.paused == Some(job) {
        st.paused = None;
        g.wake();
    }
    if let Some((status, json)) = done {
        drop(st);
        drop(bytes);
        sh.post_job(job, status, json);
        return;
    }
    if op != proto::RENDER {
        drop(st);
        return drop(bytes);
    }
    let (head, body) = bytes;
    if let Some(f) = st.inflight.get_mut(&job) {
        if f.gen == g.id {
            f.keep = Some((head, body));
            return;
        }
    }
    if let Some(f) = st.orphans.remove(&job) {
        if st.phase == Phase::Closed {
            drop(st);
            return drop((head, body));
        }
        if f.cancel_sent {
            st.complete(sh, job, CANCELLED, CANCELLED_JSON.to_vec());
            drop(st);
            return drop((head, body));
        }
        // The writer (this thread) takes it next.
        st.queue.push_front(Out { job, op: f.op, view: f.view, flags: f.flags, head, body, key: f.key, retried: true, own: None });
    }
}

/// Send one of the library's own messages to the helper it is for.
fn send_own(sh: &Shared, o: Out, gen: u64) {
    let g = {
        let mut st = sh.lock_st();
        match &st.child {
            Some(c) if c.id == gen && st.phase == Phase::Running => c.clone(),
            _ => {
                st.own.remove(&o.job);
                return;
            }
        }
    };
    // The library's own bytes, never a caller's.
    let m = Msg { op: o.op, job: o.job, ..Msg::default() };
    if proto::send_with(g.sock.as_fd(), &m, o.head.as_slice(), &[]).is_err() {
        g.shut();
    }
}

/// Why a helper's connection ended.
enum Leave {
    Eof,
    Error(io::Error),
    Protocol(io::Error),
    HelloTimeout,
}

/// `hello` with the first request's scale, when `first_head` (that
/// request's head) has one: a Chrome's real device scale is set when it
/// starts, so the hello saves a session its second Chrome. Unchanged when
/// the head has none or `hello` is no object (the helper answers that).
fn hello_with_scale(hello: &[u8], first_head: Option<&[u8]>) -> Vec<u8> {
    first_head
        .and_then(|h| top_level_number(h, "scale"))
        .and_then(|n| splice_head(hello, &format!("\"scale\":{n}")))
        .unwrap_or_else(|| hello.to_vec())
}

/// Start a helper: spawn it and hand it to a reader thread of its own,
/// which does the hello ([`run_hello`]). `first` is the request the writer
/// holds, that this start is for. Returns at once with the state
/// `starting`, or `unavailable` when nothing could be started, or after
/// the death path when no reader thread could be had.
fn start(sh: &Arc<Shared>, first: &Out) {
    let (cfg, id, hello) = {
        let mut st = sh.lock_st();
        if st.phase == Phase::Closed {
            return;
        }
        st.next_gen += 1;
        let cfg = st.cfg.clone().expect("a request implies a config");
        // Read under the lock: the writer's request is not complete, so
        // its bytes are valid.
        let hello = hello_with_scale(&cfg.hello, first.own.is_none().then(|| first.head.as_slice()));
        (cfg, st.next_gen, hello)
    };
    let path = cfg.helper.to_string_lossy().into_owned();
    // The log is opened here, not by the spawn, so a log that cannot be
    // opened (its directory missing) is named as such.
    let errlog = match cfg.log.as_deref().map(spawn::open_log).transpose() {
        Ok(fd) => fd,
        Err(e) => {
            let log = cfg.log.as_deref().map(|l| l.to_string_lossy().into_owned()).unwrap_or_default();
            return unavailable(sh, None, format!("cannot open the web helper's log {log}: {e}"), None);
        }
    };
    let child = match spawn::spawn_fds(&[&cfg.helper, c"--serve"], errlog, &cfg.env) {
        Ok(c) => c,
        Err(e) => return unavailable(sh, None, format!("cannot start the web helper {path}: {e}"), None),
    };
    let pid = child.pid;
    let gen = match Gen::new(id, child) {
        Ok(g) => Arc::new(g),
        Err(e) => {
            spawn::reap(pid, 0);
            return unavailable(sh, None, format!("cannot start the web helper {path}: {e}"), None);
        }
    };
    {
        let mut st = sh.lock_st();
        st.starts += 1;
        if st.phase == Phase::Closed {
            drop(st);
            gen.shut();
            gen.reap(GO_WAIT);
            return;
        }
        st.child = Some(gen.clone());
        st.phase = Phase::Starting;
        st.ping = None;
        st.armed = None;
    }
    let (w, g) = (sh.clone(), gen.clone());
    let spawned = thread::Builder::new().name("jnv-web-r".into()).stack_size(THREAD_STACK).spawn(move || reader(w, g, hello, path));
    if spawned.is_err() {
        gen.signal(libc::SIGKILL);
        gen.shut();
        let st = gen.reap(END_WAIT);
        death(sh, &gen, describe(&gen, None, st, "could not get a reader thread"));
    }
}

/// The hello, on the helper's reader thread (the writer sends nothing to a
/// helper that is starting). True once the helper runs (`started`
/// posted, the writer woken); false when it was refused, failed, or was
/// told to go meanwhile, each dealt with here.
fn run_hello(sh: &Shared, gen: &Arc<Gen>, hello: &[u8], path: &str, rd: &mut Reader) -> bool {
    match handshake(gen, hello, rd) {
        Ok(reply) if reply.flags & proto::F_ERROR == 0 => {
            let mut st = sh.lock_st();
            if !st.is_current(gen) {
                drop(st);
                gen.shut();
                gen.reap(GO_WAIT);
                return false;
            }
            st.phase = Phase::Running;
            st.reason = None;
            st.last_activity = Instant::now();
            let engine = top_level_string(&reply.head, "engine").map(|e| json_string(&e)).unwrap_or_else(|| "null".into());
            let _ = gen.engine.set(engine);
            st.hello = Some(reply.head);
            sh.engine_event("started", Some(gen), None);
            drop(st);
            sh.cv.notify_all();
            true
        }
        Ok(reply) => {
            let text = String::from_utf8_lossy(&reply.head).into_owned();
            gen.shut();
            unavailable(sh, Some(gen), format!("the web helper {path} refused the hello: {text}"), Some(reply.head));
            gen.reap(GO_WAIT);
            false
        }
        Err(why) => {
            if !sh.lock_st().is_current(gen) {
                gen.shut();
                gen.reap(GO_WAIT);
                return false;
            }
            if !matches!(why, Leave::Eof) {
                gen.signal(libc::SIGKILL);
            }
            gen.shut();
            let st = gen.reap(END_WAIT);
            let what = match &why {
                Leave::Eof => "ended before it answered the hello".to_string(),
                Leave::Error(e) => format!("failed during the hello ({e})"),
                Leave::Protocol(e) => format!("answered the hello with something the protocol does not allow ({e})"),
                Leave::HelloTimeout => format!("did not answer the hello within {} s", HELLO_WAIT.as_secs()),
            };
            death(sh, gen, describe(gen, None, st, &what));
            false
        }
    }
}

/// Send the hello and wait for its reply.
fn handshake(gen: &Gen, hello: &[u8], rd: &mut Reader) -> Result<Msg, Leave> {
    proto::send(gen.sock.as_fd(), &Msg { op: proto::HELLO, head: hello.to_vec(), ..Msg::default() }).map_err(Leave::Error)?;
    let end = Instant::now() + HELLO_WAIT;
    loop {
        match rd.take_buffered() {
            Ok(Some(m)) if m.op == proto::REPLY && m.job == 0 => return Ok(m),
            Ok(Some(m)) => {
                let e = io::Error::new(io::ErrorKind::InvalidData, format!("op {} before the hello reply", m.op));
                return Err(Leave::Protocol(e));
            }
            Ok(None) => {}
            Err(e) => return Err(Leave::Protocol(e)),
        }
        let left = end.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(Leave::HelloTimeout);
        }
        let mut p = libc::pollfd { fd: gen.sock.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        // SAFETY: poll of one pollfd.
        let n = unsafe { libc::poll(&mut p, 1, poll_ms(Some(left))) };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(Leave::Error(e));
        }
        if n == 0 {
            continue;
        }
        match rd.fill(gen.sock.as_fd()) {
            Ok(0) => return Err(Leave::Eof),
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(Leave::Error(e)),
        }
    }
}

/// A poll timeout in milliseconds, rounded up; -1 for none.
fn poll_ms(d: Option<Duration>) -> i32 {
    match d {
        None => -1,
        Some(d) => d.as_micros().div_ceil(1000).min(i32::MAX as u128) as i32,
    }
}

/// The helper refused the hello (`gen`) or cannot start (no `gen`): no
/// restart until the next config. The writer then fails each request that
/// needs the helper `failing` (a cache hit is still answered). The reason
/// points at the log only when a helper ran, since one that never started
/// wrote nothing there.
fn unavailable(sh: &Shared, gen: Option<&Arc<Gen>>, why: String, hello: Option<Vec<u8>>) {
    let mut st = sh.lock_st();
    if st.phase == Phase::Closed {
        return;
    }
    if let Some(g) = gen {
        if !st.is_current(g) {
            return;
        }
    }
    st.child = None;
    st.phase = Phase::Unavailable;
    let see = gen.and(st.cfg.as_ref()).map(|c| c.see_log()).unwrap_or_default();
    let reason = format!("{why}{see}");
    st.reason = Some(reason.clone());
    if hello.is_some() {
        st.hello = hello;
    }
    sh.engine_event("unavailable", gen.map(|g| &**g), Some(&reason));
    drop(st);
    // The writer may be waiting for this start.
    sh.cv.notify_all();
}

/// `the web helper (pid N) <what>, <exit status>`.
fn describe(gen: &Gen, why: Option<&Leave>, status: Option<i32>, what: &str) -> String {
    let mut s = format!("the web helper (pid {}) ", gen.pid);
    if gen.hung.load(Ordering::SeqCst) {
        s.push_str(&format!("stopped answering (no reply to a ping within {} s) and ", PONG_WAIT.as_secs()));
    } else if let Some(Leave::Protocol(e)) = why {
        s.push_str(&format!("sent something the protocol does not allow ({e}) and "));
    } else if let Some(Leave::Error(e)) = why {
        s.push_str(&format!("could not be read ({e}) and "));
    } else if !what.is_empty() {
        s.push_str(what);
        s.push_str(" and ");
    }
    match status {
        Some(st) => s.push_str(&spawn::describe_status(st)),
        None => s.push_str("ended"),
    }
    s
}

/// The death path for `gen`, when it is still the current helper (see the
/// module documentation).
fn death(sh: &Shared, gen: &Gen, why: String) {
    let mut st = sh.lock_st();
    if !st.is_current(gen) || st.phase == Phase::Closed {
        return;
    }
    st.child = None;
    st.ping = None;
    st.armed = None;
    st.crashes += 1;
    let now = Instant::now();
    let cfg = st.cfg.clone().expect("a helper ran, so there is a config");
    let window = Duration::from_millis(cfg.crash_window_ms);
    st.deaths.push_back(now);
    while st.deaths.front().is_some_and(|&t| now.duration_since(t) > window) {
        st.deaths.pop_front();
    }
    let reason = format!("{why}{}", cfg.see_log());
    sh.engine_event("crashed", Some(gen), Some(&reason));
    let mut views: Vec<u64> = st.views.drain().collect();
    views.sort_unstable();
    for v in views {
        sh.view_lost(v, "engine restarted");
    }
    let mut ids: Vec<u64> = st.inflight.iter().filter(|(_, f)| f.gen == gen.id).map(|(&j, _)| j).collect();
    ids.sort_unstable();
    let mut resend = Vec::new();
    for j in ids {
        let f = st.inflight.remove(&j).expect("listed above");
        if f.cancel_sent {
            st.complete(sh, j, CANCELLED, CANCELLED_JSON.to_vec());
        } else if f.op == proto::RENDER && !f.retried {
            match f.keep {
                Some((head, body)) => {
                    resend.push(Out { job: j, op: f.op, view: f.view, flags: f.flags, head, body, key: f.key, retried: true, own: None })
                }
                None => {
                    st.orphans.insert(j, f);
                }
            }
        } else {
            let msg = if f.retried {
                format!("the web helper died twice with this request: {reason}")
            } else {
                format!("the web helper died with this request: {reason}")
            };
            st.complete(sh, j, ERR, error_json("crashed", &msg));
        }
    }
    st.own.retain(|_, (_, g)| *g != gen.id);
    for o in resend.into_iter().rev() {
        st.queue.push_front(o);
    }
    if st.deaths.len() >= cfg.crash_limit as usize {
        st.phase = Phase::Failing;
        st.failing_until = Some(now + window);
        let r = format!(
            "the web helper crashed {} times within {} s; restarts pause for {} s{}",
            st.deaths.len(),
            window.as_secs_f64(),
            window.as_secs_f64(),
            cfg.see_log()
        );
        st.reason = Some(r.clone());
        // The writer fails each queued request that needs the helper (the
        // resends above too); a cache hit is still answered.
        sh.engine_event("failing", Some(gen), Some(&r));
    } else {
        st.phase = Phase::Stopped;
        st.reason = Some(reason);
    }
    let dropped = {
        let mut store = lock(&sh.store);
        store.unpin_all();
        store.take_dropped()
    };
    drop(st);
    drop(dropped);
    sh.cv.notify_all();
}

// ----- the reader -----

/// A helper's reader: the hello, then every read until the connection
/// ends, then the end (a reap, and the death path unless the helper was
/// told to go).
fn reader(sh: Arc<Shared>, gen: Arc<Gen>, hello_head: Vec<u8>, path: String) {
    let mut rd = Reader::new();
    let r = guard(|| run_hello(&sh, &gen, &hello_head, &path, &mut rd).then(|| read_loop(&sh, &gen, &mut rd)));
    let why = match r {
        Ok(None) => return,
        Ok(Some(w)) => w,
        Err(m) => Leave::Error(io::Error::other(format!("internal error: {m}"))),
    };
    if !sh.lock_st().is_current(&gen) {
        // Told to go (stop, close, idle exit): reap it, nothing more.
        gen.shut();
        gen.reap(GO_WAIT);
        return;
    }
    if !matches!(why, Leave::Eof) {
        gen.signal(libc::SIGKILL);
    }
    gen.shut();
    let st = gen.reap(END_WAIT);
    let text = describe(&gen, Some(&why), st, "");
    death(&sh, &gen, text);
}

/// Messages a reader keeps back, in order: a reply to a request whose
/// bytes the writer is still sending (it waits until the send returned,
/// see the module), and everything that came after it.
type Kept = VecDeque<(Msg, Option<Result<shm::ShmMap, String>>)>;

/// How long a reader whose connection ended waits for the writer before
/// what it kept back is given up (the writer's send ends at once on the
/// shut socket, so this is never reached unless the writer is stuck).
const KEPT_WAIT: Duration = Duration::from_secs(5);

fn read_loop(sh: &Shared, gen: &Gen, rd: &mut Reader) -> Leave {
    let mut kept = Kept::new();
    let why = read_until_end(sh, gen, rd, &mut kept);
    if !kept.is_empty() {
        flush_kept(sh, gen, &mut kept);
    }
    why
}

/// The connection ended with messages kept back: end it both ways (a send
/// still in progress fails at once), then deliver them as the writer's
/// hold ends, before the end is dealt with.
fn flush_kept(sh: &Shared, gen: &Gen, kept: &mut Kept) {
    gen.shut();
    let end = Instant::now() + KEPT_WAIT;
    loop {
        deliver_kept(sh, gen, kept);
        if kept.is_empty() {
            return;
        }
        let left = end.saturating_duration_since(Instant::now());
        if left.is_zero() {
            // Their requests take the death path with the helper.
            kept.clear();
            return;
        }
        let mut p = libc::pollfd { fd: gen.wake_r.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        // SAFETY: poll of one pollfd.
        if unsafe { libc::poll(&mut p, 1, poll_ms(Some(left.min(Duration::from_millis(50))))) } > 0 {
            let mut b = [0u8; 64];
            // SAFETY: a read into a local buffer from a socket this gen owns.
            unsafe { libc::read(gen.wake_r.as_raw_fd(), b.as_mut_ptr() as *mut libc::c_void, b.len()) };
        }
    }
}

fn read_until_end(sh: &Shared, gen: &Gen, rd: &mut Reader, kept: &mut Kept) -> Leave {
    loop {
        if !kept.is_empty() {
            deliver_kept(sh, gen, kept);
        }
        loop {
            match rd.take_buffered() {
                Ok(Some(m)) => on_msg(sh, gen, m, kept),
                Ok(None) => break,
                Err(e) => return Leave::Protocol(e),
            }
        }
        let timeout = deadlines(sh, gen);
        let mut fds = [
            libc::pollfd { fd: gen.sock.as_raw_fd(), events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: gen.wake_r.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        ];
        // SAFETY: poll of two pollfds.
        let n = unsafe { libc::poll(fds.as_mut_ptr(), 2, poll_ms(timeout)) };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Leave::Error(e);
        }
        if fds[1].revents != 0 {
            let mut b = [0u8; 64];
            // SAFETY: a read into a local buffer from a socket this gen owns.
            unsafe { libc::read(gen.wake_r.as_raw_fd(), b.as_mut_ptr() as *mut libc::c_void, b.len()) };
        }
        if fds[0].revents != 0 {
            match rd.fill(gen.sock.as_fd()) {
                Ok(0) => {
                    loop {
                        match rd.take_buffered() {
                            Ok(Some(m)) => on_msg(sh, gen, m, kept),
                            Ok(None) => break,
                            Err(e) => return Leave::Protocol(e),
                        }
                    }
                    return if rd.pending() == 0 { Leave::Eof } else { Leave::Protocol(io::ErrorKind::UnexpectedEof.into()) };
                }
                Ok(_) => {}
                Err(e) if matches!(e.kind(), io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock) => {}
                Err(e) if e.kind() == io::ErrorKind::InvalidData => return Leave::Protocol(e),
                Err(e) => return Leave::Error(e),
            }
        }
    }
}

/// Act on the deadlines of `gen`'s requests and return how long the
/// reader may sleep.
fn deadlines(sh: &Shared, gen: &Gen) -> Option<Duration> {
    let mut st = sh.lock_st();
    if !st.is_current(gen) || st.phase != Phase::Running {
        return None;
    }
    let now = Instant::now();
    if let Some((_, due)) = st.ping {
        if now >= due {
            // Stuck: the reader then reads the end of the connection.
            st.ping = None;
            st.armed = None;
            drop(st);
            gen.hung.store(true, Ordering::SeqCst);
            gen.signal(libc::SIGKILL);
            return None;
        }
    }
    let timeout = st.cfg.as_ref().map(|c| c.timeout()).unwrap_or(Duration::from_secs(30));
    let mut expired: Vec<u64> = Vec::new();
    let mut next = st.ping.map(|p| p.1);
    for (&j, f) in st.inflight.iter() {
        if f.gen != gen.id {
            continue;
        }
        if f.deadline <= now {
            expired.push(j);
        } else {
            next = Some(next.map_or(f.deadline, |n| n.min(f.deadline)));
        }
    }
    expired.sort_unstable();
    let mut notify = false;
    for j in expired {
        let extensions = st.inflight[&j].extensions;
        if extensions >= MAX_EXTENSIONS {
            st.inflight.remove(&j);
            let ms = timeout.as_millis() * (MAX_EXTENSIONS as u128 + 1);
            let why = format!("the web helper answered pings but not this request within {ms} ms");
            st.complete(sh, j, ERR, error_json("no_reply", &why));
            let cj = sh.pool.reserve_id();
            st.own.insert(cj, (Own::Cancel, gen.id));
            st.queue.push_front(Out::own(cj, Own::Cancel, gen.id, format!("{{\"target\":{j}}}").into_bytes()));
            notify = true;
        } else if st.ping.is_none() {
            let pj = sh.pool.reserve_id();
            let due = now + PONG_WAIT;
            st.own.insert(pj, (Own::Ping, gen.id));
            st.queue.push_front(Out::own(pj, Own::Ping, gen.id, b"{}".to_vec()));
            st.ping = Some((pj, due));
            next = Some(next.map_or(due, |n| n.min(due)));
            notify = true;
        }
    }
    st.armed = next;
    drop(st);
    if notify {
        sh.cv.notify_all();
    }
    next.map(|n| n.saturating_duration_since(Instant::now()))
}

/// Map a frame message's shared memory region: `stride` x `height` bytes
/// of pixels, or, for a reply with `F_PNG`, the PNG's `stride` bytes.
fn map_frame(fd: OwnedFd, m: &Msg) -> Result<shm::ShmMap, String> {
    if m.flags & proto::F_PNG != 0 {
        if m.op != proto::REPLY {
            return Err(format!("a PNG on op {}, which is not a reply", m.op));
        }
        let size_ok = (1..=proto::MAX_SIDE).contains(&m.width) && (1..=proto::MAX_SIDE).contains(&m.height) && m.width as u64 * m.height as u64 <= proto::MAX_AREA;
        if !size_ok || !(8..=proto::MAX_LEN).contains(&m.stride) {
            return Err(format!("a PNG of {}x{} and {} bytes", m.width, m.height, m.stride));
        }
        return shm::map_readonly(fd, m.stride as usize).map_err(|e| e.to_string());
    }
    if m.width == 0 || m.height == 0 || m.stride != m.width.saturating_mul(4) {
        return Err(format!("a frame of {}x{} with stride {}", m.width, m.height, m.stride));
    }
    let need = m.stride as usize * m.height as usize;
    shm::map_readonly(fd, need).map_err(|e| e.to_string())
}

/// One message from the helper: delivered now, or kept back behind a reply
/// that waits (see [`Kept`]).
fn on_msg(sh: &Shared, gen: &Gen, mut m: Msg, kept: &mut Kept) {
    let mapped = m.fd.take().map(|fd| map_frame(fd, &m));
    if !kept.is_empty() {
        kept.push_back((m, mapped));
        return;
    }
    if let Some(back) = deliver(sh, gen, m, mapped) {
        kept.push_back(back);
    }
}

/// Act on one message; a reply that must wait comes back.
fn deliver(sh: &Shared, gen: &Gen, m: Msg, mapped: Option<Result<shm::ShmMap, String>>) -> Option<(Msg, Option<Result<shm::ShmMap, String>>)> {
    match m.op {
        proto::REPLY => return on_reply(sh, gen, m, mapped),
        proto::EV_FRAME | proto::EV_MESSAGE | proto::EV_VIEW_LOST => on_event(sh, gen, m, mapped),
        _ => {}
    }
    None
}

/// Deliver the messages kept back, in order, up to a reply that still
/// waits.
fn deliver_kept(sh: &Shared, gen: &Gen, kept: &mut Kept) {
    while let Some((m, mapped)) = kept.pop_front() {
        if let Some(back) = deliver(sh, gen, m, mapped) {
            kept.push_front(back);
            return;
        }
    }
}

/// A reply. One to a request whose bytes the writer is still sending
/// comes back unhandled (counted once in `kept`): the writer wakes this
/// reader when its send returned.
fn on_reply(sh: &Shared, gen: &Gen, m: Msg, mapped: Option<Result<shm::ShmMap, String>>) -> Option<(Msg, Option<Result<shm::ShmMap, String>>)> {
    let mut st = sh.lock_st();
    if !st.is_current(gen) {
        return None;
    }
    let now = Instant::now();
    st.last_activity = now;
    if let Some((kind, _)) = st.own.remove(&m.job) {
        if kind == Own::Ping && st.ping.map(|p| p.0) == Some(m.job) {
            st.ping = None;
            let timeout = st.cfg.as_ref().map(|c| c.timeout()).unwrap_or(Duration::from_secs(30));
            for f in st.inflight.values_mut() {
                if f.gen == gen.id && f.deadline <= now {
                    f.extensions += 1;
                    f.deadline = now + timeout;
                }
            }
        }
        return None;
    }
    if st.held == Some(m.job) && st.inflight.contains_key(&m.job) {
        if st.paused != Some(m.job) {
            st.kept_total += 1;
            st.paused = Some(m.job);
        }
        return Some((m, mapped));
    }
    let f = st.inflight.remove(&m.job)?;
    let failed = m.flags & proto::F_ERROR != 0;
    let mut status = match (failed, f.cancel_sent) {
        (false, _) => OK,
        (true, true) => CANCELLED,
        (true, false) => ERR,
    };
    let mut dropped = Vec::new();
    // A mapping that is not stored, unmapped after the locks.
    let mut unused = None;
    // Posted with its frame, under the store's lock.
    let mut posted = false;
    let result = match (failed, mapped) {
        (false, Some(Ok(map))) if !is_object(&m.head) => {
            // No reply could name the frame, so it is not stored.
            unused = Some(map);
            status = ERR;
            error_json("engine", "the web helper's reply is not a JSON object")
        }
        (false, Some(Ok(map))) => {
            let frame = Frame { id: 0, view: f.view, width: m.width, height: m.height, stride: m.stride, png: m.flags & proto::F_PNG != 0, map };
            let cache = (f.op == proto::RENDER).then_some(f.key).flatten().map(|key| CacheInfo {
                key,
                reply: m.head.clone(),
                head_len: f.head_len,
                body_len: f.body_len,
            });
            if f.op == proto::VIEW_OPEN {
                st.views.insert(f.view);
            }
            // An open view's latest frame is pinned as it is stored, so no
            // budget can evict it while the view is open.
            let live = matches!(f.op, proto::VIEW_OPEN | proto::VIEW_LOAD | proto::VIEW_RESIZE);
            let pin = (live && st.views.contains(&f.view)).then_some(f.view);
            // The reply names the frame: it is posted, then the frame stored
            // held until the caller has handled the reply, under one lock
            // of the store (a fetch waits for the store), so no eviction
            // comes between.
            let mut store = lock(&sh.store);
            let id = store.next_id();
            match splice_tail(&m.head, &format!("\"frame\":{id},\"cached\":false")) {
                Some(text) => {
                    let place = st.complete(sh, m.job, status, text);
                    posted = true;
                    store.insert(frame, cache, pin, place);
                    dropped = store.take_dropped();
                    Vec::new()
                }
                None => {
                    unused = Some(frame.map);
                    status = ERR;
                    error_json("engine", "the web helper's reply is not a JSON object")
                }
            }
        }
        (false, Some(Err(e))) => {
            status = ERR;
            error_json("engine", &format!("cannot map the frame: {e}"))
        }
        (_, other) => {
            unused = other.and_then(Result::ok);
            if !failed && f.op == proto::VIEW_OPEN {
                st.views.insert(f.view);
            }
            m.head
        }
    };
    if f.op == proto::VIEW_CLOSE {
        st.views.remove(&f.view);
        let mut store = lock(&sh.store);
        store.unpin_view(f.view);
        dropped.extend(store.take_dropped());
    }
    if !posted {
        st.complete(sh, m.job, status, result);
    }
    let idle = st.idle_deadline().is_some();
    drop(st);
    drop(dropped);
    drop(unused);
    drop(f);
    if idle {
        // The writer may wait without a deadline: it learns of the idle
        // helper here.
        sh.cv.notify_all();
    }
    None
}

/// A helper event, passed on as a job-0 record with `"event":"<name>"`
/// added first (and a frame event's frame stored, its id added last). An
/// event that cannot be passed on (a head that is not a JSON object, a
/// frame event without a usable frame) is counted in the state's
/// `dropped_events` and logged; a lost view is lost all the same.
fn on_event(sh: &Shared, gen: &Gen, m: Msg, mut mapped: Option<Result<shm::ShmMap, String>>) {
    let name = match m.op {
        proto::EV_FRAME => "frame",
        proto::EV_MESSAGE => "message",
        _ => "view_lost",
    };
    let bad = if !is_object(&m.head) {
        Some("its head is not a JSON object".to_string())
    } else if m.op == proto::EV_FRAME {
        match &mapped {
            None => Some("it carries no frame".to_string()),
            Some(Err(e)) => Some(format!("its frame cannot be mapped ({e})")),
            Some(Ok(_)) => None,
        }
    } else {
        None
    };
    let mut st = sh.lock_st();
    if !st.is_current(gen) {
        return;
    }
    let mut dropped = Vec::new();
    if m.op == proto::EV_VIEW_LOST {
        st.views.remove(&m.view);
        let mut store = lock(&sh.store);
        store.unpin_view(m.view);
        dropped = store.take_dropped();
    }
    let mut log = None;
    let mut unused = None;
    match bad {
        Some(why) => {
            st.dropped_events += 1;
            if st.dropped_events <= DROP_LOG_LIMIT {
                let mut line = format!("dropped a {name} event of view {} from the web helper (pid {}): {why}", m.view, gen.pid);
                if st.dropped_events == DROP_LOG_LIMIT {
                    line.push_str(&format!(" ({DROP_LOG_LIMIT} dropped; later ones are only counted in the state)"));
                }
                log = st.cfg.as_ref().and_then(|c| c.log.clone()).map(|l| (l, line));
            }
            if m.op == proto::EV_VIEW_LOST {
                // Its consumer must still learn that the view is gone.
                sh.view_lost(m.view, "the web helper lost the view");
            }
        }
        None => {
            let event = format!("\"event\":\"{name}\"");
            let text = match mapped.take() {
                Some(Ok(map)) if m.op == proto::EV_FRAME => {
                    let frame = Frame { id: 0, view: m.view, width: m.width, height: m.height, stride: m.stride, png: false, map };
                    // The view's latest frame, pinned as it is stored.
                    // Not held: a newer frame of the view (its event follows)
                    // replaces it.
                    let pin = st.views.contains(&m.view).then_some(m.view);
                    let mut store = lock(&sh.store);
                    let id = store.insert(frame, None, pin, None);
                    dropped.extend(store.take_dropped());
                    drop(store);
                    splice_tail(&m.head, &format!("\"frame\":{id}")).and_then(|h| splice_head(&h, &event))
                }
                other => {
                    unused = other.and_then(Result::ok);
                    splice_head(&m.head, &event)
                }
            };
            if let Some(text) = text {
                let _ = sh.pool.post(Done { job: 0, kind: KIND_WEB_EVENT, status: OK, result: Some(text) });
            }
        }
    }
    let idle = m.op == proto::EV_VIEW_LOST && st.idle_deadline().is_some();
    drop(st);
    drop(dropped);
    drop(unused);
    if let Some((path, line)) = log {
        log_line(&path, &line);
    }
    if idle {
        sh.cv.notify_all();
    }
}

/// Append one line to the log at `path`, in the helper's own line format
/// and with one write (so lines never mix): what the library itself has to
/// say about the helper. A log that cannot be written loses the line.
fn log_line(path: &CStr, text: &str) {
    use std::io::Write;
    let Ok(fd) = spawn::open_log(path) else { return };
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let line = format!("[jupynvim-library {} {}.{:03} warn] {text}\n", std::process::id(), now.as_secs(), now.subsec_millis());
    let _ = std::fs::File::from(fd).write_all(line.as_bytes());
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::abi::{WEB_CACHE, WEB_RENDER, WEB_VIEW_EVAL};

    /// The hello carries the first request's scale (the first Chrome's
    /// real scale, decision 40): as the head has it, or nothing.
    #[test]
    fn the_hello_carries_the_first_requests_scale() {
        let hello = br#"{"want":"1","engine":"auto"}"#;
        let with = |h: &[u8]| String::from_utf8(hello_with_scale(hello, Some(h))).expect("utf-8");
        assert_eq!(with(br#"{"width":800,"scale":2}"#), r#"{"scale":2,"want":"1","engine":"auto"}"#);
        assert_eq!(with(br#"{"scale":1.5,"width":800}"#), r#"{"scale":1.5,"want":"1","engine":"auto"}"#);
        let same = |h: &[u8]| hello_with_scale(hello, Some(h));
        assert_eq!(same(br#"{"width":800}"#), hello, "no scale");
        assert_eq!(same(br#"{"scale":"2"}"#), hello, "a string");
        assert_eq!(same(br#"{"opts":{"scale":2}}"#), hello, "not at the top level");
        assert_eq!(same(b"not json"), hello);
        assert_eq!(hello_with_scale(hello, None), hello, "no request");
        // A hello that is not an object goes as it is (the helper answers it).
        assert_eq!(hello_with_scale(b"[1]", Some(br#"{"scale":2}"#)), b"[1]");
    }

    #[test]
    fn config_parse() {
        let c = Config::parse(b"helper=/a/b\nhello={\"want\":\"1\"}\n").unwrap();
        assert_eq!(c.helper.to_bytes(), b"/a/b");
        assert!(c.log.is_none());
        assert_eq!(c.cache_bytes, 100_663_296);
        assert_eq!(c.idle_exit_ms, 600_000);
        assert_eq!(c.request_timeout_ms, 30_000);
        assert_eq!(c.crash_limit, 3);
        assert_eq!(c.crash_window_ms, 60_000);
        assert_eq!(c.hello, b"{\"want\":\"1\"}");

        let all = b"helper=/x/jupynvim-web\r\nlog=/x/w.log\n\ncache_bytes=5\nidle_exit_ms=0\nrequest_timeout_ms=7\ncrash_limit=2\ncrash_window_ms=9\nhello={\"a\":\"=b\"}";
        let c = Config::parse(all).unwrap();
        assert_eq!(c.helper.to_bytes(), b"/x/jupynvim-web", "a CR before the newline is dropped");
        assert_eq!(c.log.as_ref().unwrap().to_bytes(), b"/x/w.log");
        assert_eq!(c.cache_bytes, 5);
        assert_eq!(c.idle_exit_ms, 0);
        assert_eq!(c.request_timeout_ms, 7);
        assert_eq!(c.crash_limit, 2);
        assert_eq!(c.crash_window_ms, 9);
        assert_eq!(c.hello, b"{\"a\":\"=b\"}", "the value is everything after the first =");
        assert!(Config::parse(b"helper=/x\nlog=\nhello={}").unwrap().log.is_none(), "an empty log is none");

        let bad: &[(&[u8], &str)] = &[
            (b"", "helper"),
            (b"hello={}\n", "helper"),
            (b"helper=/x\n", "hello"),
            (b"helper=/x\nhello=\n", "hello"),
            (b"helper=x/y\nhello={}\n", "absolute"),
            (b"helper=\nhello={}\n", "absolute"),
            (b"helper=/x\nhello={}\ncolor=red\n", "color"),
            (b"helper=/x\0y\nhello={}\n", "NUL"),
            (b"helper=/x\nhello={}\nlo\0g=/a\n", "NUL"),
            (b"helper=/x\nhello={}\ncache_bytes=-1\n", "cache_bytes"),
            (b"helper=/x\nhello={}\ncache_bytes=\n", "cache_bytes"),
            (b"helper=/x\nhello={}\nidle_exit_ms=1e3\n", "idle_exit_ms"),
            (b"helper=/x\nhello={}\nno equals sign\n", "="),
            (b"helper=/x\nhelper=/y\nhello={}\n", "twice"),
            (b"helper=/x\nhello={}\ncrash_limit=0\n", "crash_limit"),
            (b"helper=/x\nhello={}\ncrash_window_ms=0\n", "crash_window_ms"),
            (b"helper=/x\nhello={}\nrequest_timeout_ms=0\n", "request_timeout_ms"),
            (b"helper=/x\nhello={}\nrequest_timeout_ms=99999999999999999999999\n", "request_timeout_ms"),
        ];
        for (text, why) in bad {
            let e = Config::parse(text).expect_err(&String::from_utf8_lossy(text));
            assert!(e.contains(why), "{:?}: {e}", String::from_utf8_lossy(text));
        }
    }

    #[test]
    fn splice_tail_and_head() {
        assert_eq!(splice_tail(b"{}", "\"frame\":3").unwrap(), b"{\"frame\":3}");
        assert_eq!(splice_tail(b"{ }", "\"frame\":3").unwrap(), b"{\"frame\":3}");
        assert_eq!(splice_tail(b"{\"a\":1}", "\"frame\":3,\"cached\":false").unwrap(), b"{\"a\":1,\"frame\":3,\"cached\":false}");
        assert_eq!(splice_head(b"{}", "\"event\":\"frame\"").unwrap(), b"{\"event\":\"frame\"}");
        assert_eq!(splice_head(b"{\"view\":5}", "\"event\":\"frame\"").unwrap(), b"{\"event\":\"frame\",\"view\":5}");
        for bad in [&b""[..], b"{", b"}", b"[1]", b"null", b"\"{}\"", b" {}", b"{} "] {
            assert!(splice_tail(bad, "\"x\":1").is_none(), "{:?}", String::from_utf8_lossy(bad));
            assert!(splice_head(bad, "\"x\":1").is_none(), "{:?}", String::from_utf8_lossy(bad));
        }
    }

    #[test]
    fn cache_key_differs_by_each_input_byte() {
        let head = b"{\"width\":80,\"scale\":2}".to_vec();
        let body = b"<p>hello</p><!--jnv-fake {}-->".to_vec();
        let base = cache_key(2, 4, &head, &body);
        assert_eq!(base, cache_key(2, 4, &head, &body), "deterministic");
        assert_ne!(base[0], base[1], "two different halves");
        assert_ne!(base, cache_key(3, 4, &head, &body), "op");
        assert_ne!(base, cache_key(2, 0, &head, &body), "flags");
        for i in 0..head.len() {
            for bit in [0u8, 3, 7] {
                let mut h = head.clone();
                h[i] ^= 1 << bit;
                assert_ne!(base, cache_key(2, 4, &h, &body), "head byte {i} bit {bit}");
            }
        }
        for i in 0..body.len() {
            let mut b = body.clone();
            b[i] ^= 1;
            assert_ne!(base, cache_key(2, 4, &head, &b), "body byte {i}");
        }
        // Where head ends and body starts is part of the key.
        let mut h2 = head.clone();
        let last = h2.pop().unwrap();
        let mut b2 = vec![last];
        b2.extend_from_slice(&body);
        assert_ne!(base, cache_key(2, 4, &h2, &b2), "framing");
        assert_ne!(cache_key(2, 4, b"", b"ab"), cache_key(2, 4, b"a", b"b"));
        assert_ne!(base, cache_key(2, 4, &head, &body[..body.len() - 1]), "length");
    }

    #[test]
    fn json_string_escapes() {
        assert_eq!(json_string("plain"), "\"plain\"");
        assert_eq!(json_string("a\"b\\c"), "\"a\\\"b\\\\c\"");
        assert_eq!(json_string("l1\nl2\tt\r\u{1}"), "\"l1\\nl2\\tt\\r\\u0001\"");
        assert_eq!(json_string("caf\u{e9} /x"), "\"caf\u{e9} /x\"");
    }

    #[test]
    fn top_level_string_finds_only_top_level_keys() {
        let hello = br#"{"ok":true,"engine":"fake","engine_version":"1 \"q\"","nested":{"engine":"no"},"pid":5}"#;
        assert_eq!(top_level_string(hello, "engine").as_deref(), Some("fake"));
        assert_eq!(top_level_string(hello, "engine_version").as_deref(), Some("1 \"q\""));
        assert_eq!(top_level_string(hello, "pid"), None, "not a string");
        assert_eq!(top_level_string(br#"{"a":{"engine":"x"}}"#, "engine"), None);
        assert_eq!(top_level_string(br#"{"a":["engine","x"],"engine":"y"}"#, "engine").as_deref(), Some("y"));
        assert_eq!(top_level_string(b"[1]", "engine"), None);
        assert_eq!(top_level_string(b"{\"engine\":", "engine"), None);
    }

    /// A client with a stand-in for a running helper: a socket pair and no
    /// process at all, marked reaped so nothing is ever signalled. (No unit
    /// test of the web module starts a process: the client's tests that do
    /// live in the web package's tests. A process spawned while a test closes
    /// a socket keeps that socket open for a moment, so the closed-peer test
    /// of `proto` runs in a binary of its own, `tests/web_epipe.rs`;
    /// `source_rules` checks both.)
    struct StandIn {
        pool: crate::runtime::pool::Pool,
        _wake: OwnedFd,
        _peer: OwnedFd,
        w: WebClient,
        gen: Arc<Gen>,
    }

    impl Drop for StandIn {
        fn drop(&mut self) {
            self.w.shutdown();
        }
    }

    fn running_stand_in(log: &std::path::Path) -> StandIn {
        let (pool, wake) = crate::runtime::pool::Pool::new(1).unwrap();
        let w = WebClient::new(pool.handle());
        let text = format!("helper=/nonexistent/jupynvim-web\nlog={}\nhello={{}}", log.display());
        w.configure(Config::parse(text.as_bytes()).unwrap());
        let (sock, peer) = proto::socketpair_cloexec().unwrap();
        let gen = Arc::new(Gen::new(1, spawn::Child { pid: 0, sock }).unwrap());
        *lock(&gen.reaped) = true;
        {
            let mut st = w.sh.lock_st();
            st.child = Some(gen.clone());
            st.phase = Phase::Running;
        }
        StandIn { pool, _wake: wake, _peer: peer, w, gen }
    }

    fn test_log(tag: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!("jnv-client-test-{}-{tag}.log", std::process::id()));
        let _ = std::fs::remove_file(&p);
        p
    }

    fn pixels(fill: u8) -> shm::ShmMap {
        let mut m = shm::create(2 * 2 * 4).unwrap();
        m.as_mut_slice().fill(fill);
        m.freeze().unwrap().1
    }

    /// A reply with `F_PNG` maps the PNG's `stride` bytes; a PNG of no
    /// size, a length below a PNG's signature or above the protocol's
    /// limit, a frame beyond the side or area limits, and `F_PNG` on any
    /// message but a reply are refused, as is a pixel frame whose stride
    /// is not width x 4.
    #[test]
    fn map_frame_maps_a_png_reply_by_its_length_and_refuses_bad_ones() {
        let region = |len: usize| {
            let mut m = shm::create(len).unwrap();
            m.as_mut_slice().iter_mut().enumerate().for_each(|(i, b)| *b = i as u8);
            m.freeze().unwrap().0
        };
        let png = |op: u16, w: u32, h: u32, stride: u32| Msg { op, flags: proto::F_PNG, job: 3, width: w, height: h, stride, ..Msg::default() };
        let map = map_frame(region(1000), &png(proto::REPLY, 400, 200, 1000)).expect("a PNG reply maps");
        assert_eq!(map.len(), 1000, "exactly its length, not height x stride");
        assert_eq!(&map.as_slice()[..4], &[0, 1, 2, 3]);
        let small = map_frame(region(8), &png(proto::REPLY, 1, 1, 8)).expect("the smallest length");
        assert_eq!(small.len(), 8);
        for (m, why) in [
            (png(proto::REPLY, 400, 200, 0), "a length of 0"),
            (png(proto::REPLY, 400, 200, 7), "a length below 8"),
            (png(proto::REPLY, 400, 200, proto::MAX_LEN + 1), "a length above the limit"),
            (png(proto::REPLY, 0, 200, 64), "no width"),
            (png(proto::REPLY, 400, 0, 64), "no height"),
            (png(proto::REPLY, proto::MAX_SIDE + 1, 1, 64), "a side above the limit"),
            (png(proto::REPLY, 5000, 4000, 64), "an area above the limit"),
            (png(proto::EV_FRAME, 400, 200, 64), "a frame event"),
            (png(proto::EV_MESSAGE, 400, 200, 64), "a message event"),
        ] {
            let e = map_frame(region(64), &m).expect_err(why);
            assert!(e.contains("PNG"), "{why}: {e}");
        }
        let pixels = Msg { op: proto::REPLY, job: 3, width: 4, height: 2, stride: 15, ..Msg::default() };
        assert!(map_frame(region(64), &pixels).is_err(), "a pixel frame still needs width x 4");
    }

    #[test]
    fn an_event_that_cannot_be_used_is_counted_and_logged() {
        let log = test_log("events");
        let t = running_stand_in(&log);
        let (sh, gen) = (&*t.w.sh, &*t.gen);
        sh.lock_st().views.extend([5, 6]);
        let ev = |head: &[u8]| Msg { op: proto::EV_FRAME, view: 5, width: 2, height: 2, stride: 8, head: head.to_vec(), ..Msg::default() };
        // A head that is not an object, a frame that could not be mapped,
        // a frame event with no frame, a message whose head is not an object.
        on_event(sh, gen, ev(b"[1]"), Some(Ok(pixels(1))));
        on_event(sh, gen, ev(b"{\"seq\":1}"), Some(Err("a frame of 0x0 with stride 0".into())));
        on_event(sh, gen, ev(b"{\"seq\":2}"), None);
        on_event(sh, gen, Msg { op: proto::EV_MESSAGE, view: 5, head: b"null".to_vec(), ..Msg::default() }, None);
        assert!(t.pool.poll(16).is_empty(), "no event for any of them");
        let state = String::from_utf8(t.w.state_json()).unwrap();
        assert!(state.contains("\"dropped_events\":4"), "{state}");
        assert!(state.contains("\"frames\":0"), "no frame stored for them: {state}");
        assert!(state.contains("\"views\":2"), "{state}");
        let logged = std::fs::read_to_string(&log).unwrap();
        let lines: Vec<&str> = logged.lines().collect();
        assert_eq!(lines.len(), 4, "one line each: {logged}");
        assert!(lines.iter().all(|l| l.starts_with("[jupynvim-library ") && l.contains("dropped") && l.contains("view 5")), "{logged}");
        assert!(lines[1].contains("a frame of 0x0"), "the reason: {logged}");
        // A good one is delivered, with its frame.
        on_event(sh, gen, ev(b"{\"seq\":3}"), Some(Ok(pixels(2))));
        let done = t.pool.poll(16);
        assert_eq!(done.len(), 1, "{done:?}");
        let text = String::from_utf8(done[0].result.clone().unwrap()).unwrap();
        assert!(text.starts_with("{\"event\":\"frame\",\"seq\":3,\"frame\":"), "{text}");
        // A view the helper lost with a head that is not an object is lost
        // all the same, and its consumer hears of it.
        on_event(sh, gen, Msg { op: proto::EV_VIEW_LOST, view: 6, head: b"oops".to_vec(), ..Msg::default() }, None);
        let done = t.pool.poll(16);
        assert_eq!(done.len(), 1, "{done:?}");
        let text = String::from_utf8(done[0].result.clone().unwrap()).unwrap();
        assert_eq!(text, "{\"event\":\"view_lost\",\"view\":6,\"reason\":\"the web helper lost the view\"}");
        let state = String::from_utf8(t.w.state_json()).unwrap();
        assert!(state.contains("\"dropped_events\":5") && state.contains("\"views\":1"), "{state}");
        assert_eq!(std::fs::read_to_string(&log).unwrap().lines().count(), 5);
        // A helper that keeps sending them cannot fill the log.
        for _ in 0..DROP_LOG_LIMIT {
            on_event(sh, gen, Msg { op: proto::EV_MESSAGE, view: 5, head: b"x".to_vec(), ..Msg::default() }, None);
        }
        let state = String::from_utf8(t.w.state_json()).unwrap();
        assert!(state.contains(&format!("\"dropped_events\":{}", DROP_LOG_LIMIT + 5)), "{state}");
        let logged = std::fs::read_to_string(&log).unwrap();
        assert_eq!(logged.lines().count() as u64, DROP_LOG_LIMIT, "{logged}");
        assert!(logged.lines().last().unwrap().contains("later ones are only counted"), "{logged}");
        assert!(t.pool.poll(256).is_empty());
        drop(t);
        let _ = std::fs::remove_file(&log);
    }

    #[test]
    fn the_state_leaves_failing_when_the_window_has_passed() {
        let log = test_log("failing");
        let t = running_stand_in(&log);
        {
            let mut st = t.w.sh.lock_st();
            st.child = None;
            st.phase = Phase::Failing;
            st.reason = Some("crashed 3 times".into());
            st.failing_until = Some(Instant::now() + Duration::from_millis(100));
        }
        let state = String::from_utf8(t.w.state_json()).unwrap();
        assert!(state.contains("\"state\":\"failing\",\"reason\":\"crashed 3 times\""), "{state}");
        thread::sleep(Duration::from_millis(150));
        let state = String::from_utf8(t.w.state_json()).unwrap();
        assert!(state.contains("\"state\":\"stopped\",\"reason\":null"), "the window passed: {state}");
        drop(t);
        let _ = std::fs::remove_file(&log);
    }

    /// A cache hit still queued when restarts pause (the crash-loop guard)
    /// or the helper becomes unavailable is answered from the cache like a
    /// later one; only what needs the helper fails `failing`.
    #[test]
    fn a_queued_cache_hit_is_answered_whatever_the_helper_became() {
        for case in ["crash loop", "unavailable"] {
            let log = test_log("transition");
            let t = running_stand_in(&log);
            let sh = &t.w.sh;
            let text = format!("helper=/nonexistent/jupynvim-web\nlog={}\ncrash_limit=1\nhello={{}}", log.display());
            t.w.configure(Config::parse(text.as_bytes()).unwrap());
            let (head, body) = (b"{\"width\":8}".to_vec(), b"<p>cached</p>".to_vec());
            let key = cache_key(proto::RENDER, proto::F_CACHE, &head, &body);
            let frame = Frame { id: 0, view: 0, width: 2, height: 2, stride: 8, png: false, map: pixels(7) };
            let info = CacheInfo { key, reply: b"{\"ok\":true}".to_vec(), head_len: head.len(), body_len: body.len() };
            let fid = lock(&sh.store).insert(frame, Some(info), None, None);
            let out = |job: u64, flags: u16, head: &[u8], body: &[u8]| Out {
                job,
                op: proto::RENDER,
                view: 0,
                flags,
                head: Bytes::Owned(head.to_vec()),
                body: Bytes::Owned(body.to_vec()),
                key: None,
                retried: false,
                own: None,
            };
            {
                let mut st = sh.lock_st();
                st.queue.push_back(out(101, proto::F_CACHE, &head, &body));
                st.queue.push_back(out(102, 0, b"{}", b"<p>new</p>"));
            }
            match case {
                "crash loop" => death(sh, &t.gen, "the stand-in ended".into()),
                _ => unavailable(sh, Some(&t.gen), "the stand-in refused the hello".into(), None),
            }
            let early: Vec<u64> = t.pool.poll(64).iter().map(|d| d.job).filter(|&j| j != 0).collect();
            assert!(early.is_empty(), "{case}: the transition itself completed queued requests {early:?}");
            assert_eq!(sh.lock_st().queue.len(), 2, "{case}: both still queued for the writer");
            // The writer's turn: each through process(), in order.
            loop {
                let o = {
                    let mut st = sh.lock_st();
                    let Some(o) = st.queue.pop_front() else { break };
                    st.current = Some(Current { job: o.job, abort: None });
                    o
                };
                process(sh, o);
            }
            let done = t.pool.poll(64);
            let hit = done.iter().find(|d| d.job == 101).expect("the hit completed");
            assert_eq!(hit.status, OK, "{case}");
            let text = String::from_utf8(hit.result.clone().unwrap()).unwrap();
            assert_eq!(text, format!("{{\"ok\":true,\"frame\":{fid},\"cached\":true}}"), "{case}");
            let miss = done.iter().find(|d| d.job == 102).expect("the miss completed");
            assert_eq!(miss.status, ERR, "{case}");
            let text = String::from_utf8(miss.result.clone().unwrap()).unwrap();
            assert!(text.contains("\"code\":\"failing\""), "{case}: {text}");
            drop(t);
            let _ = std::fs::remove_file(&log);
        }
    }

    /// An in-flight request of the stand-in's helper.
    fn inflight(gen: u64, op: u16, view: u64) -> Inflight {
        Inflight {
            gen,
            op,
            view,
            flags: 0,
            key: None,
            head_len: 0,
            body_len: 0,
            deadline: Instant::now() + Duration::from_secs(30),
            extensions: 0,
            retried: false,
            cancel_sent: false,
            keep: None,
        }
    }

    fn texts(done: &[Done]) -> Vec<(u64, String)> {
        done.iter().map(|d| (d.job, String::from_utf8_lossy(d.result.as_deref().unwrap_or(b"")).into_owned())).collect()
    }

    /// A completion that comes while the writer reads its request's bytes
    /// (`held`) waits for the read to end and is posted after it, once; a
    /// request found gone without one is counted in `late_reads`.
    #[test]
    fn a_completion_during_a_read_of_its_bytes_is_posted_after_the_read() {
        let log = test_log("held");
        let t = running_stand_in(&log);
        let (sh, gen) = (&*t.w.sh, &t.gen);
        {
            let mut st = sh.lock_st();
            st.inflight.insert(9, inflight(gen.id, proto::RENDER, 0));
            st.held = Some(9);
        }
        assert!(String::from_utf8(t.w.state_json()).unwrap().contains("\"held\":9"));
        t.w.stop();
        assert!(t.pool.poll(16).iter().all(|d| d.job != 9), "nothing posted while it is read");
        assert!(String::from_utf8(t.w.state_json()).unwrap().contains("\"late_reads\":0,\"deferred\":1"));
        after_send(sh, gen, 9, proto::RENDER, (Bytes::default(), Bytes::default()), Err(io::ErrorKind::BrokenPipe.into()));
        let done: Vec<Done> = t.pool.poll(16).into_iter().filter(|d| d.job == 9).collect();
        assert_eq!(done.len(), 1, "posted once, after the read: {:?}", texts(&done));
        assert!(String::from_utf8(t.w.state_json()).unwrap().contains("\"held\":null"));
        assert_eq!(done[0].status, ERR);
        assert!(texts(&done)[0].1.contains("\"code\":\"stopped\""), "{:?}", texts(&done));
        // The death path completes a held request that is not a render the
        // same way (a render whose bytes are out waits in `orphans`).
        {
            let mut st = sh.lock_st();
            st.child = Some(gen.clone());
            st.phase = Phase::Running;
            st.inflight.insert(11, inflight(gen.id, proto::VIEW_LOAD, 3));
            st.inflight.insert(12, inflight(gen.id, proto::RENDER, 0));
            st.held = Some(11);
        }
        death(sh, gen, "the stand-in ended".into());
        let early: Vec<Done> = t.pool.poll(16).into_iter().filter(|d| d.job == 11 || d.job == 12).collect();
        assert!(early.is_empty(), "nothing posted for them yet: {:?}", texts(&early));
        assert!(sh.lock_st().orphans.contains_key(&12), "the render waits for its bytes");
        after_send(sh, gen, 11, proto::VIEW_LOAD, (Bytes::default(), Bytes::default()), Err(io::ErrorKind::BrokenPipe.into()));
        let done: Vec<Done> = t.pool.poll(16).into_iter().filter(|d| d.job == 11).collect();
        assert_eq!(done.len(), 1, "posted once, after the read: {:?}", texts(&done));
        assert!(texts(&done)[0].1.contains("\"code\":\"crashed\""), "{:?}", texts(&done));
        assert!(String::from_utf8(t.w.state_json()).unwrap().contains("\"late_reads\":0,\"deferred\":2"));
        // A request completed past the rule is counted, never hidden.
        {
            let mut st = sh.lock_st();
            st.held = Some(10);
            assert!(st.release(10, Place::Sent).is_none());
            assert_eq!(st.late_reads, 1);
            assert!(st.held.is_none());
        }
        drop(t);
        let _ = std::fs::remove_file(&log);
    }

    /// The helper's reply to a request whose send has not returned waits in
    /// the reader with every message after it, then all are delivered in
    /// the helper's order once the writer's send returned: an open view's
    /// reply before its first frame event, the frame it names fetchable.
    #[test]
    fn a_reply_to_a_request_still_being_sent_waits_and_keeps_the_order() {
        let log = test_log("kept");
        let t = running_stand_in(&log);
        let (sh, gen) = (&*t.w.sh, &*t.gen);
        {
            let mut st = sh.lock_st();
            st.inflight.insert(7, inflight(gen.id, proto::VIEW_OPEN, 5));
            st.held = Some(7);
        }
        let shm_fd = |fill: u8| {
            let mut m = shm::create(2 * 2 * 4).unwrap();
            m.as_mut_slice().fill(fill);
            m.freeze().unwrap().0
        };
        let reply = Msg { op: proto::REPLY, job: 7, view: 5, width: 2, height: 2, stride: 8, head: b"{\"ok\":true}".to_vec(), fd: Some(shm_fd(1)), ..Msg::default() };
        let event = Msg { op: proto::EV_FRAME, view: 5, width: 2, height: 2, stride: 8, head: b"{\"seq\":2}".to_vec(), fd: Some(shm_fd(2)), ..Msg::default() };
        let mut kept = Kept::new();
        on_msg(sh, gen, reply, &mut kept);
        on_msg(sh, gen, event, &mut kept);
        assert_eq!(kept.len(), 2, "the reply waits, and the event behind it");
        deliver_kept(sh, gen, &mut kept);
        assert_eq!(kept.len(), 2, "still sending");
        assert!(t.pool.poll(16).is_empty(), "nothing delivered meanwhile");
        assert_eq!(sh.lock_st().paused, Some(7));
        after_send(sh, gen, 7, proto::VIEW_OPEN, (Bytes::default(), Bytes::default()), Ok(()));
        assert_eq!(sh.lock_st().paused, None, "the writer let it go");
        deliver_kept(sh, gen, &mut kept);
        assert!(kept.is_empty());
        let done = t.pool.poll(16);
        let got = texts(&done);
        assert_eq!(got.len(), 2, "{got:?}");
        assert_eq!(got[0].0, 7, "the reply first: {got:?}");
        assert!(got[0].1.starts_with("{\"ok\":true,\"frame\":"), "{got:?}");
        assert!(got[1].0 == 0 && got[1].1.starts_with("{\"event\":\"frame\",\"seq\":2,\"frame\":"), "then the event: {got:?}");
        let fid: u64 = got[0].1.split("\"frame\":").nth(1).unwrap().split(',').next().unwrap().parse().unwrap();
        assert!(t.w.frame(fid).is_some(), "the reply's frame is there");
        let state = String::from_utf8(t.w.state_json()).unwrap();
        assert!(state.contains("\"views\":1") && state.contains("\"late_reads\":0,\"deferred\":0,\"kept\":1"), "{state}");
        drop(t);
        let _ = std::fs::remove_file(&log);
    }

    #[test]
    fn send_checks_and_shutdown() {
        let (pool, _wake) = crate::runtime::pool::Pool::new(1).unwrap();
        let w = WebClient::new(pool.handle());
        // Not configured: refused, nothing started.
        assert_eq!(w.send(WEB_RENDER, 0, 0, b"{}".to_vec(), Vec::new()), Err(EINVAL));
        let state = String::from_utf8(w.state_json()).unwrap();
        assert!(state.contains("\"state\":\"unconfigured\""), "{state}");
        w.configure(Config::parse(b"helper=/nonexistent/jupynvim-web\nhello={}").unwrap());
        assert!(String::from_utf8(w.state_json()).unwrap().contains("\"state\":\"stopped\""));
        assert_eq!(w.send(1, 0, 0, Vec::new(), Vec::new()), Err(EINVAL), "hello is the library's");
        assert_eq!(w.send(WEB_VIEW_EVAL, 0, 0, Vec::new(), Vec::new()), Err(EINVAL), "view 0");
        assert_eq!(w.send(WEB_VIEW_EVAL, 1, WEB_CACHE, Vec::new(), Vec::new()), Err(EINVAL), "cache on a view op");
        assert_eq!(w.cancel(12345), ENOJOB);
        assert!(w.frame(1).is_none());
        w.shutdown();
        assert_eq!(w.send(WEB_RENDER, 0, 0, b"{}".to_vec(), Vec::new()), Err(ESHUTDOWN));
        assert!(String::from_utf8(w.state_json()).unwrap().contains("\"state\":\"closed\""));
        assert_eq!(w.cancel(1), ENOJOB);
    }
}
