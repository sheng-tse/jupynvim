//! Block characters for a text cell that gets no highlight group.
//!
//! Text mode draws a cell as the upper half block in two colours. When
//! Neovim's table of highlight groups has no id left for a cell's colours,
//! the cell is drawn in the terminal's default colours instead, as the block
//! character that keeps what the cell holds over the canvas. A cell is 8 x 8
//! samples of the picture, each its colour over the canvas colour.
//!
//! - Quantities, integers in thousandths of a step of 255 (BT.601):
//!   `Y = 299 r + 587 g + 114 b`, `Cb = -169 r - 331 g + 500 b`,
//!   `Cr = 500 r - 419 g - 81 b`. The canvas is dark when its `Y` is under
//!   128,000. For a sample, `o` is its brightness toward the ink (`Y - Yc` on
//!   a dark canvas, `Yc - Y` on a light one), `c` how far its colour is from
//!   the canvas's (`max(|Cb - Cbc|, |Cr - Crc|)`), and `v = o` when
//!   `|o| >= c`, else `c`: how far it lies toward the ink, by brightness or by
//!   colour, with paper (the far side of the canvas from the ink) below 0.
//! - Parts: the 28 two-part block characters (their ink areas on the 8 x 8
//!   grid), the 8 sample rows and the 8 sample columns. For a part of `n`
//!   samples and each quantity, `D = 64 S - n T` (`S` its sum over the part,
//!   `T` over the cell): the part's mean and the rest's differ by
//!   `|D| / (n (64 - n))`.
//! - A cell has structure when a part differs from the rest by ten steps or
//!   more in brightness, Cb or Cr (`|D| >= EDGE_MIN n (64 - n)`), or when it
//!   holds marks on flat paper: on one of `Y`, Cb, Cr, at least `PAPER_COUNT`
//!   samples lie within `FLAT` of the cell's least (or largest) value and
//!   `MARK_COUNT` or more lie `MARK_MIN` or more above (or below) it.
//! - A cell with structure is the shape that separates the three axes best,
//!   the largest `(D_o^2 + D_Cb^2 + D_Cr^2) / (n (64 - n))`, among the shapes
//!   whose ink lies toward the ink: the first of `D_v`, `D_o`, `D_Cb` that is
//!   not 0 is positive. Compared exactly; equal, the lowest code point; none,
//!   its tone. (`D_Cr` needs no place in that order: `D_o` and `D_Cb` are both
//!   0 only for a part whose `64 S - n T` of r, g and b is a multiple of
//!   (165617, -84383, 117), and the first such multiple a part of a multiple
//!   of 8 samples can have, 1,324,936 in r, is past any cell's 261,120.)
//! - Any other cell is the tone of its mean `v` from the canvas at five
//!   levels: a space, the three shades and the full block.
//!
//! So an edge ten steps wide on any axis is a shape, a faint line or dot on
//! flat paper is a shape, an area a tone away toward the ink or in colour is a
//! tone, and paper stays paper. Integers only, so the bytes are the same on
//! every platform. A byte is 0 for a space and k from 1 to 32 for the
//! character U+257F + k (U+2580 to U+259F).

/// Ten steps of 255 between a part of a cell and the rest, on one of the three axes.
pub const EDGE_MIN: i64 = 10_000;

/// Paper: at least half of the cell's samples...
pub const PAPER_COUNT: usize = 32;

/// ...lie within one step of the least or of the largest value on an axis...
pub const FLAT: i64 = 1_000;

/// ...and a mark is a sample four steps or more from that value...
pub const MARK_MIN: i64 = 4_000;

/// ...of which a cell holds four or more.
pub const MARK_COUNT: usize = 4;

/// The most cells of one answer. The plugin's boxes are at most 297 x 297;
/// this is four times that, so a request that is not the plugin's cannot ask
/// for a field of samples past what memory holds.
pub const MAX_CELLS: usize = 400_000;

/// How many two-part block characters there are: U+2580 to U+259F are 32,
/// less the full block and the three shades.
pub const SHAPE_COUNT: usize = 28;

/// The bytes of the tones from the canvas outward: a space, U+2591, U+2592,
/// U+2593 and the full block U+2588.
const TONES: [u8; 5] = [0, 18, 19, 20, 9];

/// A part of the 8 x 8 grid, by where it lies.
#[derive(Clone, Copy)]
enum Part {
    /// sample rows `a..b`
    Rows(u8, u8),
    /// sample columns `a..b`
    Cols(u8, u8),
    /// the quadrants whose bits are set: 1 upper left, 2 upper right, 4 lower left, 8 lower right
    Quads(u8),
}

use Part::{Cols, Quads, Rows};

/// The 28 shapes in code point order, each with the byte of its character.
const PARTS: [(u8, Part); SHAPE_COUNT] = [
    (1, Rows(0, 4)),   // U+2580 upper half
    (2, Rows(7, 8)),   // U+2581 lower one eighth
    (3, Rows(6, 8)),   // U+2582
    (4, Rows(5, 8)),   // U+2583
    (5, Rows(4, 8)),   // U+2584 lower half
    (6, Rows(3, 8)),   // U+2585
    (7, Rows(2, 8)),   // U+2586
    (8, Rows(1, 8)),   // U+2587 lower seven eighths
    (10, Cols(0, 7)),  // U+2589 left seven eighths
    (11, Cols(0, 6)),  // U+258A
    (12, Cols(0, 5)),  // U+258B
    (13, Cols(0, 4)),  // U+258C left half
    (14, Cols(0, 3)),  // U+258D
    (15, Cols(0, 2)),  // U+258E
    (16, Cols(0, 1)),  // U+258F left one eighth
    (17, Cols(4, 8)),  // U+2590 right half
    (21, Rows(0, 1)),  // U+2594 upper one eighth
    (22, Cols(7, 8)),  // U+2595 right one eighth
    (23, Quads(4)),    // U+2596 lower left
    (24, Quads(8)),    // U+2597 lower right
    (25, Quads(1)),    // U+2598 upper left
    (26, Quads(13)),   // U+2599 upper left, lower left and lower right
    (27, Quads(9)),    // U+259A upper left and lower right
    (28, Quads(7)),    // U+259B upper left, upper right and lower left
    (29, Quads(11)),   // U+259C upper left, upper right and lower right
    (30, Quads(2)),    // U+259D upper right
    (31, Quads(6)),    // U+259E upper right and lower left
    (32, Quads(14)),   // U+259F upper right, lower left and lower right
];

/// The ink of a part as 64 bits, bit `8 * y + x`.
const fn ink(p: Part) -> u64 {
    let mut m = 0u64;
    let mut y = 0;
    while y < 8 {
        let mut x = 0;
        while x < 8 {
            let on = match p {
                Rows(a, b) => y >= a as usize && y < b as usize,
                Cols(a, b) => x >= a as usize && x < b as usize,
                Quads(q) => q >> ((y / 4) * 2 + x / 4) & 1 == 1,
            };
            if on {
                m |= 1 << (8 * y + x);
            }
            x += 1;
        }
        y += 1;
    }
    m
}

const fn shapes() -> [(u8, u64); SHAPE_COUNT] {
    let mut out = [(0u8, 0u64); SHAPE_COUNT];
    let mut i = 0;
    while i < SHAPE_COUNT {
        out[i] = (PARTS[i].0, ink(PARTS[i].1));
        i += 1;
    }
    out
}

/// The byte of each shape's character and its ink as 64 bits, in code point order.
pub const SHAPES: [(u8, u64); SHAPE_COUNT] = shapes();

/// `[Y, Cb, Cr]` of a colour, in thousandths of a step of 255.
fn ycc(c: [u8; 3]) -> [i64; 3] {
    let (r, g, b) = (c[0] as i64, c[1] as i64, c[2] as i64);
    [299 * r + 587 * g + 114 * b, -169 * r - 331 * g + 500 * b, 500 * r - 419 * g - 81 * b]
}

/// Marks on flat paper: on one of `o`, Cb, Cr (`o` is `Y` or its mirror, so the same gate as on `Y`), at least
/// `PAPER_COUNT` samples within `FLAT` of the least value and `MARK_COUNT` or more `MARK_MIN` or more above it, or
/// the same from the largest value down. `q` holds `[v, o, Cb, Cr]` of each sample.
fn marks_on_flat_paper(q: &[[i64; 4]; 64]) -> bool {
    for a in 1..4 {
        let (mut lo, mut hi) = (i64::MAX, i64::MIN);
        for s in q {
            lo = lo.min(s[a]);
            hi = hi.max(s[a]);
        }
        let (mut near_lo, mut far_lo, mut near_hi, mut far_hi) = (0usize, 0usize, 0usize, 0usize);
        for s in q {
            let (up, down) = (s[a] - lo, hi - s[a]);
            near_lo += (up <= FLAT) as usize;
            far_lo += (up >= MARK_MIN) as usize;
            near_hi += (down <= FLAT) as usize;
            far_hi += (down >= MARK_MIN) as usize;
        }
        if (near_lo >= PAPER_COUNT && far_lo >= MARK_COUNT) || (near_hi >= PAPER_COUNT && far_hi >= MARK_COUNT) {
            return true;
        }
    }
    false
}

/// The byte of one cell of 8 x 8 samples (row by row), each its colour over the canvas colour `canvas`.
pub fn cell(samples: &[[u8; 3]; 64], canvas: [u8; 3]) -> u8 {
    let k = ycc(canvas);
    let dark = k[0] < 128_000;
    // [v, o, Cb, Cr] of each sample, and their sums over the 8 rows, the 8 columns and the 4 quadrants, once
    let mut q = [[0i64; 4]; 64];
    let mut rows = [[0i64; 4]; 8];
    let mut cols = [[0i64; 4]; 8];
    let mut quad = [[0i64; 4]; 4];
    for y in 0..8 {
        for x in 0..8 {
            let s = ycc(samples[8 * y + x]);
            let o = if dark { s[0] - k[0] } else { k[0] - s[0] };
            let c = (s[1] - k[1]).abs().max((s[2] - k[2]).abs());
            let v = if o.abs() >= c { o } else { c };
            let a = [v, o, s[1], s[2]];
            q[8 * y + x] = a;
            for j in 0..4 {
                rows[y][j] += a[j];
                cols[x][j] += a[j];
                quad[(y / 4) * 2 + x / 4][j] += a[j];
            }
        }
    }
    let mut total = [0i64; 4];
    for r in &rows {
        for j in 0..4 {
            total[j] += r[j];
        }
    }
    // D of each quantity for a part of n samples whose sums are s
    let d_of = |s: [i64; 4], n: i64| -> [i64; 4] { [64 * s[0] - n * total[0], 64 * s[1] - n * total[1], 64 * s[2] - n * total[2], 64 * s[3] - n * total[3]] };
    // ten steps or more between the part and the rest in brightness, Cb or Cr
    let edge = |d: &[i64; 4], n: i64| -> bool {
        let w = EDGE_MIN * n * (64 - n);
        d[1].abs() >= w || d[2].abs() >= w || d[3].abs() >= w
    };
    let mut structure = false;
    for j in 0..8 {
        structure |= edge(&d_of(rows[j], 8), 8) || edge(&d_of(cols[j], 8), 8);
    }
    // the shape with the largest (D_o^2 + D_Cb^2 + D_Cr^2) / (n (64 - n)) whose ink lies toward the ink: (score, w, byte)
    let mut best: Option<(u128, u128, u8)> = None;
    for (i, &(byte, ink)) in SHAPES.iter().enumerate() {
        let n = ink.count_ones() as i64;
        let mut s = [0i64; 4];
        for j in 0..4 {
            s[j] = match PARTS[i].1 {
                Rows(a, b) => rows[a as usize..b as usize].iter().map(|r| r[j]).sum(),
                Cols(a, b) => cols[a as usize..b as usize].iter().map(|c| c[j]).sum(),
                Quads(m) => (0..4).filter(|t| m >> t & 1 == 1).map(|t| quad[t][j]).sum(),
            };
        }
        let d = d_of(s, n);
        structure |= edge(&d, n);
        // the ink lies toward the ink: the first of D_v, D_o, D_Cb that is not 0 is positive
        if !d[..3].iter().find(|&&x| x != 0).is_some_and(|&x| x > 0) {
            continue;
        }
        let score = (d[1].unsigned_abs() as u128).pow(2) + (d[2].unsigned_abs() as u128).pow(2) + (d[3].unsigned_abs() as u128).pow(2);
        let w = (n * (64 - n)) as u128;
        // score / w against the best's, cross-multiplied; equal keeps the earlier (lower code point)
        if best.map_or(true, |(bs, bw, _)| score * bw > bs * w) {
            best = Some((score, w, byte));
        }
    }
    if !structure {
        structure = marks_on_flat_paper(&q);
    }
    if structure {
        if let Some((_, _, byte)) = best {
            return byte;
        }
    }
    // the tone: how far the mean v is from the canvas toward the far end (a dark canvas's Y is under 128,000 and a
    // light one's at least that, and Y is at most 255,000: den is never 0)
    let den = if dark { 64 * (255_000 - k[0]) } else { 64 * k[0] };
    let num = total[0].clamp(0, den);
    TONES[((8 * num + den) / (2 * den)) as usize]
}

/// The bytes of a picture's cells, row by row. `field` is the colours of `8 * cols` x `8 * rows` samples (row by
/// row), each over the canvas colour `canvas`.
pub fn characters(field: &[[u8; 3]], cols: usize, rows: usize, canvas: [u8; 3]) -> Vec<u8> {
    let width = 8 * cols;
    let mut out = Vec::with_capacity(cols * rows);
    let mut samples = [[0u8; 3]; 64];
    for r in 0..rows {
        for c in 0..cols {
            for y in 0..8 {
                let at = (8 * r + y) * width + 8 * c;
                samples[8 * y..8 * y + 8].copy_from_slice(&field[at..at + 8]);
            }
            out.push(cell(&samples, canvas));
        }
    }
    out
}
