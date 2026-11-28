//! `foreignObject` as plain text.
//!
//! A `foreignObject` holds HTML, which only a web engine lays out exactly.
//! Its text is what a reader needs of it (a Mermaid flowchart keeps every
//! label there and has no other copy), so it is drawn here as SVG text in the
//! box of the element: in the font and the colour CSS gives it, aligned as CSS
//! says, with its line breaks, wrapped at the width of its block, with the
//! backgrounds of its blocks. What this layout does not model (images, tables
//! as grids, floats) is left out or shown as the text it holds, never guessed.
//!
//! The lines are written as an SVG of their own with every value spelled out
//! and go through the usual converter, so a text here is a text like any other.

use std::collections::HashMap;
use std::fmt::Write as _;
use std::rc::Rc;
use std::str::FromStr;

use fontdb::ID;
use svgtypes::{Color, Length, LengthUnit};

use super::converter::{self, Cache, State};
use super::svgtree::{AId, Document, Element, Item, SvgNode};
use super::units::FontSize;
use super::text as svg_text;
use crate::{FontStyle, Group};

const SVG_OPEN: &str = "<svg xmlns=\"http://www.w3.org/2000/svg\">";
/// How much past the width of its block a line may go and still fit.
const FIT: f32 = 0.02;
/// The room a browser keeps between a bullet and the text of its item, in em.
const BULLET_GAP: f32 = 0.5;
/// The width of two blanks, between the cells of a row of a table.
const CELL_GAP: &str = "  ";

pub(crate) fn convert(node: SvgNode, state: &State, cache: &mut Cache, parent: &mut Group) {
    let Some(items) = node.document().foreign_items(node) else {
        return;
    };

    let zero = Length::zero();
    let (w, h) = (node.convert_user_length(AId::Width, state, zero), node.convert_user_length(AId::Height, state, zero));
    // a browser draws no box without an area
    if !(w > 0.0 && h > 0.0) {
        return;
    }
    let (x, y) = (node.convert_user_length(AId::X, state, zero), node.convert_user_length(AId::Y, state, zero));
    let visible = matches!(node.attribute::<&str>(AId::Overflow), Some("visible"));

    let style = Rc::new(Style::of(node, state));
    let cx = Cx { left: 0.0, width: w, height: Some(h), align: style.align, strut: style.clone(), measure: false, right: 0.0 };
    let mut flow = Flow {
        state,
        cache,
        rem: node.document().rem(),
        lines: Vec::new(),
        boxes: Vec::new(),
        para: Para::new(),
        y: 0.0,
        gap: 0.0,
        fonts: HashMap::new(),
        faces: HashMap::new(),
        lists: Vec::new(),
        widths: HashMap::new(),
        reach: f32::NEG_INFINITY,
        narrow: f32::NEG_INFINITY,
    };
    flow.items(items, &style, &cx);
    flow.flush(&cx);

    let markup = flow.markup(x, y, w, h, visible);
    if flow.lines.is_empty() && flow.boxes.is_empty() {
        return;
    }
    let Ok(xml) = roxmltree::Document::parse(&markup) else {
        return;
    };
    let Ok(doc) = Document::parse_tree(&xml, None) else {
        return;
    };
    converter::convert_children(doc.root_element(), state, cache, parent);
}

#[derive(Clone, Copy, PartialEq)]
enum Align {
    Start,
    End,
    Left,
    Right,
    Center,
}

impl Align {
    fn read(value: &str) -> Option<Align> {
        Some(match value.to_ascii_lowercase().as_str() {
            "start" => Align::Start,
            "end" => Align::End,
            // a justified line is a left one: only its blanks would differ
            "left" | "-webkit-left" | "justify" => Align::Left,
            "right" | "-webkit-right" => Align::Right,
            "center" | "-webkit-center" => Align::Center,
            _ => return None,
        })
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Space {
    Normal,
    Nowrap,
    Pre,
    PreWrap,
    BreakSpaces,
    PreLine,
}

impl Space {
    fn read(value: &str) -> Option<Space> {
        Some(match value.to_ascii_lowercase().as_str() {
            "normal" => Space::Normal,
            "nowrap" => Space::Nowrap,
            "pre" => Space::Pre,
            "pre-wrap" => Space::PreWrap,
            "break-spaces" => Space::BreakSpaces,
            "pre-line" => Space::PreLine,
            _ => return None,
        })
    }

    fn wraps(self) -> bool {
        !matches!(self, Space::Nowrap | Space::Pre)
    }

    fn collapses(self) -> bool {
        matches!(self, Space::Normal | Space::Nowrap | Space::PreLine)
    }

    /// Blanks at the end of a line take no room.
    fn hangs(self) -> bool {
        self.collapses() || self == Space::PreWrap
    }

    /// Whether a line may end between these two characters. Under
    /// `break-spaces` it may after every blank, also between two blanks.
    fn may_break(self, a: char, b: char) -> bool {
        (self == Space::BreakSpaces && is_blank(a)) || may_break(a, b)
    }
}

#[derive(Clone, Copy)]
enum Leading {
    Normal,
    Factor(f32),
    Px(f32),
}

#[derive(Clone, Copy, PartialEq)]
enum Case {
    None,
    Upper,
    Lower,
    Capitalize,
}

/// What the text of an element goes by.
#[derive(Clone)]
struct Style {
    font: FontSize,
    family: Rc<str>,
    weight: u16,
    slant: &'static str,
    color: Rc<str>,
    opacity: f32,
    align: Align,
    leading: Leading,
    space: Space,
    underline: bool,
    overline: bool,
    through: bool,
    letter: f32,
    word: f32,
    visible: bool,
    case: Case,
    rtl: bool,
    /// A word that does not fit breaks anywhere (`overflow-wrap`, `word-break`).
    anywhere: bool,
    /// What `anywhere` does to the narrowest a block can be: only `break-all`,
    /// `word-break: break-word` and `overflow-wrap: anywhere` count there,
    /// `overflow-wrap: break-word` does not (CSS Text 3, min-content).
    narrows: bool,
    /// How far `sub` and `sup` move the text up, in pixels.
    shift: f32,
    /// The background of the inline element around the text.
    background: Option<Rc<str>>,
}

impl Style {
    /// What HTML inherits from the SVG around it.
    fn of(node: SvgNode, state: &State) -> Style {
        let family = node.ancestors().find(|n| n.has_attribute(AId::FontFamily)).and_then(|n| n.attribute::<&str>(AId::FontFamily));
        let slant = match node.find_attribute::<FontStyle>(AId::FontStyle) {
            Some(FontStyle::Italic) => "italic",
            Some(FontStyle::Oblique) => "oblique",
            _ => "normal",
        };
        let color = node
            .find_attribute::<Color>(AId::Color)
            .map_or_else(|| "black".to_string(), |c| format!("rgba({},{},{},{})", c.red, c.green, c.blue, c.alpha as f32 / 255.0));
        let text = |aid| node.find_attribute::<&str>(aid);
        let font = super::units::font_size_state(node, state);
        let mut leading = Leading::Normal;
        if let Some(v) = text(AId::LineHeight) {
            leading = read_leading(v, font.px, node.document().rem(), state.opt.dpi).unwrap_or(leading);
        }

        Style {
            font,
            family: family.unwrap_or("").into(),
            weight: svg_text::resolve_font_weight(node),
            slant,
            color: color.into(),
            opacity: 1.0,
            align: text(AId::TextAlign).and_then(Align::read).unwrap_or(Align::Start),
            leading,
            space: text(AId::WhiteSpace).and_then(Space::read).unwrap_or(Space::Normal),
            underline: false,
            overline: false,
            through: false,
            letter: node.resolve_length(AId::LetterSpacing, state, 0.0),
            word: node.resolve_length(AId::WordSpacing, state, 0.0),
            visible: !matches!(text(AId::Visibility), Some("hidden" | "collapse")),
            case: Case::None,
            rtl: matches!(text(AId::Direction), Some("rtl")),
            anywhere: false,
            narrows: false,
            shift: 0.0,
            background: None,
        }
    }

    /// The style of the element `e` inside one of this style. Only what is
    /// inherited, and the text decorations, which reach all that is inside.
    fn child(&self, e: &Element, rem: f32, state: &State) -> Style {
        let get = |name: &str| e.declared(name).or_else(|| browser_style(&e.tag, name));
        let keyword = |v: &str| matches!(v.to_ascii_lowercase().as_str(), "inherit" | "unset" | "revert" | "initial");
        let usable = |name: &str| get(name).filter(|v| !keyword(v));
        let dpi = state.opt.dpi;

        let mut s = self.clone();
        s.shift = 0.0;
        s.background = None;

        let family = usable("font-family");
        let size = usable("font-size").map(|v| super::svgtree::rem_in_px(v, rem).unwrap_or_else(|| v.to_string()));
        s.font = self.font.child(size.as_deref(), family, dpi, state.opt.font_size);
        if !(s.font.px.is_finite() && s.font.px >= 0.0) {
            s.font = self.font;
        }
        if let Some(v) = family {
            s.family = v.into();
        }
        if let Some(v) = usable("font-weight") {
            s.weight = font_weight(v, self.weight);
        }
        match usable("font-style").map(str::to_ascii_lowercase).as_deref() {
            Some("normal") => s.slant = "normal",
            Some("italic") => s.slant = "italic",
            Some(v) if v.starts_with("oblique") => s.slant = "oblique",
            _ => {}
        }
        if let Some(v) = usable("color") {
            if Color::from_str(v).is_ok() {
                s.color = v.into();
            }
        }
        if let Some(v) = usable("opacity") {
            if let Ok(l) = Length::from_str(v) {
                let n = if l.unit == LengthUnit::Percent { l.number / 100.0 } else { l.number } as f32;
                s.opacity *= n.clamp(0.0, 1.0);
            }
        }
        if let Some(v) = usable("text-align").and_then(Align::read) {
            s.align = v;
        }
        if let Some(v) = usable("line-height").and_then(|v| read_leading(v, s.font.px, rem, dpi)) {
            s.leading = v;
        }
        if let Some(v) = usable("white-space").and_then(Space::read) {
            s.space = v;
        }
        if let Some(v) = usable("text-decoration-line") {
            for word in v.split_ascii_whitespace() {
                match word {
                    "underline" => s.underline = true,
                    "overline" => s.overline = true,
                    "line-through" => s.through = true,
                    _ => {}
                }
            }
        }
        if let Some(v) = usable("letter-spacing") {
            s.letter = length_in_px(v, &s, 0.0, rem, dpi).unwrap_or(0.0);
        }
        if let Some(v) = usable("word-spacing") {
            s.word = length_in_px(v, &s, 0.0, rem, dpi).unwrap_or(0.0);
        }
        match usable("visibility").map(str::to_ascii_lowercase).as_deref() {
            Some("hidden" | "collapse") => s.visible = false,
            Some("visible") => s.visible = true,
            _ => {}
        }
        match usable("text-transform").map(str::to_ascii_lowercase).as_deref() {
            Some("uppercase") => s.case = Case::Upper,
            Some("lowercase") => s.case = Case::Lower,
            Some("capitalize") => s.case = Case::Capitalize,
            Some("none") => s.case = Case::None,
            _ => {}
        }
        match usable("direction").map(str::to_ascii_lowercase).as_deref() {
            Some("rtl") => s.rtl = true,
            Some("ltr") => s.rtl = false,
            _ => {}
        }
        match usable("word-break").map(str::to_ascii_lowercase).as_deref() {
            Some("break-all" | "break-word") => (s.anywhere, s.narrows) = (true, true),
            Some("normal") => (s.anywhere, s.narrows) = (false, false),
            _ => {}
        }
        match usable("overflow-wrap").map(str::to_ascii_lowercase).as_deref() {
            Some("anywhere") => (s.anywhere, s.narrows) = (true, true),
            Some("break-word") => s.anywhere = true,
            Some("normal") => (s.anywhere, s.narrows) = (false, false),
            _ => {}
        }
        // how far a browser moves them, by the size of the text around them
        s.shift = match &*e.tag {
            "sub" => -(self.font.px / 5.0 + 1.0),
            "sup" => self.font.px / 3.0 + 1.0,
            _ => 0.0,
        };
        s
    }

    fn line_height(&self, m: Metrics) -> f32 {
        match self.leading {
            Leading::Normal => m.ascent + m.descent + m.gap,
            Leading::Factor(n) => n * self.font.px,
            Leading::Px(v) => v,
        }
    }

    /// This style as attributes of an SVG text.
    fn attributes(&self) -> String {
        let mut a = String::new();
        if !self.family.is_empty() {
            let _ = write!(a, " font-family=\"{}\"", escape(&self.family));
        }
        let _ = write!(a, " font-size=\"{}\" font-weight=\"{}\" font-style=\"{}\"", self.font.px, self.weight, self.slant);
        let _ = write!(a, " fill=\"{}\"", escape(&self.color));
        if self.opacity < 1.0 {
            let _ = write!(a, " fill-opacity=\"{}\"", self.opacity);
        }
        if self.letter != 0.0 {
            let _ = write!(a, " letter-spacing=\"{}\"", self.letter);
        }
        if self.word != 0.0 {
            let _ = write!(a, " word-spacing=\"{}\"", self.word);
        }
        if self.underline || self.overline || self.through {
            let words = [(self.underline, "underline"), (self.overline, "overline"), (self.through, "line-through")];
            let words: Vec<&str> = words.iter().filter(|w| w.0).map(|w| w.1).collect();
            let _ = write!(a, " text-decoration=\"{}\"", words.join(" "));
        }
        if self.shift != 0.0 {
            let _ = write!(a, " baseline-shift=\"{}\"", self.shift);
        }
        a
    }
}

fn read_leading(value: &str, font_size: f32, rem: f32, dpi: f32) -> Option<Leading> {
    if value.eq_ignore_ascii_case("normal") {
        return Some(Leading::Normal);
    }
    if let Ok(n) = value.parse::<f32>() {
        return (n.is_finite() && n >= 0.0).then_some(Leading::Factor(n));
    }
    let px = plain_length(value, font_size, font_size, rem, dpi)?;
    (px >= 0.0).then_some(Leading::Px(px))
}

fn font_weight(value: &str, inherited: u16) -> u16 {
    match value.to_ascii_lowercase().as_str() {
        "normal" => 400,
        "bold" => 700,
        // the table of CSS Fonts for the relative weights
        "bolder" => match inherited {
            0..=349 => 400,
            350..=549 => 700,
            _ => 900,
        },
        "lighter" => match inherited {
            0..=549 => 100,
            550..=749 => 400,
            _ => 700,
        },
        v => v.parse().ok().filter(|n| (1..=1000).contains(n)).unwrap_or(inherited),
    }
}

/// A length of CSS in pixels; `percent_of` is what 100% stands for.
fn plain_length(value: &str, font_size: f32, percent_of: f32, rem: f32, dpi: f32) -> Option<f32> {
    let px = if let Some(px) = super::svgtree::rem_in_px(value, rem) {
        px.strip_suffix("px")?.parse().ok()?
    } else {
        let l = Length::from_str(value).ok()?;
        let n = l.number as f32;
        match l.unit {
            LengthUnit::None | LengthUnit::Px => n,
            LengthUnit::Em => n * font_size,
            LengthUnit::Ex => n * font_size / 2.0,
            LengthUnit::In => n * dpi,
            LengthUnit::Cm => n * dpi / 2.54,
            LengthUnit::Mm => n * dpi / 25.4,
            LengthUnit::Pt => n * dpi / 72.0,
            LengthUnit::Pc => n * dpi / 6.0,
            LengthUnit::Percent => n * percent_of / 100.0,
        }
    };
    (px as f32).is_finite().then_some(px)
}

fn length_in_px(value: &str, s: &Style, percent_of: f32, rem: f32, dpi: f32) -> Option<f32> {
    plain_length(value, s.font.px, percent_of, rem, dpi)
}

/// The default style sheet of a browser, for what the text goes by.
fn browser_style(tag: &str, name: &str) -> Option<&'static str> {
    const HEADINGS: [(&str, &str, &str); 6] = [
        ("h1", "2em", "0.67em"),
        ("h2", "1.5em", "0.83em"),
        ("h3", "1.17em", "1em"),
        ("h4", "1em", "1.33em"),
        ("h5", "0.83em", "1.67em"),
        ("h6", "0.67em", "2.33em"),
    ];

    if let Some((_, size, margin)) = HEADINGS.iter().find(|h| h.0 == tag) {
        return match name {
            "display" => Some("block"),
            "font-size" => Some(size),
            "font-weight" => Some("bold"),
            "margin-top" | "margin-bottom" => Some(margin),
            _ => None,
        };
    }

    Some(match (name, tag) {
        (
            "display",
            "address" | "article" | "aside" | "blockquote" | "body" | "center" | "dd" | "details" | "dir" | "div" | "dl"
            | "dt" | "fieldset" | "figcaption" | "figure" | "footer" | "form" | "header" | "hgroup" | "hr" | "html" | "main"
            | "menu" | "nav" | "ol" | "p" | "pre" | "section" | "summary" | "ul",
        ) => "block",
        ("display", "li") => "list-item",
        ("display", "table") => "table",
        ("display", "tr") => "table-row",
        ("display", "thead" | "tbody" | "tfoot" | "caption") => "block",
        ("display", "td" | "th") => "table-cell",
        ("font-weight", "b" | "strong" | "th") => "bolder",
        ("font-style", "i" | "em" | "cite" | "dfn" | "var" | "address") => "italic",
        ("font-family", "code" | "kbd" | "samp" | "tt" | "pre") => "monospace",
        ("font-size", "small" | "sub" | "sup") => "smaller",
        ("font-size", "big") => "larger",
        ("white-space", "pre") => "pre",
        ("text-align", "center" | "th") => "center",
        ("text-decoration-line", "u" | "ins") => "underline",
        ("text-decoration-line", "s" | "strike" | "del") => "line-through",
        ("background-color", "mark") => "yellow",
        ("background-color", "hr") => "#999",
        ("height", "hr") => "2px",
        ("margin-top" | "margin-bottom", "hr") => "0.5em",
        ("color", "mark") => "black",
        ("margin-top" | "margin-bottom", "p" | "dl" | "pre" | "blockquote" | "figure" | "ul" | "ol") => "1em",
        ("margin-left" | "margin-right", "blockquote" | "figure") => "40px",
        ("margin-left", "dd") => "40px",
        ("margin-top" | "margin-right" | "margin-bottom" | "margin-left", "body") => "8px",
        ("padding-left", "ul" | "ol") => "40px",
        ("padding-top" | "padding-bottom" | "padding-left" | "padding-right", "td" | "th") => "1px",
        _ => return None,
    })
}

fn escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(c),
        }
    }
    out
}

/// The block text is laid out in.
struct Cx {
    left: f32,
    width: f32,
    /// A height a child's percentage can go by.
    height: Option<f32>,
    align: Align,
    /// The block's own style: a line is never lower than its font asks.
    strut: Rc<Style>,
    /// Measuring the widest and the narrowest a shrink-to-fit block's content
    /// can be (see `Flow::measured`): no line wraps, and nothing is laid out
    /// but how far each line reaches.
    measure: bool,
    /// The margins and paddings on the right of the blocks this one is in,
    /// up to the block being measured: the room what is here takes past its text.
    right: f32,
}

/// The line metrics of a font at a size, as a browser rounds them.
#[derive(Clone, Copy)]
struct Metrics {
    ascent: f32,
    descent: f32,
    gap: f32,
}

/// Inline content not laid out yet.
struct Para {
    bits: Vec<Bit>,
    /// The text so far ends in a blank, or nothing is on the line yet: a
    /// collapsible blank here is not shown.
    blank: bool,
}

impl Para {
    fn new() -> Para {
        Para { bits: Vec::new(), blank: true }
    }
}

enum Bit {
    Run(String, Rc<Style>),
    Break,
}

/// A piece of a line.
struct Piece {
    text: String,
    style: Rc<Style>,
    width: f32,
    /// The faces its glyphs come from.
    faces: Vec<ID>,
    /// How far an inline background goes above and below the baseline.
    above: f32,
    below: f32,
}

struct Line {
    pieces: Vec<Piece>,
    width: f32,
    left: f32,
    avail: f32,
    align: Align,
    top: f32,
    baseline: f32,
}

struct Backdrop {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: Rc<str>,
    opacity: f32,
}

struct Flow<'a, 'b> {
    state: &'a State<'b>,
    cache: &'a mut Cache,
    rem: f32,
    lines: Vec<Line>,
    boxes: Vec<Backdrop>,
    para: Para,
    y: f32,
    /// The bottom margin of the block before: margins next to each other collapse.
    gap: f32,
    /// The first face of each style, by its attributes.
    fonts: HashMap<String, Option<ID>>,
    /// The line metrics of a face at a size, by its bits.
    faces: HashMap<(ID, u32), Option<Metrics>>,
    /// The lists around the text: the items of an `ol` so far, `None` for a `ul`.
    lists: Vec<Option<u32>>,
    /// The max-content and the min-content width of each shrink-to-fit block
    /// measured so far, by its element: a block inside is measured once,
    /// however deep it is.
    widths: HashMap<*const Element, (f32, f32)>,
    /// While measuring: the furthest right anything in the block reaches,
    /// its margins and paddings on the right included.
    reach: f32,
    /// While measuring: the same with every line taking every break there is,
    /// which leaves the widest run of text with no break in it.
    narrow: f32,
}

/// How a block is sized.
#[derive(Clone, Copy, PartialEq)]
enum Sizing {
    /// As wide as its container.
    Fill,
    /// As wide as what it holds.
    Shrink,
    Flex,
}

impl Flow<'_, '_> {
    fn items(&mut self, items: &[Item], style: &Rc<Style>, cx: &Cx) {
        for item in items {
            match item {
                Item::Text(text) => self.text(text, style),
                Item::Element(e) => self.element(e, style, cx),
            }
        }
    }

    fn element(&mut self, e: &Element, style: &Rc<Style>, cx: &Cx) {
        if &*e.tag == "br" {
            self.para.bits.push(Bit::Break);
            self.para.blank = true;
            return;
        }

        let mut s = style.child(e, self.rem, self.state);
        let display = e.declared("display").or_else(|| browser_style(&e.tag, "display")).unwrap_or("inline").to_ascii_lowercase();
        match display.as_str() {
            "block" | "flow-root" | "list-item" | "table-row" => self.block(e, Rc::new(s), cx, Sizing::Fill),
            "table" | "inline-table" => self.block(e, Rc::new(s), cx, Sizing::Shrink),
            "flex" | "grid" | "inline-flex" | "inline-grid" => self.block(e, Rc::new(s), cx, Sizing::Flex),
            "table-cell" if matches!(&*e.tag, "td" | "th") => {
                // the cells of a row of a table: side by side, in one line
                let s = Rc::new(s);
                self.items(&e.items, &s, cx);
                self.text(CELL_GAP, &Rc::new(Style { space: Space::Pre, ..(*s).clone() }));
            }
            "table-cell" => self.block(e, Rc::new(s), cx, Sizing::Shrink),
            _ => {
                if let Some(color) = e.declared("background-color").or_else(|| browser_style(&e.tag, "background-color")) {
                    if !is_clear(color) {
                        s.background = Some(current_colour(color, &s));
                    }
                } else {
                    s.background = style.background.clone();
                }
                let s = Rc::new(s);
                self.items(&e.items, &s, cx);
            }
        }
    }

    fn block(&mut self, e: &Element, s: Rc<Style>, cx: &Cx, sizing: Sizing) {
        self.flush(cx);

        let get = |name: &str| e.declared(name).or_else(|| browser_style(&e.tag, name));
        let display = get("display").unwrap_or("block").to_ascii_lowercase();
        let is_table = matches!(display.as_str(), "table" | "inline-table");
        let (rem, dpi) = (self.rem, self.state.opt.dpi);
        let side = |name: &str| get(name).and_then(|v| length_in_px(v, &s, cx.width, rem, dpi)).unwrap_or(0.0);
        // a cell of a table has no margins (CSS 2.1, 17.5)
        let margin = |name: &str| if display == "table-cell" { 0.0 } else { side(name) };
        let (mt, mr, mb, ml) = (margin("margin-top"), margin("margin-right"), margin("margin-bottom"), margin("margin-left"));
        let (pt, pr, pb, pl) = (side("padding-top"), side("padding-right"), side("padding-bottom"), side("padding-left"));
        let border_box = get("box-sizing").is_some_and(|v| v.eq_ignore_ascii_case("border-box"));
        // a table, a cell, a flex or grid container and a flow root each lay
        // out what they hold on their own (a formatting context of its own):
        // the margins inside stay inside
        let own_context = sizing != Sizing::Fill || display == "flow-root";

        // Margins next to each other are one, also through the edge of a
        // block with nothing on that edge: see `settle`.
        self.gap = self.gap.max(mt);
        if pt > 0.0 || own_context {
            self.settle();
        }
        let mut top = self.y + self.gap;
        let first_line = self.lines.len();
        let first_box = self.boxes.len();

        let room = (cx.width - ml - mr - pl - pr).max(0.0);
        let mut width = room;
        let extra = if border_box { pl + pr } else { 0.0 };
        // a `width` that is a word (`auto`, `fit-content`, `max-content`,
        // `min-content`) names no length: the block has no width of its own
        let given = get("width").and_then(|v| length_in_px(v, &s, cx.width, rem, dpi));
        if let Some(v) = given {
            width = (v - extra).max(0.0);
        }
        let capped = get("max-width").and_then(|v| length_in_px(v, &s, cx.width, rem, dpi));
        if let Some(v) = capped {
            width = width.min((v - extra).max(0.0));
        }
        let height = get("height").and_then(|v| match cx.height {
            Some(h) => length_in_px(v, &s, h, rem, dpi),
            None if v.ends_with('%') => None,
            None => length_in_px(v, &s, 0.0, rem, dpi),
        });

        let left = cx.left + ml + pl;
        let mut inner = Cx { left, width, height, align: s.align, strut: s.clone(), measure: cx.measure, right: cx.right + mr + pr };

        let is_list = matches!(&*e.tag, "ol" | "ul" | "menu");
        if is_list {
            self.lists.push((&*e.tag == "ol").then_some(0));
        }
        let is_item = &*e.tag == "li" || get("display").is_some_and(|d| d.eq_ignore_ascii_case("list-item"));
        let number = match self.lists.last_mut() {
            Some(Some(n)) if is_item => {
                *n += 1;
                Some(*n)
            }
            _ => None,
        };

        // A shrink-to-fit block is as wide as its widest line could be, up to
        // the room it has, as CSS sizes a table or a cell of one: the width is
        // settled before the content is laid out, so every block, backdrop,
        // alignment and wrap inside goes by the width it ends with. A table
        // is never narrower than its narrowest content, the widest run of
        // text with no break in it, whatever `width` and `max-width` say
        // (CSS 2.1, 17.5.2), and its lines centre in the width it ends with.
        // So is a cell with no `max-width`, as Chrome lays one out.
        if sizing == Sizing::Shrink {
            // (a cell is a table of its own when it stands alone, and its
            // `max-width` caps it, where a table's does not)
            let at_least_narrowest = is_table || (display == "table-cell" && capped.is_none());
            if given.is_none() || at_least_narrowest {
                let (widest, narrowest) = self.measured(e, &s, &inner);
                if given.is_none() {
                    inner.width = widest.min(width);
                }
                if at_least_narrowest {
                    inner.width = inner.width.max(narrowest);
                }
            }
        }
        let width = inner.width;
        // while the cell around is measured, what this block holds reaches as
        // far as it does, here in a reach of its own (see below)
        let reach_around = cx.measure.then(|| (std::mem::replace(&mut self.reach, f32::NEG_INFINITY), std::mem::replace(&mut self.narrow, f32::NEG_INFINITY)));

        self.y += pt;
        self.items(&e.items, &s, &inner);
        self.flush(&inner);

        // What a block brings to the width of the cell measured around it, as
        // CSS takes its max-content contribution: all of a `width` it names,
        // else what it holds, but no more than its `max-width`, and never
        // less than its margins and paddings. A percentage is of the width
        // the cell has yet to get, so it counts as no width here. The narrowest
        // the cell can be takes the same, but for a `max-width`, which caps
        // what the block holds at that width, whatever room it is given.
        if let Some((around, around_narrow)) = reach_around {
            // a width that is a length, which a percentage and a word are not
            let fixed = |name: &str| get(name).is_some_and(|v| !v.contains('%') && length_in_px(v, &s, 0.0, rem, dpi).is_some());
            let own = left + width + inner.right;
            let capped_own = left + (capped.unwrap_or(0.0) - extra).max(0.0) + inner.right;
            let (mine, mine_narrow) = if fixed("width") {
                (own, own)
            } else if fixed("max-width") {
                (self.reach.min(own), self.narrow.min(capped_own))
            } else {
                (self.reach, self.narrow)
            };
            self.reach = around.max(mine.max(left + inner.right));
            self.narrow = around_narrow.max(mine_narrow.max(left + inner.right));
        }
        if pb > 0.0 || height.is_some() || own_context {
            self.settle();
        }
        if pt == 0.0 && !own_context {
            if let Some(line) = self.lines.get(first_line) {
                top = line.top;
            }
        }
        let content_h = self.y - top - pt;
        if is_list {
            self.lists.pop();
        }

        if is_item {
            self.marker(e, &s, first_line, left, number);
        }

        let box_w = width;
        let mut bottom = self.y + pb;
        if let Some(h) = height {
            let h = if border_box { (h - pt - pb).max(0.0) } else { h };
            bottom = top + pt + h + pb;
        }

        if sizing == Sizing::Flex {
            self.flex(e, first_line, first_box, left, width, height.map(|h| (h, content_h)));
        }

        self.y = bottom.max(top);
        self.gap = self.gap.max(mb);

        if let Some(color) = get("background-color") {
            if !is_clear(color) {
                let b = Backdrop { x: left - pl, y: top, w: box_w + pl + pr, h: bottom - top, color: current_colour(color, &s), opacity: s.opacity };
                self.boxes.insert(first_box, b);
            }
        }
    }

    /// The widest line the content of `e` makes when no line wraps, its
    /// max-content width, and the widest run of text it makes when every line
    /// takes every break there is, its min-content width: both from one
    /// trial, laid out once, then taken back.
    fn measured(&mut self, e: &Element, s: &Rc<Style>, inner: &Cx) -> (f32, f32) {
        let key = e as *const Element;
        if let Some(&w) = self.widths.get(&key) {
            return w;
        }

        let (lines, boxes, y, gap) = (self.lines.len(), self.boxes.len(), self.y, self.gap);
        let lists = self.lists.clone();
        let reach = std::mem::replace(&mut self.reach, f32::NEG_INFINITY);
        let narrow = std::mem::replace(&mut self.narrow, f32::NEG_INFINITY);
        let trial = Cx { left: inner.left, width: inner.width, height: inner.height, align: inner.align, strut: inner.strut.clone(), measure: true, right: 0.0 };
        self.items(&e.items, s, &trial);
        self.flush(&trial);
        let widths = ((self.reach - inner.left).max(0.0), (self.narrow - inner.left).max(0.0));

        self.reach = reach;
        self.narrow = narrow;
        self.lines.truncate(lines);
        self.boxes.truncate(boxes);
        self.y = y;
        self.gap = gap;
        self.lists = lists;
        self.widths.insert(key, widths);
        widths
    }

    /// The margin waiting above the next thing that takes room goes in.
    fn settle(&mut self) {
        self.y += self.gap;
        self.gap = 0.0;
    }

    /// What a flex or grid container does to the text in it: the text stays
    /// in its flow, and only goes where the container's alignment puts it.
    fn flex(&mut self, e: &Element, first_line: usize, first_box: usize, left: f32, width: f32, height: Option<(f32, f32)>) {
        let word = |name: &str| {
            e.declared(name)
                .map(|v| v.split_ascii_whitespace().filter(|w| !matches!(*w, "unsafe" | "safe")).collect::<Vec<_>>().join(" "))
                .unwrap_or_default()
        };
        let column = word("flex-direction").starts_with("column");
        let (across, along) = (word("align-items"), word("justify-content"));
        let (horizontal, vertical) = if column { (across, along) } else { (along, across) };

        let align = match horizontal.as_str() {
            "center" => Some(Align::Center),
            "flex-end" | "end" | "right" => Some(Align::Right),
            "flex-start" | "start" | "left" => Some(Align::Left),
            _ => None,
        };
        if let Some(align) = align {
            for l in &mut self.lines[first_line..] {
                l.left = left;
                l.avail = width;
                l.align = align;
            }
        }

        if let Some((h, content)) = height {
            let shift = match vertical.as_str() {
                "center" => (h - content) / 2.0,
                "flex-end" | "end" => h - content,
                _ => 0.0,
            };
            for l in &mut self.lines[first_line..] {
                l.top += shift;
                l.baseline += shift;
            }
            for b in &mut self.boxes[first_box..] {
                b.y += shift;
            }
        }
    }

    fn marker(&mut self, e: &Element, s: &Rc<Style>, first_line: usize, left: f32, number: Option<u32>) {
        if self.lines.len() <= first_line {
            return;
        }
        let kind = e.declared("list-style-type").unwrap_or("").to_ascii_lowercase();
        if kind == "none" {
            return;
        }
        // a number ends in a blank of its own, a bullet stands off by itself
        let (text, gap) = match number {
            Some(n) => (format!("{n}. "), 0.0),
            None => ("\u{2022}".to_string(), BULLET_GAP * s.font.px),
        };
        let run = vec![(text, s.clone())];
        let width: f32 = self.clusters(&run).iter().map(|c| c.1).sum();
        let (top, baseline) = (self.lines[first_line].top, self.lines[first_line].baseline);
        let (text, style) = run.into_iter().next().unwrap();
        let piece = Piece { text, style, width, faces: Vec::new(), above: 0.0, below: 0.0 };
        let x = left - width - gap;
        self.lines.push(Line { pieces: vec![piece], width, left: x, avail: width, align: Align::Left, top, baseline });
    }

    /// Text goes into the paragraph that is open, spaces as `white-space` says.
    fn text(&mut self, text: &str, style: &Rc<Style>) {
        let s = style;
        let mut run = String::new();
        let mut word_start = self.para.blank;
        for c in text.chars() {
            let blank = matches!(c, ' ' | '\t' | '\n' | '\r' | '\u{c}');
            if c == '\n' && !matches!(s.space, Space::Normal | Space::Nowrap) {
                self.push_run(&mut run, s);
                self.para.bits.push(Bit::Break);
                self.para.blank = true;
                word_start = true;
                continue;
            }
            if blank && s.space.collapses() {
                if !self.para.blank {
                    run.push(' ');
                    self.para.blank = true;
                }
                word_start = true;
                continue;
            }
            if c == '\t' {
                run.push_str("        ");
                self.para.blank = false;
                continue;
            }
            self.para.blank = false;
            match s.case {
                Case::None => run.push(c),
                Case::Upper => run.extend(c.to_uppercase()),
                Case::Lower => run.extend(c.to_lowercase()),
                Case::Capitalize if word_start => run.extend(c.to_uppercase()),
                Case::Capitalize => run.push(c),
            }
            word_start = false;
        }
        self.push_run(&mut run, s);
    }

    fn push_run(&mut self, run: &mut String, style: &Rc<Style>) {
        if run.is_empty() {
            return;
        }
        if let Some(Bit::Run(text, s)) = self.para.bits.last_mut() {
            if Rc::ptr_eq(s, style) {
                text.push_str(run);
                run.clear();
                return;
            }
        }
        self.para.bits.push(Bit::Run(std::mem::take(run), style.clone()));
    }

    /// Lays out the paragraph that is open.
    fn flush(&mut self, cx: &Cx) {
        let para = std::mem::replace(&mut self.para, Para::new());
        if para.bits.is_empty() {
            return;
        }

        self.settle();

        let mut segments: Vec<Vec<(String, Rc<Style>)>> = vec![Vec::new()];
        for bit in para.bits {
            match bit {
                Bit::Run(text, s) => segments.last_mut().unwrap().push((text, s)),
                Bit::Break => segments.push(Vec::new()),
            }
        }
        // a break at the very end of a block ends a line, and opens none
        if segments.len() > 1 && segments.last().is_some_and(|r| r.iter().all(|(t, s)| s.space.collapses() && t.trim().is_empty())) {
            segments.pop();
        }
        for runs in segments {
            self.lay_out(runs, cx);
        }
    }

    /// One stretch of text with no forced break in it, into lines.
    fn lay_out(&mut self, mut runs: Vec<(String, Rc<Style>)>, cx: &Cx) {
        // a collapsible blank at the end of a line is not shown
        if let Some((text, style)) = runs.last_mut() {
            if style.space.collapses() {
                text.truncate(text.trim_end_matches(' ').len());
            }
        }
        runs.retain(|(text, _)| !text.is_empty());

        if runs.is_empty() {
            let (above, below) = self.line_box(&[], &cx.strut);
            self.y += above + below;
            return;
        }

        let clusters = self.clusters(&runs);
        let text: String = runs.iter().map(|r| r.0.as_str()).collect();
        let space = runs[0].1.space;
        let wraps = space.wraps() && !cx.measure;
        let ranges = break_lines(&clusters, &text, space, runs[0].1.anywhere, wraps, cx.width);
        let n = clusters.len();
        let char_at = |i: usize| text.get(clusters[i].0..).and_then(|t| t.chars().next()).unwrap_or(' ');

        // a trial only wants to know how far the lines reach, with no line
        // wrapped and with every break taken: nothing of them is kept (see
        // `measured`), so no pieces or line are made
        if cx.measure {
            let reach = |ranges: &[(usize, usize)]| {
                let mut widest = f32::NEG_INFINITY;
                for &(from, to) in ranges {
                    let mut end = to;
                    while end > from && is_blank(char_at(end - 1)) && space.hangs() {
                        end -= 1;
                    }
                    if from < to {
                        widest = widest.max(cx.left + clusters[from..end].iter().map(|c| c.1).sum::<f32>() + cx.right);
                    }
                }
                widest
            };
            self.reach = self.reach.max(reach(&ranges));
            // `overflow-wrap: break-word` takes no break into the narrowest a block can be
            let narrow = if space.wraps() { break_lines(&clusters, &text, space, runs[0].1.narrows, true, 0.0) } else { ranges };
            self.narrow = self.narrow.max(reach(&narrow));
            return;
        }

        // the lines go through the runs in order, so a long paragraph of many
        // runs costs what it holds, not its lines times its runs
        let mut first_run = 0;
        let mut first_offset = 0;
        for (from, to) in ranges {
            if from >= to {
                continue;
            }
            let mut end = to;
            while end > from && is_blank(char_at(end - 1)) && space.hangs() {
                end -= 1;
            }
            let start_byte = clusters[from].0;
            let end_byte = if end < n { clusters[end].0 } else { text.len() };
            while first_run < runs.len() && first_offset + runs[first_run].0.len() <= start_byte {
                first_offset += runs[first_run].0.len();
                first_run += 1;
            }

            let mut pieces = Vec::new();
            let mut offset = first_offset;
            let mut cluster = from;
            for (run_text, style) in &runs[first_run..] {
                if offset >= end_byte {
                    break;
                }
                let (a, b) = (start_byte.max(offset), end_byte.min(offset + run_text.len()));
                if a < b {
                    let (mut width, mut faces) = (0.0, Vec::new());
                    while cluster < end && clusters[cluster].0 < b {
                        width += clusters[cluster].1;
                        faces.extend(clusters[cluster].2);
                        cluster += 1;
                    }
                    faces.sort_unstable();
                    faces.dedup();
                    let piece = text.get(a..b).unwrap_or_default().to_string();
                    let m = self.metrics(style);
                    pieces.push(Piece { text: piece, style: style.clone(), width, faces, above: m.ascent, below: m.descent });
                }
                offset += run_text.len();
            }
            let width = clusters[from..end].iter().map(|c| c.1).sum();

            let (above, below) = self.line_box(&pieces, &cx.strut);
            self.lines.push(Line { pieces, width, left: cx.left, avail: cx.width, align: cx.align, top: self.y, baseline: self.y + above });
            self.y += above + below;
        }
    }

    /// How far a line box goes above and below its baseline, as a browser adds
    /// the leading: half of it above, rounded down. With `line-height: normal`
    /// the faces that stood in for missing glyphs count too.
    fn line_box(&mut self, pieces: &[Piece], strut: &Rc<Style>) -> (f32, f32) {
        let mut above: f32 = 0.0;
        let mut below: f32 = 0.0;
        let mut add = |style: &Style, m: Metrics| {
            let height = style.line_height(m);
            let half = ((height - (m.ascent + m.descent)) / 2.0).floor();
            above = above.max(m.ascent + half + style.shift);
            below = below.max(height - m.ascent - half - style.shift);
        };

        for style in std::iter::once(strut).chain(pieces.iter().map(|p| &p.style)) {
            add(style, self.metrics(style));
        }
        for p in pieces {
            if matches!(p.style.leading, Leading::Normal) {
                for id in &p.faces {
                    if let Some(m) = self.face_metrics(*id, p.style.font.px) {
                        add(&p.style, m);
                    }
                }
            }
        }
        (above, below)
    }

    fn face_metrics(&mut self, id: ID, px: f32) -> Option<Metrics> {
        let key = (id, px.to_bits());
        if let Some(m) = self.faces.get(&key) {
            return *m;
        }
        let m = crate::text::layout::line_metrics(id, px, &self.cache.fontdb).map(|(ascent, descent, gap)| Metrics { ascent, descent, gap: gap.round() });
        self.faces.insert(key, m);
        m
    }

    /// The metrics of the first face of a style.
    fn metrics(&mut self, style: &Style) -> Metrics {
        let key = style.attributes();
        let id = match self.fonts.get(&key) {
            Some(id) => *id,
            None => {
                let markup = format!("{SVG_OPEN}<text{key}>x</text></svg>");
                let font = self.chunks_of(&markup).and_then(|chunks| chunks.first().and_then(|c| c.spans.first().map(|s| s.font.clone())));
                let id = font.and_then(|font| crate::text::layout::select_font(&font, &self.state.opt.font_resolver, &mut self.cache.fontdb));
                self.fonts.insert(key, id);
                id
            }
        };
        id.and_then(|id| self.face_metrics(id, style.font.px)).unwrap_or_else(|| guessed_metrics(style))
    }

    fn chunks_of(&mut self, markup: &str) -> Option<Vec<crate::TextChunk>> {
        let xml = roxmltree::Document::parse(markup).ok()?;
        let doc = Document::parse_tree(&xml, None).ok()?;
        let text = doc.root_element().first_element_child()?;
        Some(svg_text::chunks_of(text, self.state, self.cache))
    }

    /// Each cluster of this text, in text order: see `chunk_clusters`.
    fn clusters(&mut self, runs: &[(String, Rc<Style>)]) -> Vec<(usize, f32, Option<ID>)> {
        let mut markup = format!("{SVG_OPEN}<text xml:space=\"preserve\">");
        for (text, style) in runs {
            let _ = write!(markup, "<tspan{}>{}</tspan>", style.attributes(), escape(text));
        }
        markup.push_str("</text></svg>");

        let Some(chunks) = self.chunks_of(&markup) else {
            return Vec::new();
        };
        let Some(chunk) = chunks.first() else {
            return Vec::new();
        };
        crate::text::layout::chunk_clusters(chunk, &self.state.opt.font_resolver, &mut self.cache.fontdb)
    }

    /// All of it as an SVG: the box of the `foreignObject`, backgrounds, lines.
    fn markup(&self, x: f32, y: f32, w: f32, h: f32, visible: bool) -> String {
        let mut s = String::from(SVG_OPEN);
        let overflow = if visible { "visible" } else { "hidden" };
        let _ = write!(s, "<svg x=\"{x}\" y=\"{y}\" width=\"{w}\" height=\"{h}\" overflow=\"{overflow}\">");
        for b in &self.boxes {
            let _ = write!(s, "<rect x=\"{}\" y=\"{}\" width=\"{}\" height=\"{}\" fill=\"{}\" fill-opacity=\"{}\"/>", b.x, b.y, b.w, b.h, escape(&b.color), b.opacity);
        }
        for line in &self.lines {
            let room = (line.avail - line.width).max(0.0);
            let rtl = line.pieces.first().is_some_and(|p| p.style.rtl);
            let shift = match line.align {
                Align::Left => 0.0,
                Align::Right => room,
                Align::Center => room / 2.0,
                Align::Start if rtl => room,
                Align::End if !rtl => room,
                Align::Start | Align::End => 0.0,
            };
            let x0 = line.left + shift;

            // the backgrounds of inline elements go under the text
            let mut at = x0;
            for p in &line.pieces {
                if let Some(color) = &p.style.background {
                    let _ = write!(s, "<rect x=\"{at}\" y=\"{}\" width=\"{}\" height=\"{}\" fill=\"{}\"/>", line.baseline - p.above, p.width, p.above + p.below, escape(color));
                }
                at += p.width;
            }

            let _ = write!(s, "<text x=\"{x0}\" y=\"{}\" xml:space=\"preserve\">", line.baseline);
            for p in &line.pieces {
                if p.style.visible {
                    let _ = write!(s, "<tspan{}>{}</tspan>", p.style.attributes(), escape(&p.text));
                } else {
                    let _ = write!(s, "<tspan{} visibility=\"hidden\">{}</tspan>", p.style.attributes(), escape(&p.text));
                }
            }
            s.push_str("</text>");
        }
        s.push_str("</svg></svg>");
        s
    }
}

/// A line needs a height even when no font can be read.
fn guessed_metrics(style: &Style) -> Metrics {
    let px = style.font.px;
    Metrics { ascent: (px * 0.9).round(), descent: (px * 0.25).round(), gap: 0.0 }
}

/// Where a paragraph's lines end: the ranges of its clusters, one for each
/// line, when a line may be `width` wide and `wraps` says whether it breaks at
/// all. A word too long for a line breaks inside itself only when `anywhere`.
fn break_lines(clusters: &[(usize, f32, Option<ID>)], text: &str, space: Space, anywhere: bool, wraps: bool, width: f32) -> Vec<(usize, usize)> {
    let char_at = |i: usize| text.get(clusters[i].0..).and_then(|t| t.chars().next()).unwrap_or(' ');
    let n = clusters.len();
    let mut ranges = Vec::new();
    let (mut from, mut i, mut w) = (0, 0, 0.0);
    let mut last_break = None;
    while i < n {
        let c = char_at(i);
        let after = w + clusters[i].1;
        // a blank that hangs never makes a line too long; one that takes
        // room (`break-spaces`) does, and the word before it goes down
        if wraps && !(is_blank(c) && space.hangs()) && after > width + FIT && i > from {
            if let Some(at) = last_break {
                ranges.push((from, at));
                from = at;
                while from < n && is_blank(char_at(from)) && space.collapses() {
                    from += 1;
                }
                i = from;
                w = 0.0;
                last_break = None;
                continue;
            }
            if anywhere {
                ranges.push((from, i));
                from = i;
                w = 0.0;
                continue;
            }
        }
        w = after;
        i += 1;
        if wraps && i < n && space.may_break(c, char_at(i)) {
            last_break = Some(i);
        }
    }
    ranges.push((from, n));
    ranges
}

/// A background colour as it is drawn: `currentColor` is the colour of the
/// element (`s`), which the backdrop has no text to take it from.
fn current_colour(color: &str, s: &Style) -> Rc<str> {
    if color.eq_ignore_ascii_case("currentcolor") {
        s.color.clone()
    } else {
        color.into()
    }
}

fn is_clear(color: &str) -> bool {
    color.eq_ignore_ascii_case("transparent") || color.eq_ignore_ascii_case("none") || Color::from_str(color).is_ok_and(|c| c.alpha == 0)
}

fn is_blank(c: char) -> bool {
    matches!(c, ' ' | '\t')
}

fn is_wide(c: char) -> bool {
    matches!(c as u32,
        0x2E80..=0x303E | 0x3041..=0x33FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xA000..=0xA4CF | 0xAC00..=0xD7AF
        | 0xF900..=0xFAFF | 0xFE30..=0xFE4F | 0xFF00..=0xFFEF | 0x20000..=0x3FFFF)
}

/// The closing marks of East Asian text, which never begin a line.
fn no_break_before(c: char) -> bool {
    matches!(c, '\u{3001}' | '\u{3002}' | '\u{FF0C}' | '\u{FF0E}' | '\u{FF1A}' | '\u{FF1B}' | '\u{FF01}' | '\u{FF1F}'
        | '\u{FF09}' | '\u{3009}' | '\u{300B}' | '\u{300D}' | '\u{300F}' | '\u{3011}' | '\u{30FC}')
}

/// The opening marks, which never end a line.
fn no_break_after(c: char) -> bool {
    matches!(c, '\u{FF08}' | '\u{3008}' | '\u{300A}' | '\u{300C}' | '\u{300E}' | '\u{3010}')
}

/// Whether a line may end between these two characters.
fn may_break(a: char, b: char) -> bool {
    if is_blank(a) {
        return !is_blank(b);
    }
    if is_blank(b) {
        return false;
    }
    if matches!(a, '-' | '\u{2010}' | '\u{2013}' | '\u{2014}' | '\u{200B}') {
        return b.is_alphanumeric();
    }
    (is_wide(a) || is_wide(b)) && !no_break_before(b) && !no_break_after(a)
}
