//! The size of an image from its first bytes, with no dependency and no
//! allocation beyond a few small values: the format by its magic bytes, the
//! header of each raster format (size as displayed, orientation, frames,
//! loops) and the size an SVG's root element gives.
//!
//! Two readers share it: the library's PROBE (`core/native`, through
//! `image::probe`) and the backend's open (`core/src/notebook/lazy.rs`),
//! which announces each image's box before its bytes are sent. One reader
//! for both is what makes the box of the open the box PROBE gives.

/// The format codes of the library's wire (`core/native/src/image/wire.rs`).
pub const FMT_PNG: u8 = 1;
pub const FMT_JPEG: u8 = 2;
pub const FMT_GIF: u8 = 3;
pub const FMT_WEBP: u8 = 4;
pub const FMT_BMP: u8 = 5;
pub const FMT_SVG: u8 = 6;

/// What the header of an image says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Info {
    pub format: u8,
    /// Size as displayed: the orientation already applied.
    pub w: u32,
    pub h: u32,
    /// EXIF's orientation, 1 to 8 (1: as stored).
    pub orient: u8,
    /// Frames (1 for a still image, 0 when the header does not say).
    pub frames: u32,
    /// Plays: 0 forever, else the number of times the animation runs.
    pub loops: u32,
    pub animated: bool,
    /// An APNG whose default image (IDAT) is not part of its animation: no
    /// fcTL comes before the first IDAT. A still view shows the first
    /// animation frame, as browsers do.
    pub hidden_default: bool,
}

/// Why a header could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HdrErr {
    /// The bytes end before the header does.
    Truncated,
    Bad(String),
}

fn bad<T>(m: impl Into<String>) -> Result<T, HdrErr> {
    Err(HdrErr::Bad(m.into()))
}

fn be16(b: &[u8], at: usize) -> Option<u32> {
    Some(u16::from_be_bytes(b.get(at..at + 2)?.try_into().ok()?) as u32)
}
fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?))
}
fn le16(b: &[u8], at: usize) -> Option<u32> {
    Some(u16::from_le_bytes(b.get(at..at + 2)?.try_into().ok()?) as u32)
}
fn le32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

/// The format named by the first bytes, if they are one of ours.
pub fn sniff(b: &[u8]) -> Option<u8> {
    if b.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Some(FMT_PNG);
    }
    if b.starts_with(&[0xff, 0xd8, 0xff]) {
        return Some(FMT_JPEG);
    }
    if b.starts_with(b"GIF87a") || b.starts_with(b"GIF89a") {
        return Some(FMT_GIF);
    }
    if b.len() >= 12 && &b[..4] == b"RIFF" && &b[8..12] == b"WEBP" {
        return Some(FMT_WEBP);
    }
    // BM alone is also the start of base64 text, so the rest of the file
    // header must fit a bitmap: reserved fields zero (base64 has no NUL) and
    // a known size of the information header.
    if b.len() >= 18 && &b[..2] == b"BM" && b[6..10] == [0, 0, 0, 0] {
        let dib = u32::from_le_bytes(b[14..18].try_into().unwrap());
        if matches!(dib, 12 | 40 | 52 | 56 | 64 | 108 | 124) {
            return Some(FMT_BMP);
        }
    }
    if is_svg_text(b) {
        return Some(FMT_SVG);
    }
    None
}

/// `<ns0:svg ...`: a root with a namespace prefix, as ElementTree writes it.
fn has_prefixed_root(s: &[u8]) -> bool {
    let Some(name) = s.strip_prefix(b"<") else {
        return false;
    };
    let n = name.iter().take_while(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-' | b'.')).count();
    let Some(rest) = name[n..].strip_prefix(b":svg") else {
        return false;
    };
    n > 0 && rest.first().is_none_or(|c| c.is_ascii_whitespace() || matches!(c, b'>' | b'/'))
}

/// Text that starts like an SVG document: `<svg`, `<ns0:svg`, `<?xml` or
/// `<!DOCTYPE svg`, after an optional BOM and white space.
pub fn is_svg_text(b: &[u8]) -> bool {
    let mut s = b;
    if s.starts_with(&[0xef, 0xbb, 0xbf]) {
        s = &s[3..];
    }
    let n = s.iter().take_while(|c| c.is_ascii_whitespace()).count();
    let s = &s[n..];
    s.starts_with(b"<svg") || s.starts_with(b"<?xml") || s.starts_with(b"<!DOCTYPE svg") || s.starts_with(b"<!DOCTYPE SVG") || has_prefixed_root(s)
}

/// Whether the EXIF orientation `o` (1 to 8) turns the picture a quarter.
pub fn swaps_axes(o: u8) -> bool {
    matches!(o, 5..=8)
}

fn oriented(w: u32, h: u32, o: u8) -> (u32, u32) {
    if swaps_axes(o) {
        (h, w)
    } else {
        (w, h)
    }
}

/// The orientation an EXIF block names (with or without its `Exif\0\0`
/// prefix), 1 when it names none or one out of range: the first entry of
/// IFD0 with tag 0x112, type SHORT and count 1, read as the image crate's
/// `Orientation::from_exif_chunk` reads it.
pub fn exif_orientation(chunk: &[u8]) -> u8 {
    let c = chunk.strip_prefix(b"Exif\0\0").unwrap_or(chunk);
    exif_orientation_of(c).unwrap_or(1)
}

fn exif_orientation_of(c: &[u8]) -> Option<u8> {
    let (r16, r32): (fn(&[u8], usize) -> Option<u32>, fn(&[u8], usize) -> Option<u32>) = match c.get(..4)? {
        [0x49, 0x49, 42, 0] => (le16, le32),
        [0x4d, 0x4d, 0, 42] => (be16, be32),
        _ => return None,
    };
    let ifd = r32(c, 4)? as usize;
    let entries = r16(c, ifd)?;
    let mut at = ifd.checked_add(2)?;
    for _ in 0..entries {
        let tag = r16(c, at)?;
        let format = r16(c, at + 2)?;
        let count = r32(c, at + 4)?;
        let value = r16(c, at + 8)?;
        // the two bytes after the value (its padding) must be there too
        r16(c, at + 10)?;
        if tag == 0x112 && format == 3 && count == 1 {
            return matches!(value, 1..=8).then_some(value as u8);
        }
        at = at.checked_add(12)?;
    }
    None
}

/// Read the header of `b` as `format`.
pub fn header(b: &[u8], format: u8) -> Result<Info, HdrErr> {
    match format {
        FMT_PNG => png_header(b),
        FMT_JPEG => jpeg_header(b),
        FMT_GIF => gif_header(b),
        FMT_WEBP => webp_header(b),
        FMT_BMP => bmp_header(b),
        _ => bad("no header reader for this format"),
    }
}

fn png_header(b: &[u8]) -> Result<Info, HdrErr> {
    // signature, then IHDR: length 13, "IHDR", width, height
    if b.len() < 33 {
        return Err(HdrErr::Truncated);
    }
    if &b[12..16] != b"IHDR" {
        return bad("PNG without IHDR");
    }
    let (w, h) = (be32(b, 16).unwrap(), be32(b, 20).unwrap());
    if w == 0 || h == 0 {
        return bad("PNG with a zero size");
    }
    let mut frames = 1;
    let mut loops = 1;
    let mut animated = false;
    let mut orient = 1;
    let mut actl = false;
    let mut fctl_first = false;
    let mut at = 8;
    // chunks up to the first IDAT: acTL, fcTL, eXIf
    loop {
        let (Some(len), Some(ty)) = (be32(b, at), b.get(at + 4..at + 8)) else {
            return Err(HdrErr::Truncated);
        };
        let len = len as usize;
        let body = at + 8;
        match ty {
            b"IDAT" | b"IEND" => break,
            b"acTL" => {
                let (Some(n), Some(p)) = (be32(b, body), be32(b, body + 4)) else {
                    return Err(HdrErr::Truncated);
                };
                frames = n.max(1);
                loops = p;
                animated = n > 1;
                actl = true;
            }
            b"fcTL" => fctl_first = true,
            b"eXIf" => match b.get(body..body + len) {
                Some(x) => orient = exif_orientation(x),
                None => return Err(HdrErr::Truncated),
            },
            _ => {}
        }
        at = match body.checked_add(len).and_then(|x| x.checked_add(4)) {
            Some(x) => x,
            None => return bad("PNG chunk too long"),
        };
    }
    let (w, h) = oriented(w, h, orient);
    let hidden_default = actl && !fctl_first;
    Ok(Info { format: FMT_PNG, w, h, orient, frames, loops, animated, hidden_default })
}

fn jpeg_header(b: &[u8]) -> Result<Info, HdrErr> {
    let mut at = 2;
    let mut orient = 1;
    let mut size: Option<(u32, u32)> = None;
    loop {
        // find the next marker
        while b.get(at) == Some(&0xff) && b.get(at + 1) == Some(&0xff) {
            at += 1;
        }
        let (Some(&ff), Some(&m)) = (b.get(at), b.get(at + 1)) else {
            return Err(HdrErr::Truncated);
        };
        if ff != 0xff {
            return bad("JPEG: a marker was expected");
        }
        at += 2;
        match m {
            0xd8 | 0x01 | 0xd0..=0xd7 | 0x00 => continue,
            0xd9 => return bad("JPEG ends before any frame header"),
            _ => {}
        }
        let Some(len) = be16(b, at) else {
            return Err(HdrErr::Truncated);
        };
        let len = len as usize;
        if len < 2 {
            return bad("JPEG: a segment shorter than its length field");
        }
        let seg = b.get(at + 2..at + len);
        match m {
            // SOF0..SOF15 but DHT (c4), JPG (c8), DAC (cc)
            0xc0..=0xcf if m != 0xc4 && m != 0xc8 && m != 0xcc => {
                let Some(s) = seg else {
                    return Err(HdrErr::Truncated);
                };
                if s.len() < 5 {
                    return bad("JPEG: a short frame header");
                }
                let (h, w) = (be16(s, 1).unwrap(), be16(s, 3).unwrap());
                if w == 0 || h == 0 {
                    return bad("JPEG with a zero size (DNL not supported)");
                }
                size = Some((w, h));
                // the orientation lives in an APPn before the frame header in
                // practice; a frame header ends the search
                break;
            }
            0xe1 => {
                if let Some(s) = seg {
                    if s.starts_with(b"Exif\0\0") {
                        orient = exif_orientation(s);
                    }
                } else if size.is_none() {
                    return Err(HdrErr::Truncated);
                }
            }
            0xda => return bad("JPEG scan before any frame header"),
            _ => {}
        }
        at += len;
    }
    let (w, h) = size.unwrap();
    let (w, h) = oriented(w, h, orient);
    Ok(Info { format: FMT_JPEG, w, h, orient, frames: 1, loops: 1, animated: false, hidden_default: false })
}

fn gif_header(b: &[u8]) -> Result<Info, HdrErr> {
    if b.len() < 13 {
        return Err(HdrErr::Truncated);
    }
    let (w, h) = (le16(b, 6).unwrap(), le16(b, 8).unwrap());
    let packed = b[10];
    let mut at = 13usize;
    if packed & 0x80 != 0 {
        at += 3 << ((packed & 7) + 1);
    }
    let mut frames = 0u32;
    // None: no NETSCAPE extension, the animation runs once
    let mut netscape: Option<u32> = None;
    let skip_sub_blocks = |mut at: usize| -> Option<usize> {
        loop {
            let n = *b.get(at)? as usize;
            at += 1;
            if n == 0 {
                return Some(at);
            }
            at = at.checked_add(n)?;
            if at > b.len() {
                return None;
            }
        }
    };
    'blocks: while at < b.len() {
        match b[at] {
            0x3b => break,
            0x21 => {
                let Some(&label) = b.get(at + 1) else { break };
                let Some(&size) = b.get(at + 2) else { break };
                if label == 0xff && size == 11 && b.get(at + 3..at + 14) == Some(&b"NETSCAPE2.0"[..]) {
                    // sub-block: 3, 1, count lo, count hi
                    if b.get(at + 14) == Some(&3) && b.get(at + 15) == Some(&1) {
                        if let Some(c) = le16(b, at + 16) {
                            netscape = Some(c);
                        }
                    }
                }
                match skip_sub_blocks(at + 2) {
                    Some(n) => at = n,
                    None => break 'blocks,
                }
            }
            0x2c => {
                if at + 10 > b.len() {
                    break;
                }
                let lp = b[at + 9];
                let mut p = at + 10;
                if lp & 0x80 != 0 {
                    p += 3 << ((lp & 7) + 1);
                }
                // LZW minimum code size, then the data sub-blocks
                p += 1;
                match skip_sub_blocks(p) {
                    Some(n) => {
                        frames += 1;
                        at = n;
                    }
                    None => break 'blocks,
                }
            }
            // Anything else between blocks (zero padding, junk) ends the
            // file as a trailer would, as browsers read it.
            _ => {
                if frames == 0 {
                    return bad("GIF: an unknown block before the first image");
                }
                break;
            }
        }
    }
    if frames == 0 {
        return Err(HdrErr::Truncated);
    }
    if w == 0 || h == 0 {
        return bad("GIF with a zero size");
    }
    // Browsers play a looping extension of n as n repeats after the first
    // play; no extension is one play; 0 is forever.
    let loops = match netscape {
        None => 1,
        Some(0) => 0,
        Some(n) => n + 1,
    };
    Ok(Info { format: FMT_GIF, w, h, orient: 1, frames, loops, animated: frames > 1, hidden_default: false })
}

/// Whether a WebP's PROBE needs the whole file, not just its first chunks:
/// an extended WebP (VP8X) that is animated (its frames are counted) or has
/// EXIF (the orientation chunk follows the picture). A simple WebP has
/// neither.
pub fn webp_needs_whole(b: &[u8]) -> bool {
    match (b.get(12..16), b.get(20)) {
        (Some(b"VP8X"), Some(flags)) => flags & (0x02 | 0x08) != 0,
        (Some(b"VP8X"), None) => true,
        _ => false,
    }
}

/// Whether a WebP's size as displayed needs the whole file: an extended
/// WebP (VP8X) with EXIF, whose orientation chunk follows the picture. Its
/// frames (an animation) do not change its size.
pub fn webp_size_needs_whole(b: &[u8]) -> bool {
    match (b.get(12..16), b.get(20)) {
        (Some(b"VP8X"), Some(flags)) => flags & 0x08 != 0,
        (Some(b"VP8X"), None) => true,
        _ => false,
    }
}

fn webp_header(b: &[u8]) -> Result<Info, HdrErr> {
    if b.len() < 20 {
        return Err(HdrErr::Truncated);
    }
    let mut at = 12;
    let mut dims: Option<(u32, u32)> = None;
    let mut animated = false;
    let mut frames = 0u32;
    let mut loops = 1u32;
    let mut orient = 1;
    let mut canvas: Option<(u32, u32)> = None;
    while at + 8 <= b.len() {
        let ty = &b[at..at + 4];
        let len = le32(b, at + 4).unwrap() as usize;
        let body = at + 8;
        let data = b.get(body..body.saturating_add(len).min(b.len())).unwrap_or(&[]);
        match ty {
            b"VP8X" => {
                if data.len() < 10 {
                    return Err(HdrErr::Truncated);
                }
                animated = data[0] & 0x02 != 0;
                let w = 1 + (data[4] as u32 | (data[5] as u32) << 8 | (data[6] as u32) << 16);
                let h = 1 + (data[7] as u32 | (data[8] as u32) << 8 | (data[9] as u32) << 16);
                canvas = Some((w, h));
            }
            b"ANIM" if data.len() >= 6 => loops = le16(data, 4).unwrap(),
            b"ANMF" => frames += 1,
            b"EXIF" => orient = exif_orientation(data),
            b"VP8 " if dims.is_none() => {
                if data.len() < 10 {
                    return Err(HdrErr::Truncated);
                }
                if data[3..6] != [0x9d, 0x01, 0x2a] {
                    return bad("WebP: bad VP8 start code");
                }
                dims = Some(((le16(data, 6).unwrap()) & 0x3fff, (le16(data, 8).unwrap()) & 0x3fff));
            }
            b"VP8L" if dims.is_none() => {
                if data.len() < 5 {
                    return Err(HdrErr::Truncated);
                }
                if data[0] != 0x2f {
                    return bad("WebP: bad VP8L signature");
                }
                let v = u32::from_le_bytes(data[1..5].try_into().unwrap());
                dims = Some((1 + (v & 0x3fff), 1 + ((v >> 14) & 0x3fff)));
            }
            _ => {}
        }
        at = match body.checked_add(len + (len & 1)) {
            Some(x) => x,
            None => return bad("WebP chunk too long"),
        };
    }
    let (w, h) = match (canvas, dims) {
        (Some(c), _) => c,
        (None, Some(d)) => d,
        _ => return Err(HdrErr::Truncated),
    };
    if animated {
        if frames == 0 {
            return Err(HdrErr::Truncated);
        }
    } else {
        frames = 1;
    }
    let (w, h) = oriented(w, h, orient);
    Ok(Info {
        format: FMT_WEBP,
        w,
        h,
        orient,
        frames,
        loops: if animated { loops } else { 1 },
        animated: animated && frames > 1,
        hidden_default: false,
    })
}

fn bmp_header(b: &[u8]) -> Result<Info, HdrErr> {
    if b.len() < 26 {
        return Err(HdrErr::Truncated);
    }
    let dib = le32(b, 14).unwrap();
    let (w, h) = if dib == 12 {
        (le16(b, 18).unwrap(), le16(b, 20).unwrap())
    } else {
        let w = le32(b, 18).unwrap() as i32;
        let h = le32(b, 22).unwrap() as i32;
        (w.unsigned_abs(), h.unsigned_abs())
    };
    if w == 0 || h == 0 {
        return bad("BMP with a zero size");
    }
    Ok(Info { format: FMT_BMP, w, h, orient: 1, frames: 1, loops: 1, animated: false, hidden_default: false })
}

// ------------------------------------------------------------------- SVG

/// What the start of an SVG text says about its size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SvgSize {
    /// The size in pixels, as the library's PROBE gives it.
    Box(u32, u32),
    /// The root does not give it in a form read here (a percentage, em or
    /// ex, CSS, an entity, an internal subset, no root, a malformed start).
    Unknown,
    /// The text ends before the root's start tag does.
    Truncated,
}

const SVG_NS: &[u8] = b"http://www.w3.org/2000/svg";
/// What usvg takes for a picture's dots per inch.
const DPI: f32 = 96.0;
/// The largest side the library accepts (`decode::svg_size`).
const MAX_SIDE: f32 = 1e6;

/// The size an SVG text's root element gives, as the library's PROBE gives
/// it (usvg at 96 dpi, each side rounded and at least 1): past a BOM, white
/// space, the XML declaration and other processing instructions, comments
/// and a `<!DOCTYPE ...>` with no internal subset, the root start tag (`svg`
/// or a prefixed `svg` in the SVG namespace) with `width` and `height` in px,
/// pt, pc, mm, cm, in or no unit, and `viewBox` for a side they leave out,
/// as usvg reads them. None for anything else.
pub fn svg_size(text: &[u8]) -> Option<(u32, u32)> {
    match svg_size_of_prefix(text) {
        SvgSize::Box(w, h) => Some((w, h)),
        _ => None,
    }
}

/// [`svg_size`] of the first bytes of a text: `Truncated` when they end
/// before the root's start tag does, so a caller can read more.
pub fn svg_size_of_prefix(text: &[u8]) -> SvgSize {
    match root_tag(text) {
        Scan::Done(attrs) => attrs.size().map_or(SvgSize::Unknown, |(w, h)| SvgSize::Box(w, h)),
        Scan::No => SvgSize::Unknown,
        Scan::More => SvgSize::Truncated,
    }
}

enum Scan<T> {
    Done(T),
    No,
    More,
}

/// The attributes of the root that its size depends on.
#[derive(Default)]
struct RootAttrs<'a> {
    width: Option<&'a [u8]>,
    height: Option<&'a [u8]>,
    view_box: Option<&'a [u8]>,
}

fn is_space(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | b'\r')
}

fn skip_space(t: &[u8], mut at: usize) -> usize {
    while t.get(at).is_some_and(|&c| is_space(c)) {
        at += 1;
    }
    at
}

fn find(t: &[u8], from: usize, needle: &[u8]) -> Option<usize> {
    t.get(from..)?.windows(needle.len()).position(|w| w == needle).map(|p| from + p)
}

fn is_name_char(c: u8) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-' | b'.' | b':') || c >= 0x80
}

/// The root's start tag, past what may come before it.
fn root_tag(t: &[u8]) -> Scan<RootAttrs<'_>> {
    let mut at = if t.starts_with(&[0xef, 0xbb, 0xbf]) { 3 } else { 0 };
    // The XML declaration comes first or not at all.
    let mut first = true;
    loop {
        let start = at;
        at = skip_space(t, at);
        if at >= t.len() {
            return Scan::More;
        }
        let rest = &t[at..];
        if rest.starts_with(b"<?") || (rest.len() < 2 && rest == b"<") {
            if rest.len() < 2 {
                return Scan::More;
            }
            // `<?xml` only at the very start, other instructions anywhere
            let is_decl = rest.len() >= 6 && &rest[2..5] == b"xml" && is_space(rest[5]);
            if is_decl && !(first && start == at) {
                return Scan::No;
            }
            match find(t, at + 2, b"?>") {
                Some(end) => at = end + 2,
                None => return Scan::More,
            }
        } else if rest.starts_with(b"<!--") || (rest.len() < 4 && b"<!--".starts_with(rest)) {
            if rest.len() < 4 {
                return Scan::More;
            }
            match find(t, at + 4, b"-->") {
                Some(end) => at = end + 3,
                None => return Scan::More,
            }
        } else if rest.starts_with(b"<!DOCTYPE") || (rest.len() < 9 && b"<!DOCTYPE".starts_with(rest)) {
            if rest.len() < 9 {
                return Scan::More;
            }
            // to its `>`, past quoted strings; `[` opens an internal subset
            let mut p = at + 9;
            loop {
                match t.get(p) {
                    None => return Scan::More,
                    Some(b'>') => break,
                    Some(b'[') => return Scan::No,
                    Some(&q @ (b'"' | b'\'')) => match t.get(p + 1..).and_then(|s| s.iter().position(|&c| c == q)) {
                        Some(n) => p += n + 2,
                        None => return Scan::More,
                    },
                    Some(_) => p += 1,
                }
            }
            at = p + 1;
        } else if rest.starts_with(b"<") {
            return start_tag(t, at);
        } else {
            return Scan::No;
        }
        first = false;
    }
}

/// The root's start tag at `at` (its `<`).
fn start_tag(t: &[u8], at: usize) -> Scan<RootAttrs<'_>> {
    let mut p = at + 1;
    let name_start = p;
    while t.get(p).is_some_and(|&c| is_name_char(c)) {
        p += 1;
    }
    if p >= t.len() {
        return Scan::More;
    }
    let name = &t[name_start..p];
    let prefix: Option<&[u8]> = match name.iter().position(|&c| c == b':') {
        None if name == b"svg" => None,
        Some(i) if &name[i + 1..] == b"svg" && i > 0 && !name[..i].contains(&b':') => Some(&name[..i]),
        _ => return Scan::No,
    };
    let mut attrs = RootAttrs::default();
    // the namespace the root's name is in: its prefix's, else the default
    let mut ns: Option<&[u8]> = None;
    let mut seen: Vec<&[u8]> = Vec::new();
    loop {
        let before = p;
        p = skip_space(t, p);
        match t.get(p) {
            None => return Scan::More,
            Some(b'>') => break,
            Some(b'/') => match t.get(p + 1) {
                None => return Scan::More,
                Some(b'>') => break,
                Some(_) => return Scan::No,
            },
            Some(_) => {}
        }
        if p == before {
            // attributes are separated by white space
            return Scan::No;
        }
        let n0 = p;
        while t.get(p).is_some_and(|&c| is_name_char(c)) {
            p += 1;
        }
        let an = &t[n0..p];
        if an.is_empty() {
            return if p >= t.len() { Scan::More } else { Scan::No };
        }
        p = skip_space(t, p);
        match t.get(p) {
            None => return Scan::More,
            Some(b'=') => p += 1,
            Some(_) => return Scan::No,
        }
        p = skip_space(t, p);
        let q = match t.get(p) {
            None => return Scan::More,
            Some(&q @ (b'"' | b'\'')) => q,
            Some(_) => return Scan::No,
        };
        let v0 = p + 1;
        let Some(len) = t.get(v0..).and_then(|s| s.iter().position(|&c| c == q)) else {
            return Scan::More;
        };
        let value = &t[v0..v0 + len];
        p = v0 + len + 1;
        if seen.contains(&an) || value.contains(&b'<') {
            // a repeated attribute or a `<` in a value: not well formed
            return Scan::No;
        }
        seen.push(an);
        let local = an.rsplit(|&c| c == b':').next().unwrap_or(an);
        let prefixed = an.contains(&b':');
        match (prefixed, an) {
            (false, b"width") => attrs.width = Some(value),
            (false, b"height") => attrs.height = Some(value),
            (false, b"viewBox") => attrs.view_box = Some(value),
            (false, b"xmlns") => {
                if prefix.is_none() {
                    ns = Some(value);
                }
            }
            (false, b"style") => {
                // what a style attribute says of the size is not read here
                let lower: Vec<u8> = value.iter().map(u8::to_ascii_lowercase).collect();
                if find(&lower, 0, b"width").is_some() || find(&lower, 0, b"height").is_some() {
                    return Scan::No;
                }
            }
            (true, _) if an.starts_with(b"xmlns:") => {
                if prefix == Some(&an[6..]) {
                    ns = Some(value);
                }
            }
            (true, _) if matches!(local, b"width" | b"height" | b"viewBox") => return Scan::No,
            _ => {}
        }
        if matches!(an, b"width" | b"height" | b"viewBox") && value.contains(&b'&') {
            // an entity or a character reference
            return Scan::No;
        }
    }
    // A prefix must be bound to the SVG namespace; with none, the root is in
    // the default namespace, which must be SVG's when it is given.
    let in_svg = match (prefix, ns) {
        (Some(_), Some(v)) => v == SVG_NS,
        (Some(_), None) => false,
        (None, Some(v)) => v == SVG_NS,
        (None, None) => true,
    };
    if !in_svg {
        return Scan::No;
    }
    Scan::Done(attrs)
}

/// A length's unit, as svgtypes names them.
#[derive(Clone, Copy, PartialEq)]
enum Unit {
    None,
    Px,
    In,
    Cm,
    Mm,
    Pt,
    Pc,
}

/// svgtypes' number: a sign, digits and a fraction, an exponent unless the
/// `e` starts `em` or `ex`; then Rust's own parse of that text, finite.
fn number(s: &[u8], mut at: usize) -> Option<(f64, usize)> {
    let start = at;
    if matches!(s.get(at), Some(b'+' | b'-')) {
        at += 1;
    }
    match s.get(at)? {
        b'0'..=b'9' => {
            while s.get(at).is_some_and(u8::is_ascii_digit) {
                at += 1;
            }
        }
        b'.' => {}
        _ => return None,
    }
    if s.get(at) == Some(&b'.') {
        at += 1;
        while s.get(at).is_some_and(u8::is_ascii_digit) {
            at += 1;
        }
    }
    if matches!(s.get(at), Some(b'e' | b'E')) {
        let c2 = *s.get(at + 1)?;
        if c2 != b'm' && c2 != b'x' {
            at += 1;
            match s.get(at)? {
                b'+' | b'-' => {
                    at += 1;
                    while s.get(at).is_some_and(u8::is_ascii_digit) {
                        at += 1;
                    }
                }
                b'0'..=b'9' => {
                    while s.get(at).is_some_and(u8::is_ascii_digit) {
                        at += 1;
                    }
                }
                _ => return None,
            }
        }
    }
    let n: f64 = std::str::from_utf8(&s[start..at]).ok()?.parse().ok()?;
    n.is_finite().then_some((n, at))
}

/// A `width` or `height` value as svgtypes' `Length::from_str` reads it,
/// with one of the absolute units; None for a percentage, em, ex, or
/// anything svgtypes would not read.
fn length(v: &[u8]) -> Option<(f64, Unit)> {
    let at = skip_space(v, 0);
    let (n, at) = number(v, at)?;
    let rest = &v[at..];
    let unit = match rest {
        b"" => Unit::None,
        b"px" => Unit::Px,
        b"in" => Unit::In,
        b"cm" => Unit::Cm,
        b"mm" => Unit::Mm,
        b"pt" => Unit::Pt,
        b"pc" => Unit::Pc,
        _ => return None,
    };
    Some((n, unit))
}

/// usvg's `convert_length` of an absolute length, in f32 as it computes.
fn to_px(n: f64, u: Unit) -> f32 {
    let n = n as f32;
    match u {
        Unit::None | Unit::Px => n,
        Unit::In => n * DPI,
        Unit::Cm => n * DPI / 2.54,
        Unit::Mm => n * DPI / 25.4,
        Unit::Pt => n * DPI / 72.0,
        Unit::Pc => n * DPI / 6.0,
    }
}

/// svgtypes' `ViewBox::from_str`: four numbers, each followed by optional
/// white space and one optional comma; then usvg's rectangle of them.
fn view_box(v: &[u8]) -> Option<(f32, f32)> {
    let mut at = 0;
    let mut n = [0f64; 4];
    for slot in &mut n {
        at = skip_space(v, at);
        let (x, next) = number(v, at)?;
        *slot = x;
        at = skip_space(v, next);
        if v.get(at) == Some(&b',') {
            at += 1;
        }
    }
    // what follows the fourth number is not read, as svgtypes does not;
    // here only white space may
    if skip_space(v, at) != v.len() {
        return None;
    }
    let [x, y, w, h] = n;
    if w <= 0.0 || h <= 0.0 {
        return None;
    }
    // tiny-skia's NonZeroRect::from_xywh: right and bottom, finite and past
    // left and top, and its width and height are what they subtract to
    let (x, y, w, h) = (x as f32, y as f32, w as f32, h as f32);
    let (r, b) = (w + x, h + y);
    if !(x.is_finite() && y.is_finite() && r.is_finite() && b.is_finite() && x < r && y < b) {
        return None;
    }
    let (vw, vh) = (r - x, b - y);
    (vw.is_finite() && vh.is_finite()).then_some((vw, vh))
}

impl RootAttrs<'_> {
    /// usvg's `resolve_svg_size`, then the library's rounding.
    fn size(&self) -> Option<(u32, u32)> {
        let w = match self.width {
            Some(v) => Some(length(v)?),
            None => None,
        };
        let h = match self.height {
            Some(v) => Some(length(v)?),
            None => None,
        };
        let vb = match self.view_box {
            Some(v) => Some(view_box(v)?),
            None => None,
        };
        let (fw, fh) = match (w, h, vb) {
            (Some(w), Some(h), _) => (to_px(w.0, w.1), to_px(h.0, h.1)),
            (Some(w), None, Some((vw, vh))) => {
                let w = to_px(w.0, w.1);
                (w, vh * w / vw)
            }
            (None, Some(h), Some((vw, vh))) => {
                let h = to_px(h.0, h.1);
                (vw * h / vh, h)
            }
            // both sides 100 % of the viewBox
            (None, None, Some((vw, vh))) => (vw * (100.0f32 / 100.0), vh * (100.0f32 / 100.0)),
            // a side with no viewBox to take it from: a default size
            _ => return None,
        };
        // usvg's Size::from_wh: both finite and above zero
        if !(fw.is_finite() && fh.is_finite() && fw > 0.0 && fh > 0.0) {
            return None;
        }
        let (rw, rh) = (fw.round().max(1.0), fh.round().max(1.0));
        if !(rw < MAX_SIDE && rh < MAX_SIDE) {
            return None;
        }
        Some((rw as u32, rh as u32))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exif_orientation_reads_both_byte_orders() {
        // II: one entry, tag 0x112, SHORT, count 1, value 6
        let le = [b'I', b'I', 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0];
        assert_eq!(exif_orientation(&le), 6);
        let mut with = b"Exif\0\0".to_vec();
        with.extend_from_slice(&le);
        assert_eq!(exif_orientation(&with), 6);
        let be = [b'M', b'M', 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 8, 0, 0];
        assert_eq!(exif_orientation(&be), 8);
        // out of range, cut short, another tag: as stored
        let mut bad = le;
        bad[18] = 9;
        assert_eq!(exif_orientation(&bad), 1);
        assert_eq!(exif_orientation(&le[..20]), 1);
        let mut other = le;
        other[10] = 0x13;
        assert_eq!(exif_orientation(&other), 1);
    }

    #[test]
    fn svg_size_reads_the_root() {
        let ns = "xmlns=\"http://www.w3.org/2000/svg\"";
        let s = |attrs: &str| format!("<svg {ns} {attrs}><rect/></svg>");
        assert_eq!(svg_size(s("width=\"30\" height=\"20\"").as_bytes()), Some((30, 20)));
        assert_eq!(svg_size(s("width=\"460.8pt\" height=\"345.6pt\"").as_bytes()), Some((614, 461)));
        assert_eq!(svg_size(s("viewBox=\"0 0 40 10\"").as_bytes()), Some((40, 10)));
        assert_eq!(svg_size(s("width=\"80\" viewBox=\"0 0 40 10\"").as_bytes()), Some((80, 20)));
        assert_eq!(svg_size(s("width=\"50%\" height=\"20\"").as_bytes()), None);
        assert_eq!(svg_size(s("width=\"2em\" height=\"20\"").as_bytes()), None);
        assert_eq!(svg_size(s("width=\"30\"").as_bytes()), None);
        assert_eq!(svg_size(b"<html/>"), None);
        assert_eq!(svg_size_of_prefix(b"<?xml version=\"1.0\"?>\n<svg width=\"3"), SvgSize::Truncated);
        assert_eq!(svg_size_of_prefix(b"<!DOCTYPE svg [ <!ENTITY a \"1\"> ]><svg/>"), SvgSize::Unknown);
    }
}
