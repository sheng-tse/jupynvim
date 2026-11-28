//! The sentinel check of the WPE engine's exact snapshots.
//!
//! WPE has no snapshot call: its frames are the buffers its view backend
//! exports, and the latest one can lag the page by a frame. So an exact
//! snapshot shows a 4 CSS px sentinel in a fresh color at the viewport's
//! bottom right (`jupynvim._mark`), waits for an export that shows it,
//! hides it, and takes the first export without it: that export follows
//! every change the page made before the snapshot was asked for.
//!
//! [`state`] reads one export: whether the device pixels surely inside the
//! sentinel all have its color, for each of the two places WPE puts it
//! along each side. Pure and compiled everywhere.

/// What an export shows where the sentinel goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mark {
    /// Every pixel there is the sentinel's color, opaque.
    Seen,
    /// None of them is.
    Gone,
    /// Some are (a frame drawn while the sentinel came or went).
    Mixed,
}

/// The sentinel's side in CSS pixels.
pub const MARK_CSS_PX: f64 = 4.0;

/// Where WPE puts the sentinel along a side of `n` device pixels. Each side
/// is placed by its own end: WPE 2.38 at 1.2 put it against the buffer's
/// end along a width of 110 pixels (92 CSS px, 110.4 device px) and against
/// the whole CSS pixels along a height of 48 (40 CSS px), in one frame
/// (measured: columns 106 to 109, rows 42 to 46).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    /// Against the viewport's end, which WPE's buffer truncates (the end is
    /// from `n` to `n + 1`), drawn antialiased or with both ends rounded.
    Buffer,
    /// Against the whole CSS pixels of the buffer, `b = floor(n / scale) x
    /// scale`, drawn from its start floored for its length floored: what
    /// WPE 2.38 does at 1.25 (measured: for 93 CSS px, 116.25 device px, a
    /// 116 pixel buffer, a 4 CSS px box at the bottom right was drawn on
    /// pixels 110 to 114).
    WholeCss,
}

/// The device pixel range surely inside the sentinel along a side of `n`
/// device pixels at `scale`, placed as `end` says: the pixels each way of
/// drawing it covers at every end the viewport may have. The sentinel is
/// `l = 4 x scale` device pixels long (clipped by the viewport). The buffer
/// range is empty only below a scale of 0.5, the whole CSS one also when it
/// ends before `l`; the sync then toggles the size.
pub fn mark_px(n: u32, scale: f64, end: End) -> std::ops::Range<u32> {
    const E: f64 = 1e-9;
    let s = if scale.is_finite() && scale > 0.0 { scale } else { 1.0 };
    let l = MARK_CSS_PX * s;
    let nf = n as f64;
    let (from, to) = match end {
        End::Buffer => ((nf + 1.0 - l - E).ceil(), nf),
        End::WholeCss => {
            let b = ((nf + E) / s).floor() * s;
            ((b - l - E).ceil(), (b + E).floor().min((b - l + E).floor() + (l + E).floor()))
        }
    };
    let from = from.max(0.0);
    from as u32..to.min(nf).max(from) as u32
}

/// The sentinel's state in an export of `w` x `h` device pixels with rows
/// of `stride` bytes, BGRA (premultiplied; the sentinel is opaque, so its
/// pixels are `(b, g, r, 255)` of `color`), at `scale`: seen where every
/// pixel surely inside it, for either place WPE puts it along the width and
/// either along the height, has its color.
pub fn state(buf: &[u8], stride: usize, w: u32, h: u32, scale: f64, color: [u8; 3]) -> Mark {
    if w == 0 || h == 0 {
        return Mark::Gone;
    }
    let want = [color[2], color[1], color[0], 255];
    let mut any = false;
    for xe in [End::Buffer, End::WholeCss] {
        for ye in [End::Buffer, End::WholeCss] {
            let (mut hit, mut all) = (0usize, 0usize);
            for y in mark_px(h, scale, ye) {
                for x in mark_px(w, scale, xe) {
                    all += 1;
                    let i = y as usize * stride + x as usize * 4;
                    if buf.get(i..i + 4) == Some(&want[..]) {
                        hit += 1;
                    }
                }
            }
            if all > 0 && hit == all {
                return Mark::Seen;
            }
            any |= hit > 0;
        }
    }
    if any {
        Mark::Mixed
    } else {
        Mark::Gone
    }
}

/// The sentinel colors of one view: a 24-bit counter from a random start,
/// never black or white (the colors pages use most for their own pixels).
pub struct Colors(u32);

impl Colors {
    pub fn new(seed: u32) -> Colors {
        Colors(seed & 0xff_ffff)
    }

    pub fn next(&mut self) -> [u8; 3] {
        loop {
            self.0 = (self.0 + 1) & 0xff_ffff;
            if self.0 != 0 && self.0 != 0xff_ffff {
                let c = self.0;
                return [(c >> 16) as u8, (c >> 8) as u8, c as u8];
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const COLOR: [u8; 3] = [0x12, 0x34, 0x56];

    /// A transparent BGRA buffer of `w` x `h` with `extra` bytes after each
    /// row.
    fn buf(w: u32, h: u32, extra: usize) -> (Vec<u8>, usize) {
        let stride = w as usize * 4 + extra;
        (vec![0u8; stride * h as usize], stride)
    }

    fn put(b: &mut [u8], stride: usize, x: u32, y: u32, bgra: [u8; 4]) {
        let i = y as usize * stride + x as usize * 4;
        b[i..i + 4].copy_from_slice(&bgra);
    }

    const MARK: [u8; 4] = [0x56, 0x34, 0x12, 255];

    #[test]
    fn the_pixels_checked_are_those_surely_inside_the_sentinel() {
        let m = |n, s| mark_px(n, s, End::Buffer);
        let w = |n, s| mark_px(n, s, End::WholeCss);
        assert_eq!(m(100, 1.0), 97..100);
        assert_eq!(m(200, 2.0), 193..200);
        assert_eq!(m(150, 1.5), 145..150);
        assert_eq!(m(1, 1.0), 0..1, "a view one pixel high");
        assert_eq!(m(1, 1.25), 0..1);
        assert_eq!(w(100, 1.0), 96..100, "an exact end: the whole sentinel");
        // WPE 2.38 at 1.25 (measured): for 93 CSS px (a 116 pixel buffer)
        // the 4 CSS px box was drawn on 110 to 114; for 97 (121 pixels) on
        // 115 to 119; for 96 (120 pixels) on 115 to 119.
        assert_eq!(w(116, 1.25), 110..115);
        assert_eq!(w(121, 1.25), 115..120);
        assert_eq!(w(120, 1.25), 115..120);
        assert!(m(1, 2.0).end <= 1, "never outside the buffer");
        assert!(m(100, 0.4).is_empty(), "too small to be sure of: the size toggle syncs");
        // At every scale from 0.75 and every buffer side the buffer range
        // has a pixel, and each pixel of either range lies inside the
        // sentinel however WPE draws it there, at every end the viewport
        // may have.
        for s in [0.75f64, 0.8, 1.0, 1.1, 1.2, 1.25, 1.3, 1.5, 1.75, 2.0, 2.25, 2.5, 3.0] {
            let l = MARK_CSS_PX * s;
            for n in 1..400u32 {
                let r = m(n, s);
                assert!(!r.is_empty(), "{n} at {s}");
                let (lo, hi) = (r.start as f64, r.end as f64);
                for k in 0..40 {
                    let b = n as f64 + k as f64 / 40.0;
                    let a = b - l;
                    assert!(lo >= a.ceil() && hi <= b.floor(), "{n} at {s}: {r:?} antialiased in {a} to {b}");
                    assert!(lo >= a.round() && hi <= b.round(), "{n} at {s}: {r:?} rounded, {a} to {b}");
                }
                let b = ((n as f64 + 1e-9) / s).floor() * s;
                let r = w(n, s);
                let (lo, hi, a) = (r.start as f64, r.end as f64, b - l);
                // (In whole layout units, as WebKit computes them.)
                let (fa, fl) = ((a + 1e-9).floor(), (l + 1e-9).floor());
                assert!(r.is_empty() || (lo >= fa && hi <= fa + fl && hi <= b + 1e-9), "{n} at {s}: {r:?} floored, {a} to {b}");
                assert!(!r.is_empty() || b < l, "{n} at {s}: the whole CSS range is empty");
            }
        }
    }

    #[test]
    fn seen_gone_and_mixed_at_every_scale() {
        for (scale, w, h) in [(1.0, 40, 20), (1.25, 51, 26), (1.5, 60, 31), (2.0, 80, 40), (3.0, 120, 60)] {
            let (mut b, stride) = buf(w, h, 12);
            // A page whose own pixels are opaque elsewhere.
            for y in 0..h {
                for x in 0..w {
                    put(&mut b, stride, x, y, [10, 20, 30, 255]);
                }
            }
            assert_eq!(state(&b, stride, w, h, scale, COLOR), Mark::Gone, "scale {scale}: no sentinel");
            let (xs, ys) = (mark_px(w, scale, End::Buffer), mark_px(h, scale, End::Buffer));
            for y in ys.clone() {
                for x in xs.clone() {
                    put(&mut b, stride, x, y, MARK);
                }
            }
            assert_eq!(state(&b, stride, w, h, scale, COLOR), Mark::Seen, "scale {scale}: the sentinel");
            // A pixel next to it (partly covered at a fractional scale)
            // does not matter.
            if xs.start > 0 {
                put(&mut b, stride, xs.start - 1, h - 1, [1, 2, 3, 128]);
            }
            assert_eq!(state(&b, stride, w, h, scale, COLOR), Mark::Seen, "scale {scale}: a blended neighbor");
            // One pixel of it missing (drawn half way): Mixed, unless the
            // sentinel is a single pixel.
            put(&mut b, stride, xs.end - 1, ys.end - 1, [10, 20, 30, 255]);
            let want = if xs.len() * ys.len() == 1 { Mark::Gone } else { Mark::Mixed };
            assert_eq!(state(&b, stride, w, h, scale, COLOR), want, "scale {scale}: one pixel missing");
            // Its color but not opaque is not the sentinel.
            for y in ys.clone() {
                for x in xs.clone() {
                    put(&mut b, stride, x, y, [0x56, 0x34, 0x12, 254]);
                }
            }
            assert_eq!(state(&b, stride, w, h, scale, COLOR), Mark::Gone, "scale {scale}: translucent");
            // Another color is not it either.
            for y in ys.clone() {
                for x in xs.clone() {
                    put(&mut b, stride, x, y, [0x57, 0x34, 0x12, 255]);
                }
            }
            assert_eq!(state(&b, stride, w, h, scale, COLOR), Mark::Gone, "scale {scale}: one off");
        }
    }

    /// WPE 2.38 at 1.25 (measured): a 121 x 50 pixel buffer (97 x 40 CSS
    /// px) with the 4 CSS px box drawn on 115 to 119 and rows 45 to 49, the
    /// last column outside it: seen.
    #[test]
    fn a_sentinel_against_the_whole_css_pixels_is_seen() {
        let (w, h) = (121, 50);
        let (mut b, stride) = buf(w, h, 0);
        for y in 45..50 {
            for x in 115..120 {
                put(&mut b, stride, x, y, MARK);
            }
        }
        assert_eq!(state(&b, stride, w, h, 1.25, COLOR), Mark::Seen);
        put(&mut b, stride, 117, 47, [10, 20, 30, 255]);
        assert_eq!(state(&b, stride, w, h, 1.25, COLOR), Mark::Mixed, "a pixel inside it missing");
    }

    /// WPE 2.38 at 1.2 (measured): each side placed by its own end. A 110
    /// x 48 pixel buffer (92 x 40 CSS px) with the box on columns 106 to
    /// 109 (against the buffer's end) and rows 42 to 46 (against the whole
    /// CSS pixels), and a 96 x 110 one (80 x 92) with it on columns 90 to
    /// 94 and rows 106 to 109: seen.
    #[test]
    fn a_sentinel_placed_by_each_sides_own_end_is_seen() {
        for (w, h, xs, ys) in [(110, 48, 106..110, 42..47), (96, 110, 90..95, 106..110), (112, 48, 108..112, 42..47), (96, 116, 90..95, 112..116)] {
            let (mut b, stride) = buf(w, h, 0);
            for y in 0..h {
                for x in 0..w {
                    put(&mut b, stride, x, y, [10, 20, 30, 255]);
                }
            }
            for y in ys.clone() {
                for x in xs.clone() {
                    put(&mut b, stride, x, y, MARK);
                }
            }
            assert_eq!(state(&b, stride, w, h, 1.2, COLOR), Mark::Seen, "{w} x {h}");
            put(&mut b, stride, xs.end - 2, ys.end - 2, [10, 20, 30, 255]);
            assert_eq!(state(&b, stride, w, h, 1.2, COLOR), Mark::Mixed, "{w} x {h}: a pixel inside it missing");
        }
    }

    #[test]
    fn colors_skip_black_and_white_and_wrap() {
        let mut c = Colors::new(0xff_fffd);
        assert_eq!(c.next(), [0xff, 0xff, 0xfe]);
        assert_eq!(c.next(), [0, 0, 1], "white and black are skipped");
        let mut c = Colors::new(0x12_3456);
        assert_eq!(c.next(), [0x12, 0x34, 0x57]);
        assert_eq!(c.next(), [0x12, 0x34, 0x58]);
        assert_eq!(state(&[], 0, 0, 0, 1.0, COLOR), Mark::Gone);
    }
}
