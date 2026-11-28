//! Structural similarity (Wang et al. 2004) of two RGBA frames, with the
//! conventions of `tests/lib/vkitty/ssim.py` (and of
//! `skimage.metrics.structural_similarity(gaussian_weights=True,
//! sigma=1.5, use_sample_covariance=False, data_range=255)`): luma
//! 0.299 R + 0.587 G + 0.114 B in f64, alpha ignored; a Gaussian window of
//! sigma 1.5 over 11 taps (radius 5, normalized), applied separably; K1
//! 0.01, K2 0.03, L 255; population variances and covariance; the map on
//! the valid region only, so the 5 px border is dropped and the map is
//! (h - 10) x (w - 10). The score is the map's mean.

const SIGMA: f64 = 1.5;
const RADIUS: usize = 5;
const K1: f64 = 0.01;
const K2: f64 = 0.03;
const L: f64 = 255.0;

fn weights() -> [f64; 2 * RADIUS + 1] {
    let mut w = [0.0; 2 * RADIUS + 1];
    let mut sum = 0.0;
    for (i, v) in w.iter_mut().enumerate() {
        let x = i as f64 - RADIUS as f64;
        *v = (-(x * x) / (2.0 * SIGMA * SIGMA)).exp();
        sum += *v;
    }
    for v in w.iter_mut() {
        *v /= sum;
    }
    w
}

/// Luma of tightly packed RGBA.
pub fn luma_plane(rgba: &[u8], w: usize, h: usize) -> Vec<f64> {
    assert_eq!(rgba.len(), w * h * 4, "an RGBA image of {w}x{h} is {} bytes", w * h * 4);
    rgba.chunks_exact(4).map(|p| 0.299 * p[0] as f64 + 0.587 * p[1] as f64 + 0.114 * p[2] as f64).collect()
}

/// The valid Gaussian filter of a `w` x `h` plane: rows, then columns.
/// The result is `(w - 10) x (h - 10)`.
fn blur(a: &[f64], w: usize, h: usize) -> Vec<f64> {
    let k = weights();
    let n = k.len();
    let rw = w - n + 1;
    let mut rows = vec![0.0; rw * h];
    for y in 0..h {
        for x in 0..rw {
            let mut s = 0.0;
            for (i, kv) in k.iter().enumerate() {
                s += kv * a[y * w + x + i];
            }
            rows[y * rw + x] = s;
        }
    }
    let rh = h - n + 1;
    let mut out = vec![0.0; rw * rh];
    for y in 0..rh {
        for x in 0..rw {
            let mut s = 0.0;
            for (i, kv) in k.iter().enumerate() {
                s += kv * rows[(y + i) * rw + x];
            }
            out[y * rw + x] = s;
        }
    }
    out
}

/// The SSIM map of two luma planes of the same size, on the valid region.
pub fn ssim_map(x: &[f64], y: &[f64], w: usize, h: usize) -> Vec<f64> {
    assert_eq!(x.len(), w * h);
    assert_eq!(y.len(), w * h, "the two images differ in size");
    assert!(w > 2 * RADIUS && h > 2 * RADIUS, "{w}x{h} is too small for the 11 tap window");
    let c1 = (K1 * L) * (K1 * L);
    let c2 = (K2 * L) * (K2 * L);
    let xx: Vec<f64> = x.iter().map(|v| v * v).collect();
    let yy: Vec<f64> = y.iter().map(|v| v * v).collect();
    let xy: Vec<f64> = x.iter().zip(y).map(|(a, b)| a * b).collect();
    let mx = blur(x, w, h);
    let my = blur(y, w, h);
    let sxx = blur(&xx, w, h);
    let syy = blur(&yy, w, h);
    let sxy = blur(&xy, w, h);
    (0..mx.len())
        .map(|i| {
            let (ux, uy) = (mx[i], my[i]);
            let vx = sxx[i] - ux * ux;
            let vy = syy[i] - uy * uy;
            let cov = sxy[i] - ux * uy;
            ((2.0 * ux * uy + c1) * (2.0 * cov + c2)) / ((ux * ux + uy * uy + c1) * (vx + vy + c2))
        })
        .collect()
}

/// The mean SSIM of two RGBA images of `w` x `h`.
pub fn ssim_rgba(a: &[u8], b: &[u8], w: usize, h: usize) -> f64 {
    let m = ssim_map(&luma_plane(a, w, h), &luma_plane(b, w, h), w, h);
    m.iter().sum::<f64>() / m.len() as f64
}

#[cfg(test)]
mod tests {
    // Paths are written out (no import): the timing program, which has no
    // test harness, builds this module without its tests.

    fn constant(w: usize, h: usize, c: u8) -> Vec<u8> {
        let mut v = Vec::with_capacity(w * h * 4);
        for _ in 0..w * h {
            v.extend_from_slice(&[c, c, c, 255]);
        }
        v
    }

    /// A deterministic test picture: stripes and a gradient.
    fn picture(w: usize, h: usize) -> Vec<u8> {
        let mut v = Vec::with_capacity(w * h * 4);
        for y in 0..h {
            for x in 0..w {
                let c = if (x / 4 + y / 3) % 2 == 0 { (x * 255 / w) as u8 } else { 255 - (y * 255 / h) as u8 };
                v.extend_from_slice(&[c, c / 2, 255 - c, 255]);
            }
        }
        v
    }

    /// Adds deterministic noise of amplitude `amp` (xorshift).
    fn noisy(img: &[u8], amp: i32, seed: u64) -> Vec<u8> {
        let mut s = seed | 1;
        img.chunks_exact(4)
            .flat_map(|p| {
                s ^= s << 13;
                s ^= s >> 7;
                s ^= s << 17;
                let d = if amp == 0 { 0 } else { (s % (2 * amp as u64 + 1)) as i32 - amp };
                let f = |c: u8| (c as i32 + d).clamp(0, 255) as u8;
                [f(p[0]), f(p[1]), f(p[2]), p[3]]
            })
            .collect()
    }

    #[test]
    fn ssim_identity_is_one() {
        let (w, h) = (40, 30);
        let a = picture(w, h);
        let s = super::ssim_rgba(&a, &a, w, h);
        assert!((s - 1.0).abs() < 1e-12, "identity gives {s}");
    }

    #[test]
    fn ssim_of_two_constants_is_the_closed_form() {
        let (w, h) = (24, 20);
        for (p, q) in [(0u8, 255u8), (100, 120), (30, 200), (77, 77)] {
            let s = super::ssim_rgba(&constant(w, h, p), &constant(w, h, q), w, h);
            let (x, y) = (p as f64, q as f64);
            let c1 = (super::K1 * super::L) * (super::K1 * super::L);
            let want = (2.0 * x * y + c1) / (x * x + y * y + c1);
            assert!((s - want).abs() < 1e-9, "constants {p} and {q}: {s}, the closed form {want}");
        }
    }

    #[test]
    fn ssim_is_symmetric() {
        let (w, h) = (36, 28);
        let a = picture(w, h);
        let b = noisy(&a, 30, 7);
        let ab = super::ssim_rgba(&a, &b, w, h);
        let ba = super::ssim_rgba(&b, &a, w, h);
        assert!((ab - ba).abs() < 1e-12, "{ab} and {ba}");
        assert!(ab < 1.0);
    }

    #[test]
    fn ssim_falls_as_noise_grows() {
        let (w, h) = (48, 40);
        let a = picture(w, h);
        let mut last = 1.0 + 1e-9;
        for amp in [0, 4, 12, 30, 60, 120] {
            let s = super::ssim_rgba(&a, &noisy(&a, amp, 99), w, h);
            assert!(s < last, "noise {amp}: {s} is not below {last}");
            last = s;
        }
        assert!(last < 0.5, "heavy noise still scores {last}");
    }
}
