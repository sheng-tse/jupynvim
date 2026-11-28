// Copyright 2016 the SimpleCSS Authors
// SPDX-License-Identifier: Apache-2.0 OR MIT

/*!
A simple [CSS 2.1](https://www.w3.org/TR/CSS21/) parser and selector.

This is not a browser-grade CSS parser. If you need one,
use [cssparser](https://crates.io/crates/cssparser) +
[selectors](https://crates.io/crates/selectors).

Since it's very simple we will start with limitations:

## Limitations

- [At-rules](https://www.w3.org/TR/CSS21/syndata.html#at-rules) are not supported.
  They will be skipped during parsing.
- Property values are not parsed.
  In CSS like `* { width: 5px }` you will get a `width` property with a `5px` value as a string.
- CDO/CDC comments are not supported.
- Parser is case sensitive. All keywords must be lowercase.
- Unicode escape, like `\26`, is not supported.

## Features

- Selector matching support.
- The rules are sorted by specificity.
- `!important` parsing support.
- Has a high-level parsers and low-level, zero-allocation tokenizers.
- No unsafe.
*/

// LINEBENDER LINT SET - lib.rs - v2
// See https://linebender.org/wiki/canonical-lints/
// These lints aren't included in Cargo.toml because they
// shouldn't apply to examples and tests
#![warn(unused_crate_dependencies)]
#![warn(clippy::print_stdout, clippy::print_stderr)]
// Targeting e.g. 32-bit means structs containing usize can give false positives for 64-bit.
#![cfg_attr(target_pointer_width = "64", warn(clippy::trivially_copy_pass_by_ref))]
// END LINEBENDER LINT SET
#![cfg_attr(docsrs, feature(doc_auto_cfg))]
#![cfg_attr(all(not(feature = "std"), not(test)), no_std)]
// The following lints are part of the Linebender standard set,
// but resolving them has been deferred for now.
// Feel free to send a PR that solves one or more of these.
#![allow(
    missing_debug_implementations,
    unreachable_pub,
    clippy::use_self,
    clippy::missing_assert_message,
    clippy::missing_panics_doc,
    clippy::exhaustive_enums,
    clippy::unseparated_literal_suffix
)]
#![cfg_attr(test, allow(unused_crate_dependencies))] // Some dev dependencies are only used in tests

extern crate alloc;

use alloc::vec::Vec;
use core::fmt;

use log::warn;

mod selector;
mod stream;

pub use selector::*;
use stream::Stream;

/// A list of possible errors.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Error {
    /// The steam ended earlier than we expected.
    ///
    /// Should only appear on invalid input data.
    UnexpectedEndOfStream,

    /// An invalid ident.
    InvalidIdent(TextPos),

    /// An unclosed comment.
    InvalidComment(TextPos),

    /// An invalid declaration value.
    InvalidValue(TextPos),

    /// An invalid byte.
    #[allow(missing_docs)]
    InvalidByte {
        expected: u8,
        actual: u8,
        pos: TextPos,
    },

    /// A missing selector.
    SelectorMissing,

    /// An unexpected selector.
    UnexpectedSelector,

    /// An unexpected combinator.
    UnexpectedCombinator,

    /// An invalid or unsupported attribute selector.
    InvalidAttributeSelector,

    /// An invalid language pseudo-class.
    InvalidLanguagePseudoClass,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            Error::UnexpectedEndOfStream => {
                write!(f, "unexpected end of stream")
            }
            Error::InvalidIdent(pos) => {
                write!(f, "invalid ident at {}", pos)
            }
            Error::InvalidComment(pos) => {
                write!(f, "invalid comment at {}", pos)
            }
            Error::InvalidValue(pos) => {
                write!(f, "invalid value at {}", pos)
            }
            Error::InvalidByte {
                expected,
                actual,
                pos,
            } => {
                write!(
                    f,
                    "expected '{}' not '{}' at {}",
                    expected as char, actual as char, pos
                )
            }
            Error::SelectorMissing => {
                write!(f, "selector missing")
            }
            Error::UnexpectedSelector => {
                write!(f, "unexpected selector")
            }
            Error::UnexpectedCombinator => {
                write!(f, "unexpected combinator")
            }
            Error::InvalidAttributeSelector => {
                write!(f, "invalid or unsupported attribute selector")
            }
            Error::InvalidLanguagePseudoClass => {
                write!(f, "invalid language pseudo-class")
            }
        }
    }
}

#[cfg(feature = "std")]
impl std::error::Error for Error {}

/// A position in text.
///
/// Position indicates a row/line and a column in the original text. Starting from 1:1.
#[derive(Clone, Copy, PartialEq, Debug)]
#[allow(missing_docs)]
pub struct TextPos {
    pub row: u32,
    pub col: u32,
}

impl TextPos {
    /// Constructs a new `TextPos`.
    ///
    /// Should not be invoked manually, but rather via `Stream::gen_text_pos`.
    pub fn new(row: u32, col: u32) -> TextPos {
        TextPos { row, col }
    }
}

impl fmt::Display for TextPos {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}", self.row, self.col)
    }
}

/// A declaration.
#[derive(Clone, Copy, PartialEq, Debug)]
#[allow(missing_docs)]
pub struct Declaration<'a> {
    pub name: &'a str,
    pub value: &'a str,
    pub important: bool,
}

/// A rule.
#[derive(Clone, Debug)]
pub struct Rule<'a> {
    /// A rule selector.
    pub selector: Selector<'a>,
    /// A rule declarations.
    pub declarations: Vec<Declaration<'a>>,
}

/// A style sheet.
#[derive(Clone, Debug)]
pub struct StyleSheet<'a> {
    /// A list of rules.
    pub rules: Vec<Rule<'a>>,
}

impl<'a> StyleSheet<'a> {
    /// Creates an empty style sheet.
    pub fn new() -> Self {
        StyleSheet { rules: Vec::new() }
    }

    /// Parses a style sheet from text.
    ///
    /// At-rules are not supported and will be skipped.
    ///
    /// # Errors
    ///
    /// Doesn't produce any errors. In worst case scenario will return an empty stylesheet.
    ///
    /// All warnings will be logged.
    pub fn parse(text: &'a str) -> Self {
        let mut sheet = StyleSheet::new();
        sheet.parse_more(text);
        sheet
    }

    /// Parses a style sheet from a text to the current style sheet.
    pub fn parse_more(&mut self, text: &'a str) {
        self.parse_more_in(text, &Media::default());
    }

    /// Parses a style sheet from a text to the current style sheet, with its
    /// `@media` rules asked about `media`.
    pub fn parse_more_in(&mut self, text: &'a str, media: &Media) {
        let mut s = Stream::from(text);

        if s.skip_spaces_and_comments().is_err() {
            return;
        }

        // The `@media` blocks that hold and are open around what is read
        // next: a count, not a recursion, so no nesting is too deep for the
        // stack, and a browser has no limit either.
        let mut open: u64 = 0;
        while !s.at_end() {
            if s.skip_spaces_and_comments().is_err() || s.at_end() {
                break;
            }
            if open > 0 && s.curr_byte() == Ok(b'}') {
                s.advance(1);
                open -= 1;
                continue;
            }

            let before = s.pos();
            if let Ok(true) = consume_statement(&mut s, &mut self.rules, media, open > 0) {
                open += 1;
            }
            if s.pos() == before {
                s.advance(1);
            }
        }

        if !s.at_end() {
            warn!("{} bytes were left.", s.slice_tail().len());
        }

        // Remove empty rules.
        self.rules.retain(|rule| !rule.declarations.is_empty());

        // Sort the rules by specificity.
        self.rules
            .sort_by_cached_key(|rule| rule.selector.specificity());
    }
}

impl fmt::Display for StyleSheet<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (i, rule) in self.rules.iter().enumerate() {
            write!(f, "{} {{ ", rule.selector)?;
            for dec in &rule.declarations {
                write!(f, "{}:{}", dec.name, dec.value)?;
                if dec.important {
                    write!(f, " !important")?;
                }
                write!(f, ";")?;
            }
            write!(f, " }}")?;

            if i != self.rules.len() - 1 {
                writeln!(f)?;
            }
        }

        Ok(())
    }
}

impl Default for StyleSheet<'_> {
    fn default() -> Self {
        Self::new()
    }
}

/// What the `@media` rules of a style sheet are asked about: a picture drawn
/// on a screen, as a browser draws an SVG in an `img`, whose own size is its
/// viewport.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Media {
    /// The colour scheme it is shown in is dark (`prefers-color-scheme`).
    pub dark: bool,
    /// Its width and height in CSS pixels; `None`: no query of a size holds.
    pub viewport: Option<(f32, f32)>,
}

/// One rule or at-rule, `nested` in a block. True: it opened an `@media`
/// block that holds, whose statements come next, up to its `}`.
fn consume_statement<'a>(
    s: &mut Stream<'a>,
    rules: &mut Vec<Rule<'a>>,
    media: &Media,
    nested: bool,
) -> Result<bool, Error> {
    if s.curr_byte() == Ok(b'@') {
        s.advance(1);
        consume_at_rule(s, media)
    } else {
        consume_rule_set(s, rules, nested).map(|()| false)
    }
}

fn consume_at_rule(s: &mut Stream<'_>, media: &Media) -> Result<bool, Error> {
    let ident = s.consume_ident()?;
    if !ident.eq_ignore_ascii_case("media") {
        warn!("The @{} rule is not supported. Skipped.", ident);
    }

    let start = s.pos();
    s.advance(prelude_len(s.slice_tail()));
    let query = s.slice_back(start);

    match s.curr_byte()? {
        b';' => s.advance(1),
        b'{' if ident.eq_ignore_ascii_case("media") && media_applies(query, media) => {
            s.advance(1);
            return Ok(true);
        }
        b'{' => consume_block(s),
        _ => {}
    }

    Ok(false)
}

/// Whether a media query list holds for `media`, as Media Queries 4 reads
/// one: one of its queries holds. An empty list is all media; a query that
/// cannot be read is `not all`, and one that comes to unknown (it asks
/// something this does not know) is false, `not` in front of it or not.
pub fn media_applies(list: &str, media: &Media) -> bool {
    let tokens = media_tokens(list);
    if tokens.is_empty() {
        return true;
    }
    let mut depth = 0u32;
    let mut start = 0;
    for (i, tok) in tokens.iter().enumerate() {
        match tok {
            Tok::Delim("(" | "[" | "{") | Tok::Function(_) => depth += 1,
            Tok::Delim(")" | "]" | "}") => depth = depth.saturating_sub(1),
            Tok::Delim(",") if depth == 0 => {
                if query(&tokens[start..i], media) == Some(Truth::True) {
                    return true;
                }
                start = i + 1;
            }
            _ => {}
        }
    }
    query(&tokens[start..], media) == Some(Truth::True)
}

/// A token of a media query, as CSS Syntax 3 cuts one; blanks and comments
/// only part them.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Tok<'a> {
    /// A word.
    Ident(&'a str),
    /// A word right before `(`, which the token holds.
    Function(&'a str),
    /// A number, its unit (`""`, `"px"`, `"%"`), and whether it is an integer
    /// token: no point and no exponent (`0` is, `0.0` and `0e0` are not).
    Number(f64, &'a str, bool),
    /// Anything else: one character, `<=`, `>=`, or a string.
    Delim(&'a str),
}

fn media_tokens(text: &str) -> Vec<Tok<'_>> {
    let b = text.as_bytes();
    let name_byte = |c: u8| c.is_ascii_alphanumeric() || c == b'-' || c == b'_' || c >= 0x80;
    let name_start = |i: usize| match b.get(i) {
        Some(&c) if c.is_ascii_alphabetic() || c == b'_' || c >= 0x80 => true,
        Some(b'-') => b.get(i + 1).is_some_and(|&c| c.is_ascii_alphabetic() || c == b'_' || c == b'-' || c >= 0x80),
        _ => false,
    };
    let digit = |i: usize| b.get(i).is_some_and(u8::is_ascii_digit);
    let number_start = |i: usize| match b.get(i) {
        Some(b'0'..=b'9') => true,
        Some(b'.') => digit(i + 1),
        Some(b'+' | b'-') => digit(i + 1) || (b.get(i + 1) == Some(&b'.') && digit(i + 2)),
        _ => false,
    };

    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        let c = b[i];
        if c.is_ascii_whitespace() {
            i += 1;
        } else if c == b'/' && b.get(i + 1) == Some(&b'*') {
            i = text[i + 2..].find("*/").map_or(b.len(), |end| i + 2 + end + 2);
        } else if c == b'"' || c == b'\'' {
            let mut end = i + 1;
            while end < b.len() && b[end] != c {
                end += if b[end] == b'\\' { 2 } else { 1 };
            }
            let end = (end + 1).min(b.len());
            out.push(Tok::Delim(&text[i..end]));
            i = end;
        } else if number_start(i) {
            let from = i;
            i += 1;
            while digit(i) {
                i += 1;
            }
            if b.get(i) == Some(&b'.') && digit(i + 1) {
                i += 1;
                while digit(i) {
                    i += 1;
                }
            }
            if matches!(b.get(i), Some(b'e' | b'E')) && (digit(i + 1) || (matches!(b.get(i + 1), Some(b'+' | b'-')) && digit(i + 2))) {
                i += 2;
                while digit(i) {
                    i += 1;
                }
            }
            let number = text[from..i].parse().unwrap_or(f64::NAN);
            let integer = !text[from..i].contains(['.', 'e', 'E']);
            let unit_from = i;
            if b.get(i) == Some(&b'%') {
                i += 1;
            } else if name_start(i) {
                while i < b.len() && name_byte(b[i]) {
                    i += 1;
                }
            }
            out.push(Tok::Number(number, &text[unit_from..i], integer));
        } else if name_start(i) {
            let from = i;
            while i < b.len() && name_byte(b[i]) {
                i += 1;
            }
            if b.get(i) == Some(&b'(') {
                i += 1;
                out.push(Tok::Function(&text[from..i - 1]));
            } else {
                out.push(Tok::Ident(&text[from..i]));
            }
        } else if (c == b'<' || c == b'>') && b.get(i + 1) == Some(&b'=') {
            out.push(Tok::Delim(&text[i..i + 2]));
            i += 2;
        } else {
            let len = text[i..].chars().next().map_or(1, char::len_utf8);
            out.push(Tok::Delim(&text[i..i + len]));
            i += len;
        }
    }
    out
}

/// What a media query comes to: Media Queries 4 reads it in three values.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Truth {
    True,
    False,
    Unknown,
}

impl Truth {
    fn of(holds: bool) -> Truth {
        if holds {
            Truth::True
        } else {
            Truth::False
        }
    }

    fn not(self) -> Truth {
        match self {
            Truth::True => Truth::False,
            Truth::False => Truth::True,
            Truth::Unknown => Truth::Unknown,
        }
    }

    fn and(self, other: Truth) -> Truth {
        match (self, other) {
            (Truth::False, _) | (_, Truth::False) => Truth::False,
            (Truth::True, Truth::True) => Truth::True,
            _ => Truth::Unknown,
        }
    }

    fn or(self, other: Truth) -> Truth {
        self.not().and(other.not()).not()
    }
}

fn is_word(t: Option<&Tok<'_>>, word: &str) -> bool {
    matches!(t, Some(Tok::Ident(w)) if w.eq_ignore_ascii_case(word))
}

/// One media query of a list; `None`: it cannot be read.
fn query(t: &[Tok<'_>], media: &Media) -> Option<Truth> {
    match t.first()? {
        Tok::Ident(w) if w.eq_ignore_ascii_case("not") && matches!(t.get(1), Some(Tok::Ident(_))) => Some(typed(&t[1..], media)?.not()),
        Tok::Ident(w) if w.eq_ignore_ascii_case("only") => typed(&t[1..], media),
        Tok::Ident(w) if !w.eq_ignore_ascii_case("not") => typed(t, media),
        _ => match condition(t, true, media, 0)? {
            (v, []) => Some(v),
            _ => None,
        },
    }
}

/// A media type, and what may follow it: `and` and a condition with no `or`.
fn typed(t: &[Tok<'_>], media: &Media) -> Option<Truth> {
    let Some(Tok::Ident(kind)) = t.first() else {
        return None;
    };
    if ["only", "not", "and", "or", "layer"].iter().any(|w| kind.eq_ignore_ascii_case(w)) {
        return None;
    }
    // a picture is on a screen
    let v = Truth::of(kind.eq_ignore_ascii_case("all") || kind.eq_ignore_ascii_case("screen"));
    match &t[1..] {
        [] => Some(v),
        [and, rest @ ..] if is_word(Some(and), "and") => match condition(rest, false, media, 0)? {
            (c, []) => Some(v.and(c)),
            _ => None,
        },
        _ => None,
    }
}

/// How deep parentheses of a media query are read: past it a condition is
/// unknown, so a hostile query costs neither the stack nor time.
const MAX_NESTING: u32 = 64;

/// A condition, which may join its parts with `or` when `or` is true, inside
/// `depth` parentheses; and the tokens after it.
fn condition<'t, 'a>(t: &'t [Tok<'a>], or: bool, media: &Media, depth: u32) -> Option<(Truth, &'t [Tok<'a>])> {
    if is_word(t.first(), "not") {
        let (v, rest) = in_parens(&t[1..], media, depth)?;
        return Some((v.not(), rest));
    }
    let (mut v, mut rest) = in_parens(t, media, depth)?;
    let mut joined_by_and = None;
    while let Some(Tok::Ident(w)) = rest.first() {
        let and = w.eq_ignore_ascii_case("and");
        if !(and || (or && w.eq_ignore_ascii_case("or"))) || joined_by_and.is_some_and(|j| j != and) {
            break;
        }
        joined_by_and = Some(and);
        let (next, after) = in_parens(&rest[1..], media, depth)?;
        v = if and { v.and(next) } else { v.or(next) };
        rest = after;
    }
    Some((v, rest))
}

/// A condition or a feature in parentheses, or anything else in them or in a
/// function, which is unknown; and the tokens after it. A block left open
/// is closed by the end, as CSS reads one.
fn in_parens<'t, 'a>(t: &'t [Tok<'a>], media: &Media, depth: u32) -> Option<(Truth, &'t [Tok<'a>])> {
    let open = t.first()?;
    if !matches!(open, Tok::Delim("(") | Tok::Function(_)) {
        return None;
    }
    let mut open_blocks = 0u32;
    let mut close = t.len();
    for (i, tok) in t.iter().enumerate() {
        match tok {
            Tok::Delim("(") | Tok::Function(_) => open_blocks += 1,
            Tok::Delim(")") => {
                open_blocks -= 1;
                if open_blocks == 0 {
                    close = i;
                    break;
                }
            }
            _ => {}
        }
    }
    let inner = &t[1..close];
    let rest = t.get(close + 1..).unwrap_or(&[]);
    let v = match open {
        Tok::Function(_) => Truth::Unknown,
        _ if depth >= MAX_NESTING => Truth::Unknown,
        _ => match condition(inner, true, media, depth + 1) {
            Some((v, [])) => v,
            _ => feature(inner, media).map_or(Truth::Unknown, Truth::of),
        },
    };
    Some((v, rest))
}

/// What a feature compares: a length in CSS pixels, a ratio, a resolution in
/// pixels of the drawing per CSS pixel, or a number.
#[derive(Clone, Copy)]
enum Quantity {
    Length(f64),
    Ratio(f64, f64),
    Resolution(f64),
    Number(f64),
    /// An integer, which only an integer token names (`color`, `monochrome`).
    Count(f64),
}

/// The answer of a feature whose values are words, the words it may have,
/// and whether it is true alone, as `(feature)`; `None`: no such feature,
/// or one that asks a size nobody gave.
fn word_feature(name: &str, media: &Media) -> Option<(&'static str, &'static [&'static str], bool)> {
    // what an SVG in an `img` answers in Chrome: nothing asks for less
    // motion, contrast or transparency, no colour is forced, no script runs
    Some(match name {
        "prefers-color-scheme" => (if media.dark { "dark" } else { "light" }, &["light", "dark"][..], true),
        "orientation" => {
            let (w, h) = media.viewport?;
            (if w > h { "landscape" } else { "portrait" }, &["portrait", "landscape"][..], true)
        }
        "prefers-reduced-motion" | "prefers-reduced-transparency" => ("no-preference", &["no-preference", "reduce"][..], false),
        "prefers-contrast" => ("no-preference", &["no-preference", "more", "less", "custom"][..], false),
        "forced-colors" => ("none", &["none", "active"][..], false),
        "scripting" => ("none", &["none", "initial-only", "enabled"][..], false),
        // an image has no input device, and no screen to say more of itself:
        // `(hover)` is hover: anything but none, so false; the features that
        // always have a value are true alone
        "hover" | "any-hover" => ("none", &["none", "hover"][..], false),
        "pointer" | "any-pointer" => ("none", &["none", "coarse", "fine"][..], false),
        "color-gamut" => ("srgb", &["srgb", "p3", "rec2020"][..], true),
        "dynamic-range" => ("standard", &["standard", "high"][..], true),
        "update" => ("fast", &["none", "slow", "fast"][..], true),
        "display-mode" => ("browser", &["fullscreen", "standalone", "minimal-ui", "browser", "picture-in-picture", "window-controls-overlay", "tabbed"][..], true),
        "overflow-block" => ("scroll", &["none", "scroll", "paged"][..], true),
        "overflow-inline" => ("scroll", &["none", "scroll"][..], true),
        "device-posture" => ("continuous", &["continuous", "folded"][..], true),
        _ => return None,
    })
}

/// The value of a feature of a range, `None`: no such feature, or one that
/// asks a size nobody gave. One CSS pixel is one pixel of the drawing.
fn range_feature(name: &str, media: &Media) -> Option<Quantity> {
    let (w, h) = match name {
        "width" | "height" | "aspect-ratio" => media.viewport.map(|(w, h)| (w as f64, h as f64))?,
        _ => (0.0, 0.0),
    };
    Some(match name {
        "width" => Quantity::Length(w),
        "height" => Quantity::Length(h),
        "aspect-ratio" => Quantity::Ratio(w, h),
        "resolution" => Quantity::Resolution(1.0),
        "-webkit-device-pixel-ratio" => Quantity::Number(1.0),
        // an image is its own document: Chrome gives it a screen of 0 x 0 px
        // (so `device-aspect-ratio` is any ratio), no colour and no colour
        // index or monochrome bits, and one viewport segment in each direction
        "device-width" | "device-height" => Quantity::Length(0.0),
        "device-aspect-ratio" => Quantity::Ratio(0.0, 0.0),
        "color" | "color-index" | "monochrome" => Quantity::Count(0.0),
        "horizontal-viewport-segments" | "vertical-viewport-segments" => Quantity::Count(1.0),
        _ => return None,
    })
}

/// A feature between its parentheses: `true` or `false`, `None`: it cannot
/// be read, which makes it unknown.
fn feature(t: &[Tok<'_>], media: &Media) -> Option<bool> {
    match t {
        [Tok::Ident(name), Tok::Delim(":"), value @ ..] => {
            let name = name.to_ascii_lowercase();
            if let Some((now, words, _)) = word_feature(&name, media) {
                return match value {
                    [Tok::Ident(v)] if words.iter().any(|w| v.eq_ignore_ascii_case(w)) => Some(v.eq_ignore_ascii_case(now)),
                    _ => None,
                };
            }
            if name == "grid" {
                // 0 or 1 and no range: a picture is on no grid
                return match value {
                    [Tok::Number(n, "", _)] if *n == 0.0 || *n == 1.0 => Some(*n == 0.0),
                    _ => None,
                };
            }
            let (op, name) = match name.strip_prefix("-webkit-").unwrap_or(&name) {
                n if n.starts_with("min-") => (">=", name.replacen("min-", "", 1)),
                n if n.starts_with("max-") => ("<=", name.replacen("max-", "", 1)),
                _ => ("=", name.clone()),
            };
            // the viewport segments have a value, and no `min-` or `max-`
            if op != "=" && name.ends_with("-viewport-segments") {
                return None;
            }
            compare(range_feature(&name, media)?, op, value, media)
        }
        [Tok::Ident(name)] => {
            let name = name.to_ascii_lowercase();
            if let Some((_, _, alone)) = word_feature(&name, media) {
                return Some(alone);
            }
            if name == "grid" {
                return Some(false);
            }
            let q = range_feature(&name, media)?;
            // the device is 0 x 0 and still is a device: its features are true alone
            if name.starts_with("device-") {
                return Some(true);
            }
            Some(match q {
                Quantity::Length(v) | Quantity::Resolution(v) | Quantity::Number(v) | Quantity::Count(v) => v != 0.0,
                Quantity::Ratio(w, h) => w != 0.0 && h != 0.0,
            })
        }
        _ => range(t, media),
    }
}

/// The range form: `width >= 600px`, `400px < width <= 700px`, `aspect-ratio > 16/9`.
fn range(t: &[Tok<'_>], media: &Media) -> Option<bool> {
    let mut parts: Vec<&[Tok<'_>]> = Vec::new();
    let mut ops = Vec::new();
    let mut from = 0;
    for (i, tok) in t.iter().enumerate() {
        if let Tok::Delim(op @ ("<" | "<=" | ">" | ">=" | "=")) = tok {
            parts.push(&t[from..i]);
            ops.push(*op);
            from = i + 1;
        }
    }
    parts.push(&t[from..]);
    let name_of = |part: &[Tok<'_>]| match part {
        [Tok::Ident(name)] => range_feature(&name.to_ascii_lowercase(), media),
        _ => None,
    };
    let flip = |op: &str| match op {
        "<" => ">",
        "<=" => ">=",
        ">" => "<",
        ">=" => "<=",
        _ => "=",
    };
    match (parts.as_slice(), ops.as_slice()) {
        ([a, b], [op]) => match (name_of(a), name_of(b)) {
            (Some(q), None) => compare(q, op, b, media),
            (None, Some(q)) => compare(q, flip(op), a, media),
            _ => None,
        },
        ([a, name, c], [op1, op2]) if op1.starts_with('<') == op2.starts_with('<') && *op1 != "=" && *op2 != "=" => {
            let q = name_of(name)?;
            Some(compare(q, flip(op1), a, media)? && compare(q, op2, c, media)?)
        }
        _ => None,
    }
}

/// Whether the feature's value `q` is `op` the value the tokens `value` name.
fn compare(q: Quantity, op: &str, value: &[Tok<'_>], media: &Media) -> Option<bool> {
    let (a, b) = match (q, value) {
        (Quantity::Length(v), [Tok::Number(n, unit, _)]) => (v, length(*n, unit, media)?),
        (Quantity::Ratio(w, h), _) => {
            // Chrome also takes the first number of a ratio in pixels
            let first = |unit: &str| unit.is_empty() || unit.eq_ignore_ascii_case("px");
            let (n, m) = match value {
                [Tok::Number(n, u, _)] if first(u) => (*n, 1.0),
                [Tok::Number(n, u, _), Tok::Delim("/"), Tok::Number(m, "", _)] if first(u) => (*n, *m),
                _ => return None,
            };
            if !(n >= 0.0 && m >= 0.0 && n.is_finite() && m.is_finite()) {
                return None;
            }
            if n == 0.0 && m == 0.0 && (w, h) != (0.0, 0.0) {
                // a ratio of nothing to nothing compares with no ratio; the
                // ratio of a device of 0 x 0 px is every ratio, that one too
                return Some(false);
            }
            // w / h against n / m, multiplied out: a ratio may be 1 / 0
            (w * m, n * h)
        }
        (Quantity::Resolution(v), [Tok::Number(n, unit, _)]) => {
            let per_px = match unit.to_ascii_lowercase().as_str() {
                "dppx" | "x" => 1.0,
                "dpi" => 1.0 / 96.0,
                "dpcm" => 2.54 / 96.0,
                _ => return None,
            };
            (v, n * per_px)
        }
        (Quantity::Number(v), [Tok::Number(n, "", _)]) => (v, *n),
        (Quantity::Count(v), [Tok::Number(n, "", true)]) => (v, *n),
        _ => return None,
    };
    if !b.is_finite() {
        return None;
    }
    // a browser compares in CSS pixels, which a size of a picture can split
    const EPSILON: f64 = 1e-3;
    Some(match op {
        "<" => a < b - EPSILON,
        "<=" => a <= b + EPSILON,
        ">" => a > b + EPSILON,
        ">=" => a >= b - EPSILON,
        "=" => (a - b).abs() <= EPSILON,
        _ => return None,
    })
}

/// A length of a media query in CSS pixels: `em` and `rem` are the initial
/// font size, 16 px, and the viewport units go by the viewport.
fn length(number: f64, unit: &str, media: &Media) -> Option<f64> {
    let px = match unit.to_ascii_lowercase().as_str() {
        "" if number == 0.0 => 1.0,
        "px" => 1.0,
        "em" | "rem" => 16.0,
        "in" => 96.0,
        "cm" => 96.0 / 2.54,
        "mm" => 96.0 / 25.4,
        "q" => 96.0 / 101.6,
        "pt" => 96.0 / 72.0,
        "pc" => 16.0,
        unit @ ("vw" | "vh" | "vmin" | "vmax") => {
            let (w, h) = media.viewport.map(|(w, h)| (w as f64, h as f64))?;
            match unit {
                "vw" => w / 100.0,
                "vh" => h / 100.0,
                "vmin" => w.min(h) / 100.0,
                _ => w.max(h) / 100.0,
            }
        }
        _ => return None,
    };
    Some(number * px).filter(|v| v.is_finite())
}

/// The length of the prelude of an at-rule: up to the `;` or `{` that ends
/// it, past comments, strings and what is in brackets, as CSS Syntax 3 reads it.
fn prelude_len(text: &str) -> usize {
    let b = text.as_bytes();
    // the simple blocks that are open, each as the byte that closes it: only
    // that one closes it, so a `)` inside `[ ]` is a token like any other,
    // and a `{` inside a block opens one that swallows what follows
    let mut open: Vec<u8> = Vec::new();
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'/' if b.get(i + 1) == Some(&b'*') => {
                i = text[i + 2..].find("*/").map_or(b.len(), |end| i + 2 + end + 2);
                continue;
            }
            quote @ (b'"' | b'\'') => {
                i += 1;
                while i < b.len() && b[i] != quote {
                    i += if b[i] == b'\\' { 2 } else { 1 };
                }
            }
            b'(' => open.push(b')'),
            b'[' => open.push(b']'),
            b'{' if !open.is_empty() => open.push(b'}'),
            c @ (b')' | b']' | b'}') if open.last() == Some(&c) => {
                open.pop();
            }
            b';' | b'{' if open.is_empty() => return i,
            _ => {}
        }
        i += 1;
    }
    b.len()
}

fn consume_rule_set<'a>(s: &mut Stream<'a>, rules: &mut Vec<Rule<'a>>, nested: bool) -> Result<(), Error> {
    let start_rule_idx = rules.len();

    while s.curr_byte()? == b',' || start_rule_idx == rules.len() {
        if s.curr_byte()? == b',' {
            s.advance(1);
        }

        let (selector, offset) = parse(s.slice_tail());
        s.advance(offset);
        s.skip_spaces();

        if let Some(selector) = selector {
            rules.push(Rule {
                selector,
                declarations: Vec::new(),
            });
        }

        match s.curr_byte()? {
            b'{' => break,
            b',' => {}
            _ if nested => {
                // in a block a `}` ends it, and a rule with no `{` before
                // it is dropped (CSS Syntax 3, consume a qualified rule):
                // it has no declarations, so the sheet leaves it out
                s.skip_bytes(|c| c != b'{' && c != b'}');
                if s.curr_byte() == Ok(b'}') {
                    return Ok(());
                }
                break;
            }
            _ => {
                s.skip_bytes(|c| c != b'{');
                break;
            }
        }
    }

    s.try_consume_byte(b'{');

    let declarations = consume_declarations(s)?;
    for rule in rules.iter_mut().skip(start_rule_idx) {
        rule.declarations = declarations.clone();
    }

    s.try_consume_byte(b'}');

    Ok(())
}

fn consume_block(s: &mut Stream<'_>) {
    s.try_consume_byte(b'{');
    consume_until_block_end(s);
}

fn consume_until_block_end(s: &mut Stream<'_>) {
    // Block can have nested blocks, so we have to check for matching braces.
    // We simply counting the number of opening braces, which is incorrect,
    // since `{` can be inside a string, but it's fine for majority of the cases.

    let mut braces = 0;
    while !s.at_end() {
        match s.curr_byte_unchecked() {
            b'{' => {
                braces += 1;
            }
            b'}' => {
                if braces == 0 {
                    break;
                } else {
                    braces -= 1;
                }
            }
            _ => {}
        }

        s.advance(1);
    }

    s.try_consume_byte(b'}');
}

fn consume_declarations<'a>(s: &mut Stream<'a>) -> Result<Vec<Declaration<'a>>, Error> {
    let mut declarations = Vec::new();

    while !s.at_end() && s.curr_byte() != Ok(b'}') {
        match consume_declaration(s) {
            Ok(declaration) => declarations.push(declaration),
            Err(_) => skip_bad_declaration(s),
        }
    }

    Ok(declarations)
}

/// One declaration could not be read: CSS drops that one and goes on with the
/// next, so the rest of the block is not lost. Always moves on, or ends at
/// the end of the block or the text.
fn skip_bad_declaration(s: &mut Stream<'_>) {
    let before = s.pos();
    let _ = consume_value(s);
    match s.curr_byte() {
        Ok(b';') | Ok(b'!') => s.advance(1),
        Ok(b'}') | Err(_) => {}
        Ok(_) => {
            if s.pos() == before {
                s.advance(1);
            }
        }
    }
}

/// A declaration tokenizer.
///
/// Tokenizer will stop at the first invalid token.
///
/// # Example
///
/// ```
/// use simplecss::{DeclarationTokenizer, Declaration};
///
/// let mut t = DeclarationTokenizer::from("background: url(\"img.png\"); color:red !important");
/// assert_eq!(t.next().unwrap(), Declaration { name: "background", value: "url(\"img.png\")", important: false });
/// assert_eq!(t.next().unwrap(), Declaration { name: "color", value: "red", important: true });
/// ```
pub struct DeclarationTokenizer<'a> {
    stream: Stream<'a>,
}

impl<'a> From<&'a str> for DeclarationTokenizer<'a> {
    fn from(text: &'a str) -> Self {
        DeclarationTokenizer {
            stream: Stream::from(text),
        }
    }
}

impl<'a> Iterator for DeclarationTokenizer<'a> {
    type Item = Declaration<'a>;

    fn next(&mut self) -> Option<Self::Item> {
        let _ = self.stream.skip_spaces_and_comments();

        if self.stream.at_end() {
            return None;
        }

        loop {
            match consume_declaration(&mut self.stream) {
                Ok(v) => return Some(v),
                Err(_) => {
                    skip_bad_declaration(&mut self.stream);
                    // there is no block to end in a `style` attribute
                    if self.stream.curr_byte() == Ok(b'}') {
                        self.stream.advance(1);
                    }
                    let _ = self.stream.skip_spaces_and_comments();
                    if self.stream.at_end() {
                        return None;
                    }
                }
            }
        }
    }
}

fn consume_declaration<'a>(s: &mut Stream<'a>) -> Result<Declaration<'a>, Error> {
    s.skip_spaces_and_comments()?;

    // Parse name.

    // https://snook.ca/archives/html_and_css/targetting_ie7
    if s.curr_byte() == Ok(b'*') {
        s.advance(1);
    }

    // A custom property: any name after the two dashes, and its value may be empty.
    let custom = s.slice_tail().starts_with("--");
    let name = if custom {
        s.consume_bytes(|c| {
            !matches!(c, b' ' | b'\t' | b'\n' | b'\r' | 0x0c | b':' | b';' | b'{' | b'}' | b'!' | b'(' | b')' | b'"' | b'\'')
        })
    } else {
        s.consume_ident()?
    };

    s.skip_spaces_and_comments()?;
    s.consume_byte(b':')?;
    s.skip_spaces_and_comments()?;

    // Parse value.
    let start = s.pos();
    let end = consume_value(s)?;
    let value = s.slice_range(start, end).trim();

    s.skip_spaces_and_comments()?;

    // Check for `important`.
    let mut important = false;
    if s.curr_byte() == Ok(b'!') {
        s.advance(1);
        s.skip_spaces_and_comments()?;
        if s.slice_tail().starts_with("important") {
            s.advance(9);
            important = true;
        }
    }

    s.skip_spaces_and_comments()?;

    while s.curr_byte() == Ok(b';') {
        s.advance(1);
        s.skip_spaces_and_comments()?;
    }

    s.skip_spaces_and_comments()?;

    if value.is_empty() && !custom {
        return Err(Error::InvalidValue(s.gen_text_pos_from(start)));
    }

    Ok(Declaration {
        name,
        value,
        important,
    })
}

/// Moves to the end of a declaration's value and says where its last byte
/// that is no space or comment ended. A value is whatever comes before a `;`,
/// a `}` or a `!` outside any string, comment or bracket, as CSS reads it, so
/// functions nest (`var(--a, rgb(0, 0, 0))`) and any sign may be in it
/// (`20px/1.2 serif`).
fn consume_value(s: &mut Stream<'_>) -> Result<usize, Error> {
    let mut end = s.pos();
    let mut depth = 0usize;

    while !s.at_end() {
        let c = s.curr_byte_unchecked();
        match c {
            b' ' | b'\t' | b'\n' | b'\r' | 0x0c => {
                s.advance(1);
                continue;
            }
            b'/' if s.next_byte() == Ok(b'*') => {
                s.skip_spaces_and_comments()?;
                continue;
            }
            b';' | b'!' | b'}' if depth == 0 => break,
            b'"' | b'\'' => {
                skip_string(s, c);
                end = s.pos();
                continue;
            }
            b'\\' => {
                s.advance(1);
                if s.at_end() {
                    return Ok(s.pos());
                }
                // an escape holds a whole character, which may be more than a byte
                let len = s.slice_tail().chars().next().map_or(1, char::len_utf8);
                s.advance(len);
                end = s.pos();
                continue;
            }
            b'(' => {
                let is_url = s.follows_ignore_case(b"url");
                s.advance(1);
                if is_url && !next_is_a_quote(s) {
                    // a bare URL holds any sign, quotes and semicolons too
                    s.skip_bytes(|c| c != b')');
                    if !s.at_end() {
                        s.advance(1);
                    }
                } else {
                    depth += 1;
                }
                end = s.pos();
                continue;
            }
            b'[' | b'{' => depth += 1,
            b')' | b']' | b'}' => depth = depth.saturating_sub(1),
            _ => {}
        }

        s.advance(1);
        end = s.pos();
    }

    Ok(end)
}

fn next_is_a_quote(s: &Stream<'_>) -> bool {
    let tail = s.slice_tail().trim_start();
    tail.starts_with('"') || tail.starts_with('\'')
}

/// Past the string that begins here (a string left open ends with the text).
fn skip_string(s: &mut Stream<'_>, quote: u8) {
    s.advance(1);
    while !s.at_end() {
        let c = s.curr_byte_unchecked();
        if c == b'\\' {
            s.advance(1);
            if !s.at_end() {
                let len = s.slice_tail().chars().next().map_or(1, char::len_utf8);
                s.advance(len);
            }
            continue;
        }
        s.advance(1);
        if c == quote {
            return;
        }
    }
}
