//! CSS values an SVG can hold that the rest of the parser cannot read:
//! custom properties and `var()`, `light-dark()`, the CSS-wide keywords, and a
//! declaration nothing can read, which CSS drops so that what was there stays.
//!
//! A value is settled here, once, when its element is read, so everything
//! after this file sees plain values.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::str::FromStr;

use simplecss::Declaration;
use svgtypes::{Color, Length, LengthUnit, Paint};

use super::css_value::{color, math};
use super::AId;

/// How deep `var()` may nest, in one value and through custom properties.
const MAX_DEPTH: u32 = 64;
/// The longest value a substitution may make: past it the value is invalid,
/// as browsers treat one (a few kilobytes can double themselves into gigabytes).
const MAX_VALUE: usize = 1 << 20;

/// What the declarations of one element add to those of its parent.
#[derive(Default)]
struct Scope {
    parent: u32,
    /// `None`: declared `initial`, which hides the value of an ancestor.
    vars: HashMap<Box<str>, Option<Box<str>>>,
    /// `color-scheme`, when this element sets it: whether `light-dark()` takes its second side.
    dark: Option<bool>,
}

/// The scopes of a document. Most elements declare nothing and share their
/// parent's scope, so a look-up walks only the elements that declare.
pub(crate) struct Scopes {
    scopes: Vec<Scope>,
    /// The colour scheme the picture is shown in is dark.
    prefer_dark: bool,
    /// One `rem` in pixels: the font size of the root element.
    pub(crate) rem: f32,
    /// Bytes the scopes hold so far: see [`Scopes::take_made`].
    made: u64,
}

impl Default for Scopes {
    fn default() -> Self {
        Scopes::new(false)
    }
}

impl Scopes {
    /// The scopes of a picture shown in a dark colour scheme or a light one.
    pub(crate) fn new(prefer_dark: bool) -> Self {
        Scopes { scopes: vec![Scope::default()], prefer_dark, rem: 16.0, made: 0 }
    }

    /// The scope of an element with these declarations and the parent's scope `parent`.
    pub(crate) fn declare(&mut self, declared: &[Declaration], parent: u32) -> u32 {
        if !declared.iter().any(|d| d.name.starts_with("--") || d.name == "color-scheme") {
            return parent;
        }

        let mut own: HashMap<&str, (&str, bool)> = HashMap::new();
        let mut dark = None;
        for d in declared {
            if d.name == "color-scheme" {
                dark = Some(used_scheme_is_dark(d.value, self.prefer_dark));
            } else if d.name.starts_with("--") {
                if matches!(own.get(d.name), Some((_, true))) && !d.important {
                    continue;
                }
                own.insert(d.name, (d.value, d.important));
            }
        }
        // `inherit`, `unset` and `revert`: the parent's value, which a look-up finds anyway
        own.retain(|_, (v, _)| !matches!(v.to_ascii_lowercase().as_str(), "inherit" | "unset" | "revert" | "revert-layer"));

        let names: Vec<&str> = own.keys().copied().collect();
        let mut expand = Expand { scopes: self, parent, own: &own, done: HashMap::new(), visiting: Vec::new(), cycle: HashSet::new() };
        let mut vars = HashMap::with_capacity(names.len());
        let mut made = 0;
        for name in names {
            let value = expand.lookup(name, 0).map(String::into_boxed_str);
            made += value.as_ref().map_or(0, |v| v.len() as u64) + name.len() as u64;
            vars.insert(Box::from(name), value);
        }

        self.made += made;
        self.scopes.push(Scope { parent, vars, dark });
        (self.scopes.len() - 1) as u32
    }

    /// The bytes of custom properties settled since the last call, which go
    /// to the budget of the style sheets like any other work they cause.
    pub(crate) fn take_made(&mut self) -> u64 {
        std::mem::take(&mut self.made)
    }

    fn get(&self, mut scope: u32, name: &str) -> Option<&str> {
        loop {
            let s = &self.scopes[scope as usize];
            if let Some(v) = s.vars.get(name) {
                return v.as_deref();
            }
            if scope == 0 {
                return None;
            }
            scope = s.parent;
        }
    }

    /// Whether an element of `scope` is drawn in the dark colour scheme.
    pub(crate) fn dark(&self, mut scope: u32) -> bool {
        loop {
            let s = &self.scopes[scope as usize];
            if let Some(d) = s.dark {
                return d;
            }
            if scope == 0 {
                return false;
            }
            scope = s.parent;
        }
    }

    /// `value` with its functions settled for an element of `scope`; `None`:
    /// it cannot be settled, which is not the same as a value nothing can
    /// read (see [`Read`]).
    pub(crate) fn computed<'v>(&self, value: &'v str, scope: u32) -> Option<Cow<'v, str>> {
        if !value.contains('(') {
            return Some(Cow::Borrowed(value));
        }

        let mut now = Cow::Borrowed(value);
        if next_function(&now, 0, "var").is_some() {
            let own = HashMap::new();
            let mut expand = Expand { scopes: self, parent: scope, own: &own, done: HashMap::new(), visiting: Vec::new(), cycle: HashSet::new() };
            let mut out = String::new();
            if !expand.expand(&now, &mut out, 0) {
                return None;
            }
            now = Cow::Owned(out);
        }
        if next_function(&now, 0, "light-dark").is_some() {
            let mut out = String::new();
            if !light_dark(&now, self.dark(scope), &mut out, 0) {
                return None;
            }
            now = Cow::Owned(out);
        }
        Some(now)
    }
}

/// Whether the colour scheme an element with this `color-scheme` is drawn in
/// is dark: the scheme the picture is shown in when the element names it,
/// else the one it names, else (`normal`) light, as a browser chooses.
fn used_scheme_is_dark(value: &str, prefer_dark: bool) -> bool {
    let (mut light, mut dark) = (false, false);
    for word in value.split_ascii_whitespace() {
        if word.eq_ignore_ascii_case("light") {
            light = true;
        } else if word.eq_ignore_ascii_case("dark") {
            dark = true;
        }
    }
    dark && (prefer_dark || !light)
}

struct Expand<'a> {
    scopes: &'a Scopes,
    parent: u32,
    /// The custom properties the element itself declares, not yet settled.
    own: &'a HashMap<&'a str, (&'a str, bool)>,
    done: HashMap<&'a str, Option<String>>,
    visiting: Vec<&'a str>,
    cycle: HashSet<&'a str>,
}

impl<'a> Expand<'a> {
    fn lookup(&mut self, name: &str, depth: u32) -> Option<String> {
        let Some((&key, &(value, _))) = self.own.get_key_value(name) else {
            return self.scopes.get(self.parent, name).map(str::to_string);
        };
        if let Some(done) = self.done.get(key) {
            return done.clone();
        }
        if let Some(at) = self.visiting.iter().position(|n| *n == key) {
            // every property of a cycle is invalid, whatever fallback one of them has
            self.cycle.extend(self.visiting[at..].iter().copied());
            return None;
        }

        self.visiting.push(key);
        let mut out = String::new();
        let good = !value.eq_ignore_ascii_case("initial") && self.expand(value, &mut out, depth + 1);
        self.visiting.pop();

        let result = (good && !self.cycle.contains(key)).then_some(out);
        self.done.insert(key, result.clone());
        result
    }

    /// `s` into `out` with each `var()` replaced; false: the value is invalid.
    fn expand(&mut self, s: &str, out: &mut String, depth: u32) -> bool {
        if depth > MAX_DEPTH {
            return false;
        }

        let mut at = 0;
        while let Some((start, open)) = next_function(s, at, "var") {
            out.push_str(&s[at..start]);
            let close = close_of(s, open);
            let (name, fallback) = first_argument(&s[open + 1..close]);
            let name = name.trim();
            if !name.starts_with("--") {
                return false;
            }
            match self.lookup(name, depth) {
                Some(v) => out.push_str(&v),
                None => match fallback {
                    Some(f) => {
                        if !self.expand(f.trim(), out, depth + 1) {
                            return false;
                        }
                    }
                    None => return false,
                },
            }
            if out.len() > MAX_VALUE {
                return false;
            }
            at = (close + 1).min(s.len());
        }
        out.push_str(&s[at..]);
        out.len() <= MAX_VALUE
    }
}

fn light_dark(s: &str, dark: bool, out: &mut String, depth: u32) -> bool {
    if depth > MAX_DEPTH {
        return false;
    }

    let mut at = 0;
    while let Some((start, open)) = next_function(s, at, "light-dark") {
        out.push_str(&s[at..start]);
        let close = close_of(s, open);
        let (light, other) = first_argument(&s[open + 1..close]);
        let Some(other) = other else {
            return false;
        };
        if !light_dark(if dark { other } else { light }.trim(), dark, out, depth + 1) {
            return false;
        }
        at = (close + 1).min(s.len());
    }
    out.push_str(&s[at..]);
    true
}

fn is_name_start(c: u8) -> bool {
    c.is_ascii_alphabetic() || c == b'_' || c == b'-' || c >= 0x80
}

/// The next call of the function `name` at or after `from`, outside strings
/// and bare URLs: where its name begins and where its `(` is.
fn next_function(s: &str, from: usize, name: &str) -> Option<(usize, usize)> {
    let b = s.as_bytes();
    let mut i = from;
    while i < b.len() {
        match b[i] {
            q @ (b'"' | b'\'') => i = after_string(b, i, q),
            b'\\' => i += 2,
            c if is_name_start(c) => {
                let start = i;
                while i < b.len() && (is_name_start(b[i]) || b[i].is_ascii_digit()) {
                    i += 1;
                }
                if b.get(i) == Some(&b'(') {
                    // ASCII: `start..i` may hold other bytes only when it is not the name
                    let found = &b[start..i];
                    if found.eq_ignore_ascii_case(name.as_bytes()) {
                        return Some((start, i));
                    }
                    if found.eq_ignore_ascii_case(b"url") && !is_quoted(b, i + 1) {
                        i = close_of(s, i);
                    }
                }
            }
            _ => i += 1,
        }
    }
    None
}

fn is_quoted(b: &[u8], from: usize) -> bool {
    b[from..].iter().find(|c| !c.is_ascii_whitespace()).is_some_and(|c| matches!(c, b'"' | b'\''))
}

fn after_string(b: &[u8], start: usize, quote: u8) -> usize {
    let mut i = start + 1;
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            c if c == quote => return i + 1,
            _ => i += 1,
        }
    }
    b.len()
}

/// The `)` of the `(` at `open`; a function left open ends with the text, as in CSS.
fn close_of(s: &str, open: usize) -> usize {
    let b = s.as_bytes();
    let mut depth = 0usize;
    let mut i = open;
    while i < b.len() {
        match b[i] {
            q @ (b'"' | b'\'') => {
                i = after_string(b, i, q);
                continue;
            }
            b'\\' => {
                i += 2;
                continue;
            }
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    return i;
                }
            }
            _ => {}
        }
        i += 1;
    }
    b.len()
}

/// Splits the arguments of a function at its first comma of their own.
fn first_argument(args: &str) -> (&str, Option<&str>) {
    let b = args.as_bytes();
    let mut depth = 0usize;
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            q @ (b'"' | b'\'') => {
                i = after_string(b, i, q);
                continue;
            }
            b'\\' => {
                i += 2;
                continue;
            }
            b'(' => depth += 1,
            b')' => depth = depth.saturating_sub(1),
            b',' if depth == 0 => return (&args[..i], Some(&args[i + 1..])),
            _ => {}
        }
        i += 1;
    }
    (args, None)
}

/// What a value of a property comes to on its element.
pub(crate) enum Read<'v> {
    /// The value.
    Value(Cow<'v, str>),
    /// The declaration is invalid and is dropped: what the cascade had stays.
    Dropped,
    /// The property has no value here, whatever the cascade had: it inherits
    /// or is at its initial value, as `unset` says. A value that only turns
    /// out bad after `var()` is this one too, since by then it has won.
    Unset,
}

/// What `computed` (of [`Scopes::computed`], for `value`) comes to for the
/// property `aid` of an element drawn in the dark scheme or not. `author` is
/// for a value of author CSS (a style sheet, a `style` attribute); false for a
/// presentation attribute, which reads two system colours more (see
/// [`is_accent`]).
pub(crate) fn read<'v>(aid: AId, value: &str, computed: Option<&'v Cow<'_, str>>, rem: f32, dark: bool, author: bool) -> Read<'v> {
    let Some(now) = computed else {
        return Read::Unset;
    };
    let substituted = now.as_ref() != value;
    let text = now.trim();
    if text.eq_ignore_ascii_case("initial") {
        return match initial_value(aid) {
            Some(v) => Read::Value(Cow::Borrowed(v)),
            None => Read::Unset,
        };
    }
    if text.eq_ignore_ascii_case("unset") || text.eq_ignore_ascii_case("revert") || text.eq_ignore_ascii_case("revert-layer") {
        return Read::Unset;
    }
    let plain = plain_value(aid, text, rem, dark, author);
    if readable(aid, &plain) {
        Read::Value(plain)
    } else if substituted {
        Read::Unset
    } else {
        Read::Dropped
    }
}

/// `text` as the readers after this file read it: a function or a spelling
/// that says the same in the words they know, or `text` as it is.
fn plain_value<'v>(aid: AId, text: &'v str, rem: f32, dark: bool, author: bool) -> Cow<'v, str> {
    if is_paint_property(aid) {
        // keywords of CSS go in any case; those readers know one spelling
        for word in ["currentColor", "none", "context-fill", "context-stroke"] {
            if text.eq_ignore_ascii_case(word) {
                return Cow::Borrowed(word);
            }
        }
        // `AccentColor` and `AccentColorText` are no colour in author CSS: the
        // declaration is invalid there, and drops
        if !(author && is_accent(text)) {
            if let Some(color) = system_color(text, dark) {
                return Cow::Borrowed(color);
            }
        }
        if text.ends_with(')') && Color::from_str(text).is_err() {
            if let Some(color) = color(text) {
                return Cow::Owned(color);
            }
        }
    } else if is_number_property(aid) {
        let mut plain = Cow::Borrowed(text);
        if text.contains('(') {
            if let Some(v) = math(text) {
                plain = Cow::Owned(v);
            }
        }
        // units go in any case
        if plain.bytes().any(|c| c.is_ascii_uppercase()) {
            plain = Cow::Owned(plain.to_ascii_lowercase());
        }
        if let Some(px) = rem_in_px(&plain, rem) {
            return Cow::Owned(px);
        }
        return plain;
    }
    Cow::Borrowed(text)
}

/// `AccentColor` and `AccentColorText`, the two system colours Chrome takes in
/// a presentation attribute (`fill="AccentColor"`) and not in author CSS, a
/// style sheet or a `style` attribute, where the declaration is invalid.
pub(crate) fn is_accent(name: &str) -> bool {
    let name = name.trim();
    name.eq_ignore_ascii_case("AccentColor") || name.eq_ignore_ascii_case("AccentColorText")
}

/// A system colour of CSS (`Canvas`, `CanvasText`, ...) in the light or the
/// dark scheme, as Chrome has them; the colours CSS 2 named among them too.
pub(crate) fn system_color(name: &str, dark: bool) -> Option<&'static str> {
    const COLORS: &[(&str, &str, &str)] = &[
        ("canvas", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("canvastext", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("linktext", "rgb(0,0,238)", "rgb(158,158,255)"),
        ("visitedtext", "rgb(85,26,139)", "rgb(208,173,240)"),
        ("activetext", "rgb(255,0,0)", "rgb(255,0,0)"),
        ("buttonface", "rgb(239,239,239)", "rgb(107,107,107)"),
        ("buttontext", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("buttonborder", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("field", "rgb(255,255,255)", "rgb(59,59,59)"),
        ("fieldtext", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("highlight", "rgba(128,188,254,0.6)", "rgba(179,215,255,0.8)"),
        ("highlighttext", "rgb(0,0,0)", "rgb(0,0,0)"),
        ("selecteditem", "rgb(179,215,255)", "rgb(153,200,255)"),
        ("selecteditemtext", "rgb(0,0,0)", "rgb(59,59,59)"),
        ("mark", "rgb(255,255,0)", "rgb(255,255,0)"),
        ("marktext", "rgb(0,0,0)", "rgb(0,0,0)"),
        ("graytext", "rgb(128,128,128)", "rgb(128,128,128)"),
        ("accentcolor", "rgb(0,117,255)", "rgb(0,117,255)"),
        ("accentcolortext", "rgb(255,255,255)", "rgb(255,255,255)"),
        ("activeborder", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("activecaption", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("appworkspace", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("background", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("buttonhighlight", "rgb(239,239,239)", "rgb(107,107,107)"),
        ("buttonshadow", "rgb(239,239,239)", "rgb(107,107,107)"),
        ("captiontext", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("inactiveborder", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("inactivecaption", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("inactivecaptiontext", "rgb(128,128,128)", "rgb(128,128,128)"),
        ("infobackground", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("infotext", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("menu", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("menutext", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("scrollbar", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("threeddarkshadow", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("threedface", "rgb(239,239,239)", "rgb(107,107,107)"),
        ("threedhighlight", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("threedlightshadow", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("threedshadow", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("window", "rgb(255,255,255)", "rgb(18,18,18)"),
        ("windowframe", "rgb(0,0,0)", "rgb(255,255,255)"),
        ("windowtext", "rgb(0,0,0)", "rgb(255,255,255)"),
    ];
    let name = name.trim();
    COLORS.iter().find(|c| c.0.eq_ignore_ascii_case(name)).map(|c| if dark { c.2 } else { c.1 })
}

fn is_paint_property(aid: AId) -> bool {
    matches!(aid, AId::Fill | AId::Stroke | AId::Color | AId::StopColor | AId::FloodColor | AId::LightingColor | AId::BackgroundColor)
}

fn is_number_property(aid: AId) -> bool {
    matches!(
        aid,
        AId::X
            | AId::Y
            | AId::Width
            | AId::Height
            | AId::Cx
            | AId::Cy
            | AId::R
            | AId::Rx
            | AId::Ry
            | AId::FontSize
            | AId::StrokeWidth
            | AId::StrokeDashoffset
            | AId::StrokeMiterlimit
            | AId::LetterSpacing
            | AId::WordSpacing
            | AId::BaselineShift
            | AId::Opacity
            | AId::FillOpacity
            | AId::StrokeOpacity
            | AId::StopOpacity
            | AId::FloodOpacity
    )
}

/// `1.5rem` in pixels: the unit SVG has no name for.
pub(crate) fn rem_in_px(text: &str, rem: f32) -> Option<String> {
    let n: f32 = text.strip_suffix("rem")?.trim().parse().ok()?;
    n.is_finite().then(|| format!("{}px", n * rem))
}

/// Whether the parser can read `value` for the property `aid`. A property not
/// named here has a reader of its own that ignores what it cannot read.
fn readable(aid: AId, value: &str) -> bool {
    if value.eq_ignore_ascii_case("inherit") {
        return true;
    }

    let length = || Length::from_str(value).ok();
    match aid {
        AId::Fill | AId::Stroke => Paint::from_str(value).is_ok(),
        AId::Color | AId::StopColor | AId::FloodColor | AId::LightingColor | AId::BackgroundColor => Color::from_str(value).is_ok(),
        AId::Opacity | AId::FillOpacity | AId::StrokeOpacity | AId::StopOpacity | AId::FloodOpacity => {
            length().is_some_and(|l| matches!(l.unit, LengthUnit::None | LengthUnit::Percent))
        }
        AId::StrokeWidth => length().is_some_and(|l| l.number >= 0.0),
        AId::X | AId::Y | AId::Cx | AId::Cy => length().is_some(),
        AId::Width | AId::Height | AId::R | AId::Rx | AId::Ry => length().is_some_and(|l| l.number >= 0.0),
        AId::StrokeDashoffset => length().is_some(),
        AId::FontSize => {
            length().is_some_and(|l| l.number >= 0.0)
                || matches!(
                    value.to_ascii_lowercase().as_str(),
                    "xx-small" | "x-small" | "small" | "medium" | "large" | "x-large" | "xx-large" | "xxx-large" | "larger" | "smaller"
                )
        }
        AId::LetterSpacing | AId::WordSpacing => value.eq_ignore_ascii_case("normal") || length().is_some(),
        AId::StrokeMiterlimit => value.parse::<f64>().is_ok_and(|n| n >= 0.0),
        AId::StrokeLinecap => one_of(value, &["butt", "round", "square"]),
        AId::StrokeLinejoin => one_of(value, &["miter", "miter-clip", "arcs", "round", "bevel"]),
        AId::FillRule | AId::ClipRule => one_of(value, &["nonzero", "evenodd"]),
        AId::TextAnchor => one_of(value, &["start", "middle", "end"]),
        AId::Visibility => one_of(value, &["visible", "hidden", "collapse"]),
        _ => true,
    }
}

fn one_of(value: &str, words: &[&str]) -> bool {
    words.iter().any(|w| value.eq_ignore_ascii_case(w))
}

/// The colour in the `background` shorthand, or none: the shorthand sets all
/// of the background, so with no colour it says there is none.
pub(crate) fn background_color(value: &str) -> &str {
    // the colour of a list of layers is in its last one
    let b = value.as_bytes();
    let mut last = None;
    let mut depth = 0usize;
    let mut start = 0;
    let mut i = 0;
    while i <= b.len() {
        let c = b.get(i).copied().unwrap_or(b' ');
        match c {
            b'(' => depth += 1,
            b')' => depth = depth.saturating_sub(1),
            b' ' | b'\t' | b'\n' | b'\r' | b',' | b'/' if depth == 0 => {
                let token = &value[start..i];
                if !token.is_empty() && (Color::from_str(token).is_ok() || token.eq_ignore_ascii_case("currentcolor")) {
                    last = Some(token);
                }
                start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    last.unwrap_or("transparent")
}

/// The initial value of a property, for the ones with an initial value other
/// than having none: an inherited property has to name it to stop inheriting.
pub(crate) fn initial_value(aid: AId) -> Option<&'static str> {
    Some(match aid {
        AId::ImageRendering | AId::ShapeRendering | AId::TextRendering => "auto",

        AId::ClipPath
        | AId::Filter
        | AId::MarkerEnd
        | AId::MarkerMid
        | AId::MarkerStart
        | AId::Mask
        | AId::Stroke
        | AId::StrokeDasharray
        | AId::TextDecoration => "none",

        AId::FontStretch
        | AId::FontStyle
        | AId::FontVariant
        | AId::FontWeight
        | AId::LetterSpacing
        | AId::WordSpacing => "normal",

        AId::Fill | AId::FloodColor | AId::StopColor => "black",

        AId::FillOpacity
        | AId::FloodOpacity
        | AId::Opacity
        | AId::StopOpacity
        | AId::StrokeOpacity => "1",

        AId::ClipRule | AId::FillRule => "nonzero",

        AId::BaselineShift => "baseline",
        AId::ColorInterpolationFilters => "linearRGB",
        AId::Direction => "ltr",
        AId::Display => "inline",
        AId::FontSize => "medium",
        AId::Overflow => "visible",
        AId::StrokeDashoffset => "0",
        AId::StrokeLinecap => "butt",
        AId::StrokeLinejoin => "miter",
        AId::StrokeMiterlimit => "4",
        AId::StrokeWidth => "1",
        AId::TextAnchor => "start",
        AId::Visibility => "visible",
        AId::WritingMode => "lr-tb",
        _ => return None,
    })
}
