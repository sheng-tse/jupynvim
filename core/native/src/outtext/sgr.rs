//! SGR (select graphic rendition): the parameters of `CSI ... m` applied to
//! a [`Style`].
//!
//! The parameter string is split at `;` into groups and each group at `:`
//! into subparameters. An empty number is 0 and a number past 65,535 makes
//! its group invalid (the group is skipped; a group a color takes counts as
//! taken). Meaning:
//!
//! - 38, 48 and 58 (foreground, background, underline color) take a color
//!   either in the colon form (`38:5:n`, `38:2:r:g:b`, `38:2:cs:r:g:b`) or
//!   in the semicolon form (`38;5;n`, `38;2;r;g;b`, the groups that follow).
//!   A value out of range leaves the style alone and the groups it would
//!   have taken are used up; missing groups end the sequence.
//! - `4:s` picks the underline style (0 none, 1 single, 2 double, 3 curly,
//!   4 dotted, 5 dashed, any other single); `4` and `21` are single and
//!   double.
//! - 0 resets all; 1 bold; 2 dim; 3 italic; 7 reverse; 9 strikethrough; 22
//!   bold and dim off; 23 italic off; 24 underline off; 27 reverse off; 29
//!   strikethrough off; 30 to 37 and 90 to 97 foreground colors 0 to 15; 39
//!   default foreground; 40 to 47 and 100 to 107 background colors 0 to 15;
//!   49 default background; 59 default underline color.
//! - Every other value (blink, hidden, fonts, overline, super and subscript,
//!   ...) changes nothing, and subparameters of those codes are ignored.
//!
//! Bold does not brighten a color: `1;32` is color 2 with the bold
//! attribute.

/// A color: 0 default; `COLOR_INDEX | n` palette index n (0 to 255);
/// `COLOR_RGB | 0xRRGGBB`.
pub const COLOR_INDEX: u32 = 0x0100_0000;
/// See [`COLOR_INDEX`].
pub const COLOR_RGB: u32 = 0x0200_0000;

/// Attribute bits of [`Style::attrs`].
pub const A_BOLD: u32 = 1;
/// See [`A_BOLD`].
pub const A_DIM: u32 = 2;
/// See [`A_BOLD`].
pub const A_ITALIC: u32 = 4;
/// See [`A_BOLD`].
pub const A_STRIKE: u32 = 8;
/// See [`A_BOLD`].
pub const A_REVERSE: u32 = 16;
/// Bits 8 to 10 of the attributes hold the underline style (0 none, 1
/// single, 2 double, 3 curly, 4 dotted, 5 dashed).
pub const UL_SHIFT: u32 = 8;
/// The mask of the underline style bits.
pub const UL_MASK: u32 = 7 << UL_SHIFT;

/// What a run of text is drawn with. The default style (all zero) is no
/// style at all.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Default, Debug)]
pub struct Style {
    /// Foreground color.
    pub fg: u32,
    /// Background color.
    pub bg: u32,
    /// Underline color.
    pub ul: u32,
    /// Attribute bits.
    pub attrs: u32,
}

impl Style {
    /// Whether this is the default style.
    pub fn is_default(&self) -> bool {
        self.fg == 0 && self.bg == 0 && self.ul == 0 && self.attrs == 0
    }

    fn set_underline(&mut self, style: u32) {
        self.attrs = (self.attrs & !UL_MASK) | (style << UL_SHIFT);
    }
}

/// The groups of a parameter string, split at `;`.
#[derive(Clone, Copy)]
struct Groups<'a> {
    rest: Option<&'a [u8]>,
}

impl<'a> Groups<'a> {
    fn peek(&self) -> Option<&'a [u8]> {
        let r = self.rest?;
        Some(match memchr::memchr(b';', r) {
            Some(i) => &r[..i],
            None => r,
        })
    }

    fn next(&mut self) -> Option<&'a [u8]> {
        let r = self.rest?;
        match memchr::memchr(b';', r) {
            Some(i) => {
                self.rest = Some(&r[i + 1..]);
                Some(&r[..i])
            }
            None => {
                self.rest = None;
                Some(r)
            }
        }
    }
}

/// A number: empty is 0; `None` for a number past 65,535 or a byte that is
/// not a digit.
fn num(b: &[u8]) -> Option<u32> {
    let mut v = 0u32;
    for &c in b {
        if !c.is_ascii_digit() {
            return None;
        }
        v = v * 10 + (c - b'0') as u32;
        if v > 65_535 {
            return None;
        }
    }
    Some(v)
}

/// A number of a group that has no subparameters.
fn plain_num(g: &[u8]) -> Option<u32> {
    if memchr::memchr(b':', g).is_some() {
        None
    } else {
        num(g)
    }
}

/// Set the color field 38, 48 or 58 stands for.
fn set_color(s: &mut Style, code: u32, color: u32) {
    match code {
        38 => s.fg = color,
        48 => s.bg = color,
        _ => s.ul = color,
    }
}

/// Apply the parameters of one `CSI ... m` (the bytes between `[` and `m`:
/// digits, `;` and `:`) to `s`. An empty string is a reset.
pub fn apply(s: &mut Style, params: &[u8]) {
    let mut groups = Groups { rest: Some(params) };
    while let Some(g) = groups.next() {
        apply_group(s, g, &mut groups);
    }
}

fn apply_group(s: &mut Style, g: &[u8], rest: &mut Groups) {
    let (first, subs) = match memchr::memchr(b':', g) {
        Some(i) => (&g[..i], Some(&g[i + 1..])),
        None => (g, None),
    };
    let Some(p) = num(first) else { return };
    let Some(subs) = subs else {
        if matches!(p, 38 | 48 | 58) {
            extended(s, p, rest);
        } else {
            simple(s, p);
        }
        return;
    };
    // The subparameters: every one must be valid, the first seven are kept.
    let mut sub = [0u32; 7];
    let mut n = 0usize;
    for part in subs.split(|&b| b == b':') {
        let Some(v) = num(part) else { return };
        if n < sub.len() {
            sub[n] = v;
        }
        n += 1;
    }
    match p {
        38 | 48 | 58 => match (n, sub[0]) {
            (2, 5) if sub[1] <= 255 => set_color(s, p, COLOR_INDEX | sub[1]),
            (4, 2) | (5, 2) => {
                let c = &sub[n - 3..n];
                if c.iter().all(|&v| v <= 255) {
                    set_color(s, p, COLOR_RGB | c[0] << 16 | c[1] << 8 | c[2]);
                }
            }
            _ => {}
        },
        4 => s.set_underline(if sub[0] <= 5 { sub[0] } else { 1 }),
        _ => simple(s, p),
    }
}

/// The semicolon form of 38, 48 and 58: the groups after the code.
fn extended(s: &mut Style, code: u32, rest: &mut Groups) {
    let Some(mode) = rest.peek().and_then(plain_num) else { return };
    if mode != 5 && mode != 2 {
        return;
    }
    rest.next();
    let color = if mode == 5 {
        let Some(v) = rest.next() else { return };
        plain_num(v).filter(|&n| n <= 255).map(|n| COLOR_INDEX | n)
    } else {
        let mut c = [0u32; 3];
        let mut ok = true;
        for slot in &mut c {
            let Some(v) = rest.next() else { return };
            match plain_num(v) {
                Some(n) if n <= 255 => *slot = n,
                _ => ok = false,
            }
        }
        ok.then(|| COLOR_RGB | c[0] << 16 | c[1] << 8 | c[2])
    };
    if let Some(color) = color {
        set_color(s, code, color);
    }
}

fn simple(s: &mut Style, p: u32) {
    match p {
        0 => *s = Style::default(),
        1 => s.attrs |= A_BOLD,
        2 => s.attrs |= A_DIM,
        3 => s.attrs |= A_ITALIC,
        4 => s.set_underline(1),
        7 => s.attrs |= A_REVERSE,
        9 => s.attrs |= A_STRIKE,
        21 => s.set_underline(2),
        22 => s.attrs &= !(A_BOLD | A_DIM),
        23 => s.attrs &= !A_ITALIC,
        24 => s.set_underline(0),
        27 => s.attrs &= !A_REVERSE,
        29 => s.attrs &= !A_STRIKE,
        30..=37 => s.fg = COLOR_INDEX | (p - 30),
        39 => s.fg = 0,
        40..=47 => s.bg = COLOR_INDEX | (p - 40),
        49 => s.bg = 0,
        59 => s.ul = 0,
        90..=97 => s.fg = COLOR_INDEX | (p - 90 + 8),
        100..=107 => s.bg = COLOR_INDEX | (p - 100 + 8),
        _ => {}
    }
}

/// Every attribute bit of [`Style::attrs`]: bold, dim, italic, strikethrough,
/// reverse and the three bits of the underline style.
pub const ATTR_BITS: u32 = A_BOLD | A_DIM | A_ITALIC | A_STRIKE | A_REVERSE | UL_MASK;

/// What a run of SGR sequences does to a style, without the style it starts
/// from: for each field (foreground, background, underline color, and each
/// attribute bit) either "set to this value" or "kept".
///
/// Every SGR parameter sets each field of a [`Style`] to a constant or
/// leaves it alone (nothing reads the style it changes), so a run of
/// parameters is such a table, and two runs compose: the later one wins per
/// field. That lets a caller skip the text between two points and still
/// know, exactly, the style in force at the second one: see
/// [`Effect::then`] and `window::carry`.
///
/// The fields a sequence does not set hold 0 in `val` (so equal effects
/// compare equal).
#[derive(Clone, Copy, PartialEq, Eq, Default, Debug)]
pub struct Effect {
    /// The values of the fields that are set.
    pub val: Style,
    /// The foreground color is set.
    pub fg: bool,
    /// The background color is set.
    pub bg: bool,
    /// The underline color is set.
    pub ul: bool,
    /// The attribute bits that are set (a subset of [`ATTR_BITS`]).
    pub attrs: u32,
}

impl Effect {
    /// The effect of the parameters of one `CSI ... m` (as for [`apply`]).
    /// It is derived from `apply` itself, on two styles that differ in every
    /// field: a field the parameters set ends up equal in both, a field they
    /// leave alone ends up different.
    pub fn of(params: &[u8]) -> Effect {
        let mut a = Style::default();
        apply(&mut a, params);
        let mut b = Style { fg: u32::MAX, bg: u32::MAX, ul: u32::MAX, attrs: ATTR_BITS };
        apply(&mut b, params);
        let attrs = !(a.attrs ^ b.attrs) & ATTR_BITS;
        Effect {
            val: Style { fg: a.fg, bg: a.bg, ul: a.ul, attrs: a.attrs & attrs },
            fg: a.fg == b.fg,
            bg: a.bg == b.bg,
            ul: a.ul == b.ul,
            attrs,
        }
        .normalized()
    }

    /// Zero the value of every field that is not set.
    fn normalized(mut self) -> Effect {
        if !self.fg {
            self.val.fg = 0;
        }
        if !self.bg {
            self.val.bg = 0;
        }
        if !self.ul {
            self.val.ul = 0;
        }
        self
    }

    /// This effect, then `later`: the later one wins per field.
    pub fn then(self, later: Effect) -> Effect {
        let pick = |l: bool, lv: u32, sv: u32| if l { lv } else { sv };
        Effect {
            val: Style {
                fg: pick(later.fg, later.val.fg, self.val.fg),
                bg: pick(later.bg, later.val.bg, self.val.bg),
                ul: pick(later.ul, later.val.ul, self.val.ul),
                attrs: (later.val.attrs & later.attrs) | (self.val.attrs & self.attrs & !later.attrs),
            },
            fg: self.fg || later.fg,
            bg: self.bg || later.bg,
            ul: self.ul || later.ul,
            attrs: self.attrs | later.attrs,
        }
    }

    /// Whether every field is set: whatever style this starts from, the one
    /// it leaves is the same, so nothing before it matters.
    pub fn full(&self) -> bool {
        self.fg && self.bg && self.ul && self.attrs == ATTR_BITS
    }

    /// The style `s` becomes: each field that is set from this effect, the
    /// rest from `s`.
    pub fn apply_to(&self, s: Style) -> Style {
        Style {
            fg: if self.fg { self.val.fg } else { s.fg },
            bg: if self.bg { self.val.bg } else { s.bg },
            ul: if self.ul { self.val.ul } else { s.ul },
            attrs: (s.attrs & !self.attrs) | (self.val.attrs & self.attrs),
        }
    }
}

/// The table behind [`simple_effect`], made on first use.
pub(crate) fn simple_table() -> &'static [Effect; 1000] {
    static TABLE: std::sync::OnceLock<[Effect; 1000]> = std::sync::OnceLock::new();
    TABLE.get_or_init(|| std::array::from_fn(|n| Effect::of(n.to_string().as_bytes())))
}

/// The effect of `ESC [ p m` for a code of at most three digits, from a
/// table made on first use (what a log's `ESC[0m`, `ESC[31m` and `ESC[1m`
/// are). A code past 999 is worked out the long way.
pub fn simple_effect(p: u32) -> Effect {
    if p >= 1000 {
        return Effect::of(p.to_string().as_bytes());
    }
    simple_table()[p as usize]
}

/// Up to three digits at `hay[i..]`: the number and the index after them;
/// `None` for no digit. A fourth digit is not read: it stays where the
/// caller looks for a `;` or an `m` and finds neither, so a long group (which
/// the general reading treats by its own rules, up to 65,535) is never
/// answered here.
#[inline(always)]
fn short_number(hay: &[u8], i: usize) -> Option<(u32, usize)> {
    let mut v = match hay.get(i) {
        Some(&c) if c.is_ascii_digit() => (c - b'0') as u32,
        _ => return None,
    };
    let mut j = i + 1;
    while j < i + 3 {
        match hay.get(j) {
            Some(&c) if c.is_ascii_digit() => v = v * 10 + (c - b'0') as u32,
            _ => break,
        }
        j += 1;
    }
    Some((v, j))
}

/// The effect of setting the color field 38, 48 or 58 stands for.
fn color_effect(code: u32, color: u32) -> Effect {
    let mut e = Effect::default();
    match code {
        38 => (e.fg, e.val.fg) = (true, color),
        48 => (e.bg, e.val.bg) = (true, color),
        _ => (e.ul, e.val.ul) = (true, color),
    }
    e
}

/// The effect of the parameters of a `CSI ... m` that starts at `hay[from]`
/// (just after `ESC [`), and the index just after its `m`, when they are
/// written the way logs write them; `None` for anything else (then the
/// caller reads the sequence the general way, with [`Effect::of`]).
///
/// The readable form is groups of one to three digits joined by `;`, ended
/// by `m` (`m` alone is a reset), where a 38, 48 or 58 followed by `;` is the
/// whole of `5;n` or `2;r;g;b` with every number at most 255. That covers
/// the sequences of colored logs: `0`, `1;31`, `38;5;208`, `38;2;255;128;0`
/// and the like. For these the answer equals `Effect::of(params)` (the tests
/// check every extended color and 400,000 random strings) without running
/// `apply` twice, which is the cost the table of [`simple_effect`] avoids
/// for single codes. Colon forms, long numbers, out of range colors, empty
/// groups, a 38 followed by another mode, and a cut sequence are `None`.
///
/// `table` is [`simple_table`], passed so a loop fetches it once.
#[inline(always)]
pub(crate) fn run_effect(hay: &[u8], from: usize, table: &[Effect; 1000]) -> Option<(Effect, usize)> {
    if hay.get(from) == Some(&b'm') {
        return Some((table[0], from + 1));
    }
    let (mut eff, mut i) = group_effect(hay, from, table)?;
    loop {
        match hay.get(i) {
            Some(b'm') => return Some((eff, i + 1)),
            Some(b';') => {
                let (one, j) = group_effect(hay, i + 1, table)?;
                eff = eff.then(one);
                i = j;
            }
            _ => return None,
        }
    }
}

/// The effect of the one SGR code at `hay[i..]` (a short number, or a
/// 38, 48 or 58 with its `;5;n` or `;2;r;g;b`) and the index after it.
#[inline(always)]
fn group_effect(hay: &[u8], i: usize, table: &[Effect; 1000]) -> Option<(Effect, usize)> {
    let (p, mut i) = short_number(hay, i)?;
    if !(matches!(p, 38 | 48 | 58) && hay.get(i) == Some(&b';')) {
        return Some((table[p as usize], i));
    }
    let (mode, j) = short_number(hay, i + 1)?;
    i = j;
    let color = match mode {
        5 => {
            if hay.get(i) != Some(&b';') {
                return None;
            }
            let (n, j) = short_number(hay, i + 1)?;
            if n > 255 {
                return None;
            }
            i = j;
            COLOR_INDEX | n
        }
        2 => {
            let mut c = 0u32;
            for _ in 0..3 {
                if hay.get(i) != Some(&b';') {
                    return None;
                }
                let (n, j) = short_number(hay, i + 1)?;
                if n > 255 {
                    return None;
                }
                i = j;
                c = c << 8 | n;
            }
            COLOR_RGB | c
        }
        _ => return None,
    };
    Some((color_effect(p, color), i))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::outtext::scan::testgen::Rng;

    fn sgr(params: &str) -> Style {
        sgr_from(Style::default(), params)
    }

    fn sgr_from(mut s: Style, params: &str) -> Style {
        apply(&mut s, params.as_bytes());
        s
    }

    fn idx(n: u32) -> u32 {
        COLOR_INDEX | n
    }

    fn rgb(r: u32, g: u32, b: u32) -> u32 {
        COLOR_RGB | r << 16 | g << 8 | b
    }

    /// A style with something set in every field.
    fn loaded() -> Style {
        Style { fg: idx(1), bg: idx(2), ul: idx(3), attrs: A_BOLD | A_DIM | A_ITALIC | A_STRIKE | A_REVERSE | (3 << UL_SHIFT) }
    }

    fn ul(s: &Style) -> u32 {
        (s.attrs & UL_MASK) >> UL_SHIFT
    }

    #[test]
    fn default_style_is_all_zero() {
        assert!(Style::default().is_default());
        for s in [
            Style { fg: 1, ..Style::default() },
            Style { bg: 1, ..Style::default() },
            Style { ul: 1, ..Style::default() },
            Style { attrs: 1, ..Style::default() },
        ] {
            assert!(!s.is_default());
        }
        assert_eq!((COLOR_INDEX, COLOR_RGB, UL_SHIFT, UL_MASK), (0x0100_0000, 0x0200_0000, 8, 0x700));
        assert_eq!((A_BOLD, A_DIM, A_ITALIC, A_STRIKE, A_REVERSE), (1, 2, 4, 8, 16));
    }

    #[test]
    fn reset_and_the_empty_string() {
        assert_eq!(sgr_from(loaded(), "0"), Style::default());
        assert_eq!(sgr_from(loaded(), ""), Style::default(), "ESC[m resets");
        assert_eq!(sgr_from(loaded(), "00"), Style::default());
        assert_eq!(sgr_from(loaded(), ";"), Style::default(), "two empty numbers, two resets");
        assert_eq!(sgr("1;0;3").attrs, A_ITALIC, "order matters");
        assert_eq!(sgr_from(loaded(), "0;1;31"), Style { fg: idx(1), attrs: A_BOLD, ..Style::default() });
    }

    #[test]
    fn attributes_on() {
        assert_eq!(sgr("1").attrs, A_BOLD);
        assert_eq!(sgr("2").attrs, A_DIM);
        assert_eq!(sgr("3").attrs, A_ITALIC);
        assert_eq!(sgr("4"), Style { attrs: 1 << UL_SHIFT, ..Style::default() });
        assert_eq!(sgr("7").attrs, A_REVERSE);
        assert_eq!(sgr("9").attrs, A_STRIKE);
        assert_eq!(sgr("21").attrs, 2 << UL_SHIFT, "21 is a double underline");
        assert_eq!(sgr("1;3;4;9").attrs, A_BOLD | A_ITALIC | A_STRIKE | (1 << UL_SHIFT));
        assert_eq!(sgr("4;21").attrs, 2 << UL_SHIFT, "the later underline wins");
        assert_eq!(sgr("21;4").attrs, 1 << UL_SHIFT);
    }

    #[test]
    fn attributes_off() {
        let all = loaded();
        let off = |code: &str| sgr_from(all, code);
        assert_eq!(off("22").attrs & (A_BOLD | A_DIM), 0, "22 clears bold and dim both");
        assert_eq!(off("22").attrs & A_ITALIC, A_ITALIC);
        assert_eq!(off("23").attrs & A_ITALIC, 0);
        assert_eq!(off("23").attrs & A_BOLD, A_BOLD);
        assert_eq!(ul(&off("24")), 0);
        assert_eq!(off("24").ul, idx(3), "24 keeps the underline color");
        assert_eq!(off("27").attrs & A_REVERSE, 0);
        assert_eq!(off("29").attrs & A_STRIKE, 0);
        assert_eq!(off("29").attrs & A_REVERSE, A_REVERSE);
        // Reverse on and off.
        assert_eq!(sgr("7;27"), Style::default());
        assert_eq!(sgr("7;27;7").attrs, A_REVERSE);
        // 22 alone clears dim set without bold.
        assert_eq!(sgr("2;22"), Style::default());
    }

    #[test]
    fn colors_of_the_sixteen() {
        for n in 0..8 {
            assert_eq!(sgr(&format!("{}", 30 + n)).fg, idx(n), "{}", 30 + n);
            assert_eq!(sgr(&format!("{}", 40 + n)).bg, idx(n), "{}", 40 + n);
            assert_eq!(sgr(&format!("{}", 90 + n)).fg, idx(8 + n), "{}", 90 + n);
            assert_eq!(sgr(&format!("{}", 100 + n)).bg, idx(8 + n), "{}", 100 + n);
        }
        assert_eq!(sgr_from(loaded(), "39").fg, 0);
        assert_eq!(sgr_from(loaded(), "49").bg, 0);
        assert_eq!(sgr_from(loaded(), "59").ul, 0);
        assert_eq!(sgr_from(loaded(), "39").bg, idx(2), "39 keeps the background");
    }

    #[test]
    fn bold_does_not_brighten() {
        let s = sgr("1;32");
        assert_eq!(s.fg, idx(2), "index 2, not 10");
        assert_eq!(s.attrs, A_BOLD);
        assert_eq!(sgr("32;1"), s);
    }

    #[test]
    fn extended_colors_in_the_colon_form() {
        assert_eq!(sgr("38:5:196").fg, idx(196));
        assert_eq!(sgr("48:5:0").bg, idx(0));
        assert_eq!(sgr("58:5:255").ul, idx(255));
        assert_eq!(sgr("38:2:1:2:3").fg, rgb(1, 2, 3));
        assert_eq!(sgr("38:2:0:1:2:3").fg, rgb(1, 2, 3), "with a colorspace id");
        assert_eq!(sgr("38:2::1:2:3").fg, rgb(1, 2, 3), "with an empty colorspace id");
        assert_eq!(sgr("48:2:255:254:253").bg, rgb(255, 254, 253));
        assert_eq!(sgr("58:2:9:8:7").ul, rgb(9, 8, 7));
        assert_eq!(sgr("38:5:256"), Style::default(), "index out of range");
        assert_eq!(sgr("38:2:256:0:0"), Style::default(), "channel out of range");
        assert_eq!(sgr("38:2:1:2"), Style::default(), "missing channel");
        assert_eq!(sgr("38:2:1:2:3:4:5"), Style::default(), "too many subparameters");
        assert_eq!(sgr("38:5"), Style::default());
        assert_eq!(sgr("38:7:1"), Style::default(), "unknown mode");
        assert_eq!(sgr("38:5:1:2"), Style::default(), "5 takes exactly one");
        assert_eq!(sgr("38:"), Style::default());
        // The colon form does not take the groups after it.
        assert_eq!(sgr("38:5:1;1"), Style { fg: idx(1), attrs: A_BOLD, ..Style::default() });
        assert_eq!(sgr("38:5:300;1"), Style { attrs: A_BOLD, ..Style::default() });
    }

    #[test]
    fn extended_colors_in_the_semicolon_form() {
        assert_eq!(sgr("38;5;196").fg, idx(196));
        assert_eq!(sgr("48;5;17").bg, idx(17));
        assert_eq!(sgr("58;5;1").ul, idx(1));
        assert_eq!(sgr("38;2;1;2;3").fg, rgb(1, 2, 3));
        assert_eq!(sgr("48;2;255;0;128").bg, rgb(255, 0, 128));
        assert_eq!(sgr("58;2;1;2;3").ul, rgb(1, 2, 3));
        assert_eq!(sgr("38;5;1;1").attrs, A_BOLD, "what follows is read as usual");
        assert_eq!(sgr("1;38;5;7;4").fg, idx(7));
        assert_eq!(sgr("1;38;5;7;4").attrs, A_BOLD | (1 << UL_SHIFT));
        // An empty number is 0.
        assert_eq!(sgr("38;5;").fg, idx(0));
        assert_eq!(sgr("38;2;;;").fg, rgb(0, 0, 0));
    }

    #[test]
    fn a_bad_extended_color_changes_nothing_and_uses_up_its_groups() {
        // 256 is out of range: no color, and the 256 is not read as a code.
        assert_eq!(sgr("38;5;256"), Style::default());
        assert_eq!(sgr("38;5;256;1"), Style { attrs: A_BOLD, ..Style::default() });
        // The three channels of 38;2 are taken even when one is bad, so the
        // 4, 5 and 3 below are not read as underline, nothing and italic.
        assert_eq!(sgr("38;2;300;4;5;1"), Style { attrs: A_BOLD, ..Style::default() });
        assert_eq!(sgr("38;2;1;300;4;3"), Style { attrs: A_ITALIC, ..Style::default() });
        // Missing groups end the sequence: nothing changes.
        assert_eq!(sgr("38;2;1;2"), Style::default());
        assert_eq!(sgr("38;2"), Style::default());
        assert_eq!(sgr("38;5"), Style::default());
        assert_eq!(sgr("38"), Style::default());
        assert_eq!(sgr_from(loaded(), "38;2;1;2"), loaded());
        // A mode that is neither 5 nor 2 (plan 3.1: "the next group 5 takes
        // one more, 2 takes three more"): the 38 takes nothing and sets no
        // color, which is the "no change" of the plan's test list for the
        // colors, and the groups after it are ordinary codes (9 is
        // strikethrough, 1 bold), as a renderer that reads 38 only when 5 or
        // 2 follows would read them.
        let s = sgr("38;9;1");
        assert_eq!((s.fg, s.bg, s.ul), (0, 0, 0), "no color changes");
        assert_eq!(s.attrs, A_STRIKE | A_BOLD);
        // A mode written with a subparameter is not a mode.
        assert_eq!(sgr("38;5:1;1").fg, 0);
        // The groups of the next color are not eaten by an earlier bad one.
        assert_eq!(sgr("38;5;256;48;5;4").bg, idx(4));
        assert_eq!(sgr("48;2;1;2;999;38;5;3").fg, idx(3));
    }

    #[test]
    fn underline_styles() {
        for (s, want) in [("4:0", 0), ("4:1", 1), ("4:2", 2), ("4:3", 3), ("4:4", 4), ("4:5", 5), ("4:9", 1), ("4:65535", 1)] {
            assert_eq!(ul(&sgr(s)), want, "{s}");
        }
        assert_eq!(ul(&sgr("4:")), 0, "an empty subparameter is 0");
        assert_eq!(ul(&sgr_from(sgr("4:3"), "4:0")), 0);
        assert_eq!(ul(&sgr_from(sgr("4:3"), "24")), 0);
        assert_eq!(ul(&sgr("4:3;1")), 3);
        assert_eq!(sgr("4:3;1").attrs & A_BOLD, A_BOLD);
        // Underline color and style are independent.
        let s = sgr("4:3;58:2::255:0:0");
        assert_eq!((ul(&s), s.ul), (3, rgb(255, 0, 0)));
        assert_eq!(ul(&sgr("4:99999")), 0, "an invalid group is skipped");
        // The limit sits exactly at 65,535: that number is valid (and is not
        // a style, so a single underline), the next one invalidates the group.
        assert_eq!(ul(&sgr("4:65535")), 1, "65535 is a valid number");
        assert_eq!(ul(&sgr("4:65536")), 0, "65536 is past the limit: the group is skipped");
        assert_eq!(ul(&sgr_from(sgr("4:3"), "4:65536")), 3, "a skipped group changes nothing");
    }

    #[test]
    fn underline_color() {
        assert_eq!(sgr_from(sgr("58;5;1"), "59"), Style::default());
        assert_eq!(sgr_from(sgr("58:5:1"), "59"), Style::default());
        assert_eq!(sgr_from(sgr("58;5;1;4"), "24").ul, idx(1));
        assert_eq!(sgr_from(loaded(), "0").ul, 0);
    }

    #[test]
    fn subparameters_of_other_codes_are_ignored() {
        assert_eq!(sgr("1:5").attrs, A_BOLD);
        assert_eq!(sgr("31:2").fg, idx(1));
        assert_eq!(sgr_from(loaded(), "0:9"), Style::default());
        assert_eq!(sgr("5:1"), Style::default());
        assert_eq!(sgr("38:5:1;31:2").fg, idx(1));
    }

    #[test]
    fn numbers_past_65535_make_their_group_invalid() {
        assert_eq!(sgr("99999999"), Style::default());
        assert_eq!(sgr("99999999;1"), Style { attrs: A_BOLD, ..Style::default() });
        assert_eq!(sgr("65536;3"), Style { attrs: A_ITALIC, ..Style::default() });
        assert_eq!(sgr("65535;3"), Style { attrs: A_ITALIC, ..Style::default() }, "65535 is valid and does nothing");
        assert_eq!(sgr("1:99999;3"), Style { attrs: A_ITALIC, ..Style::default() }, "a bad subparameter skips the group");
        // The limit exactly: 65535 is a number, 65536 is not (a number is
        // only visible where its value matters, as an underline style).
        assert_eq!(sgr("4:65536;3"), Style { attrs: A_ITALIC, ..Style::default() }, "65536 skips the group");
        assert_eq!(sgr("4:65535;3").attrs, A_ITALIC | (1 << UL_SHIFT), "65535 is valid, a single underline");
        assert_eq!(sgr("38:5:65536"), Style::default());
        assert_eq!(sgr_from(loaded(), "00000000000000000000000000000001").attrs & A_BOLD, A_BOLD, "leading zeros are free");
        assert_eq!(sgr("00000000000000099999;1").attrs, A_BOLD);
        // A bad number where a color wants it is out of range.
        assert_eq!(sgr("38;5;99999999"), Style::default());
        assert_eq!(sgr("38;5;99999999;1").attrs, A_BOLD);
        assert_eq!(sgr("38:5:99999999"), Style::default());
    }

    #[test]
    fn every_other_code_changes_nothing() {
        let handled: Vec<u32> = [0, 1, 2, 3, 4, 7, 9, 21, 22, 23, 24, 27, 29, 38, 39, 48, 49, 58, 59]
            .into_iter()
            .chain(30..=37)
            .chain(40..=47)
            .chain(90..=97)
            .chain(100..=107)
            .collect();
        for p in 0..=400u32 {
            if handled.contains(&p) {
                continue;
            }
            assert_eq!(sgr_from(loaded(), &p.to_string()), loaded(), "code {p}");
            assert_eq!(sgr(&p.to_string()), Style::default(), "code {p}");
        }
        // The ones a reader might expect to do something.
        for p in [5, 6, 8, 10, 11, 20, 25, 26, 28, 50, 51, 52, 53, 54, 55, 56, 57, 60, 61, 62, 63, 64, 65, 73, 74, 75] {
            assert_eq!(sgr_from(loaded(), &p.to_string()), loaded(), "code {p}");
        }
    }

    // ---- Effect: a run of SGR sequences as per-field "set to" / "kept" ----

    /// A random reachable style: each color default, an index or an rgb, the
    /// attribute bits random, the underline style 0 to 5.
    fn random_style(rng: &mut Rng) -> Style {
        fn color(rng: &mut Rng) -> u32 {
            match rng.next() % 3 {
                0 => 0,
                1 => COLOR_INDEX | (rng.next() % 256) as u32,
                _ => COLOR_RGB | (rng.next() % 0x0100_0000) as u32,
            }
        }
        let bits = (rng.next() as u32) & (A_BOLD | A_DIM | A_ITALIC | A_STRIKE | A_REVERSE);
        let ul = (rng.next() % 6) as u32;
        Style { fg: color(rng), bg: color(rng), ul: color(rng), attrs: bits | (ul << UL_SHIFT) }
    }

    /// Random SGR parameters: 0 to 24 bytes of digits (70%), `;` and `:`.
    fn random_params(rng: &mut Rng) -> Vec<u8> {
        let n = (rng.next() % 25) as usize;
        (0..n)
            .map(|_| match rng.next() % 100 {
                0..=69 => b'0' + (rng.next() % 10) as u8,
                70..=89 => b';',
                _ => b':',
            })
            .collect()
    }

    /// Every parameter string the tests of this file use, and every plain code.
    fn literals() -> Vec<Vec<u8>> {
        let mut v: Vec<Vec<u8>> = [
            "", "0", "00", ";", "1;0;3", "0;1;31", "1", "2", "3", "4", "7", "9", "21", "22", "23", "24", "27", "29",
            "1;3;4;9", "4;21", "21;4", "7;27", "7;27;7", "2;22", "39", "49", "59", "1;32", "32;1", "38:5:196",
            "48:5:0", "58:5:255", "38:2:1:2:3", "38:2:0:1:2:3", "38:2::1:2:3", "48:2:255:254:253", "58:2:9:8:7",
            "38:5:256", "38:2:256:0:0", "38:2:1:2", "38:2:1:2:3:4:5", "38:5", "38:7:1", "38:5:1:2", "38:",
            "38:5:1;1", "38:5:300;1", "38;5;196", "48;5;17", "58;5;1", "38;2;1;2;3", "48;2;255;0;128",
            "58;2;1;2;3", "38;5;1;1", "1;38;5;7;4", "38;5;", "38;2;;;", "38;5;256", "38;5;256;1",
            "38;2;300;4;5;1", "38;2;1;300;4;3", "38;2;1;2", "38;2", "38;5", "38", "38;9;1", "38;5:1;1",
            "38;5;256;48;5;4", "48;2;1;2;999;38;5;3", "4:0", "4:1", "4:2", "4:3", "4:4", "4:5", "4:9", "4:65535",
            "4:65536", "4:", "4:3;1", "4:3;58:2::255:0:0", "4:99999", "1:5", "31:2", "0:9", "5:1",
            "38:5:1;31:2", "99999999", "99999999;1", "65536;3", "65535;3", "1:99999;3", "4:65536;3",
            "4:65535;3", "38:5:65536", "38;5;99999999", "38;5;99999999;1", "38:5:99999999",
            "00000000000000000000000000000001", "0;1;2;3;4;7;9;31;42;58;5;9", "1;22", "3;23", "9;29", "58;5;1;4",
        ]
        .iter()
        .map(|s| s.as_bytes().to_vec())
        .collect();
        for p in 0..=400u32 {
            v.push(p.to_string().into_bytes());
        }
        v.push(vec![b'1'; 1].into_iter().chain(b";1".repeat(5000)).collect());
        v.push(format!("1{}", ":1".repeat(5000)).into_bytes());
        v.push(format!("38{}", ":5".repeat(5000)).into_bytes());
        v
    }

    fn applied(s: Style, p: &[u8]) -> Style {
        let mut t = s;
        apply(&mut t, p);
        t
    }

    #[test]
    fn attr_bits_is_every_attribute_bit() {
        assert_eq!(ATTR_BITS, A_BOLD | A_DIM | A_ITALIC | A_STRIKE | A_REVERSE | UL_MASK);
        assert_eq!(ATTR_BITS, 0x71f);
    }

    #[test]
    fn effect_of_equals_apply_on_any_style() {
        let mut rng = Rng(0xeffec7);
        let lits = literals();
        let mut styles = vec![Style::default(), loaded()];
        for _ in 0..40 {
            styles.push(random_style(&mut rng));
        }
        for p in &lits {
            let e = Effect::of(p);
            for s in &styles {
                assert_eq!(e.apply_to(*s), applied(*s, p), "params {:?} style {s:?}", String::from_utf8_lossy(p));
            }
        }
        for n in 0..200_000u32 {
            let s = random_style(&mut rng);
            let p = random_params(&mut rng);
            assert_eq!(Effect::of(&p).apply_to(s), applied(s, &p), "case {n}: params {:?} style {s:?}", String::from_utf8_lossy(&p));
        }
    }

    #[test]
    fn effect_then_composes() {
        let mut rng = Rng(0xc0_5eed);
        let lits = literals();
        for n in 0..200_000u32 {
            let s = random_style(&mut rng);
            let (p, q) = if n % 4 == 0 {
                (lits[(rng.next() % lits.len() as u64) as usize].clone(), lits[(rng.next() % lits.len() as u64) as usize].clone())
            } else {
                (random_params(&mut rng), random_params(&mut rng))
            };
            let both = Effect::of(&p).then(Effect::of(&q));
            assert_eq!(
                both.apply_to(s),
                applied(applied(s, &p), &q),
                "case {n}: {:?} then {:?} on {s:?}",
                String::from_utf8_lossy(&p),
                String::from_utf8_lossy(&q)
            );
            // The composed effect is itself normalized: a field it does not set holds 0.
            assert_eq!(both.val.attrs & !both.attrs, 0);
            if !both.fg {
                assert_eq!(both.val.fg, 0);
            }
            if !both.bg {
                assert_eq!(both.val.bg, 0);
            }
            if !both.ul {
                assert_eq!(both.val.ul, 0);
            }
        }
        // Three in a row, folded left and right, agree (it is a monoid).
        for _ in 0..20_000 {
            let (a, b, c) = (random_params(&mut rng), random_params(&mut rng), random_params(&mut rng));
            let (ea, eb, ec) = (Effect::of(&a), Effect::of(&b), Effect::of(&c));
            assert_eq!(ea.then(eb).then(ec), ea.then(eb.then(ec)));
            assert_eq!(Effect::default().then(ea), ea);
            assert_eq!(ea.then(Effect::default()), ea);
        }
    }

    #[test]
    fn full_effects_are_exactly_the_ones_that_set_every_field() {
        for p in ["0", "", "0;31", "31;0", "00", ";", "1;3;4;7;9;39;49;59;2", "22;23;24;27;29;39;49;59"] {
            assert!(Effect::of(p.as_bytes()).full(), "{p:?} sets every field");
        }
        for p in ["31", "22;39", "1;3;4;7;9;39;49;59", "1", "4", "24", "39;49;59", "38;5;1;48;5;1;58;5;1", "1:5"] {
            assert!(!Effect::of(p.as_bytes()).full(), "{p:?} leaves a field");
        }
        // A reset followed by a change of one field is still full; a field
        // set by an earlier effect and a later one add up.
        assert!(Effect::of(b"0").then(Effect::of(b"31")).full());
        assert!(Effect::of(b"39;49;59;22;23;24;27").then(Effect::of(b"29")).full());
        assert!(!Effect::of(b"31").then(Effect::of(b"1")).full());
        assert!(Effect::default().apply_to(loaded()) == loaded());
        assert!(!Effect::default().full());
    }

    #[test]
    fn simple_effect_matches_of() {
        for p in 0..1000u32 {
            assert_eq!(simple_effect(p), Effect::of(p.to_string().as_bytes()), "code {p}");
        }
        assert_eq!(Effect::of(b"036"), Effect::of(b"36"));
        assert_eq!(Effect::of(b"007"), Effect::of(b"7"));
        assert_eq!(simple_effect(36), Effect::of(b"036"));
        // Past the table the answer is still exact, and nothing panics.
        assert_eq!(simple_effect(1000), Effect::of(b"1000"));
        assert_eq!(simple_effect(99_999), Effect::of(b"99999"));
        let _ = simple_effect(u32::MAX);
    }

    // ---- run_effect: the fast reading of `CSI params m` for the carry ----

    /// `ESC [ params tail`, as the carry meets it.
    fn csi(params: &str, tail: &str) -> Vec<u8> {
        format!("\x1b[{params}{tail}").into_bytes()
    }

    /// What `run_effect` says about `ESC [ params m`, checked against the
    /// general reading: when it answers, the sequence is an SGR (as the
    /// escape reader of `scan` sees it) ending where it says, and the effect
    /// is `Effect::of` of its parameters. Returns whether it answered.
    fn check_run_effect(params: &[u8], tail: &[u8]) -> bool {
        let mut hay = b"\x1b[".to_vec();
        hay.extend_from_slice(params);
        hay.extend_from_slice(tail);
        let table = simple_table();
        let Some((eff, end)) = run_effect(&hay, 2, table) else { return false };
        let (want_end, esc) = crate::outtext::scan::esc_at(&hay, 0);
        let crate::outtext::scan::Esc::Sgr(ps) = esc else {
            panic!("run_effect answered for a sequence that is not an SGR: {:?}", String::from_utf8_lossy(&hay));
        };
        assert_eq!(end, want_end, "end of {:?}", String::from_utf8_lossy(&hay));
        assert_eq!(hay[end - 1], b'm');
        assert_eq!(eff, Effect::of(ps), "effect of {:?}", String::from_utf8_lossy(&hay));
        true
    }

    #[test]
    fn run_effect_reads_every_extended_color_exactly() {
        let table = simple_table();
        for code in [38u32, 48, 58] {
            // 256-color: every index, with up to two leading zeros.
            for n in 0..=255u32 {
                for pad in ["", "0", "00"] {
                    let digits = format!("{pad}{n}");
                    if digits.len() > 3 {
                        continue;
                    }
                    let params = format!("{code};5;{digits}");
                    assert!(check_run_effect(params.as_bytes(), b"m"), "{params} takes the fast path");
                    let seq = csi(&params, "m");
                    let (e, end) = run_effect(&seq, 2, table).unwrap();
                    assert_eq!(end, seq.len());
                    let mut s = Style::default();
                    set_color(&mut s, code, COLOR_INDEX | n);
                    assert_eq!(e.apply_to(Style::default()), s, "{params}");
                }
            }
            // The mode written with zeros reads the same.
            assert!(check_run_effect(format!("{code};05;7").as_bytes(), b"m"));
            assert!(check_run_effect(format!("{code};002;1;2;3").as_bytes(), b"m"));
            // 24-bit: the edges of one, two and three digits in each slot.
            let vals = [0u32, 1, 9, 10, 99, 100, 199, 200, 254, 255];
            for &r in &vals {
                for &g in &vals {
                    for &b in &vals {
                        let params = format!("{code};2;{r};{g};{b}");
                        assert!(check_run_effect(params.as_bytes(), b"m"), "{params} takes the fast path");
                    }
                }
            }
            // And with zeros in front.
            assert!(check_run_effect(format!("{code};2;001;010;100").as_bytes(), b"m"));
        }
    }

    #[test]
    fn run_effect_answers_none_for_what_it_does_not_read() {
        // None is always allowed (the caller then reads the general way);
        // these are forms where answering would need more than the plain
        // group by group reading.
        let none = |params: &str| {
            let hay = csi(params, "m");
            assert!(run_effect(&hay, 2, simple_table()).is_none(), "{:?}", String::from_utf8_lossy(&hay));
        };
        for params in [
            "38;5;256", "38;5", "38;5;", "38;2;1;2", "38;2;1;2;", "38;2;256;0;0", "38;2;0;256;0", "38;2;0;0;256", "38;9;1",
            "38;1;31", "38;;5;1", "48;5;1234", "38;5:1;1", "38:5:1", "38:2::1:2:3", "4:3", "1:5", "1234", "0001", "1;",
            ";1", ";", "1;;2", "38;5;1;", "38;", "58;2;1;2;3;", "1;2;3;4:5",
        ] {
            none(params);
        }
        // Not terminated by an m, or not an SGR at all.
        for seq in [
            "\x1b[31", "\x1b[38;5;1", "\x1b[31x", "\x1b[?25h", "\x1b[2K", "\x1b[1;2H", "\x1b[>4;1m", "\x1b[31 m", "\x1b[", "\x1b[31\n", "\x1b[31;",
        ] {
            assert!(run_effect(seq.as_bytes(), 2, simple_table()).is_none(), "{seq:?}");
        }
        // Past the end of the slice, and an empty slice.
        assert!(run_effect(b"\x1b[", 2, simple_table()).is_none());
        assert!(run_effect(b"\x1b[3", 2, simple_table()).is_none());
        assert!(run_effect(b"", 0, simple_table()).is_none());
        assert!(run_effect(b"\x1b[31m", 99, simple_table()).is_none());
        // The answer ends at the first m: the bytes after it are not read.
        let (e, end) = run_effect(b"\x1b[31mjunk\x1b[32m", 2, simple_table()).unwrap();
        assert_eq!((e, end), (Effect::of(b"31"), 5));
        // The slice's end is a limit: an m past it does not count.
        assert!(run_effect(&b"\x1b[31m"[..4], 2, simple_table()).is_none());
    }

    #[test]
    fn run_effect_reads_the_plain_forms() {
        // `ESC [ m` is a reset, `ESC [ 0 m` too; codes joined by `;`; a bare
        // 38, 48 or 58 changes nothing, like the general reading says.
        for params in [
            "", "0", "1", "31", "1;31", "01;34", "0;32", "1;3;4;7;9;39;49;59", "0;38;5;208", "1;38;2;1;2;3;4", "38", "48", "58", "999",
            "22;39", "38;5;1;48;5;2;58;5;3", "1;0;38;2;0;0;0;1",
        ] {
            let seq = csi(params, "m");
            let (e, end) = run_effect(&seq, 2, simple_table()).unwrap_or_else(|| panic!("{params:?} is on the fast path"));
            assert_eq!(end, seq.len(), "{params:?}");
            assert_eq!(e, Effect::of(params.as_bytes()), "{params:?}");
        }
        for code in ["38", "48", "58", "038"] {
            let seq = csi(code, "m");
            assert_eq!(run_effect(&seq, 2, simple_table()), Some((Effect::default(), seq.len())));
        }
    }

    /// 400,000 parameter strings: random bytes of the SGR alphabet (so mostly
    /// malformed), and strings built from well-formed groups, most of them
    /// readable. Whenever `run_effect` answers it agrees with `Effect::of`
    /// and with the escape reader; the well-formed ones are all answered.
    #[test]
    fn run_effect_equals_of_on_random_parameters() {
        let mut rng = Rng(0x5eed_f457);
        let mut answered_random = 0u32;
        for n in 0..200_000u32 {
            let p = random_params(&mut rng);
            let tail: &[u8] = match n % 5 {
                0 => b"x",
                1 => b"",
                2 => b"\n",
                _ => b"m",
            };
            if check_run_effect(&p, tail) {
                answered_random += 1;
            }
        }
        assert!(answered_random > 1000, "the random strings include some that are readable ({answered_random})");
        let digits = |rng: &mut Rng, max: u32| -> String {
            // 1 to 3 digits, value up to max (sometimes written with zeros in front)
            let v = (rng.next() % (max as u64 + 1)) as u32;
            let pad = (rng.next() % 3) as usize;
            let s = format!("{}{v}", "0".repeat(pad));
            if s.len() > 3 {
                v.to_string()
            } else {
                s
            }
        };
        for n in 0..200_000u32 {
            let groups = 1 + (rng.next() % 6) as usize;
            let mut parts: Vec<String> = Vec::new();
            // A plain group of 38, 48 or 58 is read as the start of an
            // extended color, so such a string is checked for agreement only.
            let mut plain_extended_code = false;
            for _ in 0..groups {
                match rng.next() % 10 {
                    0 => parts.push(format!("38;5;{}", digits(&mut rng, 255))),
                    1 => parts.push(format!("48;5;{}", digits(&mut rng, 255))),
                    2 => parts.push(format!("58;5;{}", digits(&mut rng, 255))),
                    3 => parts.push(format!("38;2;{};{};{}", digits(&mut rng, 255), digits(&mut rng, 255), digits(&mut rng, 255))),
                    4 => parts.push(format!("48;2;{};{};{}", digits(&mut rng, 255), digits(&mut rng, 255), digits(&mut rng, 255))),
                    5 => parts.push(format!("58;2;{};{};{}", digits(&mut rng, 255), digits(&mut rng, 255), digits(&mut rng, 255))),
                    _ => {
                        let g = digits(&mut rng, 999);
                        plain_extended_code |= matches!(g.trim_start_matches('0'), "38" | "48" | "58");
                        parts.push(g);
                    }
                }
            }
            let params = parts.join(";");
            let answered = check_run_effect(params.as_bytes(), b"m");
            if !plain_extended_code {
                assert!(answered, "case {n}: {params:?} is on the fast path");
            }
        }
    }

    #[test]
    fn long_sequences() {
        let s = sgr("0;1;2;3;4;7;9;31;42;58;5;9");
        assert_eq!(s.fg, idx(1));
        assert_eq!(s.bg, idx(2));
        assert_eq!(s.ul, idx(9));
        assert_eq!(s.attrs, A_BOLD | A_DIM | A_ITALIC | A_REVERSE | A_STRIKE | (1 << UL_SHIFT));
        let many = vec!["1"; 5000].join(";");
        assert_eq!(sgr(&many).attrs, A_BOLD);
        let colons = format!("1{}", ":1".repeat(5000));
        assert_eq!(sgr(&colons).attrs, A_BOLD);
        assert_eq!(sgr(&format!("38{}", ":5".repeat(5000))), Style::default());
    }
}
