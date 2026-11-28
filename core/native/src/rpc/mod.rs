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

/// The most a header's claim is trusted to reserve ahead of the bytes that
/// came: a frame of the size of a multi-megabyte output grows the buffer
/// once, a garbled header (4 GiB) grows it as bytes arrive.
const PRE_RESERVE: usize = 64 << 20;

/// Capacity kept for the next frames when the buffer has run empty.
const KEEP: usize = 64 * 1024;

/// A buffer that held more than this and is empty again is given back.
const SHRINK_ABOVE: usize = 4 << 20;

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
}

impl Default for Frames {
    fn default() -> Self {
        Self::new()
    }
}

impl Frames {
    pub fn new() -> Self {
        Self { buf: Vec::with_capacity(KEEP), start: 0, lent: 0, moved: 0 }
    }

    /// Drop the frame given last, then the consumed bytes when they are
    /// more than half of what is held.
    fn settle(&mut self) {
        self.start += self.lent;
        self.lent = 0;
        if self.start == self.buf.len() {
            // nothing waits: nothing to move
            self.start = 0;
            if self.buf.capacity() > SHRINK_ABOVE {
                self.buf = Vec::with_capacity(KEEP);
            } else {
                self.buf.clear();
            }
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
        if rest.len() < end {
            // the rest of the frame comes in one growth, not a doubling per read
            let want = (end - rest.len()).min(PRE_RESERVE);
            let _ = self.buf.try_reserve_exact(want);
            return None;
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
    use super::Frames;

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

    /// A buffer that grew for a big frame is given back once it is empty.
    #[test]
    fn a_big_buffer_is_given_back_when_it_runs_empty() {
        let mut r = Frames::new();
        let big = bytes(3, 8 << 20);
        r.push(&framed(std::slice::from_ref(&big)));
        assert_eq!(r.next().map(|p| p.len()), Some(big.len()));
        assert!(r.buf.capacity() >= 8 << 20);
        assert!(r.next().is_none());
        assert!(r.buf.capacity() <= super::SHRINK_ABOVE, "capacity {}", r.buf.capacity());
        // and it keeps working
        r.push(&framed(&[b"x".to_vec()]));
        assert_eq!(r.next(), Some(&b"x"[..]));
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
