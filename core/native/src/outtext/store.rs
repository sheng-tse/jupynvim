//! The growing text store and the window over it (job kind 1538,
//! `JNV_KIND_OUTTEXT_STORE_WINDOW`, ABI 1.3).
//!
//! A stream output grows as the kernel prints. A window job over it (kind
//! 1537) reads the whole text each time: the line count, the last row with a
//! visible byte, and the style the hidden rows leave all cost the length of
//! the text, so a log of 50 MB growing by 4 KiB costs 50 MB per frame. A
//! [`Text`] keeps the bytes in blocks that only grow, and an index that a
//! window job extends from where the last one stopped, so a build after an
//! append of n bytes reads n bytes, the rows it shows and at most 64 KiB for
//! the carry. The doc it gives is `build_window`'s over the same bytes, byte
//! for byte: the property test in `tests/outtext_store.rs` holds it to that.
//!
//! # The bytes
//!
//! A text is made empty, or over bytes the caller lends (borrowed: the
//! caller keeps them alive and unchanged until the text is freed, or until
//! the first append and every job submitted before it is done). The first
//! append to a borrowed text copies it once into a block with room to grow.
//! Blocks sit behind an `Arc`; an append writes only past the length, so the
//! bytes a job reads (its first `len`) are never touched; when the block is
//! full a block of at least twice the capacity is made, the bytes are
//! copied and the new block takes its place. A job clones the block it
//! reads, so an append, even one that grows the block, never waits for a job
//! and a job never reads freed memory.
//!
//! # The index
//!
//! The index is behind a `Mutex` that only jobs take. It scans the text
//! forward with the row rule itself ([`scan_pieces`] over a tracker instead
//! of the doc writer), so the index and the builder share one row rule. What
//! it keeps:
//!
//! - the frontier ([`ScanState`]): the offset the scan has been committed to,
//!   the line feeds before it, the style and row marks there, the last
//!   completed piece with a visible byte, and for the piece still open the
//!   row's last restart (a carriage return or an erase took the row back:
//!   where the row goes on from, with its style and marks), whether the row
//!   shows a character, and the styles written before that restart;
//! - exact styles at piece starts: every 64 KiB of the forward scan (with the
//!   line count and last visible piece there); at every tail start a carry
//!   computed; at the start of each block of a carry that read all the way
//!   back (the next carry that ends in that stretch reads one block at most);
//!   and right after each long piece the index read in one go (a style only
//!   for these three);
//! - for each piece longer than 4 KiB, the final restart of its row, so that
//!   its row is built from the last frame of a progress line and not from
//!   the start of the piece;
//! - the line feeds of the first rows (the head).
//!
//! The scan is committed only where no later byte can read differently: after
//! a line feed it is a new piece, and inside the open piece it stops before
//! an escape sequence the input ends inside (the next job reads it again,
//! with its end). A job then reads what is left of the input with a copy
//! of the state, and the copy is dropped.
//!
//! A build asks the index for the piece count, the last visible piece and the
//! open piece, picks the rows with [`region`], finds the head's and the
//! tail's pieces, takes the style at the tail start from the nearest exact
//! style (reading back at most to it, and 64 KiB at most past a checkpoint),
//! and builds the rows with the row rule, a long piece from its final restart
//! with the styles it wrote before that put in the style table first, as the
//! full build leaves them.
//!
//! The borrowed part is never scanned forward as a whole: its piece count,
//! its last visible piece and its carries come once from `build_window`'s own
//! steps and stay in the index. Only its last piece (which an append goes
//! on) is scanned, so the forward part starts at that piece's start.
//!
//! A job whose length is below what the index has already read (a job that
//! ran late) starts from the nearest checkpoint below its length and reads
//! forward with a copy; a length below the forward part's start is
//! `build_window` over those bytes.

use std::alloc::{alloc, dealloc, Layout};
use std::collections::{BTreeMap, HashSet};
use std::ptr::NonNull;
use std::sync::{Arc, Mutex, MutexGuard};

use super::doc::{self, to_u32, DocWriter};
use super::sgr::Style;
use super::window::{build_window, carry_marks, chars_in, last_visible_piece, region, MAGIC_WINDOW};
use super::{build_pieces, scan_pieces, Resume, RowMarks, RowSink};

/// Bytes of the request of kind 1538: `{ u64 text (a jnv_text *), u64 len,
/// u32 head, u32 tail }`, in native byte order.
pub const STORE_REQUEST_LEN: usize = 24;

/// A piece this long (bytes, from its start) has its row built from the
/// final restart of its row.
pub const LONG_PIECE: usize = 4096;
/// The forward scan keeps the exact style at a piece start every this many
/// bytes.
pub const CHECKPOINT: usize = 64 << 10;
/// The head's line feeds are kept for at most this many rows.
const HEAD_CACHE: usize = 4096;
/// A style computed for a tail start is kept when the nearest known style
/// is further back than this.
const KEEP_STYLE_GAP: usize = 4096;
/// Up to this many distinct styles a piece's styles are found by comparing.
const SMALL_STYLES: usize = 8;
/// The least capacity of a block, bytes.
const MIN_BLOCK: usize = 4096;

/// The two sizes that decide where the index keeps what it computed. The
/// defaults are the ones above; the tests make them small, so that texts of a
/// few hundred bytes take the paths of 4 KiB pieces and 64 KiB checkpoints.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Tuning {
    /// Pieces longer than this have their final restart kept.
    pub long_piece: usize,
    /// The distance between the checkpoints of the forward scan.
    pub checkpoint: usize,
}

impl Default for Tuning {
    fn default() -> Tuning {
        Tuning { long_piece: LONG_PIECE, checkpoint: CHECKPOINT }
    }
}

/// What the jobs read, in bytes, by pass: the proof that a build costs what
/// it should. [`Work::total`] is every byte of the store any pass looked at.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Work {
    /// The forward scan of the index (and the copies it scans with).
    pub forward: u64,
    /// The scan that makes the final restart of a long piece.
    pub summaries: u64,
    /// The steps over the borrowed part, once.
    pub borrowed: u64,
    /// The carry's backward read.
    pub carried: u64,
    /// The row rule over the rows of the doc.
    pub built: u64,
    /// The searches for piece boundaries and escape bytes.
    pub searched: u64,
}

impl Work {
    /// Every byte looked at, by any pass.
    pub fn total(&self) -> u64 {
        self.forward + self.summaries + self.borrowed + self.carried + self.built + self.searched
    }

    fn add(&mut self, o: &Work) {
        self.forward += o.forward;
        self.summaries += o.summaries;
        self.borrowed += o.borrowed;
        self.carried += o.carried;
        self.built += o.built;
        self.searched += o.searched;
    }
}

/// A mutex that a panicked holder does not poison for good: the data is
/// handed on (the index is reset by its caller).
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

// ---- the bytes ----

/// A block of memory that only grows into its capacity: the bytes below a
/// length that a reader holds are never written again.
struct Block {
    ptr: NonNull<u8>,
    cap: usize,
}

// SAFETY: the block is plain memory. Writes go to bytes past every length a
// reader was given (the append rule), reads to bytes below it, so no byte is
// written while another thread reads it; a reader got its length through the
// store's mutex, which orders the write before the read.
unsafe impl Send for Block {}
unsafe impl Sync for Block {}

impl Block {
    fn new(cap: usize) -> Result<Block, String> {
        let layout = Layout::from_size_align(cap.max(1), 1).map_err(|_| format!("outtext store: {cap} bytes is too large"))?;
        // SAFETY: the layout has a non-zero size.
        let p = unsafe { alloc(layout) };
        NonNull::new(p).map(|ptr| Block { ptr, cap }).ok_or_else(|| format!("outtext store: out of memory for {cap} bytes"))
    }
}

impl Drop for Block {
    fn drop(&mut self) {
        // SAFETY: allocated in `new` with this layout.
        unsafe { dealloc(self.ptr.as_ptr(), Layout::from_size_align_unchecked(self.cap.max(1), 1)) };
    }
}

/// Where a text's bytes are.
#[derive(Clone)]
enum Bytes {
    /// Bytes the caller lent (never read when the length is 0).
    Borrowed(*const u8),
    /// A block of the text's own.
    Owned(Arc<Block>),
}

// SAFETY: the pointer of `Borrowed` is read only, under the memory rule of
// `Text::borrowed`.
unsafe impl Send for Bytes {}

struct Inner {
    bytes: Bytes,
    len: usize,
}

/// A snapshot of the bytes: what a job reads.
struct Snap {
    bytes: Bytes,
    len: usize,
}

impl Snap {
    fn slice(&self) -> &[u8] {
        if self.len == 0 {
            return &[];
        }
        let p = match &self.bytes {
            Bytes::Borrowed(p) => *p,
            Bytes::Owned(b) => b.ptr.as_ptr() as *const u8,
        };
        // SAFETY: the first `len` bytes are written and never written again
        // (an append writes past them), and stay alive as long as this
        // snapshot holds the block (owned) or by the borrowed memory rule.
        unsafe { std::slice::from_raw_parts(p, self.len) }
    }
}

// ---- the index ----

/// The last completed piece with a visible byte: its number (1-based) and
/// byte range.
#[derive(Clone, Copy, Debug)]
struct Done {
    no: usize,
    start: usize,
    end: usize,
}

/// Where the open row goes on from after its last restart.
#[derive(Clone, Copy, Debug)]
struct Restart {
    off: usize,
    style: Style,
    marks: RowMarks,
    /// How many of the piece's first distinct styles were written before it.
    ghosts: usize,
}

/// The distinct non-default styles written in the open piece, in the order
/// they were first written (what the doc's style table would hold for it).
#[derive(Clone, Default)]
struct Seen {
    list: Vec<Style>,
    set: Option<HashSet<Style>>,
    last: Style,
}

impl Seen {
    #[inline]
    fn note(&mut self, s: Style) {
        if s == self.last {
            return;
        }
        self.last = s;
        match &mut self.set {
            None => {
                if !self.list.contains(&s) {
                    self.list.push(s);
                    if self.list.len() > SMALL_STYLES {
                        self.set = Some(self.list.iter().copied().collect());
                    }
                }
            }
            Some(set) => {
                if set.insert(s) {
                    self.list.push(s);
                }
            }
        }
    }

    fn clear(&mut self) {
        self.list.clear();
        self.set = None;
        self.last = Style::default();
    }
}

/// What the scan knows at an offset: the state of the row rule, and what the
/// index keeps about the pieces before it.
#[derive(Clone)]
struct ScanState {
    /// Everything before this offset has been read.
    pos: usize,
    /// Line feeds before `pos`.
    lf: usize,
    /// Where the piece that holds `pos` starts.
    piece_start: usize,
    style: Style,
    marks: RowMarks,
    /// The open row's characters (what `has_visible` counts).
    chars: usize,
    restart: Restart,
    seen: Seen,
    kdone: Option<Done>,
}

impl ScanState {
    /// At a piece start.
    fn fresh(pos: usize, lf: usize, style: Style, kdone: Option<Done>) -> ScanState {
        ScanState {
            pos,
            lf,
            piece_start: pos,
            style,
            marks: RowMarks::default(),
            chars: 0,
            restart: Restart { off: pos, style, marks: RowMarks::default(), ghosts: 0 },
            seen: Seen::default(),
            kdone,
        }
    }
}

/// A completed piece longer than `Tuning::long_piece`: where its row goes on
/// from after the last restart, and the styles written before it.
#[derive(Clone, Debug)]
struct LongPiece {
    end: usize,
    restart: Restart,
    ghosts: Vec<Style>,
}

/// What the index keeps at a piece start.
#[derive(Clone, Copy)]
struct Cp {
    style: Style,
    /// The line feeds before it and the last visible piece before it, when
    /// the forward scan made this checkpoint (a carry's does not have them).
    scan: Option<(usize, Option<Done>)>,
}

/// The sink the index scans with: the row rule drives it as it drives the
/// doc writer.
struct Tracker<'a> {
    st: &'a mut ScanState,
    /// Where to keep checkpoints and long pieces (the scan that commits);
    /// none for a scan with a copy.
    rec: Option<Rec<'a>>,
    /// The last long piece the scan completed.
    long_out: Option<(usize, LongPiece)>,
    tn: Tuning,
}

struct Rec<'a> {
    long: &'a mut BTreeMap<usize, LongPiece>,
    cps: &'a mut BTreeMap<usize, Cp>,
    last_cp: &'a mut usize,
}

impl RowSink for Tracker<'_> {
    fn begin_row(&mut self, at: usize, style: Style) {
        let st = &mut *self.st;
        st.piece_start = at;
        st.restart = Restart { off: at, style, marks: RowMarks::default(), ghosts: 0 };
        st.seen.clear();
        st.chars = 0;
        if let Some(r) = &mut self.rec {
            if at >= *r.last_cp + self.tn.checkpoint {
                r.cps.insert(at, Cp { style, scan: Some((st.lf, st.kdone)) });
                *r.last_cp = at;
            }
        }
    }

    #[inline]
    fn push(&mut self, bytes: &[u8], style: Style) -> Result<(), String> {
        let st = &mut *self.st;
        st.chars += chars_in(bytes, st.chars);
        if !style.is_default() {
            st.seen.note(style);
        }
        Ok(())
    }

    #[inline]
    fn restart_row(&mut self, resume: Resume) {
        let st = &mut *self.st;
        st.restart = Restart { off: resume.off, style: resume.style, marks: resume.marks, ghosts: st.seen.list.len() };
        st.chars = 0;
    }

    #[inline]
    fn pop_char(&mut self) {
        self.st.chars = self.st.chars.saturating_sub(1);
    }

    fn end_row(&mut self, at: usize, lf: bool) -> Result<(), String> {
        if !lf {
            // The end of the input: the piece stays open.
            return Ok(());
        }
        let st = &mut *self.st;
        if st.chars > 0 {
            st.kdone = Some(Done { no: st.lf + 1, start: st.piece_start, end: at });
        }
        if at - st.piece_start > self.tn.long_piece {
            let lp = LongPiece { end: at, restart: st.restart, ghosts: st.seen.list[..st.restart.ghosts].to_vec() };
            if let Some(r) = &mut self.rec {
                r.long.insert(st.piece_start, lp.clone());
            }
            self.long_out = Some((st.piece_start, lp));
        }
        st.lf += 1;
        Ok(())
    }
}

/// Everything the index keeps but the frontier.
struct Maps {
    /// Where the forward part starts: the start of the borrowed text's last
    /// piece (0 for an owned text).
    base: usize,
    cps: BTreeMap<usize, Cp>,
    long: BTreeMap<usize, LongPiece>,
    /// The line feeds of the first rows, in order, up to `head_scanned`.
    head_lf: Vec<usize>,
    head_scanned: usize,
    /// The last forward checkpoint.
    last_cp: usize,
}

/// What a job knows besides the bytes.
struct Cx {
    tn: Tuning,
    /// The length of the borrowed part.
    borrowed: usize,
}

struct Index {
    ready: bool,
    front: ScanState,
    maps: Maps,
}

/// One part of the rows a build writes.
#[derive(Clone, Copy)]
enum Seg {
    /// Whole short pieces `[a, b)`, built from their start.
    Plain { a: usize, b: usize },
    /// A long piece `[s, e)`, built from its row's last restart. `open`: the
    /// piece the state holds open (its restart is the state's), else the
    /// index's long piece starting at `s`.
    Long { s: usize, e: usize, open: bool },
}

impl Index {
    fn new() -> Index {
        Index {
            ready: false,
            front: ScanState::fresh(0, 0, Style::default(), None),
            maps: Maps { base: 0, cps: BTreeMap::new(), long: BTreeMap::new(), head_lf: Vec::new(), head_scanned: 0, last_cp: 0 },
        }
    }

    /// The first job: the borrowed text's steps, once.
    fn init(&mut self, cx: &Cx, full: &[u8], work: &mut Work) {
        let b = &full[..cx.borrowed];
        let base = memchr::memrchr(b'\n', b).map_or(0, |i| i + 1);
        work.borrowed += (b.len() - base) as u64;
        let mut lf = 0usize;
        let mut kdone = None;
        if base > 0 {
            lf = memchr::memchr_iter(b'\n', &b[..base]).count();
            work.borrowed += base as u64;
            let (p, s, e) = last_visible_piece(&b[..base - 1], lf as u32);
            work.borrowed += (base - 1 - if p == 0 { 0 } else { s }) as u64;
            if p > 0 {
                kdone = Some(Done { no: p as usize, start: s, end: e });
            }
        }
        self.maps.base = base;
        self.maps.last_cp = base;
        self.maps.cps.insert(0, Cp { style: Style::default(), scan: Some((0, None)) });
        let style = if base > 0 { self.maps.style_at(cx, b, base, work) } else { Style::default() };
        self.maps.cps.insert(base, Cp { style, scan: Some((lf, kdone)) });
        self.front = ScanState::fresh(base, lf, style, kdone);
        self.ready = true;
    }

    /// The window doc over `full[..len]`.
    fn window(&mut self, cx: &Cx, full: &[u8], len: usize, head: u32, tail: u32, work: &mut Work) -> Result<Vec<u8>, String> {
        if !self.ready {
            self.init(cx, full, work);
        }
        let input = &full[..len];
        if len < self.maps.base {
            // Below the forward part: the bytes as a text of their own.
            work.built += len as u64;
            return build_window(input, head, tail);
        }
        if len >= self.front.pos {
            self.extend(cx, input, work)?;
            if self.front.pos == len {
                return self.maps.build(cx, input, &self.front, head, tail, work);
            }
            // The input ends inside an escape sequence: read it with a copy.
            let mut local = self.front.clone();
            let from = local.pos;
            scan_copy(cx, &mut local, input, from, len, work)?;
            return self.maps.build(cx, input, &local, head, tail, work);
        }
        // A job that ran late: from the nearest checkpoint below its length.
        let (&c, cp) = self
            .maps
            .cps
            .range(..=len)
            .rev()
            .find(|(_, c)| c.scan.is_some())
            .expect("the forward part's first checkpoint is at or below its length");
        let (lf, kdone) = cp.scan.expect("found with a scan");
        let mut local = ScanState::fresh(c, lf, cp.style, kdone);
        scan_copy(cx, &mut local, input, c, len, work)?;
        self.maps.build(cx, input, &local, head, tail, work)
    }

    /// Bring the frontier up to the input's end, or to the escape sequence
    /// the input ends inside.
    fn extend(&mut self, cx: &Cx, input: &[u8], work: &mut Work) -> Result<(), String> {
        let from = self.front.pos;
        let len = input.len();
        if from == len {
            return Ok(());
        }
        let mut style = self.front.style;
        let mut marks = self.front.marks;
        let stop = {
            let m = &mut self.maps;
            let mut tr = Tracker {
                st: &mut self.front,
                rec: Some(Rec { long: &mut m.long, cps: &mut m.cps, last_cp: &mut m.last_cp }),
                long_out: None,
                tn: cx.tn,
            };
            scan_pieces(&mut tr, input, from, len, &mut style, &mut marks, true)?
        };
        self.front.style = style;
        self.front.marks = marks;
        self.front.pos = stop;
        work.forward += (stop - from) as u64;
        Ok(())
    }
}

/// Read `input[from..len]` with `st` as a copy: nothing is kept in the index.
fn scan_copy(cx: &Cx, st: &mut ScanState, input: &[u8], from: usize, len: usize, work: &mut Work) -> Result<(), String> {
    let mut style = st.style;
    let mut marks = st.marks;
    {
        let mut tr = Tracker { st: &mut *st, rec: None, long_out: None, tn: cx.tn };
        scan_pieces(&mut tr, input, from, len, &mut style, &mut marks, false)?;
    }
    st.style = style;
    st.marks = marks;
    st.pos = len;
    work.forward += (len - from) as u64;
    Ok(())
}

impl Maps {
    /// The exact style at the piece start `off`: the nearest known style at or
    /// below it, and what the bytes between do to it, read from `off` back.
    fn style_at(&mut self, _cx: &Cx, input: &[u8], off: usize, work: &mut Work) -> Style {
        if let Some(c) = self.cps.get(&off) {
            return c.style;
        }
        let (&c, cp) = self.cps.range(..off).next_back().expect("the origin is always known");
        let (style, read, marks) = carry_marks(input, c, off, cp.style);
        work.carried += read as u64;
        // A read that went all the way back saw every block's effect: the
        // exact style at each block start is kept, so a tail start
        // anywhere between `c` and `off` is a block away from one.
        for (at, style) in marks {
            self.cps.insert(at, Cp { style, scan: None });
        }
        if off - c > KEEP_STYLE_GAP {
            self.cps.insert(off, Cp { style, scan: None });
        }
        style
    }

    /// The end of piece `h` (1-based): the index of the h-th line feed, or the
    /// length of the input when it has fewer.
    fn head_end(&mut self, input: &[u8], h: usize, work: &mut Work) -> usize {
        let len = input.len();
        if h > HEAD_CACHE {
            let end = memchr::memchr_iter(b'\n', input).nth(h - 1).unwrap_or(len);
            work.searched += end as u64;
            return end;
        }
        while self.head_lf.len() < h && self.head_scanned < len {
            // A long piece the index knows ends where it says.
            if let Some(lp) = self.long.get(&self.head_scanned) {
                if lp.end < len {
                    self.head_lf.push(lp.end);
                    self.head_scanned = lp.end + 1;
                    continue;
                }
            }
            match memchr::memchr(b'\n', &input[self.head_scanned..]) {
                Some(o) => {
                    work.searched += (o + 1) as u64;
                    self.head_lf.push(self.head_scanned + o);
                    self.head_scanned += o + 1;
                }
                None => {
                    work.searched += (len - self.head_scanned) as u64;
                    self.head_scanned = len;
                }
            }
        }
        self.head_lf.get(h - 1).copied().filter(|&p| p < len).unwrap_or(len)
    }

    /// The start of the piece before the one that starts at `s` (`s` > 0).
    fn prev_start(&self, input: &[u8], s: usize, work: &mut Work) -> usize {
        if let Some((&ls, lp)) = self.long.range(..s).next_back() {
            if lp.end + 1 == s {
                return ls;
            }
        }
        let start = memchr::memrchr(b'\n', &input[..s - 1]).map_or(0, |i| i + 1);
        work.searched += (s - start) as u64;
        start
    }

    /// The final restart of the completed piece `[s, e)`, longer than the
    /// threshold, which the scan did not make (a piece of the borrowed part,
    /// or one a copy completed): read once, kept.
    fn summarize(&mut self, cx: &Cx, input: &[u8], s: usize, e: usize, work: &mut Work) -> Result<(), String> {
        let style0 = self.style_at(cx, input, s, work);
        let mut st = ScanState::fresh(s, 0, style0, None);
        let mut style = style0;
        let mut marks = RowMarks::default();
        let out = {
            let mut tr = Tracker { st: &mut st, rec: None, long_out: None, tn: cx.tn };
            scan_pieces(&mut tr, input, s, e, &mut style, &mut marks, false)?;
            tr.long_out.take()
        };
        work.summaries += (e - s) as u64;
        // The style the piece leaves is the style at the next piece's start:
        // a carry that ends there need not read back across this piece.
        if e < input.len() {
            self.cps.entry(e + 1).or_insert(Cp { style, scan: None });
        }
        // The scan keeps the piece when it is long; one that is not (it
        // cannot happen for a piece the caller found long) is kept from its
        // start, which is always a right restart.
        let (key, lp) = out.unwrap_or_else(|| {
            let restart = Restart { off: s, style: style0, marks: RowMarks::default(), ghosts: 0 };
            (s, LongPiece { end: e, restart, ghosts: Vec::new() })
        });
        self.long.insert(key, lp);
        Ok(())
    }

    /// The pieces of `input[a..b]` (whole pieces) as the parts a build writes.
    fn layout(&mut self, cx: &Cx, input: &[u8], st: &ScanState, a: usize, b: usize, work: &mut Work) -> Result<Vec<Seg>, String> {
        let len = input.len();
        let mut segs = Vec::new();
        let mut plain: Option<(usize, usize)> = None;
        let flush = |plain: &mut Option<(usize, usize)>, segs: &mut Vec<Seg>| {
            if let Some((pa, pb)) = plain.take() {
                segs.push(Seg::Plain { a: pa, b: pb });
            }
        };
        let mut cur = a;
        while cur <= b {
            if cur == st.piece_start {
                // The open piece: it ends with the input, no search.
                debug_assert_eq!(b, len);
                if len - cur > cx.tn.long_piece {
                    flush(&mut plain, &mut segs);
                    segs.push(Seg::Long { s: cur, e: len, open: true });
                } else {
                    plain = Some((plain.map_or(cur, |p| p.0), len));
                }
                break;
            }
            if let Some(lp) = self.long.get(&cur) {
                if lp.end <= len {
                    let e = lp.end;
                    flush(&mut plain, &mut segs);
                    segs.push(Seg::Long { s: cur, e, open: false });
                    cur = e + 1;
                    continue;
                }
            }
            let e = match memchr::memchr(b'\n', &input[cur..b]) {
                Some(o) => cur + o,
                None => b,
            };
            work.searched += (e - cur) as u64;
            if e - cur > cx.tn.long_piece {
                self.summarize(cx, input, cur, e, work)?;
                flush(&mut plain, &mut segs);
                segs.push(Seg::Long { s: cur, e, open: false });
            } else {
                plain = Some((plain.map_or(cur, |p| p.0), e));
            }
            cur = e + 1;
        }
        flush(&mut plain, &mut segs);
        Ok(segs)
    }

    /// The window doc: the rows the head and the tail show, built from the
    /// state at the input's end.
    fn build(&mut self, cx: &Cx, input: &[u8], st: &ScanState, head: u32, tail: u32, work: &mut Work) -> Result<Vec<u8>, String> {
        let len = input.len();
        let n = to_u32(st.lf + 1, "row count")?;
        let (k, k_start, k_end) = if st.chars > 0 {
            (n, st.piece_start, len)
        } else if let Some(d) = st.kdone {
            (to_u32(d.no, "row count")?, d.start, d.end)
        } else {
            (0, 0, 0)
        };
        let (head_rows, tail_first) = region(n, k, head, tail);
        let tail_rows = if tail_first > 0 { k - tail_first + 1 } else { 0 };
        let r1_end = if head_rows == 0 { 0 } else { self.head_end(input, head_rows as usize, work) };
        let r2_start = if tail_first > 0 {
            let mut s = k_start;
            for _ in 1..tail_rows {
                s = self.prev_start(input, s, work);
            }
            s
        } else {
            0
        };
        let head_segs = if head_rows > 0 { self.layout(cx, input, st, 0, r1_end, work)? } else { Vec::new() };
        let tail_segs = if tail_first > 0 { self.layout(cx, input, st, r2_start, k_end, work)? } else { Vec::new() };
        let tail_style = if tail_first > 0 { self.style_at(cx, input, r2_start, work) } else { Style::default() };

        // The doc writer's reservations: the bytes the parts run over and the
        // escape bytes among them.
        let mut text_cap = 0usize;
        let mut escs = 0usize;
        for seg in head_segs.iter().chain(tail_segs.iter()) {
            let (from, to) = match *seg {
                Seg::Plain { a, b } => (a, b),
                Seg::Long { s, e, open } => (self.restart_of(st, s, open).off, e),
            };
            text_cap += to - from;
            escs += memchr::memchr_iter(0x1b, &input[from..to]).count();
            work.searched += (to - from) as u64;
        }
        let rows = head_rows as usize + tail_rows as usize;
        let mut w = DocWriter::new(text_cap, rows, escs)?;
        let mut style = Style::default();
        for seg in &head_segs {
            self.emit(&mut w, input, st, *seg, &mut style, work)?;
        }
        if tail_first > 0 {
            style = tail_style;
            for seg in &tail_segs {
                self.emit(&mut w, input, st, *seg, &mut style, work)?;
            }
        }
        w.finish_with(MAGIC_WINDOW, &[n, head_rows, tail_first, k])
    }

    fn restart_of(&self, st: &ScanState, s: usize, open: bool) -> Restart {
        if open {
            st.restart
        } else {
            self.long[&s].restart
        }
    }

    /// Write one part's rows to `w`; `style` is the style in force at its
    /// start and the one at its end afterwards.
    fn emit(&self, w: &mut DocWriter, input: &[u8], st: &ScanState, seg: Seg, style: &mut Style, work: &mut Work) -> Result<(), String> {
        match seg {
            Seg::Plain { a, b } => {
                build_pieces(w, input, a, b, style)?;
                work.built += (b - a) as u64;
            }
            Seg::Long { s, e, open } => {
                let (restart, ghosts): (Restart, &[Style]) = if open {
                    (st.restart, &st.seen.list[..st.restart.ghosts])
                } else {
                    let lp = &self.long[&s];
                    (lp.restart, &lp.ghosts[..])
                };
                w.begin_row();
                w.note_styles(ghosts)?;
                let mut marks = restart.marks;
                let mut row_style = restart.style;
                scan_pieces(w, input, restart.off, e, &mut row_style, &mut marks, false)?;
                *style = row_style;
                work.built += (e - restart.off) as u64;
            }
        }
        Ok(())
    }
}

// ---- the text ----

/// A growing text: bytes that are appended to, and the window jobs over them.
pub struct Text {
    inner: Mutex<Inner>,
    /// One append at a time (the header says one thread; this keeps a caller
    /// that is wrong from writing the same bytes twice).
    appending: Mutex<()>,
    index: Mutex<Index>,
    work: Mutex<Work>,
    /// The length of the borrowed part, 0 when the text started empty.
    borrowed: usize,
    tn: Tuning,
}

impl Text {
    /// An empty text.
    pub fn new(tn: Tuning) -> Text {
        Text::make(Bytes::Borrowed(NonNull::<u8>::dangling().as_ptr() as *const u8), 0, tn)
    }

    /// A text over `len` bytes at `ptr`, which are not copied until the first
    /// append: they stay alive and unchanged until the text is dropped, or
    /// until the first append and every job submitted before it are done.
    ///
    /// # Safety
    /// `ptr` is valid for reads of `len` bytes for that long (it may be
    /// anything when `len` is 0).
    pub unsafe fn borrowed(ptr: *const u8, len: usize, tn: Tuning) -> Result<Text, String> {
        if len as u64 > doc::MAX_LEN {
            return Err(format!("outtext store: the text is too large ({len} bytes, the limit is {})", u32::MAX));
        }
        if ptr.is_null() && len > 0 {
            return Err("outtext store: NULL bytes with a length".to_string());
        }
        Ok(Text::make(Bytes::Borrowed(ptr), len, tn))
    }

    fn make(bytes: Bytes, len: usize, tn: Tuning) -> Text {
        Text {
            inner: Mutex::new(Inner { bytes, len }),
            appending: Mutex::new(()),
            index: Mutex::new(Index::new()),
            work: Mutex::new(Work::default()),
            borrowed: len,
            tn,
        }
    }

    /// The bytes held.
    pub fn len(&self) -> usize {
        lock(&self.inner).len
    }

    /// Whether the text holds no bytes.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Add `data` at the end. Bytes below the old length are never written, so
    /// a job running over them is not disturbed. Fails, changing nothing, when
    /// the text would pass `u32::MAX` bytes or memory runs out.
    pub fn append(&self, data: &[u8]) -> Result<(), String> {
        if data.is_empty() {
            return Ok(());
        }
        let _one = lock(&self.appending);
        let (bytes, len) = {
            let g = lock(&self.inner);
            (g.bytes.clone(), g.len)
        };
        let need = match len.checked_add(data.len()) {
            Some(n) if n as u64 <= doc::MAX_LEN => n,
            _ => {
                return Err(format!(
                    "outtext store: the text would be too large ({} + {} bytes, the limit is {})",
                    len,
                    data.len(),
                    u32::MAX
                ))
            }
        };
        if let Bytes::Owned(b) = &bytes {
            if need <= b.cap {
                // SAFETY: `len + data.len() <= cap`, and these bytes are past
                // every length a reader holds.
                unsafe { std::ptr::copy_nonoverlapping(data.as_ptr(), b.ptr.as_ptr().add(len), data.len()) };
                lock(&self.inner).len = need;
                return Ok(());
            }
        }
        // Grow: a block of at least twice the capacity, the old bytes copied.
        let old_cap = match &bytes {
            Bytes::Owned(b) => b.cap,
            Bytes::Borrowed(_) => len,
        };
        let cap = need.max(old_cap.saturating_mul(2)).max(MIN_BLOCK).min((doc::MAX_LEN as usize).max(need));
        let nb = Block::new(cap)?;
        // SAFETY: `nb` holds `cap >= need` bytes; the old bytes are read for
        // `len` (alive: this call holds `bytes`), the new ones are `data`.
        unsafe {
            if len > 0 {
                let src = match &bytes {
                    Bytes::Owned(b) => b.ptr.as_ptr() as *const u8,
                    Bytes::Borrowed(p) => *p,
                };
                std::ptr::copy_nonoverlapping(src, nb.ptr.as_ptr(), len);
            }
            std::ptr::copy_nonoverlapping(data.as_ptr(), nb.ptr.as_ptr().add(len), data.len());
        }
        let mut g = lock(&self.inner);
        g.bytes = Bytes::Owned(Arc::new(nb));
        g.len = need;
        Ok(())
    }

    /// The window doc over the first `len` bytes: kind 1538's job. It equals
    /// `build_window` over those bytes.
    pub fn window(&self, len: usize, head: u32, tail: u32) -> Result<Vec<u8>, String> {
        let snap = {
            let g = lock(&self.inner);
            Snap { bytes: g.bytes.clone(), len: g.len }
        };
        if len > snap.len {
            return Err(format!("outtext store window: the length {len} is past the store's {} bytes", snap.len));
        }
        let full = snap.slice();
        let cx = Cx { tn: self.tn, borrowed: self.borrowed };
        let mut work = Work::default();
        let r = {
            let mut g = lock(&self.index);
            if self.index.is_poisoned() {
                // A job panicked in the middle of an update: start over.
                *g = Index::new();
                self.index.clear_poison();
            }
            g.window(&cx, full, len, head, tail, &mut work)
        };
        lock(&self.work).add(&work);
        r
    }

    /// What the jobs have read since the last call, zeroed.
    pub fn take_work(&self) -> Work {
        std::mem::take(&mut *lock(&self.work))
    }
}

/// Run a kind 1538 request: 24 bytes in native byte order, `{ u64 text (the
/// address of a `jnv_text`), u64 len, u32 head, u32 tail }`. The errors are a
/// request of another length, a NULL text, and a length past the store's.
pub fn run_request(req: &[u8]) -> Result<Vec<u8>, String> {
    let Ok(req) = <&[u8; STORE_REQUEST_LEN]>::try_from(req) else {
        return Err(format!("outtext store window: the request is {STORE_REQUEST_LEN} bytes, got {}", req.len()));
    };
    let word = |at: usize| {
        let mut b = [0u8; 8];
        b.copy_from_slice(&req[at..at + 8]);
        u64::from_ne_bytes(b)
    };
    let text = word(0);
    let len = word(8);
    let head = u32::from_ne_bytes([req[16], req[17], req[18], req[19]]);
    let tail = u32::from_ne_bytes([req[20], req[21], req[22], req[23]]);
    if text == 0 {
        return Err("outtext store window: the request has no store (the address is 0)".to_string());
    }
    let Ok(addr) = usize::try_from(text) else {
        return Err(format!("outtext store window: the store address {text:#x} does not fit this platform"));
    };
    let Ok(len) = usize::try_from(len) else {
        return Err(format!("outtext store window: the length {len} does not fit this platform"));
    };
    // SAFETY: the caller keeps the store alive until the job's completion is
    // polled (the header's memory rule; the contract of
    // `jnv_outtext_store_req`). Checked above: the address is not 0.
    let store = unsafe { &*(addr as *const Text) };
    store.window(len, head, tail)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_append_writes_only_past_the_length_and_growth_copies() {
        let t = Text::new(Tuning::default());
        t.append(b"abc").unwrap();
        let snap = { let g = lock(&t.inner); Snap { bytes: g.bytes.clone(), len: g.len } };
        let first = snap.slice().to_vec();
        for i in 0..5000 {
            t.append(format!("line {i}\n").as_bytes()).unwrap();
            // The old snapshot still reads its bytes, whether or not the
            // block it holds was replaced.
            assert_eq!(snap.slice(), &first[..]);
        }
        assert_eq!(&{ let g = lock(&t.inner); Snap { bytes: g.bytes.clone(), len: g.len } }.slice()[..5], b"abcli");
    }

    #[test]
    fn a_borrowed_text_is_copied_once_by_the_first_append() {
        let mut backing = b"borrowed\n".to_vec();
        let t = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), Tuning::default()) }.unwrap();
        assert!(matches!(lock(&t.inner).bytes, Bytes::Borrowed(_)));
        t.append(b"more").unwrap();
        assert!(matches!(lock(&t.inner).bytes, Bytes::Owned(_)));
        backing.iter_mut().for_each(|b| *b = 0);
        let doc = t.window(13, 5, 5).unwrap();
        assert_eq!(doc, build_window(b"borrowed\nmore", 5, 5).unwrap());
    }

    /// A job that panicked in the middle of an update leaves the index
    /// poisoned and maybe half changed: the next job starts it over and still
    /// gives the right doc.
    #[test]
    fn a_poisoned_index_is_started_over() {
        let text = b"a\n\x1b[31mb\rc\nd\x1b[3";
        let t = Arc::new(Text::new(Tuning::default()));
        t.append(&text[..8]).unwrap();
        assert_eq!(t.window(8, 1, 1).unwrap(), build_window(&text[..8], 1, 1).unwrap());
        let t2 = t.clone();
        let r = std::thread::spawn(move || {
            let mut g = t2.index.lock().unwrap();
            g.front.pos = usize::MAX / 2;
            panic!("a job panicked with the index half changed");
        })
        .join();
        assert!(r.is_err());
        assert!(t.index.is_poisoned());
        t.append(&text[8..]).unwrap();
        assert_eq!(t.window(text.len(), 1, 2).unwrap(), build_window(text, 1, 2).unwrap());
        assert!(!t.index.is_poisoned());
        assert_eq!(t.window(8, 1, 1).unwrap(), build_window(&text[..8], 1, 1).unwrap());
    }

    /// The styles a piece wrote are listed once each, in the order they first
    /// came, however many there are (past eight the lookup is a hash set).
    #[test]
    fn seen_lists_each_style_once_in_first_come_order() {
        let style = |n: u32| Style { fg: 0x0100_0000 | n, ..Style::default() };
        let mut seen = Seen::default();
        let mut want = Vec::new();
        for round in 0..3 {
            for n in 0..40u32 {
                let n = if round == 1 { 39 - n } else { n };
                seen.note(style(n));
                seen.note(style(n));
                if !want.contains(&style(n)) {
                    want.push(style(n));
                }
            }
        }
        assert_eq!(seen.list, want);
        assert_eq!(seen.list.len(), 40);
        seen.clear();
        assert!(seen.list.is_empty() && seen.set.is_none());
        seen.note(style(5));
        assert_eq!(seen.list, vec![style(5)]);
    }

    #[test]
    fn a_text_past_u32_max_is_refused() {
        let t = Text::new(Tuning::default());
        assert!(unsafe { Text::borrowed(std::ptr::null(), 1, Tuning::default()) }.is_err());
        assert!(unsafe { Text::borrowed(std::ptr::null(), (u32::MAX as usize) + 1, Tuning::default()) }.is_err());
        t.append(b"x").unwrap();
        assert!(t.window(2, 1, 1).is_err());
    }
}
