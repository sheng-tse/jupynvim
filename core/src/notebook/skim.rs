//! The skim before the parse (D34). An open with stand-ins reads the file
//! once and finds, with `memmem`, every string value of an image key
//! (`image/png`, `jpeg`, `gif`, `webp`, `bmp`, `svg+xml`) whose body is
//! [`SKIM_MIN`] bytes or more and holds nothing but printable ASCII and
//! simple escapes. The text with each such body replaced by a short token is
//! what serde parses: the picture strings are neither parsed nor copied
//! before the answer, which is made from the file's own bytes.
//!
//! What the scan does not model it leaves in the text (a body below the
//! size, with a `\u` escape or a byte of 0x80 and up, a key written with an
//! escape): serde parses it as it always did. Never skimming a value is
//! always correct; skimming one that is not a string value of an image key
//! never happens, because the scan takes only a key that follows an even run
//! of backslashes (a quote that is a delimiter), then a colon, then the
//! opening quote of a string.

use memchr::{memchr, memchr2, memmem};
use std::io::Write as _;

use super::lazy::{RASTER_MIMES, SVG_MIME};

/// The least size, in bytes of the file, of a value body that is skimmed. Its
/// decoded text is at least 8192 bytes (an escape is two bytes for one), so a
/// skimmed member is never `inline` (4096), and images below it cost little to
/// parse.
pub(crate) const SKIM_MIN: usize = 16384;

/// The text a token starts with once parsed: a NUL (a JSON string of the file
/// cannot start with one that is not an escape), then `jnv-`.
pub(crate) const TOKEN_HEAD: &str = "\u{0}jnv-";

/// How `TOKEN_HEAD` is written in the reduced text (JSON's escape of the NUL).
const WRITTEN_HEAD: &str = "\\u0000jnv-";

/// A body the skim took out of the text: the bytes `start..end` of the file,
/// between the quotes of the string value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Big {
    /// The first byte after the opening quote.
    pub start: usize,
    /// The index of the closing quote.
    pub end: usize,
    /// Whether the body holds a backslash.
    pub escaped: bool,
}

/// The file with its big bodies taken out.
pub(crate) struct Skimmed {
    /// The file's text with each body replaced by `\u0000jnv-<nonce>-<k>`.
    pub reduced: Vec<u8>,
    /// The bodies, in file order (k is the index).
    pub bigs: Vec<Big>,
    /// 32 lowercase hex digits made after the file was read: a token no file
    /// can hold.
    pub nonce: String,
}

#[inline]
fn is_ws(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | b'\r')
}

/// Whether every byte is printable ASCII (0x20 to 0x7e), checked in blocks of
/// 64 that vectorize.
fn printable(b: &[u8]) -> bool {
    let mut blocks = b.chunks_exact(64);
    for block in &mut blocks {
        let mut bad = 0u8;
        for &x in block {
            bad |= (x.wrapping_sub(0x20) >= 0x5f) as u8;
        }
        if bad != 0 {
            return false;
        }
    }
    blocks.remainder().iter().all(|&x| (0x20..0x7f).contains(&x))
}

/// The number of backslashes right before `at`.
fn backslashes_before(raw: &[u8], at: usize) -> usize {
    raw[..at].iter().rev().take_while(|&&c| c == b'\\').count()
}

/// The length of the image key `rest` starts with, when the key's closing
/// quote follows it.
fn image_key_len(rest: &[u8]) -> Option<usize> {
    RASTER_MIMES
        .iter()
        .copied()
        .chain([SVG_MIME])
        .find(|m| rest.starts_with(m.as_bytes()) && rest.get(m.len()) == Some(&b'"'))
        .map(str::len)
}

fn skip_ws(raw: &[u8], mut at: usize) -> usize {
    while raw.get(at).is_some_and(|&c| is_ws(c)) {
        at += 1;
    }
    at
}

/// Digits in the decimal text of `k`.
fn digits(mut k: usize) -> usize {
    let mut n = 1;
    while k >= 10 {
        k /= 10;
        n += 1;
    }
    n
}

/// The `k` of a string that is the token of this skim's nonce for one of its
/// `count` bodies; None for anything else (content, a token of another
/// open, a number with a leading zero or a sign).
pub(crate) fn token_index(s: &str, nonce: &str, count: usize) -> Option<usize> {
    let rest = s.strip_prefix(TOKEN_HEAD)?.strip_prefix(nonce)?.strip_prefix('-')?;
    let canonical = !rest.is_empty() && rest.len() <= 10 && rest.bytes().all(|c| c.is_ascii_digit()) && (rest == "0" || !rest.starts_with('0'));
    let k: usize = rest.parse().ok().filter(|_| canonical)?;
    (k < count).then_some(k)
}

/// The bodies of image keys in `raw` and the text without them; None when no
/// body is big, or when the file is not one the scan models (an unterminated
/// body): the whole file is then parsed as it is.
pub(crate) fn skim(raw: &[u8]) -> Option<Skimmed> {
    let finder = memmem::Finder::new(b"\"image/");
    let mut bigs: Vec<Big> = Vec::new();
    let mut i = 0usize;
    while let Some(k) = finder.find(&raw[i..]) {
        let q = i + k;
        i = q + 1;
        // a quote after an odd run of backslashes is inside a string
        if backslashes_before(raw, q) % 2 == 1 {
            continue;
        }
        let Some(key_len) = image_key_len(&raw[q + 1..]) else { continue };
        // the key's closing quote, white space, one colon, white space, the opening quote
        let mut p = skip_ws(raw, q + 1 + key_len + 1);
        if raw.get(p) != Some(&b':') {
            continue;
        }
        p = skip_ws(raw, p + 1);
        if raw.get(p) != Some(&b'"') {
            continue;
        }
        let start = p + 1;
        // the body runs to the next quote no backslash escapes
        let mut j = start;
        let mut escaped = false;
        let mut simple = true;
        let end = loop {
            let at = memchr2(b'"', b'\\', raw.get(j..)?)?;
            let r = j + at;
            if raw[r] == b'"' {
                break r;
            }
            escaped = true;
            if !matches!(raw.get(r + 1), Some(b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't')) {
                simple = false;
            }
            j = r + 2;
        };
        i = end + 1;
        if simple && end - start >= SKIM_MIN && printable(&raw[start..end]) {
            bigs.push(Big { start, end, escaped });
        }
    }
    if bigs.is_empty() {
        return None;
    }
    let nonce = uuid::Uuid::new_v4().simple().to_string();
    let taken: usize = bigs.iter().map(|b| b.end - b.start).sum();
    let tokens: usize = bigs.iter().enumerate().map(|(k, _)| WRITTEN_HEAD.len() + nonce.len() + 1 + digits(k)).sum();
    let mut reduced = Vec::with_capacity(raw.len() - taken + tokens);
    let mut at = 0;
    for (k, b) in bigs.iter().enumerate() {
        reduced.extend_from_slice(&raw[at..b.start]);
        let _ = write!(reduced, "{WRITTEN_HEAD}{nonce}-{k}");
        at = b.end;
    }
    reduced.extend_from_slice(&raw[at..]);
    Some(Skimmed { reduced, bigs, nonce })
}

/// The character an escape of `c` (the byte after the backslash) stands for.
fn escape_char(c: u8) -> &'static str {
    match c {
        b'n' => "\n",
        b'r' => "\r",
        b't' => "\t",
        b'b' => "\u{8}",
        b'f' => "\u{c}",
        b'/' => "/",
        b'\\' => "\\",
        _ => "\"",
    }
}

/// The body's decoded text as borrowed runs between escapes, with the one
/// character of each escape between them: the text is never copied to be
/// read. `b` must be a body [`skim`] made of `raw`.
pub(crate) fn parts<'a>(raw: &'a [u8], b: &Big) -> Vec<&'a str> {
    let body = &raw[b.start..b.end];
    debug_assert!(printable(body));
    let run = |x: &'a [u8]| -> &'a str {
        debug_assert!(x.is_ascii());
        // SAFETY: `skim` checked every byte of a body to be printable ASCII
        // (0x20 to 0x7e) before it made the `Big`, and a run is a part of the body.
        unsafe { std::str::from_utf8_unchecked(x) }
    };
    if !b.escaped {
        return vec![run(body)];
    }
    let mut out = Vec::new();
    let mut at = 0;
    while let Some(k) = memchr(b'\\', &body[at..]) {
        let q = at + k;
        if q > at {
            out.push(run(&body[at..q]));
        }
        out.push(escape_char(body[q + 1]));
        at = q + 2;
    }
    if at < body.len() {
        out.push(run(&body[at..]));
    }
    out
}

/// The text of `parts` as one string, in one allocation of its length.
pub(crate) fn joined(parts: &[&str]) -> String {
    let mut s = String::with_capacity(parts.iter().map(|p| p.len()).sum());
    for p in parts {
        s.push_str(p);
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    /// The six keys the skim looks for.
    const KEYS: [&str; 6] = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp", "image/svg+xml"];

    /// A body of `n` bytes of base64 characters (no quote, no backslash), the first of them `tag`'s, so that
    /// two bodies of one file differ.
    fn body(n: usize, tag: &str) -> String {
        let mut s = String::from(tag);
        while s.len() < n {
            s.push_str("QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo0123456789+/");
        }
        s.truncate(n);
        s
    }

    /// A file with one output whose `data` holds `members` (text of `"mime": value` pairs).
    fn file(members: &str) -> String {
        format!("{{\"cells\": [{{\"outputs\": [{{\"output_type\": \"display_data\", \"data\": {{{members}}}}}]}}]}}")
    }

    /// What the scan takes out of `text`: each body as written, with whether it holds a backslash. The text
    /// each body stands in is checked: between a quote and a quote.
    fn found(text: &str) -> Vec<(String, bool)> {
        let Some(sk) = skim(text.as_bytes()) else {
            return Vec::new();
        };
        for b in &sk.bigs {
            assert_eq!(text.as_bytes()[b.start - 1], b'"', "a quote before the body");
            assert_eq!(text.as_bytes()[b.end], b'"', "a quote after the body");
            assert!(b.end - b.start >= SKIM_MIN, "a body of {} bytes", b.end - b.start);
        }
        sk.bigs.iter().map(|b| (text[b.start..b.end].to_string(), b.escaped)).collect()
    }

    /// `body` as the parse of a JSON string gives it.
    fn decoded(raw_body: &str) -> String {
        serde_json::from_str::<String>(&format!("\"{raw_body}\"")).unwrap()
    }

    #[test]
    fn the_scan_finds_the_values_of_image_keys_only() {
        let big = body(SKIM_MIN, "B");

        // each of the six keys
        for key in KEYS {
            let t = file(&format!("\"{key}\": \"{big}\", \"text/plain\": \"<F>\""));
            assert_eq!(found(&t), vec![(big.clone(), false)], "{key}");
        }

        // white space around the colon, none at all, and every kind of white space JSON has
        for sep in [": ", ":", " : ", "\n\t:\r\n ", "  :", ":\n"] {
            let t = file(&format!("\"image/png\"{sep}\"{big}\""));
            assert_eq!(found(&t), vec![(big.clone(), false)], "{sep:?}");
        }
        // not a key's value: no colon, two colons, another character between, the value not a string
        for between in [" ", ", ", " :: ", " ; ", ": 5, \"x\": "] {
            let t = file(&format!("\"image/png\"{between}\"{big}\""));
            assert!(found(&t).is_empty(), "{between:?}");
        }
        // a key written with an escape is parsed whole
        let t = file(&format!("\"image\\/png\": \"{big}\""));
        assert!(found(&t).is_empty(), "image\\/png");
        let t = file(&format!("\"imag\\u0065/png\": \"{big}\""));
        assert!(found(&t).is_empty(), "a \\u escape in the key");
        // a key that merely ends like one: its name holds an escaped quote before `image/png`
        let t = file(&format!("\"x\\\"image/png\": \"{big}\""));
        assert!(t.contains("x\\\"image/png"));
        assert!(found(&t).is_empty(), "a key named x\"image/png");
        // a name that only starts like a key
        for key in ["image/pngx", "image/", "image/svg", "Image/png", "image/tiff"] {
            let t = file(&format!("\"{key}\": \"{big}\""));
            assert!(found(&t).is_empty(), "{key}");
        }

        // the size: 16383 bytes are parsed, 16384 skimmed
        let t = file(&format!("\"image/png\": \"{}\"", body(SKIM_MIN - 1, "S")));
        assert!(found(&t).is_empty(), "16383");
        let t = file(&format!("\"image/png\": \"{}\"", body(SKIM_MIN, "S")));
        assert_eq!(found(&t).len(), 1, "16384");
        // an escape counts as its two bytes in the file
        let esc = format!("{}\\n\\n{}", body(8190, "E"), body(8190, "F"));
        assert_eq!(esc.len(), SKIM_MIN);
        let t = file(&format!("\"image/png\": \"{esc}\""));
        assert_eq!(found(&t), vec![(esc.clone(), true)], "escapes: 16384 bytes");
        let t = file(&format!("\"image/png\": \"{}\\n{}\"", body(8190, "E"), body(8191, "F")));
        assert!(found(&t).is_empty(), "escapes: 16383 bytes");

        // every simple escape stays a skimmed body; a \u escape, an invalid one, a byte of 0x7F, a control byte
        // or a byte of 0x80 and up does not
        let simple = format!("{}\\\"\\\\\\/\\b\\f\\n\\r\\t{}", body(8200, "P"), body(8200, "Q"));
        let t = file(&format!("\"image/png\": \"{simple}\""));
        assert_eq!(found(&t), vec![(simple.clone(), true)], "every simple escape");
        for (what, inner) in [
            ("a \\u escape", "\\u0041"),
            ("a \\u escape of a quote", "\\u0022"),
            ("an invalid escape", "\\x"),
            ("an escape of a letter", "\\q"),
            ("byte 0x7f", "\u{7f}"),
            ("a control byte", "\u{1}"),
            ("a raw tab", "\t"),
            ("a raw newline", "\n"),
            ("a non-ASCII character", "\u{e9}"),
            ("a CJK character", "\u{4e2d}"),
        ] {
            let b = format!("{}{inner}{}", body(9000, "X"), body(9000, "Y"));
            let t = file(&format!("\"image/png\": \"{b}\""));
            assert!(found(&t).is_empty(), "{what}");
            // the one that follows it is still found
            let t = file(&format!("\"image/png\": \"{b}\", \"image/jpeg\": \"{big}\""));
            assert_eq!(found(&t), vec![(big.clone(), false)], "{what}, then a body");
        }
        // a non-ASCII byte that is not UTF-8
        let mut raw = file(&format!("\"image/png\": \"{}\"", body(SKIM_MIN, "Z"))).into_bytes();
        let at = raw.iter().position(|&c| c == b'Z').unwrap() + 100;
        raw[at] = 0xff;
        assert!(skim(&raw).is_none(), "an invalid UTF-8 byte");

        // a big string under another key is not taken
        let html = body(2_000_000, "H");
        for key in ["text/html", "text/plain", "application/json", "application/vnd.plotly.v1+json", "image"] {
            let t = file(&format!("\"{key}\": \"{html}\""));
            assert!(found(&t).is_empty(), "{key}");
        }
        // an object, an array or a number under an image key (output metadata, nbformat's list): not a string value
        let t = file(&format!("\"image/png\": {{\"width\": 640, \"pad\": \"{big}\"}}"));
        assert!(found(&t).is_empty(), "an object under image/png");
        let t = file(&format!("\"image/png\": [\"{big}\"]"));
        assert!(found(&t).is_empty(), "a list under image/png");
        let t = file("\"image/png\": 5, \"image/jpeg\": null");
        assert!(found(&t).is_empty(), "numbers");
        // a key and a body inside a markdown source: the quotes are escaped
        let src = format!("```json\\n{{\\\"image/png\\\": \\\"{big}\\\"}}\\n```");
        let t = format!("{{\"cells\": [{{\"cell_type\": \"markdown\", \"source\": \"{src}\"}}]}}");
        assert!(found(&t).is_empty(), "inside a markdown source");
        // three backslashes before the quote: still escaped; two: the quote is a real one
        let t = format!("{{\"a\": \"x\\\\\\\"image/png\\\": \\\"{big}\\\"\"}}");
        assert!(found(&t).is_empty(), "an odd run of backslashes before the quote");
        let t = format!("{{\"a\": \"x\\\\\"image/png\": \"{big}\"}}");
        assert_eq!(found(&t), vec![(big.clone(), false)], "an even run is a real quote (the text is not JSON: the reduced text is refused)");

        // an unterminated body, a file cut in a body or at a backslash
        let t = format!("{{\"image/png\": \"{big}");
        assert!(found(&t).is_empty(), "unterminated");
        let t = format!("{{\"image/png\": \"{big}\\");
        assert!(found(&t).is_empty(), "cut at a backslash");
        let t = format!("{{\"image/png\": \"{big}\\\"");
        assert!(found(&t).is_empty(), "the last quote escaped");
        // a body the file ends right after
        let t = format!("\"image/png\": \"{big}\"");
        assert_eq!(found(&t), vec![(big.clone(), false)], "the file ends at the closing quote");

        // several: in file order, two of one data object (a duplicate key too), with small ones between
        let (b0, b1, b2) = (body(20_000, "0"), body(30_000, "1"), body(SKIM_MIN, "2"));
        let t = file(&format!(
            "\"image/png\": \"{b0}\", \"image/jpeg\": \"{}\", \"image/png\": \"{b1}\", \"text/plain\": \"x\"",
            body(100, "s")
        )) + &format!("\n{{\"image/svg+xml\": \"{b2}\"}}");
        assert_eq!(found(&t), vec![(b0.clone(), false), (b1.clone(), false), (b2.clone(), false)]);
    }

    #[test]
    fn the_reduced_text_holds_a_token_for_each_body_and_parses() {
        let (b0, b1) = (body(20_000, "0"), body(SKIM_MIN, "1"));
        let t = file(&format!("\"image/png\": \"{b0}\", \"text/plain\": \"<F>\", \"image/jpeg\": \"{b1}\""));
        let sk = skim(t.as_bytes()).expect("two bodies");
        assert_eq!(sk.bigs.len(), 2);
        assert_eq!(sk.nonce.len(), 32);
        assert!(sk.nonce.bytes().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()), "{}", sk.nonce);
        // the reduced text: the file with each body replaced, nothing else
        let tok = |k: usize| format!("\\u0000jnv-{}-{k}", sk.nonce);
        let want = t.replace(&b0, &tok(0)).replace(&b1, &tok(1));
        assert_eq!(String::from_utf8(sk.reduced.clone()).unwrap(), want);
        assert_eq!(sk.reduced.capacity(), sk.reduced.len(), "the capacity is exact");
        let v: Value = serde_json::from_slice(&sk.reduced).unwrap();
        let d = &v["cells"][0]["outputs"][0]["data"];
        assert_eq!(d["image/png"], Value::String(format!("\u{0}jnv-{}-0", sk.nonce)));
        assert_eq!(d["image/jpeg"], Value::String(format!("\u{0}jnv-{}-1", sk.nonce)));
        assert_eq!(d["text/plain"], "<F>");
        // each skim has a nonce of its own
        assert_ne!(skim(t.as_bytes()).unwrap().nonce, sk.nonce);
        // no body, no skim
        assert!(skim(file("\"image/png\": \"AAAA\"").as_bytes()).is_none());
        assert!(skim(b"").is_none());
    }

    #[test]
    fn a_body_reads_back_as_the_parse_gives_it() {
        let plain = body(SKIM_MIN, "P");
        let with_escapes = format!(
            "{}\\n{}\\r\\n{}\\t\\\"\\\\\\/{}\\b\\f{}",
            body(5000, "a"),
            body(5000, "b"),
            body(3000, "c"),
            body(2000, "d"),
            body(3000, "e")
        );
        let ends_in_escape = format!("{}\\n", body(SKIM_MIN, "n"));
        let starts_with_escape = format!("\\n\\n{}", body(SKIM_MIN, "m"));
        let only_escapes = "\\n".repeat(SKIM_MIN / 2);
        for (what, b) in [
            ("plain", plain),
            ("escapes inside", with_escapes),
            ("an escape last", ends_in_escape),
            ("escapes first", starts_with_escape),
            ("nothing but escapes", only_escapes),
        ] {
            let t = file(&format!("\"image/png\": \"{b}\""));
            let sk = skim(t.as_bytes()).unwrap_or_else(|| panic!("{what}: skimmed"));
            let big = &sk.bigs[0];
            assert_eq!(big.escaped, b.contains('\\'), "{what}");
            let p = parts(t.as_bytes(), big);
            assert_eq!(joined(&p), decoded(&b), "{what}");
            // the runs between escapes are borrowed from the file; an escape is one character
            assert!(p.iter().all(|s| !s.is_empty()), "{what}: no empty part");
            assert_eq!(p.len() > 1, big.escaped, "{what}");
            let n: usize = p.iter().map(|s| s.len()).sum();
            assert_eq!(joined(&p).len(), n, "{what}");
        }
        assert_eq!(joined(&[]), "");
        assert_eq!(joined(&["ab", "\n", "c"]), "ab\nc");
    }
}
