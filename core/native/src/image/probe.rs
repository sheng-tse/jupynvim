//! Looking at an image without decoding it: the format by its first bytes,
//! base64 text as the notebook files hold it, and the header of each format
//! (size, orientation, frame count, loops). The header readers are the crate
//! `core/imghead`'s; all of them work in place on the bytes and never
//! allocate more than a few small values, so a PROBE of a 5 MB PNG costs the
//! hash and a few reads.

use std::borrow::Cow;

use base64::engine::general_purpose::{GeneralPurpose, GeneralPurposeConfig};
use base64::engine::DecodePaddingMode;
use base64::Engine;
use image::metadata::Orientation;

use super::wire::*;
use crate::runtime::jobs::JobErr;

/// Base64 as notebooks have it: padding optional, stray trailing bits allowed.
pub const B64: GeneralPurpose = GeneralPurpose::new(
    &base64::alphabet::STANDARD,
    GeneralPurposeConfig::new()
        .with_decode_padding_mode(DecodePaddingMode::Indifferent)
        .with_decode_allow_trailing_bits(true),
);

/// What the header of an image says (`imghead::Info` with its orientation as
/// the image crate's).
#[derive(Debug, Clone, Copy)]
pub struct Info {
    pub format: u8,
    /// Size as displayed: the orientation already applied.
    pub w: u32,
    pub h: u32,
    pub orient: Orientation,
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

impl From<imghead::Info> for Info {
    fn from(i: imghead::Info) -> Self {
        Info {
            format: i.format,
            w: i.w,
            h: i.h,
            orient: Orientation::from_exif(i.orient).unwrap_or(Orientation::NoTransforms),
            frames: i.frames,
            loops: i.loops,
            animated: i.animated,
            hidden_default: i.hidden_default,
        }
    }
}

// The readers live in `core/imghead`, which the backend's open shares: the
// box it announces for an image is the box read here.
pub use imghead::{is_svg_text, sniff, webp_needs_whole, HdrErr};

// The format codes of imghead are the wire's.
const _: () = assert!(
    imghead::FMT_PNG == FMT_PNG
        && imghead::FMT_JPEG == FMT_JPEG
        && imghead::FMT_GIF == FMT_GIF
        && imghead::FMT_WEBP == FMT_WEBP
        && imghead::FMT_BMP == FMT_BMP
        && imghead::FMT_SVG == FMT_SVG
);

/// Standard base64 text with white space dropped, decoded; `max_out` bounds
/// the decoded bytes (the prefix of a long text decodes in whole groups).
pub fn decode_b64(text: &[u8], max_out: Option<usize>) -> Result<Vec<u8>, JobErr> {
    // Characters of the text that count: everything but ASCII white space.
    let clean: Cow<[u8]> = if text.iter().any(|c| c.is_ascii_whitespace()) {
        Cow::Owned(text.iter().copied().filter(|c| !c.is_ascii_whitespace()).collect())
    } else {
        Cow::Borrowed(text)
    };
    let mut t: &[u8] = &clean;
    if let Some(m) = max_out {
        let chars = (m.div_ceil(3) * 4).min(t.len());
        t = &t[..chars - chars % 4];
    }
    // trailing '=' padding followed by nothing else is fine; the engine is lenient about its amount
    match B64.decode(t) {
        Ok(v) => Ok(v),
        Err(e) => err(format!("not base64 image data: {e}")),
    }
}

/// What the input is after the encoding is settled: the bytes of the image
/// (borrowed when raw) and its format.
pub struct Resolved<'a> {
    pub bytes: Cow<'a, [u8]>,
    pub format: u8,
    /// The input was base64 text.
    pub was_b64: bool,
}

fn fmt_from_code(c: u8) -> Option<u8> {
    if (FMT_PNG..=FMT_SVG).contains(&c) {
        Some(c)
    } else {
        None
    }
}

/// Whether `raw` is taken as the image bytes themselves.
fn is_raw(raw: &[u8], enc: u8, mime_fmt: Option<u8>) -> bool {
    match enc {
        ENC_RAW => true,
        ENC_B64 => false,
        _ => {
            sniff(raw).is_some()
                || (mime_fmt == Some(FMT_SVG) && raw.iter().find(|c| !c.is_ascii_whitespace()) == Some(&b'<'))
        }
    }
}

const NOT_AN_IMAGE: &str = "not an image: the text is not base64 of a PNG, JPEG, GIF, WebP, BMP or SVG";

/// Settle the encoding and the format of `raw`: enc 1 is raw bytes, enc 2 is
/// base64, enc 0 takes known magic bytes as raw and anything else as base64
/// whose decoded bytes must carry known magic. The mime code names the
/// format only when the bytes do not (and never for base64 text of enc 0).
pub fn resolve<'a>(raw: &'a [u8], enc: u8, mime: u8) -> Result<Resolved<'a>, JobErr> {
    let mime_fmt = fmt_from_code(mime);
    if is_raw(raw, enc, mime_fmt) {
        let Some(format) = sniff(raw).or(mime_fmt) else {
            return err("not an image: the bytes carry no PNG, JPEG, GIF, WebP, BMP or SVG signature");
        };
        return Ok(Resolved { bytes: Cow::Borrowed(raw), format, was_b64: false });
    }
    let bytes = decode_b64(raw, None)?;
    let format = match (sniff(&bytes), mime_fmt) {
        (Some(f), _) => f,
        (None, Some(f)) if enc == ENC_B64 => f,
        _ => return err(NOT_AN_IMAGE),
    };
    Ok(Resolved { bytes: Cow::Owned(bytes), format, was_b64: true })
}

/// As [`resolve`] for a header read: base64 text is decoded only as far as
/// the header needs (`want` bytes first), so a PROBE of a long base64 string
/// stays short. Returns the bytes and whether they are the whole image.
pub fn resolve_prefix<'a>(raw: &'a [u8], enc: u8, mime: u8, want: usize) -> Result<(Resolved<'a>, bool), JobErr> {
    let mime_fmt = fmt_from_code(mime);
    // enough characters for `want` decoded bytes, plus room for white space
    let take = (want.div_ceil(3) * 4 + want / 38 + 16).min(raw.len());
    if is_raw(raw, enc, mime_fmt) || take >= raw.len() {
        return Ok((resolve(raw, enc, mime)?, true));
    }
    let head = decode_b64(&raw[..take], Some(want))?;
    let format = match (sniff(&head), mime_fmt) {
        (Some(f), _) => f,
        (None, Some(f)) if enc == ENC_B64 => f,
        _ => return err(NOT_AN_IMAGE),
    };
    Ok((Resolved { bytes: Cow::Owned(head), format, was_b64: true }, false))
}

pub(crate) fn swaps_axes(o: Orientation) -> bool {
    matches!(o, Orientation::Rotate90 | Orientation::Rotate270 | Orientation::Rotate90FlipH | Orientation::Rotate270FlipH)
}

/// Read the header of `b` as `format`.
pub fn header(b: &[u8], format: u8) -> Result<Info, HdrErr> {
    imghead::header(b, format).map(Info::from)
}
