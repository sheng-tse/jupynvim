//! Colour: an image that embeds an ICC profile is converted to sRGB, the
//! colour space the terminal draws images in, as browsers do (so a Display
//! P3 photo shows the colours VS Code and GitHub show on an sRGB screen).
//! An image without a profile is taken as sRGB. A profile that is sRGB
//! already (its primaries and curves within a rounding step) is left alone,
//! so the common sRGB-tagged photo costs nothing; so is a profile that is
//! not for RGB data (the decoder already made RGB of a CMYK or gray image)
//! or one the colour engine cannot read.

use std::sync::Arc;

use moxcms::{ColorProfile, DataColorSpace, Layout, ToneReprCurve, Transform8BitExecutor, TransformOptions, Xyzd};

/// A conversion of straight-alpha RGBA8 pixels to sRGB.
pub struct Icc {
    t: Arc<Transform8BitExecutor>,
}

/// Pixels converted per step (a small buffer, reused).
const STEP_BYTES: usize = 64 << 10;

impl Icc {
    /// The conversion for `profile`, or `None` when the pixels stay as they are.
    pub fn new(profile: &[u8]) -> Option<Icc> {
        let p = ColorProfile::new_from_slice(profile).ok()?;
        if p.color_space != DataColorSpace::Rgb {
            return None;
        }
        let srgb = ColorProfile::new_srgb();
        if is_srgb(&p, &srgb) {
            return None;
        }
        let t = p.create_transform_8bit(Layout::Rgba, &srgb, Layout::Rgba, TransformOptions::default()).ok()?;
        Some(Icc { t })
    }

    /// Convert `rgba` (straight alpha, kept as it is) in place.
    pub fn apply(&self, rgba: &mut [u8]) {
        let mut out = vec![0u8; STEP_BYTES.min(rgba.len())];
        for chunk in rgba.chunks_mut(STEP_BYTES) {
            let o = &mut out[..chunk.len()];
            if self.t.transform(chunk, o).is_ok() {
                chunk.copy_from_slice(o);
            }
        }
    }
}

/// The value of a tone curve at `x` in 0..=1 (ICC curv and para types).
fn eval(c: &ToneReprCurve, x: f64) -> f64 {
    match c {
        ToneReprCurve::Lut(v) if v.is_empty() => x,
        ToneReprCurve::Lut(v) if v.len() == 1 => x.powf(v[0] as f64 / 256.0),
        ToneReprCurve::Lut(v) => {
            let pos = x * (v.len() - 1) as f64;
            let i = (pos.floor() as usize).min(v.len() - 2);
            let f = pos - i as f64;
            (v[i] as f64 * (1.0 - f) + v[i + 1] as f64 * f) / 65535.0
        }
        ToneReprCurve::Parametric(p) => {
            let g = |k: usize| p.get(k).copied().unwrap_or(0.0) as f64;
            let pow = |base: f64| if base > 0.0 { base.powf(g(0)) } else { 0.0 };
            match p.len() {
                1 => pow(x),
                3 => {
                    if x >= -g(2) / g(1) {
                        pow(g(1) * x + g(2))
                    } else {
                        0.0
                    }
                }
                4 => {
                    if x >= -g(2) / g(1) {
                        pow(g(1) * x + g(2)) + g(3)
                    } else {
                        g(3)
                    }
                }
                5 => {
                    if x >= g(4) {
                        pow(g(1) * x + g(2))
                    } else {
                        g(3) * x
                    }
                }
                7 => {
                    if x >= g(4) {
                        pow(g(1) * x + g(2)) + g(5)
                    } else {
                        g(3) * x + g(6)
                    }
                }
                // unknown shape: never taken as sRGB
                _ => f64::NAN,
            }
        }
    }
}

fn near_xyz(a: Xyzd, b: Xyzd) -> bool {
    (a.x - b.x).abs() < 2e-3 && (a.y - b.y).abs() < 2e-3 && (a.z - b.z).abs() < 2e-3
}

/// A matrix-and-curves profile whose primaries and curves are sRGB's within
/// half a step of 8 bits.
fn is_srgb(p: &ColorProfile, srgb: &ColorProfile) -> bool {
    let luts = [
        &p.lut_a_to_b_perceptual,
        &p.lut_a_to_b_colorimetric,
        &p.lut_a_to_b_saturation,
        &p.lut_b_to_a_perceptual,
        &p.lut_b_to_a_colorimetric,
        &p.lut_b_to_a_saturation,
    ];
    if luts.iter().any(|l| l.is_some()) {
        return false;
    }
    if !(near_xyz(p.red_colorant, srgb.red_colorant)
        && near_xyz(p.green_colorant, srgb.green_colorant)
        && near_xyz(p.blue_colorant, srgb.blue_colorant))
    {
        return false;
    }
    let Some(want) = &srgb.red_trc else { return false };
    [&p.red_trc, &p.green_trc, &p.blue_trc].iter().all(|t| match t {
        Some(c) => (0..=32).all(|i| {
            let x = i as f64 / 32.0;
            (eval(c, x) - eval(want, x)).abs() < 0.5 / 255.0
        }),
        None => false,
    })
}
