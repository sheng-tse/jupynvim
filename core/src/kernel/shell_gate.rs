// The request gate: at most one request in flight on a kernel's shell socket.
//
// It sits in the shell socket's owner task (socket_owner in mod.rs), below
// the run gate of gate.rs: the run gate gives the socket an execute_request
// only once the run before it is over, and this gate holds every request on
// the socket, of any type (kernel_info_request from the start's readiness
// probe, complete_request, inspect_request as well as execute_request), until
// the reply to the request before it has come.
//
// Why. ipykernel 7 reads its shell ROUTER socket through a ZMQStream on its
// shell channel thread and sends every reply with a plain send_multipart on
// that same socket, from the same thread. A request that arrives while the
// reply to the one before is being sent can be missed: the kernel's thread
// is not woken for it (the send's own handling of the socket's pending
// events seems to use up the wakeup the stream waits for). The request then
// sits unread in the socket until something else wakes that thread: a new
// connection does, a second message on the same connection does not (a cell
// 3 sent after the lost cell 2 was lost as well, and an independent client
// that connected got an answer at once, and with it cell 2 ran). Until then
// the kernel answers nobody on that connection, and cells run right after
// the one before it (a run chain, two cells in quick succession) show
// nothing, with either kind of ports. The race is the kernel's, and a kernel
// that is slow (a busy machine) opens it wider; it needs a request sent while
// a reply is still owed, so this keeps that from happening: a request waits
// until the reply to the request before it has come (or the kernel has been
// silent for PATIENCE), and goes out then, in order. A kernel runs shell
// requests one after the other anyway, so nothing runs later than it did;
// the cost is the round trip of one reply between two requests.
//
// Messages that get no reply (comm_open, comm_msg, comm_close) are not
// requests and owe nothing, so they do not wait for the reply to a request in
// flight: a cell that polls for a widget event while it runs must still get
// it. They keep the order of everything sent, though: one that was sent after
// a request that is held waits behind it.

use bytes::Bytes;
use serde_json::Value;
use std::collections::VecDeque;
use std::time::Duration;
use tokio::time::Instant;
use zeromq::ZmqMessage;

use crate::kernel::protocol::DELIMITER;

/// How long the reply to a request in flight is waited for before the
/// messages behind it go out anyway: a kernel that never answers (it breaks
/// the protocol) must not hold the others for ever. A cell that runs longer
/// only lets the next request into the kernel's own queue, as before.
pub(crate) const PATIENCE: Duration = Duration::from_secs(30);

/// The request a reply is owed for: its msg_id and msg_type.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct InFlight {
    pub(crate) msg_id: String,
    pub(crate) msg_type: String,
}

struct Held {
    msg: ZmqMessage,
    /// Some for a request (a `*_request` message type), which owes a reply
    request: Option<InFlight>,
}

pub(crate) struct RequestGate {
    patience: Duration,
    queue: VecDeque<Held>,
    in_flight: Option<(InFlight, Instant)>,
}

/// (msg_id, msg_type) of `msg` when it is a request, that is when its type
/// ends with "_request" (the kernel answers it with the matching "_reply" on
/// the same socket). Anything else, or a message that does not parse, is not
/// one.
fn request_of(msg: &ZmqMessage) -> Option<InFlight> {
    let frames: Vec<&Bytes> = msg.iter().collect();
    let at = frames.iter().position(|f| f.as_ref() == DELIMITER)?;
    let header: Value = serde_json::from_slice(frames.get(at + 2)?).ok()?;
    let msg_type = header.get("msg_type")?.as_str()?;
    if !msg_type.ends_with("_request") {
        return None;
    }
    Some(InFlight { msg_id: header.get("msg_id")?.as_str()?.to_string(), msg_type: msg_type.to_string() })
}

impl RequestGate {
    pub(crate) fn new(patience: Duration) -> Self {
        Self { patience, queue: VecDeque::new(), in_flight: None }
    }

    /// Takes a message to send, behind the ones already waiting.
    pub(crate) fn push(&mut self, msg: ZmqMessage) {
        let request = request_of(&msg);
        self.queue.push_back(Held { msg, request });
    }

    /// The next message that may go out now: the first one waiting, unless
    /// it is a request and a reply is owed. A request that is handed out owes
    /// its reply from then on (its msg_id comes with it), so the caller sends
    /// the messages this returns until it returns none.
    pub(crate) fn pop_ready(&mut self) -> Option<(ZmqMessage, Option<String>)> {
        if self.in_flight.is_some() && self.queue.front()?.request.is_some() {
            return None;
        }
        let held = self.queue.pop_front()?;
        let owed = held.request.map(|req| {
            let id = req.msg_id.clone();
            self.in_flight = Some((req, Instant::now()));
            id
        });
        Some((held.msg, owed))
    }

    /// A reply whose parent is `parent` came. True when it was the one owed,
    /// and the messages behind it may go out.
    pub(crate) fn on_reply(&mut self, parent: &str) -> bool {
        match &self.in_flight {
            Some((req, _)) if req.msg_id == parent => {
                self.in_flight = None;
                true
            }
            _ => false,
        }
    }

    /// The send of request `msg_id` failed: no reply is owed for it (a
    /// failed send of anything else changes nothing).
    pub(crate) fn send_failed(&mut self, msg_id: &str) {
        if self.in_flight.as_ref().is_some_and(|(req, _)| req.msg_id == msg_id) {
            self.in_flight = None;
        }
    }

    /// When the request in flight has been waited for long enough.
    pub(crate) fn deadline(&self) -> Option<Instant> {
        self.in_flight.as_ref().map(|(_, since)| *since + self.patience)
    }

    /// Gives up the request in flight (its deadline passed); it is returned
    /// for the log, and the messages behind it may go out.
    pub(crate) fn give_up(&mut self) -> Option<InFlight> {
        self.in_flight.take().map(|(req, _)| req)
    }

    /// The messages that wait.
    #[cfg(test)]
    pub(crate) fn waiting(&self) -> usize {
        self.queue.len()
    }

    /// The request a reply is owed for.
    #[cfg(test)]
    pub(crate) fn owed(&self) -> Option<&InFlight> {
        self.in_flight.as_ref().map(|(r, _)| r)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kernel::protocol::Message;
    use serde_json::json;

    const KEY: &[u8] = b"0123456789abcdef";

    fn msg(msg_type: &str) -> (ZmqMessage, String) {
        let m = Message::new(msg_type, "s", json!({}));
        let id = m.header.msg_id.clone();
        let mut frames = m.to_frames(KEY).unwrap().into_iter();
        let mut z = ZmqMessage::from(frames.next().unwrap());
        for f in frames {
            z.push_back(f);
        }
        (z, id)
    }

    fn drain(g: &mut RequestGate) -> usize {
        let mut n = 0;
        while g.pop_ready().is_some() {
            n += 1;
        }
        n
    }

    fn msg_id_of(m: &ZmqMessage) -> String {
        request_of(m).unwrap().msg_id
    }

    #[test]
    fn g1_a_request_waits_for_the_reply_to_the_one_before() {
        let mut g = RequestGate::new(PATIENCE);
        let (a, a_id) = msg("execute_request");
        let (b, _) = msg("execute_request");
        g.push(a);
        g.push(b);
        assert!(g.pop_ready().is_some(), "the first request goes out at once");
        assert_eq!(g.owed().map(|r| r.msg_id.as_str()), Some(a_id.as_str()));
        assert!(g.pop_ready().is_none(), "the second waits while the first's reply is owed");
        assert_eq!(g.waiting(), 1);
        assert!(g.on_reply(&a_id), "the reply to the first releases the gate");
        assert!(g.pop_ready().is_some(), "now the second goes out");
        assert!(g.pop_ready().is_none());
    }

    #[test]
    fn g2_order_is_kept_and_a_reply_for_another_message_releases_nothing() {
        let mut g = RequestGate::new(PATIENCE);
        let (a, a_id) = msg("kernel_info_request");
        let (b, b_id) = msg("complete_request");
        let (c, _) = msg("execute_request");
        g.push(a);
        g.push(b);
        g.push(c);
        assert!(g.pop_ready().is_some());
        assert!(!g.on_reply(&b_id), "a reply to a request that was not sent changes nothing");
        assert!(!g.on_reply("unknown"));
        assert!(g.pop_ready().is_none());
        assert!(g.on_reply(&a_id));
        let (second, owed) = g.pop_ready().expect("the second request, in order");
        assert_eq!(msg_id_of(&second), b_id);
        assert_eq!(owed.as_deref(), Some(b_id.as_str()), "a request that goes out says its reply is owed");
        assert!(g.pop_ready().is_none(), "the third waits for the second's reply");
        assert!(g.on_reply(&b_id));
        assert!(g.pop_ready().is_some());
    }

    #[test]
    fn g3_messages_with_no_reply_are_not_held_unless_a_request_waits_ahead_of_them() {
        let mut g = RequestGate::new(PATIENCE);
        let (c1, _) = msg("comm_msg");
        let (c2, _) = msg("comm_open");
        g.push(c1);
        g.push(c2);
        assert_eq!(drain(&mut g), 2, "with no reply owed, comm messages all go out");
        assert!(g.owed().is_none(), "a comm message owes no reply");

        // a request in flight does not hold the comm messages sent after it
        let (r, r_id) = msg("execute_request");
        let (c3, _) = msg("comm_msg");
        let (c4, _) = msg("comm_close");
        g.push(r);
        g.push(c3);
        g.push(c4);
        assert_eq!(drain(&mut g), 3, "the request and the two comm messages behind it all go out");
        assert_eq!(g.owed().map(|r| r.msg_id.as_str()), Some(r_id.as_str()));

        // but one sent after a request that waits keeps its place behind it
        let (r2, r2_id) = msg("execute_request");
        let (c5, _) = msg("comm_msg");
        let (c6, _) = msg("comm_msg");
        let (r3, _) = msg("execute_request");
        g.push(r2);
        g.push(c5);
        g.push(c6);
        g.push(r3);
        assert_eq!(drain(&mut g), 0, "the second request waits for the first's reply, and the comm messages behind it");
        assert_eq!(g.waiting(), 4);
        assert!(g.on_reply(&r_id));
        assert_eq!(drain(&mut g), 3, "the second request and the two comm messages go out; the third request waits");
        assert_eq!(g.owed().map(|r| r.msg_id.as_str()), Some(r2_id.as_str()));
        assert_eq!(g.waiting(), 1);
    }

    #[test]
    fn g4_a_request_is_told_by_its_type_and_what_does_not_parse_is_not_one() {
        for t in ["execute_request", "kernel_info_request", "complete_request", "inspect_request", "is_complete_request", "history_request"] {
            let (m, id) = msg(t);
            let r = request_of(&m).unwrap_or_else(|| panic!("{t} is a request"));
            assert_eq!(r.msg_id, id);
            assert_eq!(r.msg_type, t);
        }
        for t in ["comm_open", "comm_msg", "comm_close", "execute_reply", "status"] {
            assert!(request_of(&msg(t).0).is_none(), "{t} is not a request");
        }
        assert!(request_of(&ZmqMessage::from(Bytes::from_static(b"junk"))).is_none());
        let mut bad = ZmqMessage::from(Bytes::from_static(DELIMITER));
        for f in ["sig", "{not json", "{}", "{}", "{}"] {
            bad.push_back(Bytes::from(f));
        }
        assert!(request_of(&bad).is_none(), "a header that is not JSON");
        // the reply to such a message is never waited for: it goes out and owes nothing
        let mut g = RequestGate::new(PATIENCE);
        g.push(bad);
        assert!(g.pop_ready().is_some());
        assert!(g.owed().is_none());
    }

    #[test]
    fn g5_a_kernel_that_never_answers_holds_the_others_only_for_the_patience() {
        let mut g = RequestGate::new(Duration::from_millis(40));
        let (a, a_id) = msg("execute_request");
        let (b, b_id) = msg("execute_request");
        g.push(a);
        g.push(b);
        assert!(g.deadline().is_none(), "nothing in flight, nothing to wait for");
        assert!(g.pop_ready().is_some());
        let d = g.deadline().expect("a request is in flight");
        let left = d.saturating_duration_since(Instant::now());
        assert!(left <= Duration::from_millis(40), "the deadline is the patience after the send: {left:?}");
        let given_up = g.give_up().expect("the request in flight is given up");
        assert_eq!(given_up.msg_id, a_id);
        assert!(g.deadline().is_none());
        assert!(g.give_up().is_none());
        let (second, _) = g.pop_ready().expect("the second goes out after the give-up");
        assert_eq!(msg_id_of(&second), b_id);
        // the first's late reply is nothing owed any more
        assert!(!g.on_reply(&a_id));
        assert!(g.on_reply(&b_id));
    }

    #[test]
    fn g6_a_failed_send_of_a_request_owes_no_reply_and_one_of_anything_else_changes_nothing() {
        let mut g = RequestGate::new(PATIENCE);
        let (a, a_id) = msg("execute_request");
        let (b, _) = msg("execute_request");
        g.push(a);
        g.push(b);
        let (_, owed) = g.pop_ready().unwrap();
        assert_eq!(owed.as_deref(), Some(a_id.as_str()));
        g.send_failed("another message");
        assert_eq!(g.owed().map(|r| r.msg_id.as_str()), Some(a_id.as_str()), "a failed send of another message keeps the request in flight");
        assert!(g.pop_ready().is_none());
        g.send_failed(&a_id);
        assert!(g.owed().is_none());
        assert!(g.pop_ready().is_some(), "the next goes out when the send of the request failed");
    }
}
