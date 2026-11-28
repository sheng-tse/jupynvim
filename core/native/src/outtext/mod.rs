//! Output text: the builder behind job kind 1536 (`JNV_KIND_OUTTEXT`, ABI
//! 1.2). Text goes in, one doc comes out: the rows of a notebook cell's
//! output with their colors, escape sequences and carriage returns resolved.
//! The same text in always gives the same rows, so a Lua fallback that
//! implements the row rule below (without the colors) shows identical text.
//!
//! # The row rule
//!
//! The text splits at every byte `\n` into pieces, one row each (a text with
//! n line feeds has n + 1 rows). Inside a piece, escape sequences (see
//! [`scan`]) are removed; an SGR sequence also changes the style of the text
//! that follows (see [`sgr`]), and the style carries over from one piece to
//! the next. A `\r` marks the row's content as overwritable and the first
//! visible byte after it starts the row over; trailing carriage returns
//! overwrite nothing. So `abc\r` is `abc`, `abc\rX` is `X` and `\rabc` is
//! `abc`. A visible byte is anything but a control (see below) or a byte of an
//! escape sequence: the tab and bytes of 0x80 or more are text.
//!
//! A backspace (`\b`) moves the cursor one character back, and what it moves
//! over counts as gone: it takes the character before it off the row, a whole
//! UTF-8 character, and what comes next follows what is left. So `abc\b` is
//! `ab`, `ab\bc` is `ac`, `50%\b\b\b` is empty and `-\b \bdone` is `done`,
//! which is what a spinner or a counter that redraws itself with backspaces
//! means. Before a character there is nothing to take: at the start of a row,
//! or right after a `\r` (`abc\r\b` is `abc`). The other C0 controls but the
//! tab (BEL, NUL, SO, SI, vertical tab, form feed and so on) and DEL show
//! nothing in a terminal and are removed without effect.
//!
//! An erase empties the row where the cursor is known to take the whole of
//! it (see [`RowMarks`]): after a `\r`, an erase to the end of the row or of
//! the row itself (`abc\r ESC [ K` is empty), and before a `\r`, with no
//! visible byte between, an erase of the row or to the cursor, which stands at
//! the end of what the row holds (`abc ESC [ 2 K \r` is empty). Any other
//! sequence between changes nothing. Everywhere else an erase is removed with
//! no effect, so `abc ESC [ 2 K def` is `abcdef`: the rule has no columns.
//!
//! # The doc
//!
//! Little-endian `u32` fields:
//!
//! ```text
//! offset 0   "JNO1"
//! offset 4   nrows      number of pieces, at least 1
//! offset 8   nspans
//! offset 12  nstyles
//! offset 16  text_len
//! offset 20  flags      bit 0 BLANK: no row holds a byte other than 0x20 0x09
//! offset 24  rows[nrows]    { text_off, text_len, span_first, span_count }   16 bytes each
//! then       spans[nspans]  { start, end, style }                            12 bytes each
//! then       styles[nstyles] { fg, bg, ul, attrs }                           16 bytes each
//! then       text[text_len]
//! ```
//!
//! `text_off` is relative to the text section and `span_first` indexes the
//! spans. A span's `start` and `end` are byte offsets in its row's text,
//! with `end > start`, ascending and never overlapping; its `style` is below
//! `nstyles`. Spans cover only bytes with a style other than the default,
//! and adjacent bytes of one style are one span. The styles are all distinct
//! and none is the default. A row's text never holds a control byte other
//! than the tab (the row rule reads them all). A color is 0 (default), `0x01000000 | n` (palette
//! index n, 0 to 255) or `0x02000000 | 0xRRGGBB`; the attribute bits are
//! bold 1, dim 2, italic 4, strikethrough 8, reverse 16 and, in bits 8 to
//! 10, the underline style (0 none to 5 dashed).
//!
//! A size past `u32::MAX` and an allocation that fails are errors (status
//! `JNV_ERR`, the message as the result), never an abort.

pub mod doc;
pub mod scan;
pub mod sgr;
pub mod store;
pub mod window;

use doc::DocWriter;
use scan::{esc_at, has_other_control, next_control, Erase, Esc};
pub use sgr::Style;

/// The first four bytes of a doc.
pub const MAGIC: [u8; 4] = *b"JNO1";
/// Bytes before the rows.
pub const HEADER_LEN: usize = 24;
/// Bytes of one row entry.
pub const ROW_LEN: usize = 16;
/// Bytes of one span entry.
pub const SPAN_LEN: usize = 12;
/// Bytes of one style entry.
pub const STYLE_LEN: usize = 16;
/// Flag bit 0: no row holds a byte other than blanks.
pub const FLAG_BLANK: u32 = 1;

/// Build the doc of `input`: the kind 1536 job.
pub fn build(input: &[u8]) -> Result<Vec<u8>, String> {
    if input.len() as u64 > doc::MAX_LEN {
        return Err(format!("outtext: input too large ({} bytes, the limit is {})", input.len(), u32::MAX));
    }
    let rows = memchr::memchr_iter(b'\n', input).count() + 1;
    let escs = memchr::memchr_iter(0x1b, input).count();
    let mut w = DocWriter::new(input.len(), rows, escs)?;
    build_pieces(&mut w, input, 0, input.len(), &mut Style::default())?;
    w.finish()
}

/// Where `build_pieces` and `scan_pieces` write rows: the doc writer, which
/// keeps them, and the store's index tracker, which only keeps what a later
/// build needs of them. One row rule drives both, so the index and the
/// builder never disagree about a row.
pub(crate) trait RowSink {
    /// A row starts at input offset `at`, with `style` in force there.
    fn begin_row(&mut self, at: usize, style: Style);
    /// Visible bytes written in `style` to the open row.
    fn push(&mut self, bytes: &[u8], style: Style) -> Result<(), String>;
    /// The open row starts over (a carriage return came before the bytes
    /// that follow, or an erase took the row): everything written to it so
    /// far is dropped. `resume` is what a later build needs to continue the
    /// row from here.
    fn restart_row(&mut self, resume: Resume);
    /// The last character of the open row is taken off (a backspace).
    fn pop_char(&mut self);
    /// The open row ends at input offset `at`: at a line feed (`lf`) or at
    /// the end of the input.
    fn end_row(&mut self, at: usize, lf: bool) -> Result<(), String>;
}

/// Where the row rule stands right after a restart of the open row: the
/// input offset it goes on from, the style in force and the row marks. A
/// row built from here is the row built from its start, because everything
/// before the restart was dropped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Resume {
    pub(crate) off: usize,
    pub(crate) style: Style,
    pub(crate) marks: RowMarks,
}

/// The row rule over `input[start..end]`, which holds whole pieces: `start`
/// is 0 or just after a line feed, `end` is the length of `input` or the
/// index of a line feed. One row per piece goes to `w`; `style` is the
/// style in force at `start` and the one at `end` on return. Every search
/// stops at `end`.
pub(crate) fn build_pieces<S: RowSink>(
    w: &mut S,
    input: &[u8],
    start: usize,
    end: usize,
    style: &mut Style,
) -> Result<(), String> {
    let mut marks = RowMarks::default();
    w.begin_row(start, *style);
    scan_pieces(w, input, start, end, style, &mut marks, false).map(|_| ())
}

/// The row rule from the middle of a row: `input[start..end]` goes on from a
/// row that is open in `w` (the caller began it), where `style` and `marks`
/// are what the rule holds at `start`. Returns the offset it stopped at:
/// `end`, or, when `stop_unstable` and the input ends inside an escape
/// sequence that more bytes could change the reading of, the offset of that
/// sequence's ESC: nothing from it on has been read, and `style`, `marks`
/// and `w` are as they were there. An escape sequence the input ends inside
/// is one that `esc_at` ends at the last byte, not as a color or an erase,
/// which a final byte makes: a CSI cut short, a string with no terminator
/// yet, an ESC alone.
pub(crate) fn scan_pieces<S: RowSink>(
    w: &mut S,
    input: &[u8],
    start: usize,
    end: usize,
    style: &mut Style,
    marks: &mut RowMarks,
    stop_unstable: bool,
) -> Result<usize, String> {
    // Where the open piece ends (its line feed, or `end`), found when the
    // first escape of the piece needs it.
    let mut piece_end = usize::MAX;
    let mut i = start;
    let next: fn(&[u8]) -> Option<usize> =
        if has_other_control(&input[start..end]) { next_control } else { |hay| memchr::memchr3(b'\n', 0x1b, b'\r', hay) };
    loop {
        let Some(off) = next(&input[i..end]) else {
            visible(w, marks, &input[i..end], *style, i)?;
            w.end_row(end, end < input.len())?;
            return Ok(end);
        };
        let at = i + off;
        visible(w, marks, &input[i..at], *style, i)?;
        match input[at] {
            b'\n' => {
                w.end_row(at, true)?;
                w.begin_row(at + 1, *style);
                *marks = RowMarks::default();
                piece_end = usize::MAX;
                i = at + 1;
            }
            b'\r' => {
                if marks.carriage_return() {
                    w.restart_row(Resume { off: at + 1, style: *style, marks: *marks });
                }
                i = at + 1;
            }
            0x08 => {
                if marks.backspace() {
                    w.pop_char();
                }
                i = at + 1;
            }
            0x1b => {
                if piece_end == usize::MAX {
                    piece_end = memchr::memchr(b'\n', &input[at..end]).map_or(end, |o| at + o);
                }
                let (e, esc) = esc_at(&input[..piece_end], at);
                match esc {
                    Esc::Sgr(params) => sgr::apply(style, params),
                    Esc::Erase(kind) => {
                        if marks.erase(kind) {
                            w.restart_row(Resume { off: e, style: *style, marks: *marks });
                        }
                    }
                    Esc::Other => {
                        // The sequence runs to the end of the input: the
                        // bytes that come next may end it differently. (One
                        // that stops a byte short of the end, a string cut
                        // by an ESC, is read the same either way: that ESC
                        // is read next, alone or as the ST it starts.)
                        if stop_unstable && piece_end == end && e >= end {
                            return Ok(at);
                        }
                    }
                }
                i = e;
            }
            _ => i = at + 1,
        }
    }
}

/// Append a run of visible bytes starting at input offset `at`; the first
/// one after a carriage return starts the row over.
fn visible<S: RowSink>(w: &mut S, marks: &mut RowMarks, run: &[u8], style: Style, at: usize) -> Result<(), String> {
    if run.is_empty() {
        return Ok(());
    }
    if marks.run() {
        w.restart_row(Resume { off: at, style, marks: *marks });
    }
    w.push(run, style)
}

/// What the row rule knows between the bytes of the open row: whether the
/// cursor is at the row start or at the end of what the row holds. That is
/// all an erase and a backspace need, and the rule keeps no columns. Each
/// method but `backspace` returns true when the row is empty from that byte
/// on. Sequences that move the cursor are not followed: an erase after one
/// reads as if it had not moved.
#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct RowMarks {
    /// A carriage return and no visible byte since: the cursor is at the row
    /// start, and the first visible byte starts the row over.
    pending_cr: bool,
    /// An erase took everything before the cursor, which stood at the end of
    /// what the row holds, and no visible byte since. The next carriage
    /// return empties the row; text right after the erase stays behind what
    /// came before it (`abc ESC [ 2 K def` is `abcdef`).
    erased: bool,
}

impl RowMarks {
    /// A run of visible bytes.
    pub(crate) fn run(&mut self) -> bool {
        self.erased = false;
        std::mem::take(&mut self.pending_cr)
    }

    /// A backspace: true when it has a character before it to take. After a
    /// carriage return the cursor is at the row start; the row's text stays
    /// until something overwrites it.
    pub(crate) fn backspace(&self) -> bool {
        !self.pending_cr
    }

    /// A carriage return.
    pub(crate) fn carriage_return(&mut self) -> bool {
        self.pending_cr = true;
        std::mem::take(&mut self.erased)
    }

    /// An erase of the cursor's row.
    pub(crate) fn erase(&mut self, kind: Erase) -> bool {
        if self.pending_cr {
            return kind != Erase::ToStart;
        }
        self.erased |= kind != Erase::ToEnd;
        false
    }
}

/// A doc taken apart.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decoded {
    /// The text of each row.
    pub rows: Vec<Vec<u8>>,
    /// The spans of each row: `(start, end, style)`.
    pub spans: Vec<Vec<(u32, u32, Style)>>,
    /// The style table.
    pub styles: Vec<Style>,
    /// The BLANK flag.
    pub blank: bool,
}

fn rd(doc: &[u8], off: usize) -> Result<u32, String> {
    match doc.get(off..off + 4) {
        Some(b) => Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]])),
        None => Err(format!("outtext doc: truncated at byte {off}")),
    }
}

fn valid_color(c: u32) -> bool {
    match c >> 24 {
        0 => c == 0,
        1 => c & 0x00ff_ffff <= 255,
        2 => true,
        _ => false,
    }
}

/// Take a doc apart, checking every rule of the format: the magic, the
/// exact length, the row, span and style tables, the invariants of rows,
/// spans and styles and the BLANK flag. For tests and Rust callers; an
/// error names the first rule broken.
pub fn decode(doc: &[u8]) -> Result<Decoded, String> {
    decode_with(doc, &MAGIC, HEADER_LEN, false)
}

/// [`decode`] for a doc with another magic and header length (the window
/// doc's): the same rules for the rows, spans, styles and the BLANK flag,
/// which come right after the header. `allow_empty` accepts a doc with no
/// rows.
pub(crate) fn decode_with(doc: &[u8], magic: &[u8; 4], header_len: usize, allow_empty: bool) -> Result<Decoded, String> {
    if doc.len() < header_len {
        return Err("outtext doc: shorter than its header".to_string());
    }
    if doc[..4] != magic[..] {
        return Err("outtext doc: bad magic".to_string());
    }
    let nrows = rd(doc, 4)? as usize;
    let nspans = rd(doc, 8)? as usize;
    let nstyles = rd(doc, 12)? as usize;
    let text_len = rd(doc, 16)? as usize;
    let flags = rd(doc, 20)?;
    if flags & !FLAG_BLANK != 0 {
        return Err(format!("outtext doc: unknown flags {flags:#x}"));
    }
    if nrows == 0 && !allow_empty {
        return Err("outtext doc: no rows".to_string());
    }
    let want = header_len as u64
        + ROW_LEN as u64 * nrows as u64
        + SPAN_LEN as u64 * nspans as u64
        + STYLE_LEN as u64 * nstyles as u64
        + text_len as u64;
    if want != doc.len() as u64 {
        return Err(format!("outtext doc: length {} but the header says {want}", doc.len()));
    }
    let rows_at = header_len;
    let spans_at = rows_at + ROW_LEN * nrows;
    let styles_at = spans_at + SPAN_LEN * nspans;
    let text_at = styles_at + STYLE_LEN * nstyles;

    let mut styles = Vec::with_capacity(nstyles);
    let mut seen = std::collections::HashSet::with_capacity(nstyles);
    for k in 0..nstyles {
        let o = styles_at + STYLE_LEN * k;
        let st = Style { fg: rd(doc, o)?, bg: rd(doc, o + 4)?, ul: rd(doc, o + 8)?, attrs: rd(doc, o + 12)? };
        if !valid_color(st.fg) || !valid_color(st.bg) || !valid_color(st.ul) {
            return Err(format!("outtext doc: style {k} has an invalid color {st:?}"));
        }
        let bits = sgr::A_BOLD | sgr::A_DIM | sgr::A_ITALIC | sgr::A_STRIKE | sgr::A_REVERSE | sgr::UL_MASK;
        if st.attrs & !bits != 0 || (st.attrs & sgr::UL_MASK) >> sgr::UL_SHIFT > 5 {
            return Err(format!("outtext doc: style {k} has invalid attributes {st:?}"));
        }
        if st.is_default() {
            return Err(format!("outtext doc: style {k} is the default style"));
        }
        if !seen.insert(st) {
            return Err(format!("outtext doc: style {k} repeats an earlier style"));
        }
        styles.push(st);
    }

    let mut rows = Vec::with_capacity(nrows);
    let mut spans_out = Vec::with_capacity(nrows);
    let mut next_text = 0usize;
    let mut next_span = 0usize;
    let mut any_nonblank = false;
    for r in 0..nrows {
        let o = rows_at + ROW_LEN * r;
        let (toff, tlen) = (rd(doc, o)? as usize, rd(doc, o + 4)? as usize);
        let (sfirst, scount) = (rd(doc, o + 8)? as usize, rd(doc, o + 12)? as usize);
        if toff != next_text || toff + tlen > text_len {
            return Err(format!("outtext doc: row {r} text range {toff}+{tlen} breaks the layout"));
        }
        if sfirst != next_span || sfirst + scount > nspans {
            return Err(format!("outtext doc: row {r} span range {sfirst}+{scount} breaks the layout"));
        }
        next_text += tlen;
        next_span += scount;
        let text = &doc[text_at + toff..text_at + toff + tlen];
        if let Some(p) = next_control(text) {
            return Err(format!("outtext doc: row {r} holds the control byte {:#04x} at {p}", text[p]));
        }
        any_nonblank |= text.iter().any(|&b| !matches!(b, b' ' | b'\t'));
        let mut row_spans: Vec<(u32, u32, Style)> = Vec::with_capacity(scount);
        let mut prev: Option<(u32, u32, u32)> = None;
        for k in sfirst..sfirst + scount {
            let so = spans_at + SPAN_LEN * k;
            let (a, b, st) = (rd(doc, so)?, rd(doc, so + 4)?, rd(doc, so + 8)?);
            if a >= b || b as usize > tlen {
                return Err(format!("outtext doc: row {r} span {a}..{b} is empty or outside its {tlen}-byte row"));
            }
            if st as usize >= nstyles {
                return Err(format!("outtext doc: row {r} span {a}..{b} uses style {st} of {nstyles}"));
            }
            if let Some((_, pb, pst)) = prev {
                if a < pb {
                    return Err(format!("outtext doc: row {r} span {a}..{b} overlaps or precedes the span before it"));
                }
                if a == pb && st == pst {
                    return Err(format!("outtext doc: row {r} span {a}..{b} abuts a span of the same style"));
                }
            }
            prev = Some((a, b, st));
            row_spans.push((a, b, styles[st as usize]));
        }
        rows.push(text.to_vec());
        spans_out.push(row_spans);
    }
    if next_text != text_len {
        return Err(format!("outtext doc: the rows use {next_text} of {text_len} text bytes"));
    }
    if next_span != nspans {
        return Err(format!("outtext doc: the rows use {next_span} of {nspans} spans"));
    }
    let blank = flags & FLAG_BLANK != 0;
    if blank == any_nonblank {
        return Err(format!("outtext doc: the BLANK flag is {blank} but the rows say {}", !any_nonblank));
    }
    Ok(Decoded { rows, spans: spans_out, styles, blank })
}

#[cfg(test)]
mod tests {
    use super::scan::reference_rows;
    use super::scan::testgen::{random_input, Rng};
    use super::sgr::{A_BOLD, A_REVERSE, COLOR_INDEX, COLOR_RGB};
    use super::*;

    fn idx(n: u32) -> Style {
        Style { fg: COLOR_INDEX | n, ..Style::default() }
    }

    fn doc(input: &str) -> Decoded {
        decode(&build(input.as_bytes()).unwrap()).unwrap_or_else(|e| panic!("{input:?}: {e}"))
    }

    fn rows(input: &str) -> Vec<String> {
        doc(input).rows.into_iter().map(|r| String::from_utf8(r).unwrap()).collect()
    }

    fn u32_at(d: &[u8], off: usize) -> u32 {
        u32::from_le_bytes(d[off..off + 4].try_into().unwrap())
    }

    #[test]
    fn the_documented_example() {
        let input = "\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m";
        let bytes = build(input.as_bytes()).unwrap();
        let d = decode(&bytes).unwrap();
        assert_eq!(d.rows, vec![b"red and bold green".to_vec()]);
        let bold_green = Style { fg: COLOR_INDEX | 2, attrs: A_BOLD, ..Style::default() };
        assert_eq!(d.spans, vec![vec![(0, 3, idx(1)), (8, 18, bold_green)]]);
        assert_eq!(d.styles, vec![idx(1), bold_green]);
        assert!(!d.blank);
        // Header, sizes and the length formula: 24 + 16 * 1 + 12 * 2 + 16 * 2 + 18.
        assert_eq!(&bytes[..4], b"JNO1");
        assert_eq!(
            (u32_at(&bytes, 4), u32_at(&bytes, 8), u32_at(&bytes, 12), u32_at(&bytes, 16), u32_at(&bytes, 20)),
            (1, 2, 2, 18, 0)
        );
        assert_eq!(bytes.len(), 24 + 16 + 24 + 32 + 18);
        // The row entry, the spans and the styles at their offsets.
        assert_eq!((u32_at(&bytes, 24), u32_at(&bytes, 28), u32_at(&bytes, 32), u32_at(&bytes, 36)), (0, 18, 0, 2));
        assert_eq!((u32_at(&bytes, 40), u32_at(&bytes, 44), u32_at(&bytes, 48)), (0, 3, 0));
        assert_eq!((u32_at(&bytes, 52), u32_at(&bytes, 56), u32_at(&bytes, 60)), (8, 18, 1));
        assert_eq!(
            (u32_at(&bytes, 64), u32_at(&bytes, 68), u32_at(&bytes, 72), u32_at(&bytes, 76)),
            (0x0100_0001, 0, 0, 0)
        );
        assert_eq!((u32_at(&bytes, 80), u32_at(&bytes, 92)), (0x0100_0002, 1), "bold green: color 2, bold bit");
        assert_eq!(&bytes[96..], b"red and bold green");
    }

    #[test]
    fn row_counts_follow_the_line_feeds() {
        assert_eq!(rows(""), vec![""]);
        assert_eq!(rows("\n"), vec!["", ""]);
        assert_eq!(rows("a\nb\n"), vec!["a", "b", ""]);
        assert_eq!(rows("\n\n\n"), vec!["", "", "", ""]);
        assert_eq!(rows("one"), vec!["one"]);
        let empty = build(b"").unwrap();
        assert_eq!(empty.len(), 24 + 16);
        assert_eq!(u32_at(&empty, 4), 1);
    }

    #[test]
    fn carriage_returns_overwrite_only_when_something_visible_follows() {
        assert_eq!(rows("abc\r"), vec!["abc"]);
        assert_eq!(rows("abc\rX"), vec!["X"]);
        assert_eq!(rows("abc\r\r"), vec!["abc"]);
        assert_eq!(rows("\rabc"), vec!["abc"]);
        assert_eq!(rows("a\r\x1b[0m"), vec!["a"]);
        assert_eq!(rows("a\r\n"), vec!["a", ""]);
        assert_eq!(rows("0\r1\r2\r"), vec!["2"]);
        assert_eq!(rows("a\r\x1b[2Kb"), vec!["b"]);
        assert_eq!(rows("abc\r\ndef\r\n"), vec!["abc", "def", ""], "CRLF line endings");
        assert_eq!(rows("abc\r\r\ndef"), vec!["abc", "def"]);
        assert_eq!(
            rows("\r 10%|█         | 1/10\r 20%|██        | 2/10"),
            vec![" 20%|██        | 2/10"],
            "a tqdm line shows its last state"
        );
        assert_eq!(rows("x\ry\rz\nw"), vec!["z", "w"]);
    }

    /// A program that clears its own row: `print(f'\rprocessing {i}', end='')`
    /// in a loop, then `print('\r\033[K', end='')`. A terminal shows nothing
    /// and neither does the row. Every erase that takes the whole row from the
    /// row start, and what comes after it.
    #[test]
    fn an_erase_at_the_row_start_empties_the_row() {
        for erase in ["\x1b[K", "\x1b[0K", "\x1b[00K", "\x1b[2K", "\x1b[02K", "\x1b[J", "\x1b[0J", "\x1b[2J"] {
            let at = |s: String, want: Vec<&str>| assert_eq!(rows(&s), want, "{s:?}");
            at(format!("\rprocessing 0\rprocessing 2\r{erase}"), vec![""]);
            at(format!("abc\r{erase}\n"), vec!["", ""]);
            at(format!("kept\nabc\r{erase}\n"), vec!["kept", "", ""]);
            at(format!("abc\r{erase}\nnext\n"), vec!["", "next", ""]);
            at(format!("abc\r{erase}done\n"), vec!["done", ""]);
            at(format!("abc\r\r{erase}"), vec![""]);
            at(format!("abc\r\x1b[0m{erase}"), vec![""]);
            at(format!("abc\r{erase}\x1b[0m"), vec![""]);
            at(format!("abc\r\x1b[?25h{erase}"), vec![""]);
            at(format!("abc\r{erase}\r"), vec![""]);
        }
    }

    /// `print('\033[2K', end='\r')`: the row went first and the cursor after
    /// it. `ESC [ 1 K` takes the row as well: the cursor is at the end of what
    /// the row holds.
    #[test]
    fn a_whole_row_erase_then_a_carriage_return_empties_the_row() {
        for erase in ["\x1b[2K", "\x1b[1K", "\x1b[2J", "\x1b[1J"] {
            let at = |s: String, want: Vec<&str>| assert_eq!(rows(&s), want, "{s:?}");
            at(format!("abc{erase}\r"), vec![""]);
            at(format!("abc{erase}\r\n"), vec!["", ""]);
            at(format!("kept\nabc{erase}\r\n"), vec!["kept", "", ""]);
            at(format!("abc{erase}\x1b[0m\r"), vec![""]);
            at(format!("abc{erase}\rdef"), vec!["def"]);
            at(format!("{erase}\rp1{erase}\rp2"), vec!["p2"]);
            at(format!("{erase}\rp1{erase}\rp2{erase}\r"), vec![""]);
            at(format!("a\rabc{erase}\r"), vec![""]);
        }
    }

    /// What is no row erase stays what it was.
    #[test]
    fn other_erases_leave_the_row_alone() {
        // No carriage return: the row rule keeps the bytes (a terminal keeps
        // the cursor's column, which the rule does not model).
        assert_eq!(rows("abc\x1b[2Kdef"), vec!["abcdef"]);
        assert_eq!(rows("abc\x1b[2Kdef\r"), vec!["abcdef"]);
        assert_eq!(rows("abc\x1b[1Kdef\r"), vec!["abcdef"]);
        assert_eq!(rows("abc\x1b[2K"), vec!["abc"]);
        assert_eq!(rows("abc\x1b[2K\n"), vec!["abc", ""]);
        // After the text an erase to the end of the row takes nothing.
        assert_eq!(rows("abc\x1b[K\r"), vec!["abc"]);
        assert_eq!(rows("abc\x1b[0K\r"), vec!["abc"]);
        assert_eq!(rows("abc\x1b[J\r"), vec!["abc"]);
        assert_eq!(rows("\rabc\x1b[K\rdef\x1b[K"), vec!["def"]);
        // At the row start an erase to the cursor takes one cell, not the row.
        assert_eq!(rows("abc\r\x1b[1K"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[1J"), vec!["abc"]);
        // Sequences that erase no row of text: only the scrollback, an unknown
        // parameter, a private marker, an intermediate byte.
        assert_eq!(rows("abc\r\x1b[3J"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[3K"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[12K"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[?2K"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[ K"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[1;2K"), vec!["abc"], "the first parameter decides");
        assert_eq!(rows("abc\x1b[3J\r"), vec!["abc"]);
        assert_eq!(rows("abc\x1b[?2K\r"), vec!["abc"]);
        // A sequence that only looks like one: the letter is text or part of a string.
        assert_eq!(rows("abc\r\x1bK"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b]0;\x1b[K"), vec![""], "the ESC cuts the string short and the erase is read");
        assert_eq!(rows("abc\r\x1b]0;[K\x07"), vec!["abc"]);
        // A trailing carriage return with nothing that erases.
        assert_eq!(rows("abc\r"), vec!["abc"]);
        assert_eq!(rows("abc\r\x1b[0m"), vec!["abc"]);
        assert_eq!(rows("a\r\x1b[2Kb"), vec!["b"]);
    }

    #[test]
    fn an_emptied_row_keeps_no_spans_and_the_style_goes_on() {
        let d = doc("\x1b[31mabc\r\x1b[K");
        assert_eq!(d.rows, vec![b"".to_vec()]);
        assert_eq!(d.spans, vec![vec![]]);
        assert!(d.blank, "a row that was cleared is blank");
        assert!(doc("abc\x1b[2K\r").blank);
        assert!(doc("\rabc\r\x1b[K\n").blank);
        assert!(!doc("abc\r\x1b[1K").blank);
        assert!(!doc("abc\x1b[K\r").blank);
        let d = doc("\x1b[31mabc\r\x1b[Kdef");
        assert_eq!(d.rows, vec![b"def".to_vec()]);
        assert_eq!(d.spans, vec![vec![(0, 3, idx(1))]], "def is red");
        let d = doc("\x1b[31mabc\x1b[2K\rdef");
        assert_eq!(d.spans, vec![vec![(0, 3, idx(1))]], "def is red");
    }

    #[test]
    fn style_persists_across_carriage_returns_and_rows() {
        let d = doc("\x1b[31mabc\rdef");
        assert_eq!(d.rows, vec![b"def".to_vec()]);
        assert_eq!(d.spans, vec![vec![(0, 3, idx(1))]], "def is red");
        let d = doc("\x1b[31ma\nb\x1b[0m");
        assert_eq!(d.rows, vec![b"a".to_vec(), b"b".to_vec()]);
        assert_eq!(d.spans, vec![vec![(0, 1, idx(1))], vec![(0, 1, idx(1))]], "b is red too");
        // A reset before the visible byte after the carriage return.
        let d = doc("\x1b[31mabc\r\x1b[0mdef");
        assert_eq!(d.rows, vec![b"def".to_vec()]);
        assert_eq!(d.spans, vec![vec![]]);
    }

    #[test]
    fn a_backspace_takes_the_character_before_it() {
        assert_eq!(rows("abc\x08"), vec!["ab"]);
        assert_eq!(rows("ab\x08c"), vec!["ac"]);
        assert_eq!(rows("abc\x08\x08\x08"), vec![""]);
        assert_eq!(rows("ab\x08\x08\x08\x08c"), vec!["c"], "past the row start: nothing more to take");
        assert_eq!(rows("\x08abc"), vec!["abc"], "nothing before it");
        assert_eq!(rows("a\nb\x08\x08\nc"), vec!["a", "", "c"], "never across a line feed");
        // A whole character, of any length.
        assert_eq!(rows("a\u{e9}\x08"), vec!["a"]);
        assert_eq!(rows("a\u{6f22}\x08"), vec!["a"]);
        assert_eq!(rows("a\u{1f600}\x08b"), vec!["ab"]);
        assert_eq!(rows("e\u{301}\x08"), vec!["e"], "a combining mark is a character");
        // The forms programs write.
        assert_eq!(rows("Installing ... -\x08 \x08\\\x08 \x08done"), vec!["Installing ... done"], "pip's spinner");
        assert_eq!(rows("Solving: /\x08-\x08\\\x08|\x08done"), vec!["Solving: done"], "conda's spinner");
        assert_eq!(rows("  0%\x08\x08\x08\x08    \x08\x08\x08\x08  3%\x08\x08\x08\x08"), vec![""], "7-Zip's counter");
        assert_eq!(rows("abc\x08 \x08"), vec!["ab"], "the terminal's rubout");
        assert_eq!(rows("b\x08bo\x08ol\x08ld\x08d"), vec!["bold"], "overstrike");
        assert_eq!(rows("_\x08u"), vec!["u"]);
        // With carriage returns: keras' frames, read before the return.
        assert_eq!(rows("1/3 [=>]\x08\x08\x08\x08\x08\x08\x08\x08\r2/3 [==>] done\n"), vec!["2/3 [==>] done", ""]);
        assert_eq!(rows("\x08\x08\x08\x08\r1/3\x08\x08\x08\x08\x08\r2/3\x08\x08\x08\r3/3"), vec!["3/3"]);
        assert_eq!(rows("abc\x08\x08\x08\r"), vec![""], "taken back before the return");
        assert_eq!(rows("ab\x08\r"), vec!["a"]);
        // Right after a carriage return the cursor is at the row start.
        assert_eq!(rows("abc\r\x08"), vec!["abc"]);
        assert_eq!(rows("abc\r\x08\x08X"), vec!["X"]);
        assert_eq!(rows("abc\rde\x08"), vec!["d"]);
        assert_eq!(rows("abc\rde\x08\x08\x08"), vec![""], "what the return let go of does not come back");
        // With erases: the cursor stays where the backspace left it.
        assert_eq!(rows("abc\x08\x1b[K"), vec!["ab"]);
        assert_eq!(rows("abc\x1b[2K\x08\r"), vec![""], "the erase still takes the row");
        assert_eq!(rows("abc\r\x08\x1b[K"), vec![""]);
        assert_eq!(rows("abc\x1b[2K\x08d\r"), vec!["abd"], "text after the erase ends it");
        // Between escape sequences, which it cannot take.
        assert_eq!(rows("a\x1b[31mb\x1b[0m\x08\x08c"), vec!["c"]);
        assert_eq!(rows("\x1b]0;title\x08\x07a"), vec!["a"], "inside a string it is the string's");
    }

    #[test]
    fn a_backspace_takes_the_style_of_what_it_took() {
        let red = idx(1);
        let d = doc("\x1b[31mabc\x08");
        assert_eq!(d.rows, vec![b"ab".to_vec()]);
        assert_eq!(d.spans, vec![vec![(0, 2, red)]]);
        let d = doc("\x1b[31mabc\x08\x08\x08");
        assert_eq!(d.rows, vec![b"".to_vec()]);
        assert_eq!(d.spans, vec![vec![]]);
        // Written again in the style of the span it shrank: one span.
        let d = doc("\x1b[31mabc\x08d");
        assert_eq!(d.spans, vec![vec![(0, 3, red)]]);
        // Across spans, and a span of a character of several bytes.
        let d = doc("a\x1b[31mb\x1b[32mc\x08\x08d\x1b[0me");
        assert_eq!(d.rows, vec![b"ade".to_vec()]);
        assert_eq!(d.spans, vec![vec![(1, 2, idx(2))]]);
        let d = doc("\x1b[31m\u{6f22}\u{6f22}\x08");
        assert_eq!(d.rows, vec!["\u{6f22}".as_bytes().to_vec()]);
        assert_eq!(d.spans, vec![vec![(0, 3, red)]]);
        // Default text taken leaves the span before it alone.
        let d = doc("\x1b[31ma\x1b[0mb\x08");
        assert_eq!(d.spans, vec![vec![(0, 1, red)]]);
    }

    #[test]
    fn a_row_with_a_control_byte_is_a_broken_doc() {
        let bad = |b: u8| {
            let mut w = DocWriter::new(8, 1, 0).unwrap();
            w.begin_row();
            w.push(&[b'a', b], Style::default()).unwrap();
            w.end_row().unwrap();
            decode(&w.finish().unwrap())
        };
        for b in [0x00, 0x07, 0x08, 0x0a, 0x0b, 0x0c, 0x0d, 0x1b, 0x1f, 0x7f] {
            assert!(bad(b).unwrap_err().contains("control byte"), "{b:#04x}");
        }
        assert!(bad(b'\t').is_ok());
    }

    #[test]
    fn adjacent_runs_of_one_style_merge() {
        let d = doc("\x1b[31mab\x1b[31mcd");
        assert_eq!(d.spans, vec![vec![(0, 4, idx(1))]]);
        let d = doc("\x1b[31mab\x1b[0m\x1b[31mcd");
        assert_eq!(d.spans, vec![vec![(0, 4, idx(1))]]);
        let d = doc("\x1b[31mab\x1b[32mcd");
        assert_eq!(d.spans, vec![vec![(0, 2, idx(1)), (2, 4, idx(2))]]);
        let d = doc("\x1b[31mab\x1b[0mcd\x1b[31mef");
        assert_eq!(d.spans, vec![vec![(0, 2, idx(1)), (4, 6, idx(1))]]);
        assert_eq!(d.styles.len(), 1, "one entry for one style");
    }

    #[test]
    fn the_blank_flag() {
        assert!(doc("").blank);
        assert!(doc("  \t").blank);
        assert!(doc("\x1b[31m\x1b[0m").blank);
        assert!(doc("abc\r   ").blank);
        assert!(doc(" \n\t\n").blank);
        assert!(doc("\x0b\x0c").blank);
        assert!(doc("\x00\x07\x7f").blank, "removed controls leave nothing");
        assert!(doc("a\x08").blank, "a backspace took the only character");
        assert!(doc("ab\r\x1b[K\n-\x08 \x08").blank);
        assert!(!doc("a").blank);
        assert!(!doc("  \na").blank);
        assert!(!doc("ab\x08").blank);
        assert!(!doc("\u{a0}").blank);
        assert!(!doc("\x1b[31m  x").blank);
    }

    #[test]
    fn escapes_and_controls_are_removed_or_kept_by_the_grammar() {
        assert_eq!(rows("a\x1b[2Kb"), vec!["ab"]);
        assert_eq!(rows("a\x1b[?25lb\x1b[?25h"), vec!["ab"]);
        assert_eq!(rows("\x1b]8;;http://x.y/\x07link\x1b]8;;\x07"), vec!["link"]);
        assert_eq!(rows("\x1b]8;;http://x.y/\x1b\\link\x1b]8;;\x1b\\"), vec!["link"]);
        assert_eq!(rows("\x1b[2~k"), vec!["k"]);
        assert_eq!(rows("\x1b(Bplain"), vec!["plain"]);
        assert_eq!(rows("\x1b7a\x1b8b\x1bMc"), vec!["abc"]);
        assert_eq!(rows("a\x1bPq#0\x1b\\b"), vec!["ab"]);
        assert_eq!(rows("a\x1b_Ga=T;AAAA\x1b\\b"), vec!["ab"]);
        assert_eq!(rows("a\x1b"), vec!["a"], "ESC at the end");
        assert_eq!(rows("a\x1b\x1b[31mb"), vec!["ab"]);
        assert_eq!(rows("\x1b[31"), vec![""], "cut by the end");
        assert_eq!(rows("\x1b[31\nm"), vec!["", "m"], "no sequence spans a line feed");
        assert_eq!(rows("\x1b]0;title"), vec![""], "unterminated string");
        assert_eq!(rows("x\x1b]0;title\ny"), vec!["x", "y"]);
        // C0 controls and DEL are removed, tabs and C1 bytes stay text.
        assert_eq!(rows("a\x00b\x01c\x7fd\x07e\x0bf\x0cg\x0eh\x0fi\x1aj\x1ck\x1fl"), vec!["abcdefghijkl"]);
        assert_eq!(rows("a\tb"), vec!["a\tb"]);
        assert_eq!(rows("\x1b[3\x07m"), vec!["m"], "BEL after a broken CSI is removed too");
        assert_eq!(
            build(b"\xc2\x9b31m").map(|d| decode(&d).unwrap().rows).unwrap(),
            vec![b"\xc2\x9b31m".to_vec()],
            "8-bit CSI is text"
        );
        // Non-ASCII text is intact.
        assert_eq!(rows("caf\u{e9} \u{6f22}\u{5b57} \u{1f600} \u{5e9}\u{5dc}\u{5d5}\u{5dd} e\u{301}"), vec!["caf\u{e9} \u{6f22}\u{5b57} \u{1f600} \u{5e9}\u{5dc}\u{5d5}\u{5dd} e\u{301}"]);
    }

    /// AN-05: the escapes of a progress line that move the cursor, erase or
    /// switch a terminal mode are removed and set no color, so the row is
    /// the text alone; an OSC 8 link keeps its label. The window doc reads
    /// the same.
    #[test]
    fn cursor_and_mode_sequences_are_removed() {
        use super::window::{build_window, decode_window};
        let seqs = [
            "\x1b[A", "\x1b[3B", "\x1b[10C", "\x1b[2D", "\x1b[K", "\x1b[2K", "\x1b[J", "\x1b[2J", "\x1b[H",
            "\x1b[10;20H", "\x1b[?25l", "\x1b[?25h", "\x1b[?1049h", "\x1b[?2004h",
        ];
        for seq in seqs {
            let d = doc(&format!("a{seq}b"));
            assert_eq!(d.rows, vec![b"ab".to_vec()], "{seq:?}");
            assert!(!d.rows[0].contains(&0x1b), "{seq:?}");
            assert_eq!(d.spans, vec![vec![]], "{seq:?}");
            assert!(d.styles.is_empty(), "{seq:?}");
            // Through the window: the first and the last of three pieces.
            let piece = format!("a{seq}b");
            let text = format!("{piece}\nmiddle\n{piece}");
            let (d, w) = decode_window(&build_window(text.as_bytes(), 1, 1).unwrap()).unwrap();
            assert_eq!(d.rows, vec![b"ab".to_vec(), b"ab".to_vec()], "window {seq:?}");
            assert_eq!(d.spans, vec![vec![], vec![]], "window {seq:?}");
            assert!(d.styles.is_empty(), "window {seq:?}");
            assert_eq!((w.npieces, w.head_rows, w.tail_first), (3, 1, 3), "window {seq:?}");
        }
        for (open, close) in [("\x1b]8;;https://x.y\x07", "\x1b]8;;\x07"), ("\x1b]8;;https://x.y\x1b\\", "\x1b]8;;\x1b\\")] {
            let piece = format!("{open}link{close}");
            let d = doc(&piece);
            assert_eq!(d.rows, vec![b"link".to_vec()], "{piece:?}");
            assert_eq!(d.spans, vec![vec![]], "{piece:?}");
            let text = format!("{piece}\nmiddle\n{piece}");
            let (d, _) = decode_window(&build_window(text.as_bytes(), 1, 1).unwrap()).unwrap();
            assert_eq!(d.rows, vec![b"link".to_vec(), b"link".to_vec()], "window {piece:?}");
            assert_eq!(d.spans, vec![vec![], vec![]], "window {piece:?}");
        }
    }

    #[test]
    fn private_and_intermediate_forms_are_removed_and_do_not_style() {
        for seq in ["\x1b[?1m", "\x1b[>4;1m", "\x1b[<1m", "\x1b[=1m", "\x1b[1 m", "\x1b[1\"m", "\x1b[!p"] {
            let d = doc(&format!("{seq}x"));
            assert_eq!(d.rows, vec![b"x".to_vec()], "{seq:?}");
            assert_eq!(d.spans, vec![vec![]], "{seq:?}");
            assert!(d.styles.is_empty(), "{seq:?}");
        }
    }

    #[test]
    fn a_style_is_a_span_with_its_colors_and_attributes() {
        let d = doc("\x1b[7;38;2;1;2;3;48;5;200mx");
        let st = Style { fg: COLOR_RGB | 0x010203, bg: COLOR_INDEX | 200, ul: 0, attrs: A_REVERSE };
        assert_eq!(d.spans, vec![vec![(0, 1, st)]]);
        // A style set after the last visible byte makes no span, no entry.
        let d = doc("a\x1b[31m");
        assert_eq!(d.spans, vec![vec![]]);
        assert!(d.styles.is_empty());
    }

    #[test]
    fn colors_end_with_the_row_then_carry_to_the_next() {
        let d = doc("\x1b[1m\n\n\x1b[0mz");
        assert_eq!(d.rows, vec![b"".to_vec(), b"".to_vec(), b"z".to_vec()]);
        assert_eq!(d.spans, vec![vec![], vec![], vec![]]);
        let d = doc("\x1b[1m\nb\nc\x1b[0md");
        let bold = Style { attrs: A_BOLD, ..Style::default() };
        assert_eq!(d.spans, vec![vec![], vec![(0, 1, bold)], vec![(0, 1, bold)]]);
    }

    #[test]
    fn the_input_limit_is_u32() {
        assert!(doc::to_u32(u32::MAX as usize, "x").is_ok());
        assert!(doc::MAX_LEN == u32::MAX as u64);
        // A slice length is not allocated here: only the sizes are checked.
        assert!(DocWriter::new(u32::MAX as usize + 1, 1, 0).is_err());
    }

    #[test]
    fn decode_rejects_every_broken_rule() {
        let good = build(b"\x1b[31mab\x1b[0m cd\nx").unwrap();
        assert!(decode(&good).is_ok());
        let mut cases: Vec<(&str, Vec<u8>)> = Vec::new();
        cases.push(("short", good[..10].to_vec()));
        cases.push(("truncated", good[..good.len() - 1].to_vec()));
        let mut d = good.clone();
        d.push(0);
        cases.push(("trailing byte", d));
        let mut d = good.clone();
        d[0] = b'X';
        cases.push(("magic", d));
        for (name, off, v) in [
            ("nrows 0", 4, 0),
            ("nrows 3", 4, 3),
            ("nspans", 8, 9),
            ("nstyles", 12, 2),
            ("text_len", 16, 99),
            ("flags", 20, 2),
            ("blank wrongly set", 20, 1),
            ("row text_off", 24, 1),
            ("row text_len", 28, 99),
            ("row span_first", 32, 1),
            ("row span_count", 36, 3),
        ] {
            let mut d = good.clone();
            put_u32(&mut d, off, v);
            cases.push((name, d));
        }
        for (name, bad) in cases {
            assert!(decode(&bad).is_err(), "{name} was accepted");
        }
        // A span that is empty, backwards, outside the row, out of order,
        // overlapping, abutting a span of its style, or of an unknown style.
        let check = |name: &str, f: &dyn Fn(&mut Vec<u8>)| {
            let mut d = build(b"\x1b[31mab\x1b[32mcd\x1b[31mef").unwrap();
            f(&mut d);
            assert!(decode(&d).is_err(), "{name} was accepted");
        };
        let at = 24 + 16;
        check("empty span", &|d| put_u32(d, at + 4, 0));
        check("span past its row", &|d| put_u32(d, at + 4, 99));
        check("unknown style", &|d| put_u32(d, at + 8, 7));
        check("overlap", &|d| put_u32(d, at + 12, 1));
        check("abutting same style", &|d| put_u32(d, at + 12 + 8, 0));
        // A control byte in a row.
        let mut d = good.clone();
        let n = d.len();
        d[n - 1] = 0x0a;
        assert!(decode(&d).is_err(), "LF in a row");
        d[n - 1] = 0x1b;
        assert!(decode(&d).is_err(), "ESC in a row");
        d[n - 1] = 0x0d;
        assert!(decode(&d).is_err(), "CR in a row");
    }

    fn put_u32(d: &mut [u8], off: usize, v: u32) {
        d[off..off + 4].copy_from_slice(&v.to_le_bytes());
    }

    #[test]
    fn decode_rejects_a_default_or_repeated_style_and_odd_colors() {
        let good = build(b"\x1b[31mab\x1b[32mcd").unwrap();
        // 24 + 16 + 24 + styles: two styles.
        let styles_at = 24 + 16 + 24;
        let mut d = good.clone();
        for k in 0..4 {
            put_u32(&mut d, styles_at + 4 * k, 0);
        }
        assert!(decode(&d).is_err(), "a default style");
        let mut d = good.clone();
        let (a, b) = (d[styles_at..styles_at + 16].to_vec(), styles_at + 16);
        d[b..b + 16].copy_from_slice(&a);
        assert!(decode(&d).is_err(), "a repeated style");
        let mut d = good.clone();
        put_u32(&mut d, styles_at, 0x0100_0100);
        assert!(decode(&d).is_err(), "palette index 256");
        let mut d = good.clone();
        put_u32(&mut d, styles_at, 0x0300_0000);
        assert!(decode(&d).is_err(), "an unknown color kind");
        let mut d = good.clone();
        put_u32(&mut d, styles_at + 12, 6 << 8);
        assert!(decode(&d).is_err(), "underline style 6");
        let mut d = good.clone();
        put_u32(&mut d, styles_at + 12, 32);
        assert!(decode(&d).is_err(), "an unknown attribute bit");
    }

    /// `decode` checks that the styles are distinct; a doc with a hundred
    /// thousand of them must not take quadratic time to check (tests and
    /// Rust callers read big docs too).
    #[test]
    fn decode_checks_a_large_style_table_in_linear_time() {
        let mut input = Vec::new();
        for k in 0..150_000u32 {
            input.extend_from_slice(format!("\x1b[38;2;{};{};{}mx", k >> 16, (k >> 8) & 255, k & 255).as_bytes());
        }
        let bytes = build(&input).unwrap();
        assert_eq!(u32_at(&bytes, 12), 150_000);
        let t = std::time::Instant::now();
        let d = decode(&bytes).unwrap();
        let ms = t.elapsed().as_secs_f64() * 1e3;
        assert_eq!(d.styles.len(), 150_000);
        assert!(ms < 2000.0, "decode of 150,000 styles took {ms:.0} ms");
        // A repeat at the far end of the table is still found.
        let styles_at = 24 + 16 + 12 * 150_000;
        let mut broken = bytes.clone();
        let first = broken[styles_at..styles_at + 16].to_vec();
        let last = styles_at + 16 * 149_999;
        broken[last..last + 16].copy_from_slice(&first);
        assert!(decode(&broken).unwrap_err().contains("repeats"), "the last style repeats the first");
    }

    #[test]
    fn the_result_is_four_byte_aligned() {
        for input in ["", "a", "\x1b[31mred", "a\nb"] {
            let d = build(input.as_bytes()).unwrap();
            assert_eq!(d.as_ptr() as usize % 4, 0, "{input:?}");
        }
    }

    /// `visible` of the reference below, written for the doc writer alone (the
    /// reference keeps nothing of the row sink the real loop is generic over).
    fn visible_ref(w: &mut DocWriter, marks: &mut RowMarks, run: &[u8], style: Style) -> Result<(), String> {
        if run.is_empty() {
            return Ok(());
        }
        if marks.run() {
            w.restart_row();
        }
        w.push(run, style)
    }

    /// T1's `build`, as it was before `build_pieces` took its loop, with the
    /// row rule's erases, backspaces and removed controls added: the full build
    /// must stay byte-identical to it.
    fn build_reference(input: &[u8]) -> Result<Vec<u8>, String> {
        if input.len() as u64 > doc::MAX_LEN {
            return Err(format!("outtext: input too large ({} bytes, the limit is {})", input.len(), u32::MAX));
        }
        let rows = memchr::memchr_iter(b'\n', input).count() + 1;
        let escs = memchr::memchr_iter(0x1b, input).count();
        let mut w = DocWriter::new(input.len(), rows, escs)?;
        let mut style = Style::default();
        let mut marks = RowMarks::default();
        // Where the open piece ends (its line feed, or the end of the input),
        // found when the first escape of the piece needs it.
        let mut piece_end = usize::MAX;
        let mut i = 0;
        w.begin_row();
        loop {
            let Some(off) = input[i..].iter().position(|&b| scan::is_control(b)) else {
                visible_ref(&mut w, &mut marks, &input[i..], style)?;
                w.end_row()?;
                break;
            };
            let at = i + off;
            visible_ref(&mut w, &mut marks, &input[i..at], style)?;
            match input[at] {
                b'\n' => {
                    w.end_row()?;
                    w.begin_row();
                    marks = RowMarks::default();
                    piece_end = usize::MAX;
                    i = at + 1;
                }
                b'\r' => {
                    if marks.carriage_return() {
                        w.restart_row();
                    }
                    i = at + 1;
                }
                0x08 => {
                    if marks.backspace() {
                        w.pop_char();
                    }
                    i = at + 1;
                }
                0x1b => {
                    if piece_end == usize::MAX {
                        piece_end = memchr::memchr(b'\n', &input[at..]).map_or(input.len(), |o| at + o);
                    }
                    let (end, esc) = esc_at(&input[..piece_end], at);
                    match esc {
                        Esc::Sgr(params) => sgr::apply(&mut style, params),
                        Esc::Erase(kind) => {
                            if marks.erase(kind) {
                                w.restart_row();
                            }
                        }
                        Esc::Other => {}
                    }
                    i = end;
                }
                _ => i = at + 1,
            }
        }
        w.finish()
    }

    #[test]
    fn build_is_byte_identical_to_the_reference_on_200000_random_inputs() {
        let mut rng = Rng(0xb17e_1de7);
        for n in 0..200_000u32 {
            let input = random_input(&mut rng);
            assert_eq!(build(&input), build_reference(&input), "input {n} {input:?}");
        }
        for input in ["", "\n", "a", "\x1b[31mred\x1b[0m and \x1b[1;32mbold green\x1b[0m", "a\r\nb", "\x1b", "\x1b[31\n\x1b[3"] {
            assert_eq!(build(input.as_bytes()), build_reference(input.as_bytes()), "{input:?}");
        }
        // A long log with many pieces, escapes and carriage returns.
        let mut big = Vec::new();
        for i in 0..5000 {
            big.extend_from_slice(format!("\x1b[3{}mrow {i}\r\x1b[0m done\n", i % 8).as_bytes());
        }
        assert_eq!(build(&big), build_reference(&big));
    }

    #[test]
    fn invariants_hold_on_200000_random_inputs() {
        let mut rng = Rng(0x5eed);
        for n in 0..200_000u32 {
            let input = random_input(&mut rng);
            let bytes = build(&input).unwrap_or_else(|e| panic!("input {n} {input:?}: {e}"));
            assert_eq!(bytes.as_ptr() as usize % 4, 0);
            let d = decode(&bytes).unwrap_or_else(|e| panic!("input {n} {input:?}: {e}"));
            let lf = input.iter().filter(|&&b| b == b'\n').count();
            assert_eq!(d.rows.len(), lf + 1, "input {n} {input:?}");
            assert_eq!(u32_at(&bytes, 4) as usize, lf + 1);
            assert_eq!(d.rows, reference_rows(&input), "input {n} {input:?}");
            let text: usize = d.rows.iter().map(|r| r.len()).sum();
            assert_eq!(u32_at(&bytes, 16) as usize, text);
            let spans: usize = d.spans.iter().map(|s| s.len()).sum();
            assert_eq!(u32_at(&bytes, 8) as usize, spans);
            assert_eq!(u32_at(&bytes, 12) as usize, d.styles.len());
            for row in &d.rows {
                assert!(!row.iter().any(|&b| b == 0x0a || b == 0x0d || b == 0x1b), "input {n} {input:?}");
            }
            let blank = d.rows.iter().all(|r| r.iter().all(|&b| matches!(b, b' ' | b'\t' | 0x0b | 0x0c)));
            assert_eq!(d.blank, blank, "input {n} {input:?}");
        }
    }
}
