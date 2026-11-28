// Copyright 2019 the Resvg Authors
// SPDX-License-Identifier: Apache-2.0 OR MIT

use svgtypes::{Length, LengthUnit as Unit};

use super::converter;
use super::svgtree::{AId, SvgNode};
use crate::Units;

#[inline(never)]
pub(crate) fn convert_length(
    length: Length,
    node: SvgNode,
    aid: AId,
    object_units: Units,
    state: &converter::State,
) -> f32 {
    let dpi = state.opt.dpi;
    let n = length.number as f32;
    match length.unit {
        Unit::None | Unit::Px => n,
        Unit::Em => n * resolve_font_size(node, state),
        Unit::Ex => n * resolve_font_size(node, state) / 2.0,
        Unit::In => n * dpi,
        Unit::Cm => n * dpi / 2.54,
        Unit::Mm => n * dpi / 25.4,
        Unit::Pt => n * dpi / 72.0,
        Unit::Pc => n * dpi / 6.0,
        Unit::Percent => {
            if object_units == Units::ObjectBoundingBox {
                n / 100.0
            } else {
                let view_box = state.view_box;

                match aid {
                    AId::Cx
                    | AId::Dx
                    | AId::Fx
                    | AId::MarkerWidth
                    | AId::RefX
                    | AId::Rx
                    | AId::Width
                    | AId::X
                    | AId::X1
                    | AId::X2 => convert_percent(length, view_box.width()),
                    AId::Cy
                    | AId::Dy
                    | AId::Fy
                    | AId::Height
                    | AId::MarkerHeight
                    | AId::RefY
                    | AId::Ry
                    | AId::Y
                    | AId::Y1
                    | AId::Y2 => convert_percent(length, view_box.height()),
                    _ => {
                        let mut vb_len = view_box.width().powi(2) + view_box.height().powi(2);
                        vb_len = (vb_len / 2.0).sqrt();
                        convert_percent(length, vb_len)
                    }
                }
            }
        }
    }
}

pub(crate) fn convert_user_length(
    length: Length,
    node: SvgNode,
    aid: AId,
    state: &converter::State,
) -> f32 {
    convert_length(length, node, aid, Units::UserSpaceOnUse, state)
}

#[inline(never)]
pub(crate) fn convert_list(node: SvgNode, aid: AId, state: &converter::State) -> Option<Vec<f32>> {
    if let Some(text) = node.attribute::<&str>(aid) {
        let mut num_list = Vec::new();
        for length in svgtypes::LengthListParser::from(text).flatten() {
            num_list.push(convert_user_length(length, node, aid, state));
        }

        Some(num_list)
    } else {
        None
    }
}

fn convert_percent(length: Length, base: f32) -> f32 {
    base * (length.number as f32) / 100.0
}

#[inline(never)]
pub(crate) fn resolve_font_size(node: SvgNode, state: &converter::State) -> f32 {
    font_size_state(node, state).px
}

/// The font size of `node` as a browser computes it down the tree.
pub(crate) fn font_size_state(node: SvgNode, state: &converter::State) -> FontSize {
    let nodes: Vec<_> = node.ancestors().collect();
    let mut font_size = FontSize::initial(state.opt.font_size);
    for n in nodes.iter().rev().skip(1) {
        // skip Root
        font_size = font_size.child(
            n.attribute(AId::FontSize),
            n.attribute(AId::FontFamily),
            state.opt.dpi,
            state.opt.font_size,
        );
    }

    font_size
}

/// `medium` and the names around it, in pixels, as CSS and browsers have them:
/// from `xx-small` to `xxx-large`, for a text in general and for one whose
/// family is the generic `monospace`.
const KEYWORD_SIZES: [[f32; 8]; 2] = [
    [9.0, 10.0, 13.0, 16.0, 18.0, 24.0, 32.0, 48.0],
    [9.0, 10.0, 12.0, 13.0, 16.0, 20.0, 26.0, 39.0],
];
const KEYWORDS: [&str; 8] = ["xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large"];

/// The medium size of `monospace` over the medium size of anything else.
const MONOSPACE_SCALE: f32 = 13.0 / 16.0;

/// A computed `font-size`, with what a child's needs to know of it. A text
/// whose family is the generic `monospace`, and nothing else, has a smaller
/// default size, unless a size in absolute units was set on the way down.
#[derive(Clone, Copy, Debug)]
pub(crate) struct FontSize {
    pub(crate) px: f32,
    keyword: Option<usize>,
    absolute: bool,
    monospace: bool,
}

impl FontSize {
    pub(crate) fn initial(base: f32) -> FontSize {
        FontSize { px: base, keyword: Some(3), absolute: false, monospace: false }
    }

    /// The font size of a child that declares this `font-size` and this `font-family`.
    pub(crate) fn child(self, size: Option<&str>, family: Option<&str>, dpi: f32, base: f32) -> FontSize {
        let monospace = family.map_or(self.monospace, is_monospace);
        let mut out = FontSize { monospace, ..self };

        if let Some(size) = size {
            let relative = |px: f32| FontSize { px, keyword: None, absolute: self.absolute, monospace };
            let absolute = |px: f32| FontSize { px, keyword: None, absolute: true, monospace };
            out = match size.parse::<Length>() {
                Ok(length) => {
                    let n = length.number as f32;
                    match length.unit {
                        Unit::None | Unit::Px => absolute(n),
                        Unit::Em => relative(n * self.px),
                        Unit::Ex => relative(n * self.px / 2.0),
                        Unit::In => absolute(n * dpi),
                        Unit::Cm => absolute(n * dpi / 2.54),
                        Unit::Mm => absolute(n * dpi / 25.4),
                        Unit::Pt => absolute(n * dpi / 72.0),
                        Unit::Pc => absolute(n * dpi / 6.0),
                        // If `font-size` has percent units that it's value
                        // is relative to the parent node `font-size`.
                        Unit::Percent => relative(n * self.px * 0.01),
                    }
                }
                Err(_) => {
                    let name = size.to_ascii_lowercase();
                    match name.as_str() {
                        "larger" => relative(self.px * 1.2),
                        "smaller" => relative(self.px / 1.2),
                        _ => match KEYWORDS.iter().position(|k| *k == name) {
                            Some(k) => FontSize {
                                px: keyword_size(k, monospace, base),
                                keyword: Some(k),
                                absolute: false,
                                monospace,
                            },
                            None => {
                                log::warn!("Invalid 'font-size' value: '{}'.", size);
                                out
                            }
                        },
                    }
                }
            };
        }

        if !out.absolute && monospace != self.monospace {
            out.px = match out.keyword {
                Some(k) => keyword_size(k, monospace, base),
                None if monospace => out.px * MONOSPACE_SCALE,
                None => out.px / MONOSPACE_SCALE,
            };
        }

        out
    }
}

fn keyword_size(keyword: usize, monospace: bool, base: f32) -> f32 {
    KEYWORD_SIZES[monospace as usize][keyword] * base / 16.0
}

/// Whether a `font-family` is the generic `monospace` alone: with any other
/// name in the list, even `monospace` again, a browser keeps the usual size.
fn is_monospace(family: &str) -> bool {
    family.trim().eq_ignore_ascii_case("monospace")
}
