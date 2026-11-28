//! What drawing an SVG may cost, known before anything is allocated.
//!
//! resvg draws every group that needs a layer (opacity under 1, a mask, a
//! clip path, a filter, a blend mode) into a pixmap of its own while its
//! parent's layer is alive, every filter keeps the result of each primitive
//! until the filter ends, a pattern is drawn into a tile of its full size,
//! and a mask, clip path or pattern shared by many users is drawn again for
//! each one. A few kilobytes of SVG can therefore ask for gigabytes, or for
//! more work than a machine does in a lifetime (a pattern in a pattern in a
//! pattern, every mask using the next one twice).
//!
//! [`check`] walks the parsed tree along resvg's own recursion (the same
//! transforms, the same layer sizes, the same limits on a layer) with plain
//! arithmetic, before the first pixmap exists, and answers an error when the
//! memory that resvg would hold at its peak, or the pixels it would touch,
//! pass a limit. The walk visits each node once per time it is drawn, so it
//! stops at [`MAX_SVG_VISITS`] and costs a few milliseconds even for a drawing
//! of 50,000 elements.
//!
//! This is an estimate that answers early and in plain words, not the limit
//! that holds. It knows layers, filters and tiles; it does not know what a
//! dash pattern, a shader, a gradient of many stops or the segments of a path
//! cost, and those can pass it by a factor of a thousand. What holds is the
//! process the drawing runs in ([`super::isolate`]): its heap and its clock end
//! whatever this walk let through.

use resvg::tiny_skia::Transform;
use resvg::usvg::filter::{Kind, Primitive};
use resvg::usvg::{Group, ImageKind, Node, NonZeroRect, Paint, Path, Tree};

use crate::runtime::jobs::JobErr;

/// The most memory a drawing may hold at once, its canvas included (768 MiB).
pub const MAX_SVG_BYTES: u64 = 768 << 20;
/// The most nodes a drawing may visit, each counted once per time it is drawn.
pub const MAX_SVG_VISITS: u64 = 4_000_000;
/// The most work a drawing may ask for: 16 billion units, where one unit is
/// the cost of touching one pixel once (about 0.6 ns on the machine the
/// weights below were measured on, see `calibration_svg` in `image_perf.rs`),
/// that is ten seconds. A fixed cost per node, layer, clip path, mask and
/// filter primitive stands for the allocation and set-up that does not depend
/// on size (a thousand small layers cost more than their pixels).
pub const MAX_SVG_WORK: u64 = 16_000_000_000;

/// Units per visited node.
const NODE_COST: u64 = 1_000;
/// A group layer: fixed, and per pixel (allocate, draw into, composite).
const LAYER_FIXED: u64 = 4_000;
const LAYER_PX: u64 = 8;
/// `clip::apply`: fixed, and per pixel of the layer.
const CLIP_FIXED: u64 = 8_000;
const CLIP_PX: u64 = 12;
/// `mask::apply`: fixed, and per pixel of the layer.
const MASK_FIXED: u64 = 12_000;
const MASK_PX: u64 = 14;
/// A filter primitive: fixed, plus its weight per pixel of the region.
const PRIM_FIXED: u64 = 30_000;
/// A pattern tile: fixed, and per pixel of the tile.
const TILE_FIXED: u64 = 3_000;
const TILE_PX: u64 = 6;
/// A raster picture: decoding per source pixel, drawing per target pixel.
const DECODE_PX: u64 = 10;
const DRAW_PX: u64 = 4;

/// The largest layer is `LAYER_BOUND` times the canvas in each direction
/// (resvg's `max_filter_bbox`).
const LAYER_BOUND: u64 = 5;

/// What pixmap a node draws on and how large a layer may become there.
#[derive(Clone, Copy)]
struct Target {
    w: u64,
    h: u64,
    bound_w: u64,
    bound_h: u64,
}

impl Target {
    /// A canvas of `w` x `h` with resvg's layer bound.
    fn canvas(w: u64, h: u64) -> Target {
        Target { w, h, bound_w: w.saturating_mul(LAYER_BOUND), bound_h: h.saturating_mul(LAYER_BOUND) }
    }

    /// A layer `w` x `h` inside the same render (the bound is the canvas's).
    fn layer(self, w: u64, h: u64) -> Target {
        Target { w, h, ..self }
    }

    /// A pixmap `w` x `h` whose render has no larger layers than itself.
    fn region(w: u64, h: u64) -> Target {
        Target { w, h, bound_w: w, bound_h: h }
    }
}

/// A limit reached before the walk ended.
enum Over {
    /// Visits or pixel work: the drawing would not end soon.
    Time,
}

struct Walk {
    visits: u64,
    work: u64,
}

fn bytes(w: u64, h: u64) -> u64 {
    w.saturating_mul(h).saturating_mul(4)
}

/// A float length as whole pixels, saturating (NaN and negative are 0).
fn px(v: f32) -> u64 {
    if v.is_finite() && v > 0.0 {
        v as u64
    } else if v.is_infinite() && v > 0.0 {
        u64::from(u32::MAX)
    } else {
        0
    }
}

/// The size of a layer for `bbox` (already in the target's coordinates): its
/// pixels, 4 more for anti-aliasing, within the bound.
fn layer_size(bbox: &NonZeroRect, t: Target) -> (u64, u64) {
    let w = px(bbox.width().ceil()).saturating_add(4).min(t.bound_w).max(1);
    let h = px(bbox.height().ceil()).saturating_add(4).min(t.bound_h).max(1);
    (w, h)
}

/// The weight of one filter primitive in units per pixel of its region
/// (`lw` x `lh`, scaled from user space by `sx` and `sy`), from the
/// measurements of `calibration_svg` (rounded up): the cheap ones touch each
/// pixel a few times, a blur ten times that, and a few grow with a parameter:
/// a kernel, the octaves of a noise (as many as the file names), or the window
/// of a morphology, which resvg walks in full for each pixel, up to the size
/// of the region.
fn weight(p: &Primitive, sx: f32, sy: f32, lw: u64, lh: u64) -> u64 {
    let window = |r: f32, s: f32, side: u64| px((r * s).ceil()).saturating_mul(2).min(side);
    match p.kind() {
        Kind::Flood(_) => 4,
        Kind::Offset(_) => 8,
        Kind::Merge(_) | Kind::Blend(_) | Kind::Composite(_) | Kind::Tile(_) | Kind::Image(_) => 16,
        Kind::ColorMatrix(_) | Kind::ComponentTransfer(_) => 16,
        Kind::GaussianBlur(_) => 56,
        Kind::DropShadow(_) => 80,
        Kind::ConvolveMatrix(fe) => 24 + 4 * u64::from(fe.matrix().columns()) * u64::from(fe.matrix().rows()),
        Kind::Morphology(fe) => {
            let (cols, rows) = (window(fe.radius_x().get(), sx, lw), window(fe.radius_y().get(), sy, lh));
            16u64.saturating_add(cols.saturating_mul(rows).saturating_mul(2))
        }
        Kind::DisplacementMap(_) | Kind::DiffuseLighting(_) | Kind::SpecularLighting(_) => 24,
        Kind::Turbulence(fe) => 64 + 48 * u64::from(fe.num_octaves()),
    }
}

impl Walk {
    fn visit(&mut self) -> Result<(), Over> {
        self.visits += 1;
        if self.visits > MAX_SVG_VISITS {
            return Err(Over::Time);
        }
        self.touch(NODE_COST)
    }

    /// Count work. It never stops the walk (the visits do): a drawing that is
    /// both too large and too slow is reported for its memory, which is the
    /// graver, so the walk goes on to know both.
    fn touch(&mut self, units: u64) -> Result<(), Over> {
        self.work = self.work.saturating_add(units);
        Ok(())
    }

    /// The peak memory of drawing the children of `g` one after the other.
    fn children(&mut self, g: &Group, ts: Transform, t: Target) -> Result<u64, Over> {
        let mut peak = 0;
        for n in g.children() {
            peak = peak.max(self.node(n, ts, t)?);
        }
        Ok(peak)
    }

    fn node(&mut self, n: &Node, ts: Transform, t: Target) -> Result<u64, Over> {
        self.visit()?;
        match n {
            Node::Group(g) => self.group(g, ts, t),
            Node::Path(p) => self.path(p, ts, t),
            Node::Image(i) => {
                if !i.is_visible() {
                    return Ok(0);
                }
                self.image(i.kind(), i.size(), ts, t)
            }
            Node::Text(x) => self.group(x.flattened(), ts, t),
        }
    }

    fn group(&mut self, g: &Group, ts: Transform, t: Target) -> Result<u64, Over> {
        let ts = ts.pre_concat(g.transform());
        if !g.should_isolate() {
            return self.children(g, ts, t);
        }
        let Some(bbox) = g.layer_bounding_box().transform(ts) else { return Ok(0) };
        let (lw, lh) = layer_size(&bbox, t);
        let layer = bytes(lw, lh);
        let lt = t.layer(lw, lh);
        // the layer is made, drawn into, and composited onto the parent
        self.touch(LAYER_FIXED + lw * lh * LAYER_PX)?;
        let mut inner = self.children(g, ts, lt)?;
        for f in g.filters() {
            inner = inner.max(self.filter(f.primitives(), layer, lw, lh, ts)?);
        }
        if let Some(c) = g.clip_path() {
            inner = inner.max(self.clip(c, ts, layer, lw, lh, lt)?);
        }
        if let Some(m) = g.mask() {
            inner = inner.max(self.mask(m, ts, layer, lw, lh, lt)?);
        }
        Ok(layer.saturating_add(inner))
    }

    /// The filters of a layer `lw` x `lh`: every primitive keeps a result
    /// the size of the filter region (the layer at most), and some copy more.
    fn filter(&mut self, prims: &[Primitive], layer: u64, lw: u64, lh: u64, ts: Transform) -> Result<u64, Over> {
        let (sx, sy) = ts.get_scale();
        let mut fe_root = 0;
        for p in prims {
            self.visit()?;
            self.touch(PRIM_FIXED.saturating_add((lw * lh).saturating_mul(weight(p, sx, sy, lw, lh))))?;
            if let Kind::Image(img) = p.kind() {
                // drawn on a pixmap of the region, with no layer larger than it
                fe_root = fe_root.max(self.children(img.root(), Transform::from_scale(sx, sy), Target::region(lw, lh))?);
            }
        }
        Ok(layer.saturating_mul(prims.len() as u64 + 6).saturating_add(fe_root))
    }

    /// `clip::apply` on a layer: a pixmap of the layer and a mask of a
    /// quarter of it, while the linked clip path and the children draw.
    fn clip(&mut self, c: &resvg::usvg::ClipPath, ts: Transform, layer: u64, lw: u64, lh: u64, t: Target) -> Result<u64, Over> {
        self.touch(CLIP_FIXED + lw * lh * CLIP_PX)?;
        let base = layer.saturating_mul(5) / 4;
        // the children are drawn with the clip path's own transform, the
        // linked clip path with the one the layer has
        let mut inner = self.clip_children(c.root(), ts.pre_concat(c.transform()), layer, lw, lh, t)?;
        if let Some(link) = c.clip_path() {
            inner = inner.max(self.clip(link, ts, layer, lw, lh, t)?);
        }
        Ok(base.saturating_add(inner))
    }

    /// `clip::draw_children`: paths fill (a pattern makes a tile), a child group
    /// that has a clip path of its own is drawn on a new pixmap of the layer.
    fn clip_children(&mut self, g: &Group, ts: Transform, layer: u64, lw: u64, lh: u64, t: Target) -> Result<u64, Over> {
        let mut peak = 0;
        for n in g.children() {
            self.visit()?;
            match n {
                Node::Path(p) if p.is_visible() => {
                    if let Some(f) = p.fill() {
                        peak = peak.max(self.paint(f.paint(), ts, t)?);
                    }
                }
                Node::Text(x) => peak = peak.max(self.clip_children(x.flattened(), ts, layer, lw, lh, t)?),
                Node::Group(cg) => {
                    let ts = ts.pre_concat(cg.transform());
                    if let Some(c) = cg.clip_path() {
                        self.touch(LAYER_FIXED + lw * lh * LAYER_PX)?;
                        let drawn = self.clip_children(cg, ts, layer, lw, lh, t)?;
                        let clipped = self.clip(c, ts, layer, lw, lh, t)?;
                        peak = peak.max(layer.saturating_add(drawn.max(clipped)));
                    } else {
                        peak = peak.max(self.clip_children(cg, ts, layer, lw, lh, t)?);
                    }
                }
                _ => {}
            }
        }
        Ok(peak)
    }

    /// `mask::apply` on a layer: a pixmap and an alpha mask, the mask's
    /// children drawn on the layer's size, and the linked mask.
    fn mask(&mut self, m: &resvg::usvg::Mask, ts: Transform, layer: u64, lw: u64, lh: u64, t: Target) -> Result<u64, Over> {
        self.touch(MASK_FIXED + lw * lh * MASK_PX)?;
        let base = layer.saturating_mul(3) / 2;
        let mut inner = self.children(m.root(), ts, t)?;
        if let Some(link) = m.mask() {
            inner = inner.max(self.mask(link, ts, layer, lw, lh, t)?);
        }
        Ok(base.saturating_add(inner))
    }

    fn path(&mut self, p: &Path, ts: Transform, t: Target) -> Result<u64, Over> {
        if !p.is_visible() {
            return Ok(0);
        }
        // a fill or a stroke touches the pixels of its box, within the target
        if let Some(r) = p.stroke_bounding_box().transform(ts) {
            let (w, h) = (px(r.width().ceil()).min(t.w), px(r.height().ceil()).min(t.h));
            self.touch(w.saturating_mul(h))?;
        }
        let mut peak = 0;
        if let Some(f) = p.fill() {
            peak = peak.max(self.paint(f.paint(), ts, t)?);
        }
        if let Some(s) = p.stroke() {
            peak = peak.max(self.paint(s.paint(), ts, t)?);
        }
        Ok(peak)
    }

    /// A pattern paint: a tile of `rect * scale` with no clamp, and the
    /// pattern's children drawn on it, once for each fill or stroke that uses it.
    fn paint(&mut self, paint: &Paint, ts: Transform, t: Target) -> Result<u64, Over> {
        let Paint::Pattern(pat) = paint else { return Ok(0) };
        let (sx, sy) = ts.pre_concat(pat.transform()).get_scale();
        let rect = pat.rect();
        let (tw, th) = (px((rect.width() * sx).round()), px((rect.height() * sy).round()));
        if tw == 0 || th == 0 || tw > u64::from(u32::MAX) || th > u64::from(u32::MAX) {
            // resvg makes no tile of this size and draws nothing
            return Ok(0);
        }
        self.touch(TILE_FIXED.saturating_add(tw.saturating_mul(th).saturating_mul(TILE_PX)))?;
        let inner = self.children(pat.root(), Transform::from_scale(sx, sy), t.layer(tw, th))?;
        Ok(bytes(tw, th).saturating_add(inner))
    }

    fn image(&mut self, kind: &ImageKind, size: resvg::usvg::Size, ts: Transform, t: Target) -> Result<u64, Over> {
        match kind {
            ImageKind::SVG(tree) => {
                // a pixmap of the target's size, then a render of its own, whose layers are bounded by it
                self.touch(LAYER_FIXED.saturating_add(t.w.saturating_mul(t.h).saturating_mul(LAYER_PX)))?;
                let inner = self.children(tree.root(), ts, Target::canvas(t.w, t.h))?;
                Ok(bytes(t.w, t.h).saturating_add(inner))
            }
            _ => {
                // a raster picture is decoded whole: its pixmap and the decoder's own copies
                let (w, h) = (px(size.width().ceil()), px(size.height().ceil()));
                self.touch(w.saturating_mul(h).saturating_mul(DECODE_PX).saturating_add(t.w.saturating_mul(t.h).saturating_mul(DRAW_PX)))?;
                Ok(bytes(w, h).saturating_mul(3))
            }
        }
    }
}

/// Whether drawing `tree` at `ts` on a canvas of `w` x `h` stays within the
/// limits. Called before the pixmap is made.
pub fn check(tree: &Tree, ts: Transform, w: u32, h: u32) -> Result<(), JobErr> {
    check_with(tree, ts, w, h, 0)
}

/// As [`check`] when the tree itself already holds `tree_bytes`: they count
/// against the memory of the drawing.
pub fn check_with(tree: &Tree, ts: Transform, w: u32, h: u32, tree_bytes: u64) -> Result<(), JobErr> {
    let mut walk = Walk { visits: 0, work: 0 };
    let canvas = bytes(u64::from(w), u64::from(h));
    let peak = match walk.children(tree.root(), ts, Target::canvas(u64::from(w), u64::from(h))) {
        Ok(p) => p,
        Err(Over::Time) => return Err(JobErr::Err("the SVG takes too long to draw".into())),
    };
    let total = canvas.saturating_add(peak).saturating_add(tree_bytes);
    if total > MAX_SVG_BYTES {
        return Err(JobErr::Err(format!(
            "the SVG needs too much memory to draw: {} MB (the limit is {} MB)",
            total.min(u64::from(u32::MAX) << 20) >> 20,
            MAX_SVG_BYTES >> 20
        )));
    }
    if walk.work > MAX_SVG_WORK {
        return Err(JobErr::Err("the SVG takes too long to draw".into()));
    }
    Ok(())
}
