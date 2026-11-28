//! Functions of CSS that the readers of SVG values do not know, worked out
//! into values they do know: the colour functions of CSS Color 4 and 5 and
//! the math functions. The formulas and matrices are those of the
//! specification.

use std::str::FromStr;

use svgtypes::Color;

/// How deep the functions of a value may nest.
const MAX_DEPTH: u32 = 32;

/// The colour `value` names, as `rgba()` with the usual numbers. Colours
/// outside sRGB are clipped to it, as on a screen that shows sRGB.
pub(crate) fn color(value: &str) -> Option<String> {
    let c = parse_color(value.trim(), 0)?;
    let [r, g, b] = c.rgb.map(|v| (gamma(v).clamp(0.0, 1.0) * 255.0).round());
    Some(format!("rgba({r},{g},{b},{})", c.alpha.clamp(0.0, 1.0)))
}

/// A colour: linear sRGB, which may be out of range, and its alpha.
#[derive(Clone, Copy)]
struct Linear {
    rgb: [f64; 3],
    alpha: f64,
}

fn parse_color(value: &str, depth: u32) -> Option<Linear> {
    if depth > MAX_DEPTH {
        return None;
    }
    if let Ok(c) = Color::from_str(value) {
        let channel = |v: u8| linear(v as f64 / 255.0);
        return Some(Linear { rgb: [channel(c.red), channel(c.green), channel(c.blue)], alpha: c.alpha as f64 / 255.0 });
    }

    let open = value.find('(')?;
    let inner = value.strip_suffix(')')?.get(open + 1..)?;
    let name = value[..open].trim().to_ascii_lowercase();
    if name == "color-mix" {
        return color_mix(inner, depth);
    }

    let parts = tokens(inner);
    let (args, alpha) = match parts.iter().position(|t| *t == "/") {
        Some(at) => (&parts[..at], Some(*parts.get(at + 1)?)),
        None if parts.len() == 4 && name != "color" => (&parts[..3], Some(parts[3])),
        None => (&parts[..], None),
    };
    let alpha = match alpha {
        Some(a) => percent(a, 1.0)?,
        None => 1.0,
    };

    if name == "color" {
        let [space, x, y, z] = args else {
            return None;
        };
        let channel = |t: &str| percent(t, 1.0);
        let rgb = color_space(&space.to_ascii_lowercase(), [channel(x)?, channel(y)?, channel(z)?])?;
        return Some(Linear { rgb, alpha });
    }

    let [a, b, c] = args else {
        return None;
    };
    let rgb = match name.as_str() {
        "rgb" | "rgba" => {
            let channel = |t: &str| Some(linear(percent(t, 255.0)? / 255.0));
            [channel(a)?, channel(b)?, channel(c)?]
        }
        "hsl" | "hsla" => hsl([hue(a)?, percent(b, 100.0)? / 100.0, percent(c, 100.0)? / 100.0]).map(linear),
        "hwb" => hwb(hue(a)?, percent(b, 100.0)? / 100.0, percent(c, 100.0)? / 100.0).map(linear),
        "lab" => lab_rgb([percent(a, 100.0)?, percent(b, 125.0)?, percent(c, 125.0)?]),
        "lch" => lab_rgb(polar([percent(a, 100.0)?, percent(b, 150.0)?, hue(c)?])),
        "oklab" => oklab_rgb([percent(a, 1.0)?, percent(b, 0.4)?, percent(c, 0.4)?]),
        "oklch" => oklab_rgb(polar([percent(a, 1.0)?, percent(b, 0.4)?, hue(c)?])),
        _ => return None,
    };
    Some(Linear { rgb, alpha })
}

/// `color-mix(in <space>, <color> <percent>?, <color> <percent>?)`.
fn color_mix(inner: &str, depth: u32) -> Option<Linear> {
    let args = split_commas(inner);
    let [space, one, two] = args[..] else {
        return None;
    };
    let space = space.trim().strip_prefix("in")?.split_ascii_whitespace().next()?.to_ascii_lowercase();
    let (c1, p1) = mix_argument(one, depth)?;
    let (c2, p2) = mix_argument(two, depth)?;
    let (p1, p2) = match (p1, p2) {
        (None, None) => (0.5, 0.5),
        (Some(p), None) => (p, 1.0 - p),
        (None, Some(p)) => (1.0 - p, p),
        (Some(a), Some(b)) => (a, b),
    };
    let sum = p1 + p2;
    if !(sum > 0.0) {
        return None;
    }
    let (w1, w2) = (p1 / sum, p2 / sum);

    let (a1, a2) = (from_rgb(&space, c1.rgb)?, from_rgb(&space, c2.rgb)?);
    let alpha = c1.alpha * w1 + c2.alpha * w2;
    // the hue is the last channel of a polar space, and is not premultiplied
    let hue_at = match space.as_str() {
        "lch" | "oklch" => Some(2),
        "hsl" => Some(0),
        _ => None,
    };
    let mut out = [0.0; 3];
    for i in 0..3 {
        out[i] = if hue_at == Some(i) {
            let d = (a2[i] - a1[i] + 540.0).rem_euclid(360.0) - 180.0;
            a1[i] + d * w2
        } else if alpha > 0.0 {
            (a1[i] * c1.alpha * w1 + a2[i] * c2.alpha * w2) / alpha
        } else {
            0.0
        };
    }
    Some(Linear { rgb: to_rgb(&space, out)?, alpha: alpha * sum.min(1.0) })
}

fn mix_argument(arg: &str, depth: u32) -> Option<(Linear, Option<f64>)> {
    let arg = arg.trim();
    let parts = tokens(arg);
    match parts[..] {
        [c] => Some((parse_color(c, depth + 1)?, None)),
        [c, p] if p.ends_with('%') => Some((parse_color(c, depth + 1)?, Some(percent(p, 1.0)?))),
        [p, c] if p.ends_with('%') => Some((parse_color(c, depth + 1)?, Some(percent(p, 1.0)?))),
        _ => None,
    }
}

fn from_rgb(space: &str, rgb: [f64; 3]) -> Option<[f64; 3]> {
    Some(match space {
        "srgb" => rgb.map(gamma),
        "srgb-linear" => rgb,
        "lab" => rgb_lab(rgb),
        "lch" => cylinder(rgb_lab(rgb)),
        "oklab" => rgb_oklab(rgb),
        "oklch" => cylinder(rgb_oklab(rgb)),
        "hsl" => to_hsl(rgb.map(gamma)),
        "xyz" | "xyz-d65" => mul(&RGB_XYZ, rgb),
        _ => return None,
    })
}

fn to_rgb(space: &str, c: [f64; 3]) -> Option<[f64; 3]> {
    Some(match space {
        "srgb" => c.map(linear),
        "srgb-linear" => c,
        "lab" => lab_rgb(c),
        "lch" => lab_rgb(polar(c)),
        "oklab" => oklab_rgb(c),
        "oklch" => oklab_rgb(polar(c)),
        "hsl" => hsl(c).map(linear),
        "xyz" | "xyz-d65" => mul(&XYZ_RGB, c),
        _ => return None,
    })
}

/// A colour of a `color()` space as linear sRGB.
fn color_space(space: &str, c: [f64; 3]) -> Option<[f64; 3]> {
    Some(match space {
        "srgb" => c.map(linear),
        "srgb-linear" => c,
        "display-p3" => mul(&XYZ_RGB, mul(&P3_XYZ, c.map(linear))),
        "xyz" | "xyz-d65" => mul(&XYZ_RGB, c),
        "xyz-d50" => mul(&XYZ_RGB, mul(&D50_D65, c)),
        _ => return None,
    })
}

type Matrix = [[f64; 3]; 3];

fn mul(m: &Matrix, v: [f64; 3]) -> [f64; 3] {
    [0, 1, 2].map(|i| m[i][0] * v[0] + m[i][1] * v[1] + m[i][2] * v[2])
}

const XYZ_RGB: Matrix = [
    [12831.0 / 3959.0, -329.0 / 214.0, -1974.0 / 3959.0],
    [-851781.0 / 878810.0, 1648619.0 / 878810.0, 36519.0 / 878810.0],
    [705.0 / 12673.0, -2585.0 / 12673.0, 705.0 / 667.0],
];
const RGB_XYZ: Matrix = [
    [506752.0 / 1228815.0, 87881.0 / 245763.0, 12673.0 / 70218.0],
    [87098.0 / 409605.0, 175762.0 / 245763.0, 12673.0 / 175545.0],
    [7918.0 / 409605.0, 87881.0 / 737289.0, 1001167.0 / 1053270.0],
];
const P3_XYZ: Matrix = [
    [608311.0 / 1250200.0, 189793.0 / 714400.0, 198249.0 / 1000160.0],
    [35783.0 / 156275.0, 247089.0 / 357200.0, 198249.0 / 2500400.0],
    [0.0, 32229.0 / 714400.0, 5220557.0 / 5000800.0],
];
const D50_D65: Matrix = [
    [0.9554734527042182, -0.023098536874261423, 0.0632593086610217],
    [-0.028369706963208136, 1.0099954580058226, 0.021041398966943008],
    [0.012314001688319899, -0.020507696433477912, 1.3303659366080753],
];
const D65_D50: Matrix = [
    [1.0479297925449969, 0.022946870601609652, -0.05019226628920524],
    [0.02962780877005599, 0.9904344267538799, -0.017073799063418826],
    [-0.009243040646204504, 0.015055191490298152, 0.7518742814281371],
];
const WHITE_D50: [f64; 3] = [0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585];

fn linear(v: f64) -> f64 {
    let a = v.abs();
    if a <= 0.04045 {
        v / 12.92
    } else {
        v.signum() * ((a + 0.055) / 1.055).powf(2.4)
    }
}

fn gamma(v: f64) -> f64 {
    let a = v.abs();
    if a <= 0.0031308 {
        12.92 * v
    } else {
        v.signum() * (1.055 * a.powf(1.0 / 2.4) - 0.055)
    }
}

/// Lightness, chroma, hue in degrees into lightness and two axes.
fn polar([l, c, h]: [f64; 3]) -> [f64; 3] {
    let h = h.to_radians();
    [l, c * h.cos(), c * h.sin()]
}

fn cylinder([l, a, b]: [f64; 3]) -> [f64; 3] {
    [l, (a * a + b * b).sqrt(), b.atan2(a).to_degrees().rem_euclid(360.0)]
}

fn lab_rgb([l, a, b]: [f64; 3]) -> [f64; 3] {
    const E: f64 = 216.0 / 24389.0;
    const K: f64 = 24389.0 / 27.0;
    let f1 = (l + 16.0) / 116.0;
    let (f0, f2) = (a / 500.0 + f1, f1 - b / 200.0);
    let inverse = |f: f64| if f.powi(3) > E { f.powi(3) } else { (116.0 * f - 16.0) / K };
    let y = if l > K * E { f1.powi(3) } else { l / K };
    let xyz = [inverse(f0) * WHITE_D50[0], y * WHITE_D50[1], inverse(f2) * WHITE_D50[2]];
    mul(&XYZ_RGB, mul(&D50_D65, xyz))
}

fn rgb_lab(rgb: [f64; 3]) -> [f64; 3] {
    const E: f64 = 216.0 / 24389.0;
    const K: f64 = 24389.0 / 27.0;
    let xyz = mul(&D65_D50, mul(&RGB_XYZ, rgb));
    let f = |i: usize| {
        let v = xyz[i] / WHITE_D50[i];
        if v > E { v.cbrt() } else { (K * v + 16.0) / 116.0 }
    };
    let (f0, f1, f2) = (f(0), f(1), f(2));
    [116.0 * f1 - 16.0, 500.0 * (f0 - f1), 200.0 * (f1 - f2)]
}

fn oklab_rgb([l, a, b]: [f64; 3]) -> [f64; 3] {
    let cube = |v: f64| v * v * v;
    let m1 = cube(l + 0.3963377774 * a + 0.2158037573 * b);
    let m2 = cube(l - 0.1055613458 * a - 0.0638541728 * b);
    let m3 = cube(l - 0.0894841775 * a - 1.2914855480 * b);
    [
        4.0767416621 * m1 - 3.3077115913 * m2 + 0.2309699292 * m3,
        -1.2684380046 * m1 + 2.6097574011 * m2 - 0.3413193965 * m3,
        -0.0041960863 * m1 - 0.7034186147 * m2 + 1.7076147010 * m3,
    ]
}

fn rgb_oklab([r, g, b]: [f64; 3]) -> [f64; 3] {
    let m1 = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b).cbrt();
    let m2 = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b).cbrt();
    let m3 = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b).cbrt();
    [
        0.2104542553 * m1 + 0.7936177850 * m2 - 0.0040720468 * m3,
        1.9779984951 * m1 - 2.4285922050 * m2 + 0.4505937099 * m3,
        0.0259040371 * m1 + 0.7827717662 * m2 - 0.8086757660 * m3,
    ]
}

/// Hue in degrees, saturation and lightness from 0 to 1 into sRGB.
fn hsl([h, s, l]: [f64; 3]) -> [f64; 3] {
    let f = |n: f64| {
        let k = (n + h / 30.0).rem_euclid(12.0);
        l - s * l.min(1.0 - l) * (k - 3.0).min(9.0 - k).clamp(-1.0, 1.0)
    };
    [f(0.0), f(8.0), f(4.0)]
}

fn to_hsl([r, g, b]: [f64; 3]) -> [f64; 3] {
    let (max, min) = (r.max(g).max(b), r.min(g).min(b));
    let (l, d) = ((max + min) / 2.0, max - min);
    if d == 0.0 {
        return [0.0, 0.0, l];
    }
    let s = d / (1.0 - (2.0 * l - 1.0).abs());
    let h = if max == r {
        ((g - b) / d).rem_euclid(6.0)
    } else if max == g {
        (b - r) / d + 2.0
    } else {
        (r - g) / d + 4.0
    };
    [h * 60.0, s, l]
}

fn hwb(h: f64, white: f64, black: f64) -> [f64; 3] {
    if white + black >= 1.0 {
        return [white / (white + black); 3];
    }
    hsl([h, 1.0, 0.5]).map(|v| v * (1.0 - white - black) + white)
}

/// The arguments of a function, split at blanks, commas and slashes of their
/// own; a slash is kept, a function stays one token.
fn tokens(args: &str) -> Vec<&str> {
    let b = args.as_bytes();
    let mut out = Vec::new();
    let (mut start, mut depth) = (None, 0usize);
    for (i, &c) in b.iter().enumerate() {
        match c {
            b'(' => depth += 1,
            b')' => depth = depth.saturating_sub(1),
            b' ' | b'\t' | b'\n' | b'\r' | b',' | b'/' if depth == 0 => {
                if let Some(s) = start.take() {
                    out.push(&args[s..i]);
                }
                if c == b'/' {
                    out.push("/");
                }
                continue;
            }
            _ => {}
        }
        start.get_or_insert(i);
    }
    if let Some(s) = start {
        out.push(&args[s..]);
    }
    out
}

fn split_commas(args: &str) -> Vec<&str> {
    let (mut out, mut start, mut depth) = (Vec::new(), 0, 0usize);
    for (i, c) in args.bytes().enumerate() {
        match c {
            b'(' => depth += 1,
            b')' => depth = depth.saturating_sub(1),
            b',' if depth == 0 => {
                out.push(&args[start..i]);
                start = i + 1;
            }
            _ => {}
        }
    }
    out.push(&args[start..]);
    out
}

/// A number or a percentage of `full`; `none` is zero.
fn percent(token: &str, full: f64) -> Option<f64> {
    if token.eq_ignore_ascii_case("none") {
        return Some(0.0);
    }
    let n = match token.strip_suffix('%') {
        Some(p) => p.parse::<f64>().ok()? / 100.0 * full,
        None => token.parse().ok()?,
    };
    n.is_finite().then_some(n)
}

fn hue(token: &str) -> Option<f64> {
    if token.eq_ignore_ascii_case("none") {
        return Some(0.0);
    }
    let t = token.to_ascii_lowercase();
    let units = [("grad", 0.9), ("turn", 360.0), ("rad", 180.0 / std::f64::consts::PI), ("deg", 1.0)];
    let (number, factor) = units.iter().find_map(|(u, f)| Some((t.strip_suffix(u)?, *f))).unwrap_or((t.as_str(), 1.0));
    let n = number.parse::<f64>().ok()? * factor;
    n.is_finite().then_some(n)
}

/// `calc()`, `min()`, `max()` and `clamp()` of lengths or numbers of one kind,
/// as a plain value. `None`: not one of them, or it needs more than this value
/// to work out (`1em + 2px` needs a font size, a percentage needs what it is of).
pub(crate) fn math(value: &str) -> Option<String> {
    let mut p = Math { b: value.trim().as_bytes(), at: 0 };
    let q = p.function(0)?;
    p.blanks();
    if p.at != p.b.len() || !q.n.is_finite() {
        return None;
    }
    Some(format!("{}{}", q.n, q.unit))
}

#[derive(Clone)]
struct Quantity {
    n: f64,
    /// `""`, or a unit of a kind that is not converted here.
    unit: String,
}

struct Math<'a> {
    b: &'a [u8],
    at: usize,
}

impl Math<'_> {
    fn blanks(&mut self) {
        while self.b.get(self.at).is_some_and(u8::is_ascii_whitespace) {
            self.at += 1;
        }
    }

    fn eat(&mut self, c: u8) -> bool {
        self.blanks();
        let hit = self.b.get(self.at) == Some(&c);
        if hit {
            self.at += 1;
        }
        hit
    }

    fn word(&mut self) -> &str {
        let start = self.at;
        while self.b.get(self.at).is_some_and(|c| c.is_ascii_alphabetic() || *c == b'-' && self.at > start) {
            self.at += 1;
        }
        std::str::from_utf8(&self.b[start..self.at]).unwrap_or("")
    }

    /// A math function, with the name still to read.
    fn function(&mut self, depth: u32) -> Option<Quantity> {
        if depth > MAX_DEPTH {
            return None;
        }
        self.blanks();
        let name = self.word().to_ascii_lowercase();
        if !self.eat(b'(') {
            return None;
        }
        let mut values = vec![self.sum(depth + 1)?];
        while self.eat(b',') {
            values.push(self.sum(depth + 1)?);
        }
        if !self.eat(b')') {
            return None;
        }

        let unit = values[0].unit.clone();
        if values.iter().any(|v| v.unit != unit) {
            return None;
        }
        let n = |i: usize| values.get(i).map(|v| v.n);
        let n = match (name.as_str(), values.len()) {
            ("calc", 1) => n(0)?,
            ("min", _) => values.iter().map(|v| v.n).fold(f64::INFINITY, f64::min),
            ("max", _) => values.iter().map(|v| v.n).fold(f64::NEG_INFINITY, f64::max),
            ("clamp", 3) => n(1)?.min(n(2)?).max(n(0)?),
            _ => return None,
        };
        Some(Quantity { n, unit })
    }

    fn sum(&mut self, depth: u32) -> Option<Quantity> {
        let mut out = self.product(depth)?;
        loop {
            self.blanks();
            let sign = match self.b.get(self.at) {
                Some(b'+') => 1.0,
                Some(b'-') => -1.0,
                _ => return Some(out),
            };
            self.at += 1;
            let next = self.product(depth)?;
            if next.unit != out.unit {
                return None;
            }
            out.n += sign * next.n;
        }
    }

    fn product(&mut self, depth: u32) -> Option<Quantity> {
        let mut out = self.factor(depth)?;
        loop {
            self.blanks();
            let c = self.b.get(self.at).copied();
            if !matches!(c, Some(b'*' | b'/')) {
                return Some(out);
            }
            self.at += 1;
            let next = self.factor(depth)?;
            if c == Some(b'*') {
                match (out.unit.is_empty(), next.unit.is_empty()) {
                    (_, true) => out.n *= next.n,
                    (true, false) => out = Quantity { n: out.n * next.n, unit: next.unit },
                    _ => return None,
                }
            } else {
                if !next.unit.is_empty() || next.n == 0.0 {
                    return None;
                }
                out.n /= next.n;
            }
        }
    }

    fn factor(&mut self, depth: u32) -> Option<Quantity> {
        if depth > MAX_DEPTH {
            return None;
        }
        self.blanks();
        let c = *self.b.get(self.at)?;
        if c == b'(' {
            self.at += 1;
            let q = self.sum(depth + 1)?;
            return self.eat(b')').then_some(q);
        }
        if c.is_ascii_alphabetic() {
            return self.function(depth + 1);
        }

        let start = self.at;
        if matches!(c, b'+' | b'-') {
            self.at += 1;
        }
        while self.b.get(self.at).is_some_and(|c| c.is_ascii_digit() || *c == b'.') {
            self.at += 1;
        }
        let n: f64 = std::str::from_utf8(&self.b[start..self.at]).ok()?.parse().ok()?;
        let unit = if self.b.get(self.at) == Some(&b'%') {
            self.at += 1;
            "%".to_string()
        } else {
            self.word().to_ascii_lowercase()
        };
        // the absolute units are all pixels, whatever the screen
        let px = match unit.as_str() {
            "px" => Some(1.0),
            "pt" => Some(96.0 / 72.0),
            "pc" => Some(16.0),
            "in" => Some(96.0),
            "cm" => Some(96.0 / 2.54),
            "mm" => Some(96.0 / 25.4),
            _ => None,
        };
        Some(match px {
            Some(f) => Quantity { n: n * f, unit: "px".to_string() },
            None => Quantity { n, unit },
        })
    }
}
