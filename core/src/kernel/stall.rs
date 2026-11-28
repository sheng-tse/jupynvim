// A kernel that stops reading its shell socket, and what the backend does about it.
//
// ipykernel 7 (measured with 7.1.0, 7.2.0 and 7.3.0 on macOS, pyzmq 27,
// libzmq 4.3.5; ipykernel 6.30 and 6.31 never did it) sometimes does not
// read a shell request that reached it while it was still answering the
// one before. The request stays in the socket, with every request that
// follows on the same connection, until a message arrives from another
// connection; then the kernel reads all of them, in order. Nothing is lost,
// but until that message comes the cell has no busy and no idle, and a
// notebook shows it running with a live timer. Two requests a few
// milliseconds apart are enough (a widget update and the cell run right
// after it); a kernel that gets one request at a time never does it.
//
// The backend watches what it sent on the shell channel. A request that has
// shown no sign of life for `after` (the kernel published nothing about it,
// and nothing else, and its last state is idle: a kernel running a long
// cell is busy, and legitimately slow to get to the next request) gets the
// kernel nudged: a kernel_info_request over a connection of its own, which
// is what makes the kernel read what it holds. The kernel's busy and idle
// for the nudge are dropped by the iopub loop (`alive` says so). A kernel
// that does not wake is nudged at most `NUDGES_PER_REQUEST` times for the
// same request, further apart each time, and then left alone.

use anyhow::{anyhow, Result};
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{watch, Notify};
use zeromq::{DealerSocket, Socket, SocketRecv, SocketSend};

use super::protocol::{self, Message};

/// How long a request may show no sign of life from an idle kernel before the
/// kernel is nudged.
pub(crate) const STALL_AFTER: Duration = Duration::from_secs(2);
/// Nudges for the same request: after the n-th the next one waits n times
/// as long (2, 4 and 8 times `after`), and after this many the request is
/// given up on.
const NUDGES_PER_REQUEST: u32 = 4;
/// A nudge connects and then waits for its answer, each for at most this long.
const NUDGE_STEP: Duration = Duration::from_secs(2);
/// Requests and nudge ids kept; the oldest go first.
const KEPT: usize = 64;

/// A test knob: `JUPYNVIM_TEST_STALL_AFTER_MS` replaces `STALL_AFTER` for the
/// kernels a backend starts (read once per kernel start). A test sets it in
/// the environment of the backend it starts, to wait less for a nudge. Never
/// set it outside a test.
fn after_from_env() -> Duration {
    std::env::var("JUPYNVIM_TEST_STALL_AFTER_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|ms| *ms > 0)
        .map_or(STALL_AFTER, Duration::from_millis)
}

struct State {
    /// requests sent on the shell channel that the kernel has shown no sign
    /// of reading, oldest first, each with the time it was sent
    pending: VecDeque<(String, Instant)>,
    /// the kernel's last execution_state on iopub was busy
    busy: bool,
    /// when the kernel last published anything
    last_life: Instant,
    /// nudges made for the oldest pending request
    nudges: u32,
    /// not before this time is the oldest request nudged for again
    next_nudge: Instant,
    /// ids of our nudges: what the kernel publishes about them is dropped
    quiet: VecDeque<String>,
}

/// What the watchdog does next.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Step {
    /// no request is waiting: sleep until one is sent
    Nothing,
    /// look again after this long (or when something is sent)
    Wait(Duration),
    /// nudge the kernel now
    Nudge,
}

pub(crate) struct ShellWatch {
    after: Duration,
    state: parking_lot::Mutex<State>,
    wake: Notify,
}

impl ShellWatch {
    pub(crate) fn new() -> Self {
        Self::with_after(after_from_env())
    }

    pub(crate) fn with_after(after: Duration) -> Self {
        let now = Instant::now();
        ShellWatch {
            after,
            state: parking_lot::Mutex::new(State {
                pending: VecDeque::new(),
                busy: false,
                last_life: now,
                nudges: 0,
                next_nudge: now,
                quiet: VecDeque::new(),
            }),
            wake: Notify::new(),
        }
    }

    /// A request went out on the shell channel.
    pub(crate) fn sent(&self, msg_id: &str) {
        self.sent_at(Instant::now(), msg_id);
    }

    fn sent_at(&self, now: Instant, msg_id: &str) {
        let mut s = self.state.lock();
        if s.pending.is_empty() {
            s.nudges = 0;
            s.next_nudge = now;
        }
        s.pending.push_back((msg_id.to_string(), now));
        if s.pending.len() > KEPT {
            s.pending.pop_front();
        }
        drop(s);
        self.wake.notify_one();
    }

    /// The kernel published a message on iopub: `parent` is the msg_id of the
    /// request it answers, `state` the execution_state of a status. It is a
    /// sign of life; the request it names, and every request sent before
    /// it (the kernel reads them in order), was read. Returns true when the
    /// message is about one of our nudges, which the caller drops.
    pub(crate) fn alive(&self, parent: Option<&str>, state: Option<&str>) -> bool {
        self.alive_at(Instant::now(), parent, state)
    }

    fn alive_at(&self, now: Instant, parent: Option<&str>, state: Option<&str>) -> bool {
        let mut s = self.state.lock();
        s.last_life = now;
        match state {
            Some("busy") => s.busy = true,
            Some("idle") => s.busy = false,
            _ => {}
        }
        let Some(parent) = parent else { return false };
        if let Some(i) = s.pending.iter().position(|(id, _)| id == parent) {
            s.pending.drain(..=i);
            s.nudges = 0;
            s.next_nudge = now;
        }
        let quiet = s.quiet.iter().any(|q| q == parent);
        if quiet && state == Some("idle") {
            s.quiet.retain(|q| q != parent);
        }
        quiet
    }

    /// A nudge is about to go out under `msg_id`.
    fn quiet(&self, msg_id: &str) {
        let mut s = self.state.lock();
        s.quiet.push_back(msg_id.to_string());
        if s.quiet.len() > KEPT {
            s.quiet.pop_front();
        }
    }

    pub(crate) fn poll(&self) -> Step {
        self.poll_at(Instant::now())
    }

    fn poll_at(&self, now: Instant) -> Step {
        let s = self.state.lock();
        let Some((_, sent)) = s.pending.front() else { return Step::Nothing };
        if s.busy {
            return Step::Wait(self.after);
        }
        let ready = (*sent + self.after).max(s.last_life + self.after).max(s.next_nudge);
        if now >= ready {
            Step::Nudge
        } else {
            Step::Wait(ready - now)
        }
    }

    /// The oldest request that waits.
    fn oldest(&self) -> Option<String> {
        self.state.lock().pending.front().map(|(id, _)| id.clone())
    }

    /// A nudge was made for `oldest`. The next one for the same request waits
    /// longer; after `NUDGES_PER_REQUEST` the request is given up on (false).
    /// When the kernel woke meanwhile and that request was read, nothing is
    /// counted.
    fn nudged(&self, oldest: &str) -> bool {
        self.nudged_at(Instant::now(), oldest)
    }

    fn nudged_at(&self, now: Instant, oldest: &str) -> bool {
        let mut s = self.state.lock();
        if s.pending.front().map(|(id, _)| id.as_str()) != Some(oldest) {
            return true;
        }
        s.nudges += 1;
        if s.nudges >= NUDGES_PER_REQUEST {
            s.pending.pop_front();
            s.nudges = 0;
            s.next_nudge = now;
            return false;
        }
        s.next_nudge = now + self.after * (1u32 << s.nudges);
        true
    }
}

/// A kernel_info_request over a connection of its own: a message from another
/// connection is what makes a kernel that stopped reading read again. It
/// waits for the answer, so the request is whole at the kernel before the
/// connection goes.
async fn nudge(sw: &ShellWatch, endpoint: &str, key: &[u8], session: &str) -> Result<()> {
    let mut sock = DealerSocket::new();
    tokio::time::timeout(NUDGE_STEP, sock.connect(endpoint))
        .await
        .map_err(|_| anyhow!("connecting to {endpoint} took more than {NUDGE_STEP:?}"))?
        .map_err(|e| anyhow!("connecting to {endpoint}: {e}"))?;
    let msg = Message::new("kernel_info_request", session.to_string(), protocol::kernel_info_request());
    sw.quiet(&msg.header.msg_id);
    let frames = msg.to_frames(key)?;
    sock.send(super::frames_to_zmq(frames)).await.map_err(|e| anyhow!("sending to {endpoint}: {e}"))?;
    // whether it answered is not the question: a kernel that did not read it yet answers later
    let _ = tokio::time::timeout(NUDGE_STEP, sock.recv()).await;
    Ok(())
}

/// The task of one kernel: nudges it when a request it sent shows no sign of
/// life (see the top of this file). It ends when the kernel's process does.
pub(crate) async fn watchdog(
    sw: Arc<ShellWatch>,
    endpoint: String,
    key: Vec<u8>,
    session: String,
    mut exited: watch::Receiver<bool>,
) {
    loop {
        if *exited.borrow() {
            return;
        }
        match sw.poll() {
            Step::Nothing => {
                tokio::select! {
                    _ = sw.wake.notified() => {}
                    r = exited.changed() => if r.is_err() || *exited.borrow() { return },
                }
            }
            Step::Wait(d) => {
                tokio::select! {
                    _ = tokio::time::sleep(d) => {}
                    _ = sw.wake.notified() => {}
                    r = exited.changed() => if r.is_err() || *exited.borrow() { return },
                }
            }
            Step::Nudge => {
                let Some(oldest) = sw.oldest() else { continue };
                tracing::warn!(
                    "kernel stall: a request has shown no sign of life for {:?} while the kernel is idle; nudging it",
                    sw.after
                );
                let r = tokio::select! {
                    r = nudge(&sw, &endpoint, &key, &session) => r,
                    _ = exited.changed() => return,
                };
                if let Err(e) = r {
                    tracing::info!("kernel stall: the nudge failed: {e:#}");
                }
                if !sw.nudged(&oldest) {
                    tracing::warn!("kernel stall: the kernel did not wake after {NUDGES_PER_REQUEST} nudges; giving up on the request");
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeromq::RouterSocket;

    const KEY: &[u8] = b"0123456789abcdef";

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }

    /// A watch of 2 s whose clock the test moves: `t0` plus an offset.
    fn rig() -> (ShellWatch, Instant) {
        (ShellWatch::with_after(Duration::from_secs(2)), Instant::now())
    }

    #[test]
    fn s1_nothing_pending_nothing_to_do() {
        let (w, t0) = rig();
        assert_eq!(w.poll_at(t0 + Duration::from_secs(60)), Step::Nothing);
    }

    #[test]
    fn s2_a_request_with_no_sign_of_life_is_nudged_after_the_wait() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        assert_eq!(w.poll_at(t0 + ms(500)), Step::Wait(ms(1500)));
        assert_eq!(w.poll_at(t0 + ms(1999)), Step::Wait(ms(1)));
        assert_eq!(w.poll_at(t0 + ms(2000)), Step::Nudge);
    }

    #[test]
    fn s3_a_sign_of_life_for_the_request_ends_the_wait() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        assert!(!w.alive_at(t0 + ms(300), Some("m1"), Some("busy")));
        w.alive_at(t0 + ms(400), Some("m1"), Some("idle"));
        assert_eq!(w.poll_at(t0 + Duration::from_secs(30)), Step::Nothing, "m1 was read");
    }

    #[test]
    fn s4_a_request_read_clears_the_ones_sent_before_it() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        w.sent_at(t0 + ms(10), "m2");
        w.sent_at(t0 + ms(20), "m3");
        w.alive_at(t0 + ms(500), Some("m2"), Some("busy"));
        w.alive_at(t0 + ms(600), Some("m2"), Some("idle"));
        // m3 is still waiting, counted from when it was sent and from the last sign of life
        assert_eq!(w.poll_at(t0 + ms(2000)), Step::Wait(ms(600)));
        assert_eq!(w.poll_at(t0 + ms(2600)), Step::Nudge);
    }

    #[test]
    fn s5_any_sign_of_life_of_the_kernel_delays_the_nudge() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        // the kernel publishes something about another request at 1.5 s and is idle again
        w.alive_at(t0 + ms(1400), Some("other"), Some("busy"));
        w.alive_at(t0 + ms(1500), Some("other"), Some("idle"));
        assert_eq!(w.poll_at(t0 + ms(2000)), Step::Wait(ms(1500)));
        assert_eq!(w.poll_at(t0 + ms(3500)), Step::Nudge);
    }

    #[test]
    fn s6_a_busy_kernel_is_not_nudged() {
        let (w, t0) = rig();
        w.alive_at(t0, Some("long"), Some("busy"));
        w.sent_at(t0 + ms(100), "m1");
        assert_eq!(w.poll_at(t0 + Duration::from_secs(300)), Step::Wait(Duration::from_secs(2)), "busy for minutes: still no nudge");
        w.alive_at(t0 + Duration::from_secs(301), Some("long"), Some("idle"));
        assert_eq!(w.poll_at(t0 + Duration::from_secs(304)), Step::Nudge, "idle and silent: nudged");
    }

    #[test]
    fn s7_nudges_back_off_and_end() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        let mut t = t0 + ms(2000);
        let mut times = Vec::new();
        loop {
            assert_eq!(w.poll_at(t), Step::Nudge);
            times.push(t - t0);
            if !w.nudged_at(t, "m1") {
                break;
            }
            // the next one is 2, 4 and 8 times the wait later
            assert_eq!(w.poll_at(t + ms(1)), Step::Wait(w.after * (1u32 << (times.len() as u32)) - ms(1)));
            t += w.after * (1u32 << (times.len() as u32));
        }
        assert_eq!(times, vec![ms(2000), ms(6000), ms(14000), ms(30000)], "4 nudges at 2, 6, 14 and 30 s");
        assert_eq!(w.poll_at(t + Duration::from_secs(100)), Step::Nothing, "given up: nothing more for it");
    }

    #[test]
    fn s8_a_new_request_after_the_sign_of_life_starts_over() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        assert!(w.nudged_at(t0 + ms(2000), "m1"));
        w.alive_at(t0 + ms(2100), Some("m1"), Some("busy"));
        w.alive_at(t0 + ms(2200), Some("m1"), Some("idle"));
        w.sent_at(t0 + ms(10_000), "m2");
        assert_eq!(w.poll_at(t0 + ms(12_000)), Step::Nudge, "the count began again");
    }

    #[test]
    fn s8b_a_nudge_that_woke_the_kernel_counts_for_nothing() {
        let (w, t0) = rig();
        w.sent_at(t0, "m1");
        // the nudge woke the kernel and m1 was read while the nudge waited for its answer
        w.alive_at(t0 + ms(2100), Some("m1"), Some("busy"));
        w.alive_at(t0 + ms(2200), Some("m1"), Some("idle"));
        w.sent_at(t0 + ms(2300), "m2");
        assert!(w.nudged_at(t0 + ms(2400), "m1"), "the answer of the nudge for m1 comes late");
        assert_eq!(w.poll_at(t0 + ms(4300)), Step::Nudge, "m2 waits its own 2 s, not the longer wait of a second nudge");
    }

    #[test]
    fn s9_what_the_kernel_says_of_a_nudge_is_dropped() {
        let (w, t0) = rig();
        w.quiet("n1");
        assert!(w.alive_at(t0, Some("n1"), Some("busy")), "the busy of the nudge");
        assert!(w.alive_at(t0 + ms(1), Some("n1"), Some("idle")), "its idle");
        assert!(!w.alive_at(t0 + ms(2), Some("n1"), Some("busy")), "forgotten after its idle");
        assert!(!w.alive_at(t0 + ms(3), Some("m9"), Some("busy")), "another request is not dropped");
        assert!(!w.alive_at(t0 + ms(4), None, Some("busy")), "a status of no request is not dropped");
    }

    #[test]
    fn s10_the_requests_kept_are_bounded() {
        let (w, t0) = rig();
        for i in 0..(KEPT + 40) {
            w.sent_at(t0, &format!("m{i}"));
        }
        assert_eq!(w.state.lock().pending.len(), KEPT);
        for i in 0..(KEPT + 40) {
            w.quiet(&format!("n{i}"));
        }
        assert_eq!(w.state.lock().quiet.len(), KEPT);
    }

    /// A ROUTER on a free port, the way a kernel's shell socket is.
    async fn router() -> (RouterSocket, String) {
        let port = crate::kernel::reserve_ports(1).expect("a port")[0];
        let endpoint = format!("tcp://127.0.0.1:{port}");
        let mut r = RouterSocket::new();
        r.bind(&endpoint).await.expect("bind");
        (r, endpoint)
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn s11_the_watchdog_nudges_a_silent_kernel_with_a_signed_kernel_info_request() {
        let (mut r, endpoint) = router().await;
        let sw = Arc::new(ShellWatch::with_after(ms(150)));
        let (_tx, exited) = watch::channel(false);
        let task = tokio::spawn(watchdog(sw.clone(), endpoint, KEY.to_vec(), "sess".into(), exited));
        let t0 = Instant::now();
        sw.sent("m1");
        let zmsg = tokio::time::timeout(Duration::from_secs(5), r.recv()).await.expect("a nudge arrived").expect("recv");
        let waited = t0.elapsed();
        assert!(waited >= ms(140), "not before the wait: {waited:?}");
        // [connection identity, delimiter, signature, header, ...]
        let frames: Vec<bytes::Bytes> = zmsg.into_vec().into_iter().skip(1).collect();
        let msg = Message::from_frames(frames, KEY).expect("signed with the connection's key");
        assert_eq!(msg.header.msg_type, "kernel_info_request");
        assert_eq!(msg.header.session, "sess");
        assert!(sw.alive(Some(&msg.header.msg_id), Some("busy")), "its busy is the nudge's: dropped");
        task.abort();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn s12_a_kernel_that_shows_life_is_not_nudged() {
        let (mut r, endpoint) = router().await;
        let sw = Arc::new(ShellWatch::with_after(ms(150)));
        let (_tx, exited) = watch::channel(false);
        let task = tokio::spawn(watchdog(sw.clone(), endpoint, KEY.to_vec(), "sess".into(), exited));
        sw.sent("m1");
        tokio::time::sleep(ms(50)).await;
        sw.alive(Some("m1"), Some("busy"));
        sw.alive(Some("m1"), Some("idle"));
        let got = tokio::time::timeout(ms(600), r.recv()).await;
        assert!(got.is_err(), "no nudge for a request the kernel read");
        task.abort();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn s13_the_watchdog_ends_with_the_kernel() {
        let (_r, endpoint) = router().await;
        let sw = Arc::new(ShellWatch::with_after(ms(150)));
        let (tx, exited) = watch::channel(false);
        let task = tokio::spawn(watchdog(sw.clone(), endpoint, KEY.to_vec(), "sess".into(), exited));
        sw.sent("m1");
        tokio::time::sleep(ms(30)).await;
        tx.send(true).unwrap();
        tokio::time::timeout(Duration::from_secs(2), task).await.expect("ended").expect("no panic");
    }
}
