//! A bound on how much work one SVG may make the parser do.
//!
//! An SVG can make the converter recurse without limit (a mask that uses a
//! mask that uses a mask, a pattern in a pattern, a marker, a filter image),
//! and a few kilobytes can make it, or the walks over the finished tree,
//! visit the same element exponentially often (every mask using the next one
//! twice). Every recursion and every walk reports to this guard: past
//! `MAX_STEPS` visits or `MAX_DEPTH` levels the work stops and `convert_doc`
//! answers `Error::TooComplex`.
//!
//! The state lives in the thread, because the trees of SVG pictures inside an
//! SVG are converted in the middle of the outer one, on the same thread, and
//! share its budget of steps and its depth; a picture that goes over a limit
//! on its own is left out, the SVG around it is not.

use std::cell::Cell;
use std::sync::OnceLock;

thread_local! {
    /// The HTML of a `foreignObject` read on this thread held something its layout does not model.
    static BEYOND: Cell<bool> = const { Cell::new(false) };
}

/// The HTML of a `foreignObject` held something `parser::foreign` does not lay out as a browser does (a
/// table, a picture, an inline SVG, a float).
pub(crate) fn note_beyond() {
    BEYOND.with(|b| b.set(true));
}

/// Whether any `foreignObject` read on this thread since the last call held something its layout does not
/// model, and the note starts afresh. The host asks after a drawing, to hand it to a browser engine.
pub fn take_beyond() -> bool {
    BEYOND.with(|b| b.replace(false))
}

/// The most visits one SVG may take, its pictures included.
pub(crate) const MAX_STEPS: u64 = 2_000_000;
/// The most heap the parser and the converter may grow by for one SVG, its
/// pictures included (512 MiB), when the host reports its heap: see
/// [`set_heap_probe`].
pub(crate) const MAX_HEAP: isize = 512 << 20;
/// The heap is looked at once in this many steps.
const HEAP_EVERY: u64 = 128;
/// The most selector tests one SVG's style sheet may make (rules times
/// elements, 25 ns each: a few seconds): a few thousand rules over a few
/// thousand elements is a drawing, a hundred thousand of each is not.
pub(crate) const MAX_CSS_TESTS: u64 = 100_000_000;
/// The most rules the style sheets of one SVG may hold (counted by their
/// opening braces): parsing a style sheet takes time that grows with the
/// square of its rules (a second for ten thousand, a minute for sixty
/// thousand), and real files have tens.
pub(crate) const MAX_CSS_RULES: u64 = 10_000;
/// The deepest the converter may recurse: elements inside elements, and
/// links of masks and clip paths into one another.
pub(crate) const MAX_DEPTH: u32 = 512;

#[derive(Clone, Copy, Default)]
struct State {
    steps: u64,
    depth: u32,
    over: bool,
    /// The heap of the host when the outermost tree began.
    base: isize,
    /// Selector tests made by the style sheets so far.
    css: u64,
    /// Rules the style sheets hold so far.
    rules: u64,
    /// A limit of the style sheets was reached.
    css_hit: bool,
    /// The limit of the heap was reached.
    heap_hit: bool,
    /// Trees being converted on this thread (a picture inside an SVG is one more).
    nest: u32,
}

thread_local! {
    static STATE: Cell<State> = const { Cell::new(State { steps: 0, depth: 0, over: false, base: 0, css: 0, rules: 0, css_hit: false, heap_hit: false, nest: 0 }) };
}

static HEAP: OnceLock<fn() -> isize> = OnceLock::new();

/// The host tells how many bytes its heap holds in the calling thread (net
/// allocation, a number that may be negative): the guard then also stops a
/// parse or conversion whose result grows past [`MAX_HEAP`], which the count
/// of steps alone cannot say (a step may make a kilobyte or a byte). Set
/// once; without it only the steps and the depth are bounded.
pub fn set_heap_probe(f: fn() -> isize) {
    let _ = HEAP.set(f);
}

/// The heap now, as the host reports it (0 when it does not).
pub fn heap_now() -> isize {
    HEAP.get().map(|f| f()).unwrap_or(0)
}

/// One tree's conversion: made by `begin`, ends when dropped.
pub(crate) struct Scope {
    /// The `over`, the style sheet flag and the heap flag of the tree around this one.
    saved_over: bool,
    saved_css_hit: bool,
    saved_heap_hit: bool,
}

/// Start converting a tree. The outermost one starts with a fresh budget;
/// one nested in it continues the budget of the tree that holds it.
pub(crate) fn begin() -> Scope {
    STATE.with(|c| {
        let mut s = c.get();
        if s.nest == 0 {
            s = State::default();
            s.base = heap_now();
        }
        let (saved_over, saved_css_hit, saved_heap_hit) = (s.over, s.css_hit, s.heap_hit);
        s.over = false;
        s.css_hit = false;
        s.heap_hit = false;
        s.nest += 1;
        c.set(s);
        Scope { saved_over, saved_css_hit, saved_heap_hit }
    })
}

impl Scope {
    /// Whether this tree went over a limit.
    pub(crate) fn over(&self) -> bool {
        STATE.with(|c| c.get().over)
    }
}

impl Drop for Scope {
    fn drop(&mut self) {
        STATE.with(|c| {
            let mut s = c.get();
            s.nest = s.nest.saturating_sub(1);
            if s.nest == 0 {
                // nothing is left behind for the next tree of this thread
                s = State::default();
            } else {
                // a limit on the steps is the whole SVG's; one on the depth is the picture's own
                s.over = self.saved_over || s.steps >= MAX_STEPS;
                s.css_hit = self.saved_css_hit;
                s.heap_hit = self.saved_heap_hit;
            }
            c.set(s);
        });
    }
}

/// One more visit, one level deeper. False when a limit is reached: the
/// caller then returns without calling `leave`.
#[inline]
pub(crate) fn enter() -> bool {
    STATE.with(|c| {
        let mut s = c.get();
        if s.over {
            return false;
        }
        if s.steps >= MAX_STEPS || s.depth >= MAX_DEPTH || heap_over(&mut s) {
            s.over = true;
            c.set(s);
            return false;
        }
        s.steps += 1;
        s.depth += 1;
        c.set(s);
        true
    })
}

#[inline]
pub(crate) fn leave() {
    STATE.with(|c| {
        let mut s = c.get();
        s.depth = s.depth.saturating_sub(1);
        c.set(s);
    });
}

/// One visit of a walk over a finished tree. False when the budget is spent:
/// the walk stops (its result is dropped, the conversion answers an error).
#[inline]
pub(crate) fn tick() -> bool {
    STATE.with(|c| {
        let mut s = c.get();
        if s.over {
            return false;
        }
        if s.steps >= MAX_STEPS || heap_over(&mut s) {
            s.over = true;
            c.set(s);
            return false;
        }
        s.steps += 1;
        c.set(s);
        true
    })
}

/// `n` selector tests are about to be made for one element. False when the
/// budget for them is spent.
#[inline]
pub(crate) fn charge_css(n: u64) -> bool {
    STATE.with(|c| {
        let mut s = c.get();
        if s.over {
            return false;
        }
        s.css = s.css.saturating_add(n);
        if s.css > MAX_CSS_TESTS {
            s.over = true;
            s.css_hit = true;
            c.set(s);
            return false;
        }
        c.set(s);
        true
    })
}

/// Whether the heap, looked at once in `HEAP_EVERY` steps, grew past the limit
/// since the outermost tree began.
#[inline]
fn heap_over(s: &mut State) -> bool {
    if s.steps % HEAP_EVERY == 0 && HEAP.get().is_some_and(|f| f() - s.base > MAX_HEAP) {
        s.heap_hit = true;
        return true;
    }
    false
}

/// `n` more rules are about to be parsed. False when the style sheets of the
/// SVG would hold too many: they are then left unparsed.
pub(crate) fn charge_rules(n: u64) -> bool {
    STATE.with(|c| {
        let mut s = c.get();
        s.rules = s.rules.saturating_add(n);
        if s.rules > MAX_CSS_RULES {
            s.over = true;
            s.css_hit = true;
            c.set(s);
            return false;
        }
        c.set(s);
        true
    })
}

/// Whether a limit of the style sheets was reached.
pub(crate) fn css_spent() -> bool {
    STATE.with(|c| c.get().css_hit)
}

/// The error of a tree that went over a limit of this guard.
pub(crate) fn over_error() -> super::Error {
    if STATE.with(|c| c.get().heap_hit) {
        super::Error::TooLarge
    } else {
        super::Error::TooComplex
    }
}
