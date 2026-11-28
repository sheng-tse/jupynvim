//! Decoding to RGBA8 with straight alpha: still images in one piece, animated
//! ones as composited frames one at a time (the peak is one frame plus the
//! decoder's own canvas), and SVG rendered at the size it is shown, in a
//! process of its own (see [`super::isolate`]).

use std::io::Cursor;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use image::{AnimationDecoder, DynamicImage, ImageDecoder, ImageFormat, ImageReader};

use super::big;
use super::fonts;
use super::icc::Icc;
use super::isolate::{self, Reply, Task};
use super::probe::{self, Info};
use super::svg_limits;
use super::wire::*;
use crate::runtime::jobs::{JobCx, JobErr};

/// The most pixels of one image (64 million, 256 MB as RGBA).
pub const MAX_PIXELS: u64 = 64_000_000;
/// The most bytes the decoders may allocate for one image.
pub const MAX_ALLOC: u64 = 768 << 20;
/// A browser plays a frame that asks for less than this many milliseconds,
/// that is 10 ms or less, for [`DEFAULT_DELAY_MS`]: Chromium and Firefox
/// change a delay of at most 10 ms, WebKit one under 11 ms, in every
/// animated format. GIF delays come in hundredths of a second (1 becomes
/// 100 ms, 2 stays 20 ms); WebP and APNG ones in milliseconds, so a 60 fps
/// animation (16 or 17 ms) plays at its own rate.
pub const MIN_DELAY_MS: u32 = 11;
pub const DEFAULT_DELAY_MS: u32 = 100;

/// An RGBA8 picture with straight alpha.
pub struct Rgba {
    pub w: u32,
    pub h: u32,
    pub data: Vec<u8>,
    /// Some pixel is not fully opaque.
    pub has_alpha: bool,
}

pub struct Frame {
    pub rgba: Rgba,
    pub delay_ms: u32,
}

pub fn check_size(w: u32, h: u32) -> Result<(), JobErr> {
    if w == 0 || h == 0 {
        return err("the image has no pixels");
    }
    if w as u64 * h as u64 > MAX_PIXELS {
        return err(format!("the image is too large: {w}x{h} pixels (the limit is {MAX_PIXELS} pixels)"));
    }
    Ok(())
}

/// Whether any alpha byte is below 255, stopping at the first block that has one.
pub fn any_transparent(rgba: &[u8]) -> bool {
    for block in rgba.chunks(4096) {
        let mut m = 255u8;
        for px in block.chunks_exact(4) {
            m &= px[3];
        }
        if m != 255 {
            return true;
        }
    }
    false
}

fn limits() -> image::Limits {
    let mut l = image::Limits::default();
    l.max_alloc = Some(MAX_ALLOC);
    l.max_image_width = Some(65535);
    l.max_image_height = Some(65535);
    l
}

fn fmt_of(format: u8) -> Result<ImageFormat, JobErr> {
    Ok(match format {
        FMT_PNG => ImageFormat::Png,
        FMT_JPEG => ImageFormat::Jpeg,
        FMT_GIF => ImageFormat::Gif,
        FMT_WEBP => ImageFormat::WebP,
        FMT_BMP => ImageFormat::Bmp,
        _ => return err("this format has no raster decoder"),
    })
}

fn into_rgba(img: DynamicImage) -> Rgba {
    let (w, h) = (img.width(), img.height());
    let color_alpha = img.color().has_alpha();
    let data = match img {
        DynamicImage::ImageRgba8(b) => b.into_raw(),
        other => other.into_rgba8().into_raw(),
    };
    let has_alpha = color_alpha && any_transparent(&data);
    Rgba { w, h, data, has_alpha }
}

/// A still image (the first frame of an animation), orientation applied and
/// converted to sRGB when it embeds an ICC profile. An APNG whose default
/// image is not part of its animation shows its first animation frame, as
/// browsers do; should that frame not decode, the default image.
pub fn decode_static(bytes: &[u8], info: &Info) -> Result<Rgba, JobErr> {
    check_size(info.w, info.h)?;
    if info.format == FMT_PNG && info.hidden_default {
        if let Some(Ok(f)) = frames(bytes, info).ok().and_then(|mut fr| fr.next()) {
            let buf = image::RgbaImage::from_raw(f.rgba.w, f.rgba.h, f.rgba.data);
            if let Some(buf) = buf {
                let mut img = DynamicImage::ImageRgba8(buf);
                img.apply_orientation(info.orient);
                return Ok(into_rgba(img));
            }
        }
    }
    let bad = |e: image::ImageError| JobErr::Err(format!("could not decode the image: {e}"));
    let mut dec = ImageReader::with_format(Cursor::new(bytes), fmt_of(info.format)?).into_decoder().map_err(bad)?;
    // the limits of ImageReader::decode: the image's own buffer counts
    let mut l = limits();
    l.reserve(dec.total_bytes()).map_err(bad)?;
    dec.set_limits(l).map_err(bad)?;
    let icc = dec.icc_profile().ok().flatten().and_then(|p| Icc::new(&p));
    let mut img = DynamicImage::from_decoder(dec).map_err(bad)?;
    check_size(img.width(), img.height())?;
    img.apply_orientation(info.orient);
    let mut rgba = into_rgba(img);
    if let Some(icc) = icc {
        icc.apply(&mut rgba.data);
    }
    Ok(rgba)
}

/// A PNG or a JPEG past [`MAX_PIXELS`] (at most [`big::MAX_BIG_PIXELS`]), shown at `dw x dh`: read in a process
/// of its own at about twice that size ([`big`]), the orientation applied and converted to sRGB when it embeds
/// a profile, as [`decode_static`] does. `after` is what the job still has to do with the pixels, within its
/// time.
pub fn decode_big(bytes: &[u8], info: &Info, dw: u32, dh: u32, after: Duration, cx: &JobCx) -> Result<Rgba, JobErr> {
    if info.w as u64 * info.h as u64 > big::MAX_BIG_PIXELS {
        return Err(big::too_large(info.w, info.h));
    }
    check_size(dw, dh)?;
    let plan = big::plan(info, dw, dh);
    let deadline = Instant::now() + isolate::MAX_TIME.saturating_sub(after);
    let len = plan.w as usize * plan.h as usize * 4;
    let a = isolate::run(cx, Task::Big, deadline, len, |out| {
        let alpha = big::reduce(bytes, info, &plan, out)?;
        Ok(Reply { w: plan.w, h: plan.h, alpha })
    })?;
    // the profile is in the header, which a decoder reads without the picture
    let icc = fmt_of(info.format)
        .ok()
        .and_then(|f| ImageReader::with_format(Cursor::new(bytes), f).into_decoder().ok())
        .and_then(|mut d| d.icc_profile().ok().flatten())
        .and_then(|p| Icc::new(&p));
    let mut rgba = big::picture(info, a.reply.w, a.reply.h, a.pixels, a.reply.alpha)?;
    if let Some(icc) = icc {
        icc.apply(&mut rgba.data);
    }
    Ok(rgba)
}

/// Composited frames of a GIF, an animated WebP or an APNG, one at a time.
/// A frame that cannot be decoded after at least one good one ends the
/// animation there, as browsers play the complete frames of a damaged file
/// (a GIF without its trailer, or with padding after the last frame); a
/// first frame that cannot be decoded is an error.
pub struct Frames<'a> {
    inner: image::Frames<'a>,
    good: u32,
    ended: bool,
    icc: Option<Icc>,
}

fn icc_of(d: &mut impl ImageDecoder) -> Option<Icc> {
    d.icc_profile().ok().flatten().and_then(|p| Icc::new(&p))
}

pub fn frames<'a>(bytes: &'a [u8], info: &Info) -> Result<Frames<'a>, JobErr> {
    check_size(info.w, info.h)?;
    let cur = Cursor::new(bytes);
    let bad = |e: image::ImageError| JobErr::Err(format!("could not decode the animation: {e}"));
    let (inner, icc) = match info.format {
        FMT_GIF => {
            let mut d = image::codecs::gif::GifDecoder::new(cur).map_err(bad)?;
            d.set_limits(limits()).map_err(bad)?;
            let icc = icc_of(&mut d);
            (d.into_frames(), icc)
        }
        FMT_WEBP => {
            let mut d = image::codecs::webp::WebPDecoder::new(cur).map_err(bad)?;
            d.set_limits(limits()).map_err(bad)?;
            let icc = icc_of(&mut d);
            (d.into_frames(), icc)
        }
        FMT_PNG => {
            let mut d = image::codecs::png::PngDecoder::new(cur).map_err(bad)?;
            let icc = icc_of(&mut d);
            (d.apng().map_err(bad)?.into_frames(), icc)
        }
        _ => return err("this format has no animation"),
    };
    Ok(Frames { inner, good: 0, ended: false, icc })
}

/// A frame's delay as browsers play it: whole milliseconds (an APNG's
/// fraction of a second truncated, as Chromium and Firefox do), and 10 ms
/// or less taken as 100 ms.
pub fn delay_ms(numer: u32, denom: u32) -> u32 {
    let ms = numer.checked_div(denom).unwrap_or(0);
    if ms < MIN_DELAY_MS {
        DEFAULT_DELAY_MS
    } else {
        ms
    }
}

impl Iterator for Frames<'_> {
    type Item = Result<Frame, JobErr>;
    fn next(&mut self) -> Option<Self::Item> {
        if self.ended {
            return None;
        }
        let f = match self.inner.next()? {
            Ok(f) => f,
            Err(_) if self.good > 0 => {
                self.ended = true;
                return None;
            }
            Err(e) => return Some(err(format!("could not decode a frame: {e}"))),
        };
        self.good += 1;
        let (n, d) = f.delay().numer_denom_ms();
        let delay_ms = delay_ms(n, d);
        let buf = f.into_buffer();
        let (w, h) = (buf.width(), buf.height());
        let mut data = buf.into_raw();
        if let Some(icc) = &self.icc {
            icc.apply(&mut data);
        }
        let has_alpha = any_transparent(&data);
        Some(Ok(Frame { rgba: Rgba { w, h, data, has_alpha }, delay_ms }))
    }
}

// ----------------------------------------------------------------- svg

/// The first bytes of gzip, an `.svgz` file.
const GZIP_MAGIC: [u8; 2] = [0x1f, 0x8b];
/// The most bytes of SVG pictures embedded in one SVG (data URIs of
/// `image/svg+xml`, counted together over the whole tree of nested pictures):
/// past it further ones are left out of the drawing.
pub const MAX_NESTED_SVG_BYTES: u64 = 16 << 20;
/// The most bytes of SVG source a drawing starts from (256 MiB): the parsed
/// tree takes a multiple of it.
pub const MAX_SVG_SOURCE: usize = 256 << 20;

/// Data that the default resolver would parse as an SVG: its mime type, or a
/// plain-text one whose bytes are not a raster picture.
fn is_nested_svg(mime: &str, data: &[u8]) -> bool {
    match mime {
        "image/svg+xml" => true,
        "text/plain" => !matches!(probe::sniff(data), Some(FMT_PNG | FMT_JPEG | FMT_GIF | FMT_WEBP)),
        _ => false,
    }
}

/// The colour scheme an SVG is drawn in: see [`render_svg`].
pub use resvg::usvg::ColorScheme;

fn svg_options(has_text: bool, scheme: ColorScheme) -> resvg::usvg::Options<'static> {
    // Embedded pictures (data: URIs) only: no href names a file or a URL.
    // SVG pictures inside the SVG, at any depth, share one budget of bytes.
    let nested = Arc::new(AtomicU64::new(0));
    let inner = resvg::usvg::ImageHrefResolver::default_data_resolver();
    let resolver = resvg::usvg::ImageHrefResolver {
        resolve_data: Box::new(move |mime, data, opts| {
            if is_nested_svg(mime, &data) {
                let before = nested.fetch_add(data.len() as u64, Ordering::Relaxed);
                if before.saturating_add(data.len() as u64) > MAX_NESTED_SVG_BYTES {
                    return None;
                }
            }
            inner(mime, data, opts)
        }),
        resolve_string: Box::new(|_, _| None),
    };
    let mut opt = resvg::usvg::Options {
        image_href_resolver: resolver,
        resources_dir: None,
        // what a browser takes for a text or a picture that names no size
        font_size: 16.0,
        default_size: resvg::usvg::Size::from_wh(300.0, 150.0).expect("a valid size"),
        color_scheme: scheme,
        ..Default::default()
    };
    if has_text {
        // family names and generic keywords are read as CSS reads them (see fonts::selector)
        fonts::current().apply(&mut opt);
    }
    opt
}

/// Whether these bytes can hold text at all, at any depth. Nothing in XML
/// hides the name of an element, so without the word there is no `text`
/// element, whatever its prefix (ElementTree writes `<ns0:text>`), no
/// `foreignObject`, and without `image` or `feImage` no picture of its own,
/// whose `data:` URL can be hidden (`DATA:`, `&#100;ata:`) and whose bytes are
/// in base64. Anything else may hold text, and a wrong no would lose it
/// without a word.
fn can_hold_text(b: &[u8]) -> bool {
    [&b"text"[..], b"mage", b"oreignObject"].iter().any(|word| memchr::memmem::find(b, word).is_some())
}

/// What a process of its own must find settled: whatever is set up once for
/// all threads could be half way on another thread when the worker forks.
/// Says whether the job needs the system fonts.
fn before_a_job(bytes: &[u8]) -> Result<bool, JobErr> {
    super::budget::install();
    if bytes.len() > MAX_SVG_SOURCE {
        return err(format!(
            "the SVG is too large: {} MB (the limit is {} MB)",
            bytes.len() >> 20,
            MAX_SVG_SOURCE >> 20
        ));
    }
    let text = can_hold_text(bytes);
    if text {
        // loaded once here, and every child starts with it
        fonts::system();
    }
    Ok(text)
}

/// The parsed tree and the heap it holds.
fn svg_tree_sized(bytes: &[u8], text: bool, scheme: ColorScheme) -> Result<(resvg::usvg::Tree, u64), JobErr> {
    let before = super::budget::heap_net();
    let tree = svg_tree(bytes, text, scheme)?;
    Ok((tree, (super::budget::heap_net() - before).max(0) as u64))
}

fn svg_tree(bytes: &[u8], text: bool, scheme: ColorScheme) -> Result<resvg::usvg::Tree, JobErr> {
    if bytes.starts_with(&GZIP_MAGIC) {
        return err("could not read the SVG: compressed SVG files are not supported");
    }
    let opt = svg_options(text, scheme);
    match resvg::usvg::Tree::from_data(bytes, &opt) {
        Ok(t) => Ok(t),
        Err(e) => err(format!("could not read the SVG: {e}")),
    }
}

/// The size of an SVG in pixels at 96 dpi, which no colour scheme changes:
/// CSS does not size the root.
pub fn svg_size(bytes: &[u8], cx: &JobCx) -> Result<(u32, u32), JobErr> {
    let deadline = Instant::now() + isolate::MAX_TIME;
    let text = before_a_job(bytes)?;
    let a = isolate::run(cx, Task::Read, deadline, 0, |_| {
        let t = svg_tree(bytes, text, ColorScheme::Light)?;
        let s = t.size();
        let (w, h) = (s.width().round().max(1.0), s.height().round().max(1.0));
        if !(w < 1e6 && h < 1e6) {
            return err("the SVG has an absurd size");
        }
        Ok(Reply { w: w as u32, h: h as u32, alpha: false })
    })?;
    Ok((a.reply.w, a.reply.h))
}

/// Render an SVG at `dw` x `dh` pixels (vector scaling, not a resize), in
/// the colour scheme `scheme`, as a browser whose `prefers-color-scheme` it
/// is. `after` is what the job still has to do with the pixels, within its time.
pub fn render_svg(bytes: &[u8], dw: u32, dh: u32, scheme: ColorScheme, after: Duration, cx: &JobCx) -> Result<Rgba, JobErr> {
    render_svg_noted(bytes, dw, dh, scheme, after, cx).map(|(rgba, _)| rgba)
}

/// [`render_svg`] and what the drawing learned: the packs the characters no face has would need (bits of
/// [`super::scripts`]) and [`super::scripts::FLAG_HTML_BEYOND`] when the HTML of a `foreignObject` held what
/// the layout does not model. On a Mac a drawing whose text met characters the system's cascade
/// ([`super::cascade`]) knows a face for that the first pass did not use is drawn once more with it.
pub fn render_svg_noted(bytes: &[u8], dw: u32, dh: u32, scheme: ColorScheme, after: Duration, cx: &JobCx) -> Result<(Rgba, u32), JobErr> {
    check_size(dw, dh)?;
    let deadline = Instant::now() + isolate::MAX_TIME.saturating_sub(after);
    let text = before_a_job(bytes)?;
    let len = dw as usize * dh as usize * 4;
    let mut a = isolate::run(cx, Task::Draw, deadline, len, |out| draw_svg(bytes, text, scheme, dw, dh, out))?;
    // CoreText runs here, in the worker, and never in the process of the drawing
    if text && !a.pairs.is_empty() && super::cascade::resolve(&a.pairs) {
        a = isolate::run(cx, Task::Draw, deadline, len, |out| draw_svg(bytes, text, scheme, dw, dh, out))?;
    }
    Ok((Rgba { w: dw, h: dh, data: a.pixels, has_alpha: a.reply.alpha }, a.missing))
}

/// Draw into `out`, zeroed, `dw` x `dh` RGBA pixels with straight alpha.
fn draw_svg(bytes: &[u8], text: bool, scheme: ColorScheme, dw: u32, dh: u32, out: &mut [u8]) -> Result<Reply, JobErr> {
    let (tree, tree_bytes) = svg_tree_sized(bytes, text, scheme)?;
    let s = tree.size();
    let t = resvg::tiny_skia::Transform::from_scale(dw as f32 / s.width(), dh as f32 / s.height());
    // what resvg would hold and touch, as far as that is known, is refused before anything is drawn
    svg_limits::check_with(&tree, t, dw, dh, tree_bytes)?;
    let Some(mut pm) = resvg::tiny_skia::PixmapMut::from_bytes(out, dw, dh) else {
        return err("cannot make a pixmap of this size");
    };
    resvg::render(&tree, t, &mut pm);
    // tiny-skia holds premultiplied pixels; the canvas wants straight alpha
    let mut has_alpha = false;
    for px in out.chunks_exact_mut(4) {
        let a = px[3] as u32;
        if a == 255 {
            continue;
        }
        has_alpha = true;
        for c in &mut px[..3] {
            *c = (*c as u32 * 255 + a / 2).checked_div(a).unwrap_or(0).min(255) as u8;
        }
    }
    Ok(Reply { w: dw, h: dh, alpha: has_alpha })
}
