//! Text mode: the picture as runs of half blocks. A cell is a column of
//! two pixels: the upper one is the foreground (`▀`), the lower one the
//! background. The image is scaled so that one cell is one pixel wide and
//! two pixels high, composited over the canvas colour, and cells with the
//! same two colours next to each other form one run.
//!
//! Asked for with PREPARE flags bit 4, the answer also holds a block
//! character for every cell, for the cells no highlight group is left for
//! (`blocks.rs`): the picture once more at 8 x 8 samples a cell.

use super::blocks;
use super::decode::Rgba;
use super::resize::Scaler;
use super::wire::{err, PrepReq};
use crate::runtime::jobs::JobErr;

/// Composite `scaled` (premultiplied-free straight RGBA, `tw` x `th`) over
/// the canvas colour `bg` on a grid of `cols` x `2*rows` pixels; the image sits
/// at the top left and the rest of the grid is the canvas colour.
fn grid(scaled: &[u8], tw: usize, th: usize, cols: usize, rows2: usize, bg: [u8; 3]) -> Vec<[u8; 3]> {
    let mut g = vec![bg; cols * rows2];
    for y in 0..th.min(rows2) {
        for x in 0..tw.min(cols) {
            let p = &scaled[(y * tw + x) * 4..(y * tw + x) * 4 + 4];
            let a = p[3] as u32;
            let mix = |c: u8, b: u8| ((c as u32 * a + b as u32 * (255 - a) + 127) / 255) as u8;
            g[y * cols + x] = [mix(p[0], bg[0]), mix(p[1], bg[1]), mix(p[2], bg[2])];
        }
    }
    g
}

/// The xterm 256-color index nearest to `c` among the color cube (16..=231)
/// and the gray ramp (232..=255); the 16 system colors vary by terminal and
/// are not used. A tie goes to the cube.
pub fn nearest_256(c: [u8; 3]) -> u8 {
    const LEVELS: [u8; 6] = [0, 95, 135, 175, 215, 255];
    let near_level = |v: u8| -> usize {
        let mut best = 0;
        let mut bd = i32::MAX;
        for (i, &l) in LEVELS.iter().enumerate() {
            let d = (v as i32 - l as i32).abs();
            if d < bd {
                bd = d;
                best = i;
            }
        }
        best
    };
    let (ri, gi, bi) = (near_level(c[0]), near_level(c[1]), near_level(c[2]));
    let cube = [LEVELS[ri], LEVELS[gi], LEVELS[bi]];
    let dist = |a: [u8; 3], b: [u8; 3]| -> i32 {
        (0..3).map(|i| (a[i] as i32 - b[i] as i32).pow(2)).sum()
    };
    let cube_idx = 16 + 36 * ri + 6 * gi + bi;
    // grays 232..=255 are 8, 18, ..., 238
    let avg = (c[0] as i32 + c[1] as i32 + c[2] as i32) / 3;
    let gk = (((avg - 8) as f64 / 10.0).round() as i32).clamp(0, 23);
    let gv = (8 + 10 * gk) as u8;
    let gray = [gv, gv, gv];
    if dist(c, gray) < dist(c, cube) {
        (232 + gk) as u8
    } else {
        cube_idx as u8
    }
}

/// The block character of every cell, row by row: the picture scaled to `8 * tw` x `4 * th` samples
/// over a field of `8 * cols` x `8 * rows` (a sample past the picture is the canvas), each sample its colour
/// composited over `bg` by its alpha as `grid` does, a cell of 8 x 8 of them.
fn block_bytes(src: &mut Rgba, scaler: &mut Scaler, tw: usize, th: usize, cols: usize, rows: usize, bg: [u8; 3]) -> Result<Vec<u8>, JobErr> {
    if cols * rows > blocks::MAX_CELLS {
        return err(format!("block characters for {cols} x {rows} cells: the limit is {} cells", blocks::MAX_CELLS));
    }
    let (sw, sh) = (8 * tw, 4 * th);
    let big = scaler.scaled(src, sw as u32, sh as u32)?;
    let width = 8 * cols;
    let mut strip = vec![bg; 8 * width];
    let mut out = Vec::with_capacity(cols * rows);
    for r in 0..rows {
        // the 8 sample rows of this cell row
        for y in 0..8 {
            let row = &mut strip[y * width..(y + 1) * width];
            let sy = 8 * r + y;
            if sy < sh {
                for (x, v) in row.iter_mut().enumerate().take(sw.min(width)) {
                    let p = &big[(sy * sw + x) * 4..(sy * sw + x) * 4 + 4];
                    let a = p[3] as u32;
                    let mix = |c: u8, b: u8| ((c as u32 * a + b as u32 * (255 - a) + 127) / 255) as u8;
                    *v = [mix(p[0], bg[0]), mix(p[1], bg[1]), mix(p[2], bg[2])];
                }
            } else {
                row.fill(bg);
            }
        }
        out.extend_from_slice(&blocks::characters(&strip, cols, 1, bg));
    }
    Ok(out)
}

/// The JIT1 answer for a PREPARE of mode text; JIT2 (the same bytes and a byte a cell) when the
/// request asks for the block characters.
pub fn render(src: &mut Rgba, req: &PrepReq, scaler: &mut Scaler) -> Result<Vec<u8>, JobErr> {
    let cols = req.cols as usize;
    let rows = req.rows as usize;
    let rows2 = rows * 2;
    // one cell is cell_w x cell_h pixels; a text pixel is cell_w x cell_h/2
    let tw = ((req.disp_w as f64 / req.cell_w as f64).round() as usize).clamp(1, cols);
    let th = ((req.disp_h as f64 / (req.cell_h as f64 / 2.0)).round() as usize).clamp(1, rows2);
    let scaled = scaler.scaled(src, tw as u32, th as u32)?;
    let bg = [(req.bg_rgb >> 16) as u8, (req.bg_rgb >> 8) as u8, req.bg_rgb as u8];
    let g = grid(&scaled, tw, th, cols, rows2, bg);
    let mut out = Vec::with_capacity(8 + rows * (2 + 10));
    out.extend_from_slice(b"JIT1");
    out.extend_from_slice(&req.cols.to_le_bytes());
    out.extend_from_slice(&req.rows.to_le_bytes());
    let mut cache: std::collections::HashMap<[u8; 3], u8> = std::collections::HashMap::new();
    let mut n256 = |c: [u8; 3]| *cache.entry(c).or_insert_with(|| nearest_256(c));
    for r in 0..rows {
        let mut runs: Vec<(u16, [u8; 3], [u8; 3])> = Vec::new();
        for x in 0..cols {
            let fg = g[(2 * r) * cols + x];
            let bgc = g[(2 * r + 1) * cols + x];
            match runs.last_mut() {
                Some(l) if l.1 == fg && l.2 == bgc => l.0 += 1,
                _ => runs.push((1, fg, bgc)),
            }
        }
        out.extend_from_slice(&(runs.len() as u16).to_le_bytes());
        for (count, fg, bgc) in runs {
            out.extend_from_slice(&count.to_le_bytes());
            out.extend_from_slice(&fg);
            out.extend_from_slice(&bgc);
            out.push(n256(fg));
            out.push(n256(bgc));
        }
    }
    if req.blocks() {
        out[3] = b'2';
        out.extend_from_slice(&block_bytes(src, scaler, tw, th, cols, rows, bg)?);
    }
    Ok(out)
}
