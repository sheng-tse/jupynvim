//! Pictures past 64 million pixels: a PNG or a JPEG that a camera, a scanner or a
//! plotting library makes is shown at the size it is drawn at, so it never needs
//! to be held at the size it has. The picture is read in a process of its own
//! ([`super::isolate`], task [`Task::Big`]): its heap ends at a fixed bound
//! and its clock at the job's, as for an SVG.
//!
//! The picture is reduced while it is read, by the factor `k` that leaves it at
//! least twice as large as the size it is shown at (`k = max(1, floor(r / 2))` for
//! `r` the smaller of its two ratios to the displayed size): a PNG by averaging
//! boxes of `k x k` pixels as its rows come out of the decoder, a JPEG first by
//! the decoder's own DCT scaling (1/2, 1/4 or 1/8, which costs less than decoding
//! it whole) and then by the same boxes. What is left is at most about twice the
//! displayed size and is drawn to it like any picture ([`super::resize::Scaler`]).
//!
//! The average of a box is taken over premultiplied colours, so a transparent
//! pixel weighs nothing in the colour of its box, and the alpha is the mean
//! alpha. A PNG that is not interlaced keeps only the sums of the band of rows
//! it is in; an interlaced one (Adam7) brings its pixels in passes that cover the
//! whole picture each, so it holds the sums of every box, which is the reduced
//! picture at 16 bytes a pixel.

use std::io::Cursor;

use super::decode::{Rgba, MAX_PIXELS};
use super::probe::Info;
use super::wire::*;
use crate::runtime::jobs::JobErr;

/// The most pixels a picture of this kind may have: past it the error line names this limit.
pub const MAX_BIG_PIXELS: u64 = 1 << 30;
/// The heap a PNG reduction may use in its process, on top of the source it reads in place:
/// the sums of the box rows (or, for an interlaced PNG, of every box of the reduced picture).
pub const PNG_HEAP: usize = 128 << 20;
/// The largest factor of a reduction: the sums of a box of `k x k` pixels of 8 bits stay in 32 bits.
const MAX_K: u32 = 4096;

/// Whether the picture is one this module reads: a PNG or a JPEG past the limit of an ordinary picture.
pub fn wanted(info: &Info) -> bool {
    matches!(info.format, FMT_PNG | FMT_JPEG) && info.w as u64 * info.h as u64 > MAX_PIXELS
}

/// The error of a picture past the limit of this module.
pub fn too_large(w: u32, h: u32) -> JobErr {
    JobErr::Err(format!("the image is too large: {w}x{h} pixels (the limit is {MAX_BIG_PIXELS} pixels)"))
}

/// How a picture is reduced, and the size of what is left.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Plan {
    /// A JPEG: the DCT size of the decoder (1, 2, 4 or 8 eighths), else 8.
    pub idct: u32,
    /// The size after the DCT scaling (the whole picture for a PNG).
    pub sw: u32,
    pub sh: u32,
    /// A JPEG: the size the decoder is asked to scale to (it chooses the DCT size from it).
    pub req_w: u32,
    pub req_h: u32,
    /// The box factor applied to that size.
    pub k: u32,
    /// The size of what is left.
    pub w: u32,
    pub h: u32,
}

/// The box factor that leaves a `w x h` picture at least twice `dw x dh`, and the picture's pixels at
/// most [`MAX_PIXELS`]: `max(1, floor(min(w / dw, h / dh) / 2))`.
fn factor(w: u32, h: u32, dw: u32, dh: u32) -> u32 {
    let r = (w as u64 / dw.max(1) as u64).min(h as u64 / dh.max(1) as u64);
    let mut k = ((r / 2) as u32).clamp(1, MAX_K);
    // a display so large that the reduced picture would not fit the limit of an ordinary one
    while (w.div_ceil(k) as u64) * (h.div_ceil(k) as u64) > MAX_PIXELS && k < MAX_K {
        k += 1;
    }
    k
}

/// The scale the JPEG decoder chooses for a request (`choose_idct_size` of jpeg-decoder 0.3: the smallest
/// of 1/8, 1/4, 1/2 and 1 that is at least the request along one axis).
fn jpeg_idct(w: u32, h: u32, rw: u32, rh: u32) -> u32 {
    let scaled = |len: u32, scale: u32| (len * scale - 1) / 8 + 1;
    for scale in [1, 2, 4] {
        if scaled(w, scale) >= rw || scaled(h, scale) >= rh {
            return scale;
        }
    }
    8
}

/// The size of the file's own picture and the size it is shown at, along the file's own axes: the header
/// tells the size after the orientation (the size shown), which turns a quarter turn's axes.
fn file_axes(info: &Info, dw: u32, dh: u32) -> (u32, u32, u32, u32) {
    if super::probe::swaps_axes(info.orient) {
        (info.h, info.w, dh, dw)
    } else {
        (info.w, info.h, dw, dh)
    }
}

/// The reduction of `info` for a picture shown at `dw x dh` (the answer is along the file's own axes:
/// the orientation is applied to what is left, [`picture`]).
pub fn plan(info: &Info, dw: u32, dh: u32) -> Plan {
    let (w, h, dw, dh) = file_axes(info, dw, dh);
    if info.format == FMT_JPEG {
        // the request of the decoder is twice the display, so its scale leaves at least that along one axis
        let (rw, rh) = (dw.saturating_mul(2).clamp(1, w), dh.saturating_mul(2).clamp(1, h));
        let idct = jpeg_idct(w, h, rw, rh);
        let (sw, sh) = ((w * idct).div_ceil(8), (h * idct).div_ceil(8));
        let k = factor(sw, sh, dw, dh);
        Plan { idct, sw, sh, req_w: rw, req_h: rh, k, w: sw.div_ceil(k), h: sh.div_ceil(k) }
    } else {
        let k = factor(w, h, dw, dh);
        Plan { idct: 8, sw: w, sh: h, req_w: w, req_h: h, k, w: w.div_ceil(k), h: h.div_ceil(k) }
    }
}

/// Read the picture at the size of `plan` into `out` (`plan.w * plan.h * 4` bytes, straight alpha); true
/// when some pixel is not fully opaque. This is the body of the process the picture is read in.
pub fn reduce(bytes: &[u8], info: &Info, plan: &Plan, out: &mut [u8]) -> Result<bool, JobErr> {
    if info.format == FMT_JPEG {
        reduce_jpeg(bytes, plan, out)
    } else {
        super::budget::limit(PNG_HEAP);
        reduce_png(bytes, plan.k, out)
    }
}

// -------------------------------------------------------------------- PNG

fn png_error(e: png::DecodingError) -> JobErr {
    JobErr::Err(format!("could not decode the image: {e}"))
}

/// `v / 255` rounded, for `v` up to 65535.
#[inline(always)]
fn div255(v: u32) -> u32 {
    let v = v + 128;
    (v + (v >> 8)) >> 8
}

/// The channels of a pixel of the decoded rows.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Gray,
    GrayAlpha,
    Rgb,
    Rgba,
}

impl Kind {
    fn channels(self) -> usize {
        match self {
            Kind::Gray => 1,
            Kind::GrayAlpha => 2,
            Kind::Rgb => 3,
            Kind::Rgba => 4,
        }
    }

    /// A pixel as sums add it: premultiplied colour and alpha.
    #[inline(always)]
    fn pixel(self, p: &[u8]) -> [u32; 4] {
        match self {
            Kind::Gray => [p[0] as u32, p[0] as u32, p[0] as u32, 255],
            Kind::GrayAlpha => {
                let a = p[1] as u32;
                let g = div255(p[0] as u32 * a);
                [g, g, g, a]
            }
            Kind::Rgb => [p[0] as u32, p[1] as u32, p[2] as u32, 255],
            Kind::Rgba => {
                let a = p[3] as u32;
                [div255(p[0] as u32 * a), div255(p[1] as u32 * a), div255(p[2] as u32 * a), a]
            }
        }
    }
}

/// The straight RGBA of a box of `n` pixels whose premultiplied sums are `s`.
#[inline(always)]
fn box_pixel(s: [u32; 4], n: u32) -> [u8; 4] {
    let n = n as u64;
    let a = s[3] as u64;
    if a == 0 {
        return [0, 0, 0, 0];
    }
    let c = |v: u32| (((v as u64 * 255 + a / 2) / a).min(255)) as u8;
    [c(s[0]), c(s[1]), c(s[2]), ((a + n / 2) / n).min(255) as u8]
}

/// Adds the `n` pixels of `p` (one row, `kind`) to `acc`, which has the sums of the boxes of the row.
fn add_row(p: &[u8], kind: Kind, w: u32, k: u32, acc: &mut [[u32; 4]]) {
    let ch = kind.channels();
    let k = k as usize;
    for (bx, chunk) in p[..w as usize * ch].chunks(k * ch).enumerate() {
        let mut s = [0u32; 4];
        match kind {
            // an opaque picture: plain sums, no weights
            Kind::Gray => {
                let mut g = 0u32;
                for px in chunk.iter() {
                    g += *px as u32;
                }
                s = [g, g, g, 255 * (chunk.len() as u32)];
            }
            Kind::Rgb => {
                for px in chunk.chunks_exact(3) {
                    s[0] += px[0] as u32;
                    s[1] += px[1] as u32;
                    s[2] += px[2] as u32;
                }
                s[3] = 255 * (chunk.len() / 3) as u32;
            }
            _ => {
                for px in chunk.chunks_exact(ch) {
                    let q = kind.pixel(px);
                    for i in 0..4 {
                        s[i] += q[i];
                    }
                }
            }
        }
        let a = &mut acc[bx];
        for i in 0..4 {
            a[i] += s[i];
        }
    }
}

/// The adam7 passes: x0, dx, y0, dy.
const ADAM7: [(u32, u32, u32, u32); 7] = [(0, 8, 0, 8), (4, 8, 0, 8), (0, 4, 4, 8), (2, 4, 0, 4), (0, 2, 2, 4), (1, 2, 0, 2), (0, 1, 1, 2)];

/// The picture of `bytes` at `1 / k` of its size.
pub fn reduce_png(bytes: &[u8], k: u32, out: &mut [u8]) -> Result<bool, JobErr> {
    let mut dec = png::Decoder::new(Cursor::new(bytes));
    // what the image crate reads: palettes and small depths expanded, 16 bits to 8
    dec.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut rd = dec.read_info().map_err(png_error)?;
    let (w, h, interlaced) = {
        let i = rd.info();
        (i.width, i.height, i.interlaced)
    };
    let (color, depth) = rd.output_color_type();
    let kind = match (color, depth) {
        (png::ColorType::Grayscale, png::BitDepth::Eight) => Kind::Gray,
        (png::ColorType::GrayscaleAlpha, png::BitDepth::Eight) => Kind::GrayAlpha,
        (png::ColorType::Rgb, png::BitDepth::Eight) => Kind::Rgb,
        (png::ColorType::Rgba, png::BitDepth::Eight) => Kind::Rgba,
        _ => return err("could not decode the image: an unexpected pixel format"),
    };
    let (tw, th) = (w.div_ceil(k), h.div_ceil(k));
    if out.len() < tw as usize * th as usize * 4 {
        return err("could not decode the image: its size changed");
    }
    // the pixels of the box at (bx, by)
    let count = |bx: u32, by: u32| (k.min(w - bx * k)) * (k.min(h - by * k));
    let mut alpha = false;
    let mut put = |bx: u32, by: u32, s: [u32; 4]| {
        let px = box_pixel(s, count(bx, by));
        alpha |= px[3] != 255;
        let at = (by as usize * tw as usize + bx as usize) * 4;
        out[at..at + 4].copy_from_slice(&px);
    };
    if !interlaced {
        let mut acc = vec![[0u32; 4]; tw as usize];
        let mut band = 0u32;
        let mut y = 0u32;
        while let Some(row) = rd.next_row().map_err(png_error)? {
            if y >= h {
                break;
            }
            let by = y / k;
            if by != band {
                for (bx, s) in acc.iter().enumerate() {
                    put(bx as u32, band, *s);
                }
                acc.fill([0; 4]);
                band = by;
            }
            add_row(row.data(), kind, w, k, &mut acc);
            y += 1;
        }
        if y != h {
            return err("could not decode the image: the image data ends early");
        }
        for (bx, s) in acc.iter().enumerate() {
            put(bx as u32, band, *s);
        }
    } else {
        let mut acc = Vec::new();
        acc.try_reserve_exact(tw as usize * th as usize).map_err(|_| JobErr::Err("the image needs too much memory to decode".into()))?;
        acc.resize(tw as usize * th as usize, [0u32; 4]);
        // the box of each column, so no pixel of a pass divides
        let bx_of: Vec<u32> = (0..w).map(|x| x / k).collect();
        let ch = kind.channels();
        let (mut pass, mut line) = (0usize, 0u32);
        let mut rows = 0u64;
        while let Some(row) = rd.next_interlaced_row().map_err(png_error)? {
            // the passes come in order, each its lines in order; a pass with no pixels has no rows
            let (x0, dx, y0, dy) = loop {
                let Some(&(x0, dx, y0, dy)) = ADAM7.get(pass) else {
                    return err("could not decode the image: more rows than the image has");
                };
                if x0 < w && y0 < h && line < (h - y0).div_ceil(dy) {
                    break (x0, dx, y0, dy);
                }
                pass += 1;
                line = 0;
            };
            let n = (w - x0).div_ceil(dx) as usize;
            let data = row.data();
            if data.len() != n * ch {
                return err("could not decode the image: a row of an interlaced image has the wrong length");
            }
            let y = y0 + line * dy;
            let base = (y / k) as usize * tw as usize;
            for (i, px) in data.chunks_exact(ch).enumerate() {
                let x = x0 + i as u32 * dx;
                let q = kind.pixel(px);
                let a = &mut acc[base + bx_of[x as usize] as usize];
                for j in 0..4 {
                    a[j] += q[j];
                }
            }
            line += 1;
            rows += 1;
        }
        let want: u64 = ADAM7.iter().map(|&(x0, _, y0, dy)| if x0 < w && y0 < h { (h - y0).div_ceil(dy) as u64 } else { 0 }).sum();
        if rows != want {
            return err("could not decode the image: the image data ends early");
        }
        for by in 0..th {
            for bx in 0..tw {
                put(bx, by, acc[by as usize * tw as usize + bx as usize]);
            }
        }
    }
    Ok(alpha)
}

// ------------------------------------------------------------------- JPEG

/// The sums of `k x k` boxes of an opaque picture of `sw x sh` pixels, `rgb` reading a pixel.
fn reduce_opaque(px: &[u8], sw: u32, sh: u32, ch: usize, k: u32, out: &mut [u8], rgb: impl Fn(&[u8]) -> [u32; 3]) {
    let (tw, th) = (sw.div_ceil(k) as usize, sh.div_ceil(k) as usize);
    let (sw, k) = (sw as usize, k as usize);
    for by in 0..th {
        let ys = by * k..(by * k + k).min(sh as usize);
        let mut acc = vec![[0u32; 3]; tw];
        for y in ys.clone() {
            let row = &px[y * sw * ch..(y + 1) * sw * ch];
            for (bx, chunk) in row.chunks(k * ch).enumerate() {
                let a = &mut acc[bx];
                for p in chunk.chunks_exact(ch) {
                    let c = rgb(p);
                    a[0] += c[0];
                    a[1] += c[1];
                    a[2] += c[2];
                }
            }
        }
        for (bx, a) in acc.iter().enumerate() {
            let n = (k.min(sw - bx * k) * ys.len()) as u32;
            let at = (by * tw + bx) * 4;
            for i in 0..3 {
                out[at + i] = ((a[i] + n / 2) / n) as u8;
            }
            out[at + 3] = 255;
        }
    }
}

fn reduce_jpeg(bytes: &[u8], plan: &Plan, out: &mut [u8]) -> Result<bool, JobErr> {
    let bad = |e: jpeg_decoder::Error| JobErr::Err(format!("could not decode the image: {e}"));
    let mut dec = jpeg_decoder::Decoder::new(Cursor::new(bytes));
    dec.read_info().map_err(bad)?;
    dec.scale(plan.req_w.min(u16::MAX as u32) as u16, plan.req_h.min(u16::MAX as u32) as u16).map_err(bad)?;
    let px = dec.decode().map_err(bad)?;
    let info = dec.info().ok_or_else(|| JobErr::Err("could not decode the image: no picture".into()))?;
    let (sw, sh) = (info.width as u32, info.height as u32);
    if (sw, sh) != (plan.sw, plan.sh) {
        return err("could not decode the image: its size changed");
    }
    let k = plan.k;
    match info.pixel_format {
        jpeg_decoder::PixelFormat::L8 => reduce_opaque(&px, sw, sh, 1, k, out, |p| [p[0] as u32; 3]),
        jpeg_decoder::PixelFormat::RGB24 => reduce_opaque(&px, sw, sh, 3, k, out, |p| [p[0] as u32, p[1] as u32, p[2] as u32]),
        // Adobe's CMYK is stored inverted (255 is no ink): the colour is the product, as the image crate made it
        jpeg_decoder::PixelFormat::CMYK32 => reduce_opaque(&px, sw, sh, 4, k, out, |p| {
            let kk = p[3] as u32;
            [div255(p[0] as u32 * kk), div255(p[1] as u32 * kk), div255(p[2] as u32 * kk)]
        }),
        jpeg_decoder::PixelFormat::L16 => return err("could not decode the image: a 16-bit JPEG is not supported"),
    }
    Ok(false)
}

/// The reduced pixels as a picture of the editor, in the orientation the file asks for.
pub fn picture(info: &Info, w: u32, h: u32, data: Vec<u8>, alpha: bool) -> Result<Rgba, JobErr> {
    let Some(buf) = image::RgbaImage::from_raw(w, h, data) else {
        return err("could not decode the image: its size changed");
    };
    let mut img = image::DynamicImage::ImageRgba8(buf);
    img.apply_orientation(info.orient);
    let (w, h) = (img.width(), img.height());
    Ok(Rgba { w, h, data: img.into_rgba8().into_raw(), has_alpha: alpha })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn info(format: u8, w: u32, h: u32) -> Info {
        Info {
            format,
            w,
            h,
            orient: image::metadata::Orientation::NoTransforms,
            frames: 1,
            loops: 1,
            animated: false,
            hidden_default: false,
        }
    }

    #[test]
    fn a_quarter_turn_swaps_the_axes_of_the_file() {
        let mut i = info(FMT_PNG, 9000, 12000);
        i.orient = image::metadata::Orientation::Rotate90;
        // shown 750 x 1000: the file is 12000 wide and 9000 high
        let p = plan(&i, 750, 1000);
        assert_eq!((p.k, p.w, p.h), (6, 2000, 1500));
    }

    #[test]
    fn the_factor_leaves_twice_the_display() {
        // 12000 x 9000 shown at 1000 x 750: r = 12, k = 6, left at 2000 x 1500
        let p = plan(&info(FMT_PNG, 12000, 9000), 1000, 750);
        assert_eq!((p.k, p.w, p.h), (6, 2000, 1500));
        // shown nearly whole: nothing to reduce but what the limit of an ordinary picture asks for (72 Mpx)
        let p = plan(&info(FMT_PNG, 9000, 8000), 6000, 5000);
        assert_eq!(p.k, 2);
        assert!(p.w as u64 * p.h as u64 <= MAX_PIXELS);
        // a display of one pixel: the factor stays where the sums fit
        let p = plan(&info(FMT_PNG, 30000, 30000), 1, 1);
        assert_eq!(p.k, MAX_K);
    }

    #[test]
    fn a_jpeg_takes_the_decoders_scale_first() {
        // 11648 x 8736 at 1000 x 750: the request is 2000 x 1500, the decoder gives 1/4
        let p = plan(&info(FMT_JPEG, 11648, 8736), 1000, 750);
        assert_eq!((p.idct, p.sw, p.sh), (2, 2912, 2184));
        assert_eq!(p.k, 1);
    }

    #[test]
    fn a_jpeg_shown_nearly_whole_is_asked_for_at_most_its_own_size() {
        // twice the display is past the picture: the decoder's request is the picture's own size, which is the full scale
        let p = plan(&info(FMT_JPEG, 9000, 8000), 6000, 5000);
        assert_eq!((p.req_w, p.req_h, p.idct, p.sw, p.sh), (9000, 8000, 8, 9000, 8000));
        assert_eq!(p.k, 2, "and the limit of an ordinary picture is kept by the boxes");
    }

    #[test]
    fn a_box_of_clear_pixels_has_no_colour() {
        assert_eq!(box_pixel([0, 0, 0, 0], 4), [0, 0, 0, 0]);
        // two opaque white and two clear pixels: white at half alpha
        assert_eq!(box_pixel([510, 510, 510, 510], 4), [255, 255, 255, 128]);
    }
}
