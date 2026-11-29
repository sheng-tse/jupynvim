//! RPC framing: the `<u32 big endian length><payload>` frames the backend
//! writes to Neovim, cut out of reads of any size in time proportional to
//! the bytes read (job range 0x0700 of the header is kept for it; the
//! framer is a handle and not a job, so it runs on the caller's thread).
//!
//! [`Frames`] holds the bytes that have arrived and the offset of the next
//! frame's header. `next` hands out the payload in place, a borrow of the
//! buffer that stays valid until the next `push` or `next`; the frame it
//! gave is dropped from the buffer only then. Dropped bytes stay in the
//! buffer until they are more than half of it, and one `copy_within` then
//! drops them all: what that moves is less than what was dropped since the
//! last time, so a byte is moved at most once however the reads are cut
//! (dropping after every frame moved the rest of the read once per frame,
//! and joining every read to one string copied the whole of it again).
//!
//! A frame still arriving costs nothing per read but the copy of that read:
//! its header is parsed when it is complete in the buffer, the buffer
//! grows once to its size (at most [`PRE_RESERVE`] ahead, so a header that
//! lies about its length does not take the memory of its claim), and `next`
//! looks no further until `push` has added bytes.
//!
//! A buffer that grew past [`SHRINK_ABOVE`] for a big frame is not given back
//! the moment it runs empty: it waits, as the process's one spare ([`Spare`]),
//! for the next big frame of any reader, which takes it instead of new memory.
//! Given back at once, it went to the system's allocator, and glibc hands the
//! next big buffer out as fresh pages at most frames: in an Ubuntu container,
//! 483 to 998 page faults for an 8 MB frame, at every frame or every other one
//! as what was freed before decides, for one reader and a new reader alike
//! (the ubuntu runner of the CI read an 8 MB frame in 3.4 times the Lua
//! reader's time). With the spare, none after the first. The buffer becomes
//! the spare as soon as its big frame is consumed (the bytes after the frame,
//! the start of the next ones, move to a small buffer of the reader's). The
//! spare is given back at the next frame that fits under the threshold
//! (traffic is back to normal), [`SPARE_IDLE`] after it was left, by a thread
//! of its own that waits for that moment whatever the reader does (nothing
//! calls a reader while the backend is quiet), and when the last reader goes;
//! a reader that goes while others stay leaves its big buffer as the spare.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

/// The most a header's claim is trusted to reserve ahead of the bytes that
/// came: a frame of the size of a multi-megabyte output grows the buffer
/// once, a garbled header (4 GiB) grows it as bytes arrive.
const PRE_RESERVE: usize = 64 << 20;

/// Capacity kept for the next frames when the buffer has run empty.
const KEEP: usize = 64 * 1024;

/// A buffer that held more than this and is empty again is kept as the
/// spare ([`Spare`]); one at most this big is cleared and kept by its reader.
const SHRINK_ABOVE: usize = 4 << 20;

/// How long the spare is kept after it was left before it is given back. A
/// reader is driven by the read callback of the backend's stdout: a frame
/// comes as a run of reads of 64 KiB one right after another, and the big
/// frames of one burst (the answer to an open and the fetches of the
/// pictures near the window that follow it, a cell that prints plots) come
/// within tens to hundreds of ms of each other; a big frame that does not
/// come within a second means the burst is over. The spare's own thread gives
/// it back then ([`Spare::janitor`]): nothing calls a reader while the
/// backend is quiet.
pub const SPARE_IDLE: Duration = Duration::from_millis(1000);

/// The stack of the spare's thread: it waits and frees a buffer, nothing more.
const JANITOR_STACK: usize = 64 * 1024;

/// The big buffer the readers of a process keep between big frames: one at
/// most, the largest, with when it was last left. `held` is read without the
/// lock on every read; what it says is decided under it. `left` wakes the
/// thread that gives the spare back once it has waited `idle`.
pub struct Spare {
    slot: Mutex<Option<(Vec<u8>, Instant)>>,
    held: AtomicBool,
    readers: AtomicUsize,
    idle: Duration,
    left: Condvar,
    janitor: OnceLock<bool>,
}

/// The spare of the readers the editor makes (`jnv_frames_new`).
static SPARE: Spare = Spare::new(SPARE_IDLE);

impl Spare {
    pub const fn new(idle: Duration) -> Self {
        Self {
            slot: Mutex::new(None),
            held: AtomicBool::new(false),
            readers: AtomicUsize::new(0),
            idle,
            left: Condvar::new(),
            janitor: OnceLock::new(),
        }
    }

    /// The thread that gives the spare back `idle` after it was left: it
    /// sleeps while there is none, and until the moment the one there is due
    /// (a spare left again or taken in the meantime moves that moment). Made
    /// with the first spare; one that cannot be made leaves the calls of the
    /// readers to do it ([`Spare::expire`]).
    fn janitor(&'static self) {
        let mut s = self.slot();
        loop {
            let due = s.as_ref().map(|(_, at)| *at + self.idle);
            match due {
                None => s = self.left.wait(s).unwrap_or_else(PoisonError::into_inner),
                Some(due) => {
                    let now = Instant::now();
                    if now >= due {
                        let gone = s.take();
                        self.held.store(false, Ordering::Relaxed);
                        drop(s);
                        // (given back without the lock: a reader never waits for the system to take it)
                        drop(gone);
                        s = self.slot();
                    } else {
                        s = self.left.wait_timeout(s, due - now).unwrap_or_else(PoisonError::into_inner).0;
                    }
                }
            }
        }
    }

    fn wake_janitor(&'static self) {
        self.janitor.get_or_init(|| {
            // (a stack size given: a thread made without one makes std read RUST_MIN_STACK, and the library reads
            // the environment only where the caller runs: tests/source_rules.rs)
            std::thread::Builder::new()
                .name("jnv-frames-spare".into())
                .stack_size(JANITOR_STACK)
                .spawn(move || self.janitor())
                .is_ok()
        });
        self.left.notify_all();
    }

    fn slot(&self) -> std::sync::MutexGuard<'_, Option<(Vec<u8>, Instant)>> {
        self.slot.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keep `buf` (emptied) for the next big frame; of two the larger stays.
    fn offer(&'static self, mut buf: Vec<u8>) {
        buf.clear();
        let mut s = self.slot();
        let keep_old = matches!(s.as_ref(), Some((old, _)) if old.capacity() >= buf.capacity());
        if keep_old {
            drop(buf);
            if let Some((_, at)) = s.as_mut() {
                *at = Instant::now();
            }
        } else {
            *s = Some((buf, Instant::now()));
        }
        self.held.store(true, Ordering::Relaxed);
        drop(s);
        self.wake_janitor();
    }

    /// The spare when it holds `need` bytes; one that is smaller is given
    /// back, since a larger buffer is about to be made.
    fn take(&self, need: usize) -> Option<Vec<u8>> {
        if !self.held.load(Ordering::Relaxed) {
            return None;
        }
        let mut s = self.slot();
        let got = s.take();
        self.held.store(false, Ordering::Relaxed);
        match got {
            Some((buf, _)) if buf.capacity() >= need => Some(buf),
            _ => None,
        }
    }

    /// Give the spare back.
    fn release(&self) {
        if !self.held.load(Ordering::Relaxed) {
            return;
        }
        let gone = {
            let mut s = self.slot();
            self.held.store(false, Ordering::Relaxed);
            s.take()
        };
        drop(gone);
    }

    /// Give the spare back when it has waited `idle` since it was left.
    fn expire(&self) {
        if !self.held.load(Ordering::Relaxed) {
            return;
        }
        let gone = {
            let mut s = self.slot();
            if !s.as_ref().is_some_and(|(_, at)| at.elapsed() >= self.idle) {
                return;
            }
            self.held.store(false, Ordering::Relaxed);
            s.take()
        };
        drop(gone);
    }

    /// The capacity of the spare, if one is kept (for the tests).
    pub fn kept(&self) -> Option<usize> {
        self.slot().as_ref().map(|(buf, _)| buf.capacity())
    }
}

/// Reassembles frames from reads of any size.
pub struct Frames {
    buf: Vec<u8>,
    /// Where the next frame's header starts in `buf`.
    start: usize,
    /// The bytes of the frame `next` gave last (header included), dropped
    /// by the following `push` or `next`.
    lent: usize,
    /// Bytes moved inside `buf` to drop what was consumed.
    moved: usize,
    /// Where a big buffer waits between big frames.
    spare: &'static Spare,
}

impl Default for Frames {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for Frames {
    fn drop(&mut self) {
        let left = self.spare.readers.fetch_sub(1, Ordering::Relaxed).saturating_sub(1);
        if left == 0 {
            // no reader is left to take it
            self.spare.release();
        } else if self.buf.capacity() > SHRINK_ABOVE {
            self.spare.offer(std::mem::take(&mut self.buf));
        }
    }
}

impl Frames {
    pub fn new() -> Self {
        Self::with_spare(&SPARE)
    }

    /// A reader that keeps its big buffers in `spare` (the tests give each
    /// case its own).
    pub fn with_spare(spare: &'static Spare) -> Self {
        spare.readers.fetch_add(1, Ordering::Relaxed);
        spare.expire();
        Self { buf: Vec::with_capacity(KEEP), start: 0, lent: 0, moved: 0, spare }
    }

    /// Drop the frame given last, then the consumed bytes when they are
    /// more than half of what is held. A spare left `idle` ago goes now.
    fn settle(&mut self) {
        self.spare.expire();
        let big_lent = self.lent > SHRINK_ABOVE;
        self.start += self.lent;
        self.lent = 0;
        if self.start == self.buf.len() {
            // nothing waits: nothing to move
            self.start = 0;
            if self.buf.capacity() > SHRINK_ABOVE {
                // kept for the next big frame, of this reader or another
                self.spare.offer(std::mem::replace(&mut self.buf, Vec::with_capacity(KEEP)));
            } else {
                self.buf.clear();
            }
        } else if big_lent && self.buf.capacity() > SHRINK_ABOVE && self.buf.len() - self.start <= SHRINK_ABOVE {
            // a big frame was consumed and the start of the next ones came with its tail: they move to a small buffer,
            // and the big one is the spare now, not when the frames after it are read (they may wait for more bytes)
            let kept = self.buf.len() - self.start;
            let mut small = Vec::with_capacity(KEEP.max(kept));
            small.extend_from_slice(&self.buf[self.start..]);
            self.spare.offer(std::mem::replace(&mut self.buf, small));
            self.start = 0;
            self.moved += kept;
        } else if self.start > self.buf.len() / 2 {
            let kept = self.buf.len() - self.start;
            self.buf.copy_within(self.start.., 0);
            self.buf.truncate(kept);
            self.start = 0;
            self.moved += kept;
        }
    }

    /// Add a read. The payload `next` gave last is no longer valid.
    pub fn push(&mut self, data: &[u8]) {
        self.settle();
        self.buf.extend_from_slice(data);
    }

    /// The next whole frame's payload, or None until `push` has added
    /// more. Valid until the next `push` or `next`.
    #[allow(clippy::should_implement_trait)]
    pub fn next(&mut self) -> Option<&[u8]> {
        self.settle();
        let rest = &self.buf[self.start..];
        if rest.len() < 4 {
            return None;
        }
        let len = u32::from_be_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
        let end = 4usize.saturating_add(len);
        let have = rest.len();
        if have < end {
            // the rest of the frame comes in one growth, not a doubling per read
            let want = (end - have).min(PRE_RESERVE);
            if end > SHRINK_ABOVE && self.buf.capacity() - self.buf.len() < want {
                // a big frame: the spare takes it when it is large enough, with the bytes that came
                if let Some(mut big) = self.spare.take(have + want) {
                    big.extend_from_slice(&self.buf[self.start..]);
                    self.buf = big;
                    self.start = 0;
                    self.moved += have;
                    return None;
                }
            }
            let _ = self.buf.try_reserve_exact(want);
            return None;
        }
        if end <= SHRINK_ABOVE {
            // a frame that fits: traffic is back to normal, and the spare goes
            self.spare.release();
        }
        self.lent = end;
        Some(&self.buf[self.start + 4..self.start + end])
    }

    /// Bytes moved inside the buffer to drop consumed ones.
    pub fn moved(&self) -> usize {
        self.moved
    }

    /// Bytes held, consumed ones included.
    pub fn held(&self) -> usize {
        self.buf.len()
    }
}

#[cfg(test)]
mod tests {
    use super::{Frames, Spare};
    use std::time::Duration;

    /// Deterministic bytes from a small generator, so a frame cut or shifted
    /// anywhere reads wrong.
    fn bytes(seed: u32, n: usize) -> Vec<u8> {
        let mut x = seed.wrapping_mul(2_654_435_761).wrapping_add(1);
        (0..n)
            .map(|_| {
                x = x.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                (x >> 24) as u8
            })
            .collect()
    }

    fn framed(payloads: &[Vec<u8>]) -> Vec<u8> {
        let mut out = Vec::new();
        for p in payloads {
            out.extend_from_slice(&(p.len() as u32).to_be_bytes());
            out.extend_from_slice(p);
        }
        out
    }

    /// Every payload `r` has ready, appended to `got`.
    fn drain(r: &mut Frames, got: &mut Vec<Vec<u8>>) {
        while let Some(p) = r.next() {
            got.push(p.to_vec());
        }
    }

    /// The payloads a reader gives when `stream` is pushed in pieces cut at
    /// `cuts` (ascending offsets), drained after every piece as a reader of
    /// reads does. Panics when a frame comes out of nothing.
    fn read_cut(stream: &[u8], cuts: &[usize]) -> Vec<Vec<u8>> {
        let mut r = Frames::new();
        let mut got = Vec::new();
        let mut at = 0;
        for &cut in cuts.iter().chain(std::iter::once(&stream.len())) {
            r.push(&stream[at..cut]);
            at = cut;
            drain(&mut r, &mut got);
        }
        assert!(r.next().is_none(), "a frame out of nothing");
        got
    }

    fn read_chunks(stream: &[u8], chunk: usize) -> Vec<Vec<u8>> {
        let mut r = Frames::new();
        let mut got = Vec::new();
        for piece in stream.chunks(chunk) {
            r.push(piece);
            drain(&mut r, &mut got);
        }
        assert!(r.next().is_none(), "a frame out of nothing");
        got
    }

    /// Frames of 0 B, 1 B, a typical message, a big output and a frame the
    /// size of the largest the plan reads (8 MB).
    fn payloads() -> Vec<Vec<u8>> {
        [0usize, 1, 120, 70 * 1024, 3 << 20, 8 << 20]
            .iter()
            .enumerate()
            .map(|(i, &n)| bytes(i as u32, n))
            .collect()
    }

    #[test]
    fn frames_read_the_same_whatever_the_chunking() {
        let want = payloads();
        let stream = framed(&want);
        for chunk in [4096usize, 64 * 1024, 1 << 20] {
            assert_eq!(read_chunks(&stream, chunk), want, "chunk of {chunk} B");
        }
        // The big frames first, then the small ones: the buffer they grew is
        // reused for frames that are a few bytes.
        let mut big_first = want.clone();
        big_first.reverse();
        let reversed = framed(&big_first);
        for chunk in [4096usize, 64 * 1024, 1 << 20] {
            assert_eq!(read_chunks(&reversed, chunk), big_first, "reversed, chunk of {chunk} B");
        }
        // one byte at a time, over every frame: the header in four reads, a
        // payload of 8 MB in 8 million
        assert_eq!(read_chunks(&stream, 1), want, "chunk of 1 B");
    }

    /// Every cut at and around each frame's header (one byte before it,
    /// inside its four bytes, just after it) and inside its payload, with
    /// frames already consumed in the same buffer.
    #[test]
    fn a_frame_split_inside_its_header_at_its_end_or_inside_its_payload_reads_the_same() {
        let want: Vec<Vec<u8>> = [0usize, 1, 5, 120, 4096, 70 * 1024].iter().enumerate().map(|(i, &n)| bytes(50 + i as u32, n)).collect();
        let stream = framed(&want);
        let mut starts = vec![0usize];
        let mut boundary = 0;
        for p in &want {
            boundary += 4 + p.len();
            starts.push(boundary);
        }
        let mut tried = 0;
        for &b in &starts {
            for cut in b.saturating_sub(1)..=b + 6 {
                if cut == 0 || cut >= stream.len() {
                    continue;
                }
                assert_eq!(read_cut(&stream, &[cut]), want, "one cut at {cut} (header at {b})");
                tried += 1;
            }
        }
        // inside the payload of each frame: a third and two thirds of the way
        for w in starts.windows(2) {
            for k in [1usize, 2] {
                let cut = w[0] + 4 + (w[1] - w[0] - 4) * k / 3;
                if cut > 0 && cut < stream.len() {
                    assert_eq!(read_cut(&stream, &[cut]), want, "one cut at {cut} inside a payload");
                    tried += 1;
                }
            }
        }
        // two cuts around one header, so the header is in three pieces
        for &b in &starts[1..starts.len() - 1] {
            for (x, y) in [(b - 1, b + 1), (b + 1, b + 3), (b + 2, b + 3), (b - 2, b + 2)] {
                assert_eq!(read_cut(&stream, &[x, y]), want, "cuts at {x} and {y}");
                tried += 1;
            }
        }
        assert!(tried > 60, "tried {tried} cuts");
    }

    #[test]
    fn many_frames_in_one_push_and_cut_every_few_bytes() {
        let small: Vec<Vec<u8>> = (0..50u32).map(|i| bytes(100 + i, (i % 7) as usize * 40)).collect();
        let s = framed(&small);
        assert_eq!(read_cut(&s, &[]), small, "all frames of one push");
        for step in [3usize, 13, 97] {
            let cuts: Vec<usize> = (1..s.len()).step_by(step).collect();
            assert_eq!(read_cut(&s, &cuts), small, "a cut every {step} bytes");
        }
        // hundreds of frames in a push, then the rest of the stream
        let many: Vec<Vec<u8>> = (0..1000u32).map(|i| bytes(i, (i % 17) as usize)).collect();
        let m = framed(&many);
        assert_eq!(read_cut(&m, &[m.len() / 2]), many);
    }

    #[test]
    fn next_with_nothing_pushed_or_a_short_header_gives_none() {
        let mut r = Frames::new();
        assert!(r.next().is_none());
        r.push(&[0, 0, 0]);
        assert!(r.next().is_none());
        r.push(&[2, 7]);
        assert!(r.next().is_none(), "the payload is one byte short");
        r.push(&[9]);
        assert_eq!(r.next(), Some(&[7u8, 9][..]));
        assert_eq!(r.held(), 6, "the frame given last is held until the next call");
        r.push(&[]);
        assert_eq!(r.held(), 0, "and dropped by it");
        assert!(r.next().is_none());
    }

    /// A payload stays as it was while the caller reads it, and an empty
    /// frame is a frame (its pointer is a valid, empty slice).
    #[test]
    fn a_frame_of_no_bytes_is_given_and_the_payload_is_stable_until_the_next_call() {
        let mut r = Frames::new();
        r.push(&framed(&[vec![], b"abc".to_vec(), vec![], b"de".to_vec()]));
        assert_eq!(r.next(), Some(&b""[..]));
        let p = r.next().unwrap();
        assert_eq!(p, b"abc");
        let (ptr, len) = (p.as_ptr(), p.len());
        // the same bytes at the same address when read again before a call
        assert_eq!(unsafe { std::slice::from_raw_parts(ptr, len) }, b"abc");
        assert_eq!(r.next(), Some(&b""[..]));
        assert_eq!(r.next(), Some(&b"de"[..]));
        assert!(r.next().is_none());
    }

    /// A header that claims 4 GiB is waited on like any frame: nothing is
    /// reserved beyond the cap, nothing is given, and the bytes that do
    /// come are kept.
    #[test]
    fn a_header_that_claims_more_than_will_come_reserves_only_a_part() {
        let mut r = Frames::new();
        r.push(&[0xff, 0xff, 0xff, 0xff]);
        assert!(r.next().is_none());
        r.push(&bytes(1, 1000));
        assert!(r.next().is_none());
        assert!(r.buf.capacity() < 2 * super::PRE_RESERVE + 4096, "capacity {}", r.buf.capacity());
        assert_eq!(r.held(), 1004);
    }

    /// A frame still arriving costs one growth of the buffer, not one per
    /// doubling: once its header is read, the buffer has room for all of it.
    #[test]
    fn a_frame_still_arriving_has_room_for_all_of_it() {
        let len = 8usize << 20;
        let mut r = Frames::new();
        r.push(&(len as u32).to_be_bytes());
        r.push(&bytes(9, 4096));
        assert!(r.next().is_none());
        assert!(r.buf.capacity() >= 4 + len, "capacity {} for a frame of {len} B", r.buf.capacity());
        let cap = r.buf.capacity();
        // the rest arrives in 64 KiB reads without another growth
        let rest = bytes(10, len - 4096);
        for piece in rest.chunks(64 * 1024) {
            r.push(piece);
            assert_eq!(r.buf.capacity(), cap, "the buffer grew while the frame was arriving");
        }
        assert_eq!(r.next().map(|p| p.len()), Some(len));
    }

    /// A spare of a case's own, so cases that run at once do not share one.
    fn own_spare(idle_ms: u64) -> &'static Spare {
        Box::leak(Box::new(Spare::new(Duration::from_millis(idle_ms))))
    }

    /// Reads one big frame of `len` bytes in reads of 64 KiB, as the editor's
    /// read callback does, and gives where its buffer was once its header was
    /// read (the buffer it grew into, or the spare it took).
    fn read_big(r: &mut Frames, seed: u32, len: usize) -> *const u8 {
        let stream = framed(&[bytes(seed, len)]);
        let mut at = None;
        for piece in stream.chunks(64 * 1024) {
            r.push(piece);
            match r.next() {
                Some(p) => assert_eq!(p.len(), len),
                None => {
                    if at.is_none() {
                        at = Some(r.buf.as_ptr());
                    }
                }
            }
        }
        assert!(r.next().is_none());
        at.unwrap()
    }

    /// A buffer that grew for a big frame is not the reader's once it is
    /// empty: it waits as the spare, and the next frame that fits under the
    /// threshold gives it back.
    #[test]
    fn a_big_buffer_waits_as_the_spare_and_a_small_frame_gives_it_back() {
        let spare = own_spare(60_000);
        let mut r = Frames::with_spare(spare);
        read_big(&mut r, 3, 8 << 20);
        assert!(r.buf.capacity() <= super::SHRINK_ABOVE, "the reader's own capacity {}", r.buf.capacity());
        assert!(spare.kept().is_some_and(|c| c >= 8 << 20), "the spare {:?}", spare.kept());
        // and it keeps working: a frame that fits gives the spare back
        r.push(&framed(&[b"x".to_vec()]));
        assert_eq!(r.next(), Some(&b"x"[..]));
        assert_eq!(spare.kept(), None, "the spare after a small frame");
        assert!(r.next().is_none());
    }

    /// Big frames one after another take the one buffer, whether one reader
    /// reads them (the editor's) or a new reader reads each (a backend
    /// started again, B3's runs): no frame after the first gets new memory.
    #[test]
    fn a_run_of_big_frames_reuses_one_buffer() {
        let spare = own_spare(60_000);
        let mut r = Frames::with_spare(spare);
        let first = read_big(&mut r, 1, 8 << 20);
        for i in 2..6 {
            assert_eq!(read_big(&mut r, i, 8 << 20), first, "frame {i} of one reader");
        }
        // a frame a little smaller takes it too
        assert_eq!(read_big(&mut r, 6, 6 << 20), first, "a frame of 6 MiB");
        for i in 7..11 {
            let mut fresh = Frames::with_spare(spare);
            assert_eq!(read_big(&mut fresh, i, 8 << 20), first, "frame {i} of a new reader");
        }
        // a larger frame gets a larger buffer, which is the spare from then on
        let larger = read_big(&mut r, 11, 12 << 20);
        assert!(spare.kept().is_some_and(|c| c >= 12 << 20), "the spare {:?}", spare.kept());
        assert_eq!(read_big(&mut r, 12, 8 << 20), larger, "an 8 MiB frame after the 12 MiB one");
    }

    /// A spare is given back `idle` after it was left by its own thread, with
    /// no call of any reader (nothing calls a reader while the backend is
    /// quiet): after a frame that was decoded slowly, after a big frame whose
    /// tail came with the start of the next frame (which still waits for its
    /// bytes), and after a reader that went while another stays.
    #[test]
    fn a_spare_is_given_back_idle_after_it_was_left_with_no_call() {
        let spare = own_spare(80);
        let mut r = Frames::with_spare(spare);
        read_big(&mut r, 21, 8 << 20);
        assert!(spare.kept().is_some(), "the spare once its frame was read");
        std::thread::sleep(Duration::from_millis(400));
        assert_eq!(spare.kept(), None, "no call for 400 ms, with an idle time of 80 ms");

        // the tail of a big frame and the first bytes of a small one in one read
        let mut stream = framed(&[bytes(22, 8 << 20)]);
        stream.extend_from_slice(&framed(&[b"after".to_vec()])[..6]);
        for piece in stream.chunks(64 * 1024) {
            r.push(piece);
            while let Some(p) = r.next() {
                assert_eq!(p.len(), 8 << 20);
            }
        }
        assert!(r.buf.capacity() <= super::SHRINK_ABOVE, "the reader's own capacity {} with a frame waiting", r.buf.capacity());
        assert!(spare.kept().is_some_and(|c| c >= 8 << 20), "the big buffer is the spare at once: {:?}", spare.kept());
        std::thread::sleep(Duration::from_millis(400));
        assert_eq!(spare.kept(), None, "and goes while the frame after it still waits");
        r.push(&framed(&[b"after".to_vec()])[6..]);
        assert_eq!(r.next(), Some(&b"after"[..]));

        // a reader that goes while another stays
        let mut other = Frames::with_spare(spare);
        let big = framed(&[bytes(23, 8 << 20)]);
        other.push(&big[..1 << 20]);
        assert!(other.next().is_none());
        drop(other);
        assert!(spare.kept().is_some_and(|c| c >= 8 << 20), "the gone reader's buffer is the spare: {:?}", spare.kept());
        std::thread::sleep(Duration::from_millis(400));
        assert_eq!(spare.kept(), None, "and goes in its time");
        drop(r);
    }

    /// A spare no read has asked for in `idle` is given back at the next call,
    /// an empty read among them; one asked for sooner stays. The last reader
    /// to go gives it back too.
    #[test]
    fn a_spare_left_idle_or_by_the_last_reader_is_given_back() {
        let spare = own_spare(300);
        let mut r = Frames::with_spare(spare);
        read_big(&mut r, 4, 8 << 20);
        r.push(&[]);
        assert!(spare.kept().is_some(), "an empty read at once keeps it");
        std::thread::sleep(Duration::from_millis(450));
        r.push(&[]);
        assert_eq!(spare.kept(), None, "an empty read after the idle time");
        read_big(&mut r, 5, 8 << 20);
        assert!(spare.kept().is_some());
        drop(r);
        assert_eq!(spare.kept(), None, "the last reader gone");
    }

    /// The payload of frame `i` of `len` bytes: its index, then a fill.
    fn numbered(i: usize, len: usize) -> Vec<u8> {
        let mut p = vec![(i % 251) as u8; len];
        let head = len.min(4);
        p[..head].copy_from_slice(&(i as u32).to_le_bytes()[..head]);
        p
    }

    /// Pushes `count` frames of `len` bytes in reads of `chunk` bytes and
    /// checks every payload, that no more than twice the bytes read were moved
    /// inside the reader (B3b) and that what was consumed does not pile up.
    fn check_moved(len: usize, count: usize, chunk: usize) {
        let mut stream = Vec::with_capacity(count * (len + 4));
        for i in 0..count {
            stream.extend_from_slice(&(len as u32).to_be_bytes());
            stream.extend_from_slice(&numbered(i, len));
        }
        let mut r = Frames::new();
        let mut frames = 0usize;
        let mut fed = 0usize;
        for piece in stream.chunks(chunk) {
            r.push(piece);
            fed += piece.len();
            while let Some(p) = r.next() {
                assert!(p == numbered(frames, len), "frame {frames} of {len} B differs");
                frames += 1;
            }
            // what was consumed is dropped once it passes half of what is held
            let waiting = fed - frames * (len + 4);
            assert!(
                r.held() <= 2 * waiting,
                "{count} frames of {len} B in reads of {chunk} B: {} B held for {waiting} B waiting",
                r.held()
            );
            assert!(
                r.moved() <= 2 * fed,
                "{count} frames of {len} B in reads of {chunk} B: {} B moved for {fed} B read",
                r.moved()
            );
        }
        assert_eq!(frames, count, "{count} frames of {len} B in reads of {chunk} B");
        assert!(r.next().is_none());
    }

    #[test]
    fn frames_move_each_byte_at_most_twice() {
        // The plan's case: a long run of small frames, as a burst of stream
        // events is, in reads of 4 KiB, 64 KiB and 1 MiB.
        for chunk in [4096, 64 * 1024, 1 << 20] {
            check_moved(120, 100_000, chunk);
        }
        // Frames of every other size in reads smaller, equal and larger.
        for (len, count) in [(1usize, 50_000usize), (70 * 1024, 200), (3 << 20, 4), (8 << 20, 2)] {
            for chunk in [4096, 64 * 1024, 1 << 20] {
                check_moved(len, count, chunk);
            }
        }
        // one byte reads of small frames
        check_moved(120, 2_000, 1);
    }
}
