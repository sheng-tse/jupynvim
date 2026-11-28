//! The escape grammar: where the sequence that starts with an ESC byte ends.
//!
//! One piece of text (the bytes between two line feeds) is scanned with
//! [`esc_at`]. The grammar is the part of ECMA-48 a terminal consumes, so
//! that no sequence leaves bytes behind in an output row. No sequence spans
//! a line feed: the caller passes a piece, never the whole text. 8-bit C1
//! bytes are text (outputs are UTF-8). The row rule reads every other control
//! byte itself: [`is_control`] tells them apart and [`next_control`] finds the
//! next one.

/// Whether the row rule reads `b` itself instead of keeping it as text: the
/// C0 controls but the tab, and DEL. A line feed ends the piece, a carriage
/// return, an ESC and a backspace act on the row, and the others are removed.
#[inline(always)]
pub(crate) fn is_control(b: u8) -> bool {
    (b < 0x20 && b != b'\t') || b == 0x7f
}

/// Where the first byte of `hay` that [`is_control`] accepts is. A block is
/// tested as a whole first, which the compiler turns into vector compares, so a
/// long run of text costs about what `memchr` does.
#[inline]
pub(crate) fn next_control(hay: &[u8]) -> Option<usize> {
    const BLOCK: usize = 32;
    let mut at = 0;
    for block in hay.chunks_exact(BLOCK) {
        if block.iter().fold(false, |any, &b| any | is_control(b)) {
            break;
        }
        at += BLOCK;
    }
    hay[at..].iter().position(|&b| is_control(b)).map(|o| at + o)
}

/// Whether `hay` holds a control byte other than a line feed, a carriage return
/// and an ESC. Almost no output does, and one that does not can look for those
/// three with `memchr3`, which a run of a few dozen bytes between them costs less
/// than [`next_control`]; one test of the whole text pays for that many times.
pub(crate) fn has_other_control(hay: &[u8]) -> bool {
    hay.chunks(1024).any(|block| {
        block.iter().fold(false, |any, &b| {
            any | ((b < 0x20) & (b != b'\t') & (b != b'\n') & (b != b'\r') & (b != 0x1b)) | (b == 0x7f)
        })
    })
}

/// What [`esc_at`] found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Esc<'a> {
    /// A complete `CSI ... m` with only digits, `;` and `:` as parameters:
    /// the bytes between `ESC [` and `m`.
    Sgr(&'a [u8]),
    /// A complete `CSI n K` (erase in line) or `CSI n J` (erase in display)
    /// that erases part of the cursor's row. It is removed, and the row rule
    /// reads what it did to the row.
    Erase(Erase),
    /// Anything else: removed without effect.
    Other,
}

/// What of the cursor's row an erase sequence takes. `CSI n J` takes the same
/// of the row as `CSI n K`, and the rows after or before it too, which the row
/// rule leaves alone. The first parameter decides, as in xterm and tmux.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Erase {
    /// `n` is 0 or absent: from the cursor to the end of the row.
    ToEnd,
    /// `n` is 1: from the start of the row to the cursor.
    ToStart,
    /// `n` is 2: all of it.
    Row,
}

impl Erase {
    /// The erase of these parameters. `None`: this one takes nothing of the
    /// row (`3` is the scrollback), or it is no form a terminal agrees on
    /// (a private marker, a sub-parameter).
    fn of(params: &[u8]) -> Option<Erase> {
        let first = params.split(|&b| b == b';').next().unwrap_or(params);
        let n = first.iter().position(|&b| b != b'0').map_or(&first[..0], |z| &first[z..]);
        match n {
            b"" => Some(Erase::ToEnd),
            b"1" => Some(Erase::ToStart),
            b"2" => Some(Erase::Row),
            _ => None,
        }
    }
}

/// Where the escape sequence that starts at `p[i]` (an ESC byte) ends: the
/// index just past it, and whether it is an SGR or an erase.
///
/// - `ESC` at the end of the piece is removed.
/// - CSI: parameter bytes `0x30..=0x3f`, intermediate bytes `0x20..=0x2f`,
///   a final byte `0x40..=0x7e`. A sequence cut short by another byte ends
///   before that byte, which is read next.
/// - OSC, DCS, SOS, PM and APC strings (`ESC ] P X ^ _`): end at BEL or ST
///   (`ESC \`), are cut short by another ESC (that ESC is read next) or by a
///   CR (kept as an overwrite mark), and run to the end of the piece when
///   unterminated.
/// - nF sequences (`ESC ( B`, `ESC # 8`): intermediate bytes then a final
///   byte `0x30..=0x7e`.
/// - A two-byte escape (`ESC 7`, `ESC M`, `ESC c`, `ESC =`, `ESC \`).
/// - `ESC` then a control, DEL or a byte of 0x80 or more: the ESC alone.
pub(crate) fn esc_at(p: &[u8], i: usize) -> (usize, Esc<'_>) {
    let l = p.len();
    let j = i + 1;
    if j >= l {
        return (l, Esc::Other);
    }
    match p[j] {
        b'[' => {
            let ps = j + 1;
            let mut k = ps;
            while k < l && (0x30..=0x3f).contains(&p[k]) {
                k += 1;
            }
            let is = k;
            while k < l && (0x20..=0x2f).contains(&p[k]) {
                k += 1;
            }
            if k < l && (0x40..=0x7e).contains(&p[k]) {
                // An SGR has no intermediate byte and only digits, `;` and
                // `:` as parameters: this also leaves out the private
                // markers `<`, `=`, `>` and `?`.
                if p[k] == b'm' && is == k && p[ps..is].iter().all(|&b| b.is_ascii_digit() || b == b';' || b == b':') {
                    return (k + 1, Esc::Sgr(&p[ps..is]));
                }
                if matches!(p[k], b'K' | b'J') && is == k {
                    return (k + 1, Erase::of(&p[ps..is]).map_or(Esc::Other, Esc::Erase));
                }
                return (k + 1, Esc::Other);
            }
            (k, Esc::Other)
        }
        b']' | b'P' | b'X' | b'^' | b'_' => {
            let mut k = j + 1;
            while k < l {
                match p[k] {
                    0x07 => return (k + 1, Esc::Other),
                    0x1b => {
                        let st = k + 1 < l && p[k + 1] == b'\\';
                        return (if st { k + 2 } else { k }, Esc::Other);
                    }
                    0x0d => return (k, Esc::Other),
                    _ => k += 1,
                }
            }
            (l, Esc::Other)
        }
        0x20..=0x2f => {
            let mut k = j;
            while k < l && (0x20..=0x2f).contains(&p[k]) {
                k += 1;
            }
            if k < l && (0x30..=0x7e).contains(&p[k]) {
                return (k + 1, Esc::Other);
            }
            (k, Esc::Other)
        }
        0x30..=0x7e => (j + 1, Esc::Other),
        _ => (j, Esc::Other),
    }
}

/// The reference for the rows of the row rule: one byte at a time, no
/// memchr, the visible byte of each row with the style it was written in.
/// The rows of [`reference_rows`] are the bytes.
#[cfg(test)]
pub(crate) fn reference_cells(input: &[u8]) -> Vec<Vec<(u8, super::sgr::Style)>> {
    let mut style = super::sgr::Style::default();
    let mut rows = Vec::new();
    for piece in input.split(|&b| b == b'\n') {
        let mut row: Vec<(u8, super::sgr::Style)> = Vec::new();
        let mut pending_cr = false;
        let mut erased = false;
        let mut i = 0;
        while i < piece.len() {
            let b = piece[i];
            if b == 0x1b {
                let (end, esc) = esc_at(piece, i);
                match esc {
                    Esc::Sgr(params) => super::sgr::apply(&mut style, params),
                    Esc::Erase(e) if pending_cr && e != Erase::ToStart => row.clear(),
                    Esc::Erase(e) if !pending_cr && e != Erase::ToEnd => erased = true,
                    _ => {}
                }
                i = end;
                continue;
            }
            if b == 0x0d {
                if erased {
                    row.clear();
                    erased = false;
                }
                pending_cr = true;
                i += 1;
                continue;
            }
            if b == 0x08 {
                // The character before it: its continuation bytes and the
                // byte they follow. Right after a carriage return the cursor
                // is at the row start, with nothing before it.
                if !pending_cr {
                    while let Some((c, _)) = row.pop() {
                        if c & 0xc0 != 0x80 {
                            break;
                        }
                    }
                }
                i += 1;
                continue;
            }
            if is_control(b) {
                i += 1;
                continue;
            }
            if pending_cr {
                row.clear();
                pending_cr = false;
            }
            erased = false;
            row.push((b, style));
            i += 1;
        }
        rows.push(row);
    }
    rows
}

/// The rows of the row rule by the byte loop of the rule itself.
#[cfg(test)]
pub(crate) fn reference_rows(input: &[u8]) -> Vec<Vec<u8>> {
    reference_cells(input).into_iter().map(|r| r.into_iter().map(|c| c.0).collect()).collect()
}

/// The deterministic random inputs of the tests.
#[cfg(test)]
pub(crate) mod testgen {
    /// The deterministic generator of the random inputs: xorshift64.
    pub(crate) struct Rng(pub u64);

    impl Rng {
        pub fn next(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            self.0 = x;
            x
        }
    }

    /// A random input of 0 to 300 bytes from a weighted alphabet that is
    /// mostly escape machinery (ESC 15%; `[ ] P X ^ _ \` 3% each; `; : ? > m
    /// A K H ( B` and the digits 2% each; CR 4%; LF 4%; BEL 2%; NUL, DEL and a
    /// lone continuation byte 1% each; BS 3%; `é`, `漢` and `😀` as whole
    /// sequences 1% each; the rest ASCII letters and spaces).
    pub(crate) fn random_input(rng: &mut Rng) -> Vec<u8> {
        const TWO: &[u8] = b"[]PX^_\\";
        const TWO_PCT: &[u8] = b";:?>mAKH(B0123456789";
        let n = (rng.next() % 301) as usize;
        let mut v = Vec::with_capacity(n * 2);
        while v.len() < n {
            let r = rng.next() % 100;
            match r {
                0..=14 => v.push(0x1b),
                15..=35 => v.push(TWO[((r - 15) / 3) as usize]),
                36..=75 => v.push(TWO_PCT[((r - 36) / 2) as usize]),
                76..=79 => v.push(b'\r'),
                80..=83 => v.push(b'\n'),
                84..=85 => v.push(0x07),
                86 => v.push(0x00),
                87..=89 => v.push(0x08),
                90 => v.push(0x7f),
                91 => v.push(0xa9),
                92 => v.extend_from_slice("\u{e9}".as_bytes()),
                93 => v.extend_from_slice("\u{6f22}".as_bytes()),
                94 => v.extend_from_slice("\u{1f600}".as_bytes()),
                _ => {
                    const LETTERS: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ ";
                    v.push(LETTERS[(rng.next() % LETTERS.len() as u64) as usize]);
                }
            }
        }
        v
    }
}

#[cfg(test)]
mod tests {
    use super::testgen::{random_input, Rng};
    use super::*;
    use crate::outtext::{build, decode};

    /// `build` on `input` gives the rows and the style of every byte that
    /// the byte-at-a-time reference gives.
    fn check_build(input: &[u8]) {
        let doc = build(input).unwrap_or_else(|e| panic!("input {input:?}: {e}"));
        let got = decode(&doc).unwrap_or_else(|e| panic!("input {input:?}: {e}"));
        let want = reference_cells(input);
        assert_eq!(got.rows.len(), want.len(), "input {input:?}");
        for (r, wrow) in want.iter().enumerate() {
            let text: Vec<u8> = wrow.iter().map(|c| c.0).collect();
            assert_eq!(got.rows[r], text, "input {input:?} row {r}");
            // The styles of the bytes, from the spans.
            let mut cells = vec![crate::outtext::Style::default(); text.len()];
            for &(a, b, st) in &got.spans[r] {
                for c in &mut cells[a as usize..b as usize] {
                    *c = st;
                }
            }
            let want_styles: Vec<_> = wrow.iter().map(|c| c.1).collect();
            assert_eq!(cells, want_styles, "input {input:?} row {r}");
        }
        // And the rows of `reference_rows` are the bytes of those cells.
        assert_eq!(got.rows, reference_rows(input), "input {input:?}");
    }

    /// The end index and whether it is an SGR, for the escape at index 0.
    /// Every literal case of this file goes through here (or through
    /// `check_build` itself), so each is also built and compared with the
    /// byte loop.
    fn end(s: &[u8]) -> (usize, bool) {
        check_build(s);
        let (e, k) = esc_at(s, 0);
        (e, matches!(k, Esc::Sgr(_)))
    }

    fn sgr_params(s: &[u8]) -> Option<&[u8]> {
        check_build(s);
        match esc_at(s, 0).1 {
            Esc::Sgr(p) => Some(p),
            _ => None,
        }
    }

    #[test]
    fn has_other_control_tells_the_three_from_the_rest() {
        for len in [1usize, 31, 1024, 1025, 3000] {
            let text = vec![b'x'; len];
            assert!(!has_other_control(&text), "{len} bytes of text");
            for at in [0, len / 2, len - 1] {
                for b in 0..=255u8 {
                    let mut t = text.clone();
                    t[at] = b;
                    let want = is_control(b) && !matches!(b, b'\n' | b'\r' | 0x1b);
                    assert_eq!(has_other_control(&t), want, "{b:#04x} at {at} of {len}");
                }
            }
        }
        assert!(!has_other_control(b""));
    }

    #[test]
    fn next_control_finds_the_first_control_at_any_offset() {
        for len in [0usize, 1, 31, 32, 33, 64, 100] {
            let text = vec![b'x'; len];
            assert_eq!(next_control(&text), None, "{len} bytes of text");
            for at in 0..len {
                for b in [0x00, 0x07, 0x08, 0x0a, 0x0d, 0x1b, 0x1f, 0x7f] {
                    let mut t = text.clone();
                    t[at] = b;
                    assert_eq!(next_control(&t), Some(at), "{b:#04x} at {at} of {len}");
                }
                let mut t = text.clone();
                t[at] = b'\t';
                assert_eq!(next_control(&t), None, "a tab at {at} of {len}");
                t[at] = 0xc3;
                assert_eq!(next_control(&t), None, "a high byte at {at} of {len}");
            }
        }
        let mut t = vec![b'x'; 100];
        t[70] = 0x07;
        t[40] = 0x08;
        assert_eq!(next_control(&t), Some(40), "the first of two");
    }

    #[test]
    fn sgr_sequences() {
        assert_eq!(end(b"\x1b[31m"), (5, true));
        assert_eq!(sgr_params(b"\x1b[31m"), Some(&b"31"[..]));
        assert_eq!(end(b"\x1b[m"), (3, true));
        assert_eq!(sgr_params(b"\x1b[m"), Some(&b""[..]));
        assert_eq!(sgr_params(b"\x1b[1;38;5;196m"), Some(&b"1;38;5;196"[..]));
        assert_eq!(sgr_params(b"\x1b[4:3m"), Some(&b"4:3"[..]));
        assert_eq!(sgr_params(b"\x1b[38;2;1;2;3mtext"), Some(&b"38;2;1;2;3"[..]));
        // Inside a longer piece, with a start index.
        check_build(b"ab\x1b[31mcd");
        assert_eq!(esc_at(b"ab\x1b[31mcd", 2), (7, Esc::Sgr(b"31")));
    }

    #[test]
    fn csi_that_is_not_an_sgr() {
        assert_eq!(end(b"\x1b[2K"), (4, false));
        assert_eq!(end(b"\x1b[?25l"), (6, false));
        assert_eq!(end(b"\x1b[?25h rest"), (6, false));
        assert_eq!(end(b"\x1b[>4;1m"), (7, false), "private marker >");
        assert_eq!(end(b"\x1b[<1m"), (5, false), "private marker <");
        assert_eq!(end(b"\x1b[=1m"), (5, false), "private marker =");
        assert_eq!(end(b"\x1b[?1m"), (5, false), "private marker ?");
        assert_eq!(end(b"\x1b[1 q"), (5, false), "intermediate byte, final q");
        assert_eq!(end(b"\x1b[1 m"), (5, false), "an intermediate byte before m");
        assert_eq!(end(b"\x1b[2~"), (4, false));
        assert_eq!(end(b"\x1b[10;20H"), (8, false));
        assert_eq!(end(b"\x1b[1;2;3A"), (8, false));
        assert_eq!(end(b"\x1b[0J"), (4, false));
        assert_eq!(end(b"\x1b[1:2:3m"), (8, true), "colons are parameter bytes");
        assert_eq!(end(b"\x1b[1:2:3A"), (8, false));
    }

    #[test]
    fn erase_sequences() {
        fn kind(s: &[u8]) -> (usize, Esc<'_>) {
            check_build(s);
            esc_at(s, 0)
        }
        for (s, e) in [
            (&b"\x1b[K"[..], Erase::ToEnd),
            (b"\x1b[0K", Erase::ToEnd),
            (b"\x1b[000K", Erase::ToEnd),
            (b"\x1b[1K", Erase::ToStart),
            (b"\x1b[01K", Erase::ToStart),
            (b"\x1b[2K", Erase::Row),
            (b"\x1b[02K", Erase::Row),
            (b"\x1b[J", Erase::ToEnd),
            (b"\x1b[0J", Erase::ToEnd),
            (b"\x1b[1J", Erase::ToStart),
            (b"\x1b[2J", Erase::Row),
            (b"\x1b[0;2K", Erase::ToEnd),
            (b"\x1b[2;0K", Erase::Row),
            (b"\x1b[;2K", Erase::ToEnd),
            (b"\x1b[2;K", Erase::Row),
        ] {
            assert_eq!(kind(s), (s.len(), Esc::Erase(e)), "{s:?}");
        }
        for s in [
            &b"\x1b[3J"[..],
            b"\x1b[3K",
            b"\x1b[12K",
            b"\x1b[20K",
            b"\x1b[?2K",
            b"\x1b[?K",
            b"\x1b[>2K",
            b"\x1b[1:2K",
            b"\x1b[ K",
            b"\x1b[2 K",
            b"\x1b[2L",
        ] {
            assert_eq!(kind(s), (s.len(), Esc::Other), "{s:?}");
        }
        assert_eq!(kind(b"\x1bK"), (2, Esc::Other), "a two-byte escape");
        assert_eq!(kind(b"\x1b(K"), (3, Esc::Other), "an nF sequence");
        assert_eq!(kind(b"\x1b]2K\x07"), (5, Esc::Other), "a string");
        assert_eq!(kind(b"\x1b[2"), (3, Esc::Other), "cut by the end");
        assert_eq!(kind(b"\x1b[2\rK"), (3, Esc::Other), "cut by a carriage return");
    }

    #[test]
    fn malformed_csi_ends_before_the_byte_that_breaks_it() {
        assert_eq!(end(b"\x1b[31"), (4, false), "cut by the end");
        assert_eq!(end(b"\x1b["), (2, false));
        assert_eq!(end(b"\x1b[3\x07m"), (3, false), "BEL is read next");
        assert_eq!(end(b"\x1b[ 1m"), (3, false), "a parameter byte after an intermediate byte");
        assert_eq!(end(b"\x1b[3\x1b[31m"), (3, false), "another ESC is read next");
        assert_eq!(end(b"\x1b[3\rm"), (3, false), "CR is read next");
        assert_eq!(end(b"\x1b[3\xc3\xa9"), (3, false), "a byte of 0x80 or more");
        assert_eq!(end(b"\x1b[\x7f"), (2, false), "DEL is not a final byte");
        assert_eq!(end(b"\x1b[3\x01"), (3, false), "a control byte");
        assert_eq!(end(b"\x1b[ "), (3, false), "an intermediate byte, then the end");
    }

    #[test]
    fn os_command_and_the_other_control_strings() {
        // ESC ] 0 ; t i t l e BEL
        assert_eq!(end(b"\x1b]0;title\x07rest"), (10, false), "BEL ends it");
        assert_eq!(end(b"\x1b]8;;http://x\x1b\\tail"), (15, false), "ST ends it");
        assert_eq!(end(b"\x1b]0;ti\x1b[31m"), (6, false), "another ESC cuts it short and is read next");
        assert_eq!(end(b"\x1b]0;ti\rX"), (6, false), "CR cuts it short and is read next");
        assert_eq!(end(b"\x1b]0;title"), (9, false), "unterminated: to the end of the piece");
        assert_eq!(end(b"\x1b]0;t\x1b"), (5, false), "a closing ESC at the very end is read next");
        assert_eq!(end(b"\x1b]"), (2, false));
        assert_eq!(end(b"\x1b]\x07"), (3, false));
        // DCS, SOS, PM and APC.
        assert_eq!(end(b"\x1bPq#0;2;0;0;0\x1b\\"), (15, false));
        assert_eq!(end(b"\x1bXsos text\x07!"), (11, false));
        assert_eq!(end(b"\x1b^private\x1b\\!"), (11, false));
        assert_eq!(end(b"\x1b_Ga=T;AAAA\x1b\\!"), (13, false));
        assert_eq!(end(b"\x1bPunterminated dcs"), (b"\x1bPunterminated dcs".len(), false));
        // Control bytes inside a string are part of it.
        assert_eq!(end(b"\x1b]0;a\x01b\x7fc\x07"), (10, false));
        assert_eq!(end(b"\x1b]0;\xc3\xa9\x07x"), (7, false));
    }

    #[test]
    fn nf_and_two_byte_escapes() {
        assert_eq!(end(b"\x1b(B"), (3, false), "what tput sgr0 writes");
        assert_eq!(end(b"\x1b#8"), (3, false));
        assert_eq!(end(b"\x1b F"), (3, false));
        assert_eq!(end(b"\x1b(0"), (3, false));
        assert_eq!(end(b"\x1b(("), (3, false), "intermediates to the end");
        assert_eq!(end(b"\x1b("), (2, false));
        assert_eq!(end(b"\x1b(\x01x"), (2, false), "a control byte breaks an nF");
        assert_eq!(end(b"\x1b( \xc3\xa9"), (3, false));
        assert_eq!(end(b"\x1b7"), (2, false));
        assert_eq!(end(b"\x1b8"), (2, false));
        assert_eq!(end(b"\x1bM"), (2, false));
        assert_eq!(end(b"\x1bc"), (2, false));
        assert_eq!(end(b"\x1b="), (2, false));
        assert_eq!(end(b"\x1b>"), (2, false));
        assert_eq!(end(b"\x1b\\"), (2, false), "a stray ST");
        assert_eq!(end(b"\x1b~x"), (2, false));
        assert_eq!(end(b"\x1b0"), (2, false));
    }

    #[test]
    fn a_stray_escape_takes_nothing_with_it() {
        assert_eq!(end(b"\x1b"), (1, false), "ESC at the end");
        assert_eq!(end(b"\x1b\x01"), (1, false));
        assert_eq!(end(b"\x1b\x7f"), (1, false));
        assert_eq!(end(b"\x1b\xc3\xa9"), (1, false));
        assert_eq!(end(b"\x1b\x1b"), (1, false));
        assert_eq!(end(b"\x1b\r"), (1, false));
        assert_eq!(end(b"\x1b\x07"), (1, false));
        assert_eq!(end(b"\x1b\x1b[31m"), (1, false), "the first ESC alone");
        check_build(b"\x1b\x1b[31m");
        assert_eq!(esc_at(b"\x1b\x1b[31m", 1), (6, Esc::Sgr(b"31")));
        check_build(b"ab\x1b");
        assert_eq!(esc_at(b"ab\x1b", 2), (3, Esc::Other), "ESC at the end of a longer piece");
    }

    #[test]
    fn reference_rows_follow_the_row_rule() {
        let r = |s: &str| -> Vec<String> {
            check_build(s.as_bytes());
            reference_rows(s.as_bytes()).into_iter().map(|b| String::from_utf8(b).unwrap()).collect()
        };
        assert_eq!(r(""), vec![""]);
        assert_eq!(r("\n"), vec!["", ""]);
        assert_eq!(r("a\nb\n"), vec!["a", "b", ""]);
        assert_eq!(r("abc\r"), vec!["abc"]);
        assert_eq!(r("abc\rX"), vec!["X"]);
        assert_eq!(r("abc\r\r"), vec!["abc"]);
        assert_eq!(r("\rabc"), vec!["abc"]);
        assert_eq!(r("a\r\x1b[0m"), vec!["a"]);
        assert_eq!(r("a\r\n"), vec!["a", ""]);
        assert_eq!(r("0\r1\r2\r"), vec!["2"]);
        assert_eq!(r("\x1b[31mred\x1b[0m"), vec!["red"]);
        assert_eq!(r("a\x1b[2Kb"), vec!["ab"]);
        assert_eq!(r("a\x1b]8;;u\x07b"), vec!["ab"]);
        assert_eq!(r("a\x1b]8;;u\rb"), vec!["b"], "a CR cuts the string short and then overwrites");
        assert_eq!(r("\x1b[31\nm"), vec!["", "m"], "no sequence spans a line feed");
        assert_eq!(r("abc\r\x1b[K"), vec![""], "an erase at the row start");
        assert_eq!(r("abc\r\x1b[1K"), vec!["abc"], "an erase to the cursor at the row start");
        assert_eq!(r("abc\x1b[2K\r"), vec![""], "the whole row, then a carriage return");
        assert_eq!(r("abc\x1b[1K\r"), vec![""], "the cursor is at the end of what the row holds");
        assert_eq!(r("abc\x1b[K\r"), vec!["abc"], "nothing is after the cursor");
        assert_eq!(r("abc\x1b[2Kd\r"), vec!["abcd"], "a visible byte came after the erase");
    }

    /// Every string of up to five tokens of the row rule, built with memchr
    /// and read by the byte loop.
    #[test]
    fn the_byte_loop_equals_the_memchr_path_on_every_short_string_of_row_tokens() {
        const TOKENS: [&[u8]; 12] = [
            b"x", b" ", b"\r", b"\n", b"\x1b[K", b"\x1b[2K", b"\x1b[1K", b"\x1b[J", b"\x1b[2J", b"\x1b[3J", b"\x1b[0m", b"\x1b[?25l",
        ];
        fn walk(prefix: &mut Vec<u8>, left: u32, n: &mut u32) {
            check_build(prefix);
            *n += 1;
            if left == 0 {
                return;
            }
            for t in TOKENS {
                let at = prefix.len();
                prefix.extend_from_slice(t);
                walk(prefix, left - 1, n);
                prefix.truncate(at);
            }
        }
        let mut n = 0;
        walk(&mut Vec::new(), 5, &mut n);
        assert_eq!(n, (0..=5).map(|k| 12u32.pow(k)).sum::<u32>());
    }

    #[test]
    fn the_generator_makes_the_alphabet_it_promises() {
        let mut rng = Rng(0x5eed);
        let mut counts = [0usize; 256];
        let mut total = 0usize;
        for _ in 0..20_000 {
            for b in random_input(&mut rng) {
                counts[b as usize] += 1;
                total += 1;
            }
        }
        let pct = |b: u8| counts[b as usize] as f64 * 100.0 / total as f64;
        assert!((12.0..18.0).contains(&pct(0x1b)), "ESC {:.2}%", pct(0x1b));
        assert!((2.0..4.0).contains(&pct(b'[')), "[ {:.2}%", pct(b'['));
        assert!((3.0..5.0).contains(&pct(b'\r')), "CR {:.2}%", pct(b'\r'));
        assert!((3.0..5.0).contains(&pct(b'\n')), "LF {:.2}%", pct(b'\n'));
        assert!(pct(b'7') > 1.0 && pct(b'm') > 1.0 && pct(b';') > 1.0);
        assert!(counts[0xc3] > 0 && counts[0xe6] > 0 && counts[0xf0] > 0, "multi-byte characters");
    }

    #[test]
    fn the_byte_loop_equals_the_memchr_path_on_200000_random_inputs() {
        let mut rng = Rng(0x5eed);
        for _ in 0..200_000u32 {
            check_build(&random_input(&mut rng));
        }
    }
}
