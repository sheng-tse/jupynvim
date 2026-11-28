//! The doc writer: rows, spans, the style table and the text, collected
//! while the builder scans, then laid out as one buffer (see the module
//! documentation of `outtext` for the format).
//!
//! Every structure whose size follows the input is reserved with
//! `try_reserve`, and every push is guarded the same way, so a failed
//! allocation is an error message, never an abort of the process that
//! loaded the library. Sizes are checked into `u32`.

use std::collections::HashMap;

use super::sgr::Style;
use super::{Resume, RowSink, FLAG_BLANK, HEADER_LEN, MAGIC, ROW_LEN, SPAN_LEN, STYLE_LEN};

/// The most bytes a doc, or the input of one, may have.
pub(crate) const MAX_LEN: u64 = u32::MAX as u64;

/// Up to this many styles the table is a linear search of the style list.
const SMALL_STYLES: usize = 8;

/// The style table: style to its index in the doc's style list. The hasher
/// is the standard library's keyed one (SipHash with keys drawn at random
/// per process), on purpose: a style is four numbers the text itself
/// chooses, and a table with a fixed, predictable hash can be fed a million
/// styles that all land in one bucket, which makes the build quadratic.
/// Do not swap in an unkeyed hash. The ids are handed out in the order the
/// styles first appear, never in table order, so the doc does not depend on
/// the keys.
type StyleIds = HashMap<Style, u32>;

fn oom(what: &str, count: usize) -> String {
    format!("outtext: out of memory for {what} ({count} entries)")
}

/// `n` as a `u32`, or the "too large" error.
pub(crate) fn to_u32(n: usize, what: &str) -> Result<u32, String> {
    u32::try_from(n).map_err(|_| format!("outtext: {what} too large ({n} past {})", u32::MAX))
}

/// `v.try_reserve_exact(n)` with the library's message for a failure.
fn reserve_exact<T>(v: &mut Vec<T>, n: usize, what: &str) -> Result<(), String> {
    v.try_reserve_exact(n).map_err(|_| oom(what, n))
}

/// `v.push(x)` that reports a failed allocation instead of aborting.
fn push_guarded<T>(v: &mut Vec<T>, x: T, what: &str) -> Result<(), String> {
    if v.len() == v.capacity() {
        v.try_reserve(1).map_err(|_| oom(what, v.len() + 1))?;
    }
    v.push(x);
    Ok(())
}

/// A byte that does not make a row non-blank.
#[inline]
fn is_blank_byte(b: u8) -> bool {
    matches!(b, b' ' | b'\t')
}

pub(crate) struct DocWriter {
    /// `{ text_off, text_len, span_first, span_count }` per finished row.
    rows: Vec<[u32; 4]>,
    /// `{ start, end, style }`, offsets in the row's text.
    spans: Vec<[u32; 3]>,
    styles: Vec<Style>,
    ids: StyleIds,
    text: Vec<u8>,
    /// Where the open row's text and spans start.
    row_start: usize,
    span_start: usize,
    /// The style of the last push and its id: the next push is usually the
    /// same one.
    last: Option<(Style, u32)>,
    /// Whether a finished row has a byte other than blanks.
    any_nonblank: bool,
}

impl DocWriter {
    /// A writer for `input_len` bytes of input with `rows` rows and `escs`
    /// escape bytes. Reserves the rows, the text and the spans up front. A
    /// span starts at a style change (an escape sequence) or at a row start,
    /// and holds at least one visible byte, which is not an escape byte, so
    /// there are at most `min(escs + rows, input_len - escs)` of them, and
    /// none at all when `escs` is 0 (nothing can change the style); a guess
    /// that falls short only makes the span list grow (guarded).
    pub(crate) fn new(input_len: usize, rows: usize, escs: usize) -> Result<Self, String> {
        let floor = (HEADER_LEN as u64).saturating_add((ROW_LEN as u64).saturating_mul(rows as u64));
        if input_len as u64 > MAX_LEN || floor > MAX_LEN {
            return Err(format!(
                "outtext: the output would be too large ({rows} rows from {input_len} bytes, the limit is {})",
                u32::MAX
            ));
        }
        let mut w = DocWriter {
            rows: Vec::new(),
            spans: Vec::new(),
            styles: Vec::new(),
            ids: StyleIds::default(),
            text: Vec::new(),
            row_start: 0,
            span_start: 0,
            last: None,
            any_nonblank: false,
        };
        reserve_exact(&mut w.rows, rows, "rows")?;
        reserve_exact(&mut w.text, input_len, "text")?;
        // No escape byte, no style change, no span: a plain log reserves none.
        let spans = if escs == 0 { 0 } else { escs.saturating_add(rows).min(input_len.saturating_sub(escs)) };
        reserve_exact(&mut w.spans, spans, "spans")?;
        Ok(w)
    }

    /// Open a row.
    pub(crate) fn begin_row(&mut self) {
        self.row_start = self.text.len();
        self.span_start = self.spans.len();
    }

    /// Append visible bytes written in `style` to the open row.
    pub(crate) fn push(&mut self, bytes: &[u8], style: Style) -> Result<(), String> {
        if bytes.is_empty() {
            return Ok(());
        }
        if self.text.capacity() - self.text.len() < bytes.len() {
            self.text.try_reserve(bytes.len()).map_err(|_| oom("text", self.text.len() + bytes.len()))?;
        }
        let start = self.text.len() - self.row_start;
        self.text.extend_from_slice(bytes);
        if style.is_default() {
            return Ok(());
        }
        let id = self.style_id(style)?;
        let end = to_u32(start + bytes.len(), "row")?;
        let start = to_u32(start, "row")?;
        if self.spans.len() > self.span_start {
            let last = self.spans.len() - 1;
            let s = &mut self.spans[last];
            if s[2] == id && s[1] == start {
                s[1] = end;
                return Ok(());
            }
        }
        push_guarded(&mut self.spans, [start, end, id], "spans")
    }

    /// The id of `style` in the table, adding it when new.
    fn style_id(&mut self, style: Style) -> Result<u32, String> {
        if let Some((s, id)) = self.last {
            if s == style {
                return Ok(id);
            }
        }
        // A handful of styles (the usual log) is found by comparing them
        // one by one, which costs less than hashing; the hash table takes
        // over past SMALL_STYLES and is filled then.
        let found = if self.styles.len() <= SMALL_STYLES {
            self.styles.iter().position(|s| *s == style).map(|i| i as u32)
        } else {
            self.ids.get(&style).copied()
        };
        let id = match found {
            Some(id) => id,
            None => {
                let id = to_u32(self.styles.len(), "style table")?;
                push_guarded(&mut self.styles, style, "styles")?;
                if self.styles.len() > SMALL_STYLES {
                    self.fill_ids()?;
                }
                id
            }
        };
        self.last = Some((style, id));
        Ok(id)
    }

    /// Bring the hash table up to date with the style list: the first time
    /// it holds everything, afterwards the newest style.
    fn fill_ids(&mut self) -> Result<(), String> {
        let have = self.ids.len();
        let want = self.styles.len();
        self.ids.try_reserve(want - have).map_err(|_| oom("styles", want))?;
        for k in have..want {
            self.ids.insert(self.styles[k], k as u32);
        }
        Ok(())
    }

    /// Put `styles` in the style table, as the pushes of text written in
    /// them would have: a row that starts from a restart (the store's
    /// builder) has the styles of what the restart took back put in first,
    /// in the order they first appeared, so the table is the table of the
    /// row built from its start.
    pub(crate) fn note_styles(&mut self, styles: &[Style]) -> Result<(), String> {
        for &s in styles {
            if !s.is_default() {
                self.style_id(s)?;
            }
        }
        Ok(())
    }

    /// Start the open row over (a carriage return came before the bytes
    /// that follow): its text and spans are dropped.
    pub(crate) fn restart_row(&mut self) {
        self.text.truncate(self.row_start);
        self.spans.truncate(self.span_start);
    }

    /// Take the last character off the open row (a backspace came): the
    /// bytes back to and including one that is no UTF-8 continuation byte,
    /// or to the row start. Its spans shrink with it.
    pub(crate) fn pop_char(&mut self) {
        let mut end = self.text.len();
        while end > self.row_start {
            end -= 1;
            if self.text[end] & 0xc0 != 0x80 {
                break;
            }
        }
        self.text.truncate(end);
        let end = (end - self.row_start) as u32;
        while self.spans.len() > self.span_start {
            let last = self.spans.len() - 1;
            let s = &mut self.spans[last];
            if s[1] <= end {
                break;
            }
            if s[0] < end {
                s[1] = end;
                break;
            }
            self.spans.pop();
        }
    }

    /// Close the open row.
    pub(crate) fn end_row(&mut self) -> Result<(), String> {
        let row = [
            to_u32(self.row_start, "text")?,
            to_u32(self.text.len() - self.row_start, "row")?,
            to_u32(self.span_start, "spans")?,
            to_u32(self.spans.len() - self.span_start, "spans")?,
        ];
        push_guarded(&mut self.rows, row, "rows")?;
        // Read from the row as it ended: a carriage return or a backspace can
        // have taken what was written. Only until the first such row.
        self.any_nonblank = self.any_nonblank || !self.text[self.row_start..].iter().all(|&b| is_blank_byte(b));
        Ok(())
    }

    /// Lay the doc out: header, rows, spans, styles, text.
    pub(crate) fn finish(self) -> Result<Vec<u8>, String> {
        self.finish_with(MAGIC, &[])
    }

    /// Lay the doc out with another magic and `extra` header words after the
    /// five of the format (the window doc's): the header is
    /// `HEADER_LEN + 4 * extra.len()` bytes and the rows follow it.
    pub(crate) fn finish_with(self, magic: [u8; 4], extra: &[u32]) -> Result<Vec<u8>, String> {
        let nrows = to_u32(self.rows.len(), "row count")?;
        let nspans = to_u32(self.spans.len(), "span count")?;
        let nstyles = to_u32(self.styles.len(), "style count")?;
        let text_len = to_u32(self.text.len(), "text")?;
        let total = HEADER_LEN as u64
            + 4 * extra.len() as u64
            + ROW_LEN as u64 * nrows as u64
            + SPAN_LEN as u64 * nspans as u64
            + STYLE_LEN as u64 * nstyles as u64
            + text_len as u64;
        if total > MAX_LEN {
            return Err(format!("outtext: the output is too large ({total} bytes, the limit is {})", u32::MAX));
        }
        let total = total as usize;
        let mut out: Vec<u8> = Vec::new();
        out.try_reserve_exact(total).map_err(|_| oom("the output", total))?;
        out.extend_from_slice(&magic);
        let flags = if self.any_nonblank { 0 } else { FLAG_BLANK };
        for v in [nrows, nspans, nstyles, text_len, flags] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        for v in extra {
            out.extend_from_slice(&v.to_le_bytes());
        }
        for r in &self.rows {
            for v in r {
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        for s in &self.spans {
            for v in s {
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        for s in &self.styles {
            for v in [s.fg, s.bg, s.ul, s.attrs] {
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        out.extend_from_slice(&self.text);
        debug_assert_eq!(out.len(), total);
        Ok(out)
    }
}

impl RowSink for DocWriter {
    #[inline]
    fn begin_row(&mut self, _at: usize, _style: Style) {
        DocWriter::begin_row(self);
    }

    #[inline]
    fn push(&mut self, bytes: &[u8], style: Style) -> Result<(), String> {
        DocWriter::push(self, bytes, style)
    }

    #[inline]
    fn restart_row(&mut self, _resume: Resume) {
        DocWriter::restart_row(self);
    }

    #[inline]
    fn pop_char(&mut self) {
        DocWriter::pop_char(self);
    }

    #[inline]
    fn end_row(&mut self, _at: usize, _lf: bool) -> Result<(), String> {
        DocWriter::end_row(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::outtext::sgr::{COLOR_INDEX, A_BOLD};
    use crate::outtext::decode;

    fn red() -> Style {
        Style { fg: COLOR_INDEX | 1, ..Style::default() }
    }

    fn bold_red() -> Style {
        Style { fg: COLOR_INDEX | 1, attrs: A_BOLD, ..Style::default() }
    }

    fn u32_at(d: &[u8], off: usize) -> u32 {
        u32::from_le_bytes(d[off..off + 4].try_into().unwrap())
    }

    #[test]
    fn an_empty_writer_with_one_empty_row() {
        let mut w = DocWriter::new(0, 1, 0).unwrap();
        w.begin_row();
        w.end_row().unwrap();
        let d = w.finish().unwrap();
        assert_eq!(d.len(), 24 + 16);
        assert_eq!(&d[..4], b"JNO1");
        assert_eq!(u32_at(&d, 4), 1, "nrows");
        assert_eq!(u32_at(&d, 8), 0, "nspans");
        assert_eq!(u32_at(&d, 12), 0, "nstyles");
        assert_eq!(u32_at(&d, 16), 0, "text_len");
        assert_eq!(u32_at(&d, 20), 1, "flags: blank");
        assert_eq!((u32_at(&d, 24), u32_at(&d, 28), u32_at(&d, 32), u32_at(&d, 36)), (0, 0, 0, 0));
    }

    #[test]
    fn finish_with_writes_the_magic_and_the_extra_header_words() {
        let mut w = DocWriter::new(2, 1, 1).unwrap();
        w.begin_row();
        w.push(b"ab", red()).unwrap();
        w.end_row().unwrap();
        let d = w.finish_with(*b"JNOW", &[7, 8, 9, 10]).unwrap();
        assert_eq!(&d[..4], b"JNOW");
        assert_eq!((u32_at(&d, 4), u32_at(&d, 8), u32_at(&d, 12), u32_at(&d, 16), u32_at(&d, 20)), (1, 1, 1, 2, 0));
        assert_eq!((u32_at(&d, 24), u32_at(&d, 28), u32_at(&d, 32), u32_at(&d, 36)), (7, 8, 9, 10));
        // The rows follow the longer header: 40 + 16 + 12 + 16 + 2.
        assert_eq!(d.len(), 40 + 16 + 12 + 16 + 2);
        assert_eq!((u32_at(&d, 40), u32_at(&d, 44), u32_at(&d, 48), u32_at(&d, 52)), (0, 2, 0, 1));
        assert_eq!(&d[d.len() - 2..], b"ab");
        // No extra words and the first magic is `finish`.
        let mut a = DocWriter::new(2, 1, 1).unwrap();
        a.begin_row();
        a.push(b"ab", red()).unwrap();
        a.end_row().unwrap();
        let mut b = DocWriter::new(2, 1, 1).unwrap();
        b.begin_row();
        b.push(b"ab", red()).unwrap();
        b.end_row().unwrap();
        assert_eq!(a.finish().unwrap(), b.finish_with(MAGIC, &[]).unwrap());
    }

    #[test]
    fn rows_spans_and_styles_are_laid_out_in_order() {
        let mut w = DocWriter::new(16, 2, 2).unwrap();
        w.begin_row();
        w.push(b"ab", Style::default()).unwrap();
        w.push(b"cd", red()).unwrap();
        w.push(b"e", bold_red()).unwrap();
        w.end_row().unwrap();
        w.begin_row();
        w.push(b"xy", red()).unwrap();
        w.end_row().unwrap();
        let d = w.finish().unwrap();
        // 24 + 2 rows * 16 + 3 spans * 12 + 2 styles * 16 + 7 text bytes.
        assert_eq!(d.len(), 24 + 32 + 36 + 32 + 7);
        let dec = decode(&d).unwrap();
        assert_eq!(dec.rows, vec![b"abcde".to_vec(), b"xy".to_vec()]);
        assert_eq!(dec.spans[0], vec![(2, 4, red()), (4, 5, bold_red())]);
        assert_eq!(dec.spans[1], vec![(0, 2, red())]);
        assert_eq!(dec.styles, vec![red(), bold_red()]);
        assert!(!dec.blank);
    }

    #[test]
    fn adjacent_pushes_of_one_style_make_one_span_but_a_gap_makes_two() {
        let mut w = DocWriter::new(16, 1, 0).unwrap();
        w.begin_row();
        w.push(b"ab", red()).unwrap();
        w.push(b"cd", red()).unwrap();
        w.push(b"ef", Style::default()).unwrap();
        w.push(b"gh", red()).unwrap();
        w.end_row().unwrap();
        let dec = decode(&w.finish().unwrap()).unwrap();
        assert_eq!(dec.spans[0], vec![(0, 4, red()), (6, 8, red())]);
    }

    #[test]
    fn restart_row_drops_the_text_and_spans_of_the_open_row_only() {
        let mut w = DocWriter::new(16, 2, 0).unwrap();
        w.begin_row();
        w.push(b"keep", red()).unwrap();
        w.end_row().unwrap();
        w.begin_row();
        w.push(b"gone", red()).unwrap();
        w.restart_row();
        w.push(b"new", bold_red()).unwrap();
        w.end_row().unwrap();
        let dec = decode(&w.finish().unwrap()).unwrap();
        assert_eq!(dec.rows, vec![b"keep".to_vec(), b"new".to_vec()]);
        assert_eq!(dec.spans[0], vec![(0, 4, red())]);
        assert_eq!(dec.spans[1], vec![(0, 3, bold_red())]);
    }

    #[test]
    fn pop_char_takes_one_character_and_its_spans() {
        let row = |f: &dyn Fn(&mut DocWriter)| {
            let mut w = DocWriter::new(32, 1, 8).unwrap();
            w.begin_row();
            f(&mut w);
            w.end_row().unwrap();
            let d = decode(&w.finish().unwrap()).unwrap();
            (d.rows[0].clone(), d.spans[0].clone(), d.blank)
        };
        // Nothing to take.
        assert_eq!(row(&|w| w.pop_char()), (vec![], vec![], true));
        // A span shrinks, then goes.
        let (r, s, _) = row(&|w| {
            w.push(b"ab", red()).unwrap();
            w.pop_char();
        });
        assert_eq!((r, s), (b"a".to_vec(), vec![(0, 1, red())]));
        let (r, s, blank) = row(&|w| {
            w.push(b"a", red()).unwrap();
            w.pop_char();
        });
        assert_eq!((r, s, blank), (vec![], vec![], true), "the blank flag reads the row as it ended");
        // A character of four bytes in one go, and the row before it stays.
        let (r, s, _) = row(&|w| {
            w.push(b"a", Style::default()).unwrap();
            w.push("\u{1f600}".as_bytes(), red()).unwrap();
            w.pop_char();
        });
        assert_eq!((r, s), (b"a".to_vec(), vec![]));
        // Never into the row before.
        let mut w = DocWriter::new(32, 2, 8).unwrap();
        w.begin_row();
        w.push(b"ab", red()).unwrap();
        w.end_row().unwrap();
        w.begin_row();
        w.pop_char();
        w.push(b"c", red()).unwrap();
        w.pop_char();
        w.pop_char();
        w.end_row().unwrap();
        let d = decode(&w.finish().unwrap()).unwrap();
        assert_eq!(d.rows, vec![b"ab".to_vec(), vec![]]);
        assert_eq!(d.spans, vec![vec![(0, 2, red())], vec![]]);
    }

    #[test]
    fn a_span_never_merges_across_rows() {
        let mut w = DocWriter::new(16, 2, 0).unwrap();
        w.begin_row();
        w.push(b"ab", red()).unwrap();
        w.end_row().unwrap();
        w.begin_row();
        w.push(b"cd", red()).unwrap();
        w.end_row().unwrap();
        let dec = decode(&w.finish().unwrap()).unwrap();
        assert_eq!(dec.spans[0], vec![(0, 2, red())]);
        assert_eq!(dec.spans[1], vec![(0, 2, red())]);
    }

    #[test]
    fn blank_means_no_byte_other_than_space_and_tab() {
        let doc = |rows: &[&[u8]]| {
            let mut w = DocWriter::new(64, rows.len(), 0).unwrap();
            for r in rows {
                w.begin_row();
                w.push(r, Style::default()).unwrap();
                w.end_row().unwrap();
            }
            decode(&w.finish().unwrap()).unwrap().blank
        };
        assert!(doc(&[b""]));
        assert!(doc(&[b"  \t", b" "]));
        assert!(!doc(&[b"  ", b"a"]));
        assert!(!doc(&[b"\xc2\xa0"]), "a no-break space is text");
        // A restarted row counts what it holds at the end.
        let mut w = DocWriter::new(16, 1, 0).unwrap();
        w.begin_row();
        w.push(b"abc", Style::default()).unwrap();
        w.restart_row();
        w.push(b"   ", Style::default()).unwrap();
        w.end_row().unwrap();
        assert!(decode(&w.finish().unwrap()).unwrap().blank);
    }

    #[test]
    fn the_style_table_grows_past_its_first_reservation() {
        let mut w = DocWriter::new(4096, 1, 0).unwrap();
        w.begin_row();
        for i in 0..1000u32 {
            let st = Style { fg: 0x0200_0000 | i, ..Style::default() };
            w.push(b"x", st).unwrap();
        }
        w.end_row().unwrap();
        let dec = decode(&w.finish().unwrap()).unwrap();
        assert_eq!(dec.styles.len(), 1000);
        assert_eq!(dec.spans[0].len(), 1000);
    }

    /// The table is a linear search up to `SMALL_STYLES` styles and a hash
    /// table past it, filled when the list outgrows the search. Every style
    /// that comes back, before, at and after the switch, gets its old id,
    /// and ids follow the first appearance.
    #[test]
    fn a_style_found_again_keeps_its_id_across_the_switch_to_the_hash_table() {
        let st = |i: u32| Style { fg: 0x0200_0000 | i, ..Style::default() };
        for n in [1u32, 2, 7, 8, 9, 10, 11, 17, 100, 1000] {
            let mut w = DocWriter::new(4096, 1, 1).unwrap();
            w.begin_row();
            let mut want = Vec::new();
            // First appearance in order, then every style again in an order
            // that jumps around, a default-style byte between them so no
            // two spans merge.
            for i in 0..n {
                w.push(b"x", st(i)).unwrap();
                w.push(b"-", Style::default()).unwrap();
                want.push(i);
            }
            for k in 0..n {
                let i = (k * 7 + 3) % n;
                w.push(b"y", st(i)).unwrap();
                w.push(b"-", Style::default()).unwrap();
                want.push(i);
            }
            w.end_row().unwrap();
            let dec = decode(&w.finish().unwrap()).unwrap();
            assert_eq!(dec.styles, (0..n).map(st).collect::<Vec<_>>(), "n={n}: ids follow the first appearance");
            let got: Vec<Style> = dec.spans[0].iter().map(|s| s.2).collect();
            assert_eq!(got, want.iter().map(|&i| st(i)).collect::<Vec<_>>(), "n={n}");
        }
    }

    /// Without an escape byte no style can change, so no span can exist:
    /// a 100 MB plain log must not reserve a span table for its millions of
    /// rows. With escape bytes the reservation is `min(escs + rows,
    /// input_len - escs)`.
    #[test]
    fn a_writer_for_text_without_escape_bytes_reserves_no_spans() {
        let w = DocWriter::new(100_000_000, 1_700_000, 0).unwrap();
        assert_eq!(w.spans.capacity(), 0);
        assert!(w.rows.capacity() >= 1_700_000, "the rows are still reserved");
        let w = DocWriter::new(1000, 10, 5).unwrap();
        assert!(w.spans.capacity() >= 15, "escs + rows spans: {}", w.spans.capacity());
        let w = DocWriter::new(20, 10, 5).unwrap();
        assert!(w.spans.capacity() >= 15 && w.spans.capacity() < 25, "input_len - escs bounds it: {}", w.spans.capacity());
    }

    #[test]
    fn sizes_past_u32_are_errors_not_aborts() {
        // More rows than a doc can hold: refused before any allocation.
        match DocWriter::new(0, (u32::MAX as usize / 16) + 1, 0) {
            Err(e) => assert!(e.contains("too large"), "{e}"),
            Ok(_) => panic!("expected an error"),
        }
        match DocWriter::new(u32::MAX as usize + 1, 1, 0) {
            Err(e) => assert!(e.contains("too large"), "{e}"),
            Ok(_) => panic!("expected an error"),
        }
        // An allocation that cannot be made: an error message, never an abort.
        let mut v: Vec<[u32; 4]> = Vec::new();
        let e = reserve_exact(&mut v, usize::MAX, "rows").unwrap_err();
        assert!(e.starts_with("outtext: out of memory for rows"), "{e}");
        let mut bytes: Vec<u8> = Vec::new();
        assert!(reserve_exact(&mut bytes, usize::MAX, "text").is_err());
        assert!(reserve_exact(&mut bytes, 16, "text").is_ok());
        assert!(to_u32(u32::MAX as usize, "x").is_ok());
        assert!(to_u32(u32::MAX as usize + 1, "x").unwrap_err().contains("too large"));
    }

    #[test]
    fn a_push_past_the_reserved_text_grows_the_buffer_with_a_guard() {
        // The reservation was a lie (smaller than what is pushed): still no
        // abort, the buffer grows with try_reserve.
        let mut w = DocWriter::new(2, 1, 0).unwrap();
        w.begin_row();
        w.push(b"abcdefghij", Style::default()).unwrap();
        w.end_row().unwrap();
        let dec = decode(&w.finish().unwrap()).unwrap();
        assert_eq!(dec.rows, vec![b"abcdefghij".to_vec()]);
    }
}
