//! The window doc (job kind 1537, `JNV_KIND_OUTTEXT_WINDOW`, ABI 1.2): the
//! rows of a text that a capped output shows, built without building the
//! rest.
//!
//! A notebook output that has more rows than the cap shows its first rows
//! (the head) and its last rows (the tail) and hides the rows between. A
//! stream of 20,000 colored rows cut to 505 rows needs 505 rows built, not
//! 20,000: the row rule runs only over the lines shown. What the hidden rows
//! leave behind is the style they end in, which the first tail row starts
//! with; that is computed exactly, without building them (see the carry
//! below).
//!
//! # The doc
//!
//! The `JNO1` layout of the parent module with 16 more header bytes, little
//! endian `u32` fields:
//!
//! ```text
//! offset 0   "JNOW"
//! offset 4   nrows       entries in the doc: head_rows + the tail rows (0 allowed)
//! offset 8   nspans
//! offset 12  nstyles
//! offset 16  text_len
//! offset 20  flags       bit 0 BLANK over the entries only
//! offset 24  npieces     n, the text's piece count (at least 1)
//! offset 28  head_rows   pieces 1..head_rows are entries 1..head_rows
//! offset 32  tail_first  0, or the piece of entry head_rows + 1; entries go on, one per piece, to `last`
//! offset 36  last        k: the last piece whose row has a visible byte (0: none)
//! offset 40  rows[nrows], spans, styles, text: exactly as JNO1
//! ```
//!
//! An entry's text and spans equal the row of the same piece in the full
//! doc. Every row after `last` is empty with no spans (and has no entry past
//! `head_rows`); the rows between the head and the tail are hidden.
//!
//! # The region rule
//!
//! `region(n, k, head, tail)` gives `(head_rows, tail_first)`: with
//! `h = min(head, n)`, if `tail == 0` or `k <= h` the head takes `h` rows and
//! there is no tail; otherwise the tail starts at `t0 = max(h + 1, k + 1 -
//! tail)`, and when `t0 == h + 1` the head and the tail touch, so one region
//! runs from the first row to `k` and nothing is hidden.
//!
//! # The request
//!
//! The request is 24 bytes in native byte order: `{ uint64 text, uint64 len,
//! uint32 head, uint32 tail }`, where `text` is the address of `len` bytes
//! the caller keeps alive and unchanged while the job can read them. The text
//! goes in by pointer so that a multi-megabyte stream is never copied to be
//! asked about. The header's memory rule gives the lifetime: for `jnv_call`,
//! the call; for `jnv_submit`, until `jnv_poll` has returned the job's
//! `jnv_done` (or for the rest of the process after `jnv_close`), with or
//! without `JNV_FLAG_COPY`, which copies the request only. The kind runs the
//! same way on a worker thread and in a call.
//!
//! # The carry
//!
//! Every SGR parameter sets each field of a style to a constant or leaves it
//! alone, so what a run of SGR sequences does is an [`Effect`] (per field:
//! set to a value, or kept), and effects compose, the later one winning. The
//! hidden bytes are read backward in blocks of whole pieces (4 KiB, doubling
//! up to 1 MiB), each block forward, and the read stops as soon as the
//! composed effect sets every field: a full reset (`ESC[0m`, `ESC[m`), which
//! ends the rows of most logs, stops it in the first block. A log that never
//! resets as a whole (Julia's `printstyled` clears bold and the color field
//! by field) reads every hidden escape, which is still far less than
//! building the rows. The sequences colored logs write (codes of up to three
//! digits joined by `;`, among them `38;5;n` and `38;2;r;g;b` with colors up
//! to 255) are read by [`run_effect`] straight into an effect; a CSI that is
//! not an SGR (`ESC[K`, `ESC[2K`, `ESC[?25l`, the escapes of a progress line
//! redrawn in place) is skipped where it ends; anything else goes through the
//! escape grammar like the full build, so the escape boundaries, and with
//! them the style, are the same. A piece's end, which the grammar needs, is
//! found once per piece, never once per escape: a piece can hold thousands.

use super::doc::{self, to_u32, DocWriter};
use super::scan::{esc_at, next_control, Esc};
use super::sgr::{run_effect, simple_table, Effect, Style};
use super::{build_pieces, decode_with, rd, Decoded, RowMarks};

/// The first four bytes of a window doc.
pub const MAGIC_WINDOW: [u8; 4] = *b"JNOW";
/// Bytes before the rows of a window doc.
pub const WINDOW_HEADER_LEN: usize = 40;
/// Bytes of the request of kind 1537.
pub const REQUEST_LEN: usize = 24;

/// The first block of the carry's backward read, in bytes.
const FIRST_BLOCK: usize = 4096;
/// The largest block of the carry's backward read, in bytes.
const MAX_BLOCK: usize = 1 << 20;

/// The header of a window doc, as a caller reads it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Window {
    /// The text's piece count (rows of the full doc).
    pub npieces: u32,
    /// Pieces `1..=head_rows` are the first entries.
    pub head_rows: u32,
    /// 0, or the piece of entry `head_rows + 1`; the entries go on, one per
    /// piece, to `last`.
    pub tail_first: u32,
    /// The last piece whose row has a visible byte, 0 for none.
    pub last: u32,
}

/// The head and tail regions: `(head_rows, tail_first)` for a text of `n`
/// pieces whose last visible one is `k`, with a head cap and a tail cap.
pub fn region(n: u32, k: u32, head: u32, tail: u32) -> (u32, u32) {
    let h = head.min(n);
    if tail == 0 || k <= h {
        return (h, 0);
    }
    let t0 = (h as u64 + 1).max((k as u64 + 1).saturating_sub(tail as u64));
    if t0 == h as u64 + 1 {
        (k, 0)
    } else {
        (h, t0 as u32)
    }
}

/// How many characters `run` adds to a row that holds `chars`: `pop_char` takes
/// one at a time, and one starts at a byte that is no UTF-8 continuation byte or
/// at the row start.
pub(crate) fn chars_in(run: &[u8], chars: usize) -> usize {
    let starts = run.iter().filter(|&&b| b & 0xc0 != 0x80).count();
    starts + usize::from(chars == 0 && run[0] & 0xc0 == 0x80)
}

/// Whether the row of the piece `input[s..e]` (no line feed inside, `e` at
/// its line feed or the end) holds a visible byte: the row rule of
/// `build_pieces` with no row written, since a program can clear what it wrote
/// (`RowMarks`) or take it back with backspaces, so the last bytes of the piece
/// decide. The row is only counted, in characters.
pub(crate) fn has_visible(input: &[u8], s: usize, e: usize) -> bool {
    let piece = &input[..e];
    let mut marks = RowMarks::default();
    let mut chars = 0usize;
    let mut i = s;
    while i < e {
        let at = next_control(&piece[i..]).map_or(e, |o| i + o);
        if at > i {
            if marks.run() {
                chars = 0;
            }
            chars += chars_in(&piece[i..at], chars);
        }
        if at == e {
            break;
        }
        match piece[at] {
            b'\r' => {
                if marks.carriage_return() {
                    chars = 0;
                }
                i = at + 1;
            }
            0x08 => {
                if marks.backspace() {
                    chars = chars.saturating_sub(1);
                }
                i = at + 1;
            }
            0x1b => {
                let (end, esc) = esc_at(piece, at);
                if let Esc::Erase(kind) = esc {
                    if marks.erase(kind) {
                        chars = 0;
                    }
                }
                i = end;
            }
            _ => i = at + 1,
        }
    }
    chars > 0
}

/// The last piece with a visible byte: its 1-based index (0 for none) and
/// byte range.
pub(crate) fn last_visible_piece(input: &[u8], n: u32) -> (u32, usize, usize) {
    let mut e = input.len();
    let mut p = n;
    loop {
        let s = memchr::memrchr(b'\n', &input[..e]).map_or(0, |i| i + 1);
        if has_visible(input, s, e) {
            return (p, s, e);
        }
        if s == 0 || p <= 1 {
            return (0, 0, 0);
        }
        e = s - 1;
        p -= 1;
    }
}

/// The next ESC at or after `from`: a short look at the bytes right there
/// first (in a colored log the next escape is usually a few bytes on), then
/// `memchr`.
#[inline(always)]
fn next_esc(hay: &[u8], from: usize) -> Option<usize> {
    let near = (from + 12).min(hay.len());
    for (k, &b) in hay[from..near].iter().enumerate() {
        if b == 0x1b {
            return Some(from + k);
        }
    }
    if near == hay.len() {
        return None;
    }
    memchr::memchr(0x1b, &hay[near..]).map(|o| near + o)
}

/// The effect of the escape sequences in `input[s..e]`, which holds whole
/// pieces (`s` is 0 or just after a line feed, `e` is the length of the
/// input or just after a line feed), read forward.
fn block_effect(input: &[u8], s: usize, e: usize) -> Effect {
    let table = simple_table();
    let hay = &input[s..e];
    let n = hay.len();
    let mut eff = Effect::default();
    let mut i = 0;
    // Where the piece that holds the escape being read ends (its line feed,
    // or `n`): found once per piece, when the first escape that needs it
    // comes, as `build_pieces` does, not once per escape. A piece may hold
    // thousands of escapes that are not SGR (`CR ESC [ K` redrawn by a
    // progress line), and a search per escape would read the rest of the
    // piece each time. Starts at 0, so the first escape searches; an escape
    // at or past it is in a later piece.
    let mut piece_end = 0usize;
    while i < n {
        let Some(at) = next_esc(hay, i) else { break };
        // The sequences logs write (`ESC [ 31 m`, `ESC [ 1;31 m`,
        // `ESC [ 38;5;208 m`, `ESC [ 38;2;r;g;b m`): esc_at reads exactly
        // these as an SGR with those parameters, and run_effect gives their
        // effect without running `apply`.
        let a = at + 1;
        if a < n && hay[a] == b'[' {
            // One code of one to three digits, the commonest by far.
            let mut j = a + 1;
            let mut p = 0usize;
            while j < n && j < a + 4 && hay[j].is_ascii_digit() {
                p = p * 10 + (hay[j] - b'0') as usize;
                j += 1;
            }
            if j > a + 1 && j < n && hay[j] == b'm' {
                eff = eff.then(table[p]);
                i = j + 1;
                continue;
            }
            // Codes joined by `;`, 256-color and 24-bit colors.
            if let Some((one, end)) = run_effect(hay, a + 1, table) {
                eff = eff.then(one);
                i = end;
                continue;
            }
            // A CSI that is not an SGR and has no intermediate byte
            // (`ESC [ K`, `ESC [ 2 K`, `ESC [ ? 25 l`, `ESC [ 10 ; 20 H`),
            // the commonest escapes of a progress line: parameter bytes and
            // a final byte other than `m`, removed with no effect. The same
            // end `esc_at` gives; a line feed or the end of the block before
            // a final byte leaves it to `esc_at`.
            let mut j = a + 1;
            while j < n && (0x30..=0x3f).contains(&hay[j]) {
                j += 1;
            }
            if j < n && (0x40..=0x7e).contains(&hay[j]) && hay[j] != b'm' {
                i = j + 1;
                continue;
            }
        }
        if at >= piece_end {
            piece_end = memchr::memchr(b'\n', &hay[at..]).map_or(n, |o| at + o);
        }
        let (end, esc) = esc_at(&hay[..piece_end], at);
        if let Esc::Sgr(params) = esc {
            eff = eff.then(Effect::of(params));
        }
        i = end;
    }
    eff
}

/// What the hidden bytes `input[lo..hi]` (whole pieces) do to the style:
/// read backward in blocks, each forward, until every field is set.
fn carry(input: &[u8], lo: usize, hi: usize) -> Effect {
    carry_blocks(input, lo, hi, FIRST_BLOCK, MAX_BLOCK).0
}

/// [`carry`] with the block sizes given (the tests use small ones to join
/// many blocks), and the bytes read.
fn carry_blocks(input: &[u8], lo: usize, hi: usize, first: usize, max: usize) -> (Effect, usize) {
    let mut acc = Effect::default();
    let mut end = hi;
    let mut size = first.max(1);
    while end > lo && !acc.full() {
        let mut start = end.saturating_sub(size).max(lo);
        if start > lo {
            // Back to a piece start.
            start = memchr::memrchr(b'\n', &input[lo..start]).map_or(lo, |o| lo + o + 1);
        }
        acc = block_effect(input, start, end).then(acc);
        end = start;
        size = size.saturating_mul(2).min(max.max(1));
    }
    (acc, hi - end)
}

/// The style at `hi` from the style `base` at `lo` (whole pieces between), the
/// bytes read, and, when the read had to go all the way back to `lo` (no
/// full reset on the way, so every block was read), the exact style at the
/// start of each block it read: composed forward from the blocks' effects,
/// which cost nothing more. The store keeps those, so the next carry that
/// ends anywhere between `lo` and `hi` reads one block at most.
pub(crate) fn carry_marks(input: &[u8], lo: usize, hi: usize, base: Style) -> (Style, usize, Vec<(usize, Style)>) {
    let mut acc = Effect::default();
    let mut blocks: Vec<(usize, Effect)> = Vec::new();
    let mut end = hi;
    let mut size = FIRST_BLOCK.max(1);
    while end > lo && !acc.full() {
        let mut start = end.saturating_sub(size).max(lo);
        if start > lo {
            start = memchr::memrchr(b'\n', &input[lo..start]).map_or(lo, |o| lo + o + 1);
        }
        let e = block_effect(input, start, end);
        blocks.push((start, e));
        acc = e.then(acc);
        end = start;
        size = size.saturating_mul(2).min(MAX_BLOCK.max(1));
    }
    let read = hi - end;
    if end != lo {
        return (acc.apply_to(base), read, Vec::new());
    }
    let mut marks = Vec::with_capacity(blocks.len());
    let mut style = base;
    for &(start, e) in blocks.iter().rev() {
        if start != lo {
            marks.push((start, style));
        }
        style = e.apply_to(style);
    }
    (style, read, marks)
}

/// The window doc of `input` for a head cap and a tail cap: the kind 1537
/// job after its request is read.
pub fn build_window(input: &[u8], head: u32, tail: u32) -> Result<Vec<u8>, String> {
    if input.len() as u64 > doc::MAX_LEN {
        return Err(format!("outtext: input too large ({} bytes, the limit is {})", input.len(), u32::MAX));
    }
    let n = to_u32(memchr::memchr_iter(b'\n', input).count() + 1, "row count")?;
    let (k, k_start, k_end) = last_visible_piece(input, n);
    let (head_rows, tail_first) = region(n, k, head, tail);
    let tail_rows = if tail_first > 0 { k - tail_first + 1 } else { 0 };

    // The head: pieces 1..=head_rows, bytes [0, r1_end).
    let r1_end = match head_rows {
        0 => 0,
        h => memchr::memchr_iter(b'\n', input).nth(h as usize - 1).unwrap_or(input.len()),
    };
    // The tail: pieces tail_first..=k, bytes [r2_start, k_end). The pieces
    // before piece k are found by walking back from its start.
    let r2_start = if tail_first > 0 {
        let mut s = k_start;
        for _ in 1..tail_rows {
            s = memchr::memrchr(b'\n', &input[..s - 1]).map_or(0, |i| i + 1);
        }
        s
    } else {
        0
    };
    let r2_len = if tail_first > 0 { k_end - r2_start } else { 0 };
    let escs = memchr::memchr_iter(0x1b, &input[..r1_end]).count()
        + if tail_first > 0 { memchr::memchr_iter(0x1b, &input[r2_start..k_end]).count() } else { 0 };
    let rows = head_rows as usize + tail_rows as usize;
    let mut w = DocWriter::new(r1_end + r2_len, rows, escs)?;

    let mut style = Style::default();
    if head_rows > 0 {
        build_pieces(&mut w, input, 0, r1_end, &mut style)?;
    }
    if tail_first > 0 {
        // The hidden pieces: head_rows + 1 up to just before tail_first.
        let hidden_start = if head_rows == 0 { 0 } else { r1_end + 1 };
        style = carry(input, hidden_start, r2_start).apply_to(style);
        build_pieces(&mut w, input, r2_start, k_end, &mut style)?;
    }
    w.finish_with(MAGIC_WINDOW, &[n, head_rows, tail_first, k])
}

/// Run a kind 1537 request: 24 bytes in native byte order, `{ u64 text
/// address, u64 len, u32 head, u32 tail }`. The errors are a request of
/// another length, a length past `u32::MAX`, a null text with a length.
pub fn run_request(req: &[u8]) -> Result<Vec<u8>, String> {
    let Ok(req) = <&[u8; REQUEST_LEN]>::try_from(req) else {
        return Err(format!("outtext window: the request is {REQUEST_LEN} bytes, got {}", req.len()));
    };
    let word = |at: usize, n: usize| {
        let mut b = [0u8; 8];
        b[..n].copy_from_slice(&req[at..at + n]);
        b
    };
    let text = u64::from_ne_bytes(word(0, 8));
    let len = u64::from_ne_bytes(word(8, 8));
    let head = u32::from_ne_bytes([req[16], req[17], req[18], req[19]]);
    let tail = u32::from_ne_bytes([req[20], req[21], req[22], req[23]]);
    if len > doc::MAX_LEN {
        return Err(format!("outtext window: the text is too large ({len} bytes, the limit is {})", u32::MAX));
    }
    if text == 0 && len > 0 {
        return Err(format!("outtext window: the request has no text (the address is 0 for {len} bytes)"));
    }
    let input: &[u8] = if len == 0 {
        &[]
    } else {
        let Ok(addr) = usize::try_from(text) else {
            return Err(format!("outtext window: the text address {text:#x} does not fit this platform"));
        };
        // SAFETY: the caller keeps the `len` bytes at `text` alive and
        // unchanged while this runs (the header's memory rule for a
        // `jnv_call`, and for a `jnv_submit` until `jnv_poll` returned the
        // job; the contract of `jnv_outtext_req`). Checked above: the request
        // has its length, `text` is not null and `len` fits a `u32`.
        unsafe { std::slice::from_raw_parts(addr as *const u8, len as usize) }
    };
    build_window(input, head, tail)
}

/// Take a window doc apart: [`super::decode`]'s checks of the rows, spans,
/// styles and the flag, then the invariants of the window: `npieces >= 1`,
/// `head_rows <= npieces`, `last <= npieces`, `tail_first` 0 or in
/// `head_rows + 2..=last`, `nrows == head_rows + (last - tail_first + 1)`
/// for a tail, a text at piece `last` and none after it. For tests and Rust
/// callers.
pub fn decode_window(doc: &[u8]) -> Result<(Decoded, Window), String> {
    let d = decode_with(doc, &MAGIC_WINDOW, WINDOW_HEADER_LEN, true)?;
    let w = Window { npieces: rd(doc, 24)?, head_rows: rd(doc, 28)?, tail_first: rd(doc, 32)?, last: rd(doc, 36)? };
    if w.npieces < 1 {
        return Err("outtext window doc: no pieces".to_string());
    }
    if w.head_rows > w.npieces {
        return Err(format!("outtext window doc: head_rows {} past the {} pieces", w.head_rows, w.npieces));
    }
    if w.last > w.npieces {
        return Err(format!("outtext window doc: last {} past the {} pieces", w.last, w.npieces));
    }
    if w.tail_first != 0 && !(w.head_rows as u64 + 1 < w.tail_first as u64 && w.tail_first <= w.last) {
        return Err(format!(
            "outtext window doc: tail_first {} with head_rows {} and last {}",
            w.tail_first, w.head_rows, w.last
        ));
    }
    let tail_rows = if w.tail_first > 0 { (w.last - w.tail_first + 1) as u64 } else { 0 };
    if d.rows.len() as u64 != w.head_rows as u64 + tail_rows {
        return Err(format!(
            "outtext window doc: {} entries but head_rows {} and last {} make {}",
            d.rows.len(),
            w.head_rows,
            w.last,
            w.head_rows as u64 + tail_rows
        ));
    }
    // The entry of piece `last` holds text, and no entry of a later piece does.
    let last_entry = if w.last == 0 {
        None
    } else if w.last <= w.head_rows {
        Some(w.last as usize - 1)
    } else if w.tail_first > 0 {
        Some(w.head_rows as usize + (w.last - w.tail_first) as usize)
    } else {
        None
    };
    if let Some(e) = last_entry {
        if d.rows[e].is_empty() {
            return Err(format!("outtext window doc: the row at last ({}) is empty", w.last));
        }
    }
    for e in (w.last as usize).min(w.head_rows as usize)..w.head_rows as usize {
        if !d.rows[e].is_empty() {
            return Err(format!("outtext window doc: entry {} holds text after last ({})", e + 1, w.last));
        }
    }
    Ok((d, w))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::outtext::scan::testgen::{random_input, Rng};
    use crate::outtext::sgr::{A_BOLD, A_DIM, A_ITALIC, A_REVERSE, A_STRIKE, COLOR_INDEX, COLOR_RGB, UL_SHIFT};
    use crate::outtext::{build, decode, Decoded, Style};

    fn full(input: &[u8]) -> Decoded {
        decode(&build(input).unwrap()).unwrap()
    }

    fn u32_at(d: &[u8], off: usize) -> u32 {
        u32::from_le_bytes(d[off..off + 4].try_into().unwrap())
    }

    /// Every rule of 3.2 against the full doc of the same text.
    fn check_window(input: &[u8], head: u32, tail: u32) {
        let ctx = || format!("input {:?} head {head} tail {tail}", String::from_utf8_lossy(input));
        let bytes = build_window(input, head, tail).unwrap_or_else(|e| panic!("{}: {e}", ctx()));
        assert_eq!(bytes.as_ptr() as usize % 4, 0, "{}", ctx());
        assert_eq!(&bytes[..4], b"JNOW", "{}", ctx());
        let (d, w) = decode_window(&bytes).unwrap_or_else(|e| panic!("{}: {e}", ctx()));
        let f = full(input);
        let n = f.rows.len();
        assert_eq!(w.npieces as usize, n, "{}", ctx());
        let last = f.rows.iter().rposition(|r| !r.is_empty()).map_or(0, |i| i + 1);
        assert_eq!(w.last as usize, last, "{}", ctx());
        assert_eq!((w.head_rows, w.tail_first), region(n as u32, last as u32, head, tail), "{}", ctx());
        let tail_rows = if w.tail_first > 0 { (w.last - w.tail_first + 1) as usize } else { 0 };
        assert_eq!(d.rows.len(), w.head_rows as usize + tail_rows, "{}", ctx());
        assert_eq!(u32_at(&bytes, 4) as usize, d.rows.len(), "{}", ctx());
        assert_eq!(u32_at(&bytes, 24) as usize, n, "{}", ctx());
        assert_eq!(u32_at(&bytes, 28), w.head_rows, "{}", ctx());
        assert_eq!(u32_at(&bytes, 32), w.tail_first, "{}", ctx());
        assert_eq!(u32_at(&bytes, 36), w.last, "{}", ctx());
        let want = 40
            + 16 * d.rows.len()
            + 12 * d.spans.iter().map(|s| s.len()).sum::<usize>()
            + 16 * d.styles.len()
            + d.rows.iter().map(|r| r.len()).sum::<usize>();
        assert_eq!(bytes.len(), want, "{}", ctx());
        let mut piece_of_entry: Vec<usize> = (1..=w.head_rows as usize).collect();
        if w.tail_first > 0 {
            piece_of_entry.extend(w.tail_first as usize..=w.last as usize);
        }
        assert_eq!(piece_of_entry.len(), d.rows.len(), "{}", ctx());
        for (e, &p) in piece_of_entry.iter().enumerate() {
            assert_eq!(d.rows[e], f.rows[p - 1], "{}: entry {e} (piece {p}) text", ctx());
            assert_eq!(d.spans[e], f.spans[p - 1], "{}: entry {e} (piece {p}) spans", ctx());
        }
        for p in last..n {
            assert!(f.rows[p].is_empty() && f.spans[p].is_empty(), "{}: row {} after last is not empty", ctx(), p + 1);
        }
        // The BLANK flag covers the entries only.
        let blank = d.rows.iter().all(|r| r.iter().all(|&b| matches!(b, b' ' | b'\t')));
        assert_eq!(d.blank, blank, "{}", ctx());
    }

    fn idx(n: u32) -> Style {
        Style { fg: COLOR_INDEX | n, ..Style::default() }
    }

    /// The text and spans of the last entry of the window of `input`.
    fn last_entry(input: &[u8], head: u32, tail: u32) -> (String, Vec<(u32, u32, Style)>) {
        let bytes = build_window(input, head, tail).unwrap();
        let (d, _) = decode_window(&bytes).unwrap();
        let i = d.rows.len() - 1;
        (String::from_utf8(d.rows[i].clone()).unwrap(), d.spans[i].clone())
    }

    /// `head`, then `hidden` (each a piece), then `tail`, as pieces.
    fn text(head: &str, hidden: &[&str], tail: &str) -> Vec<u8> {
        let mut v = String::new();
        v.push_str(head);
        v.push('\n');
        for h in hidden {
            v.push_str(h);
            v.push('\n');
        }
        v.push_str(tail);
        v.into_bytes()
    }

    #[test]
    fn region_table() {
        let u = u32::MAX;
        for (n, k, head, tail, want) in [
            (1, 0, 0, 0, (0, 0)),
            (1, 1, 0, 0, (0, 0)),
            (1, 1, 1, 1, (1, 0)),
            (5, 5, 2, 2, (2, 4)),
            (5, 5, 2, 3, (5, 0)),
            (5, 3, 2, 2, (3, 0)),
            (5, 1, 3, 2, (3, 0)),
            (10, 10, 3, 0, (3, 0)),
            (10, 10, 0, 1, (0, 10)),
            (10, 10, 0, 0, (0, 0)),
            (20000, 20000, 507, 5, (507, 19996)),
            (20000, 10, 507, 5, (507, 0)),
            (3, 3, u, u, (3, 0)),
            (u, u, 0, u, (u, 0)),
        ] {
            assert_eq!(region(n, k, head, tail), want, "region({n}, {k}, {head}, {tail})");
        }
        // No overflow at the top of the range, whatever the arguments.
        for a in [0, 1, 2, u - 1, u] {
            for b in [0, 1, 2, u - 1, u] {
                for c in [0, 1, 2, u - 1, u] {
                    for d in [0, 1, 2, u - 1, u] {
                        let (n, k) = (a.max(1), b.min(a.max(1)));
                        let (h, t) = region(n, k, c, d);
                        assert!(h <= n, "head rows {h} past {n}");
                        assert!(t == 0 || (h + 1 < t && t <= k), "tail_first {t} with head rows {h}, last {k}");
                    }
                }
            }
        }
    }

    #[test]
    fn constants_match_the_format() {
        assert_eq!(MAGIC_WINDOW, *b"JNOW");
        assert_eq!(WINDOW_HEADER_LEN, 40);
        assert_eq!(REQUEST_LEN, 24);
    }

    #[test]
    fn a_window_of_the_documented_example() {
        let bytes = build_window(b"a\nb\nc", 1, 1).unwrap();
        // 40 + 2 rows of 16 + the text "ac".
        assert_eq!(bytes.len(), 74);
        assert_eq!(&bytes[..4], b"JNOW");
        assert_eq!(
            (u32_at(&bytes, 4), u32_at(&bytes, 8), u32_at(&bytes, 12), u32_at(&bytes, 16), u32_at(&bytes, 20)),
            (2, 0, 0, 2, 0)
        );
        assert_eq!((u32_at(&bytes, 24), u32_at(&bytes, 28), u32_at(&bytes, 32), u32_at(&bytes, 36)), (3, 1, 3, 3));
        assert_eq!((u32_at(&bytes, 40), u32_at(&bytes, 44)), (0, 1));
        assert_eq!((u32_at(&bytes, 56), u32_at(&bytes, 60)), (1, 1));
        assert_eq!(&bytes[72..], b"ac");
        let (d, w) = decode_window(&bytes).unwrap();
        assert_eq!(w, Window { npieces: 3, head_rows: 1, tail_first: 3, last: 3 });
        assert_eq!(d.rows, vec![b"a".to_vec(), b"c".to_vec()]);
    }

    /// Texts of the other tests of this module and of scan.rs, mod.rs and
    /// sgr.rs: every window of each equals the full doc.
    fn literal_inputs() -> Vec<Vec<u8>> {
        let mut v: Vec<Vec<u8>> = [
            "", "\n", "a\nb\n", "\n\n\n", "one", "abc\r", "abc\rX", "abc\r\r", "\rabc", "a\r\x1b[0m", "a\r\n", "0\r1\r2\r",
            "a\r\x1b[2Kb", "abc\r\ndef\r\n", "abc\r\r\ndef", "\r 10%|█         | 1/10\r 20%|██        | 2/10", "x\ry\rz\nw",
            "\x1b[31mabc\rdef", "\x1b[31ma\nb\x1b[0m", "\x1b[31mabc\r\x1b[0mdef", "\x1b[31mab\x1b[31mcd",
            "\x1b[31mab\x1b[0m\x1b[31mcd", "\x1b[31mab\x1b[32mcd", "\x1b[31mab\x1b[0mcd\x1b[31mef", "  \t", "\x1b[31m\x1b[0m",
            "abc\r   ", " \n\t\n", "\x0b\x0c", "a", "  \na", "\x00", "\u{a0}", "\x1b[31m  x", "a\x1b[2Kb", "a\x1b[?25lb\x1b[?25h",
            "\x1b]8;;http://x.y/\x07link\x1b]8;;\x07", "\x1b]8;;http://x.y/\x1b\\link\x1b]8;;\x1b\\", "\x1b[2~k", "\x1b(Bplain",
            "\x1b7a\x1b8b\x1bMc", "a\x1bPq#0\x1b\\b", "a\x1b_Ga=T;AAAA\x1b\\b", "a\x1b", "a\x1b\x1b[31mb", "\x1b[31",
            "\x1b[31\nm", "\x1b]0;title", "x\x1b]0;title\ny", "a\x00b\x08c\x7fd\x07e", "\x1b[3\x07m",
            "caf\u{e9} \u{6f22}\u{5b57} \u{1f600} \u{5e9}\u{5dc}\u{5d5}\u{5dd} e\u{301}", "\x1b[?1mx", "\x1b[>4;1mx", "\x1b[<1mx",
            "\x1b[=1mx", "\x1b[1 mx", "\x1b[1\"mx", "\x1b[!px", "\x1b[7;38;2;1;2;3;48;5;200mx", "a\x1b[31m", "\x1b[1m\n\n\x1b[0mz",
            "\x1b[1m\nb\nc\x1b[0md", "\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m", "\x1b[31m", "\x1b[m", "\x1b[1;38;5;196m",
            "\x1b[4:3m", "\x1b[38;2;1;2;3mtext", "ab\x1b[31mcd", "\x1b[2K", "\x1b[?25l", "\x1b[?25h rest", "\x1b[1 q", "\x1b[2~",
            "\x1b[10;20H", "\x1b[1;2;3A", "\x1b[0J", "\x1b[1:2:3m", "\x1b[1:2:3A", "\x1b[", "\x1b[ 1m", "\x1b[3\x1b[31m", "\x1b[3\rm",
            "\x1b[3\u{e9}", "\x1b[\x7f", "\x1b[3\x01", "\x1b[ ", "\x1b]0;title\x07rest", "\x1b]8;;http://x\x1b\\tail",
            "\x1b]0;ti\x1b[31m", "\x1b]0;ti\rX", "\x1b]0;t\x1b", "\x1b]", "\x1b]\x07", "\x1bPq#0;2;0;0;0\x1b\\", "\x1bXsos text\x07!",
            "\x1b^private\x1b\\!", "\x1b_Ga=T;AAAA\x1b\\!", "\x1bPunterminated dcs", "\x1b]0;a\x01b\x7fc\x07", "\x1b]0;\u{e9}\x07x",
            "\x1b(B", "\x1b#8", "\x1b F", "\x1b(0", "\x1b((", "\x1b(", "\x1b(\x01x", "\x1b7", "\x1bM", "\x1bc", "\x1b=", "\x1b\\", "\x1b~x",
            "\x1b", "\x1b\x01", "\x1b\x7f", "\x1b\u{e9}", "\x1b\x1b", "\x1b\r", "\x1b\x07", "\x1b\x1b[31m", "ab\x1b", "a\x1b]8;;u\rb",
            "\x1b[1m\x1b[31ma\nb\n\x1b[0mc\nd\n\x1b[32me\nf\ng\nh", "x\n\x1b[1mhidden\nmore\n\x1b[22m\nlast",
        ]
        .iter()
        .map(|s| s.as_bytes().to_vec())
        .collect();
        v.push(b"\xc2\x9b31m".to_vec());
        v
    }

    #[test]
    fn window_equals_full_on_the_literal_inputs() {
        for input in literal_inputs() {
            for head in 0..=3 {
                for tail in 0..=3 {
                    check_window(&input, head, tail);
                }
            }
        }
    }

    /// Progress lines redrawn in place: pieces with hundreds of escapes
    /// that are not SGR (`CR ESC [ K`, `ESC [ 2 K CR`, cursor hide and
    /// show, an OSC title), the style set once in the middle of a long
    /// piece or in none, a reset ending some pieces: the carry skips many
    /// escapes in a piece (finding the piece end once) and the window still
    /// equals the full build.
    #[test]
    fn progress_redraws_in_long_pieces_equal_the_full_build() {
        let mut texts: Vec<Vec<u8>> = Vec::new();
        // Plain redraws, three epochs.
        let mut v = Vec::new();
        for e in 0..3 {
            v.extend_from_slice(format!("Epoch {e}\n").as_bytes());
            for u in 0..150 {
                v.extend_from_slice(format!("\r\x1b[Kbatch {u} loss 0.{u:04}").as_bytes());
            }
            v.push(b'\n');
        }
        v.extend_from_slice(b"done");
        texts.push(v);
        // The same with a color set in the middle of the second epoch's
        // line, and never reset.
        let mut v = Vec::new();
        for e in 0..4 {
            v.extend_from_slice(format!("Epoch {e}\n\x1b[?25l").as_bytes());
            for u in 0..120 {
                if e == 1 && u == 60 {
                    v.extend_from_slice(b"\x1b[1;38;5;208m");
                }
                v.extend_from_slice(format!("\x1b[2K\rstep {u}").as_bytes());
            }
            v.extend_from_slice(b"\x1b[?25h\n");
        }
        v.extend_from_slice(b"done");
        texts.push(v);
        // Colored segments that reset, then a last epoch that leaves a color
        // on; titles, a cut sequence and an unterminated OSC at piece ends.
        let mut v = Vec::new();
        for e in 0..4 {
            v.extend_from_slice(format!("Epoch {e}\n").as_bytes());
            for u in 0..100 {
                v.extend_from_slice(format!("\r\x1b[K\x1b[32m{u}%\x1b[0m done\x1b]0;t{u}\x07").as_bytes());
            }
            if e == 2 {
                v.extend_from_slice(b"\x1b[44m");
            }
            if e == 1 {
                v.extend_from_slice(b"\x1b[3");
            }
            if e == 3 {
                v.extend_from_slice(b"\x1b]0;unterminated");
            }
            v.push(b'\n');
        }
        v.extend_from_slice(b"\x1b[Kdone");
        texts.push(v);
        for input in &texts {
            for (head, tail) in [(0, 0), (0, 1), (1, 1), (2, 0), (1, 3), (3, 2), (11, 5)] {
                check_window(input, head, tail);
            }
        }
        // The carry in blocks of several sizes reads the same effect as one
        // block over the whole text.
        for input in &texts {
            let whole = block_effect(input, 0, input.len());
            for size in [1usize, 16, 100, 1000, 4096] {
                assert_eq!(carry_blocks(input, 0, input.len(), size, size * 4).0, whole, "block size {size}");
            }
        }
    }

    #[test]
    fn window_equals_full_on_200000_random_inputs() {
        let mut rng = Rng(0x5eed);
        let mut ht = Rng(0x11eadf00d);
        for n in 0..200_000u32 {
            let input = random_input(&mut rng);
            let (head, tail) = ((ht.next() % 7) as u32, (ht.next() % 7) as u32);
            let ctx = || format!("input {n}");
            let bytes = build_window(&input, head, tail).unwrap_or_else(|e| panic!("{}: {e}", ctx()));
            let (d, w) = decode_window(&bytes).unwrap_or_else(|e| panic!("{}: {e}", ctx()));
            let f = full(&input);
            let rows = f.rows.len();
            assert_eq!(w.npieces as usize, rows, "{}", ctx());
            let last = f.rows.iter().rposition(|r| !r.is_empty()).map_or(0, |i| i + 1);
            assert_eq!(w.last as usize, last, "{}", ctx());
            assert_eq!((w.head_rows, w.tail_first), region(rows as u32, last as u32, head, tail), "{}", ctx());
            let mut pieces: Vec<usize> = (1..=w.head_rows as usize).collect();
            if w.tail_first > 0 {
                pieces.extend(w.tail_first as usize..=w.last as usize);
            }
            assert_eq!(pieces.len(), d.rows.len(), "{}", ctx());
            for (e, &p) in pieces.iter().enumerate() {
                assert_eq!(d.rows[e], f.rows[p - 1], "{}: entry {e} piece {p}: {:?}", ctx(), String::from_utf8_lossy(&input));
                assert_eq!(d.spans[e], f.spans[p - 1], "{}: entry {e} piece {p}: {:?}", ctx(), String::from_utf8_lossy(&input));
            }
            for p in last..rows {
                assert!(f.rows[p].is_empty() && f.spans[p].is_empty(), "{}", ctx());
            }
        }
    }

    /// Texts of a few hundred KiB, so that the carry reads several blocks of
    /// its real sizes (4 KiB, 8 KiB, ... ) and joins them, against the
    /// full build.
    #[test]
    fn window_equals_full_on_large_random_texts() {
        let mut rng = Rng(0x1a46e);
        let mut ht = Rng(0xfeed);
        for n in 0..40u32 {
            let mut input = Vec::new();
            let pieces = 600 + (rng.next() % 1800) as usize;
            for _ in 0..pieces {
                input.extend_from_slice(&random_input(&mut rng));
                if rng.next() % 3 == 0 {
                    // Quiet stretches: plain rows with no escapes, so a
                    // block can hold none at all.
                    for _ in 0..(rng.next() % 40) {
                        input.extend_from_slice(b"plain row without any escape sequence in it\n");
                    }
                }
            }
            assert!(input.len() > 20_000, "text {n} is only {} bytes", input.len());
            for _ in 0..4 {
                let (head, tail) = ((ht.next() % 12) as u32, (ht.next() % 12) as u32);
                check_window(&input, head, tail);
            }
            // A head of 0 and a tail of 1 reads the whole text back.
            check_window(&input, 0, 1);
        }
    }

    /// The same, with the carry reading blocks of one byte, eight bytes and
    /// so on (whole pieces, so a block is never smaller than a piece): the
    /// blocks are joined by `then`, which the 4 KiB blocks of 300-byte
    /// inputs never exercise.
    #[test]
    fn the_carry_is_the_same_whatever_the_block_sizes() {
        let mut rng = Rng(0x5eed);
        for n in 0..60_000u32 {
            let input = random_input(&mut rng);
            let pieces = input.iter().filter(|&&b| b == b'\n').count() + 1;
            // The style the hidden rows leave: every piece but the last,
            // taken as the hidden region.
            let lo = 0;
            let hi = input.iter().rposition(|&b| b == b'\n').map_or(0, |i| i + 1);
            if pieces < 2 || hi == 0 {
                continue;
            }
            let want = carry(&input, lo, hi);
            for (first, max) in [(1usize, 1usize), (3, 3), (8, 64), (1, 1 << 20), (4096, 1 << 20)] {
                assert_eq!(carry_blocks(&input, lo, hi, first, max).0, want, "input {n} blocks {first}..{max}: {:?}", String::from_utf8_lossy(&input));
            }
            // And equal to the style at the start of the last piece in the full build.
            let f = reference_start_style(&input, pieces - 1);
            assert_eq!(want.apply_to(Style::default()), f, "input {n}: {:?}", String::from_utf8_lossy(&input));
        }
    }

    /// The style in force at the start of piece `piece` (0-based) by the
    /// byte-at-a-time reference.
    fn reference_start_style(input: &[u8], piece: usize) -> Style {
        let mut style = Style::default();
        for p in input.split(|&b| b == b'\n').take(piece) {
            let mut i = 0;
            while i < p.len() {
                if p[i] == 0x1b {
                    let (end, esc) = crate::outtext::scan::esc_at(p, i);
                    if let crate::outtext::scan::Esc::Sgr(params) = esc {
                        crate::outtext::sgr::apply(&mut style, params);
                    }
                    i = end;
                } else {
                    i += 1;
                }
            }
        }
        style
    }

    #[test]
    fn block_effect_fast_path_equals_the_slow_one() {
        // ESC [ 1 to 3 digits m takes the table; the same with four digits,
        // or a byte after the digits, takes esc_at. Same effect either way.
        for p in 0..1000u32 {
            for zeros in 0..3 {
                let digits = format!("{}{p}", "0".repeat(zeros));
                if digits.len() > 3 {
                    continue;
                }
                let seq = format!("\x1b[{digits}m\n");
                let want = Effect::of(digits.as_bytes());
                assert_eq!(block_effect(seq.as_bytes(), 0, seq.len()), want, "{digits}");
            }
        }
        // A sequence cut by the end of the block, a CSI that is not an SGR,
        // and one that is longer than three digits.
        let be = |b: &[u8]| block_effect(b, 0, b.len());
        assert_eq!(be(b"\x1b[3\n"), Effect::default());
        assert_eq!(be(b"\x1b[31\n"), Effect::default());
        assert_eq!(be(b"\x1b[31x\n"), Effect::default());
        assert_eq!(be(b"\x1b[1234m\n"), Effect::default());
        assert_eq!(be(b"\x1b[0001m\n"), Effect::of(b"0001"));
        assert_eq!(be(b"\x1b[2K\x1b[31m\n"), Effect::of(b"31"));
        assert_eq!(be(b"\x1b[1m\x1b[0m\n\x1b[32m\n"), Effect::of(b"0;32"));
        assert_eq!(be(b"\x1b\n"), Effect::default());
        assert_eq!(be(b"\x1b[\n"), Effect::default());
        assert_eq!(be(b"\x1b]0;t\x1b[31m\n"), Effect::of(b"31"), "an OSC cut short by an ESC");
        assert_eq!(be(b"\x1b]8;;u[31m\x07\n"), Effect::default(), "an OSC ended by BEL");
        // The block ends at e: the bytes after it are not read.
        assert_eq!(block_effect(b"\x1b[31m\n\x1b[32m", 0, 6), Effect::of(b"31"));
    }

    /// A text built from the pieces that colored logs, and their near
    /// misses, are made of: single and joined codes, 256-color and 24-bit
    /// colors (in range, out of range, cut short), colon forms, long numbers,
    /// escapes that are not SGR, and bare ESC bytes, text and line feeds.
    fn color_fragments(rng: &mut Rng) -> Vec<u8> {
        const F: &[&str] = &[
            "\x1b[31m", "\x1b[1;31m", "\x1b[01;34m", "\x1b[0;32m", "\x1b[38;5;208m", "\x1b[48;5;0m", "\x1b[58;5;9m",
            "\x1b[38;2;1;2;3m", "\x1b[48;2;255;254;253m", "\x1b[58;2;0;0;0m", "\x1b[1;38;5;196;4m", "\x1b[0;38;2;9;8;7;1m",
            "\x1b[0m", "\x1b[m", "\x1b[39m", "\x1b[49m", "\x1b[59m", "\x1b[22m", "\x1b[23m", "\x1b[24m", "\x1b[27m",
            "\x1b[29m", "\x1b[1m", "\x1b[3m", "\x1b[4m", "\x1b[7m", "\x1b[9m", "\x1b[21m", "\x1b[90m", "\x1b[107m",
            "\x1b[38;5;256m", "\x1b[38;2;1;2m", "\x1b[38;2;1;2;300m", "\x1b[38;5m", "\x1b[38m", "\x1b[38;1;31m",
            "\x1b[38;5;1;31m", "\x1b[38;;5;1m", "\x1b[4:3m", "\x1b[38:5:1m", "\x1b[38:2::1:2:3m", "\x1b[1234m", "\x1b[0001m",
            "\x1b[;m", "\x1b[1;m", "\x1b[;1m", "\x1b[2K", "\x1b[?25h", "\x1b[1;2H", "\x1b[31 m", "\x1b]0;t\x07",
            "\x1b[K", "\x1b[0J", "\x1b[1 q", "\x1b[!p", "\x1b[2~", "\x1b[@", "\x1b[~", "\x1b[>4;1m", "\x1b[<1m",
            "\x1b[?1m", "\x1b[=1m", "\x1b[1:2:3A", "\x1b[1\x07", "\x1b[1\u{e9}", "\x1b[1;2;3A", "\x1b[\x7f", "\x1b[1\x1b[7m",
            "\x1b]8;;http://x/[31m\x07", "\x1b]0;t\x1b[31m", "\x1b(B", "\x1b", "\x1b[", "\x1b[3", "\x1b[38;5;", "\x1b[38;2;1;",
            "text", "word ", "x", " ", "\r", "\n", "\n", "\n", ";", "m", "38;5;1m", "5;1m", "[31m",
        ];
        let n = 1 + (rng.next() % 30) as usize;
        let mut v = Vec::new();
        for _ in 0..n {
            v.extend_from_slice(F[(rng.next() % F.len() as u64) as usize].as_bytes());
        }
        v
    }

    /// The effect of every escape in `input`, one at a time with
    /// `esc_at` and `Effect::of` (the general reading).
    fn reference_effect(input: &[u8]) -> Effect {
        let mut eff = Effect::default();
        for p in input.split(|&b| b == b'\n') {
            let mut i = 0;
            while i < p.len() {
                if p[i] == 0x1b {
                    let (end, esc) = esc_at(p, i);
                    if let Esc::Sgr(params) = esc {
                        eff = eff.then(Effect::of(params));
                    }
                    i = end;
                } else {
                    i += 1;
                }
            }
        }
        eff
    }

    /// `block_effect` (its fast reads of single codes, joined codes and
    /// extended colors included) equals the general reading, over inputs
    /// made of the fragments above; so does the carry at any block size, and
    /// the window built from them equals the full build.
    #[test]
    fn block_effect_and_the_window_equal_the_general_reading_on_color_fragments() {
        let mut rng = Rng(0xc0102);
        let mut ht = Rng(0xfa57);
        for n in 0..100_000u32 {
            let input = color_fragments(&mut rng);
            assert_eq!(
                block_effect(&input, 0, input.len()),
                reference_effect(&input),
                "input {n}: {:?}",
                String::from_utf8_lossy(&input)
            );
            let hi = input.iter().rposition(|&b| b == b'\n').map_or(0, |i| i + 1);
            if hi > 0 {
                let want = carry(&input, 0, hi);
                assert_eq!(want, reference_effect(&input[..hi]), "input {n}: {:?}", String::from_utf8_lossy(&input));
                for (first, max) in [(1usize, 1usize), (5, 5), (8, 64)] {
                    assert_eq!(carry_blocks(&input, 0, hi, first, max).0, want, "input {n} blocks {first}..{max}");
                }
            }
            if n % 4 == 0 {
                check_window(&input, (ht.next() % 4) as u32, (ht.next() % 4) as u32);
            }
        }
    }

    /// Every short CSI: after `ESC [`, every string of up to four bytes
    /// from an alphabet of the digits, the separators, the private markers,
    /// an intermediate byte, finals (`K`, `m`, `A`, `~`), a line feed, an ESC,
    /// DEL and a two-byte character, then an SGR. `block_effect` (its fast
    /// readers, the skip of a CSI that is not an SGR, and `esc_at`) equals
    /// the general reading on each, alone and between two SGRs and with the
    /// text cut right after it.
    #[test]
    fn block_effect_equals_the_general_reading_on_every_short_csi() {
        const A: &[&str] = &[
            "0", "1", "9", ";", ":", "?", "<", " ", "!", "K", "m", "A", "~", "\n", "\x1b", "\x7f", "\u{e9}",
        ];
        let mut count = 0u32;
        let mut idx = [0usize; 4];
        for len in 0..=4usize {
            let total = A.len().pow(len as u32);
            for mut n in 0..total {
                for slot in idx.iter_mut().take(len) {
                    *slot = n % A.len();
                    n /= A.len();
                }
                let mut seq = String::from("\x1b[");
                for &k in &idx[..len] {
                    seq.push_str(A[k]);
                }
                for input in [
                    seq.clone(),
                    format!("\x1b[31m{seq}\x1b[7m"),
                    format!("x\n{seq}z\x1b[1m"),
                    format!("{seq}\n\x1b[44m{seq}"),
                ] {
                    let b = input.as_bytes();
                    assert_eq!(block_effect(b, 0, b.len()), reference_effect(b), "{input:?}");
                    count += 1;
                }
            }
        }
        assert!(count > 280_000, "{count}");
    }

    /// Streams the way colored loggers write them: the codes of the hidden
    /// rows carry to the tail exactly (256-color and 24-bit colors that are
    /// never reset by a plain `0`, as Julia's `printstyled` does).
    #[test]
    fn extended_colors_in_hidden_rows_reach_the_tail() {
        let row = |i: usize| format!("\x1b[38;5;208m\x1b[1mWarning: \x1b[22m\x1b[39mstep {i}");
        let mut v = String::new();
        for i in 0..3000 {
            v.push_str(&row(i));
            v.push('\n');
        }
        v.push_str("end");
        let input = v.into_bytes();
        check_window(&input, 5, 3);
        // The last hidden row left bold off and the foreground default: the
        // tail row `end` is plain.
        let (t, spans) = last_entry(&input, 5, 3);
        assert_eq!((t.as_str(), spans.len()), ("end", 0));
        // A gradient that ends in a color: the tail carries it.
        let mut v = String::new();
        for i in 0..3000 {
            v.push_str(&format!("\x1b[38;2;255;{};0mline {i}\n", i % 256));
        }
        v.push_str("end");
        let input = v.into_bytes();
        check_window(&input, 5, 3);
        let (t, spans) = last_entry(&input, 5, 3);
        assert_eq!(t, "end");
        let want = Style { fg: COLOR_RGB | 255 << 16 | ((2999 % 256) << 8), ..Style::default() };
        assert_eq!(spans, vec![(0, 3, want)]);
        // The three extended fields, each set only in a hidden row.
        for (code, field) in [("38;5;7", 0), ("48;5;7", 1), ("58;5;7", 2), ("38;2;1;2;3", 0), ("48;2;1;2;3", 1), ("58;2;1;2;3", 2)] {
            let mut hidden = vec![format!("\x1b[{code}m")];
            hidden.extend((0..100).map(|_| "x".to_string()));
            let hidden: Vec<&str> = hidden.iter().map(|s| s.as_str()).collect();
            let input = text("h", &hidden, "tail");
            check_window(&input, 1, 1);
            let (t, spans) = last_entry(&input, 1, 1);
            assert_eq!(t, "tail");
            assert_eq!(spans.len(), 1, "{code}");
            let st = spans[0].2;
            let color = if code.contains(";5;") { COLOR_INDEX | 7 } else { COLOR_RGB | 1 << 16 | 2 << 8 | 3 };
            let got = [st.fg, st.bg, st.ul][field];
            assert_eq!(got, color, "{code}");
        }
    }

    #[test]
    fn crafted_a_style_set_by_a_hidden_row_reaches_the_tail() {
        let mut hidden: Vec<String> = vec!["\x1b[31mx".into()];
        hidden.extend((0..99).map(|_| "x".to_string()));
        let h: Vec<&str> = hidden.iter().map(|s| s.as_str()).collect();
        let input = text("h", &h, "tail");
        let (t, spans) = last_entry(&input, 1, 1);
        assert_eq!(t, "tail");
        assert_eq!(spans, vec![(0, 4, idx(1))]);
        check_window(&input, 1, 1);
        // (b) a reset alone on hidden row 50.
        let mut hidden2 = hidden.clone();
        hidden2[48] = "\x1b[0m".into();
        let h2: Vec<&str> = hidden2.iter().map(|s| s.as_str()).collect();
        let input = text("h", &h2, "tail");
        let (t, spans) = last_entry(&input, 1, 1);
        assert_eq!(t, "tail");
        assert_eq!(spans, vec![]);
        check_window(&input, 1, 1);
    }

    #[test]
    fn crafted_each_field_set_only_in_a_hidden_row() {
        let rgb = |r: u32, g: u32, b: u32| COLOR_RGB | r << 16 | g << 8 | b;
        for (seq, want) in [
            ("\x1b[44m", Style { bg: COLOR_INDEX | 4, ..Style::default() }),
            ("\x1b[58;5;3m", Style { ul: COLOR_INDEX | 3, ..Style::default() }),
            ("\x1b[1m", Style { attrs: A_BOLD, ..Style::default() }),
            ("\x1b[2m", Style { attrs: A_DIM, ..Style::default() }),
            ("\x1b[3m", Style { attrs: A_ITALIC, ..Style::default() }),
            ("\x1b[9m", Style { attrs: A_STRIKE, ..Style::default() }),
            ("\x1b[7m", Style { attrs: A_REVERSE, ..Style::default() }),
            ("\x1b[4:3m", Style { attrs: 3 << UL_SHIFT, ..Style::default() }),
            ("\x1b[21m", Style { attrs: 2 << UL_SHIFT, ..Style::default() }),
            ("\x1b[4m", Style { attrs: 1 << UL_SHIFT, ..Style::default() }),
            ("\x1b[93m", idx(11)),
            ("\x1b[38;2;1;2;3m", Style { fg: rgb(1, 2, 3), ..Style::default() }),
            // (e) the slow-path forms.
            ("\x1b[38;5;196m", idx(196)),
            ("\x1b[38:2:0:1:2:3m", Style { fg: rgb(1, 2, 3), ..Style::default() }),
            ("\x1b[1;2;3m", Style { attrs: A_BOLD | A_DIM | A_ITALIC, ..Style::default() }),
        ] {
            let input = text("h", &[seq, "mid", "more"], "tail");
            let (t, spans) = last_entry(&input, 1, 1);
            assert_eq!(t, "tail", "{seq:?}");
            assert_eq!(spans, vec![(0, 4, want)], "{seq:?}");
            check_window(&input, 1, 1);
        }
    }

    #[test]
    fn crafted_later_rows_win_field_by_field() {
        // (d) bold on one hidden row, then a reset to green: green, not bold.
        let input = text("h", &["\x1b[1mx", "y", "\x1b[0;32mz", "w"], "tail");
        let (_, spans) = last_entry(&input, 1, 1);
        assert_eq!(spans, vec![(0, 4, idx(2))]);
        check_window(&input, 1, 1);
        // Bold after the green keeps both.
        let input = text("h", &["\x1b[0;32mz", "\x1b[1mx", "w"], "tail");
        let (_, spans) = last_entry(&input, 1, 1);
        assert_eq!(spans, vec![(0, 4, Style { fg: COLOR_INDEX | 2, attrs: A_BOLD, ..Style::default() })]);
        check_window(&input, 1, 1);
        // A field cleared by a later row.
        let input = text("h", &["\x1b[1;3;31mz", "\x1b[22;39m", "w"], "tail");
        let (_, spans) = last_entry(&input, 1, 1);
        assert_eq!(spans, vec![(0, 4, Style { attrs: A_ITALIC, ..Style::default() })]);
        check_window(&input, 1, 1);
    }

    #[test]
    fn crafted_escapes_that_are_not_sgr_in_hidden_rows() {
        // (f) an OSC cut short by an ESC: the SGR after it applies.
        let input = text("h", &["\x1b]0;title\x1b[31mx", "y"], "tail");
        assert_eq!(last_entry(&input, 1, 1).1, vec![(0, 4, idx(1))]);
        check_window(&input, 1, 1);
        // An OSC 8 whose text looks like an SGR: one OSC, no style.
        let input = text("h", &["\x1b]8;;http://x/[31m\x07", "y"], "tail");
        assert_eq!(last_entry(&input, 1, 1).1, vec![]);
        check_window(&input, 1, 1);
        // (g) things that change nothing, after a green.
        for seq in ["\x1b[31", "\x1b[1234m", "\x1b[999m", "\x1b[38m", "\x1b[2K", "\x1b[?25l", "\x1b[>4;1m", "\x1b(B", "\x1b", "\x1b[3", "\x1b[ m"] {
            let input = text("h", &["\x1b[32mgreen", seq, "y"], "tail");
            assert_eq!(last_entry(&input, 1, 1).1, vec![(0, 4, idx(2))], "after {seq:?}");
            check_window(&input, 1, 1);
        }
        // A sequence cut by the end of a row does not reach into the next row.
        let input = text("h", &["\x1b[3", "1mx"], "tail");
        assert_eq!(last_entry(&input, 1, 1).1, vec![]);
        check_window(&input, 1, 1);
        // CR does not end the style.
        let input = text("h", &["\x1b[31mx\r", "y\r"], "tail");
        assert_eq!(last_entry(&input, 1, 1).1, vec![(0, 4, idx(1))]);
        check_window(&input, 1, 1);
    }

    /// "h", a first hidden row `first`, 3 MiB of plain hidden rows (the last
    /// of them starting with `last_start`), then "tail".
    fn big(first: &[u8], last_start: &[u8]) -> Vec<u8> {
        let mut input = Vec::new();
        input.extend_from_slice(b"h\n");
        input.extend_from_slice(first);
        input.push(b'\n');
        let row = [b'x'; 63];
        while input.len() < 3 << 20 {
            input.extend_from_slice(&row);
            input.push(b'\n');
        }
        let n = input.len();
        input[n - 64..n - 64 + last_start.len()].copy_from_slice(last_start);
        input.extend_from_slice(b"tail");
        input
    }

    #[test]
    fn crafted_a_three_mebibyte_hidden_region_with_its_only_style_on_the_first_row() {
        let input = big(b"\x1b[31mx", b"");
        let (t, spans) = last_entry(&input, 1, 1);
        assert_eq!(t, "tail");
        assert_eq!(spans, vec![(0, 4, idx(1))], "the scan reaches back through 3 MiB");
        check_window(&input, 1, 1);
        // A reset on the first row: no style.
        assert_eq!(last_entry(&big(b"\x1b[0mx", b""), 1, 1).1, vec![]);
        // A reset in the last hidden row stops the scan at once: no style,
        // although the first row sets one.
        let input3 = big(b"\x1b[31mx", b"\x1b[0m");
        assert_eq!(last_entry(&input3, 1, 1).1, vec![]);
        check_window(&input3, 1, 1);
        // A style in the middle of the region.
        let mut input4 = big(b"x", b"");
        let mid = input4.len() / 2;
        let at = input4[..mid].iter().rposition(|&b| b == b'\n').unwrap() + 1;
        input4[at..at + 5].copy_from_slice(b"\x1b[34m");
        assert_eq!(last_entry(&input4, 1, 1).1, vec![(0, 4, idx(4))]);
    }

    #[test]
    fn crafted_one_two_mebibyte_hidden_piece_with_a_style_at_its_start() {
        let mut input = Vec::new();
        input.extend_from_slice(b"h\n\x1b[31m");
        input.extend(std::iter::repeat(b'x').take(2 << 20));
        input.extend_from_slice(b"\ntail");
        let (t, spans) = last_entry(&input, 1, 1);
        assert_eq!(t, "tail");
        assert_eq!(spans, vec![(0, 4, idx(1))]);
        check_window(&input, 1, 1);
        // The style set at the very end of the long piece.
        let mut input = Vec::new();
        input.extend_from_slice(b"h\n");
        input.extend(std::iter::repeat(b'x').take(2 << 20));
        input.extend_from_slice(b"\x1b[32m\ntail");
        assert_eq!(last_entry(&input, 1, 1).1, vec![(0, 4, idx(2))]);
        // And an escape in the middle of it.
        let mut input = Vec::new();
        input.extend_from_slice(b"h\n");
        input.extend(std::iter::repeat(b'x').take(1 << 20));
        input.extend_from_slice(b"\x1b[35m");
        input.extend(std::iter::repeat(b'x').take(1 << 20));
        input.extend_from_slice(b"\ntail");
        assert_eq!(last_entry(&input, 1, 1).1, vec![(0, 4, idx(5))]);
    }

    #[test]
    fn crafted_the_last_piece_with_a_visible_byte() {
        let last = |s: &str| {
            let (_, w) = decode_window(&build_window(s.as_bytes(), 0, 0).unwrap()).unwrap();
            w.last
        };
        // (j) rows that hold no visible byte.
        for empty in [
            "\r", "\x1b[31m", "\x1b]0;t\x07", "", "\r\r", "\x1b[31m\r\x1b[0m", "\x1b]8;;u\x1b\\", "\x1b", "\x1b[2K", "\x1b(B", "\x00", "\x07",
            "\x0b\x0c", "\x08", "a\x08", "\u{1f600}\x08", "abc\x08\x08\x08\r", "a\rb\x08", "-\x08 \x08", "ab\x08\x08\x08", "abc\x1b[2K\x08\r",
        ] {
            let s = format!("a\n{empty}");
            assert_eq!(last(&s), 1, "{empty:?} is empty");
            let s = format!("a\n{empty}\n{empty}\n");
            assert_eq!(last(&s), 1, "{empty:?} rows are empty");
        }
        // Rows that hold one.
        for visible in [
            " ", "a\r", "\r a", "\t", "\x1b[31m ", "\x1b[3\x07m", "\u{a0}", "\x1b\x1b[31mx", "\x1b[0m\u{e9}", "\x1b]0;t\rx", "ab\x08", "\x08a",
            "abc\r\x08", "a\u{e9}\x08", "\x07a\x00",
        ] {
            let s = format!("a\n{visible}");
            assert_eq!(last(&s), 2, "{visible:?} is visible");
            let s = format!("a\n{visible}\n\n\n");
            assert_eq!(last(&s), 2, "{visible:?} is visible before empties");
        }
        assert_eq!(last(""), 0);
        assert_eq!(last("\n\n\n"), 0);
        assert_eq!(last("\x1b[31m\n\r\n"), 0);
        assert_eq!(last("x"), 1);
        assert_eq!(last("\n\nx"), 3);
    }

    /// A row the program cleared holds no visible byte, whatever bytes its
    /// piece holds: `last` and the region follow the row, not the piece.
    #[test]
    fn crafted_a_cleared_row_is_not_the_last_piece() {
        let last = |s: &str| {
            let (_, w) = decode_window(&build_window(s.as_bytes(), 0, 0).unwrap()).unwrap();
            w.last
        };
        for cleared in [
            "abc\r\x1b[K",
            "abc\r\x1b[0K",
            "abc\r\x1b[2K",
            "abc\r\x1b[J",
            "abc\r\x1b[0J",
            "abc\r\x1b[2J",
            "abc\x1b[2K\r",
            "abc\x1b[1K\r",
            "abc\x1b[2J\r",
            "\rprocessing 1\rprocessing 2\r\x1b[K",
            "\x1b[31mabc\r\x1b[0m\x1b[K",
        ] {
            let s = format!("a\n{cleared}");
            assert_eq!(last(&s), 1, "{cleared:?} is empty");
            let s = format!("a\n{cleared}\n{cleared}\n");
            assert_eq!(last(&s), 1, "{cleared:?} rows are empty");
            assert_eq!(last(&format!("{cleared}\n")), 0, "{cleared:?} alone");
            let s = format!("a\nb\nc\nd\ne\n{cleared}\n");
            for (h, t) in [(0, 0), (1, 1), (2, 1), (2, 2), (1, 4), (5, 5), (507, 5)] {
                check_window(s.as_bytes(), h, t);
            }
        }
        // Rows that still show.
        for kept in ["abc\r", "abc\r\x1b[0m", "abc\r\x1b[1K", "abc\x1b[K\r", "abc\x1b[2K", "abc\x1b[2Kd\r", "abc\r\x1b[Kd", "abc\x1b[2K\rd", "abc\r\x1b[3J"] {
            let s = format!("a\n{kept}");
            assert_eq!(last(&s), 2, "{kept:?} is visible");
            let s = format!("a\n{kept}\n\n\n");
            assert_eq!(last(&s), 2, "{kept:?} is visible before empties");
        }
    }

    /// Every string of up to four tokens of the row rule, alone and behind
    /// rows that show: `last` and every entry follow the full build.
    #[test]
    fn window_equals_full_on_every_short_string_of_row_tokens() {
        const TOKENS: [&[u8]; 12] = [
            b"x", b" ", b"\r", b"\n", b"\x1b[K", b"\x1b[2K", b"\x1b[1K", b"\x1b[J", b"\x1b[2J", b"\x1b[3J", b"\x1b[0m", b"\x1b[?25l",
        ];
        fn walk(prefix: &mut Vec<u8>, left: u32) {
            for (h, t) in [(0, 0), (1, 1), (2, 1), (0, 2), (507, 5)] {
                check_window(prefix, h, t);
            }
            let mut behind = b"a\nb\nc\n".to_vec();
            behind.extend_from_slice(prefix);
            check_window(&behind, 1, 1);
            check_window(&behind, 1, 2);
            if left == 0 {
                return;
            }
            for t in TOKENS {
                let at = prefix.len();
                prefix.extend_from_slice(t);
                walk(prefix, left - 1);
                prefix.truncate(at);
            }
        }
        walk(&mut Vec::new(), 4);
    }

    #[test]
    fn crafted_head_and_tail_of_zero_or_past_the_end() {
        let input = b"\x1b[31ma\nb\nc\n\nd\n\n";
        // head 0 and tail 0: no entries, everything else exact.
        let bytes = build_window(input, 0, 0).unwrap();
        let (d, w) = decode_window(&bytes).unwrap();
        assert_eq!(d.rows.len(), 0);
        assert_eq!(w, Window { npieces: 7, head_rows: 0, tail_first: 0, last: 5 });
        assert_eq!(bytes.len(), 40);
        assert!(d.blank);
        for (head, tail) in [(0, 0), (0, 1), (1, 0), (100, 100), (u32::MAX, u32::MAX), (7, 0), (8, 0), (0, 7), (0, 8), (0, u32::MAX), (u32::MAX, 0)] {
            check_window(input, head, tail);
        }
        let (d, w) = decode_window(&build_window(input, u32::MAX, u32::MAX).unwrap()).unwrap();
        assert_eq!((w.head_rows, w.tail_first), (7, 0));
        assert_eq!(d.rows.len(), 7);
        let (_, w) = decode_window(&build_window(input, 0, u32::MAX).unwrap()).unwrap();
        assert_eq!((w.head_rows, w.tail_first), (5, 0), "one region, nothing hidden");
    }

    #[test]
    fn crafted_a_hundred_thousand_empty_rows_after_one_row() {
        let mut input = b"x".to_vec();
        input.extend(std::iter::repeat(b'\n').take(100_000));
        let (d, w) = decode_window(&build_window(&input, 3, 3).unwrap()).unwrap();
        assert_eq!(w, Window { npieces: 100_001, head_rows: 3, tail_first: 0, last: 1 });
        assert_eq!(d.rows, vec![b"x".to_vec(), vec![], vec![]]);
        let (d, w) = decode_window(&build_window(&input, 0, 3).unwrap()).unwrap();
        assert_eq!((w.head_rows, w.tail_first, w.last), (1, 0, 1), "k = 1, tail 3: one region");
        assert_eq!(d.rows, vec![b"x".to_vec()]);
        check_window(&input, 0, 0);
        check_window(&input, 2, 2);
    }

    #[test]
    fn a_window_over_many_rows_shows_the_head_and_the_tail_only() {
        let mut input = Vec::new();
        for i in 0..20_000 {
            input.extend_from_slice(format!("\x1b[38;5;33mline {i}\x1b[0m\n").as_bytes());
        }
        input.extend_from_slice(b"last");
        let bytes = build_window(&input, 507, 5).unwrap();
        let (d, w) = decode_window(&bytes).unwrap();
        assert_eq!(w, Window { npieces: 20_001, head_rows: 507, tail_first: 19_997, last: 20_001 });
        assert_eq!(d.rows.len(), 507 + 5);
        assert_eq!(d.rows[0], b"line 0");
        assert_eq!(d.rows[506], b"line 506");
        assert_eq!(d.rows[507], b"line 19996");
        assert_eq!(d.rows[511], b"last");
        assert_eq!(d.spans[511], vec![]);
        assert_eq!(d.spans[510], vec![(0, 10, idx(33))]);
        check_window(&input, 507, 5);
    }

    #[test]
    fn run_request_checks_the_request() {
        let req = |text: u64, len: u64, head: u32, tail: u32| -> Vec<u8> {
            let mut r = Vec::new();
            r.extend_from_slice(&text.to_ne_bytes());
            r.extend_from_slice(&len.to_ne_bytes());
            r.extend_from_slice(&head.to_ne_bytes());
            r.extend_from_slice(&tail.to_ne_bytes());
            r
        };
        let t = b"a\n\x1b[31mb\nc";
        let good = req(t.as_ptr() as usize as u64, t.len() as u64, 1, 1);
        assert_eq!(run_request(&good).unwrap(), build_window(t, 1, 1).unwrap());
        // Lengths 0, 23 and 25.
        assert!(run_request(&[]).unwrap_err().contains("24"));
        assert!(run_request(&good[..23]).is_err());
        let mut long = good.clone();
        long.push(0);
        assert!(run_request(&long).is_err());
        // A null text with a length is an error; with length 0 it is "".
        assert!(run_request(&req(0, 1, 0, 0)).unwrap_err().contains("text"));
        assert_eq!(run_request(&req(0, 0, 1, 1)).unwrap(), build_window(b"", 1, 1).unwrap());
        assert_eq!(run_request(&req(t.as_ptr() as usize as u64, 0, 1, 1)).unwrap(), build_window(b"", 1, 1).unwrap(), "length 0 reads nothing");
        // A length past u32::MAX is an error before anything is read.
        // run_request refuses it itself (its wording, not build_window's
        // "outtext: input too large"): the check is what makes the slice
        // over `len` bytes sound, so it must not depend on build_window's.
        let e = run_request(&req(t.as_ptr() as usize as u64, u32::MAX as u64 + 1, 0, 0)).unwrap_err();
        assert!(e.starts_with("outtext window: the text is too large"), "{e}");
        let e = run_request(&req(0x10, u64::MAX, 0, 0)).unwrap_err();
        assert!(e.starts_with("outtext window: the text is too large"), "{e}");
        // Head and tail of u32::MAX put every row in the head.
        let d = run_request(&req(t.as_ptr() as usize as u64, t.len() as u64, u32::MAX, u32::MAX)).unwrap();
        let (dd, w) = decode_window(&d).unwrap();
        assert_eq!((w.head_rows, w.tail_first, dd.rows.len()), (3, 0, 3));
        // A request over a Vec equals build_window.
        let v: Vec<u8> = (0..5000u32).flat_map(|i| format!("\x1b[3{}mrow {i}\x1b[0m\n", i % 8).into_bytes()).collect();
        let r = req(v.as_ptr() as usize as u64, v.len() as u64, 10, 10);
        assert_eq!(run_request(&r).unwrap(), build_window(&v, 10, 10).unwrap());
    }

    #[test]
    fn decode_window_rejects_every_broken_rule() {
        let good = build_window(b"a\n\x1b[31mb\nc\nd\ne", 1, 2).unwrap();
        assert!(decode_window(&good).is_ok());
        let (_, w) = decode_window(&good).unwrap();
        assert_eq!((w.npieces, w.head_rows, w.tail_first, w.last), (5, 1, 4, 5));
        let put = |d: &mut Vec<u8>, off: usize, v: u32| d[off..off + 4].copy_from_slice(&v.to_le_bytes());
        let mut cases: Vec<(&str, Vec<u8>)> = vec![("short", good[..30].to_vec()), ("truncated", good[..good.len() - 1].to_vec())];
        let mut d = good.clone();
        d.push(0);
        cases.push(("trailing", d));
        let mut d = good.clone();
        d[3] = b'1';
        cases.push(("magic JNO1", d));
        for (name, off, v) in [
            ("npieces 0", 24, 0),
            ("head_rows past npieces", 28, 9),
            ("last past npieces", 36, 9),
            ("tail_first right after the head", 32, 2),
            ("tail_first 1", 32, 1),
            ("tail_first past last", 32, 6),
            ("last before tail_first", 36, 3),
            ("nrows", 4, 5),
            ("head_rows too small", 28, 0),
            ("flags", 20, 2),
        ] {
            let mut d = good.clone();
            put(&mut d, off, v);
            cases.push((name, d));
        }
        for (name, bad) in cases {
            assert!(decode_window(&bad).is_err(), "{name} was accepted");
        }
        // A full doc is not a window and the other way round.
        assert!(decode_window(&build(b"a").unwrap()).is_err());
        assert!(decode(&good).is_err());
        // The row at `last` must hold text and the entries after it must not
        // (the layout of the doc stays valid in both, so only that rule fires).
        let mut d = build_window(b"a\n\x1b[31m", 5, 0).unwrap();
        assert!(decode_window(&d).is_ok());
        put(&mut d, 36, 2);
        assert!(decode_window(&d).unwrap_err().contains("last"), "an empty row at last is refused");
        let mut d = build_window(b"a\nb\nc", 3, 0).unwrap();
        assert!(decode_window(&d).is_ok());
        put(&mut d, 36, 1);
        assert!(decode_window(&d).unwrap_err().contains("last"), "text after last is refused");
        let mut d = build_window(b"a\nb\nc", 3, 0).unwrap();
        put(&mut d, 36, 0);
        assert!(decode_window(&d).is_err(), "last 0 with text in the rows");
    }

    #[test]
    fn a_window_with_no_entries_is_still_a_doc() {
        let (d, w) = decode_window(&build_window(b"", 0, 0).unwrap()).unwrap();
        assert_eq!((d.rows.len(), w), (0, Window { npieces: 1, head_rows: 0, tail_first: 0, last: 0 }));
        let (d, w) = decode_window(&build_window(b"", 4, 4).unwrap()).unwrap();
        assert_eq!((d.rows.len(), w), (1, Window { npieces: 1, head_rows: 1, tail_first: 0, last: 0 }));
    }
}
