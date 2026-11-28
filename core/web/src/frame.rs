//! Frames: engine snapshots normalized to straight RGBA, and frame diffs.
//!
//! Every frame leaves the helper as RGBA8, straight alpha, sRGB, tightly
//! packed (stride = width x 4), the Kitty `f=32` order, whatever the engine
//! drew: [`normalize`] swizzles BGRA, un-premultiplies, and with a
//! background composites it in premultiplied space (alpha becomes 255), in
//! one pass, into a shared memory region ready to send. [`diff`] finds the
//! rectangle that changed between two frames, so a live view sends a frame
//! only when its pixels did change.

use std::io;
use std::sync::OnceLock;

use jupynvim::web::shm::{self, ShmMapMut};

use crate::engine::{PixelFormat, Pixels, Snapshot};

/// `c' = (c x 255 + a / 2) / a` for every premultiplied (c, a), clamped to
/// 255; indexed `a * 256 + c`. a = 0 gives 0, a = 255 gives c.
fn unpremul_table() -> &'static [u8; 65536] {
    static T: OnceLock<Box<[u8; 65536]>> = OnceLock::new();
    T.get_or_init(|| {
        let mut t = Box::new([0u8; 65536]);
        for a in 0..256u32 {
            for c in 0..256u32 {
                t[(a * 256 + c) as usize] = match a {
                    0 => 0,
                    255 => c as u8,
                    _ => ((c * 255 + a / 2) / a).min(255) as u8,
                };
            }
        }
        t
    })
}

/// One pixel to straight RGBA. Composited over `bg`:
/// `c = (c_premul x 255 + bg x (255 - a) + 127) / 255`, which for straight
/// input is `(c x a + bg x (255 - a) + 127) / 255` (exact, no rounding of
/// the premultiplied value first); alpha 255.
#[inline(always)]
fn pixel(p: [u8; 4], premul: bool, bgra: bool, bg: Option<[u8; 3]>, t: &[u8; 65536]) -> [u8; 4] {
    let (r, g, b, a) = if bgra { (p[2], p[1], p[0], p[3]) } else { (p[0], p[1], p[2], p[3]) };
    match bg {
        None => {
            if a == 0 {
                [0, 0, 0, 0]
            } else if a == 255 || !premul {
                [r, g, b, a]
            } else {
                let row = (a as usize) << 8;
                [t[row + r as usize], t[row + g as usize], t[row + b as usize], a]
            }
        }
        Some(bg) => {
            let inv = 255 - a as u32;
            let mix = |c: u8, k: u8| -> u8 {
                // A premultiplied color is at most its alpha; junk above
                // it (say under alpha 0) must not show over the background.
                let cp255 = if premul { c.min(a) as u32 * 255 } else { c as u32 * a as u32 };
                ((cp255 + k as u32 * inv + 127) / 255).min(255) as u8
            };
            [mix(r, bg[0]), mix(g, bg[1]), mix(b, bg[2]), 255]
        }
    }
}

fn convert_row(src: &[u8], dst: &mut [u8], premul: bool, bgra: bool, bg: Option<[u8; 3]>, t: &[u8; 65536]) {
    for (s, d) in src.chunks_exact(4).zip(dst.chunks_exact_mut(4)) {
        let out = pixel([s[0], s[1], s[2], s[3]], premul, bgra, bg, t);
        d.copy_from_slice(&out);
    }
}

fn convert_in_place(row: &mut [u8], premul: bool, bgra: bool, bg: Option<[u8; 3]>, t: &[u8; 65536]) {
    for d in row.chunks_exact_mut(4) {
        let out = pixel([d[0], d[1], d[2], d[3]], premul, bgra, bg, t);
        d.copy_from_slice(&out);
    }
}

/// The snapshot as a frame region of exactly height x width x 4 bytes. A
/// region the engine drew into with the packed stride is converted in
/// place; anything else is converted while copied into a new region.
pub fn normalize(s: Snapshot, background: Option<[u8; 3]>) -> io::Result<ShmMapMut> {
    let w = s.width as usize;
    let h = s.height as usize;
    let row = w * 4;
    let stride = s.stride as usize;
    if stride < row {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "snapshot stride is below width x 4"));
    }
    let need = if h == 0 { 0 } else { (h - 1) * stride + row };
    let have = match &s.data {
        Pixels::Shm(m) => m.len(),
        Pixels::Vec(v) => v.len(),
    };
    if have < need {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("snapshot holds {have} bytes, its size needs {need}")));
    }
    let premul = matches!(s.format, PixelFormat::RgbaPremul | PixelFormat::BgraPremul);
    let bgra = s.format == PixelFormat::BgraPremul;
    let t = unpremul_table();
    match s.data {
        Pixels::Shm(mut m) if stride == row && m.len() == h * row => {
            if premul || bgra || background.is_some() || has_clear_color(m.as_slice()) {
                convert_in_place(m.as_mut_slice(), premul, bgra, background, t);
            }
            Ok(m)
        }
        data => {
            let src: &[u8] = match &data {
                Pixels::Shm(m) => m.as_slice(),
                Pixels::Vec(v) => v,
            };
            let mut out = shm::create(h * row)?;
            let dst = out.as_mut_slice();
            for y in 0..h {
                convert_row(&src[y * stride..y * stride + row], &mut dst[y * row..(y + 1) * row], premul, bgra, background, t);
            }
            Ok(out)
        }
    }
}

/// A straight pixel with alpha 0 but a color, which normalizing clears.
fn has_clear_color(px: &[u8]) -> bool {
    px.chunks_exact(4).any(|p| p[3] == 0 && (p[0] | p[1] | p[2]) != 0)
}

#[inline]
fn px_at(b: &[u8], i: usize) -> u32 {
    u32::from_ne_bytes([b[i * 4], b[i * 4 + 1], b[i * 4 + 2], b[i * 4 + 3]])
}

/// The rectangle `[x, y, w, h]` (pixels) covering every pixel that differs
/// between two packed RGBA frames of `w x h`, or `None` when they are
/// equal. Rows are compared whole first (memcmp); then the columns of the
/// first and last changed rows, widened over every changed row between
/// them, scanning only outside the columns already known. Frames of
/// different sizes differ everywhere.
pub fn diff(prev: &[u8], next: &[u8], w: u32, h: u32) -> Option<[u32; 4]> {
    let (wu, hu) = (w as usize, h as usize);
    let row = wu * 4;
    if prev.len() != next.len() || next.len() < row * hu {
        return Some([0, 0, w, h]);
    }
    fn row_of(b: &[u8], y: usize, row: usize) -> &[u8] {
        &b[y * row..(y + 1) * row]
    }
    let changed = |y: usize| row_of(prev, y, row) != row_of(next, y, row);
    let y0 = (0..hu).find(|&y| changed(y))?;
    let y1 = (y0..hu).rev().find(|&y| changed(y)).unwrap_or(y0);
    // x0: the leftmost changed column so far (wu: none yet); x1: the
    // rightmost. The first changed row sets both; later rows can only
    // widen them, so only the columns outside are scanned.
    let mut x0 = wu;
    let mut x1: Option<usize> = None;
    for y in y0..=y1 {
        if y != y0 && y != y1 && !changed(y) {
            continue;
        }
        let (a, b) = (row_of(prev, y, row), row_of(next, y, row));
        let differs = |x: usize| px_at(a, x) != px_at(b, x);
        if let Some(x) = (0..x0).find(|&x| differs(x)) {
            x0 = x;
        }
        let lo = x1.map_or(0, |v| v + 1);
        if let Some(x) = (lo..wu).rev().find(|&x| differs(x)) {
            x1 = Some(x);
        }
    }
    let x1 = x1.unwrap_or(x0).max(x0);
    let x0 = x0.min(x1);
    Some([x0 as u32, y0 as u32, (x1 - x0 + 1) as u32, (y1 - y0 + 1) as u32])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::{PixelFormat, Pixels, Snapshot};

    fn snap(w: u32, h: u32, format: PixelFormat, data: Vec<u8>) -> Snapshot {
        Snapshot { width: w, height: h, stride: w * 4, format, data: Pixels::Vec(data) }
    }

    #[test]
    fn unpremultiply_exact() {
        // The named cases.
        let out = normalize(snap(3, 1, PixelFormat::RgbaPremul, vec![128, 0, 0, 128, 10, 20, 30, 0, 10, 20, 30, 255]), None).unwrap();
        assert_eq!(out.as_slice(), &[255, 0, 0, 128, 0, 0, 0, 0, 10, 20, 30, 255]);

        // Every (c, a) pair: pixel (c, a) of a 256 x 256 image is c c c a.
        let mut data = Vec::with_capacity(256 * 256 * 4);
        for a in 0..=255u8 {
            for c in 0..=255u8 {
                data.extend_from_slice(&[c, c, c, a]);
            }
        }
        let out = normalize(snap(256, 256, PixelFormat::RgbaPremul, data), None).unwrap();
        let px = out.as_slice();
        for a in 0..=255u32 {
            for c in 0..=255u32 {
                let i = ((a * 256 + c) * 4) as usize;
                let got = &px[i..i + 4];
                if a == 0 {
                    assert_eq!(got, &[0, 0, 0, 0], "a = 0 is transparent black (c {c})");
                    continue;
                }
                assert_eq!(got[3] as u32, a, "alpha kept (c {c}, a {a})");
                let exact = (c as f64 * 255.0 / a as f64).min(255.0);
                for &g in &got[..3] {
                    // Correctly rounded: never more than half a step off,
                    // so always within 1 of the exact rational.
                    assert!((g as f64 - exact).abs() <= 0.5 + 1e-9, "c {c} a {a}: got {g}, exact {exact}");
                }
                if a == 255 {
                    assert_eq!(got[0] as u32, c, "a = 255 is unchanged");
                }
            }
        }
    }

    #[test]
    fn straight_input_is_kept() {
        let data = vec![255, 0, 0, 128, 1, 2, 3, 4, 9, 8, 7, 0];
        let out = normalize(snap(3, 1, PixelFormat::RgbaStraight, data), None).unwrap();
        assert_eq!(out.as_slice(), &[255, 0, 0, 128, 1, 2, 3, 4, 0, 0, 0, 0], "straight pixels pass, a = 0 is 0 0 0 0");
    }

    fn composite_ref(c_times_a: u32, a: u32, bg: u32) -> u8 {
        // c x a / 255 premultiplied, then over the background.
        ((c_times_a as f64 + bg as f64 * (255 - a) as f64) / 255.0).round() as u8
    }

    #[test]
    fn composite_over_background() {
        let bg = [0x22u8, 0x24, 0x36];
        // Straight #ff000080 over #222436.
        let out = normalize(snap(1, 1, PixelFormat::RgbaStraight, vec![255, 0, 0, 128]), Some(bg)).unwrap();
        let want = [composite_ref(255 * 128, 128, 0x22), composite_ref(0, 128, 0x24), composite_ref(0, 128, 0x36), 255];
        assert_eq!(out.as_slice(), &want);
        assert_eq!(out.as_slice(), &[145, 18, 27, 255]);
        // Premultiplied input, a = 0 (the background exactly), a = 255 (the
        // color exactly), over many combinations.
        for a in [0u32, 1, 17, 64, 128, 200, 254, 255] {
            for c in [0u32, 1, 50, 127, 128, 200, 255] {
                if c > a {
                    continue;
                }
                for b in [0u32, 1, 34, 128, 254, 255] {
                    let out = normalize(snap(1, 1, PixelFormat::RgbaPremul, vec![c as u8, c as u8, c as u8, a as u8]), Some([b as u8; 3]))
                        .unwrap();
                    let want = composite_ref(c * 255, a, b);
                    assert_eq!(out.as_slice(), &[want, want, want, 255], "premul c {c} a {a} bg {b}");
                    let out =
                        normalize(snap(1, 1, PixelFormat::RgbaStraight, vec![c as u8, c as u8, c as u8, a as u8]), Some([b as u8; 3]))
                            .unwrap();
                    let want = composite_ref(c * a, a, b);
                    assert_eq!(out.as_slice(), &[want, want, want, 255], "straight c {c} a {a} bg {b}");
                }
            }
        }
        let out = normalize(snap(1, 1, PixelFormat::RgbaPremul, vec![9, 9, 9, 0]), Some(bg)).unwrap();
        assert_eq!(out.as_slice(), &[0x22, 0x24, 0x36, 255], "a = 0 shows the background");
    }

    #[test]
    fn bgra_swizzle() {
        let data = vec![30, 20, 10, 255, 0, 0, 128, 128, 1, 2, 3, 0];
        let out = normalize(snap(3, 1, PixelFormat::BgraPremul, data), None).unwrap();
        assert_eq!(out.as_slice(), &[10, 20, 30, 255, 255, 0, 0, 128, 0, 0, 0, 0]);
    }

    #[test]
    fn padded_rows_are_packed() {
        // Two rows of two pixels with 8 bytes of padding per row.
        let mut data = vec![0u8; 2 * 16];
        data[0..8].copy_from_slice(&[1, 2, 3, 255, 4, 5, 6, 255]);
        data[8..16].fill(0xEE);
        data[16..24].copy_from_slice(&[7, 8, 9, 255, 10, 11, 12, 255]);
        data[24..32].fill(0xEE);
        let s = Snapshot { width: 2, height: 2, stride: 16, format: PixelFormat::RgbaStraight, data: Pixels::Vec(data) };
        let out = normalize(s, None).unwrap();
        assert_eq!(out.as_slice(), &[1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255]);
    }

    #[test]
    fn shm_input_is_normalized_in_place() {
        let mut region = jupynvim::web::shm::create(8).unwrap();
        region.as_mut_slice().copy_from_slice(&[128, 64, 0, 128, 5, 6, 7, 255]);
        let s = Snapshot { width: 2, height: 1, stride: 8, format: PixelFormat::RgbaPremul, data: Pixels::Shm(region) };
        let out = normalize(s, None).unwrap();
        assert_eq!(out.as_slice(), &[255, 128, 0, 128, 5, 6, 7, 255]);
    }

    #[test]
    fn short_input_is_refused() {
        let s = snap(4, 4, PixelFormat::RgbaStraight, vec![0; 10]);
        assert!(normalize(s, None).is_err(), "fewer bytes than height x stride");
    }

    fn image(w: u32, h: u32) -> Vec<u8> {
        (0..w * h * 4).map(|i| (i % 253) as u8).collect()
    }

    #[test]
    fn diff_none_when_equal() {
        let a = image(10, 8);
        assert_eq!(diff(&a, &a.clone(), 10, 8), None);
    }

    #[test]
    fn diff_rect_of_two_changed_pixels() {
        let a = image(10, 8);
        let mut b = a.clone();
        let at = |x: u32, y: u32| ((y * 10 + x) * 4) as usize;
        b[at(2, 3)] ^= 1;
        b[at(7, 5) + 3] ^= 0x80;
        assert_eq!(diff(&a, &b, 10, 8), Some([2, 3, 6, 3]), "x 2..=7, y 3..=5");
        // One pixel.
        let mut c = a.clone();
        c[at(9, 7) + 1] ^= 4;
        assert_eq!(diff(&a, &c, 10, 8), Some([9, 7, 1, 1]));
        // A change in a middle row widens the columns of the outer rows.
        let mut d = a.clone();
        d[at(5, 1)] ^= 1;
        d[at(0, 4)] ^= 1;
        d[at(5, 6)] ^= 1;
        assert_eq!(diff(&a, &d, 10, 8), Some([0, 1, 6, 6]));
    }

    #[test]
    fn diff_of_different_sizes_is_the_whole_frame() {
        let a = image(10, 8);
        let b = image(12, 8);
        assert_eq!(diff(&a, &b, 12, 8), Some([0, 0, 12, 8]));
    }
}
