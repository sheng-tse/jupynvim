//! The input order of the Linux WebKit engines (WebKitGTK and WPE) and
//! Chrome.
//!
//! WebKit queues pointer, key and wheel events separately on GTK and WPE,
//! so back-to-back events of two kinds can reach the page out of order (a
//! `keydown` before the `mouseup` sent ahead of it), and Chrome dispatches a
//! wheel's DOM event after the scroll it makes, behind later mouse and key
//! events. (The macOS engine keeps its order the same way in its host,
//! `mac/host.m`, beside WebKit's own calls.) Here the engine keeps it:
//! events belong to
//! four families (mouse, key, wheel and the view's focus changes), events
//! of the family sent last go at once, and an event of another family waits
//! until the page acknowledged every discrete event of the last family
//! (`mousedown`, `mouseup`, `keydown`, `keyup`, `wheel`, and the window's
//! own `focus` and `blur`: the page script posts `{t:"iack",k}` for each
//! trusted one, in every frame), or until [`ACK_WAIT`] passed. Moves are
//! never counted: the page may coalesce them. A focus change is its own
//! family because WebKit and Chrome deliver it apart from the input queues:
//! the press after a view gets the focus reaches a page already focused.
//! A focus change also waits for the page's acknowledgement of the one
//! before it: the engine sets the view's focused state, and a loss and a
//! gain set in one turn of the engine's loop merge into no change (WPE
//! WebKit 2.48 then gives the page neither window event, after the page
//! script has already blurred the focused element for the loss).
//!
//! Pure and compiled everywhere (its tests run on every system); the
//! engines call [`InputQueue::next`] after each push, each acknowledgement
//! and when [`InputQueue::deadline`] passes.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

/// How long an event of another family waits for the acknowledgements of
/// the last family before it goes anyway.
pub const ACK_WAIT: Duration = Duration::from_millis(1000);

/// The families whose order WebKit does not keep among each other.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Family {
    Mouse,
    Key,
    Wheel,
    /// The view's focus changes (`InputKind::Focus`, `InputKind::Blur`).
    Focus,
}

/// The discrete events the page acknowledges.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ack {
    MouseDown,
    MouseUp,
    KeyDown,
    KeyUp,
    Wheel,
    /// The window's own `focus` (target the window).
    Focus,
    /// The window's own `blur`.
    Blur,
}

const KINDS: [Ack; 7] = [Ack::MouseDown, Ack::MouseUp, Ack::KeyDown, Ack::KeyUp, Ack::Wheel, Ack::Focus, Ack::Blur];

impl Ack {
    /// The page script's name of the event (`k` of an `iack` message).
    pub fn parse(k: &str) -> Option<Ack> {
        Some(match k {
            "mousedown" => Ack::MouseDown,
            "mouseup" => Ack::MouseUp,
            "keydown" => Ack::KeyDown,
            "keyup" => Ack::KeyUp,
            "wheel" => Ack::Wheel,
            "focus" => Ack::Focus,
            "blur" => Ack::Blur,
            _ => return None,
        })
    }

    fn index(self) -> usize {
        match self {
            Ack::MouseDown => 0,
            Ack::MouseUp => 1,
            Ack::KeyDown => 2,
            Ack::KeyUp => 3,
            Ack::Wheel => 4,
            Ack::Focus => 5,
            Ack::Blur => 6,
        }
    }

    pub fn family(self) -> Family {
        match self {
            Ack::MouseDown | Ack::MouseUp => Family::Mouse,
            Ack::KeyDown | Ack::KeyUp => Family::Key,
            Ack::Wheel => Family::Wheel,
            Ack::Focus | Ack::Blur => Family::Focus,
        }
    }
}

/// One view's events in the order they were given, released in an order
/// the page sees as the same.
pub struct InputQueue<E> {
    pending: VecDeque<(E, Family, Option<Ack>)>,
    /// The family of the event released last.
    last: Option<Family>,
    /// Per kind: released, and acknowledged by the page (never above
    /// released: an acknowledgement nothing waits for is dropped).
    sent: [u64; 7],
    acked: [u64; 7],
    /// When the event at the front began to wait for a family switch.
    waiting_since: Option<Instant>,
    /// How many waits ended by [`ACK_WAIT`] rather than by the page.
    bound_hits: u64,
}

impl<E> Default for InputQueue<E> {
    fn default() -> Self {
        InputQueue::new()
    }
}

impl<E> InputQueue<E> {
    pub fn new() -> InputQueue<E> {
        InputQueue { pending: VecDeque::new(), last: None, sent: [0; 7], acked: [0; 7], waiting_since: None, bound_hits: 0 }
    }

    /// Queue `ev` of `family`; `ack` is the kind the page acknowledges for
    /// it (`None` for a move).
    pub fn push(&mut self, ev: E, family: Family, ack: Option<Ack>) {
        self.pending.push_back((ev, family, ack));
    }

    /// The page acknowledged one event of kind `k`.
    pub fn on_ack(&mut self, k: Ack) {
        let i = k.index();
        if self.acked[i] < self.sent[i] {
            self.acked[i] += 1;
        }
    }

    fn family_acked(&self, f: Family) -> bool {
        KINDS.iter().filter(|k| k.family() == f).all(|k| self.acked[k.index()] >= self.sent[k.index()])
    }

    /// The next event that may go now, taken out of the queue; `None` when
    /// the queue is empty or its front waits for acknowledgements (until
    /// [`InputQueue::deadline`]).
    pub fn next(&mut self, now: Instant) -> Option<E> {
        let &(_, family, _) = self.pending.front()?;
        if let Some(last) = self.last {
            // A focus change waits for the one before it, too.
            if (last != family || family == Family::Focus) && !self.family_acked(last) {
                let since = *self.waiting_since.get_or_insert(now);
                if now < since + ACK_WAIT {
                    return None;
                }
                // The page did not acknowledge everything in time (an event
                // it never got): forget what is missing, so later waits ask
                // only for what is sent after this.
                self.bound_hits += 1;
                for k in KINDS.iter().filter(|k| k.family() == last) {
                    self.acked[k.index()] = self.sent[k.index()];
                }
            }
        }
        self.waiting_since = None;
        let (ev, family, ack) = self.pending.pop_front().expect("checked above");
        if let Some(k) = ack {
            self.sent[k.index()] += 1;
        }
        self.last = Some(family);
        Some(ev)
    }

    /// When the front's wait ends by [`ACK_WAIT`], if it waits.
    pub fn deadline(&self) -> Option<Instant> {
        if self.pending.is_empty() {
            return None;
        }
        self.waiting_since.map(|t| t + ACK_WAIT)
    }

    /// How many waits ended by [`ACK_WAIT`].
    pub fn bound_hits(&self) -> u64 {
        self.bound_hits
    }
}

/// The X keysym of a named key (the `key` of a keydown, as the DOM names
/// it), shared by WebKitGTK (GDK keyvals are X keysyms) and WPE (its key
/// codes are xkbcommon's, the same numbers). A single character is not
/// named here: the engines turn it into a keysym with their own Unicode
/// mapping. `None` for a name this table does not know.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn named_keysym(key: &str) -> Option<u32> {
    Some(match key {
        "Enter" => 0xff0d,
        "Tab" => 0xff09,
        "Backspace" => 0xff08,
        "Escape" => 0xff1b,
        "Delete" => 0xffff,
        "Insert" => 0xff63,
        "Home" => 0xff50,
        "End" => 0xff57,
        "PageUp" => 0xff55,
        "PageDown" => 0xff56,
        "ArrowLeft" => 0xff51,
        "ArrowUp" => 0xff52,
        "ArrowRight" => 0xff53,
        "ArrowDown" => 0xff54,
        "Shift" => 0xffe1,
        "Control" => 0xffe3,
        "Alt" => 0xffe9,
        "Meta" => 0xffe7,
        "CapsLock" => 0xffe5,
        "ContextMenu" => 0xff67,
        "Spacebar" => 0x20,
        f if f.len() >= 2 && f.len() <= 3 && f.starts_with('F') => {
            let n: u32 = f[1..].parse().ok()?;
            if !(1..=12).contains(&n) {
                return None;
            }
            0xffbe + n - 1
        }
        _ => return None,
    })
}

/// The character a keydown types, when its `key` is one character (or
/// the keysym table has none for it).
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn key_char(key: &str) -> Option<char> {
    let mut it = key.chars();
    let c = it.next()?;
    it.next().is_none().then_some(c)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn drain(q: &mut InputQueue<&'static str>, now: Instant) -> Vec<&'static str> {
        let mut out = Vec::new();
        while let Some(e) = q.next(now) {
            out.push(e);
        }
        out
    }

    fn md(q: &mut InputQueue<&'static str>, name: &'static str) {
        q.push(name, Family::Mouse, Some(Ack::MouseDown));
    }

    fn mu(q: &mut InputQueue<&'static str>, name: &'static str) {
        q.push(name, Family::Mouse, Some(Ack::MouseUp));
    }

    fn kd(q: &mut InputQueue<&'static str>, name: &'static str) {
        q.push(name, Family::Key, Some(Ack::KeyDown));
    }

    fn ku(q: &mut InputQueue<&'static str>, name: &'static str) {
        q.push(name, Family::Key, Some(Ack::KeyUp));
    }

    #[test]
    fn events_of_one_family_go_at_once() {
        let t = Instant::now();
        let mut q = InputQueue::new();
        md(&mut q, "down");
        q.push("move", Family::Mouse, None);
        mu(&mut q, "up");
        md(&mut q, "down2");
        assert_eq!(drain(&mut q, t), ["down", "move", "up", "down2"]);
        assert_eq!(q.next(t), None, "nothing is left");
        assert_eq!(q.deadline(), None);
        kd(&mut q, "a");
        // The first event of another family waits, the key family's own do
        // not once it went.
        assert_eq!(drain(&mut q, t), Vec::<&str>::new());
        for k in [Ack::MouseDown, Ack::MouseUp, Ack::MouseDown] {
            q.on_ack(k);
        }
        ku(&mut q, "a up");
        kd(&mut q, "b");
        assert_eq!(drain(&mut q, t), ["a", "a up", "b"]);
        assert_eq!(q.bound_hits(), 0);
    }

    #[test]
    fn a_family_switch_waits_for_every_acknowledgement() {
        let t = Instant::now();
        let mut q = InputQueue::new();
        md(&mut q, "down");
        mu(&mut q, "up");
        kd(&mut q, "a");
        q.push("wheel", Family::Wheel, Some(Ack::Wheel));
        assert_eq!(drain(&mut q, t), ["down", "up"]);
        assert_eq!(q.deadline(), Some(t + ACK_WAIT), "the key waits for the mouse family");
        // An acknowledgement of another family does not count.
        q.on_ack(Ack::KeyDown);
        assert_eq!(q.next(t), None);
        q.on_ack(Ack::MouseDown);
        assert_eq!(q.next(t), None, "the mouseup is not acknowledged yet");
        q.on_ack(Ack::MouseUp);
        assert_eq!(q.next(t), Some("a"));
        assert_eq!(q.next(t), None, "the wheel waits for the keydown");
        q.on_ack(Ack::KeyDown);
        assert_eq!(q.next(t), Some("wheel"));
        md(&mut q, "down2");
        assert_eq!(q.next(t), None, "back to the mouse: the wheel's acknowledgement first");
        q.on_ack(Ack::Wheel);
        assert_eq!(q.next(t), Some("down2"));
        assert_eq!(q.bound_hits(), 0);
    }

    #[test]
    fn a_wait_ends_after_the_bound() {
        let t = Instant::now();
        let mut q = InputQueue::new();
        md(&mut q, "down");
        kd(&mut q, "a");
        assert_eq!(q.next(t), Some("down"));
        assert_eq!(q.next(t + Duration::from_millis(10)), None);
        // The wait began at the first refused try.
        let began = t + Duration::from_millis(10);
        assert_eq!(q.deadline(), Some(began + ACK_WAIT));
        assert_eq!(q.next(began + ACK_WAIT - Duration::from_millis(1)), None);
        assert_eq!(q.next(began + ACK_WAIT), Some("a"));
        assert_eq!(q.bound_hits(), 1);
        assert_eq!(q.deadline(), None);
        // The lost mousedown is forgotten: switching back to the mouse waits
        // only for the keydown, and the next switch only for what follows.
        md(&mut q, "down2");
        let t2 = began + ACK_WAIT;
        assert_eq!(q.next(t2), None);
        q.on_ack(Ack::KeyDown);
        assert_eq!(q.next(t2), Some("down2"));
        kd(&mut q, "b");
        assert_eq!(q.next(t2), None);
        q.on_ack(Ack::MouseDown);
        assert_eq!(q.next(t2), Some("b"), "one acknowledgement for the one mousedown sent since");
        assert_eq!(q.bound_hits(), 1);
    }

    #[test]
    fn moves_are_never_counted() {
        let t = Instant::now();
        let mut q = InputQueue::new();
        q.push("move", Family::Mouse, None);
        kd(&mut q, "a");
        assert_eq!(drain(&mut q, t), ["move", "a"], "a move needs no acknowledgement");
        q.on_ack(Ack::KeyDown);
        md(&mut q, "down");
        q.push("move2", Family::Mouse, None);
        q.push("move3", Family::Mouse, None);
        kd(&mut q, "b");
        assert_eq!(drain(&mut q, t), ["down", "move2", "move3"]);
        q.on_ack(Ack::MouseDown);
        assert_eq!(q.next(t), Some("b"), "the moves after the mousedown are not waited for");
    }

    #[test]
    fn acknowledgements_nothing_waits_for_are_dropped() {
        let t = Instant::now();
        let mut q = InputQueue::new();
        // Acknowledgements before anything was sent (a page posting its
        // own) never let a later switch go early.
        q.on_ack(Ack::MouseDown);
        q.on_ack(Ack::MouseDown);
        md(&mut q, "down");
        kd(&mut q, "a");
        assert_eq!(q.next(t), Some("down"));
        assert_eq!(q.next(t), None);
        q.on_ack(Ack::MouseDown);
        assert_eq!(q.next(t), Some("a"));
        assert_eq!(Ack::parse("mouseup"), Some(Ack::MouseUp));
        assert_eq!(Ack::parse("wheel").map(Ack::family), Some(Family::Wheel));
        assert_eq!(Ack::parse("click"), None);
    }

    /// A focus change is a family of its own: it goes after the click
    /// before it is acknowledged (both its events), and the key after it
    /// waits for the page's acknowledgement of the change.
    #[test]
    fn a_focus_change_waits_for_the_last_family_and_is_acknowledged() {
        let t = Instant::now();
        let (focus, blur) = (Ack::parse("focus").expect("a focus acknowledgement"), Ack::parse("blur").expect("a blur acknowledgement"));
        let family = blur.family();
        assert_eq!(focus.family(), family, "focus and blur are one family");
        assert!(![Family::Mouse, Family::Key, Family::Wheel].contains(&family), "a family of its own: {family:?}");
        let mut q = InputQueue::new();
        md(&mut q, "down");
        mu(&mut q, "up");
        q.push("blur", family, Some(blur));
        kd(&mut q, "a");
        assert_eq!(drain(&mut q, t), ["down", "up"]);
        q.on_ack(Ack::MouseDown);
        assert_eq!(q.next(t), None, "the change waits for the mouseup too");
        q.on_ack(Ack::MouseUp);
        assert_eq!(q.next(t), Some("blur"));
        assert_eq!(q.next(t), None, "the key waits for the change");
        q.on_ack(Ack::KeyDown);
        q.on_ack(focus);
        assert_eq!(q.next(t), None, "only the blur's own acknowledgement counts");
        q.on_ack(blur);
        assert_eq!(q.next(t), Some("a"));
        // A regain and a loss back to back: the loss waits for the regain's
        // acknowledgement, a press after them for the loss's.
        q.on_ack(Ack::KeyDown);
        q.push("focus", family, Some(focus));
        q.push("blur2", family, Some(blur));
        md(&mut q, "down2");
        assert_eq!(drain(&mut q, t), ["focus"]);
        q.on_ack(focus);
        assert_eq!(q.next(t), Some("blur2"));
        assert_eq!(q.next(t), None, "the press waits for the second change");
        q.on_ack(blur);
        assert_eq!(q.next(t), Some("down2"));
        assert_eq!(q.bound_hits(), 0);
    }

    /// A view's loss and gain of the focus never go in one turn: the
    /// engine sets its focused state, and two changes set back to back
    /// merge into none. The gain waits for the page's acknowledgement of
    /// the loss (the window's blur), or for the bound when none comes.
    #[test]
    fn a_focus_change_waits_for_the_one_before_it() {
        let t = Instant::now();
        let (focus, blur) = (Ack::Focus, Ack::Blur);
        let mut q = InputQueue::new();
        q.push("blur", Family::Focus, Some(blur));
        q.push("focus", Family::Focus, Some(focus));
        kd(&mut q, "a");
        assert_eq!(drain(&mut q, t), ["blur"], "the gain waits for the loss's acknowledgement");
        assert_eq!(q.deadline(), Some(t + ACK_WAIT));
        q.on_ack(focus);
        assert_eq!(q.next(t), None, "a focus acknowledgement does not stand for the blur's");
        q.on_ack(blur);
        assert_eq!(q.next(t), Some("focus"));
        assert_eq!(q.next(t), None, "the key waits for the gain");
        q.on_ack(focus);
        assert_eq!(q.next(t), Some("a"));
        // With no acknowledgement the gain goes at the bound, never in the
        // loss's turn.
        q.on_ack(Ack::KeyDown);
        q.push("blur2", Family::Focus, Some(blur));
        q.push("focus2", Family::Focus, Some(focus));
        assert_eq!(drain(&mut q, t), ["blur2"]);
        assert_eq!(q.next(t + ACK_WAIT - Duration::from_millis(1)), None);
        assert_eq!(q.next(t + ACK_WAIT), Some("focus2"));
        assert_eq!(q.bound_hits(), 1);
    }

    #[test]
    fn named_keys_are_x_keysyms() {
        assert_eq!(named_keysym("Enter"), Some(0xff0d));
        assert_eq!(named_keysym("ArrowLeft"), Some(0xff51));
        assert_eq!(named_keysym("F1"), Some(0xffbe));
        assert_eq!(named_keysym("F12"), Some(0xffc9));
        assert_eq!(named_keysym("F13"), None);
        assert_eq!(named_keysym("a"), None, "characters are the engines' own mapping");
        assert_eq!(key_char("a"), Some('a'));
        assert_eq!(key_char("\u{e9}"), Some('\u{e9}'));
        assert_eq!(key_char("Enter"), None);
        assert_eq!(key_char(""), None);
    }
}
