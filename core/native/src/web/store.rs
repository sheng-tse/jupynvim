//! The frame store: every frame the library holds, and the frame cache.
//!
//! One LRU by bytes. Static frames (render replies, captures) are
//! evicted oldest first as soon as their bytes pass the budget
//! (`cache_bytes`). The latest frame of each open live view is pinned:
//! it is out of the LRU and never evicted while its view is open, and it
//! comes on top of the budget, so the store holds at most the budget plus
//! the pinned frames. A frame is pinned as it is stored, so even one
//! larger than the whole budget (or any frame with a budget of 0) stays
//! while its view is open.
//!
//! A live frame its view's newer frame replaced (superseded) leaves the
//! store as soon as no completion names it any more: at once when none
//! does, else once that completion is handled. It never goes back into the
//! LRU, so an animating view never pushes the static renders out of the
//! cache: only its own view could ask for it, and that view has a newer
//! frame. A consumer that needs a live frame later keeps it from its
//! callback. A frame that is a cache entry stays in the LRU when replaced,
//! and a closed or lost view's last frame is not superseded: it joins the
//! LRU like any static frame.
//!
//! A frame a completion names (a reply's frame, a cache hit's) is held
//! until the caller has handled that completion: the pool counts
//! completions handed out, and one counts as handled once the caller
//! polls again (see `PoolHandle::handled`). A held frame is out of the
//! LRU but takes its room in the budget, so the budget still bounds the
//! store unless the held frames alone pass it; it goes back into the LRU
//! (as its youngest) at the first eviction point after its completion
//! was handled. So a frame a reply names can always be fetched while the
//! reply is handled, whatever the budget, and later replies never evict
//! it first.
//!
//! A frame is handed out as an `Arc`, so evicting it never takes memory
//! from a caller that holds it (its mapping goes with the last
//! reference). Evicted frames are kept in a list until the owner takes
//! them (`take_dropped`), so the unmapping happens outside the owner's
//! locks.
//!
//! The cache maps a request's 128-bit key to the frame of its reply and
//! the reply's head; an entry goes with its frame.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Arc;

use super::shm::ShmMap;

/// One frame: RGBA, straight alpha, sRGB, `stride` = `width` x 4 bytes a
/// row (or a PNG of such pixels, `png`), in a read-only shared memory
/// mapping.
pub struct Frame {
    pub id: u64,
    /// The live view it belongs to, or 0.
    pub view: u64,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    /// A PNG (a render asked with `format` `png`): `stride` is its length
    /// and [`Frame::pixels`] its bytes.
    pub png: bool,
    pub map: ShmMap,
}

impl Frame {
    /// The pixels, `height` x `stride` bytes, read in place; for a `png`
    /// frame, the PNG's `stride` bytes.
    pub fn pixels(&self) -> &[u8] {
        self.map.as_slice()
    }

    /// The bytes the frame takes.
    pub fn bytes(&self) -> usize {
        self.map.len()
    }
}

impl std::fmt::Debug for Frame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Frame {} ({}x{}{}, view {})", self.id, self.width, self.height, if self.png { " png" } else { "" }, self.view)
    }
}

/// What makes a frame a cache entry: the request's key, the reply head to
/// answer with, and the request's head and body lengths (a hit must match
/// them too).
pub struct CacheInfo {
    pub key: [u64; 2],
    pub reply: Vec<u8>,
    pub head_len: usize,
    pub body_len: usize,
}

struct Entry {
    frame: Arc<Frame>,
    /// Its place in the LRU; meaningless while pinned or held.
    tick: u64,
    /// The view whose latest frame it is, while that view is open.
    pinned_by: Option<u64>,
    /// The place of the latest completion that names it, until that is
    /// handled (0: none).
    hold: u64,
    key: Option<[u64; 2]>,
    /// A live frame its view's newer frame replaced: it leaves the store
    /// once no completion holds it, instead of joining the LRU.
    superseded: bool,
}

impl Entry {
    fn in_lru(&self) -> bool {
        self.pinned_by.is_none() && self.hold == 0
    }
}

struct Cached {
    frame: u64,
    reply: Vec<u8>,
    head_len: usize,
    body_len: usize,
}

/// Sizes, for the state and the tests.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Stats {
    pub bytes: usize,
    pub pinned_bytes: usize,
    /// Held and not pinned.
    pub held_bytes: usize,
    pub frames: usize,
    pub entries: usize,
    pub budget: usize,
}

pub struct Store {
    budget: usize,
    bytes: usize,
    pinned_bytes: usize,
    held_bytes: usize,
    tick: u64,
    next_id: u64,
    frames: HashMap<u64, Entry>,
    /// Frames neither pinned nor held, by last use: tick to frame id.
    lru: BTreeMap<u64, u64>,
    cache: HashMap<[u64; 2], Cached>,
    /// View to its pinned frame.
    pins: HashMap<u64, u64>,
    /// Held frames by the completion they wait for: (place, frame id).
    held: BTreeSet<(u64, u64)>,
    /// How many completions the caller has handled.
    handled: Box<dyn Fn() -> u64 + Send>,
    dropped: Vec<Arc<Frame>>,
}

impl Store {
    /// A store whose holds are never released (no completion counts as
    /// handled); the web client uses [`Store::with_handled`].
    pub fn new(budget: usize) -> Store {
        Store::with_handled(budget, || 0)
    }

    /// A store that asks `handled` how many completions the caller has
    /// handled (the pool's count) whenever it evicts.
    pub fn with_handled(budget: usize, handled: impl Fn() -> u64 + Send + 'static) -> Store {
        Store {
            budget,
            bytes: 0,
            pinned_bytes: 0,
            held_bytes: 0,
            tick: 0,
            next_id: 1,
            frames: HashMap::new(),
            lru: BTreeMap::new(),
            cache: HashMap::new(),
            pins: HashMap::new(),
            held: BTreeSet::new(),
            handled: Box::new(handled),
            dropped: Vec::new(),
        }
    }

    pub fn budget(&self) -> usize {
        self.budget
    }

    /// A new budget; evicts at once down to it.
    pub fn set_budget(&mut self, budget: usize) {
        self.budget = budget;
        self.evict();
    }

    fn next_tick(&mut self) -> u64 {
        self.tick += 1;
        self.tick
    }

    /// The id the next [`Store::insert`] gives, so a completion naming it
    /// can be posted (and its place known) before the frame is stored, all
    /// under the one lock of the store.
    pub fn next_id(&self) -> u64 {
        self.next_id
    }

    /// Store `f` under a new id (from 1, increasing), as a cache entry when
    /// `cache` is given (replacing an older entry of the same key), pinned
    /// as `pin`'s latest frame when given (see [`Store::pin`]), held until
    /// the completion at place `hold` is handled when given (see
    /// [`Store::hold`]), and evict down to the budget. A frame neither
    /// pinned nor held that is larger than the whole budget is evicted at
    /// once (and nothing else for it); its id is still used. A pinned or
    /// held one stays whatever its size.
    pub fn insert(&mut self, mut f: Frame, cache: Option<CacheInfo>, pin: Option<u64>, hold: Option<u64>) -> u64 {
        // Frames whose completions were handled leave their holds first, so
        // they are older than this one in the LRU.
        self.release_handled();
        let id = self.next_id;
        self.next_id += 1;
        f.id = id;
        let bytes = f.bytes();
        let hold = hold.filter(|&h| h > 0);
        if pin.is_none() && hold.is_none() && bytes > self.budget {
            self.dropped.push(Arc::new(f));
            // What the released holds put back into the LRU may pass it.
            self.evict();
            return id;
        }
        let tick = self.next_tick();
        let key = cache.map(|c| {
            if let Some(old) = self.cache.insert(c.key, Cached { frame: id, reply: c.reply, head_len: c.head_len, body_len: c.body_len }) {
                if let Some(e) = self.frames.get_mut(&old.frame) {
                    e.key = None;
                }
            }
            c.key
        });
        self.frames.insert(id, Entry { frame: Arc::new(f), tick, pinned_by: None, hold: 0, key, superseded: false });
        self.lru.insert(tick, id);
        self.bytes += bytes;
        // Before evicting, so the eviction never sees it.
        if let Some(h) = hold {
            self.hold_entry(id, h);
        }
        if let Some(view) = pin {
            self.pin_entry(view, id);
        }
        self.evict();
        id
    }

    /// Move a frame of the LRU to its young end.
    fn touch(&mut self, id: u64) {
        let tick = self.next_tick();
        if let Some(e) = self.frames.get_mut(&id) {
            if e.in_lru() {
                self.lru.remove(&e.tick);
                e.tick = tick;
                self.lru.insert(tick, id);
            }
        }
    }

    /// The frame `id`, touched; `None` when unknown or evicted.
    pub fn get(&mut self, id: u64) -> Option<Arc<Frame>> {
        let f = self.frames.get(&id)?.frame.clone();
        self.touch(id);
        Some(f)
    }

    /// The cache entry of `key` whose request had these lengths: its frame
    /// id (touched) and reply head.
    pub fn lookup(&mut self, key: &[u64; 2], head_len: usize, body_len: usize) -> Option<(u64, Vec<u8>)> {
        let c = self.cache.get(key)?;
        if c.head_len != head_len || c.body_len != body_len {
            return None;
        }
        let (id, reply) = (c.frame, c.reply.clone());
        self.touch(id);
        Some((id, reply))
    }

    /// Hold frame `id` until the completion at place `place` (from 1) is
    /// handled; a later place extends an earlier hold, an earlier one
    /// changes nothing. Holding evicts nothing. False when the frame is
    /// unknown.
    pub fn hold(&mut self, id: u64, place: u64) -> bool {
        self.hold_entry(id, place)
    }

    fn hold_entry(&mut self, id: u64, place: u64) -> bool {
        let Some(e) = self.frames.get_mut(&id) else { return false };
        if place <= e.hold {
            return true;
        }
        if e.hold != 0 {
            self.held.remove(&(e.hold, id));
        } else if e.pinned_by.is_none() {
            self.lru.remove(&e.tick);
            self.held_bytes += e.frame.bytes();
        }
        e.hold = place;
        self.held.insert((place, id));
        true
    }

    /// Frames whose completions are handled leave their holds: back into
    /// the LRU as its youngest (a pinned one stays pinned), or out of the
    /// store when superseded.
    fn release_handled(&mut self) {
        if self.held.is_empty() {
            return;
        }
        let handled = (self.handled)();
        while let Some(&(place, id)) = self.held.first() {
            if place > handled {
                break;
            }
            self.held.pop_first();
            let tick = self.next_tick();
            let mut gone = false;
            if let Some(e) = self.frames.get_mut(&id) {
                e.hold = 0;
                if e.pinned_by.is_none() {
                    self.held_bytes -= e.frame.bytes();
                    if e.superseded {
                        gone = true;
                    } else {
                        e.tick = tick;
                        self.lru.insert(tick, id);
                    }
                }
            }
            if gone {
                self.remove(id);
            }
        }
    }

    /// Pin frame `id` as `view`'s latest frame; the frame the view had
    /// pinned before is superseded: it leaves the store once no completion
    /// holds it (a cache entry instead becomes evictable). False when the
    /// frame is unknown.
    pub fn pin(&mut self, view: u64, id: u64) -> bool {
        let known = self.pin_entry(view, id);
        if known {
            self.evict();
        }
        known
    }

    /// [`Store::pin`] without the eviction.
    fn pin_entry(&mut self, view: u64, id: u64) -> bool {
        if !self.frames.contains_key(&id) {
            return false;
        }
        if self.pins.get(&view) == Some(&id) {
            return true;
        }
        if let Some(old) = self.pins.remove(&view) {
            // Replaced by the view's newer frame: only the view could ask
            // for it, so it goes once no completion names it. A cache entry
            // stays for its key.
            if let Some(e) = self.frames.get_mut(&old) {
                e.superseded = e.key.is_none();
            }
            self.release(old);
        }
        let e = self.frames.get_mut(&id).expect("checked above");
        // The view's latest now, whatever it was before.
        e.superseded = false;
        let bytes = e.frame.bytes();
        if let Some(other) = e.pinned_by.take() {
            // Pinned by another view until now: it moves.
            self.pins.remove(&other);
        } else {
            if e.hold != 0 {
                self.held_bytes -= bytes;
            } else {
                self.lru.remove(&e.tick);
            }
            self.pinned_bytes += bytes;
        }
        let e = self.frames.get_mut(&id).expect("checked above");
        e.pinned_by = Some(view);
        self.pins.insert(view, id);
        true
    }

    /// A pinned frame unpinned: held while its completion is not handled,
    /// else out of the store when superseded, or back into the LRU as its
    /// youngest.
    fn release(&mut self, id: u64) {
        let tick = self.next_tick();
        let mut gone = false;
        if let Some(e) = self.frames.get_mut(&id) {
            if e.pinned_by.take().is_some() {
                let bytes = e.frame.bytes();
                self.pinned_bytes -= bytes;
                if e.hold != 0 {
                    self.held_bytes += bytes;
                } else if e.superseded {
                    gone = true;
                } else {
                    e.tick = tick;
                    self.lru.insert(tick, id);
                }
            }
        }
        if gone {
            self.remove(id);
        }
    }

    /// `view` closed or lost: its frame becomes evictable (not superseded:
    /// it stays reachable until the budget takes it).
    pub fn unpin_view(&mut self, view: u64) {
        if let Some(id) = self.pins.remove(&view) {
            self.release(id);
        }
        self.evict();
    }

    /// Every view gone (the helper stopped or died).
    pub fn unpin_all(&mut self) {
        let views: Vec<u64> = self.pins.keys().copied().collect();
        for v in views {
            if let Some(id) = self.pins.remove(&v) {
                self.release(id);
            }
        }
        self.evict();
    }

    /// Release the handled holds, then evict the oldest frames of the LRU
    /// until the frames that are not pinned (held ones included) are within
    /// the budget, or only held ones are left.
    fn evict(&mut self) {
        self.release_handled();
        while self.bytes - self.pinned_bytes > self.budget {
            let Some((_, id)) = self.lru.pop_first() else { break };
            self.remove(id);
        }
    }

    /// Take frame `id` out of the store (it must not be in the LRU, pinned
    /// or held), into the list handed back for dropping.
    fn remove(&mut self, id: u64) {
        let Some(e) = self.frames.remove(&id) else { return };
        self.bytes -= e.frame.bytes();
        if let Some(k) = e.key {
            if self.cache.get(&k).is_some_and(|c| c.frame == id) {
                self.cache.remove(&k);
            }
        }
        self.dropped.push(e.frame);
    }

    /// The frames evicted since the last call, for the owner to drop
    /// outside its locks.
    pub fn take_dropped(&mut self) -> Vec<Arc<Frame>> {
        std::mem::take(&mut self.dropped)
    }

    pub fn stats(&self) -> Stats {
        Stats {
            bytes: self.bytes,
            pinned_bytes: self.pinned_bytes,
            held_bytes: self.held_bytes,
            frames: self.frames.len(),
            entries: self.cache.len(),
            budget: self.budget,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::web::shm;
    use std::sync::atomic::{AtomicU64, Ordering};

    /// A frame of `w` x `h` pixels, every byte `fill`.
    fn frame(view: u64, w: u32, h: u32, fill: u8) -> Frame {
        let mut m = shm::create((w * h * 4) as usize).unwrap();
        m.as_mut_slice().fill(fill);
        let (_fd, map) = m.freeze().unwrap();
        Frame { id: 0, view, width: w, height: h, stride: w * 4, png: false, map }
    }

    /// 5 x 5 pixels: 100 bytes.
    fn small(fill: u8) -> Frame {
        frame(0, 5, 5, fill)
    }

    fn key(n: u64) -> CacheInfo {
        CacheInfo { key: [n, !n], reply: format!("{{\"n\":{n}}}").into_bytes(), head_len: 10, body_len: 20 }
    }

    #[test]
    fn insert_get_touch() {
        let mut s = Store::new(1000);
        let a = s.insert(small(1), None, None, None);
        let b = s.insert(small(2), None, None, None);
        assert!(a > 0 && b > a, "ids from 1, increasing: {a} {b}");
        let fa = s.get(a).unwrap();
        assert_eq!(fa.id, a);
        assert_eq!(fa.pixels().len(), 100);
        assert!(fa.pixels().iter().all(|&x| x == 1));
        // a was touched after b: filling the budget evicts b first.
        for i in 0..8 {
            s.insert(small(10 + i), None, None, None);
        }
        assert_eq!(s.stats().bytes, 1000);
        assert!(s.get(b).is_some(), "at the budget nothing is evicted");
        assert!(s.get(a).is_some());
        // Touch order is now: the eight, b, a. One more evicts the first of the eight.
        let c = s.insert(small(30), None, None, None);
        assert_eq!(s.stats().frames, 10);
        assert!(s.get(a).is_some() && s.get(b).is_some() && s.get(c).is_some());
        assert_eq!(s.stats().bytes, 1000);
        assert_eq!(s.take_dropped().len(), 1, "one frame evicted, handed back for dropping");
        assert!(s.get(0).is_none() && s.get(9999).is_none());
    }

    #[test]
    fn evicts_oldest_unpinned_first() {
        let mut s = Store::new(200);
        let a = s.insert(small(1), None, None, None);
        let b = s.insert(small(2), None, None, None);
        let c = s.insert(small(3), None, None, None);
        assert!(s.get(a).is_none(), "the oldest went");
        assert!(s.get(b).is_some(), "b touched now");
        let d = s.insert(small(4), None, None, None);
        assert!(s.get(c).is_none(), "c was the oldest after b's touch");
        assert!(s.get(b).is_some() && s.get(d).is_some());
        // A held frame stays readable after its eviction.
        let held = s.get(b).unwrap();
        s.insert(small(5), None, None, None);
        s.insert(small(6), None, None, None);
        assert!(s.get(b).is_none());
        drop(s.take_dropped());
        assert!(held.pixels().iter().all(|&x| x == 2));
        // A frame larger than the whole budget does not stay.
        let big = s.insert(frame(0, 10, 10, 7), None, None, None);
        assert!(s.get(big).is_none());
        assert!(s.stats().bytes <= 200);
    }

    #[test]
    fn pinned_frame_survives_budget() {
        let mut s = Store::new(200);
        let f = s.insert(small(9), None, None, None);
        assert!(s.pin(7, f));
        for i in 0..10 {
            s.insert(small(i), None, None, None);
        }
        assert!(s.get(f).is_some(), "pinned");
        let st = s.stats();
        assert_eq!(st.pinned_bytes, 100);
        assert_eq!(st.bytes, 300, "the budget for unpinned frames plus the pinned one");
        // The view's newer frame takes the pin; the old one is evictable.
        let g = s.insert(frame(7, 5, 5, 1), None, None, None);
        assert!(s.pin(7, g));
        assert_eq!(s.stats().pinned_bytes, 100);
        for i in 0..3 {
            s.insert(small(20 + i), None, None, None);
        }
        assert!(s.get(f).is_none(), "unpinned by the newer frame, then evicted");
        assert!(s.get(g).is_some());
        // A closed view's frame becomes evictable.
        s.unpin_view(7);
        assert_eq!(s.stats().pinned_bytes, 0);
        for i in 0..3 {
            s.insert(small(30 + i), None, None, None);
        }
        assert!(s.get(g).is_none());
        assert!(!s.pin(8, 424242), "an unknown frame cannot be pinned");
        // Pins of several views; unpin_all frees them all.
        let p1 = s.insert(small(1), None, None, None);
        let p2 = s.insert(small(2), None, None, None);
        assert!(s.pin(1, p1) && s.pin(2, p2));
        assert_eq!(s.stats().pinned_bytes, 200);
        s.unpin_all();
        assert_eq!(s.stats().pinned_bytes, 0);
        assert!(s.stats().bytes <= 200);
    }

    #[test]
    fn a_frame_stored_pinned_stays_whatever_the_budget() {
        // A budget of 0 and one below a single frame: an open view's latest
        // frame stays all the same, and only it.
        for budget in [0usize, 50] {
            let mut s = Store::new(budget);
            let a = s.insert(frame(3, 5, 5, 1), None, Some(3), None);
            assert!(s.get(a).is_some(), "budget {budget}: the open view's frame stays");
            assert_eq!(s.stats().pinned_bytes, 100);
            assert_eq!(s.stats().bytes, 100);
            let plain = s.insert(small(2), None, None, None);
            assert!(s.get(plain).is_none(), "budget {budget}: an unpinned frame over the budget does not stay");
            assert!(s.get(a).is_some());
            // The view's next frame takes the pin; the old one goes at once.
            let b = s.insert(frame(3, 5, 5, 2), None, Some(3), None);
            assert!(s.get(a).is_none(), "budget {budget}: the replaced frame is evicted");
            assert!(s.get(b).unwrap().pixels().iter().all(|&x| x == 2));
            // Another view's frame is pinned beside it.
            let c = s.insert(frame(4, 5, 5, 3), None, Some(4), None);
            assert!(s.get(b).is_some() && s.get(c).is_some());
            assert_eq!(s.stats().pinned_bytes, 200);
            // Closed: evictable, and over the budget, so gone.
            s.unpin_view(3);
            assert!(s.get(b).is_none(), "budget {budget}: evictable after the close");
            assert!(s.get(c).is_some());
            s.unpin_all();
            assert!(s.get(c).is_none());
            assert_eq!(s.stats().bytes, 0);
            assert_eq!(s.stats().pinned_bytes, 0);
            assert_eq!(s.take_dropped().len(), 4);
        }
    }

    #[test]
    fn cache_entry_dropped_with_its_frame() {
        let mut s = Store::new(100);
        let a = s.insert(small(1), Some(key(1)), None, None);
        let (id, reply) = s.lookup(&[1, !1], 10, 20).unwrap();
        assert_eq!(id, a);
        assert_eq!(reply, b"{\"n\":1}");
        assert_eq!(s.stats().entries, 1);
        s.insert(small(2), None, None, None);
        assert!(s.get(a).is_none());
        assert!(s.lookup(&[1, !1], 10, 20).is_none(), "the entry went with its frame");
        assert_eq!(s.stats().entries, 0);
        // Two frames for one key: the newer owns the entry, and evicting
        // the older one keeps it.
        let mut s = Store::new(200);
        let c = s.insert(small(3), Some(key(2)), None, None);
        let d = s.insert(small(4), Some(key(2)), None, None);
        assert_eq!(s.lookup(&[2, !2], 10, 20).unwrap().0, d);
        assert_eq!(s.stats().entries, 1);
        s.insert(small(5), None, None, None);
        assert!(s.get(c).is_none());
        assert_eq!(s.lookup(&[2, !2], 10, 20).unwrap().0, d);
        // A lookup touches the frame.
        s.insert(small(6), None, None, None);
        assert!(s.get(d).is_some(), "touched by the lookup, so the plain frame went first");
    }

    #[test]
    fn lookup_checks_lengths() {
        let mut s = Store::new(1000);
        let a = s.insert(small(1), Some(key(3)), None, None);
        assert!(s.lookup(&[3, !3], 10, 21).is_none());
        assert!(s.lookup(&[3, !3], 11, 20).is_none());
        assert!(s.lookup(&[3, 3], 10, 20).is_none());
        assert!(s.lookup(&[4, !3], 10, 20).is_none());
        assert_eq!(s.lookup(&[3, !3], 10, 20).unwrap().0, a);
    }

    #[test]
    fn bytes_never_exceed_budget_plus_pinned() {
        let budget = 4000;
        let mut s = Store::new(budget);
        let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
        let mut next = || {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x
        };
        let mut live: Vec<u64> = Vec::new();
        let mut pins: HashMap<u64, u64> = HashMap::new();
        for _ in 0..600 {
            match next() % 10 {
                0..=5 => {
                    let w = 1 + (next() % 12) as u32;
                    let h = 1 + (next() % 12) as u32;
                    let k = if next() % 3 == 0 { Some(key(next() % 8)) } else { None };
                    live.push(s.insert(frame(0, w, h, 1), k, None, None));
                }
                6 => {
                    // A view's new latest frame, pinned as it is stored,
                    // whatever its size.
                    let view = 1 + next() % 4;
                    let w = 1 + (next() % 40) as u32;
                    let id = s.insert(frame(view, w, 30, 1), None, Some(view), None);
                    live.push(id);
                    pins.retain(|_, f| *f != id);
                    pins.insert(view, id);
                }
                7 => {
                    if let Some(&id) = live.get((next() as usize) % live.len().max(1)) {
                        let view = 1 + next() % 4;
                        if s.pin(view, id) {
                            pins.retain(|_, f| *f != id);
                            pins.insert(view, id);
                        }
                    }
                }
                8 => {
                    let view = 1 + next() % 4;
                    s.unpin_view(view);
                    pins.remove(&view);
                }
                _ => {
                    if let Some(&id) = live.get((next() as usize) % live.len().max(1)) {
                        let _ = s.get(id);
                    }
                }
            }
            drop(s.take_dropped());
            let st = s.stats();
            assert!(st.bytes <= budget + st.pinned_bytes, "{st:?}");
            assert!(st.bytes - st.pinned_bytes <= budget, "{st:?}");
            let pinned: usize = pins.values().map(|&id| s.get(id).expect("a pinned frame is never evicted").pixels().len()).sum();
            assert_eq!(pinned, st.pinned_bytes);
            assert!(st.entries <= st.frames);
        }
    }

    /// A store whose handled count the test moves by hand.
    fn with_count(budget: usize) -> (Store, Arc<AtomicU64>) {
        let handled = Arc::new(AtomicU64::new(0));
        let h = handled.clone();
        (Store::with_handled(budget, move || h.load(Ordering::SeqCst)), handled)
    }

    #[test]
    fn a_frame_named_by_a_completion_stays_until_it_is_handled() {
        for budget in [0usize, 450] {
            let (mut s, handled) = with_count(budget);
            // Named by completions 1 and 2: kept whatever the budget, and
            // within it, so of the rest only what fits beside them stays.
            let a = s.insert(small(1), None, None, Some(1));
            let b = s.insert(small(2), Some(key(1)), None, Some(2));
            for i in 0..5 {
                s.insert(small(10 + i), None, None, None);
            }
            assert!(s.get(a).is_some() && s.get(b).is_some(), "budget {budget}: both held");
            let st = s.stats();
            assert_eq!(st.held_bytes, 200, "{st:?}");
            assert_eq!(st.bytes, if budget == 0 { 200 } else { 400 }, "{st:?}");
            // Completion 1 handled: frame a goes back into the LRU when the
            // store next evicts (as its youngest), b stays held.
            handled.store(1, Ordering::SeqCst);
            assert!(s.get(a).is_some(), "budget {budget}: released only when the store next evicts");
            s.insert(small(20), None, None, None);
            assert_eq!(s.get(a).is_some(), budget > 0, "budget {budget}: a is an ordinary frame now");
            assert!(s.get(b).is_some(), "budget {budget}: b still held");
            assert_eq!(s.stats().held_bytes, 100);
            assert!(s.stats().bytes - s.stats().pinned_bytes <= budget.max(s.stats().held_bytes));
            // A cache hit's completion holds its frame again, longer.
            assert_eq!(s.lookup(&[1, !1], 10, 20).unwrap().0, b);
            assert!(s.hold(b, 5));
            assert!(s.hold(b, 3), "an earlier completion keeps the later hold");
            handled.store(4, Ordering::SeqCst);
            s.insert(small(21), None, None, None);
            assert!(s.get(b).is_some(), "budget {budget}: held by completion 5");
            handled.store(5, Ordering::SeqCst);
            s.insert(small(22), None, None, None);
            assert_eq!(s.stats().held_bytes, 0);
            if budget == 0 {
                assert!(s.get(b).is_none(), "handled, over the budget: gone");
                assert!(s.lookup(&[1, !1], 10, 20).is_none(), "its cache entry went with it");
                assert_eq!(s.stats().bytes, 0);
            }
            // A pinned frame a reply names: pinned while its view is open,
            // then held until that reply is handled.
            let p = s.insert(frame(3, 5, 5, 9), None, Some(3), Some(6));
            let st = s.stats();
            assert_eq!((st.pinned_bytes, st.held_bytes), (100, 0), "{st:?}");
            let q = s.insert(frame(3, 5, 5, 8), None, Some(3), None);
            assert!(s.get(p).is_some(), "budget {budget}: unpinned, its reply not handled yet");
            assert_eq!((s.stats().pinned_bytes, s.stats().held_bytes), (100, 100));
            handled.store(6, Ordering::SeqCst);
            s.unpin_view(3);
            // p was replaced by its view's newer frame: its reply handled,
            // it left the store. q, the closed view's last frame, is an
            // ordinary frame of the LRU.
            assert!(s.get(p).is_none(), "budget {budget}: replaced and handled, so gone");
            if budget == 0 {
                assert!(s.get(q).is_none(), "evictable and over the budget");
                assert_eq!(s.stats().bytes, 0);
            } else {
                assert!(s.get(q).is_some());
            }
            assert!(!s.hold(424242, 9), "an unknown frame cannot be held");
            assert!(s.stats().bytes - s.stats().pinned_bytes <= budget.max(s.stats().held_bytes));
        }
    }

    #[test]
    fn held_frames_stay_until_handled_and_the_budget_bounds_the_rest() {
        let budget = 4000;
        let (mut s, handled) = with_count(budget);
        let mut x: u64 = 0x2545_f491_4f6c_dd1d;
        let mut next = || {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x
        };
        let mut seq = 0u64;
        let mut held: Vec<(u64, u64)> = Vec::new();
        let mut live: Vec<u64> = Vec::new();
        for _ in 0..800 {
            match next() % 10 {
                0..=4 => {
                    let w = 1 + (next() % 12) as u32;
                    let h = 1 + (next() % 12) as u32;
                    let k = if next() % 3 == 0 { Some(key(next() % 8)) } else { None };
                    let hold = (next() % 2 == 0).then(|| {
                        seq += 1;
                        seq
                    });
                    let pin = (next() % 5 == 0).then(|| 1 + next() % 3);
                    let id = s.insert(frame(0, w, h, 1), k, pin, hold);
                    if let Some(q) = hold {
                        held.push((q, id));
                    }
                    live.push(id);
                }
                5 => {
                    if let Some(&id) = live.get((next() as usize) % live.len().max(1)) {
                        seq += 1;
                        if s.hold(id, seq) {
                            held.push((seq, id));
                        }
                    }
                }
                6 => s.unpin_view(1 + next() % 3),
                7 | 8 => {
                    let now = handled.load(Ordering::SeqCst);
                    handled.store((now + next() % 4).min(seq), Ordering::SeqCst);
                }
                _ => {
                    if let Some(&id) = live.get((next() as usize) % live.len().max(1)) {
                        let _ = s.get(id);
                    }
                }
            }
            drop(s.take_dropped());
            let st = s.stats();
            assert!(st.bytes - st.pinned_bytes <= budget.max(st.held_bytes), "{st:?}");
            let now = handled.load(Ordering::SeqCst);
            for &(q, id) in &held {
                if q > now {
                    assert!(s.get(id).is_some(), "frame {id}, held by completion {q}, gone with {now} handled");
                }
            }
            assert!(st.entries <= st.frames);
        }
        // All handled: the next eviction point brings the store to the budget.
        handled.store(seq, Ordering::SeqCst);
        for v in 1..=3 {
            s.unpin_view(v);
        }
        let st = s.stats();
        assert_eq!((st.held_bytes, st.pinned_bytes), (0, 0), "{st:?}");
        assert!(st.bytes <= budget, "{st:?}");
    }

    #[test]
    fn a_new_budget_evicts_at_once() {
        let mut s = Store::new(1000);
        for i in 0..10 {
            s.insert(small(i), None, None, None);
        }
        s.set_budget(300);
        assert_eq!(s.stats().bytes, 300);
        assert_eq!(s.take_dropped().len(), 7);
        assert_eq!(s.budget(), 300);
    }

    #[test]
    fn a_superseded_live_frame_leaves_the_store() {
        let (mut s, handled) = with_count(10_000);
        // Replaced while no completion names it: gone at once, handed back
        // for dropping, and only the newer frame is stored.
        let a = s.insert(frame(9, 5, 5, 1), None, Some(9), None);
        drop(s.take_dropped());
        let b = s.insert(frame(9, 5, 5, 2), None, Some(9), None);
        assert!(s.get(a).is_none(), "the replaced live frame left the store");
        assert_eq!(s.take_dropped().len(), 1, "handed back for dropping outside the locks");
        let st = s.stats();
        assert_eq!((st.bytes, st.pinned_bytes, st.held_bytes, st.frames), (100, 100, 0, 1), "{st:?}");
        assert!(s.get(b).unwrap().pixels().iter().all(|&x| x == 2));
        // Replaced while the completion naming it is not handled: it stays
        // for that completion, then leaves instead of joining the LRU.
        let c = s.insert(frame(9, 5, 5, 3), None, Some(9), Some(1));
        let d = s.insert(frame(9, 5, 5, 4), None, Some(9), None);
        assert!(s.get(c).unwrap().pixels().iter().all(|&x| x == 3), "held by its completion");
        let st = s.stats();
        assert_eq!((st.pinned_bytes, st.held_bytes), (100, 100), "{st:?}");
        handled.store(1, Ordering::SeqCst);
        let plain = s.insert(small(5), None, None, None);
        assert!(s.get(c).is_none(), "handled and replaced: gone, not back in the LRU");
        let st = s.stats();
        assert_eq!((st.bytes, st.pinned_bytes, st.held_bytes, st.frames), (200, 100, 0, 2), "{st:?}");
        assert!(s.get(d).is_some() && s.get(plain).is_some());
        // A frame that is a cache entry is not a live frame that only its
        // view could use: replaced, it stays in the LRU for its key.
        let k = s.insert(frame(9, 5, 5, 6), Some(key(1)), Some(9), None);
        assert!(s.get(d).is_none(), "the keyless one before it left");
        let e = s.insert(frame(9, 5, 5, 7), None, Some(9), None);
        assert_eq!(s.lookup(&[1, !1], 10, 20).unwrap().0, k, "the keyed frame stays a hit");
        // A replaced frame still held, pinned again (by another view): it
        // is that view's latest now, so its close leaves it reachable.
        let f = s.insert(frame(9, 5, 5, 8), None, Some(9), Some(2));
        let g = s.insert(frame(9, 5, 5, 9), None, Some(9), None);
        assert!(s.pin(4, f), "a held replaced frame can be pinned again");
        handled.store(2, Ordering::SeqCst);
        s.unpin_view(4);
        assert!(s.get(f).is_some(), "the closed view's last frame stays reachable");
        assert!(s.get(e).is_none() && s.get(g).is_some());
        let st = s.stats();
        assert_eq!((st.pinned_bytes, st.held_bytes), (100, 0), "{st:?}");
    }

    #[test]
    fn a_cached_render_survives_an_animating_view() {
        // Room for three frames; one is a cached render. A view animates 50
        // frames, each pinned as it is stored: without completions, and
        // with each named by a completion handled before the next comes.
        for held in [false, true] {
            let budget = 300;
            let (mut s, handled) = with_count(budget);
            let r = s.insert(small(1), Some(key(1)), None, None);
            let mut last = 0;
            for i in 0..50u64 {
                if held {
                    handled.store(i, Ordering::SeqCst);
                }
                last = s.insert(frame(9, 5, 5, i as u8), None, Some(9), held.then_some(i + 1));
                drop(s.take_dropped());
                let st = s.stats();
                assert!(st.bytes <= budget + st.pinned_bytes, "held {held}, frame {i}: {st:?}");
            }
            assert_eq!(s.lookup(&[1, !1], 10, 20).map(|h| h.0), Some(r), "held {held}: the cached render still hits");
            let st = s.stats();
            assert_eq!(st.pinned_bytes, 100, "{st:?}");
            assert!(st.bytes <= 100 + st.pinned_bytes + st.held_bytes, "held {held}: only the render beside the live frames: {st:?}");
            assert!(s.get(last).is_some());
        }
    }

    #[test]
    fn a_closed_views_last_frame_stays_reachable() {
        for held in [false, true] {
            let (mut s, handled) = with_count(1000);
            s.insert(frame(9, 5, 5, 1), None, Some(9), held.then_some(1));
            let b = s.insert(frame(9, 5, 5, 2), None, Some(9), held.then_some(2));
            handled.store(2, Ordering::SeqCst);
            // Closed (or lost): its last frame is an ordinary frame of the
            // LRU, still reachable by id until the budget takes it.
            s.unpin_view(9);
            assert!(s.get(b).unwrap().pixels().iter().all(|&x| x == 2), "held {held}: the last one stays");
            let st = s.stats();
            assert_eq!((st.pinned_bytes, st.held_bytes), (0, 0), "{st:?}");
            // The helper stopped: every view's last frame stays as well.
            let c = s.insert(frame(5, 5, 5, 3), None, Some(5), held.then_some(3));
            let d = s.insert(frame(6, 5, 5, 4), None, Some(6), held.then_some(4));
            handled.store(4, Ordering::SeqCst);
            s.unpin_all();
            assert!(s.get(b).is_some() && s.get(c).is_some() && s.get(d).is_some(), "held {held}");
            // Then the budget rules as for any frame.
            for i in 0..10 {
                s.insert(small(10 + i), None, None, None);
            }
            assert!(s.get(b).is_none() && s.get(c).is_none() && s.get(d).is_none(), "held {held}");
            assert_eq!(s.stats().bytes, 1000);
        }
    }
}
