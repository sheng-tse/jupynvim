//! One run at a time per kernel: the shell gate.
//!
//! ipykernel 7 (measured with 7.1.0 on Python 3.14 and pyzmq 27) can stop
//! reading its shell socket for good when an execute_request reaches it while
//! the run before it is still running, or while the kernel is still answering
//! it. Nothing but a restart (or a message over another connection) brings it
//! back. A script that sends runs in a loop, a key pressed twice, queued cells
//! and a second send during a long run all do that, so the backend writes a
//! kernel's execute_request only once the run before it is over: the kernel
//! has published its idle status and the backend has read its execute_reply
//! (ipykernel 7 publishes the idle status before its shell thread has sent the
//! reply, so the status alone is not the end of the answer). When one of the
//! two never comes (a kernel that publishes no idle status, one whose status
//! was lost), the next run goes one second after the other (`LOST_END`). The
//! requests go in the order they were given. The backend's answer to a run
//! does not wait for this: the run is queued for the kernel, and the Lua side
//! sends the next one at once.
//!
//! This is the one place every run passes (cells, setup runs, a script's runs,
//! a notebook's API handle sharing the cells' kernel, a remote backend's
//! kernels), for one lock per run and one hop between runs.
//!
//! Only execute_requests wait. Widget messages, completions, inspections and
//! kernel_info are written at once: a cell that reads widget events while it
//! runs reads past the requests queued in a kernel, so holding its widget
//! messages behind a waiting run would hang it, and a completion should not
//! wait for every queued run. What the kernel's own queue gave stays: the
//! runs go in order, no run stops after another's error (the backend sends
//! `stop_on_error` false), and an interrupt ends only the running run. A
//! restart, a shutdown or the kernel's death drops the requests still held,
//! with the kernel.
//!
//! A new kernel's gate also holds every run until the kernel's iopub is seen
//! to reach the backend (`on_iopub`: the first message read there). The iopub
//! socket subscribes when it connects, but the kernel's PUB socket takes the
//! subscription in some time later, and drops what it publishes before that:
//! a run written in that window loses its busy, its first output and its idle
//! (one start in hundreds at a load of 100, H0424, and on a GitHub macOS
//! runner, where the stall watch then nudged a kernel it did not know was
//! busy). The ready probe asks with kernel_info requests until the kernel's
//! status for one of them comes (`Kernel::ready_probe`), as jupyter_client's
//! wait_for_ready does, and lets the runs go whatever its outcome.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;

use anyhow::{anyhow, Result};
use tokio::sync::mpsc;
use zeromq::ZmqMessage;

use super::stall::ShellWatch;

/// How long a run whose idle status or reply came is waited for the other
/// one before the next run is written anyway.
pub(crate) const LOST_END: Duration = Duration::from_secs(1);

/// The run the kernel has: its msg_id, a number that tells it from every run
/// before and after it, and which of the two ends of its answer came.
struct Running {
    id: String,
    seq: u64,
    idle: bool,
    reply: bool,
}

/// What a message of the kernel did to the running run.
pub(crate) struct Step<M> {
    /// The run is over: the next held request, now the running one, is to be
    /// written (None: nothing was held).
    pub(crate) write: Option<(String, bool, M)>,
    /// The first of the two ends came: the run's number, for the timer that
    /// waits for the other one.
    pub(crate) timer: Option<u64>,
}

impl<M> Step<M> {
    fn nothing() -> Self {
        Self { write: None, timer: None }
    }
}

/// Who may be written: the running run and the requests held behind it.
/// `held` is not empty only while `running` is `Some` or the order is not
/// `live` yet.
pub(crate) struct Order<M> {
    running: Option<Running>,
    next_seq: u64,
    held: VecDeque<(String, bool, M)>,
    /// false until the kernel's iopub is seen to reach the backend: every
    /// request is held until then (see the module's comment)
    live: bool,
}

impl<M> Order<M> {
    pub(crate) fn new() -> Self {
        Self { running: None, next_seq: 0, held: VecDeque::new(), live: true }
    }

    /// An order that holds every request until `live` is called.
    pub(crate) fn held_until_live() -> Self {
        Self { live: false, ..Self::new() }
    }

    /// The kernel's iopub reaches the backend: the first held request, now
    /// the running one, is returned to be written (None: nothing was held,
    /// or the order was live already).
    pub(crate) fn live(&mut self) -> Option<(String, bool, M)> {
        if self.live {
            return None;
        }
        self.live = true;
        if self.running.is_some() {
            return None;
        }
        self.release()
    }

    fn start(&mut self, msg_id: &str) {
        self.running = Some(Running { id: msg_id.to_string(), seq: self.next_seq, idle: false, reply: false });
        self.next_seq += 1;
    }

    /// A request is given. With nothing running it becomes the running one
    /// and is returned to be written now; else it is held.
    pub(crate) fn give(&mut self, msg_id: String, silent: bool, m: M) -> Option<(String, bool, M)> {
        if self.running.is_some() || !self.live {
            self.held.push_back((msg_id, silent, m));
            return None;
        }
        self.start(&msg_id);
        Some((msg_id, silent, m))
    }

    /// The kernel published idle for `parent`.
    pub(crate) fn idle(&mut self, parent: &str) -> Step<M> {
        self.seen(parent, true)
    }

    /// The kernel's execute_reply for `parent` came.
    pub(crate) fn replied(&mut self, parent: &str) -> Step<M> {
        self.seen(parent, false)
    }

    /// One end of the answer to `parent` came. When it is the running run
    /// and the other end is in, the run is over; when it is the first one,
    /// the run's number is returned for a timer. A message of a run that is
    /// not the running one (one already over, a message of another request)
    /// or a second one of the same kind changes nothing.
    fn seen(&mut self, parent: &str, idle: bool) -> Step<M> {
        let Some(run) = self.running.as_mut() else { return Step::nothing() };
        if run.id != parent {
            return Step::nothing();
        }
        let seq = run.seq;
        let (this, other) = if idle { (&mut run.idle, run.reply) } else { (&mut run.reply, run.idle) };
        if *this {
            return Step::nothing();
        }
        *this = true;
        if other {
            Step { write: self.release(), timer: None }
        } else {
            Step { write: None, timer: Some(seq) }
        }
    }

    /// The timer of run `seq` ran out. If that run is still the running one
    /// it is over; the number keeps a late timer from ending a newer run.
    /// Returns whether the reply had come (the one that did not is the one
    /// that was lost) and the next held request.
    pub(crate) fn timed_out(&mut self, seq: u64) -> Option<(bool, (String, bool, M))> {
        let replied = match &self.running {
            Some(run) if run.seq == seq => run.reply,
            _ => return None,
        };
        self.release().map(|request| (replied, request))
    }

    /// The running run is over: the front of `held` becomes the running one
    /// and is returned; with nothing held, nothing runs.
    fn release(&mut self) -> Option<(String, bool, M)> {
        match self.held.pop_front() {
            Some((msg_id, silent, m)) => {
                self.start(&msg_id);
                Some((msg_id, silent, m))
            }
            None => {
                self.running = None;
                None
            }
        }
    }

    /// Whether a run is in flight: from the execute the gate gave the socket
    /// (and the ones held behind it, each running in its turn) until both ends
    /// of the last answer came or its timer ended it (`timed_out`).
    pub(crate) fn running(&self) -> bool {
        self.running.is_some()
    }

    /// How many requests are held.
    #[cfg(test)]
    pub(crate) fn waiting(&self) -> usize {
        self.held.len()
    }
}

/// The gate in front of a kernel's shell channel.
pub(crate) struct ShellGate {
    order: parking_lot::Mutex<Order<ZmqMessage>>,
    shell_tx: mpsc::UnboundedSender<ZmqMessage>,
    /// The kernel's `active_msg_id`: the execute_request written last (one
    /// still held is not written yet). The kernel's pipe readers attribute
    /// raw stdout and stderr lines to it.
    active_msg_id: Arc<parking_lot::Mutex<Option<String>>>,
    /// The kernel's stall watch (stall.rs): told of an execute_request when
    /// it is written, the time it reaches the kernel. One still held is not
    /// watched: counted from the time it was given, it would be nudged for
    /// at once after a long run.
    watch: Arc<ShellWatch>,
    /// The order is live (set under its lock, read without it by the iopub
    /// loop for every message)
    live: AtomicBool,
}

impl ShellGate {
    /// A gate in front of `shell_tx`. `live` false holds every run until
    /// `on_iopub` (a new kernel's gate); true writes the first run at once.
    pub(crate) fn new(
        shell_tx: mpsc::UnboundedSender<ZmqMessage>,
        active_msg_id: Arc<parking_lot::Mutex<Option<String>>>,
        watch: Arc<ShellWatch>,
        live: bool,
    ) -> Arc<Self> {
        let order = if live { Order::new() } else { Order::held_until_live() };
        Arc::new(Self { order: parking_lot::Mutex::new(order), shell_tx, active_msg_id, watch, live: AtomicBool::new(live) })
    }

    /// Whether the kernel's iopub was seen to reach the backend (or the
    /// runs were let go without it).
    pub(crate) fn is_live(&self) -> bool {
        self.live.load(Ordering::Acquire)
    }

    /// A message came on the kernel's iopub (the iopub loop calls this for
    /// every one; after the first it costs one atomic read): from now on
    /// what the kernel publishes reaches the backend, and the runs held
    /// until then go, the first now. The ready probe calls it too when it
    /// gives up waiting for iopub, so nothing is held past the probe.
    pub(crate) fn on_iopub(&self) {
        if self.is_live() {
            return;
        }
        let mut order = self.order.lock();
        if let Some(request) = order.live() {
            if let Err(e) = self.write(request) {
                tracing::warn!("kernel: the first run was not written: {e:#}");
            }
        }
        self.live.store(true, Ordering::Release);
    }

    /// An execute_request is given: written now when the kernel has no run,
    /// else held until the run before it is over. The write happens under
    /// the lock, so writes keep the order the requests were given in.
    pub(crate) fn execute(&self, msg_id: String, silent: bool, frames: ZmqMessage) -> Result<()> {
        if self.shell_tx.is_closed() {
            return Err(anyhow!("shell channel closed"));
        }
        let mut order = self.order.lock();
        match order.give(msg_id, silent, frames) {
            Some(request) => self.write(request),
            None => Ok(()),
        }
    }

    /// Whether a run is in flight on the kernel (see `Order::running`).
    pub(crate) fn running(&self) -> bool {
        self.order.lock().running()
    }

    /// The kernel published idle for `parent` (the iopub loop calls this).
    pub(crate) fn on_idle(self: &Arc<Self>, parent: &str) {
        self.ended(parent, true);
    }

    /// The kernel replied to `parent` (the shell socket's owner calls this).
    pub(crate) fn on_reply(self: &Arc<Self>, parent: &str) {
        self.ended(parent, false);
    }

    /// One end of a run's answer came. The request it releases is written
    /// under the lock the step was made with, so another `execute` cannot
    /// write between the two; the timer it asks for is armed after.
    fn ended(self: &Arc<Self>, parent: &str, idle: bool) {
        let timer = {
            let mut order = self.order.lock();
            let step = if idle { order.idle(parent) } else { order.replied(parent) };
            if let Some(request) = step.write {
                if let Err(e) = self.write(request) {
                    tracing::warn!("kernel: the next run was not written: {e:#}");
                }
            }
            step.timer
        };
        if let Some(seq) = timer {
            // the timer holds the gate weakly, so it never keeps the gate and
            // the shell channel it holds alive
            let gate: Weak<Self> = Arc::downgrade(self);
            tokio::spawn(async move {
                tokio::time::sleep(LOST_END).await;
                if let Some(gate) = gate.upgrade() {
                    gate.timed_out(seq);
                }
            });
        }
    }

    fn timed_out(&self, seq: u64) {
        let mut order = self.order.lock();
        if let Some((replied, request)) = order.timed_out(seq) {
            let (came, lost) = if replied { ("execute_reply", "idle status") } else { ("idle status", "execute_reply") };
            tracing::warn!(seq, "kernel: no {lost} 1 s after the {came}; the next run is written");
            if let Err(e) = self.write(request) {
                tracing::warn!("kernel: the next run was not written: {e:#}");
            }
        }
    }

    /// Hands a request to the shell socket's owner. A run that is not silent
    /// is the one the kernel's raw stdout and stderr (what a `!cmd` writes
    /// to the process's own fds) belong to from now on: the one the kernel
    /// runs, never one still waiting. The stall watch counts it from now.
    fn write(&self, (msg_id, silent, frames): (String, bool, ZmqMessage)) -> Result<()> {
        self.watch.sent(&msg_id);
        if !silent {
            *self.active_msg_id.lock() = Some(msg_id);
        }
        self.shell_tx.send(frames).map_err(|_| anyhow!("shell channel closed"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The rule that holds after every step: nothing is held unless a run is
    /// running, or the order is not live yet.
    fn invariant(o: &Order<u32>) {
        assert!(o.waiting() == 0 || o.running.is_some() || !o.live, "held requests with nothing running");
    }

    fn id(n: u32) -> String {
        format!("run-{n}")
    }

    fn written(r: Option<(String, bool, u32)>) -> Option<u32> {
        r.map(|(_, _, m)| m)
    }

    /// The idle status and the reply of run `n`, in the order `idle_first`
    /// says. Gives what the second one wrote.
    fn end(o: &mut Order<u32>, n: u32, idle_first: bool) -> Option<u32> {
        let (a, b) = if idle_first {
            (o.idle(&id(n)), o.replied(&id(n)))
        } else {
            (o.replied(&id(n)), o.idle(&id(n)))
        };
        assert!(a.write.is_none(), "the first end of a run releases nothing");
        assert!(a.timer.is_some(), "the first end of the running run arms a timer");
        assert!(b.timer.is_none(), "the second end does not arm another");
        written(b.write)
    }

    #[test]
    fn an_execute_with_none_running_is_written_at_once() {
        let mut o = Order::<u32>::new();
        invariant(&o);
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        invariant(&o);
        assert_eq!(o.waiting(), 0);
        // it ends with nothing held: nothing is written, and the next one goes at once again
        assert_eq!(end(&mut o, 1, true), None);
        invariant(&o);
        assert_eq!(written(o.give(id(2), true, 2)), Some(2));
        invariant(&o);
    }

    #[test]
    fn a_second_execute_waits_and_goes_when_the_first_is_over() {
        for idle_first in [true, false] {
            let mut o = Order::<u32>::new();
            assert_eq!(written(o.give(id(1), false, 1)), Some(1));
            assert_eq!(written(o.give(id(2), false, 2)), None);
            invariant(&o);
            assert_eq!(o.waiting(), 1);
            assert_eq!(end(&mut o, 1, idle_first), Some(2), "idle first: {idle_first}");
            invariant(&o);
            assert_eq!(o.waiting(), 0);
            // the second one is the running one now, the first is not
            assert!(o.idle(&id(1)).timer.is_none());
            assert!(o.idle(&id(2)).timer.is_some());
            assert_eq!(written(o.replied(&id(2)).write), None);
            invariant(&o);
        }
    }

    #[test]
    fn waiting_runs_go_one_at_a_time_in_the_order_given() {
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        for n in 2..=5 {
            assert_eq!(written(o.give(id(n), n % 2 == 0, n)), None);
            invariant(&o);
        }
        assert_eq!(o.waiting(), 4);
        // messages of another request, of a run not given, or of a run that waits release nothing
        for other in ["kernel-info", "run-3", "run-9"] {
            let (i, r) = (o.idle(other), o.replied(other));
            assert!(i.write.is_none() && i.timer.is_none() && r.write.is_none() && r.timer.is_none(), "{other}");
        }
        assert_eq!(o.waiting(), 4);
        invariant(&o);
        for n in 2..=5 {
            assert_eq!(end(&mut o, n - 1, n % 2 == 0), Some(n), "the end of run {} releases run {n}", n - 1);
            invariant(&o);
            assert_eq!(o.waiting() as u32, 5 - n);
        }
        assert_eq!(end(&mut o, 5, true), None);
        assert_eq!(o.waiting(), 0);
        invariant(&o);
    }

    #[test]
    fn an_idle_alone_releases_nothing_and_its_timer_does() {
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        assert_eq!(written(o.give(id(2), false, 2)), None);
        let first = o.idle(&id(1));
        assert!(first.write.is_none(), "the status alone is not the end of the answer");
        let seq = first.timer.expect("the first end arms a timer");
        assert_eq!(o.waiting(), 1);
        invariant(&o);
        // a second idle of the same run changes nothing
        let again = o.idle(&id(1));
        assert!(again.write.is_none() && again.timer.is_none());
        let (replied, request) = o.timed_out(seq).expect("the timer ends the run");
        assert!(!replied, "the reply is the end that did not come");
        assert_eq!(written(Some(request)), Some(2));
        invariant(&o);
        assert_eq!(o.waiting(), 0);
        // the late reply of the first run releases nothing, and the second one still runs
        assert_eq!(written(o.give(id(3), false, 3)), None);
        let late = o.replied(&id(1));
        assert!(late.write.is_none() && late.timer.is_none());
        assert_eq!(o.waiting(), 1);
        assert!(o.idle(&id(2)).timer.is_some());
        invariant(&o);
    }

    #[test]
    fn a_reply_alone_releases_nothing_and_its_timer_does() {
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        assert_eq!(written(o.give(id(2), false, 2)), None);
        let first = o.replied(&id(1));
        assert!(first.write.is_none());
        let seq = first.timer.expect("the first end arms a timer");
        assert_eq!(o.waiting(), 1);
        invariant(&o);
        let (replied, request) = o.timed_out(seq).expect("the timer ends the run");
        assert!(replied, "the idle status is the end that did not come");
        assert_eq!(written(Some(request)), Some(2));
        invariant(&o);
        // the late idle of the first run releases nothing, and the second one still runs
        assert_eq!(written(o.give(id(3), false, 3)), None);
        let late = o.idle(&id(1));
        assert!(late.write.is_none() && late.timer.is_none());
        assert_eq!(o.waiting(), 1);
        assert_eq!(end(&mut o, 2, true), Some(3));
        invariant(&o);
    }

    #[test]
    fn a_timer_of_a_run_already_over_does_nothing() {
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        assert_eq!(written(o.give(id(2), false, 2)), None);
        let seq1 = o.replied(&id(1)).timer.unwrap();
        // the idle status came after all: run 2 is written, and run 1's timer is stale
        assert_eq!(written(o.idle(&id(1)).write), Some(2));
        assert_eq!(written(o.give(id(3), false, 3)), None);
        invariant(&o);
        let seq2 = o.replied(&id(2)).timer.unwrap();
        assert_ne!(seq1, seq2, "every run has a number of its own");
        assert!(o.timed_out(seq1).is_none(), "a stale number never ends the newer run");
        assert_eq!(o.waiting(), 1);
        invariant(&o);
        let (replied, request) = o.timed_out(seq2).unwrap();
        assert!(replied);
        assert_eq!(written(Some(request)), Some(3));
        invariant(&o);
        // run 3 is running: its own two ends end it, and the old number does nothing
        assert_eq!(end(&mut o, 3, false), None);
        assert!(o.timed_out(seq2).is_none());
        invariant(&o);
    }

    type Active = Arc<parking_lot::Mutex<Option<String>>>;

    /// A gate with its shell channel and its stall watch: what is written to
    /// the socket arrives on `rx`.
    fn watched_gate() -> (Arc<ShellGate>, mpsc::UnboundedReceiver<ZmqMessage>, Active, Arc<ShellWatch>) {
        let (tx, rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let active = Arc::new(parking_lot::Mutex::new(None));
        let watch = Arc::new(ShellWatch::with_after(Duration::from_secs(60)));
        (ShellGate::new(tx, active.clone(), watch.clone(), true), rx, active, watch)
    }

    fn gate() -> (Arc<ShellGate>, mpsc::UnboundedReceiver<ZmqMessage>, Active) {
        let (gate, rx, active, _) = watched_gate();
        (gate, rx, active)
    }

    fn frame(text: &'static str) -> ZmqMessage {
        ZmqMessage::from(bytes::Bytes::from_static(text.as_bytes()))
    }

    fn text(m: ZmqMessage) -> String {
        String::from_utf8(m.into_vec().remove(0).to_vec()).unwrap()
    }

    #[tokio::test]
    async fn the_gate_writes_the_first_run_at_once_and_the_next_when_both_ends_are_in() {
        let (gate, mut rx, active) = gate();
        gate.execute(id(1), false, frame("one")).unwrap();
        gate.execute(id(2), true, frame("two")).unwrap();
        gate.execute(id(3), false, frame("three")).unwrap();
        assert_eq!(text(rx.try_recv().unwrap()), "one", "the first run is written at once");
        assert!(rx.try_recv().is_err(), "the others wait");
        assert_eq!(active.lock().as_deref(), Some("run-1"), "the active run is the one written");
        gate.on_idle(&id(1));
        assert!(rx.try_recv().is_err(), "the idle status alone is not the end");
        gate.on_reply(&id(1));
        assert_eq!(text(rx.try_recv().unwrap()), "two", "both ends of run 1 are in");
        assert_eq!(active.lock().as_deref(), Some("run-1"), "a silent run is not the active one");
        assert!(rx.try_recv().is_err());
        gate.on_reply(&id(2));
        gate.on_idle(&id(2));
        assert_eq!(text(rx.try_recv().unwrap()), "three");
        assert_eq!(active.lock().as_deref(), Some("run-3"), "the run written last is the active one");
    }

    #[tokio::test]
    async fn the_stall_watch_sees_a_run_when_it_is_written_never_while_it_is_held() {
        use crate::kernel::stall::Step as WatchStep;
        let (gate, mut rx, _, watch) = watched_gate();
        gate.execute(id(1), false, frame("one")).unwrap();
        assert_eq!(text(rx.try_recv().unwrap()), "one");
        assert_ne!(watch.poll(), WatchStep::Nothing, "a run written to the kernel is watched");
        gate.execute(id(2), false, frame("two")).unwrap();
        assert!(rx.try_recv().is_err(), "the second run waits");
        // the kernel has read run 1 and runs it: run 2 has not reached it
        assert!(!watch.alive(Some(&id(1)), Some("busy")));
        assert_eq!(watch.poll(), WatchStep::Nothing, "a run held in the gate is not watched");
        assert!(!watch.alive(Some(&id(1)), Some("idle")));
        assert_eq!(watch.poll(), WatchStep::Nothing, "nor once the kernel is idle again");
        gate.on_idle(&id(1));
        gate.on_reply(&id(1));
        assert_eq!(text(rx.try_recv().unwrap()), "two", "both ends of run 1 are in");
        match watch.poll() {
            WatchStep::Wait(left) => assert!(left > Duration::from_secs(59), "counted from its write: {left:?} left"),
            other => panic!("the run written is watched from its write: {other:?}"),
        }
    }

    #[tokio::test]
    async fn an_execute_after_the_shell_channel_closed_is_refused() {
        let (gate, rx, _) = gate();
        drop(rx);
        let err = gate.execute(id(1), false, frame("one")).unwrap_err();
        assert_eq!(err.to_string(), "shell channel closed");
        let err = gate.execute(id(2), false, frame("two")).unwrap_err();
        assert_eq!(err.to_string(), "shell channel closed", "a request is not held for a kernel that cannot be written to");
    }

    #[tokio::test]
    async fn the_timer_writes_the_next_run_when_the_idle_status_never_comes() {
        let (gate, mut rx, _) = gate();
        gate.execute(id(1), false, frame("one")).unwrap();
        gate.execute(id(2), false, frame("two")).unwrap();
        assert_eq!(text(rx.try_recv().unwrap()), "one");
        gate.on_reply(&id(1));
        tokio::time::sleep(LOST_END / 2).await;
        assert!(rx.try_recv().is_err(), "the reply alone does not release it before the timer");
        let next = tokio::time::timeout(LOST_END, rx.recv()).await.expect("the timer writes the next run").unwrap();
        assert_eq!(text(next), "two");
        // the idle status of the first run comes late: it releases nothing
        gate.execute(id(3), false, frame("three")).unwrap();
        gate.on_idle(&id(1));
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn a_timer_with_nothing_held_ends_the_run_and_writes_nothing() {
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        let seq = o.replied(&id(1)).timer.unwrap();
        assert!(o.timed_out(seq).is_none(), "nothing was held: nothing to write");
        // the run is over: the next one is written at once
        assert_eq!(written(o.give(id(2), false, 2)), Some(2));
        invariant(&o);
    }

    /// `running()` is what a hover or a completion asks (rpc/exec.rs, with
    /// `if_idle`): true from the execute the gate was given until both ends
    /// of its answer came and no run is held behind it.
    #[test]
    fn running_is_true_from_a_given_execute_until_both_ends_came() {
        for idle_first in [true, false] {
            let mut o = Order::<u32>::new();
            assert!(!o.running(), "nothing given: nothing runs");
            assert_eq!(written(o.give(id(1), false, 1)), Some(1));
            assert!(o.running(), "the run written is running");
            let first = if idle_first { o.idle(&id(1)) } else { o.replied(&id(1)) };
            assert!(first.write.is_none());
            assert!(o.running(), "one end alone does not end the run (idle first: {idle_first})");
            let last = if idle_first { o.replied(&id(1)) } else { o.idle(&id(1)) };
            assert!(last.write.is_none());
            assert!(!o.running(), "both ends came with nothing held: nothing runs (idle first: {idle_first})");
            // and the next one starts a run again
            assert_eq!(written(o.give(id(2), false, 2)), Some(2));
            assert!(o.running());
        }
    }

    #[test]
    fn running_holds_while_a_run_is_held_behind_the_running_one() {
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        assert_eq!(written(o.give(id(2), false, 2)), None);
        assert!(o.running());
        // run 1 ends: run 2, which was held, is the running one now
        assert_eq!(end(&mut o, 1, true), Some(2));
        assert!(o.running(), "the held run became the running one");
        assert_eq!(end(&mut o, 2, false), None);
        assert!(!o.running(), "the last run ended: nothing runs");
    }

    #[test]
    fn running_ends_with_the_timer_of_a_run_whose_other_end_was_lost() {
        // the idle status alone, then the 1 s timer (LOST_END): nothing held, so nothing runs
        let mut o = Order::<u32>::new();
        assert_eq!(written(o.give(id(1), false, 1)), Some(1));
        let seq = o.idle(&id(1)).timer.unwrap();
        assert!(o.running(), "before the timer the run is still on");
        assert!(o.timed_out(seq).is_none());
        assert!(!o.running(), "the timer ended the run");
        // with a run held, the timer starts it: still running
        assert_eq!(written(o.give(id(2), false, 2)), Some(2));
        assert_eq!(written(o.give(id(3), false, 3)), None);
        let seq = o.replied(&id(2)).timer.unwrap();
        let (_, request) = o.timed_out(seq).expect("the held run is written");
        assert_eq!(request.2, 3);
        assert!(o.running(), "the run the timer started is running");
        // a stale timer never ends the newer run
        assert!(o.timed_out(seq).is_none());
        assert!(o.running());
    }

    #[tokio::test]
    async fn the_gate_reports_running_through_its_lock() {
        let (gate, mut rx, _) = gate();
        assert!(!gate.running(), "a fresh gate has no run");
        gate.execute(id(1), false, frame("one")).unwrap();
        assert_eq!(text(rx.try_recv().unwrap()), "one");
        assert!(gate.running(), "the written run is in flight");
        gate.execute(id(2), true, frame("two")).unwrap();
        gate.on_idle(&id(1));
        assert!(gate.running(), "its idle status alone does not end it");
        gate.on_reply(&id(1));
        assert_eq!(text(rx.try_recv().unwrap()), "two");
        assert!(gate.running(), "the held run is the running one now");
        gate.on_idle(&id(2));
        gate.on_reply(&id(2));
        assert!(!gate.running(), "both ends of the last run came");
    }

    #[tokio::test]
    async fn the_gate_reports_running_until_the_timer_when_an_end_is_lost() {
        let (gate, mut rx, _) = gate();
        gate.execute(id(1), false, frame("one")).unwrap();
        assert_eq!(text(rx.try_recv().unwrap()), "one");
        gate.on_reply(&id(1));
        assert!(gate.running(), "the reply alone: the idle status may still come");
        tokio::time::sleep(LOST_END + Duration::from_millis(200)).await;
        assert!(!gate.running(), "the timer ended the run the kernel never published idle for");
    }

    #[test]
    fn an_order_held_until_live_holds_every_request_then_lets_them_go_in_order() {
        let mut o = Order::held_until_live();
        assert_eq!(written(o.give(id(1), false, 1)), None, "nothing is written before the kernel's iopub is seen");
        assert_eq!(written(o.give(id(2), false, 2)), None);
        assert!(!o.running(), "a held request is not running");
        assert_eq!(o.waiting(), 2);
        invariant(&o);
        assert_eq!(written(o.live()), Some(1), "live: the first request goes");
        assert!(o.running());
        assert_eq!(written(o.live()), None, "a second live changes nothing");
        assert_eq!(end(&mut o, 1, true), Some(2), "the next goes when the first is over, as always");
        let mut empty: Order<u32> = Order::held_until_live();
        assert_eq!(written(empty.live()), None, "live with nothing held writes nothing");
        assert_eq!(written(empty.give(id(9), false, 9)), Some(9), "and a run given after it goes at once");
    }

    #[tokio::test]
    async fn a_new_kernels_gate_writes_no_run_before_its_iopub_is_seen() {
        let (tx, mut rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let watch = Arc::new(ShellWatch::with_after(Duration::from_secs(60)));
        let gate = ShellGate::new(tx, Arc::new(parking_lot::Mutex::new(None)), watch, false);
        assert!(!gate.is_live());
        gate.execute(id(1), false, frame("one")).unwrap();
        gate.execute(id(2), false, frame("two")).unwrap();
        assert!(rx.try_recv().is_err(), "a run was written before the kernel's iopub was seen");
        gate.on_iopub();
        assert!(gate.is_live());
        assert_eq!(text(rx.try_recv().unwrap()), "one", "the first iopub message lets the first run go");
        assert!(rx.try_recv().is_err(), "the second waits for the first to be over");
        gate.on_iopub();
        assert!(rx.try_recv().is_err(), "a later iopub message writes nothing");
        gate.on_idle(&id(1));
        gate.on_reply(&id(1));
        assert_eq!(text(rx.try_recv().unwrap()), "two");
    }
}
