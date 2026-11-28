//! How big an image is shown, in pixels and in cells. The rule (D4):
//!
//! The intended size is the output's metadata width and height for its MIME
//! type when given (when only one is given the other follows the pixels'
//! aspect ratio), else the image's own pixels. It is scaled down, never up,
//! to at most `max_cols` columns wide, at most `max_rows` rows tall when
//! given (`image_rows`), and at most 297 columns and 297 rows (the
//! placeholder diacritic table ends there), rounded, at least 1 px.
//! `cols = ceil(disp_w / cell_w)`, `rows = ceil(disp_h / cell_h)`. The image
//! is drawn 1:1 at the top left of a `cols*cell_w x rows*cell_h` canvas and
//! the rest of the canvas is transparent. Rounding is `floor(x + 0.5)`, as
//! the Lua side (`Image.fit`) writes it.

/// The most rows or columns of a placeholder image.
pub const MAX_CELLS: u32 = 297;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fit {
    pub disp_w: u32,
    pub disp_h: u32,
    pub cols: u32,
    pub rows: u32,
}

fn round(x: f64) -> u32 {
    // floor(x + 0.5) as the Lua side writes it, at least 1
    (x + 0.5).floor().clamp(1.0, u32::MAX as f64) as u32
}

#[allow(clippy::too_many_arguments)]
pub fn fit(
    px_w: u32,
    px_h: u32,
    meta_w: Option<u32>,
    meta_h: Option<u32>,
    max_cols: u32,
    max_rows: Option<u32>,
    cell_w: u32,
    cell_h: u32,
) -> Fit {
    let (px_w, px_h) = (px_w.max(1), px_h.max(1));
    let (cell_w, cell_h) = (cell_w.max(1), cell_h.max(1));
    let (iw, ih) = match (meta_w.filter(|&v| v > 0), meta_h.filter(|&v| v > 0)) {
        (Some(w), Some(h)) => (w as f64, h as f64),
        (Some(w), None) => (w as f64, round(w as f64 * px_h as f64 / px_w as f64) as f64),
        (None, Some(h)) => (round(h as f64 * px_w as f64 / px_h as f64) as f64, h as f64),
        (None, None) => (px_w as f64, px_h as f64),
    };
    let max_w = max_cols.clamp(1, MAX_CELLS) as f64 * cell_w as f64;
    let max_h = max_rows.unwrap_or(MAX_CELLS).clamp(1, MAX_CELLS) as f64 * cell_h as f64;
    let s = (max_w / iw).min(max_h / ih).min(1.0);
    let (dw, dh) = if s >= 1.0 { (round(iw), round(ih)) } else { (round(iw * s), round(ih * s)) };
    Fit { disp_w: dw, disp_h: dh, cols: dw.div_ceil(cell_w), rows: dh.div_ceil(cell_h) }
}
