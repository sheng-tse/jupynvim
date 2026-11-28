//! The open's stand-ins: an image member of an output (`image/png`, `jpeg`,
//! `gif`, `webp`, `bmp`, `svg+xml` in the `data` of a `display_data` or
//! `execute_result`) reaches the editor first as
//! `{ jnv_ref = { cell_id, index, mime }, format, w, h, bytes, sum [, inline] }`
//! and its bytes only when `output_bytes` asks for them.
//!
//! A stand-in is made from a reference to the member's text, never from a
//! copy of it: the box is read from a prefix of the decoded bytes (raster)
//! or from the root's start tag (SVG) by `imghead`, the reader the library's
//! PROBE uses, so the box the open announces is the box PROBE gives. The
//! model and the save do not change: a stand-in exists only in the answer.

use base64::Engine as _;
use rmpv::Value as Mp;
use serde_json::{Map, Value};

use super::{Notebook, Pending};

/// The raster image types (their base64 text goes to the editor as bin).
pub const RASTER_MIMES: [&str; 5] = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp"];
pub const SVG_MIME: &str = "image/svg+xml";

/// A member whose text is at most this many bytes carries it in `inline`.
pub const INLINE_MAX: usize = 4096;
/// Characters of base64 decoded first for a header (384 bytes: a PNG's
/// header and its first chunks, a JPEG's first segments); doubled while the
/// header runs past them, up to the whole text.
const PREFIX_CHARS: usize = 512;
/// Bytes of the text at each end that its `sum` covers.
const SUM_EDGE: usize = 4096;

/// Base64 as notebooks have it: padding optional, stray trailing bits allowed
/// (the same rule as the image library's decoder).
pub const NOTEBOOK_B64: base64::engine::GeneralPurpose = base64::engine::GeneralPurpose::new(
    &base64::alphabet::STANDARD,
    base64::engine::GeneralPurposeConfig::new()
        .with_decode_padding_mode(base64::engine::DecodePaddingMode::Indifferent)
        .with_decode_allow_trailing_bits(true),
);

/// Base64 as the editor writes it back (`Image.b64_of`): the standard
/// alphabet, padded, no stray trailing bits. Text in this form, white space
/// aside, is the one text of its bytes, so bytes sent for it come back as
/// that same text.
const CANONICAL_B64: base64::engine::GeneralPurpose = base64::engine::general_purpose::STANDARD;

/// The base64 text made of `parts`, decoded by `engine`, ASCII white space dropped.
fn decode_b64_with(parts: &[&str], engine: &base64::engine::GeneralPurpose) -> Option<Vec<u8>> {
    match parts {
        [] => None,
        // clean, the common case: decoded in place, no copy
        [one] if !one.bytes().any(|c| c.is_ascii_whitespace()) => engine.decode(one.as_bytes()).ok(),
        _ => {
            let mut clean = Vec::with_capacity(parts.iter().map(|p| p.len()).sum());
            for p in parts {
                clean.extend(p.bytes().filter(|c| !c.is_ascii_whitespace()));
            }
            engine.decode(&clean).ok()
        }
    }
}

/// The base64 text made of `parts`, decoded, ASCII white space dropped.
pub fn decode_notebook_b64(parts: &[&str]) -> Option<Vec<u8>> {
    decode_b64_with(parts, &NOTEBOOK_B64)
}

/// Whether `b` starts with the signature of a raster image (PNG, JPEG, GIF87a
/// or GIF89a, RIFF....WEBP, a BMP file header): `imghead::sniff`, the image
/// library's rule, and the rule of the editor's `Image.b64_of`
/// (`raster_magic` in lua/jupynvim/notebook/image.lua), which turns exactly
/// such bytes into base64 and gives every other value back as it is.
pub fn is_raster(b: &[u8]) -> bool {
    imghead::sniff(b).is_some_and(|f| f != imghead::FMT_SVG)
}

/// The text of an image value: one string, or nbformat's list of strings.
pub fn text_parts(v: &Value) -> Option<Vec<&str>> {
    match v {
        Value::String(s) => Some(vec![s.as_str()]),
        Value::Array(a) => a.iter().map(Value::as_str).collect(),
        _ => None,
    }
}

fn joined(parts: &[&str]) -> String {
    let mut s = String::with_capacity(parts.iter().map(|p| p.len()).sum());
    for p in parts {
        s.push_str(p);
    }
    s
}

/// Whether `output` is one whose `data` can hold images.
fn shows_data(output: &Value) -> bool {
    matches!(output.get("output_type").and_then(Value::as_str), Some("display_data" | "execute_result"))
}

/// The xxh3-64 of the text's length (u64, little endian), its first 4096
/// and its last 4096 bytes, as 16 hex digits: what a stand-in's member is
/// known by later, read in place.
pub fn text_sum(parts: &[&str]) -> String {
    let len: usize = parts.iter().map(|p| p.len()).sum();
    let mut h = xxhash_rust::xxh3::Xxh3Default::new();
    h.update(&(len as u64).to_le_bytes());
    // the first bytes
    let mut want = SUM_EDGE.min(len);
    for p in parts {
        if want == 0 {
            break;
        }
        let take = want.min(p.len());
        h.update(&p.as_bytes()[..take]);
        want -= take;
    }
    // the last bytes, in order
    let mut skip = len - SUM_EDGE.min(len);
    for p in parts {
        if skip >= p.len() {
            skip -= p.len();
            continue;
        }
        h.update(&p.as_bytes()[skip..]);
        skip = 0;
    }
    format!("{:016x}", h.digest())
}

/// The decoded length of base64 text: its characters at the ends of each
/// part trimmed, the padding not counted. Exact for base64 as notebooks
/// write it (one line, or nbformat's list of lines); white space inside a
/// line counts as a character, so there it is an upper bound (counting it
/// would read every byte of the image).
fn b64_len(parts: &[&str]) -> usize {
    let n: usize = parts.iter().map(|p| p.trim_ascii().len()).sum();
    let mut pad = 0;
    for p in parts.iter().rev() {
        let t = p.trim_ascii();
        let eq = t.bytes().rev().take_while(|&c| c == b'=').count();
        pad += eq;
        if eq < t.len() || pad >= 2 {
            break;
        }
    }
    n.saturating_sub(pad.min(2)) * 3 / 4
}

/// The decoded length of base64 text that is one JSON string, whether it is
/// held as one part or as the runs of a skimmed body: the whole text's ASCII
/// white space at the start and at the end (across the parts) trimmed, the
/// padding not counted. The same number `b64_len` gives for that string held
/// as one part; white space inside counts as characters (an upper bound).
fn b64_len_text(parts: &[&str]) -> usize {
    let total: usize = parts.iter().map(|p| p.len()).sum();
    let bytes = || parts.iter().flat_map(|p| p.as_bytes().iter().copied());
    let lead = bytes().take_while(u8::is_ascii_whitespace).count();
    if lead == total {
        return 0;
    }
    let rev = || parts.iter().rev().flat_map(|p| p.as_bytes().iter().rev().copied());
    let trail = rev().take_while(u8::is_ascii_whitespace).count();
    let n = total - lead - trail;
    let pad = rev().skip(trail).take(n.min(2)).take_while(|&c| c == b'=').count();
    (n - pad) * 3 / 4
}

/// The first `want` characters of the text that are not ASCII white space,
/// and whether that is all of them.
fn clean_prefix(parts: &[&str], want: usize) -> (Vec<u8>, bool) {
    let mut out = Vec::with_capacity(want.min(parts.iter().map(|p| p.len()).sum()));
    for p in parts {
        for &c in p.as_bytes() {
            if c.is_ascii_whitespace() {
                continue;
            }
            if out.len() == want {
                // more is left
                return (out, false);
            }
            out.push(c);
        }
    }
    (out, true)
}

/// The first `want` characters of the text as they are, when they hold no
/// white space: what a header is read from without a copy, as notebooks
/// write base64 (one line, or lines longer than the prefix).
fn borrowed_prefix<'a>(parts: &[&'a str], want: usize) -> Option<(&'a [u8], bool)> {
    let first = parts.first()?.as_bytes();
    let whole = parts.len() == 1 && first.len() <= want;
    let head = &first[..first.len().min(want)];
    // the text goes on past the head, or ends with it
    if !whole && head.len() < want {
        return None;
    }
    (!head.iter().any(u8::is_ascii_whitespace)).then_some((head, whole))
}

/// The format and the size as displayed of base64 raster text, read from
/// as little of its start as the header needs.
fn raster_box(parts: &[&str]) -> Option<(u8, u32, u32)> {
    let mut want = PREFIX_CHARS;
    loop {
        let owned;
        let (clean, whole): (&[u8], bool) = match borrowed_prefix(parts, want) {
            Some(b) => b,
            None => {
                let (c, w) = clean_prefix(parts, want);
                owned = c;
                (&owned, w)
            }
        };
        let cut = if whole { clean.len() } else { clean.len() - clean.len() % 4 };
        let bytes = NOTEBOOK_B64.decode(&clean[..cut]).ok()?;
        let format = imghead::sniff(&bytes).filter(|&f| f != imghead::FMT_SVG)?;
        // a WebP with EXIF has its orientation after the picture
        if format == imghead::FMT_WEBP && !whole && imghead::webp_size_needs_whole(&bytes) {
            want = usize::MAX;
            continue;
        }
        match imghead::header(&bytes, format) {
            Ok(i) => return Some((format, i.w, i.h)),
            Err(imghead::HdrErr::Truncated) if !whole => want = want.saturating_mul(2),
            Err(_) => return None,
        }
    }
}

/// The size of SVG text from its root's start tag, read from as little of
/// its start as that tag needs.
fn svg_box(parts: &[&str]) -> Option<(u32, u32)> {
    if let [one] = parts {
        return imghead::svg_size(one.as_bytes());
    }
    let mut want = PREFIX_CHARS;
    let mut head: Vec<u8> = Vec::new();
    let mut next = 0;
    loop {
        while head.len() < want && next < parts.len() {
            head.extend_from_slice(parts[next].as_bytes());
            next += 1;
        }
        match imghead::svg_size_of_prefix(&head) {
            imghead::SvgSize::Box(w, h) => return Some((w, h)),
            imghead::SvgSize::Truncated if next < parts.len() => want = want.saturating_mul(2),
            _ => return None,
        }
    }
}

/// What a stand-in says of an image from its text: the box and the size, as
/// far as they come from the text (no `inline`, which the text's size decides).
#[derive(Debug, Clone, PartialEq)]
pub struct Head {
    pub format: u8,
    pub w: u32,
    pub h: u32,
    pub bytes: usize,
    pub sum: String,
}

/// The head of the image member `mime` whose text is `parts`, or None when its
/// box cannot be read from its start (it then goes as it is). `lines`: the
/// text is nbformat's list of lines (each trimmed to count the base64), not
/// one string.
pub fn head_of(mime: &str, parts: &[&str], lines: bool) -> Option<Head> {
    let len: usize = parts.iter().map(|p| p.len()).sum();
    if len == 0 {
        return None;
    }
    let (format, w, h, bytes) = if mime == SVG_MIME {
        let (w, h) = svg_box(parts)?;
        (imghead::FMT_SVG, w, h, len)
    } else if RASTER_MIMES.contains(&mime) {
        let (format, w, h) = raster_box(parts)?;
        (format, w, h, if lines { b64_len(parts) } else { b64_len_text(parts) })
    } else {
        return None;
    };
    Some(Head { format, w, h, bytes, sum: text_sum(parts) })
}

/// The members of a stand-in, in the order it has them, without `inline`.
fn stand_in_object(cell_id: &str, index: usize, mime: &str, head: &Head) -> Map<String, Value> {
    let mut m = Map::new();
    let mut r = Map::new();
    r.insert("cell_id".into(), Value::String(cell_id.to_string()));
    r.insert("index".into(), Value::from(index));
    r.insert("mime".into(), Value::String(mime.to_string()));
    m.insert("jnv_ref".into(), Value::Object(r));
    m.insert("format".into(), Value::from(head.format));
    m.insert("w".into(), Value::from(head.w));
    m.insert("h".into(), Value::from(head.h));
    m.insert("bytes".into(), Value::from(head.bytes));
    m.insert("sum".into(), Value::String(head.sum.clone()));
    m
}

/// The stand-in of a text too big to go inline, from its head alone: what
/// [`stand_in`] gives for it.
pub fn stand_in_of_head(cell_id: &str, index: usize, mime: &str, head: &Head) -> Value {
    Value::Object(stand_in_object(cell_id, index, mime, head))
}

/// The stand-in of the image member `mime` = `v` of the output at `index`
/// (1-based) of cell `cell_id`, or None when its box cannot be read from its
/// start (it then goes as it is).
pub fn stand_in(cell_id: &str, index: usize, mime: &str, v: &Value) -> Option<Value> {
    let parts = text_parts(v)?;
    let head = head_of(mime, &parts, matches!(v, Value::Array(_)))?;
    let mut m = stand_in_object(cell_id, index, mime, &head);
    if parts.iter().map(|p| p.len()).sum::<usize>() <= INLINE_MAX {
        if mime != SVG_MIME && decode_notebook_b64(&parts).is_none_or(|b| b.is_empty()) {
            // what would go as bin is not all base64: it goes as it is
            return None;
        }
        m.insert("inline".into(), Value::String(joined(&parts)));
    }
    Some(Value::Object(m))
}

/// Whether `v` is a stand-in (an object with `jnv_ref`).
pub fn is_stand_in(v: &Value) -> bool {
    v.get("jnv_ref").is_some_and(Value::is_object)
}

/// The output at `index` (1-based) of `cell_id` as the open sends it: its
/// image members as stand-ins, everything else copied.
fn lazy_output(cell_id: &str, index: usize, o: &Value, pending: Option<&Pending>) -> Value {
    let Some(obj) = o.as_object() else {
        return o.clone();
    };
    let Some(data) = obj.get("data").and_then(Value::as_object).filter(|_| shows_data(o)) else {
        return o.clone();
    };
    let mut out = Map::new();
    for (k, v) in obj {
        if k != "data" {
            out.insert(k.clone(), v.clone());
            continue;
        }
        let mut d = Map::new();
        for (mime, mv) in data {
            let s = if mime == SVG_MIME || RASTER_MIMES.contains(&mime.as_str()) {
                // a member the open's skim left as a token goes as its head says; the others from their text
                match pending.and_then(|p| p.head(mv)) {
                    Some(head) => Some(stand_in_of_head(cell_id, index, mime, head)),
                    None => stand_in(cell_id, index, mime, mv),
                }
            } else {
                None
            };
            d.insert(mime.clone(), s.unwrap_or_else(|| mv.clone()));
        }
        out.insert(k.clone(), Value::Object(d));
    }
    Value::Object(out)
}

/// A cell's outputs as the open sends them: every image member of a
/// `display_data` or `execute_result` as its stand-in, no copy of its text;
/// a member with no stand-in, and every other output, copied as it is.
#[cfg(test)]
pub fn lazy_outputs(cell_id: &str, outputs: &[Value]) -> Vec<Value> {
    lazy_outputs_with(cell_id, outputs, None)
}

/// [`lazy_outputs`] for a model some of whose image strings are the tokens of
/// `pending` (the open's skim): each goes as the stand-in its head makes.
pub fn lazy_outputs_with(cell_id: &str, outputs: &[Value], pending: Option<&Pending>) -> Vec<Value> {
    outputs.iter().enumerate().map(|(i, o)| lazy_output(cell_id, i + 1, o, pending)).collect()
}

/// The stand-ins in outputs made by [`lazy_outputs`].
pub fn count_stand_ins(outputs: &[Value]) -> usize {
    outputs
        .iter()
        .filter_map(|o| o.get("data").and_then(Value::as_object))
        .map(|d| d.values().filter(|v| is_stand_in(v)).count())
        .sum()
}

/// A raster member's bytes as the editor gets them: msgpack bin, when its
/// text is the canonical base64 (white space aside) of bytes that start with
/// a raster image signature. Those are the bytes `Image.b64_of` turns back
/// into base64, and it gives this same text. None for anything else (text
/// that is no base64, base64 without its padding or with stray bits, base64
/// of bytes that are no image): the member then goes as its text.
pub fn raster_bin(v: &Value) -> Option<Mp> {
    let bytes = decode_b64_with(&text_parts(v)?, &CANONICAL_B64)?;
    is_raster(&bytes).then_some(Mp::Binary(bytes))
}

/// What the editor gets for the value `v` of a raster member (`image/png`,
/// `jpeg`, `gif`, `webp`, `bmp`) of an output's `data`: bin by
/// [`raster_bin`], else the value as it is, so `Image.b64_of` of what the
/// editor holds is the file's text again. One exception keeps that true: a
/// string that itself starts with a raster signature (text such as
/// `GIF89a...`, no base64) goes as nbformat's list form, a list of that one
/// string. The editor holds image bytes as one string only, so it takes a
/// list for the file's text and never for bytes.
pub fn raster_to_mp(v: &Value) -> Mp {
    if let Some(bin) = raster_bin(v) {
        return bin;
    }
    match v {
        Value::String(s) if is_raster(s.as_bytes()) => Mp::Array(vec![Mp::String(s.as_str().into())]),
        other => crate::rpc::json_to_mp_verbatim(other),
    }
}

/// One reference of `output_bytes`: `[cell_id, index, mime]`, or the
/// stand-in's own `jnv_ref` (`{ cell_id, index, mime }`).
fn read_ref(r: &Value) -> Option<(&str, usize, &str)> {
    let (c, i, m) = match r {
        Value::Array(a) if a.len() == 3 => (&a[0], &a[1], &a[2]),
        Value::Object(o) => (o.get("cell_id")?, o.get("index")?, o.get("mime")?),
        _ => return None,
    };
    Some((c.as_str()?, usize::try_from(i.as_u64()?).ok()?, m.as_str()?))
}

/// The member now at the place `r` names: the image value in the `data` of
/// the output at that index of that cell, if that output can hold one.
fn member_at<'a>(nb: &'a Notebook, cell_id: &str, index: usize, mime: &str) -> Option<&'a Value> {
    let cell = nb.cells.iter().find(|c| c.id == cell_id)?;
    let o = cell.outputs.get(index.checked_sub(1)?)?;
    if !shows_data(o) {
        return None;
    }
    o.get("data")?.get(mime)
}

/// What `output_bytes` answers for each reference, in order: a raster
/// member exactly as the open without stand-ins sends it ([`raster_to_mp`]:
/// its bytes as bin, or its text), an SVG's text, nil for a member no longer
/// there (cleared, its cell deleted or run again, an index past the end, a
/// reference not understood).
pub fn output_items(nb: &Notebook, refs: &[Value]) -> Vec<Mp> {
    refs.iter()
        .map(|r| {
            let Some((cell_id, index, mime)) = read_ref(r) else {
                return Mp::Nil;
            };
            let Some(v) = member_at(nb, cell_id, index, mime) else {
                return Mp::Nil;
            };
            if mime == SVG_MIME {
                return text_parts(v).map_or(Mp::Nil, |p| Mp::String(joined(&p).into()));
            }
            if !RASTER_MIMES.contains(&mime) {
                return Mp::Nil;
            }
            // what the open without stand-ins sends for this member
            raster_to_mp(v)
        })
        .collect()
}

/// The member `mime` of the output at `index` (1-based) of `outputs`, when
/// that output is one that shows images (display_data, execute_result) and
/// the member's text has `sum`: the one body of the place rule a restore
/// takes a stand-in's member by (F36).
fn member_in_outputs<'a>(outputs: &'a [Value], index: usize, mime: &str, sum: &str) -> Option<&'a Value> {
    let o = outputs.get(index.checked_sub(1)?)?;
    if !shows_data(o) {
        return None;
    }
    let v = o.get("data")?.get(mime)?;
    (text_sum(&text_parts(v)?) == sum).then_some(v)
}

/// [`member_in_outputs`] over a file's `cells` array: the cell at
/// `cell_index` (0-based), its output at `index` (1-based).
pub fn member_in_cells<'a>(cells: &'a [Value], cell_index: usize, index: usize, mime: &str, sum: &str) -> Option<&'a Value> {
    member_in_outputs(cells.get(cell_index)?.get("outputs")?.as_array()?, index, mime, sum)
}

/// The first member `mime` of a file's `cells`, in file order, in an output
/// that shows images, whose text has `sum`: where a save since the open put
/// a member (a cell inserted above it, a notebook with no cell ids).
pub fn member_by_sum<'a>(cells: &'a [Value], mime: &str, sum: &str) -> Option<&'a Value> {
    cells
        .iter()
        .filter_map(|c| c.get("outputs").and_then(Value::as_array))
        .flatten()
        .filter(|o| shows_data(o))
        .filter_map(|o| o.get("data").and_then(|d| d.get(mime)))
        .find(|v| text_parts(v).is_some_and(|p| text_sum(&p) == sum))
}

impl Notebook {
    /// The member a stand-in stood for: the value of `mime` in the output at
    /// `index` (1-based, the stand-in's) of the cell at `cell_index`
    /// (0-based), when its text still has the stand-in's `sum`. The restore
    /// takes members from the file's JSON (`member_in_cells`); the tests ask
    /// a notebook by the same rule.
    #[cfg(test)]
    pub fn member_for_stand_in(&self, cell_index: usize, index: usize, mime: &str, sum: &str) -> Option<Value> {
        member_in_outputs(&self.cells.get(cell_index)?.outputs, index, mime, sum).cloned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::Session;
    use base64::engine::general_purpose::STANDARD;
    use serde_json::json;
    use sha2::{Digest, Sha256};
    use std::path::{Path, PathBuf};

    // ------------------------------------------------------------ helpers

    fn fixtures() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/fixtures")
    }

    fn image(name: &str) -> Vec<u8> {
        let p = fixtures().join("images").join(name);
        std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
    }

    fn b64(bytes: &[u8]) -> String {
        STANDARD.encode(bytes)
    }

    /// A PNG with a chunk `ty` (CRC left zero: no reader here checks it) put
    /// in after IHDR.
    fn png_with_chunk(png: &[u8], ty: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let at = 8 + 8 + 13 + 4;
        let mut out = png[..at].to_vec();
        out.extend_from_slice(&(body.len() as u32).to_be_bytes());
        out.extend_from_slice(ty);
        out.extend_from_slice(body);
        out.extend_from_slice(&[0, 0, 0, 0]);
        out.extend_from_slice(&png[at..]);
        out
    }

    /// The JPEG with its Exif APP1 grown by `extra` bytes after its TIFF data
    /// (a thumbnail's room), so the header ends past the first prefix.
    fn jpeg_with_big_app1(jpg: &[u8], extra: usize) -> Vec<u8> {
        let mut at = 2;
        loop {
            assert_eq!(jpg[at], 0xff, "a marker at {at}");
            let m = jpg[at + 1];
            let len = u16::from_be_bytes([jpg[at + 2], jpg[at + 3]]) as usize;
            if m == 0xe1 && jpg[at + 4..].starts_with(b"Exif\0\0") {
                let new_len = len + extra;
                assert!(new_len < 65536);
                let mut out = jpg[..at + 2].to_vec();
                out.extend_from_slice(&(new_len as u16).to_be_bytes());
                out.extend_from_slice(&jpg[at + 4..at + 2 + len]);
                out.extend(std::iter::repeat_n(0u8, extra));
                out.extend_from_slice(&jpg[at + 2 + len..]);
                return out;
            }
            at += 2 + len;
        }
    }

    /// A still GIF, 3 x 2, one frame.
    fn still_gif() -> Vec<u8> {
        let mut g = b"GIF89a".to_vec();
        g.extend_from_slice(&[3, 0, 2, 0, 0x80, 0, 0]); // screen 3x2, a 2-colour table
        g.extend_from_slice(&[0, 0, 0, 255, 255, 255]);
        g.extend_from_slice(&[0x2c, 0, 0, 0, 0, 3, 0, 2, 0, 0]); // the image, no local table
        g.extend_from_slice(&[2, 2, 0x84, 0x51, 0]); // LZW min 2, one sub-block, end
        g.push(0x3b);
        g
    }

    /// A lossy WebP 24 x 16 (Pillow, quality 60).
    const LOSSY_WEBP: &str = "UklGRmoAAABXRUJQVlA4IF4AAADQAwCdASoYABAAPrVInkmnJCKhMAgA4BaJYgC7LoAEgA2QAXwyDAAA/uNtJ/Id71WzPAGwyurkiTD5+koEP+EiOH1Bjp9Da0R/+Iek1oQ7l9+UXru07/SX8D+uQAAA";
    /// The same with EXIF orientation 6 (an extended WebP: its EXIF chunk
    /// follows the picture), shown 16 x 24.
    const EXIF_WEBP: &str = "UklGRp4AAABXRUJQVlA4WAoAAAAIAAAAFwAADwAAVlA4IF4AAADQAwCdASoYABAAPrVInkmnJCKhMAgA4BaJYgC7LoAEgA2QAXwyDAAA/uNtJ/Id71WzPAGwyurkiTD5+koEP+EiOH1Bjp9Da0R/+Iek1oQ7l9+UXru07/SX8D+uQAAARVhJRhoAAABNTQAqAAAACAABARIAAwAAAAEABgAAAAAAAA==";

    /// A WebP with an unknown chunk of `pad` bytes put in before its last
    /// chunk, the RIFF size kept right: an EXIF chunk then lies past the first
    /// prefix of its base64.
    fn webp_padded_before_last_chunk(w: &[u8], pad: usize) -> Vec<u8> {
        let mut at = 12;
        let mut last = at;
        while at + 8 <= w.len() {
            last = at;
            let len = u32::from_le_bytes(w[at + 4..at + 8].try_into().unwrap()) as usize;
            at += 8 + len + (len & 1);
        }
        let mut out = w[..last].to_vec();
        out.extend_from_slice(b"JNVX");
        out.extend_from_slice(&(pad as u32).to_le_bytes());
        out.extend(std::iter::repeat_n(0u8, pad + (pad & 1)));
        out.extend_from_slice(&w[last..]);
        let riff = (out.len() - 8) as u32;
        out[4..8].copy_from_slice(&riff.to_le_bytes());
        out
    }

    fn get<'a>(v: &'a Value, k: &str) -> &'a Value {
        v.get(k).unwrap_or_else(|| panic!("no {k} in {v}"))
    }

    /// (format, w, h) of a stand-in.
    fn boxed(s: &Value) -> (u64, u64, u64) {
        (get(s, "format").as_u64().unwrap(), get(s, "w").as_u64().unwrap(), get(s, "h").as_u64().unwrap())
    }

    fn png_stand_in(v: &Value) -> Option<Value> {
        stand_in("c1", 1, "image/png", v)
    }

    /// One display_data of `data`.
    fn display(data: Value) -> Value {
        json!({ "output_type": "display_data", "metadata": {}, "data": data })
    }

    /// A notebook of one code cell `c1` with `outputs`, as text.
    fn nb_text(outputs: Value) -> String {
        json!({ "cells": [ { "cell_type": "code", "id": "c1", "metadata": {}, "source": "x",
                              "execution_count": 1, "outputs": outputs } ],
                 "metadata": {}, "nbformat": 4, "nbformat_minor": 5 })
        .to_string()
    }

    /// A private file for one test (the suite points the temp dir at its own folder).
    fn tmp_file(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("jnv-lazy-{}-{tag}", std::process::id()))
    }

    fn open_text(tag: &str, text: &str) -> (std::sync::Arc<Session>, PathBuf) {
        let p = tmp_file(tag);
        std::fs::write(&p, text).unwrap();
        (Session::open("s".into(), p.clone()).unwrap(), p)
    }

    /// What image_measure.py's `nb-open N KIND` writes: N code cells, each a
    /// 640 x 480 plot of its own (here plot.png with a tEXt chunk naming the
    /// cell) or 14 rows of text.
    fn nb_open(n: usize, plots: bool) -> String {
        let plot = image("plot.png");
        let cells: Vec<Value> = (1..=n)
            .map(|i| {
                let outputs = if plots {
                    let png = png_with_chunk(&plot, b"tEXt", format!("Comment\0plot {i} a").as_bytes());
                    json!([{ "output_type": "display_data", "metadata": {},
                             "data": { "image/png": b64(&png), "text/plain": format!("<Figure {i}>") } }])
                } else {
                    let rows: Vec<String> = (0..14).map(|r| format!("row {r} of output {i} a")).collect();
                    json!([{ "output_type": "stream", "name": "stdout", "text": rows.join("\n") + "\n" }])
                };
                json!({ "cell_type": "code", "id": format!("c{i}"), "metadata": {},
                        "source": format!("# cell {i}\nshow({i})"), "execution_count": i, "outputs": outputs })
            })
            .collect();
        json!({ "cells": cells, "nbformat": 4, "nbformat_minor": 5,
                "metadata": { "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "python" } } })
        .to_string()
    }

    fn sha(bytes: &[u8]) -> String {
        hex::encode(Sha256::digest(bytes))
    }

    // ------------------------------------------------------- the formats

    #[test]
    fn png_with_a_phys_chunk_gets_its_box() {
        let png = png_with_chunk(&image("plot.png"), b"pHYs", &[0, 0, 0x0b, 0x13, 0, 0, 0x0b, 0x13, 1]);
        let s = png_stand_in(&json!(b64(&png))).unwrap();
        assert_eq!(boxed(&s), (1, 640, 480));
        assert_eq!(get(&s, "bytes").as_u64().unwrap() as usize, png.len());
        assert_eq!(get(&s, "jnv_ref"), &json!({ "cell_id": "c1", "index": 1, "mime": "image/png" }));
        assert!(s.get("inline").is_none(), "a plot is not inline");
    }

    #[test]
    fn jpeg_exif_orientation_swaps_the_box() {
        // photo.jpg is stored 320 x 240 with orientation 6
        let s = stand_in("c1", 1, "image/jpeg", &json!(b64(&image("photo.jpg")))).unwrap();
        assert_eq!(boxed(&s), (2, 240, 320));
    }

    #[test]
    fn jpeg_with_a_big_app1_grows_the_prefix() {
        let jpg = jpeg_with_big_app1(&image("photo.jpg"), 40 * 1024);
        assert!(b64(&jpg).len() > 8 * PREFIX_CHARS, "the APP1 runs past the first prefixes");
        let s = stand_in("c1", 1, "image/jpeg", &json!(b64(&jpg))).unwrap();
        assert_eq!(boxed(&s), (2, 240, 320), "the orientation of the big APP1 is read");
    }

    #[test]
    fn gif_animated_and_still() {
        let s = stand_in("c1", 1, "image/gif", &json!(b64(&image("anim.gif")))).unwrap();
        assert_eq!(boxed(&s), (3, 480, 320));
        let s = stand_in("c1", 1, "image/gif", &json!(b64(&still_gif()))).unwrap();
        assert_eq!(boxed(&s), (3, 3, 2));
        assert!(s.get("inline").is_some());
    }

    #[test]
    fn webp_lossy_lossless_and_extended() {
        let lossy = STANDARD.decode(LOSSY_WEBP).unwrap();
        assert_eq!(&lossy[12..16], b"VP8 ");
        let s = stand_in("c1", 1, "image/webp", &json!(LOSSY_WEBP)).unwrap();
        assert_eq!(boxed(&s), (4, 24, 16));
        let lossless = image("still.webp");
        assert_eq!(&lossless[12..16], b"VP8L");
        let s = stand_in("c1", 1, "image/webp", &json!(b64(&lossless))).unwrap();
        assert_eq!(boxed(&s), (4, 160, 120));
        let anim = image("anim.webp");
        assert_eq!(&anim[12..16], b"VP8X");
        let s = stand_in("c1", 1, "image/webp", &json!(b64(&anim))).unwrap();
        assert_eq!(boxed(&s), (4, 160, 120));
        // EXIF after the picture: the box is turned, small and past the prefix alike
        let s = stand_in("c1", 1, "image/webp", &json!(EXIF_WEBP)).unwrap();
        assert_eq!(boxed(&s), (4, 16, 24));
        let big = webp_padded_before_last_chunk(&STANDARD.decode(EXIF_WEBP).unwrap(), 6000);
        assert!(b64(&big).len() > PREFIX_CHARS);
        let s = stand_in("c1", 1, "image/webp", &json!(b64(&big))).unwrap();
        assert_eq!(boxed(&s), (4, 16, 24), "the EXIF chunk past the prefix is read");
    }

    #[test]
    fn bmp_gets_its_box() {
        let s = stand_in("c1", 1, "image/bmp", &json!(b64(&image("bmp24.bmp")))).unwrap();
        assert_eq!(boxed(&s), (5, 100, 60));
    }

    #[test]
    fn svg_as_a_string_and_as_a_list_of_lines() {
        let svg = std::fs::read_to_string(fixtures().join("images/mpl_scatter.svg")).unwrap();
        let one = stand_in("c1", 1, SVG_MIME, &json!(svg)).unwrap();
        let lines: Vec<&str> = svg.split_inclusive('\n').collect();
        assert!(lines.len() > 3);
        let list = stand_in("c1", 1, SVG_MIME, &json!(lines)).unwrap();
        assert_eq!(get(&one, "format"), &json!(6));
        assert_eq!(boxed(&one), boxed(&list));
        assert_eq!(get(&one, "bytes"), &json!(svg.len()));
        assert_eq!(get(&one, "sum"), get(&list, "sum"), "the sum is of the text, whatever its form");
        assert_eq!(Some(boxed(&one).1 as u32), imghead::svg_size(svg.as_bytes()).map(|b| b.0));
        // a root split over many short lines: the prefix grows until its tag ends
        let ns = "xmlns=\"http://www.w3.org/2000/svg\"";
        let long = format!("<?xml version=\"1.0\"?>\n<!-- {} -->\n<svg {ns} width=\"30pt\" height=\"2in\"><g/></svg>", "x".repeat(9000));
        let parts: Vec<String> = long.as_bytes().chunks(10).map(|c| String::from_utf8(c.to_vec()).unwrap()).collect();
        let s = stand_in("c1", 1, SVG_MIME, &json!(parts)).unwrap();
        assert_eq!(boxed(&s), (6, 40, 192));
    }

    #[test]
    fn svg_units_width_height_and_viewbox() {
        let ns = "xmlns=\"http://www.w3.org/2000/svg\"";
        for (attrs, want) in [
            ("width=\"30px\" height=\"20px\"", Some((30, 20))),
            ("width=\"30\" height=\"20\"", Some((30, 20))),
            ("width=\"30pt\" height=\"15pt\"", Some((40, 20))),
            ("width=\"25.4mm\" height=\"10mm\"", Some((96, 38))),
            ("width=\"1in\" height=\"0.5in\"", Some((96, 48))),
            ("viewBox=\"0 0 300 200\"", Some((300, 200))),
            ("width=\"600\" viewBox=\"0 0 300 200\"", Some((600, 400))),
            ("width=\"50%\" height=\"50%\" viewBox=\"0 0 300 200\"", None),
            ("width=\"10em\" height=\"10em\"", None),
            ("", None),
        ] {
            let svg = format!("<svg {ns} {attrs}><rect width=\"1\" height=\"1\"/></svg>");
            let s = stand_in("c1", 1, SVG_MIME, &json!(svg));
            assert_eq!(s.as_ref().map(|s| (boxed(s).1 as u32, boxed(s).2 as u32)), want, "{attrs}");
        }
    }

    /// The box of a stand-in, read from a prefix of the base64, is the box of
    /// the whole image's header (which `stand_in_box_equals_probe` of
    /// core/native/tests/image_pipeline.rs holds to PROBE's), for every image
    /// of the fixtures, as one string and as nbformat's list of lines.
    #[test]
    fn every_fixture_image_gets_the_box_of_its_whole_header() {
        let mut n = 0;
        for e in std::fs::read_dir(fixtures().join("images")).unwrap() {
            let p = e.unwrap().path();
            let ext = p.extension().and_then(|x| x.to_str()).unwrap_or("").to_string();
            let mime = match ext.as_str() {
                "png" => "image/png",
                "jpg" => "image/jpeg",
                "gif" => "image/gif",
                "webp" => "image/webp",
                "bmp" => "image/bmp",
                "svg" => SVG_MIME,
                _ => continue,
            };
            let bytes = std::fs::read(&p).unwrap();
            let want = if mime == SVG_MIME {
                imghead::svg_size(&bytes).map(|(w, h)| (6u64, w as u64, h as u64))
            } else {
                let f = imghead::sniff(&bytes).unwrap();
                let i = imghead::header(&bytes, f).unwrap();
                Some((f as u64, i.w as u64, i.h as u64))
            };
            let text = if mime == SVG_MIME { String::from_utf8(bytes).unwrap() } else { b64(&bytes) };
            // nbformat's list: an SVG split at its own line ends, base64 in lines of 76
            let lines: Vec<String> = if mime == SVG_MIME {
                text.split_inclusive('\n').map(str::to_string).collect()
            } else {
                text.as_bytes().chunks(76).map(|c| String::from_utf8(c.to_vec()).unwrap() + "\n").collect()
            };
            for v in [json!(text), json!(lines)] {
                let got = stand_in("c1", 1, mime, &v).map(|s| boxed(&s));
                assert_eq!(got, want, "{}", p.display());
            }
            n += 1;
        }
        assert!(n >= 25, "{n} images");
    }

    // ----------------------------------------------------- the encodings

    #[test]
    fn base64_forms_give_one_box_and_the_same_bytes() {
        let png = image("wide.png");
        let text = b64(&png);
        let lines76: Vec<String> = text.as_bytes().chunks(76).map(|c| String::from_utf8(c.to_vec()).unwrap() + "\n").collect();
        let escaped = lines76.concat();
        let spaced: String = text.as_bytes().chunks(50).map(|c| String::from_utf8(c.to_vec()).unwrap()).collect::<Vec<_>>().join(" \t\r\n");
        let forms = [
            ("one string", json!(text)),
            ("one string, final newline", json!(format!("{text}\n"))),
            ("a list of lines", json!(lines76)),
            ("escaped newlines", json!(escaped)),
            ("white space", json!(spaced)),
        ];
        let want_bin = Mp::Binary(png.clone());
        for (what, v) in &forms {
            let s = png_stand_in(v).unwrap_or_else(|| panic!("{what}: no stand-in"));
            assert_eq!(boxed(&s), (1, 1200, 300), "{what}");
            assert_eq!(raster_bin(v), Some(want_bin.clone()), "{what}: the bytes");
            let bytes = get(&s, "bytes").as_u64().unwrap() as usize;
            match *what {
                // as notebooks write it: exact
                "one string" | "one string, final newline" | "a list of lines" => assert_eq!(bytes, png.len(), "{what}"),
                // white space inside a line: an upper bound
                _ => assert!(bytes >= png.len() && bytes <= png.len() + text.len() / 8, "{what}: {bytes} for {}", png.len()),
            }
        }
        // unpadded: the same bytes counted
        let bare = text.trim_end_matches('=');
        assert_ne!(bare.len(), text.len());
        let s = png_stand_in(&json!(bare)).unwrap();
        assert_eq!(get(&s, "bytes").as_u64().unwrap() as usize, png.len());
    }

    #[test]
    fn an_image_of_at_most_4096_bytes_is_inline() {
        // a raster: base64 of 3072 bytes is 4096 characters
        let mut png = image("pal.png");
        assert!(png.len() < 3072);
        let pad = 3072 - png.len() - 12;
        png = png_with_chunk(&png, b"zzZz", &vec![0u8; pad]);
        assert_eq!(b64(&png).len(), 4096);
        let s = png_stand_in(&json!(b64(&png))).unwrap();
        assert_eq!(get(&s, "inline"), &json!(b64(&png)));
        // the answer carries it as bin
        let mp = crate::rpc::json_to_mp(&json!({ "data": { "image/png": s } }));
        let inline = mp.as_map().unwrap()[0].1.as_map().unwrap()[0].1.as_map().unwrap().iter().find(|(k, _)| k.as_str() == Some("inline")).unwrap().1.clone();
        assert_eq!(inline, Mp::Binary(png.clone()));
        // one more character: by reference only
        let s = png_stand_in(&json!(format!("{}\n", b64(&png)))).unwrap();
        assert!(s.get("inline").is_none());
        // an SVG: its text
        let ns = "xmlns=\"http://www.w3.org/2000/svg\"";
        let small = format!("<svg {ns} width=\"4\" height=\"4\"><rect width=\"4\" height=\"4\"/></svg>");
        let s = stand_in("c1", 1, SVG_MIME, &json!(small)).unwrap();
        assert_eq!(get(&s, "inline"), &json!(small));
        let mp = crate::rpc::json_to_mp(&json!({ "data": { SVG_MIME: s } }));
        let inline = mp.as_map().unwrap()[0].1.as_map().unwrap()[0].1.as_map().unwrap().iter().find(|(k, _)| k.as_str() == Some("inline")).unwrap().1.clone();
        assert_eq!(inline.as_str(), Some(small.as_str()), "SVG stays text");
        let big = format!("<svg {ns} width=\"4\" height=\"4\"><!-- {} --></svg>", "y".repeat(4096));
        assert!(stand_in("c1", 1, SVG_MIME, &json!(big)).unwrap().get("inline").is_none());
    }

    #[test]
    fn two_images_in_one_bundle_each_get_a_stand_in() {
        let png = b64(&image("plot.png"));
        let jpg = b64(&image("photo.jpg"));
        let outs = lazy_outputs("c9", &[display(json!({ "image/png": png, "image/jpeg": jpg, "text/plain": "<Figure>" }))]);
        let d = get(&outs[0], "data");
        assert_eq!(boxed(get(d, "image/png")), (1, 640, 480));
        assert_eq!(boxed(get(d, "image/jpeg")), (2, 240, 320));
        assert_eq!(get(get(d, "image/jpeg"), "jnv_ref"), &json!({ "cell_id": "c9", "index": 1, "mime": "image/jpeg" }));
        assert_eq!(get(d, "text/plain"), &json!("<Figure>"));
        assert_eq!(count_stand_ins(&outs), 2);
    }

    #[test]
    fn display_data_and_execute_result_only() {
        let png = b64(&image("plot.png"));
        let er = json!({ "output_type": "execute_result", "execution_count": 3, "metadata": { "image/png": { "width": 320 } },
                         "data": { "image/png": png } });
        let stream = json!({ "output_type": "stream", "name": "stdout", "text": "hi\n" });
        let error = json!({ "output_type": "error", "ename": "E", "evalue": "v", "traceback": [] });
        // not an output type that shows images: as it is
        let odd = json!({ "output_type": "update_display_data", "metadata": {}, "data": { "image/png": png } });
        let outs = lazy_outputs("c1", &[stream.clone(), er.clone(), error.clone(), odd.clone()]);
        assert_eq!(outs[0], stream);
        assert_eq!(boxed(get(get(&outs[1], "data"), "image/png")), (1, 640, 480));
        assert_eq!(get(get(get(&outs[1], "data"), "image/png"), "jnv_ref")["index"], json!(2), "1-based place in the cell");
        assert_eq!(get(&outs[1], "metadata"), get(&er, "metadata"));
        assert_eq!(get(&outs[1], "execution_count"), &json!(3));
        assert_eq!(outs[2], error);
        assert_eq!(outs[3], odd);
    }

    #[test]
    fn members_with_no_stand_in_go_as_they_are() {
        let png = image("plot.png");
        let svg_no_size = "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect/></svg>";
        let cases = [
            ("image/png", json!("not base64 at all!")),
            ("image/png", json!(b64(&png[..20]))),
            ("image/png", json!(b64(b"plain text, not an image"))),
            ("image/png", json!("")),
            ("image/png", json!(["", ""])),
            ("image/png", json!({ "a": 1 })),
            ("image/png", json!(12)),
            (SVG_MIME, json!(svg_no_size)),
            (SVG_MIME, json!("<html/>")),
        ];
        for (mime, v) in &cases {
            assert!(stand_in("c1", 1, mime, v).is_none(), "{mime} {v}");
            let outs = lazy_outputs("c1", &[display(json!({ *mime: v.clone() }))]);
            assert_eq!(get(get(&outs[0], "data"), mime), v, "{mime} {v} goes as it is");
            assert_eq!(count_stand_ins(&outs), 0);
        }
    }

    #[test]
    fn big_strings_that_are_not_images_go_as_they_are() {
        let html = format!("<table>{}</table>", "<tr><td>1</td></tr>".repeat(110_000));
        assert!(html.len() > 2_000_000);
        let o = json!({ "output_type": "execute_result", "execution_count": 1,
                        "metadata": { "image/png": { "width": 10 }, "big": "z".repeat(100_000) },
                        "data": { "text/html": html, "text/plain": "x".repeat(2_000_000),
                                  "application/json": { "k": "v".repeat(500_000) } } });
        let outs = lazy_outputs("c1", std::slice::from_ref(&o));
        assert_eq!(outs[0], o);
        assert_eq!(count_stand_ins(&outs), 0);
    }

    /// The cases of tests/fixtures/images/signatures.json, which the editor's
    /// `Image.raster_magic` is held to as well (image_model_spec): the one
    /// rule by which a member goes as bytes and comes back as base64.
    #[test]
    fn is_raster_gives_every_case_of_the_shared_signatures() {
        let text = std::fs::read_to_string(fixtures().join("images/signatures.json")).unwrap();
        let cases: Value = serde_json::from_str(&text).unwrap();
        let cases = cases["cases"].as_array().unwrap();
        assert!(cases.len() >= 30, "{} cases", cases.len());
        let (mut yes, mut no) = (0, 0);
        for c in cases {
            let hex = c["hex"].as_str().unwrap();
            let bytes: Vec<u8> = (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect();
            let want = c["raster"].as_bool().unwrap();
            assert_eq!(is_raster(&bytes), want, "{}", c["name"]);
            // and the transport follows it: bin exactly for these bytes
            let got = raster_bin(&json!(b64(&bytes)));
            assert_eq!(got.is_some(), want, "{}: raster_bin", c["name"]);
            if want { yes += 1 } else { no += 1 }
        }
        assert!(yes >= 10 && no >= 10, "{yes} raster, {no} not");
    }

    /// What the open without stand-ins sends for every member that is no
    /// image, `output_bytes` gives too: its text as it is, and text that starts
    /// like image bytes as a list of itself.
    #[test]
    fn output_bytes_of_a_member_that_is_no_image_is_its_text() {
        let png = image("plot.png");
        let unpadded = b64(&png[..20]).trim_end_matches('=').to_string();
        assert_ne!(unpadded, b64(&png[..20]));
        let members = [json!("aGVsbG8="), json!("AAEC/w==\n"), json!(unpadded), json!(["aGVs\n", "bG8=\n"]), json!({ "a": 1 })];
        let mut outputs: Vec<Value> = members.iter().map(|m| display(json!({ "image/png": m }))).collect();
        outputs.push(display(json!({ "image/gif": "GIF89a, not base64" })));
        let nb = Notebook::from_json(&nb_text(Value::Array(outputs.clone()))).unwrap();
        let mut refs: Vec<Value> = (1..=members.len()).map(|i| json!(["c1", i, "image/png"])).collect();
        refs.push(json!(["c1", members.len() + 1, "image/gif"]));
        let items = output_items(&nb, &refs);
        for (m, got) in members.iter().zip(&items) {
            assert_eq!(&crate::rpc::mp_to_json(got), m, "{m}");
            assert!(!matches!(got, Mp::Binary(_)), "{m} is bin");
        }
        assert_eq!(items[members.len()], Mp::Array(vec![Mp::String("GIF89a, not base64".into())]));
        // the same as json_to_mp gives each member in the open's snapshot
        for (o, got) in outputs.iter().zip(&items) {
            let mp = crate::rpc::json_to_mp(o);
            let Mp::Map(m) = mp else { panic!() };
            let data = &m.iter().find(|(k, _)| k.as_str() == Some("data")).unwrap().1;
            let Mp::Map(d) = data else { panic!() };
            assert_eq!(&d[0].1, got);
        }
    }

    // ------------------------------------------------------- output_bytes

    #[test]
    fn output_bytes_equals_raster_bin_for_every_fixture_image() {
        let mut outputs = Vec::new();
        let mut want = Vec::new();
        let mut refs = Vec::new();
        let mut names: Vec<_> = std::fs::read_dir(fixtures().join("images")).unwrap().map(|e| e.unwrap().path()).collect();
        names.sort();
        for p in names {
            let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("");
            let mime = match ext {
                "png" => "image/png",
                "jpg" => "image/jpeg",
                "gif" => "image/gif",
                "webp" => "image/webp",
                "bmp" => "image/bmp",
                "svg" => SVG_MIME,
                _ => continue,
            };
            let bytes = std::fs::read(&p).unwrap();
            let v = if mime == SVG_MIME { json!(String::from_utf8(bytes.clone()).unwrap()) } else { json!(b64(&bytes)) };
            // what the eager open sends for it
            want.push(if mime == SVG_MIME { Mp::String(String::from_utf8(bytes).unwrap().into()) } else { raster_bin(&v).unwrap() });
            outputs.push(display(json!({ mime: v })));
            refs.push(json!(["c1", outputs.len(), mime]));
        }
        assert!(want.len() >= 20, "{} images", want.len());
        let nb = Notebook::from_json(&nb_text(Value::Array(outputs.clone()))).unwrap();
        assert_eq!(output_items(&nb, &refs), want);
        // the stand-ins' own jnv_ref is a reference too (an image with no
        // stand-in, as an SVG sized in percent, is asked for by its place)
        let lazy = lazy_outputs("c1", &outputs);
        assert!(count_stand_ins(&lazy) >= want.len() - 2, "{} stand-ins of {}", count_stand_ins(&lazy), want.len());
        let jrefs: Vec<Value> = lazy
            .iter()
            .zip(&refs)
            .map(|(o, r)| {
                let s = get(o, "data").as_object().unwrap().values().next().unwrap();
                if is_stand_in(s) { get(s, "jnv_ref").clone() } else { r.clone() }
            })
            .collect();
        assert_eq!(output_items(&nb, &jrefs), want);
    }

    #[test]
    fn output_bytes_of_stale_and_unknown_refs_is_nil() {
        let png = b64(&image("plot.png"));
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"/>";
        let text = json!({
            "cells": [
                { "cell_type": "code", "id": "a", "metadata": {}, "source": "", "execution_count": 1,
                  "outputs": [ display(json!({ "image/png": png, "image/svg+xml": svg })) ] },
                { "cell_type": "code", "id": "b", "metadata": {}, "source": "", "execution_count": 2,
                  "outputs": [ display(json!({ "image/png": png })) ] },
                { "cell_type": "code", "id": "c", "metadata": {}, "source": "", "execution_count": 3,
                  "outputs": [ display(json!({ "image/png": png })) ] } ],
            "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }).to_string();
        let (s, path) = open_text("stale", &text);
        let bin = raster_bin(&json!(png)).unwrap();
        let ask = |refs: Value| output_items(&s.notebook.read(), refs.as_array().unwrap());
        assert_eq!(ask(json!([["a", 1, "image/png"], ["a", 1, SVG_MIME]])), vec![bin.clone(), Mp::String(svg.into())]);
        // past the end, a mime the output does not have, index 0, a ref not understood
        assert_eq!(
            ask(json!([["a", 2, "image/png"], ["a", 1, "image/gif"], ["a", 0, "image/png"], ["a", 1], 7, ["zz", 1, "image/png"]])),
            vec![Mp::Nil; 6]
        );
        // cleared
        s.clear_cell_output("a");
        assert_eq!(ask(json!([["a", 1, "image/png"]])), vec![Mp::Nil]);
        // deleted
        s.delete_cell("b").unwrap();
        assert_eq!(ask(json!([["b", 1, "image/png"]])), vec![Mp::Nil]);
        // run again: the place now holds text only
        s.notebook.write().cells.iter_mut().find(|c| c.id == "c").unwrap().outputs =
            vec![json!({ "output_type": "stream", "name": "stdout", "text": "re-run\n" })];
        assert_eq!(ask(json!([["c", 1, "image/png"]])), vec![Mp::Nil]);
        let _ = std::fs::remove_file(path);
    }

    // --------------------------------------------------------- the open

    #[test]
    fn saved_widget_state_as_today() {
        let p = fixtures().join("widgets/widgets_gallery_saved.ipynb");
        let s = Session::open("w".into(), p).unwrap();
        let (lazy, _) = s.snapshot_lazy();
        let eager = serde_json::to_value(s.snapshot()).unwrap();
        assert!(!eager["widgets"].as_array().unwrap().is_empty(), "the fixture has saved widget state");
        assert_eq!(lazy["widgets"], eager["widgets"]);
        assert_eq!(lazy["metadata"], eager["metadata"]);
    }

    #[test]
    fn snapshot_stays_eager_and_the_lazy_one_matches_it_without_images() {
        let png = b64(&image("plot.png"));
        let (s, path) = open_text("eager", &nb_text(json!([display(json!({ "image/png": png, "text/plain": "<F>" }))])));
        let eager = serde_json::to_value(s.snapshot()).unwrap();
        assert_eq!(eager["cells"][0]["outputs"][0]["data"]["image/png"], json!(png), "snapshot keeps the image text");
        let (mut lazy, n) = s.snapshot_lazy();
        assert_eq!(n, 1);
        assert!(is_stand_in(&lazy["cells"][0]["outputs"][0]["data"]["image/png"]));
        // with the image put back, the lazy snapshot is the eager one, member for member
        lazy["cells"][0]["outputs"][0]["data"]["image/png"] = json!(png);
        assert_eq!(lazy, eager);
        let _ = std::fs::remove_file(path);
        for name in ["markdown/md-fixture.ipynb", "markdown/hero.ipynb", "widgets/widgets_gallery.ipynb"] {
            let s = Session::open("t".into(), fixtures().join(name)).unwrap();
            let (lazy, n) = s.snapshot_lazy();
            assert_eq!(n, 0, "{name}");
            assert_eq!(lazy, serde_json::to_value(s.snapshot()).unwrap(), "{name}");
        }
        // a cell's fields the editor does not name (attachments) and the file's nbformat
        // reach the open with stand-ins as they reach the snapshot
        let text = json!({ "cells": [
            { "cell_type": "markdown", "id": "m1", "metadata": {}, "source": "![a](attachment:a.png)",
              "attachments": { "a.png": { "image/png": png } } },
            { "cell_type": "code", "id": "c1", "metadata": {}, "source": "x", "execution_count": 1,
              "outputs": [display(json!({ "text/plain": "<F>" }))] } ],
            "metadata": {}, "nbformat": 4, "nbformat_minor": 4 })
        .to_string();
        let (s, path) = open_text("extra", &text);
        let (lazy, n) = s.snapshot_lazy();
        let eager = serde_json::to_value(s.snapshot()).unwrap();
        assert_eq!(n, 0);
        assert_eq!(eager["cells"][0]["extra"]["attachments"]["a.png"]["image/png"], json!(png));
        assert_eq!(eager["nbformat_minor"], json!(4));
        assert_eq!(lazy, eager);
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn malformed_non_utf8_and_empty_files() {
        for (tag, bytes) in [("empty", &b""[..]), ("blank", b" \n\t\r\x0b\x0c \n"), ("nbsp", "\u{a0} \u{3000}".as_bytes())] {
            let p = tmp_file(tag);
            std::fs::write(&p, bytes).unwrap();
            let nb = Notebook::read(&p).unwrap_or_else(|e| panic!("{tag}: {e:#}"));
            assert_eq!(nb.cells.len(), 1, "{tag}: the empty notebook");
            let _ = std::fs::remove_file(p);
        }
        for (tag, bytes, says) in [
            ("bad-json", &b"{\"cells\": [ "[..], "parse "),
            ("bad-utf8", b"{\"cells\": [], \"metadata\": {\"x\": \"\xff\xfe\"}}", "stream did not contain valid UTF-8"),
            ("bad-utf8-out", b"\xff{}", "stream did not contain valid UTF-8"),
            ("not-object", b"[1, 2]", "not an object"),
            ("no-cells", b"{\"metadata\": {}}", "missing cells array"),
        ] {
            let p = tmp_file(tag);
            std::fs::write(&p, bytes).unwrap();
            let e = format!("{:#}", Notebook::read(&p).err().unwrap_or_else(|| panic!("{tag} opened")));
            assert!(e.contains(&p.display().to_string()), "{tag}: the file is named: {e}");
            assert!(e.contains(says), "{tag}: {e}");
            let _ = std::fs::remove_file(p);
        }
    }

    /// The digests of the saves made before the stand-ins (the copy as T7 left
    /// it): for each notebook, the save through a session and the text of
    /// `Notebook::read` and `to_json_pretty_with`.
    const SAVES: &[(&str, &str, &str)] = &[
        // (notebook, Session::open + save_to, Notebook::read + to_json_pretty_with)
        ("gen:nb-open-40-plots",
         "fbcc12957845c86eb86bfd6d41768fcb8823e29e8392586b9f25bf16cdafb268",
         "fbcc12957845c86eb86bfd6d41768fcb8823e29e8392586b9f25bf16cdafb268"),
        ("gen:nb-open-40-text",
         "870d1521547d79c88c19aafa7a18bf03e00da4be02c660a2ddd000265eea8bcc",
         "870d1521547d79c88c19aafa7a18bf03e00da4be02c660a2ddd000265eea8bcc"),
        // the fixtures of w1-ansi, w2-fastopen and w1-restart: the saves of MAIN before this feature merged
        // (Session::open and save_to, Notebook::read and to_json_pretty_with on that tree)
        ("ansi/ansi_demo.ipynb",
         "f1b241f1296d3c6bba4b209ca6d65ffe52eec9dc2e02e1e88004ed5d45978ab2",
         "f1b241f1296d3c6bba4b209ca6d65ffe52eec9dc2e02e1e88004ed5d45978ab2"),
        ("fast_open/first_frame.ipynb",
         "2ebfbc7588f1561256ffa3dc1ef4d9c32a881ca4111f2f2440c85a53d81fbbb7",
         "2ebfbc7588f1561256ffa3dc1ef4d9c32a881ca4111f2f2440c85a53d81fbbb7"),
        ("fast_open/nb.ipynb",
         "9aba6ed2678c3ad244917b862b48aab958f3efd6f6b1ac09419c03b8fef33c6f",
         "9aba6ed2678c3ad244917b862b48aab958f3efd6f6b1ac09419c03b8fef33c6f"),
        ("restart/forms.ipynb",
         "899ae328d9727bdadf504074d9126fb03f1b25cecec4f41ce9bea81da792a367",
         "899ae328d9727bdadf504074d9126fb03f1b25cecec4f41ce9bea81da792a367"),
        ("markdown/gauss.ipynb",
         "96752c5669dc1d979c12d633aba29e0d1a9a62808dd073903d4ba9239ee6c41c",
         "96752c5669dc1d979c12d633aba29e0d1a9a62808dd073903d4ba9239ee6c41c"),
        ("markdown/hero.ipynb",
         "c15b529bae59307b0210281ef43e6ea2d45a0c0420c6acd9869ee8681bde2d9f",
         "c15b529bae59307b0210281ef43e6ea2d45a0c0420c6acd9869ee8681bde2d9f"),
        ("markdown/md-fixture.ipynb",
         "c4d646ed356e1fbd87a22667e14c7f5e3af89b8c31441461a925acbf1b11fb4b",
         "c4d646ed356e1fbd87a22667e14c7f5e3af89b8c31441461a925acbf1b11fb4b"),
        ("widgets/widgets_gallery.ipynb",
         "0d060cbe8957278a669aaf9ae1061a951b82918bf7a48558cb389359e23456cf",
         "0d060cbe8957278a669aaf9ae1061a951b82918bf7a48558cb389359e23456cf"),
        ("widgets/widgets_gallery_saved.ipynb",
         "a1e2e6d9090e24a23dc9a8a50fc60a3873568737b2b7d42cf09b7fd433d391b7",
         "7a67c164898e6f3a18785ef9629c80894f5790d3219233f0494a78defdbfbf0a"),
        // the fixtures of w4-lsp: the saves of its tree, which has no stand-ins (Session::open and
        // save_to, Notebook::read and to_json_pretty_with there; ansi_demo and forms give the digests above)
        ("lsp/notebooks/cells_jl.ipynb",
         "f6e1bbfc97a8bc4264c542b14521eb4947bcea842648878daadd27e141555b30",
         "f6e1bbfc97a8bc4264c542b14521eb4947bcea842648878daadd27e141555b30"),
        ("lsp/notebooks/cells_py.ipynb",
         "ae5808ac66a03ab02a6a78f181209f8a9babfc5d9e63cf9e372789a41e6a3653",
         "ae5808ac66a03ab02a6a78f181209f8a9babfc5d9e63cf9e372789a41e6a3653"),
        ("lsp/notebooks/cells_r.ipynb",
         "5f79a343df9f18b7e130da7ec2efd1bfb100f0d985e5478f7d928174f2768d77",
         "5f79a343df9f18b7e130da7ec2efd1bfb100f0d985e5478f7d928174f2768d77"),
        ("lsp/notebooks/no_import.ipynb",
         "5cf9f79fae6344c7e729e17a1021fa396708a9e7956554b4f01692d6f6ef4014",
         "5cf9f79fae6344c7e729e17a1021fa396708a9e7956554b4f01692d6f6ef4014"),
    ];

    /// Every `.ipynb` under tests/fixtures, by its path there.
    fn fixture_notebooks() -> Vec<String> {
        fn walk(dir: &Path, root: &Path, out: &mut Vec<String>) {
            for e in std::fs::read_dir(dir).unwrap() {
                let p = e.unwrap().path();
                if p.is_dir() {
                    walk(&p, root, out);
                } else if p.extension().is_some_and(|x| x == "ipynb") {
                    out.push(p.strip_prefix(root).unwrap().to_string_lossy().to_string());
                }
            }
        }
        let mut out = Vec::new();
        walk(&fixtures(), &fixtures(), &mut out);
        out.sort();
        out
    }

    #[test]
    fn save_unchanged() {
        let names = fixture_notebooks();
        for n in &names {
            assert!(SAVES.iter().any(|s| s.0 == n), "{n}: a fixture notebook with no expected save (add its digests)");
        }
        for (name, want_save, want_text) in SAVES {
            let (path, made) = match *name {
                "gen:nb-open-40-plots" => {
                    let p = tmp_file("gen-plots.ipynb");
                    std::fs::write(&p, nb_open(40, true)).unwrap();
                    (p, true)
                }
                "gen:nb-open-40-text" => {
                    let p = tmp_file("gen-text.ipynb");
                    std::fs::write(&p, nb_open(40, false)).unwrap();
                    (p, true)
                }
                n => (fixtures().join(n), false),
            };
            // the open with stand-ins, then a save
            let s = Session::open("v".into(), path.clone()).unwrap();
            let (_snap, _) = s.snapshot_lazy();
            let out = tmp_file("saved.ipynb");
            s.save_to(&out).unwrap();
            let saved = std::fs::read(&out).unwrap();
            let _ = std::fs::remove_file(&out);
            let nb = Notebook::read(&path).unwrap();
            let text = nb.to_json_pretty_with(nb.metadata.clone()).unwrap();
            if made {
                let _ = std::fs::remove_file(&path);
            }
            assert_eq!(&sha(&saved), want_save, "{name}: the save after an open with stand-ins ({} bytes)", saved.len());
            assert_eq!(&sha(text.as_bytes()), want_text, "{name}: Notebook::read and to_json_pretty_with");
        }
    }

    #[test]
    fn answer_size() {
        let p = tmp_file("answer160.ipynb");
        std::fs::write(&p, nb_open(160, true)).unwrap();
        let s = Session::open("0123456789abcdef0123456789abcdef0123".into(), p.clone()).unwrap();
        let (snap, n) = s.snapshot_lazy();
        assert_eq!(n, 160);
        let answer = json!({ "session_id": "0123456789abcdef0123456789abcdef0123", "snapshot": snap });
        let mut buf = Vec::new();
        rmpv::encode::write_value(&mut buf, &crate::rpc::json_to_mp(&answer)).unwrap();
        assert!(buf.len() <= 64 * 1024, "the answer for 160 plots is {} bytes", buf.len());
        for c in snap["cells"].as_array().unwrap() {
            let st = &c["outputs"][0]["data"]["image/png"];
            assert!(is_stand_in(st) && st.get("inline").is_none());
            let mut one = Vec::new();
            rmpv::encode::write_value(&mut one, &crate::rpc::json_to_mp(st)).unwrap();
            assert!(one.len() <= 256, "a stand-in is {} bytes", one.len());
        }
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn member_for_stand_in_found_wrong_sum_gone() {
        let png = b64(&image("plot.png"));
        let lines: Vec<String> = png.as_bytes().chunks(76).map(|c| String::from_utf8(c.to_vec()).unwrap() + "\n").collect();
        let text = json!({
            "cells": [
                { "cell_type": "markdown", "id": "m", "metadata": {}, "source": "# t" },
                { "cell_type": "code", "id": "a", "metadata": {}, "source": "", "execution_count": 1,
                  "outputs": [ { "output_type": "stream", "name": "stdout", "text": "x" },
                               display(json!({ "image/png": png })),
                               display(json!({ "image/png": lines })) ] } ],
            "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }).to_string();
        let nb = Notebook::from_json(&text).unwrap();
        let outs = lazy_outputs("a", &nb.cells[1].outputs);
        for (index, want) in [(2usize, json!(png)), (3, json!(lines))] {
            let st = &outs[index - 1]["data"]["image/png"];
            let sum = st["sum"].as_str().unwrap();
            assert_eq!(nb.member_for_stand_in(1, index, "image/png", sum), Some(want), "found by its sum");
            assert_eq!(nb.member_for_stand_in(1, index, "image/png", "0000000000000000"), None, "another sum");
            assert_eq!(nb.member_for_stand_in(1, index, "image/jpeg", sum), None, "no such member");
            assert_eq!(nb.member_for_stand_in(1, 9, "image/png", sum), None, "past the end");
            assert_eq!(nb.member_for_stand_in(0, index, "image/png", sum), None, "a cell with no outputs");
            assert_eq!(nb.member_for_stand_in(7, index, "image/png", sum), None, "no such cell");
        }
        // the same text in either form has the same sum; one byte changed, another
        let s1 = outs[1]["data"]["image/png"]["sum"].clone();
        let s2 = outs[2]["data"]["image/png"]["sum"].clone();
        assert_ne!(s1, s2, "the list's text has its newlines");
        let mut changed = png.clone().into_bytes();
        let mid = changed.len() - 10;
        changed[mid] = if changed[mid] == b'A' { b'B' } else { b'A' };
        let changed = String::from_utf8(changed).unwrap();
        assert_ne!(text_sum(&[&changed]), text_sum(&[&png]));
        // the sum is the xxh3-64 of the length, the first 4096 and the last 4096 bytes
        for t in [png.as_str(), "short", ""] {
            let b = t.as_bytes();
            let mut whole = (b.len() as u64).to_le_bytes().to_vec();
            whole.extend_from_slice(&b[..b.len().min(4096)]);
            whole.extend_from_slice(&b[b.len() - b.len().min(4096)..]);
            let want = format!("{:016x}", xxhash_rust::xxh3::xxh3_64(&whole));
            assert_eq!(text_sum(&[t]), want, "{} bytes", b.len());
            let lines: Vec<&str> = t.as_bytes().chunks(77).map(|c| std::str::from_utf8(c).unwrap()).collect();
            assert_eq!(text_sum(&lines), want, "{} bytes in lines", b.len());
        }
    }

    /// The sums of texts at every size the xxh3 of a sum's input takes a path of its own for (the input is the
    /// length's 8 bytes, then the first and the last 4096 bytes): 0, 1, 5, 60, 116, 117, 5000 and 300000 bytes.
    /// The editor's lua/jupynvim/notebook/xxh3.lua is held to the same literals
    /// (tests/spec/restart/stand_in_spec.lua S1), so the two agree byte for byte.
    #[test]
    fn text_sum_vectors_shared_with_the_editor() {
        let cases: [(String, &str); 8] = [
            (String::new(), "c77b3abb6f87acd9"),
            ("a".into(), "65e947d6c54d8d18"),
            ("short".into(), "6ce51fb9f3ecd16b"),
            ("x".repeat(60), "c485b8c4b8b313a2"),
            ("y".repeat(116), "7be2590ade21ffa9"),
            ("z".repeat(117), "f77ea5beb7b5d2cb"),
            ("q".repeat(5000), "d3e50c8195c83d47"),
            ("w".repeat(300_000), "1890664594820955"),
        ];
        for (t, want) in &cases {
            assert_eq!(text_sum(&[t.as_str()]), *want, "{} bytes", t.len());
        }
    }

    /// The place rule and the sum rule of a restore over a file's cells (F36, D65a): the member at a place
    /// when its sum is the stand-in's, else none; the first member of a type with that sum, in file order,
    /// in a display_data or an execute_result only.
    #[test]
    fn member_in_cells_and_member_by_sum() {
        let png = b64(&image("plot.png"));
        let pal = b64(&image("pal.png"));
        let file = json!({
            "cells": [
                { "cell_type": "markdown", "id": "m", "metadata": {}, "source": "# t" },
                { "cell_type": "code", "id": "a", "metadata": {}, "source": "", "execution_count": 1,
                  "outputs": [ { "output_type": "stream", "name": "stdout", "text": "x" },
                               display(json!({ "image/png": pal })),
                               { "output_type": "execute_result", "execution_count": 1, "metadata": {},
                                 "data": { "image/png": png, "text/plain": "<F>" } } ] },
                { "cell_type": "code", "id": "b", "metadata": {}, "source": "", "execution_count": 2,
                  "outputs": [ { "output_type": "update_display_data", "metadata": {}, "data": { "image/png": png } },
                               display(json!({ "image/png": png })) ] } ],
            "metadata": {}, "nbformat": 4, "nbformat_minor": 5 });
        let cells = file["cells"].as_array().unwrap();
        let sum_png = text_sum(&[&png]);
        let sum_pal = text_sum(&[&pal]);
        // the place: found, the wrong sum, no such member, past the end, an output that holds no data images
        assert_eq!(member_in_cells(cells, 1, 3, "image/png", &sum_png), Some(&json!(png)), "found at its place");
        assert_eq!(member_in_cells(cells, 1, 2, "image/png", &sum_pal), Some(&json!(pal)), "found at its place");
        assert_eq!(member_in_cells(cells, 1, 3, "image/png", &sum_pal), None, "another sum");
        assert_eq!(member_in_cells(cells, 1, 3, "image/jpeg", &sum_png), None, "no such member");
        assert_eq!(member_in_cells(cells, 1, 9, "image/png", &sum_png), None, "past the end");
        assert_eq!(member_in_cells(cells, 1, 0, "image/png", &sum_png), None, "index 0 is no place");
        assert_eq!(member_in_cells(cells, 9, 1, "image/png", &sum_png), None, "no such cell");
        assert_eq!(member_in_cells(cells, 0, 1, "image/png", &sum_png), None, "a cell with no outputs");
        assert_eq!(member_in_cells(cells, 2, 1, "image/png", &sum_png), None, "an update_display_data is no output of an image");
        // the sum: the first of the type in file order in a display_data or execute_result
        assert_eq!(member_by_sum(cells, "image/png", &sum_png), Some(&json!(png)), "found by its sum");
        assert_eq!(member_by_sum(cells, "image/png", &sum_pal), Some(&json!(pal)), "found by its sum");
        assert_eq!(member_by_sum(cells, "image/png", "0000000000000000"), None, "gone");
        assert_eq!(member_by_sum(cells, "image/gif", &sum_png), None, "of another type");
        // only the update_display_data holds it: none
        let only_update = json!([ { "cell_type": "code", "id": "u", "metadata": {}, "source": "", "execution_count": 1,
            "outputs": [ { "output_type": "update_display_data", "metadata": {}, "data": { "image/png": png } } ] } ]);
        assert_eq!(member_by_sum(only_update.as_array().unwrap(), "image/png", &sum_png), None, "not in an output of an image");
        // the Notebook's own lookup takes the same rule
        let nb = Notebook::from_value(file.clone()).unwrap();
        assert_eq!(nb.member_for_stand_in(1, 3, "image/png", &sum_png), Some(json!(png)));
        assert_eq!(nb.member_for_stand_in(2, 1, "image/png", &sum_png), None);
    }

    /// The text as the skim hands it: runs between escapes, an escape as a part of its own.
    fn split_at_newlines(t: &str) -> Vec<&str> {
        let mut out = Vec::new();
        let mut at = 0;
        for (i, c) in t.char_indices() {
            if c == '\n' {
                if i > at {
                    out.push(&t[at..i]);
                }
                out.push(&t[i..i + 1]);
                at = i + 1;
            }
        }
        if at < t.len() {
            out.push(&t[at..]);
        }
        out
    }

    #[test]
    fn a_head_made_from_runs_equals_the_stand_in_of_the_whole_string() {
        // the plot with 0, 1 and 2 bytes after it: base64 with no padding, "=" and "=="
        let base = image("plot.png");
        let mut texts: Vec<(String, String)> = Vec::new();
        for extra in 0..3 {
            let mut v = base.clone();
            v.extend(std::iter::repeat_n(0u8, extra));
            let t = b64(&v);
            let lines76: String = t.as_bytes().chunks(76).map(|c| String::from_utf8(c.to_vec()).unwrap() + "\n").collect();
            let blank_inside = format!("{}\n\n{}", &t[..5000], &t[5000..]);
            texts.push((format!("plain +{extra}"), t.clone()));
            texts.push((format!("a trailing newline +{extra}"), t.clone() + "\n"));
            texts.push((format!("padded with white space +{extra}"), format!(" \n\t{t}\r\n \x0c")));
            texts.push((format!("encodebytes +{extra}"), lines76));
            texts.push((format!("a blank line inside +{extra}"), blank_inside));
            texts.push((format!("a newline after the padding +{extra}"), t + "\n\n"));
        }
        for (what, t) in &texts {
            let want = stand_in("c1", 1, "image/png", &Value::String(t.clone())).unwrap_or_else(|| panic!("{what}: a stand-in"));
            let chars: Vec<char> = t.chars().collect();
            // the same text cut in every way a body can come in
            let ends: String = chars[..5].iter().map(|c| format!("{c}|")).collect::<String>() + &chars[5..chars.len() - 5].iter().collect::<String>()
                + "|" + &chars[chars.len() - 5..].iter().map(|c| format!("{c}|")).collect::<String>();
            let cut_ends: Vec<&str> = ends.split('|').filter(|p| !p.is_empty()).collect();
            let chunks: Vec<&str> = t.as_bytes().chunks(1000).map(|c| std::str::from_utf8(c).unwrap()).collect();
            for (how, parts) in [
                ("one part", vec![t.as_str()]),
                ("1000 bytes a part", chunks),
                ("runs and newlines", split_at_newlines(t)),
                ("single characters at both ends", cut_ends),
            ] {
                assert_eq!(parts.concat(), *t, "{what}: {how}");
                let h = head_of("image/png", &parts, false).unwrap_or_else(|| panic!("{what}: {how}: a head"));
                assert_eq!(
                    (u64::from(h.format), u64::from(h.w), u64::from(h.h), h.bytes as u64, h.sum.as_str()),
                    (want["format"].as_u64().unwrap(), want["w"].as_u64().unwrap(), want["h"].as_u64().unwrap(),
                     want["bytes"].as_u64().unwrap(), want["sum"].as_str().unwrap()),
                    "{what}: {how}"
                );
                assert_eq!(stand_in_of_head("c1", 1, "image/png", &h), want, "{what}: {how}: the object");
            }
        }
        // a list of lines (nbformat's): each line trimmed, as before
        let t = b64(&base);
        let list: Vec<String> = t.as_bytes().chunks(76).map(|c| String::from_utf8(c.to_vec()).unwrap() + "\n").collect();
        let want = stand_in("c1", 1, "image/png", &json!(list)).unwrap();
        let refs: Vec<&str> = list.iter().map(String::as_str).collect();
        let h = head_of("image/png", &refs, true).unwrap();
        assert_eq!(stand_in_of_head("c1", 1, "image/png", &h), want);
        // an SVG: the length of its text
        let svg = format!("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"640\" height=\"480\">\n{}</svg>\n", "<g/>\n".repeat(5000));
        let want = stand_in("c1", 1, "image/svg+xml", &Value::String(svg.clone())).unwrap();
        for parts in [vec![svg.as_str()], split_at_newlines(&svg)] {
            let h = head_of("image/svg+xml", &parts, false).unwrap();
            assert_eq!(stand_in_of_head("c1", 1, "image/svg+xml", &h), want);
            assert_eq!(h.bytes, svg.len());
        }
        // no head: not an image, an unknown type, an empty text
        assert!(head_of("image/png", &["!".repeat(20_000).as_str()], false).is_none());
        assert!(head_of("image/svg+xml", &["x".repeat(20_000).as_str()], false).is_none());
        assert!(head_of("image/png", &[], false).is_none());
        assert!(head_of("text/html", &["<p>"], false).is_none());
    }
}
