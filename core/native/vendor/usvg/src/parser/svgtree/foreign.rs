//! The HTML inside a `foreignObject`, read for its text: which elements hold
//! what, and what CSS says of each. The style sheets of the SVG and the
//! elements themselves are only at hand while the document is read, so this
//! is done here; `parser::foreign` lays the text out and draws it.

use std::str::FromStr;

use roxmltree::Error;
use simplecss::StyleSheet;
use svgtypes::{Color, FontShorthand};

use super::css_value;
use super::parse::declarations_of;
use super::Document;

/// How deep HTML is followed. Text deeper than this is left out.
const MAX_DEPTH: u32 = 128;

/// What an element of the HTML holds.
pub(crate) enum Item {
    Text(Box<str>),
    Element(Element),
}

/// An element of the HTML.
pub(crate) struct Element {
    /// Its name in lower case.
    pub(crate) tag: Box<str>,
    declared: Vec<Declared>,
    pub(crate) items: Vec<Item>,
}

struct Declared {
    name: &'static str,
    value: Box<str>,
    important: bool,
}

impl Element {
    /// What the cascade of the SVG's style sheets gives for `name`, one of [`READ`].
    pub(crate) fn declared(&self, name: &str) -> Option<&str> {
        self.declared.iter().find(|d| d.name == name).map(|d| &*d.value)
    }
}

/// The properties the text in a `foreignObject` goes by.
const READ: [&str; 35] = [
    "align-items",
    "background-color",
    "box-sizing",
    "color",
    "direction",
    "display",
    "flex-direction",
    "font-family",
    "font-size",
    "font-style",
    "font-weight",
    "height",
    "justify-content",
    "letter-spacing",
    "line-height",
    "list-style-type",
    "margin-bottom",
    "margin-left",
    "margin-right",
    "margin-top",
    "max-width",
    "opacity",
    "overflow-wrap",
    "padding-bottom",
    "padding-left",
    "padding-right",
    "padding-top",
    "text-align",
    "text-decoration-line",
    "text-transform",
    "visibility",
    "white-space",
    "width",
    "word-break",
    "word-spacing",
];

/// Elements with no text to show, or with text that is not shown.
const NOT_DRAWN: [&str; 20] = [
    "annotation",
    "annotation-xml",
    "audio",
    "base",
    "canvas",
    "embed",
    "head",
    "iframe",
    "img",
    "input",
    "link",
    "meta",
    "object",
    "script",
    "select",
    "style",
    "svg",
    "template",
    "title",
    "video",
];

/// What a browser draws and this layout does not: a picture, a canvas, a video, an inline SVG, a frame, a form
/// control. They are left out ([`NOT_DRAWN`]), and the drawing is not what a browser makes of the HTML.
const SHOWN_BY_A_BROWSER: [&str; 10] = ["audio", "canvas", "embed", "iframe", "img", "input", "object", "select", "svg", "video"];

/// The elements of a table: the layout puts a row's cells side by side as text, not in the grid of a browser.
const TABLE: [&str; 9] = ["caption", "col", "colgroup", "table", "tbody", "td", "tfoot", "th", "thead"];

/// The items of `parent`, an element of the HTML or the `foreignObject`
/// itself, whose custom properties are those of `scope`.
pub(super) fn read(
    parent: roxmltree::Node,
    scope: u32,
    style_sheet: &StyleSheet,
    doc: &mut Document,
    depth: u32,
) -> Result<Vec<Item>, Error> {
    let mut items = Vec::new();
    if depth > MAX_DEPTH {
        return Ok(items);
    }

    for node in parent.children() {
        if node.is_text() {
            if let Some(text) = node.text() {
                items.push(Item::Text(text.into()));
            }
            continue;
        }
        if !node.is_element() {
            continue;
        }
        let tag = node.tag_name().name().to_ascii_lowercase();
        if NOT_DRAWN.contains(&tag.as_str()) || node.has_attribute("hidden") {
            if SHOWN_BY_A_BROWSER.contains(&tag.as_str()) && !node.has_attribute("hidden") {
                super::super::guard::note_beyond();
            }
            continue;
        }
        if tag == "tr" || TABLE.contains(&tag.as_str()) {
            super::super::guard::note_beyond();
        }

        let declared = declarations_of(node, style_sheet)?;
        // a float and a positioned box are not laid out here either
        if declared.iter().any(|d| {
            (d.name == "float" && !d.value.trim().eq_ignore_ascii_case("none"))
                || (d.name == "position" && matches!(d.value.trim().to_ascii_lowercase().as_str(), "absolute" | "fixed"))
        }) {
            super::super::guard::note_beyond();
        }
        let scope = doc.scopes.declare(&declared, scope);

        let mut style = Vec::new();
        presentational_attributes(node, &tag, &mut style);
        let mut made = doc.scopes.take_made();
        let dark = doc.scopes.dark(scope);
        for d in &declared {
            if let Some(value) = doc.scopes.computed(d.value, scope) {
                made += value.len() as u64;
                let is_colour = matches!(d.name, "color" | "background-color" | "background");
                // the accent colours are no colour in author CSS: the declaration drops, as in a browser
                if is_colour && super::css::is_accent(&value) {
                    continue;
                }
                // a system colour is the one of the scheme the element is drawn in
                let system = is_colour.then(|| super::css::system_color(&value, dark)).flatten();
                put_shorthand(&mut style, d.name, system.unwrap_or(&value), d.important);
            }
        }
        if !super::super::guard::charge_css(made) {
            return Err(Error::NodesLimitReached);
        }
        if style.iter().any(|d: &Declared| d.name == "display" && d.value.eq_ignore_ascii_case("none")) {
            continue;
        }

        let children = read(node, scope, style_sheet, doc, depth + 1)?;
        items.push(Item::Element(Element {
            tag: tag.into_boxed_str(),
            declared: style,
            items: children,
        }));
    }

    Ok(items)
}

/// The attributes of HTML that say what CSS says. They come before all of CSS.
fn presentational_attributes(node: roxmltree::Node, tag: &str, style: &mut Vec<Declared>) {
    if let Some(v) = node.attribute("align") {
        put(style, "text-align", v, false);
    }
    if let Some(v) = node.attribute("dir") {
        put(style, "direction", v, false);
    }
    if tag == "font" {
        if let Some(v) = node.attribute("color") {
            put(style, "color", v, false);
        }
        if let Some(v) = node.attribute("face") {
            put(style, "font-family", v, false);
        }
    }
}

fn put(style: &mut Vec<Declared>, name: &str, value: &str, important: bool) {
    let Some(name) = READ.iter().find(|n| **n == name) else {
        return;
    };
    let value = value.trim();
    // what the layout reads, in the words it knows
    let plain = match *name {
        "color" | "background-color" if value.ends_with(')') && Color::from_str(value).is_err() => css_value::color(value),
        _ if value.ends_with(')') => css_value::math(value),
        _ => None,
    };
    let value = plain.as_deref().unwrap_or(value).into();
    match style.iter_mut().find(|d| d.name == *name) {
        Some(d) if d.important && !important => {}
        Some(d) => {
            d.value = value;
            d.important = important;
        }
        None => style.push(Declared { name, value, important }),
    }
}

/// A declaration, with the shorthands the text goes by split into their parts.
fn put_shorthand(style: &mut Vec<Declared>, name: &str, value: &str, important: bool) {
    match name {
        "margin" | "padding" => {
            let v: Vec<&str> = value.split_ascii_whitespace().collect();
            // top, right, bottom, left, and CSS's rule for fewer than four
            let (t, r, b, l) = match v[..] {
                [a] => (a, a, a, a),
                [a, b] => (a, b, a, b),
                [a, b, c] => (a, b, c, b),
                [a, b, c, d] => (a, b, c, d),
                _ => return,
            };
            for (side, v) in [("top", t), ("right", r), ("bottom", b), ("left", l)] {
                put(style, &format!("{name}-{side}"), v, important);
            }
        }
        "font" => {
            let Ok(font) = FontShorthand::from_str(value) else {
                return;
            };
            put(style, "font-style", font.font_style.unwrap_or("normal"), important);
            put(style, "font-weight", font.font_weight.unwrap_or("normal"), important);
            put(style, "font-size", font.font_size, important);
            put(style, "font-family", font.font_family, important);
            let line_height = value
                .split_once('/')
                .and_then(|(_, rest)| rest.split_ascii_whitespace().next())
                .unwrap_or("normal");
            put(style, "line-height", line_height, important);
        }
        "background" => put(style, "background-color", super::css::background_color(value), important),
        "text-decoration" => {
            // the shorthand holds a colour and a style too: the line is what is read
            let line: Vec<&str> = value
                .split_ascii_whitespace()
                .filter(|w| matches!(*w, "none" | "underline" | "overline" | "line-through"))
                .collect();
            put(style, "text-decoration-line", &line.join(" "), important);
        }
        _ => put(style, name, value, important),
    }
}
