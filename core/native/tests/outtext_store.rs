//! The growing text store and its window (job kind 1538,
//! `JNV_KIND_OUTTEXT_STORE_WINDOW`, ABI 1.3): a window over a store equals
//! `build_window` over the same bytes, byte for byte, after any appends.
//!
//! The rule is tested three ways. A property test grows random texts over
//! every byte the row rule reads (carriage returns, line feeds, backspaces,
//! every escape kind, SGR with 38;5 and 38;2, multi-byte UTF-8, the other C0
//! controls) by random appends, cut anywhere, and compares the window of
//! the store at each length with `build_window` of the same bytes, with
//! random head and tail caps, with the default thresholds and with tiny ones
//! (a piece counts as long past 5 bytes, a checkpoint every 24), so that the
//! paths of a 4 KiB piece and a 64 KiB checkpoint run on 300-byte texts.
//! Named cases walk the members of the rule one by one. Work counters then
//! show what a build reads: after an append of n bytes, n plus the bytes it
//! shows plus 64 KiB, however long the text is.
//!
//! The comparison is on the whole doc, so the style table (which also holds
//! the styles of text a carriage return took back) and the header words are
//! equal too.

use std::ffi::c_char;
use std::ptr::null_mut;
use std::time::{Duration, Instant};

use jupynvim::outtext::store::{self, Text, Tuning, Work};
use jupynvim::outtext::window::{build_window, decode_window, region};
use jupynvim::runtime::abi::*;
use jupynvim::*;

// ---- helpers ----

/// xorshift64, as the library's own tests use.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

fn tiny() -> Tuning {
    Tuning { long_piece: 5, checkpoint: 24 }
}

/// Every piece with a byte counts as long and every piece start is a
/// checkpoint: the paths of the final restart and of the checkpoints run on
/// every row.
fn every_piece_long() -> Tuning {
    Tuning { long_piece: 0, checkpoint: 1 }
}

fn mid() -> Tuning {
    Tuning { long_piece: 40, checkpoint: 200 }
}

/// Every token of the generator is something the row rule or the escape
/// grammar reads, plus plain text; a text is a random run of them, so cuts
/// at random bytes land inside escapes, inside UTF-8 characters, between a
/// carriage return and a line feed and right after an ESC.
const TOKENS: &[&[u8]] = &[
    b"abc", b"hello world", b"x", b" ", b"  ", b"0123456789", b"loss=0.25",
    b"\n", b"\n", b"\n", b"\r", b"\r", b"\r\n", b"\x08", b"\x08\x08",
    // SGR
    b"\x1b[0m", b"\x1b[m", b"\x1b[1m", b"\x1b[31m", b"\x1b[39m", b"\x1b[22m", b"\x1b[1;4;32m",
    b"\x1b[38;5;208m", b"\x1b[38;5;300m", b"\x1b[38;2;10;200;30m", b"\x1b[48;5;17m", b"\x1b[4:3m",
    b"\x1b[58;5;9m", b"\x1b[7m", b"\x1b[27m", b"\x1b[0;31m", b"\x1b[999m", b"\x1b[;m", b"\x1b[31;1;m",
    // erases and cursor sequences
    b"\x1b[K", b"\x1b[0K", b"\x1b[1K", b"\x1b[2K", b"\x1b[J", b"\x1b[2J", b"\x1b[3J", b"\x1b[?25l",
    b"\x1b[?25h", b"\x1b[H", b"\x1b[10;20H", b"\x1b[A", b"\x1b[1;2;3q", b"\x1b[ q",
    // string escapes, terminated and not
    b"\x1b]0;title\x07", b"\x1b]8;;http://x\x1b\\", b"\x1b]0;unterminated", b"\x1bP1$r\x1b\\", b"\x1b^pm\x07",
    b"\x1b_apc\x1b\\", b"\x1bXsos\r",
    // nF and two-byte escapes
    b"\x1b(B", b"\x1b#8", b"\x1b7", b"\x1b8", b"\x1bM", b"\x1b=", b"\x1b\\", b"\x1b ",
    // cut short
    b"\x1b", b"\x1b[", b"\x1b[3", b"\x1b[38;5", b"\x1b]", b"\x1b]0;", b"\x1b[31", b"\x1b[2",
    // UTF-8
    "\u{e9}".as_bytes(), "\u{6f22}".as_bytes(), "\u{1f600}".as_bytes(), "e\u{301}".as_bytes(), b"\x80", b"\xe2\x82",
    b"\xa9",
    // the other C0 controls and DEL
    b"\x07", b"\x00", b"\x0b", b"\x0c", b"\x7f", b"\x0e", b"\x0f", b"\x01",
];

fn gen_text(rng: &mut Rng, max_tokens: u64) -> Vec<u8> {
    let n = rng.below(max_tokens + 1);
    let mut v = Vec::new();
    for _ in 0..n {
        if rng.below(40) == 0 {
            // A raw byte of any value.
            v.push(rng.next() as u8);
        } else {
            v.extend_from_slice(TOKENS[rng.below(TOKENS.len() as u64) as usize]);
        }
    }
    v
}

/// The text of the upstream generator of the other tests: mostly escape
/// machinery, one byte at a time.
fn gen_raw(rng: &mut Rng) -> Vec<u8> {
    const TWO: &[u8] = b"[]PX^_\\";
    const TWO_PCT: &[u8] = b";:?>mAKH(B0123456789";
    let n = rng.below(301) as usize;
    let mut v = Vec::with_capacity(n * 2);
    while v.len() < n {
        let r = rng.below(100);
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
                v.push(LETTERS[rng.below(LETTERS.len() as u64) as usize]);
            }
        }
    }
    v
}

fn show(b: &[u8]) -> String {
    let s: String = b.iter().map(|&c| match c {
        0x20..=0x7e => (c as char).to_string(),
        b'\n' => "\\n".to_string(),
        b'\r' => "\\r".to_string(),
        0x1b => "\\e".to_string(),
        _ => format!("\\x{c:02x}"),
    }).collect();
    if s.len() > 400 { format!("{}...({} bytes)", &s[..400], b.len()) } else { s }
}

/// The window of `store` over its first `len` bytes against `build_window`
/// of `text[..len]`.
fn check(store: &Text, text: &[u8], len: usize, head: u32, tail: u32, ctx: &str) {
    let want = build_window(&text[..len], head, tail).unwrap_or_else(|e| panic!("{ctx}: build_window: {e}"));
    let got = store.window(len, head, tail).unwrap_or_else(|e| panic!("{ctx}: store window: {e}"));
    if got != want {
        let g = decode_window(&got).map(|(d, w)| format!("{w:?} rows {:?} spans {:?} styles {:?}", d.rows.iter().map(|r| show(r)).collect::<Vec<_>>(), d.spans, d.styles));
        let w = decode_window(&want).map(|(d, w)| format!("{w:?} rows {:?} spans {:?} styles {:?}", d.rows.iter().map(|r| show(r)).collect::<Vec<_>>(), d.spans, d.styles));
        panic!(
            "{ctx}: the window of the store differs from build_window\n text[..{len}] = {}\n head {head} tail {tail}\n store: {g:?}\n want:  {w:?}",
            show(&text[..len])
        );
    }
}

const CAPS: &[(u32, u32)] = &[(0, 0), (0, 1), (1, 1), (2, 0), (1, 3), (3, 2), (2, 2), (0, 5), (5, 5), (11, 5)];

/// Grow a store by the chunks `text[cuts[i]..cuts[i+1]]` (the first chunk,
/// when `borrowed` is Some, is the borrowed text of that length and not an
/// append), and check every `(head, tail)` of `caps` after each step.
fn grow_and_check(tn: Tuning, text: &[u8], cuts: &[usize], borrowed: Option<usize>, caps: &[(u32, u32)], ctx: &str) {
    let mut backing: Vec<u8>;
    let store;
    let mut at;
    match borrowed {
        Some(b) => {
            backing = text[..b].to_vec();
            store = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), tn) }.unwrap();
            at = b;
        }
        None => {
            backing = Vec::new();
            store = Text::new(tn);
            at = 0;
        }
    }
    assert_eq!(store.len(), at);
    for &(h, t) in caps {
        check(&store, text, at, h, t, &format!("{ctx} (start, len {at})"));
    }
    let mut first_append = true;
    for &c in cuts {
        if c <= at {
            continue;
        }
        store.append(&text[at..c]).unwrap();
        if first_append {
            // The borrowed bytes are not read after the first append (the
            // header's rule): overwrite them.
            for b in backing.iter_mut() {
                *b = 0xaa;
            }
            first_append = false;
        }
        at = c;
        assert_eq!(store.len(), at);
        for &(h, t) in caps {
            check(&store, text, at, h, t, &format!("{ctx} (len {at})"));
        }
    }
    // Windows over a shorter length than the store's (a job that ran late).
    for back in [1usize, 2, 7, 50] {
        if at > back {
            check(&store, text, at - back, 1, 2, &format!("{ctx} (late job, len {})", at - back));
        }
    }
}

/// Every cut of a text in two chunks.
fn every_cut(tn: Tuning, text: &[u8], caps: &[(u32, u32)], ctx: &str) {
    for c in 0..=text.len() {
        grow_and_check(tn, text, &[c, text.len()], None, caps, &format!("{ctx} cut {c}"));
        grow_and_check(tn, text, &[text.len()], Some(c), caps, &format!("{ctx} borrowed {c}"));
    }
}

fn all_tunings() -> [Tuning; 4] {
    [Tuning::default(), tiny(), mid(), every_piece_long()]
}

// ---- the property test ----

#[test]
fn a_window_over_a_store_equals_build_window_on_200000_random_growths() {
    // JNV_STORE_CASES and JNV_STORE_SEED run it longer or with other texts
    // (a hunt, not the suite: the defaults are the suite's 200,000 cases).
    let cases: u32 = std::env::var("JNV_STORE_CASES").ok().and_then(|v| v.parse().ok()).unwrap_or(200_000);
    let seed: u64 = std::env::var("JNV_STORE_SEED").ok().and_then(|v| v.parse().ok()).unwrap_or(0x5107e);
    let mut rng = Rng(seed);
    let mut hr = Rng(seed ^ 0x7a11);
    for case in 0..cases {
        let text = if case % 5 == 4 { gen_raw(&mut rng) } else { gen_text(&mut rng, 45) };
        let tn = [Tuning::default(), tiny(), mid(), tiny(), every_piece_long()][(case % 5) as usize];
        // A borrowed part in one case of three, at a random length.
        let borrowed = if rng.below(3) == 0 { Some(rng.below(text.len() as u64 + 1) as usize) } else { None };
        let mut cuts: Vec<usize> = (0..rng.below(4)).map(|_| rng.below(text.len() as u64 + 1) as usize).collect();
        cuts.push(text.len());
        cuts.sort_unstable();
        let caps: Vec<(u32, u32)> = (0..2).map(|_| (hr.below(7) as u32, hr.below(7) as u32)).collect();
        grow_and_check(tn, &text, &cuts, borrowed, &caps, &format!("case {case} tuning {tn:?} borrowed {borrowed:?} cuts {cuts:?}"));
    }
}

/// Texts of a few hundred KiB with the default thresholds: progress lines
/// with many carriage-return frames (a piece past 4 KiB, with colors that a
/// later frame takes back), plain and colored log lines, quiet stretches, a
/// color left on at the end of a piece, and appends of any size from one
/// byte to 20 KiB, so that the checkpoints every 64 KiB, the final restart
/// of long pieces and the carry's blocks all take part.
#[test]
fn a_window_over_a_store_equals_build_window_on_large_random_growths() {
    let mut rng = Rng(0x1a46e5);
    for case in 0..40u32 {
        let mut text = Vec::new();
        let pieces = 50 + rng.below(150);
        for _ in 0..pieces {
            match rng.below(6) {
                0 => {
                    // A progress line of many frames, colored, with erases.
                    let frames = 30 + rng.below(400);
                    for f in 0..frames {
                        match f % 3 {
                            0 => text.extend_from_slice(format!("\r\x1b[K\x1b[3{}m{f:4}%\x1b[0m done", f % 8).as_bytes()),
                            1 => text.extend_from_slice(format!("\x1b[2K\r{f} of {frames}").as_bytes()),
                            _ => text.extend_from_slice(format!("\r\x1b[1;38;5;{}m|{}|", f % 256, "#".repeat((f % 20) as usize)).as_bytes()),
                        }
                    }
                    text.push(b'\n');
                }
                1 => {
                    for l in 0..(5 + rng.below(80)) {
                        text.extend_from_slice(format!("plain log line {l} with some words in it\n").as_bytes());
                    }
                }
                2 => {
                    for l in 0..(5 + rng.below(80)) {
                        text.extend_from_slice(format!("\x1b[1m\x1b[33mwarn\x1b[22m\x1b[39m: line {l}\n").as_bytes());
                    }
                }
                3 => {
                    text.extend_from_slice(&gen_text(&mut rng, 300));
                }
                4 => {
                    // One long piece, no carriage return, with a color set and not reset.
                    text.extend_from_slice(b"\x1b[35m");
                    for w in 0..(100 + rng.below(900)) {
                        text.extend_from_slice(format!("word{w} ").as_bytes());
                    }
                    text.push(b'\n');
                }
                _ => {
                    for _ in 0..rng.below(30) {
                        text.extend_from_slice(b"\n");
                    }
                }
            }
        }
        // Appends of random size, and no more than 60 of them.
        let mut cuts = Vec::new();
        let mut at = 0usize;
        let step = (text.len() / 60).max(1) as u64;
        while at < text.len() {
            at = (at + 1 + rng.below(step * 2) as usize).min(text.len());
            cuts.push(at);
        }
        let borrowed = if case % 3 == 0 { Some(rng.below(text.len() as u64) as usize) } else { None };
        let caps = [(0, 0), (2, 5), (3, 40), (0, 1), (5, 500)];
        grow_and_check(Tuning::default(), &text, &cuts, borrowed, &caps, &format!("large case {case} borrowed {borrowed:?}"));
    }
}

// ---- the family, member by member ----

/// Escape sequences of every kind, one part of a longer text, cut at every
/// byte (including right after the ESC, inside the parameters and just
/// before the final byte), with and without a borrowed first part.
#[test]
fn appends_split_inside_an_escape() {
    let escapes: &[&[u8]] = &[
        b"\x1b[31m", b"\x1b[1;38;5;208m", b"\x1b[38;2;10;200;30m", b"\x1b[4:3m", b"\x1b[0m", b"\x1b[K", b"\x1b[2K",
        b"\x1b[1K", b"\x1b[2J", b"\x1b[?25l", b"\x1b[10;20H", b"\x1b]0;a title\x07", b"\x1b]8;;http://x\x1b\\",
        b"\x1bP1$r\x1b\\", b"\x1b(B", b"\x1b#8", b"\x1b7", b"\x1b\\", b"\x1b[3", b"\x1b]unterminated", b"\x1b",
    ];
    for e in escapes {
        for tail in [&b"after\nrow2\nrow3"[..], &b""[..], &b"\r\x1b[Kz"[..]] {
            let mut text = b"before one\nrow\x1b[32mtwo ".to_vec();
            text.extend_from_slice(e);
            text.extend_from_slice(tail);
            for tn in all_tunings() {
                every_cut(tn, &text, &[(0, 0), (1, 1), (2, 1), (1, 3), (0, 1)], &format!("escape {} tuning {tn:?}", show(e)));
            }
        }
    }
}

/// An escape that ends the open piece, whatever follows: the same bytes with
/// the rest arriving later give the doc of the whole.
#[test]
fn an_escape_the_input_ended_inside_is_read_again_when_it_is_finished() {
    let cases: &[(&[u8], &[u8])] = &[
        (b"a\nb\x1b[3", b"1mred\nc"),
        (b"a\nb\x1b[38;5", b";9mred\nc"),
        (b"a\nb\x1b[", b"Kz"),
        (b"a\nb\r\x1b[", b"2Kz"),
        (b"a\nb\x1b]0;t", b"\x07vis"),
        (b"a\nb\x1b]0;t\x1b", b"\\vis"),
        (b"a\nb\x1b]0;t\x1b", b"[31mvis"),
        (b"a\nb\x1b", b"[31mred\n"),
        (b"a\nb\x1b(", b"Bvis"),
        (b"a\nb\x1b[1;4", b"m"),
    ];
    for (a, b) in cases {
        let mut text = a.to_vec();
        text.extend_from_slice(b);
        for tn in all_tunings() {
            grow_and_check(tn, &text, &[a.len(), text.len()], None, CAPS, &format!("ended inside {} tuning {tn:?}", show(a)));
            grow_and_check(tn, &text, &[text.len()], Some(a.len()), CAPS, &format!("borrowed ended inside {} tuning {tn:?}", show(a)));
        }
    }
}

#[test]
fn appends_split_inside_a_utf8_character() {
    let text = "naive caf\u{e9} \u{6f22}\u{5b57}\nrow \u{1f600} two\n\u{1f600}\u{1f600}\x08\x08\x08 z \u{301}\n\x1b[31m\u{6f22}\x08\x08\n\u{e9}".as_bytes();
    for tn in all_tunings() {
        every_cut(tn, text, CAPS, &format!("utf8 tuning {tn:?}"));
    }
    // One byte at a time.
    let cuts: Vec<usize> = (1..=text.len()).collect();
    grow_and_check(Tuning::default(), text, &cuts, None, CAPS, "utf8, one byte at a time");
    grow_and_check(tiny(), text, &cuts, Some(3), CAPS, "utf8, one byte at a time, borrowed");
}

#[test]
fn appends_split_between_cr_and_lf_and_right_after_esc() {
    let texts: &[&[u8]] = &[
        b"abc\r\ndef\r\n\r\nghi\r",
        b"abc\r\n\r\x1b[Kdef\r\n",
        b"abc\r\x1b[2K\r\nrow\r\nx",
        b"abc\x1b[2K\r\r\n\nx",
        b"\r\n\r\n\r\n",
        b"abc\x1b",
        b"abc\x1b\x1b[31mred\x1b\x1b",
        b"abc\x1b\nrow\x1b\r\n",
    ];
    for t in texts {
        for tn in all_tunings() {
            every_cut(tn, t, CAPS, &format!("cr lf esc {} tuning {tn:?}", show(t)));
            let cuts: Vec<usize> = (1..=t.len()).collect();
            grow_and_check(tn, t, &cuts, None, CAPS, &format!("cr lf esc {} one byte at a time", show(t)));
        }
    }
}

/// The open piece with carriage-return frames, a progress line, appended in
/// small and large chunks; the row is the last frame, with the styles of the
/// frames it replaced in the style table.
#[test]
fn the_open_piece_with_cr_frames_and_with_an_erase_after_cr() {
    for variant in 0..4 {
        let mut text = b"header line\nstart\n".to_vec();
        for f in 0..300 {
            let frame = match variant {
                0 => format!("\r{f:3}% |{}|", "#".repeat(f % 40)),
                1 => format!("\r\x1b[K\x1b[3{}m{f}%\x1b[0m", f % 8),
                2 => format!("\x1b[2K\r\x1b[1;38;5;{}mstep {f}\x1b[0m", f % 256),
                _ => format!("\r\x1b[2K\x1b[3{}mloss {f}\x1b[39m\x1b[K", f % 8),
            };
            text.extend_from_slice(frame.as_bytes());
        }
        for tn in all_tunings() {
            for chunk in [1usize, 7, 64, 1000] {
                let cuts: Vec<usize> = (1..).map(|i| i * chunk).take_while(|&c| c < text.len()).chain([text.len()]).collect();
                grow_and_check(tn, &text, &cuts, None, &[(0, 0), (1, 1), (2, 3), (0, 1), (5, 5)], &format!("progress variant {variant} chunk {chunk} tuning {tn:?}"));
            }
            // A line feed ends the piece; later rows follow.
            let mut t2 = text.clone();
            t2.extend_from_slice(b"\nafter\n\x1b[32mgreen\n");
            let cuts = [text.len() - 3, text.len() + 1, text.len() + 8, t2.len()];
            grow_and_check(tn, &t2, &cuts, None, CAPS, &format!("progress variant {variant} then rows, tuning {tn:?}"));
        }
        // The style table keeps the colors of frames a carriage return took back.
        if variant == 1 {
            let store = Text::new(Tuning::default());
            store.append(&text).unwrap();
            let doc = store.window(text.len(), 1, 2).unwrap();
            let (d, _) = decode_window(&doc).unwrap();
            assert!(d.styles.len() >= 8, "styles of replaced frames are in the table: {}", d.styles.len());
            assert_eq!(doc, build_window(&text, 1, 2).unwrap());
        }
    }
}

/// A completed piece longer than 4 KiB (a progress line with a thousand
/// frames, ended by a line feed) shown in the head, shown in the tail and
/// hidden, built from its final restart once the store has seen it.
#[test]
fn a_completed_piece_longer_than_4_kib() {
    let mut long = Vec::new();
    for f in 0..1500 {
        long.extend_from_slice(format!("\r\x1b[K\x1b[3{}m{f:4}%\x1b[0m |{}|", f % 8, "=".repeat(f % 30)).as_bytes());
    }
    assert!(long.len() > 4096 * 4);
    let mut flat = Vec::new();
    for _ in 0..3000 {
        flat.extend_from_slice(b"word ");
    }
    let layouts: Vec<Vec<u8>> = vec![
        [&b"top\n"[..], &long, b"\nafter one\nafter two\nafter three\n"].concat(),
        [&b"x\n"[..], &flat, b"\n", &long, b"\nz\n"].concat(),
        [&long[..], b"\nmid 1\nmid 2\nmid 3\nmid 4\nmid 5\nmid 6\n", &long, b"\nend\n"].concat(),
        [&b"a\n\n\n"[..], &long, b"\n", &flat, b"\n\n\n"].concat(),
        [&long[..], b"\n"].concat(),
        long.clone(),
    ];
    for (i, text) in layouts.iter().enumerate() {
        for tn in [Tuning::default(), mid()] {
            let cuts: Vec<usize> = (1..=8).map(|k| text.len() * k / 8).collect();
            grow_and_check(tn, text, &cuts, None, &[(0, 0), (1, 1), (1, 3), (2, 2), (3, 4), (0, 2), (50, 50)], &format!("long piece layout {i} tuning {tn:?}"));
            grow_and_check(tn, text, &cuts[3..], Some(cuts[2]), &[(1, 1), (1, 3), (2, 2)], &format!("long piece layout {i} borrowed tuning {tn:?}"));
        }
    }
}

/// Trailing blank pieces: empty, blanks, a carriage return only, an erase,
/// and a backspace that takes the last character; the last visible piece is
/// the one before them, and a visible byte after them moves it.
#[test]
fn trailing_blank_pieces() {
    let texts: &[&[u8]] = &[
        b"visible\n\n\n\n",
        b"visible\n   \n\t\n \n",
        b"visible\n\r\n\r\r\n\r",
        b"visible\nx\x08\n\nx\x08",
        b"visible\nabc\r\x1b[K\n\x1b[2K\r\n",
        b"visible\n\x1b[31m\n\x1b[0m\n",
        b"\n\n\n",
        b"   ",
        b"x\n\n\n\ny",
        b"x\n\n\n\n\x1b[31m",
        b"x\ny\x08\x08\n\n",
    ];
    for t in texts {
        for tn in all_tunings() {
            let cuts: Vec<usize> = (1..=t.len()).collect();
            grow_and_check(tn, t, &cuts, None, CAPS, &format!("blank {} tuning {tn:?}", show(t)));
            grow_and_check(tn, t, &[t.len()], Some(t.len() / 2), CAPS, &format!("blank borrowed {} tuning {tn:?}", show(t)));
        }
    }
    // Thousands of blank pieces, then a visible one.
    let mut t = b"head\nrow\n".to_vec();
    t.extend(std::iter::repeat(b'\n').take(5000));
    let cuts = [t.len() - 4000, t.len() - 1, t.len()];
    grow_and_check(Tuning::default(), &t, &cuts, None, CAPS, "5000 blank pieces");
    t.extend_from_slice(b"back\n\n");
    grow_and_check(Tuning::default(), &t, &[t.len() - 3, t.len()], Some(t.len() - 5000), CAPS, "5000 blank pieces then a visible one");
}

/// Every branch of `region()` after appends: no tail, the head reaching the
/// last visible row, the head and the tail touching, a hidden run between.
#[test]
fn every_branch_of_region() {
    let mut text = Vec::new();
    for i in 0..40 {
        text.extend_from_slice(format!("\x1b[3{}mrow {i}\n", i % 8).as_bytes());
    }
    text.extend_from_slice(b"\n\n");
    let caps: &[(u32, u32)] = &[
        (0, 0), (5, 0), (100, 0),   // no tail
        (100, 3), (41, 1), (40, 1), // k <= h
        (10, 30), (10, 29), (19, 20), (20, 20), // touching, one short of touching
        (3, 3), (0, 1), (1, 1), (0, 40), (0, 41), (39, 1), (1, 39), (2, 37), // a hidden run
        (u32::MAX, u32::MAX), (0, u32::MAX),
    ];
    for tn in all_tunings() {
        let cuts: Vec<usize> = (1..=20).map(|k| text.len() * k / 20).collect();
        grow_and_check(tn, &text, &cuts, None, caps, &format!("region tuning {tn:?}"));
        grow_and_check(tn, &text, &cuts[8..], Some(cuts[7]), caps, &format!("region borrowed tuning {tn:?}"));
    }
    // The branches themselves, from the function.
    assert_eq!(region(10, 3, 5, 5), (5, 0), "k <= head");
    assert_eq!(region(10, 10, 3, 0), (3, 0), "no tail");
    assert_eq!(region(10, 10, 3, 7), (10, 0), "touching: one region to k");
    assert_eq!(region(100, 100, 3, 5), (3, 96), "a hidden run");
}

/// A borrowed store, then appended: the boundary on a line feed, inside a
/// piece, inside an escape; empty; only borrowed (never appended).
#[test]
fn a_borrowed_store_then_appended() {
    let mut text = Vec::new();
    for i in 0..30 {
        text.extend_from_slice(format!("\x1b[1m\x1b[3{}mline {i}\x1b[22m\x1b[39m\n", i % 8).as_bytes());
    }
    text.extend_from_slice(b"partial \x1b[3");
    let tail = b"1mred\rover\x1b[K\nmore\nlast";
    let full = [&text[..], tail].concat();
    for b in [0, 1, 5, text.len() - 1, text.len() - 5, text.len(), full.len() - 4, full.len()] {
        for tn in all_tunings() {
            for cuts in [vec![full.len()], vec![text.len() + 1, text.len() + 8, full.len()], (b + 1..=full.len()).step_by(3).collect()] {
                let cuts: Vec<usize> = cuts.into_iter().filter(|&c| c > b).collect();
                grow_and_check(tn, &full, &cuts, Some(b), CAPS, &format!("borrowed {b} tuning {tn:?} cuts {cuts:?}"));
            }
        }
    }
    // A borrowed store never appended builds the same window every time.
    let backing = full.clone();
    let s = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), Tuning::default()) }.unwrap();
    for &(h, t) in CAPS {
        for _ in 0..3 {
            check(&s, &full, full.len(), h, t, "borrowed, never appended");
        }
    }
    // A borrowed piece cut at a shorter length than the borrowed text.
    for len in [0, 1, 20, 100, full.len() - 1] {
        check(&s, &full, len, 2, 2, "borrowed, a prefix");
    }
}

#[test]
fn an_empty_store() {
    for tn in all_tunings() {
        let s = Text::new(tn);
        assert_eq!(s.len(), 0);
        for &(h, t) in CAPS {
            check(&s, b"", 0, h, t, "empty store");
        }
        s.append(b"").unwrap();
        assert_eq!(s.len(), 0);
        check(&s, b"", 0, 1, 1, "empty store after an empty append");
        s.append(b"\n").unwrap();
        check(&s, b"\n", 1, 1, 1, "one line feed");
        check(&s, b"\n", 0, 1, 1, "a window of length 0 of a store with one byte");
        let backing: Vec<u8> = Vec::new();
        let b = unsafe { Text::borrowed(backing.as_ptr(), 0, tn) }.unwrap();
        check(&b, b"", 0, 2, 2, "empty borrowed");
        b.append(b"x").unwrap();
        check(&b, b"x", 1, 2, 2, "empty borrowed then appended");
    }
}

/// The carry, with and without full resets, across the checkpoints: a text
/// of several 64 KiB spans where a color is set field by field and never
/// reset as a whole (Julia's printstyled), one that resets every few rows,
/// and one that resets once in the middle; the tail starts move across
/// checkpoint boundaries as the store grows, and late jobs ask for shorter
/// lengths.
#[test]
fn the_carry_with_and_without_full_resets_across_checkpoints() {
    let mut no_reset = Vec::new();
    let mut with_reset = Vec::new();
    let mut one_reset = Vec::new();
    let mut i = 0usize;
    while no_reset.len() < 330_000 {
        let c = 31 + (i % 7);
        no_reset.extend_from_slice(format!("\x1b[1m\x1b[{c}mINFO\x1b[22m\x1b[39m message number {i} with some words\n").as_bytes());
        with_reset.extend_from_slice(format!("\x1b[1;{c}mINFO\x1b[0m message number {i} with some words\n").as_bytes());
        if i % 13 == 0 {
            with_reset.extend_from_slice(format!("\x1b[38;5;{}m\x1b[0m\n", i % 256).as_bytes());
        }
        if i == 4000 {
            one_reset.extend_from_slice(b"\x1b[0m");
        }
        one_reset.extend_from_slice(format!("\x1b[3{}m\x1b[4{}mrow {i} of the log\n", i % 8, (i / 3) % 8).as_bytes());
        i += 1;
    }
    // Tiny rows keep the `no_reset` text large; trim the others to size.
    for (name, text) in [("no reset", &no_reset), ("reset every row", &with_reset), ("one reset", &one_reset)] {
        // Appends cross 64 KiB boundaries at odd places.
        let cuts: Vec<usize> = [10_000usize, 65_535, 65_537, 70_000, 131_071, 140_000, 199_999, 262_145, 300_000]
            .into_iter().filter(|&c| c < text.len()).chain([text.len()]).collect();
        let caps = [(0, 0), (1, 5), (3, 100), (0, 1), (10, 1000), (2, 20_000)];
        grow_and_check(Tuning::default(), text, &cuts, None, &caps, &format!("carry {name}"));
        grow_and_check(Tuning::default(), text, &cuts[3..], Some(cuts[2]), &caps, &format!("carry {name}, borrowed"));
    }
}

/// A job that ran late: a window of a length below the length an earlier
/// job already built.
#[test]
fn a_late_job_gets_the_window_of_its_own_length() {
    let mut text = Vec::new();
    for i in 0..4000 {
        text.extend_from_slice(format!("\x1b[3{}mrow {i}\x1b[0m\r\x1b[K{i}\n", i % 8).as_bytes());
    }
    text.extend_from_slice(b"\rprogress 1\rprogress 2\rprogress 3");
    for tn in [Tuning::default(), tiny()] {
        let s = Text::new(tn);
        s.append(&text).unwrap();
        let mut rng = Rng(77);
        // Latest first, then earlier lengths in any order.
        check(&s, &text, text.len(), 2, 30, "latest");
        for _ in 0..200 {
            let len = rng.below(text.len() as u64 + 1) as usize;
            check(&s, &text, len, rng.below(4) as u32, rng.below(40) as u32, &format!("late len {len}"));
            if rng.below(5) == 0 {
                check(&s, &text, text.len(), 2, 30, "latest again");
            }
        }
    }
}

/// Styles of text a carriage return took back are in the style table, in
/// the order the full build gives them: byte equality of the doc, with the
/// table read out.
#[test]
fn the_style_table_holds_the_styles_of_replaced_text() {
    let text = b"\x1b[31mred\x1b[32mgreen\rX\x1b[34mblue\n\x1b[33myellow\rZ\x1b[4mu\n\x1b[31mred again\rr";
    for tn in all_tunings() {
        for cut in 0..=text.len() {
            grow_and_check(tn, text, &[cut, text.len()], None, CAPS, &format!("ghosts cut {cut} tuning {tn:?}"));
        }
        let s = Text::new(tn);
        s.append(text).unwrap();
        let (d, _) = decode_window(&s.window(text.len(), 3, 3).unwrap()).unwrap();
        // red, green, blue, yellow, underline-under-yellow
        assert!(d.styles.len() >= 5, "{:?}", d.styles);
    }
}

/// A head past the cache of the first line feeds (4096 rows), and a head that
/// grows from job to job: the line feeds found for a small head are reused
/// for a larger one.
#[test]
fn a_head_past_the_cache_and_a_head_that_grows() {
    let mut text = Vec::new();
    for i in 0..9000 {
        text.extend_from_slice(format!("\x1b[3{}mrow {i}\x1b[0m\n", i % 8).as_bytes());
    }
    text.extend_from_slice(b"last\rlast again");
    for tn in [Tuning::default(), tiny()] {
        let cuts = [1000, 40_000, 90_000, 130_000, text.len()];
        let caps = [(5, 5), (50, 5), (500, 5), (4096, 5), (4097, 3), (5000, 10), (9001, 0), (9002, 2), (u32::MAX, 1)];
        grow_and_check(tn, &text, &cuts, None, &caps, &format!("big heads tuning {tn:?}"));
        grow_and_check(tn, &text, &cuts[2..], Some(cuts[1]), &caps, &format!("big heads, borrowed, tuning {tn:?}"));
        // The head grows one job at a time over one store.
        let s = Text::new(tn);
        s.append(&text).unwrap();
        for h in [1u32, 2, 3, 10, 100, 1000, 4096, 4097, 8000, 9000, 9001, 3, 1] {
            check(&s, &text, text.len(), h, 4, &format!("growing head {h}"));
        }
    }
}

// ---- work counters ----

fn colored_line(i: usize, reset: bool) -> String {
    let c = 31 + (i % 7);
    if reset {
        format!("\x1b[1;{c}mINFO\x1b[0m message number {i:08} with some words in it\n")
    } else {
        format!("\x1b[1m\x1b[{c}mINFO\x1b[22m\x1b[39m message number {i:08} with some words in it\n")
    }
}

/// What a job may read after the store grew by `n` bytes: the new bytes,
/// the bytes it shows (a few times over for the passes that find the rows
/// and build them), and 64 KiB for the carry.
fn bound(n: usize, shown: usize) -> u64 {
    (n + 6 * shown + 64 * 1024) as u64
}

fn grow_log(reset: bool, total: usize, chunk: usize, head: u32, tail: u32, borrowed: bool) {
    grow_log_with(&|i| colored_line(i, reset), &format!("reset {reset}"), total, chunk, head, tail, borrowed);
}

/// A log that sets its colors field by field and resets as a whole only
/// every `every` lines: the carry reads back to the last reset, tens of KiB
/// when the resets are rare, and a tail start the index kept must save that
/// reading on the next job.
fn rare_reset_line(i: usize, every: usize) -> String {
    let mut l = colored_line(i, false);
    if i % every == 0 {
        l.insert_str(l.len() - 1, "\x1b[0m");
    }
    l
}

fn grow_log_with(line: &dyn Fn(usize) -> String, what: &str, total: usize, chunk: usize, head: u32, tail: u32, borrowed: bool) {
    let line_len = line(0).len();
    let shown = (head as usize + tail as usize + 2) * (line_len + 20);
    let mut all = Vec::new();
    let mut i = 0usize;
    while all.len() < total {
        all.extend_from_slice(line(i).as_bytes());
        i += 1;
    }
    let first = if borrowed { total / 2 } else { 0 };
    let backing = all[..first].to_vec();
    let store = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), Tuning::default()) }.unwrap();
    let mut at = first;
    let mut worst = 0u64;
    let mut jobs = 0;
    while at < all.len() {
        let next = (at + chunk).min(all.len());
        store.append(&all[at..next]).unwrap();
        let n = next - at;
        let _ = store.take_work();
        let doc = store.window(next, head, tail).unwrap();
        let w = store.take_work();
        if jobs > 0 {
            assert!(
                w.total() <= bound(n, shown),
                "{what} borrowed {borrowed}: a build after an append of {n} bytes at length {next} read {} bytes ({w:?}), the bound is {}",
                w.total(), bound(n, shown)
            );
            // The forward scan reads the new bytes and little more, and the
            // carry reads back to the last style it kept (the previous tail
            // start, a block start or a checkpoint): a few KiB and the
            // append, not the 64 KiB between checkpoints.
            assert!(w.forward <= (n + 64) as u64, "{w:?}");
            assert!(w.carried <= 2 * (n as u64 + 4096), "{what} borrowed {borrowed}: carried {} at length {next} after {n} bytes", w.carried);
            worst = worst.max(w.total());
        }
        if jobs % 97 == 0 || next == all.len() {
            assert_eq!(doc, build_window(&all[..next], head, tail).unwrap(), "length {next}");
        }
        at = next;
        jobs += 1;
    }
    assert!(worst > 0);
    assert!((worst as usize) < total / 2, "the worst build read {worst} bytes of a {total} byte text");
}

#[test]
fn a_build_after_an_append_reads_the_append_the_rows_it_shows_and_64_kib() {
    // Colored logs of 3 MB in 4 KiB appends: with full resets, and without
    // (a color set field by field and never reset as a whole).
    grow_log(true, 3_000_000, 4096, 5, 100, false);
    grow_log(false, 3_000_000, 4096, 5, 100, false);
    // Small appends of a line or two, and a head of nothing.
    grow_log(false, 600_000, 150, 0, 40, false);
    // Resets that are rare: the carry reads back tens of KiB to the last one.
    for every in [300usize, 1500] {
        grow_log_with(&|i| rare_reset_line(i, every), &format!("full reset every {every} lines"), 3_000_000, 4096, 5, 100, false);
    }
    grow_log_with(&|i| rare_reset_line(i, 500), "full reset every 500 lines", 3_000_000, 4096, 5, 100, true);
    // A borrowed first half.
    grow_log(false, 3_000_000, 4096, 3, 60, true);
    grow_log(true, 3_000_000, 70_000, 3, 60, true);
}

/// A progress line that never ends: one piece of 100-byte frames, 6 MB of it,
/// in appends of 4 KiB. The row is built from the last frame, never from the
/// start of the piece.
#[test]
fn an_open_progress_piece_is_built_from_its_last_frame() {
    let mut line = b"log before\n".to_vec();
    let mut f = 0usize;
    while line.len() < 6_000_000 {
        line.extend_from_slice(format!("\r\x1b[K\x1b[3{}m{f:7}\x1b[0m [{:<60}] {:5.1}%", f % 8, "#".repeat(f % 60), (f % 1000) as f64 / 10.0).as_bytes());
        f += 1;
    }
    let store = Text::new(Tuning::default());
    let mut at = 0;
    let mut jobs = 0;
    while at < line.len() {
        let next = (at + 4096).min(line.len());
        store.append(&line[at..next]).unwrap();
        let _ = store.take_work();
        let doc = store.window(next, 2, 5).unwrap();
        let w = store.take_work();
        if jobs > 2 {
            assert!(w.total() <= bound(next - at, 4 * 120), "length {next}: {w:?}");
            assert!(w.built <= 2000, "the row is built from its last frame: {w:?}");
        }
        if jobs % 150 == 0 || next == line.len() {
            assert_eq!(doc, build_window(&line[..next], 2, 5).unwrap(), "length {next}");
        }
        at = next;
        jobs += 1;
    }
}

/// A completed piece of 3 MB of frames sits among the rows shown: the first
/// build reads it once, the builds after an append read its last frame only.
#[test]
fn a_completed_long_piece_in_the_tail_is_read_once() {
    let mut text = Vec::new();
    for i in 0..30 {
        text.extend_from_slice(format!("line {i}\n").as_bytes());
    }
    let mut f = 0usize;
    while text.len() < 3_000_000 {
        text.extend_from_slice(format!("\r\x1b[K\x1b[3{}m{f:7}\x1b[0m [{:<60}]", f % 8, "#".repeat(f % 60)).as_bytes());
        f += 1;
    }
    text.extend_from_slice(b"\nafter 1\nafter 2\n");
    let store = Text::new(Tuning::default());
    store.append(&text).unwrap();
    let _ = store.take_work();
    let doc = store.window(text.len(), 2, 50).unwrap();
    let first = store.take_work();
    assert_eq!(doc, build_window(&text, 2, 50).unwrap());
    assert!(first.total() as usize >= 3_000_000, "the first build reads the piece: {first:?}");
    let mut at = text.len();
    for k in 0..30 {
        let more = format!("more {k}\n");
        store.append(more.as_bytes()).unwrap();
        text.extend_from_slice(more.as_bytes());
        at += more.len();
        let _ = store.take_work();
        let doc = store.window(at, 2, 50).unwrap();
        let w = store.take_work();
        assert!(w.total() <= bound(more.len(), 50 * 150), "append {k}: {w:?}");
        assert_eq!(doc, build_window(&text, 2, 50).unwrap(), "append {k}");
    }
    // Shown as the head instead.
    let store = Text::new(Tuning::default());
    store.append(&text[..text.len() - 40]).unwrap();
    let _ = store.window(text.len() - 40, 40, 2).unwrap();
    store.append(&text[text.len() - 40..]).unwrap();
    let _ = store.take_work();
    let doc = store.window(text.len(), 40, 2).unwrap();
    let w = store.take_work();
    assert_eq!(doc, build_window(&text, 40, 2).unwrap());
    assert!(w.total() <= bound(40, 50 * 150), "a long piece in the head: {w:?}");
}

/// The same for a borrowed text: a completed piece of 3 MB of frames in the
/// part nobody scanned forward is read once, when it is first shown, and its
/// last frame is all that later builds read, with the caps that show it in
/// the tail and in the head, and after the text was appended to.
#[test]
fn a_long_piece_in_a_borrowed_text_is_read_once() {
    let mut long = Vec::new();
    let mut f = 0usize;
    while long.len() < 3_000_000 {
        long.extend_from_slice(format!("\r\x1b[K\x1b[3{}m{f:7}\x1b[0m [{:<60}]", f % 8, "#".repeat(f % 60)).as_bytes());
        f += 1;
    }
    let mut text = Vec::new();
    for i in 0..20 {
        text.extend_from_slice(format!("line {i}\n").as_bytes());
    }
    let long_at = text.len();
    text.extend_from_slice(&long);
    text.extend_from_slice(b"\n");
    for i in 0..20 {
        text.extend_from_slice(format!("after {i}\n").as_bytes());
    }
    let backing = text.clone();
    let store = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), Tuning::default()) }.unwrap();
    let mut texts = text.clone();
    let mut seen_piece = false;
    // (head, tail): the piece is in the tail, in the head, in both, and hidden.
    for (h, t) in [(2, 30), (25, 3), (21, 25), (2, 5)] {
        let _ = store.take_work();
        let doc = store.window(text.len(), h, t).unwrap();
        let first = store.take_work();
        assert_eq!(doc, build_window(&text, h, t).unwrap(), "caps ({h},{t})");
        // The first caps that show the piece read it, once; the others find
        // its last frame kept.
        if !seen_piece {
            assert!(first.summaries as usize >= long.len() / 2, "caps ({h},{t}) read the piece: {first:?}");
            seen_piece = true;
        } else {
            assert!(first.total() <= bound(0, 60 * 120) + 64 * 1024, "caps ({h},{t}) after the piece was read: {first:?}");
        }
        let _ = store.take_work();
        let doc = store.window(text.len(), h, t).unwrap();
        let again = store.take_work();
        assert_eq!(doc, build_window(&text, h, t).unwrap());
        assert!(again.total() <= bound(0, 60 * 120) + 64 * 1024, "caps ({h},{t}) again: {again:?}");
    }
    // Appended to: the borrowed part stays as it was, and a build reads the append.
    for k in 0..5 {
        let row = format!("appended {k}\n");
        store.append(row.as_bytes()).unwrap();
        texts.extend_from_slice(row.as_bytes());
        let _ = store.take_work();
        let doc = store.window(texts.len(), 25, 30).unwrap();
        let w = store.take_work();
        assert_eq!(doc, build_window(&texts, 25, 30).unwrap(), "after {k} rows");
        assert!(w.total() <= bound(row.len(), 60 * 120) + 64 * 1024, "after {k} rows: {w:?} (the piece starts at {long_at})");
    }
}

/// The 52 MB log of the outtext spec's B2e form, at 8 MB: borrowed, no full
/// reset. The first build is the full cost; every build after it, with the
/// same caps, other caps, or one row appended, costs a tenth of that or less.
#[test]
fn a_borrowed_log_with_no_full_reset_is_read_once() {
    let mut text = Vec::new();
    let mut i = 0;
    while text.len() < 8_000_000 {
        text.extend_from_slice(colored_line(i, false).as_bytes());
        i += 1;
    }
    let backing = text.clone();
    let store = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), Tuning::default()) }.unwrap();
    let _ = store.take_work();
    let doc = store.window(text.len(), 5, 200).unwrap();
    let first = store.take_work();
    assert_eq!(doc, build_window(&text, 5, 200).unwrap());
    assert!(first.total() as usize >= text.len() / 2, "the first build reads the log: {first:?}");
    for (h, t) in [(5, 200), (5, 200), (3, 50), (0, 500), (20, 20)] {
        let _ = store.take_work();
        let doc = store.window(text.len(), h, t).unwrap();
        let w = store.take_work();
        assert!(w.total() * 10 <= first.total(), "caps ({h},{t}): {w:?} against the first build {first:?}");
        assert_eq!(doc, build_window(&text, h, t).unwrap());
    }
    for k in 0..5 {
        let row = colored_line(100_000 + k, false);
        store.append(row.as_bytes()).unwrap();
        text.extend_from_slice(row.as_bytes());
        let _ = store.take_work();
        let doc = store.window(text.len(), 5, 200).unwrap();
        let w = store.take_work();
        assert!(w.total() * 10 <= first.total(), "after {k} rows appended: {w:?} against the first build {first:?}");
        assert!(w.total() <= bound(row.len(), 205 * 100), "{w:?}");
        assert_eq!(doc, build_window(&text, 5, 200).unwrap());
    }
}

/// A job that ran late (its length below what an earlier job already read)
/// starts from the nearest checkpoint: it reads 64 KiB and the rows it shows,
/// not the text up to its length.
#[test]
fn a_late_job_reads_from_a_checkpoint() {
    let mut text = Vec::new();
    let mut i = 0;
    while text.len() < 2_000_000 {
        text.extend_from_slice(colored_line(i, false).as_bytes());
        i += 1;
    }
    let store = Text::new(Tuning::default());
    for chunk in text.chunks(50_000) {
        store.append(chunk).unwrap();
    }
    let _ = store.window(text.len(), 3, 40).unwrap();
    let shown = 45 * 100;
    for len in [text.len() - 1, text.len() - 5000, text.len() - 70_000, 1_500_000, 1_000_001, 700_000, 200_000, 70_000] {
        let _ = store.take_work();
        let doc = store.window(len, 3, 40).unwrap();
        let w = store.take_work();
        assert_eq!(doc, build_window(&text[..len], 3, 40).unwrap(), "length {len}");
        // From the checkpoint below `len`: up to 64 KiB (a bit more: the
        // checkpoint is at a piece start) and the rows shown.
        assert!(w.forward <= 64 * 1024 + 4096, "length {len}: {w:?}");
        assert!(w.total() <= bound(0, shown) + 64 * 1024 + 4096, "length {len}: {w:?}");
    }
}

/// Thousands of trailing blank pieces cost the bytes appended, not the
/// count of blank pieces before them.
#[test]
fn trailing_blank_pieces_cost_what_was_appended() {
    let mut text = b"head\nvisible row\n".to_vec();
    let store = Text::new(Tuning::default());
    store.append(&text).unwrap();
    let _ = store.window(text.len(), 3, 3).unwrap();
    for k in 0..40 {
        let more = vec![b'\n'; 5000];
        store.append(&more).unwrap();
        text.extend_from_slice(&more);
        let _ = store.take_work();
        let doc = store.window(text.len(), 3, 3).unwrap();
        let w = store.take_work();
        assert!(w.total() <= bound(5000, 400), "append {k}: {w:?}");
        if k % 10 == 0 {
            assert_eq!(doc, build_window(&text, 3, 3).unwrap());
        }
    }
}

// ---- the C boundary ----

fn open(workers: u32) -> *mut JnvCtx {
    let mut err: *mut JnvBuf = null_mut();
    let ctx = unsafe { jnv_open(workers, &mut err) };
    assert!(!ctx.is_null(), "jnv_open failed");
    ctx
}

fn store_request(text: *mut Text, len: usize, head: u32, tail: u32) -> [u8; 24] {
    let mut r = [0u8; 24];
    r[0..8].copy_from_slice(&(text as usize as u64).to_ne_bytes());
    r[8..16].copy_from_slice(&(len as u64).to_ne_bytes());
    r[16..20].copy_from_slice(&head.to_ne_bytes());
    r[20..24].copy_from_slice(&tail.to_ne_bytes());
    r
}

fn call_store(ctx: *mut JnvCtx, req: &[u8]) -> (i32, Vec<u8>) {
    let mut out: *mut JnvBuf = null_mut();
    let st = unsafe { jnv_call(ctx, KIND_OUTTEXT_STORE_WINDOW, req.as_ptr() as *const c_char, req.len(), &mut out) };
    assert!(!out.is_null(), "a call always sets *out here");
    let bytes = unsafe { std::slice::from_raw_parts((*out).ptr, (*out).len).to_vec() };
    unsafe { jnv_buf_free(out) };
    (st, bytes)
}

#[test]
fn the_text_exports_and_kind_1538() {
    assert_eq!(KIND_OUTTEXT_STORE_WINDOW, 1538);
    assert_eq!(jnv_kind_supported(1538), 1);
    assert_eq!(jnv_kind_supported(1539), 0);
    let ctx = open(2);
    let text = b"first\n\x1b[31mred\nthird\x1b[3";
    let t = unsafe { jnv_text_new(null_mut(), 0) };
    assert!(!t.is_null());
    assert_eq!(unsafe { jnv_text_len(t) }, 0);
    // An empty text, then appended in pieces.
    let (st, doc) = call_store(ctx, &store_request(t, 0, 1, 1));
    assert_eq!(st, OK);
    assert_eq!(doc, build_window(b"", 1, 1).unwrap());
    for (a, b) in [(0usize, 8usize), (8, 8), (8, 20), (20, text.len())] {
        assert_eq!(unsafe { jnv_text_append(t, text.as_ptr().add(a) as *const c_char, b - a) }, 0);
        assert_eq!(unsafe { jnv_text_len(t) }, b as u64);
        let (st, doc) = call_store(ctx, &store_request(t, b, 1, 1));
        assert_eq!(st, OK);
        assert_eq!(doc, build_window(&text[..b], 1, 1).unwrap(), "length {b}");
    }
    // A length below the store's, and the request's errors.
    let (st, doc) = call_store(ctx, &store_request(t, 9, 1, 1));
    assert_eq!(st, OK);
    assert_eq!(doc, build_window(&text[..9], 1, 1).unwrap());
    let (st, msg) = call_store(ctx, &store_request(t, text.len() + 1, 1, 1));
    assert_eq!(st, ERR);
    assert!(String::from_utf8_lossy(&msg).contains("past"), "{}", String::from_utf8_lossy(&msg));
    let (st, msg) = call_store(ctx, &store_request(null_mut(), 0, 1, 1));
    assert_eq!(st, ERR, "a NULL store: {}", String::from_utf8_lossy(&msg));
    let good = store_request(t, 3, 1, 1);
    for req in [&good[..23], &[good.as_slice(), &[0u8]].concat()[..], &[][..]] {
        let (st, msg) = call_store(ctx, req);
        assert_eq!(st, ERR, "a request of {} bytes: {}", req.len(), String::from_utf8_lossy(&msg));
    }
    // The exports' own answers for NULL.
    assert_eq!(unsafe { jnv_text_append(null_mut(), b"x".as_ptr() as *const c_char, 1) }, -1);
    assert_eq!(unsafe { jnv_text_append(t, std::ptr::null(), 1) }, -1);
    assert_eq!(unsafe { jnv_text_append(t, std::ptr::null(), 0) }, 0);
    assert_eq!(unsafe { jnv_text_len(std::ptr::null()) }, 0);
    unsafe { jnv_text_free(null_mut()) };
    assert!(unsafe { jnv_text_new(std::ptr::null(), 5) }.is_null(), "NULL bytes with a length");
    unsafe { jnv_text_free(t) };
    // A borrowed text.
    let backing = b"borrowed\nrows\n".to_vec();
    let b = unsafe { jnv_text_new(backing.as_ptr() as *const c_char, backing.len()) };
    assert_eq!(unsafe { jnv_text_len(b) }, backing.len() as u64);
    let (st, doc) = call_store(ctx, &store_request(b, backing.len(), 0, 2));
    assert_eq!(st, OK);
    assert_eq!(doc, build_window(&backing, 0, 2).unwrap());
    unsafe { jnv_text_free(b) };
    unsafe { jnv_close(ctx) };
}

/// Jobs on the worker threads while the store grows: each job reads its own
/// length, appends in between are allowed, and every result equals
/// `build_window` of its prefix. The store grows past its capacity many
/// times (copy-on-grow), and the jobs that were queued read the block they
/// cloned.
#[test]
fn jobs_on_workers_while_the_store_grows() {
    let ctx = open(4);
    let mut text = Vec::new();
    let mut f = 0usize;
    while text.len() < 600_000 {
        if f % 50 == 49 {
            text.extend_from_slice(format!("\x1b[3{}mrow {f}\x1b[0m\n", f % 8).as_bytes());
        } else {
            text.extend_from_slice(format!("\r\x1b[K{f} [{:<30}]", "=".repeat(f % 30)).as_bytes());
        }
        f += 1;
    }
    let t = unsafe { jnv_text_new(null_mut(), 0) };
    let mut rng = Rng(9);
    let mut at = 0usize;
    let mut jobs: Vec<(u64, usize, u32, u32)> = Vec::new();
    let mut results: std::collections::HashMap<u64, Vec<u8>> = Default::default();
    while at < text.len() {
        let next = (at + 1 + rng.below(9000) as usize).min(text.len());
        assert_eq!(unsafe { jnv_text_append(t, text.as_ptr().add(at) as *const c_char, next - at) }, 0);
        at = next;
        for _ in 0..1 + rng.below(3) {
            // Sometimes a length below the store's.
            let len = if rng.below(4) == 0 { rng.below(at as u64 + 1) as usize } else { at };
            let (h, tl) = (rng.below(4) as u32, rng.below(30) as u32);
            let req = store_request(t, len, h, tl);
            let mut job = 0u64;
            let st = unsafe { jnv_submit(ctx, KIND_OUTTEXT_STORE_WINDOW, PRIO_VISIBLE | FLAG_COPY, req.as_ptr() as *const c_char, req.len(), &mut job) };
            assert_eq!(st, OK);
            jobs.push((job, len, h, tl));
        }
        // Collect what is done.
        let empty = JnvDone { job: 0, kind: 0, status: -1, result: null_mut() };
        let mut out = [empty; 64];
        let k = unsafe { jnv_poll(ctx, out.as_mut_ptr(), out.len()) };
        for d in &out[..k] {
            assert_eq!(d.status, OK);
            let bytes = unsafe { std::slice::from_raw_parts((*d.result).ptr, (*d.result).len).to_vec() };
            unsafe { jnv_buf_free(d.result) };
            results.insert(d.job, bytes);
        }
    }
    let end = Instant::now() + Duration::from_secs(60);
    while results.len() < jobs.len() {
        let empty = JnvDone { job: 0, kind: 0, status: -1, result: null_mut() };
        let mut out = [empty; 64];
        let k = unsafe { jnv_poll(ctx, out.as_mut_ptr(), out.len()) };
        for d in &out[..k] {
            assert_eq!(d.status, OK);
            let bytes = unsafe { std::slice::from_raw_parts((*d.result).ptr, (*d.result).len).to_vec() };
            unsafe { jnv_buf_free(d.result) };
            results.insert(d.job, bytes);
        }
        assert!(Instant::now() < end, "only {} of {} jobs came back", results.len(), jobs.len());
        if k == 0 {
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    for (job, len, h, tl) in &jobs {
        let want = build_window(&text[..*len], *h, *tl).unwrap();
        assert!(results[job] == want, "job {job} at length {len} head {h} tail {tl} differs from build_window");
    }
    unsafe { jnv_text_free(t) };
    unsafe { jnv_close(ctx) };
}

#[test]
fn the_work_counters_add_up() {
    let w = Work { forward: 1, summaries: 2, borrowed: 3, carried: 4, built: 5, searched: 6 };
    assert_eq!(w.total(), 21);
    assert_eq!(Work::default().total(), 0);
    let _ = store::STORE_REQUEST_LEN;
}

/// The time a worker spends on a build while a 50 MB log grows by 4 KiB
/// appends (B4's worker-time budget: at most 2 ms), and on the first build of
/// the borrowed log. Printed always, asserted in a release build (the budget
/// is a release figure). `cargo test --release -p libjupynvim --test
/// outtext_store -- --ignored --nocapture timing`.
#[test]
#[ignore]
fn timing_of_growing_builds() {
    let mut log = Vec::new();
    let mut i = 0;
    while log.len() < 50_000_000 {
        log.extend_from_slice(colored_line(i, false).as_bytes());
        i += 1;
    }
    let first_len = log.len() / 2;
    let backing = log[..first_len].to_vec();
    let store = unsafe { Text::borrowed(backing.as_ptr(), backing.len(), Tuning::default()) }.unwrap();
    let t0 = Instant::now();
    let _ = store.window(first_len, 5, 500).unwrap();
    let first_ms = t0.elapsed().as_secs_f64() * 1e3;
    let mut times = Vec::new();
    let mut at = first_len;
    while at < log.len() && times.len() < 3000 {
        let next = (at + 4096).min(log.len());
        store.append(&log[at..next]).unwrap();
        let _ = store.take_work();
        let t = Instant::now();
        let _ = store.window(next, 5, 500).unwrap();
        let ms = t.elapsed().as_secs_f64() * 1e3;
        let w = store.take_work();
        // What a build reads does not vary: a slow one was descheduled.
        assert!(w.total() <= bound(4096, 505 * 100), "length {next}: {w:?}");
        times.push(ms);
        at = next;
    }
    times.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let med = times[times.len() / 2];
    let p95 = times[times.len() * 95 / 100];
    let max = *times.last().unwrap();
    let t1 = Instant::now();
    let want = build_window(&log[..at], 5, 500).unwrap();
    let full_ms = t1.elapsed().as_secs_f64() * 1e3;
    let doc = store.window(at, 5, 500).unwrap();
    assert_eq!(doc, want);
    // The whole log appended at once: the index reads it forward in one job.
    let whole = Text::new(Tuning::default());
    whole.append(&log).unwrap();
    let t2 = Instant::now();
    let _ = whole.window(log.len(), 5, 500).unwrap();
    let fwd_ms = t2.elapsed().as_secs_f64() * 1e3;
    println!("timing: forward scan and first build of {} MB appended at once {fwd_ms:.1} ms ({:.0} MB/s)", log.len() / 1_000_000, log.len() as f64 / 1e3 / fwd_ms);
    println!(
        "timing: first build of {} MB borrowed {first_ms:.2} ms; {} growing builds median {med:.3} ms p95 {p95:.3} ms max {max:.3} ms; build_window of {} MB {full_ms:.2} ms",
        first_len / 1_000_000, times.len(), at / 1_000_000
    );
    if !cfg!(debug_assertions) {
        assert!(p95 <= 2.0, "worker time per growing build at most 2 ms (p95 {p95:.3} ms)");
    }
}
