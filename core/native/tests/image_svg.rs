//! SVG as a browser reads it. Notebook outputs and Markdown images are made
//! for browsers, so what a browser does with a value is what is right: a text
//! with no size is 16 px, a custom property is read, a value nothing can read
//! is dropped and leaves what was there, and the text of a `foreignObject`
//! (every label of a Mermaid flowchart) is on the screen.
//!
//! Sizes and colours were taken from real Chrome. A check that two SVGs draw
//! the same pixels holds on any machine, whatever fonts it has: the open fonts
//! built into the library cover the Latin text here.

use std::sync::atomic::AtomicBool;
use std::time::Duration;

use jupynvim::image::decode::{render_svg, svg_size, ColorScheme};
use jupynvim::runtime::jobs::JobCx;

const NS: &str = "xmlns=\"http://www.w3.org/2000/svg\"";
const XHTML: &str = "xmlns=\"http://www.w3.org/1999/xhtml\"";

struct Drawn {
    w: usize,
    h: usize,
    /// RGBA with straight alpha.
    px: Vec<u8>,
}

impl Drawn {
    fn at(&self, x: usize, y: usize) -> [u8; 4] {
        let i = (y * self.w + x) * 4;
        self.px[i..i + 4].try_into().unwrap()
    }

    /// The pixels with ink in them, of `(x, y)`.
    fn inked(&self) -> impl Iterator<Item = (usize, usize)> + '_ {
        (0..self.h).flat_map(move |y| (0..self.w).map(move |x| (x, y))).filter(|&(x, y)| self.at(x, y)[3] > 100)
    }

    /// The box of all ink: left, top, right, bottom, the last two past it.
    fn ink(&self) -> Option<(usize, usize, usize, usize)> {
        let mut b: Option<(usize, usize, usize, usize)> = None;
        for (x, y) in self.inked() {
            b = Some(match b {
                None => (x, y, x + 1, y + 1),
                Some((l, t, r, u)) => (l.min(x), t.min(y), r.max(x + 1), u.max(y + 1)),
            });
        }
        b
    }

    /// How many bands of rows with ink, with blank rows between them.
    fn lines(&self) -> usize {
        let inked: Vec<bool> = (0..self.h).map(|y| (0..self.w).any(|x| self.at(x, y)[3] > 100)).collect();
        inked.windows(2).filter(|w| !w[0] && w[1]).count() + inked[0] as usize
    }

    /// The left and right ink columns of each band of rows with ink.
    fn bands(&self) -> Vec<(usize, usize)> {
        let ink = |x: usize, y: usize| self.at(x, y)[3] > 128;
        let mut out = Vec::new();
        let mut y = 0;
        while y < self.h {
            if (0..self.w).any(|x| ink(x, y)) {
                let y0 = y;
                while y < self.h && (0..self.w).any(|x| ink(x, y)) {
                    y += 1;
                }
                let cols: Vec<usize> = (0..self.w).filter(|&x| (y0..y).any(|yy| ink(x, yy))).collect();
                out.push((cols[0], *cols.last().unwrap()));
            } else {
                y += 1;
            }
        }
        out
    }

    /// Whether some pixel is this colour, near enough, and fully inked.
    fn has(&self, rgb: [u8; 3]) -> bool {
        self.px.chunks_exact(4).any(|p| p[3] > 200 && (0..3).all(|i| (p[i] as i32 - rgb[i] as i32).abs() <= 8))
    }
}

fn draw_at(svg: &str, w: u32, h: u32) -> Drawn {
    draw_in(svg, w, h, ColorScheme::Light)
}

fn draw_in(svg: &str, w: u32, h: u32, scheme: ColorScheme) -> Drawn {
    let cancel = AtomicBool::new(false);
    let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
    let r = render_svg(svg.as_bytes(), w, h, scheme, Duration::ZERO, &cx).unwrap_or_else(|e| panic!("the SVG was not drawn ({e:?}): {}", svg.get(..400).unwrap_or(svg)));
    Drawn { w: w as usize, h: h as usize, px: r.data }
}

fn size_of(svg: &str) -> (u32, u32) {
    let cancel = AtomicBool::new(false);
    let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
    svg_size(svg.as_bytes(), &cx).unwrap_or_else(|_| panic!("no size: {svg}"))
}

fn draw(svg: &str) -> Drawn {
    let (w, h) = size_of(svg);
    draw_at(svg, w, h)
}

fn svg(body: &str) -> String {
    format!("<svg {NS} width=\"320\" height=\"100\">{body}</svg>")
}

/// The two SVG bodies draw the same pixels.
fn same(a: &str, b: &str) {
    let (x, y) = (draw(&svg(a)), draw(&svg(b)));
    assert!(x.ink().is_some(), "nothing was drawn for {a}");
    assert!(x.px == y.px, "not the same drawing:\n  {a}\n  {b}");
}

/// A square of the body's making, read in its middle: `(x, y) = (25, 25)`.
fn colour(body: &str) -> [u8; 3] {
    colour_in(body, ColorScheme::Light)
}

fn colour_in(body: &str, scheme: ColorScheme) -> [u8; 3] {
    let p = draw_in(&svg(body), 320, 100, scheme).at(25, 25);
    assert_eq!(p[3], 255, "no paint at the middle of {body}");
    [p[0], p[1], p[2]]
}

/// The colour of the square in a light scheme and in a dark one.
fn sides(body: &str) -> ([u8; 3], [u8; 3]) {
    (colour_in(body, ColorScheme::Light), colour_in(body, ColorScheme::Dark))
}

const GREEN: [u8; 3] = [0, 255, 0];
const BLUE: [u8; 3] = [0, 0, 255];

const SQUARE: &str = "width=\"50\" height=\"50\"";

// ------------------------------------------------------------- font sizes

#[test]
fn a_text_that_names_no_size_is_16_px() {
    same("<text x=\"5\" y=\"40\">label</text>", "<text x=\"5\" y=\"40\" font-size=\"16\">label</text>");
}

#[test]
fn relative_sizes_go_by_16_px() {
    same("<text x=\"5\" y=\"40\" font-size=\"1.5em\">label</text>", "<text x=\"5\" y=\"40\" font-size=\"24\">label</text>");
    same("<text x=\"5\" y=\"40\" style=\"font-size:50%\">label</text>", "<text x=\"5\" y=\"40\" font-size=\"8\">label</text>");
}

#[test]
fn the_names_of_sizes_are_the_table_of_css() {
    for (name, px) in [("xx-small", 9), ("x-small", 10), ("small", 13), ("medium", 16), ("large", 18), ("x-large", 24), ("xx-large", 32), ("xxx-large", 48)] {
        same(&format!("<text x=\"5\" y=\"60\" style=\"font-size:{name}\">label</text>"), &format!("<text x=\"5\" y=\"60\" font-size=\"{px}\">label</text>"));
    }
    same("<text x=\"5\" y=\"60\" style=\"font-size:larger\">label</text>", "<text x=\"5\" y=\"60\" font-size=\"19.2\">label</text>");
    same("<g font-size=\"24\"><text x=\"5\" y=\"60\" style=\"font-size:smaller\">label</text></g>", "<text x=\"5\" y=\"60\" font-size=\"20\">label</text>");
}

#[test]
fn the_generic_monospace_alone_starts_at_13_px() {
    let text = |attrs: &str| format!("<text x=\"5\" y=\"40\" {attrs}>label</text>");
    let mono = "font-family=\"monospace\"";
    same(&text(mono), &text(&format!("{mono} font-size=\"13px\"")));
    same(&text(&format!("{mono} font-size=\"1.5em\"")), &text(&format!("{mono} font-size=\"19.5px\"")));
    same(&text("style=\"font-family:monospace;font-size:large\""), &text(&format!("{mono} font-size=\"16px\"")));
    same(&text("style=\"font-family:monospace;font-size:x-large\""), &text(&format!("{mono} font-size=\"20px\"")));
    // with another name in the list it keeps the usual size, and a size set on the way down stays
    let twice = "font-family=\"monospace, monospace\"";
    same(&text(twice), &text(&format!("{twice} font-size=\"16px\"")));
    same(&format!("<g font-size=\"20\">{}</g>", text(mono)), &text(&format!("{mono} font-size=\"20px\"")));
    // a family inside `monospace` goes back to the usual size
    same(&format!("<g {mono}>{}</g>", text("font-family=\"serif\"")), &text("font-family=\"serif\" font-size=\"16px\""));
    same(&format!("<g {mono}>{}</g>", text("font-size=\"2em\"")), &text(&format!("{mono} font-size=\"26px\"")));
}

#[test]
fn rem_goes_by_the_root_element() {
    same("<text x=\"5\" y=\"40\" style=\"font-size:1.5rem\">label</text>", "<text x=\"5\" y=\"40\" font-size=\"24\">label</text>");
    let root = |body: &str| draw(&format!("<svg {NS} width=\"320\" height=\"100\" font-size=\"10\">{body}</svg>"));
    let (a, b) = (root("<text x=\"5\" y=\"40\" style=\"font-size:2rem\">label</text>"), root("<text x=\"5\" y=\"40\" font-size=\"20\">label</text>"));
    assert!(a.px == b.px, "2rem under a root of 10 px is 20 px");
}

// ------------------------------------------------------- custom properties

#[test]
fn var_reads_the_custom_property_the_element_sees() {
    let rect = format!("<rect {SQUARE} style=\"--box:#3366cc;fill:var(--box)\"/>");
    assert_eq!(colour(&rect), [0x33, 0x66, 0xcc]);
    assert_eq!(colour(&format!("<g style=\"--box:#3366cc\"><rect {SQUARE} fill=\"var(--box)\"/></g>")), [0x33, 0x66, 0xcc]);
    // the nearest declaration wins
    let nested = format!("<g style=\"--c:#ff0000\"><g style=\"--c:#00ff00\"><rect {SQUARE} fill=\"var(--c)\"/></g></g>");
    assert_eq!(colour(&nested), [0, 255, 0]);
    // the order of the declarations of an element does not matter
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"fill:var(--box);--box:#3366cc\"/>")), [0x33, 0x66, 0xcc]);
}

#[test]
fn a_style_sheet_declares_them_on_the_root() {
    let body = format!("<style>:root{{--c:#dd2222;--bg:#eeffee}}rect{{fill:var(--bg)}}</style><rect {SQUARE}/>");
    assert_eq!(colour(&body), [0xee, 0xff, 0xee]);
    // a `:root` that is not the root draws nothing different
    let body = format!("<style>g:root{{--c:#dd2222}}</style><g><rect {SQUARE} fill=\"var(--c, #112233)\"/></g>");
    assert_eq!(colour(&body), [0x11, 0x22, 0x33]);
}

#[test]
fn var_falls_back_when_the_property_is_not_there() {
    assert_eq!(colour(&format!("<rect {SQUARE} fill=\"var(--box, #cc6633)\"/>")), [0xcc, 0x66, 0x33]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"fill: var(--box, rgb(10, 20, 30))\"/>")), [10, 20, 30]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"fill: var(--a, var(--b, #123456))\"/>")), [0x12, 0x34, 0x56]);
}

#[test]
fn a_custom_property_is_settled_where_it_is_declared() {
    let body = format!("<g style=\"--a:var(--b, #00ff00)\"><g style=\"--b:#0000ff\"><rect {SQUARE} fill=\"var(--a)\"/></g></g>");
    assert_eq!(colour(&body), [0, 255, 0]);
    let chain = format!("<g style=\"--a:var(--b);--b:var(--c);--c:#010203\"><rect {SQUARE} fill=\"var(--a)\"/></g>");
    assert_eq!(colour(&chain), [1, 2, 3]);
}

#[test]
fn a_cycle_of_custom_properties_is_no_value() {
    let body = format!("<g style=\"--a:var(--b);--b:var(--a, #ff0000)\"><rect {SQUARE} style=\"fill:var(--a, #00ff00)\"/></g>");
    assert_eq!(colour(&body), [0, 255, 0]);
    // all of a cycle is out, also the one with a fallback of its own
    let other = format!("<g style=\"--a:var(--b);--b:var(--a, #ff0000)\"><rect {SQUARE} style=\"fill:var(--b, #00ff00)\"/></g>");
    assert_eq!(colour(&other), [0, 255, 0]);
    let own = format!("<rect {SQUARE} style=\"--a:var(--a);fill:var(--a, #00ff00)\"/>");
    assert_eq!(colour(&own), [0, 255, 0]);
}

#[test]
fn a_value_that_turns_out_bad_leaves_the_property_unset() {
    // it has won over the attribute by then, so it inherits
    assert_eq!(colour(&format!("<g fill=\"#ff0000\"><rect {SQUARE} fill=\"#0000ff\" style=\"fill:var(--none)\"/></g>")), [255, 0, 0]);
    assert_eq!(colour(&format!("<g fill=\"#ff0000\"><rect {SQUARE} fill=\"var(--none)\"/></g>")), [255, 0, 0]);
    let bad = format!("<g fill=\"#ff0000\" style=\"--c:notacolor\"><rect {SQUARE} fill=\"#0000ff\" style=\"fill:var(--c)\"/></g>");
    assert_eq!(colour(&bad), [255, 0, 0]);
}

#[test]
fn a_use_passes_its_custom_properties_on() {
    let defs = format!("<defs><rect id=\"r\" {SQUARE} fill=\"var(--c, #888888)\"/></defs>");
    assert_eq!(colour(&format!("{defs}<use href=\"#r\" style=\"--c:#00aa00\"/>")), [0, 0xaa, 0]);
    assert_eq!(colour(&format!("{defs}<use href=\"#r\"/>")), [0x88, 0x88, 0x88]);
}

#[test]
fn custom_properties_reach_gradients_and_text() {
    let grad = "<style>:root{--c:#00aa00}</style><linearGradient id=\"g\"><stop offset=\"0\" stop-color=\"var(--c)\"/><stop offset=\"1\" style=\"stop-color:var(--c)\"/></linearGradient>";
    assert_eq!(colour(&format!("{grad}<rect {SQUARE} fill=\"url(#g)\"/>")), [0, 0xaa, 0]);
    same(
        "<style>:root{--s:22px;--f:monospace;--c:#0077aa}</style><text x=\"5\" y=\"40\" style=\"font-size:var(--s);font-family:var(--f);fill:var(--c)\">label</text>",
        "<text x=\"5\" y=\"40\" font-size=\"22\" font-family=\"monospace\" fill=\"#0077aa\">label</text>",
    );
}

#[test]
fn a_custom_property_in_a_style_attribute_does_not_stop_the_rest() {
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"--x: 1; fill: #00ff00\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"--x:; fill: #00ff00\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"--x: {{a:b;c}}; fill: #00ff00\"/>")), [0, 255, 0]);
}

// ------------------------------------------------------------ light-dark()

#[test]
fn light_dark_takes_the_light_side() {
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"fill:light-dark(#00ff00,#0000ff)\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<rect {SQUARE} fill=\"light-dark(#00ff00, #0000ff)\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<g style=\"--c:light-dark(#00ff00,#0000ff)\"><rect {SQUARE} fill=\"var(--c)\"/></g>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<g style=\"color-scheme:light dark\"><rect {SQUARE} style=\"fill:light-dark(#00ff00,#0000ff)\"/></g>")), [0, 255, 0]);
}

#[test]
fn light_dark_on_a_page_that_is_only_dark_takes_the_dark_side() {
    assert_eq!(colour(&format!("<g style=\"color-scheme:dark\"><rect {SQUARE} style=\"fill:light-dark(#00ff00,#0000ff)\"/></g>")), [0, 0, 255]);
}

#[test]
fn a_box_with_adaptive_colours_stays_readable() {
    let body = format!(
        "<rect {SQUARE} fill=\"#ffffff\" stroke=\"#000000\" style=\"fill: light-dark(#ffffff, var(--ge-dark-color, #121212)); stroke: light-dark(rgb(0, 0, 0), rgb(255, 255, 255));\"/>\
         <text x=\"60\" y=\"30\" fill=\"#000000\" style=\"fill: light-dark(#000000, #ffffff);\" font-size=\"16\">label</text>"
    );
    assert_eq!(colour(&body), [255, 255, 255]);
    let d = draw(&svg(&body));
    assert!(d.has([0, 0, 0]), "the stroke and the label are black");
}

// ------------------------------------------------- the colour scheme
//
// Chrome draws an SVG in an `img` in the colour scheme of the system (or of
// the page around it); each answer here is what it draws with a light and a
// dark preference (`--blink-settings=preferredColorScheme`).

#[test]
fn color_scheme_and_the_scheme_shown_choose_the_side_of_light_dark() {
    let fill = |scheme: &str| format!("<g style=\"color-scheme:{scheme}\"><rect {SQUARE} style=\"fill:light-dark(#00ff00,#0000ff)\"/></g>");
    // a picture that names both follows the scheme it is shown in
    assert_eq!(sides(&fill("light dark")), (GREEN, BLUE));
    assert_eq!(sides(&fill("dark light")), (GREEN, BLUE));
    // one that names one keeps it
    assert_eq!(sides(&fill("dark")), (BLUE, BLUE));
    assert_eq!(sides(&fill("only dark")), (BLUE, BLUE));
    assert_eq!(sides(&fill("light")), (GREEN, GREEN));
    assert_eq!(sides(&fill("only light")), (GREEN, GREEN));
    // one that names none is light, as is `normal` inside one that names both
    assert_eq!(sides(&format!("<rect {SQUARE} style=\"fill:light-dark(#00ff00,#0000ff)\"/>")), (GREEN, GREEN));
    let normal = format!("<g style=\"color-scheme:light dark\"><g style=\"color-scheme:normal\"><rect {SQUARE} style=\"fill:light-dark(#00ff00,#0000ff)\"/></g></g>");
    assert_eq!(sides(&normal), (GREEN, GREEN));
    // a style sheet says it as well as an attribute, through custom properties too
    let sheet = format!("<style>:root{{color-scheme:light dark}}</style><g style=\"--c:light-dark(#00ff00,#0000ff)\"><rect {SQUARE} fill=\"var(--c)\"/></g>");
    assert_eq!(sides(&sheet), (GREEN, BLUE));
}

#[test]
fn prefers_color_scheme_is_the_scheme_shown() {
    let with = |css: &str| sides(&format!("<style>rect{{fill:#00ff00}}{css}</style><rect {SQUARE}/>"));
    let blue = "{rect{fill:#0000ff}}";
    for query in ["(prefers-color-scheme: dark)", "screen and (prefers-color-scheme: dark)", "not (prefers-color-scheme: light)"] {
        assert_eq!(with(&format!("@media {query} {blue}")), (GREEN, BLUE), "{query}");
    }
    for query in ["(prefers-color-scheme: light)", "not (prefers-color-scheme: dark)"] {
        assert_eq!(with(&format!("@media {query} {blue}")), (BLUE, GREEN), "{query}");
    }
    assert_eq!(with(&format!("@media (prefers-color-scheme) {blue}")), (BLUE, BLUE));
    assert_eq!(with(&format!("@media (prefers-color-scheme: sepia) {blue}")), (GREEN, GREEN));
}

#[test]
fn an_adaptive_picture_is_readable_in_either_scheme() {
    // the kind of picture a GitHub README holds: dark ink on light, light on dark
    let readme = "<style>.t{fill:#24292f}@media (prefers-color-scheme: dark){.t{fill:#e6edf3}}</style><text class=\"t\" x=\"10\" y=\"60\" font-size=\"40\">Title</text>";
    let light = draw_in(&svg(readme), 320, 100, ColorScheme::Light);
    let dark = draw_in(&svg(readme), 320, 100, ColorScheme::Dark);
    assert!(light.has([0x24, 0x29, 0x2f]) && !light.has([0xe6, 0xed, 0xf3]));
    assert!(dark.has([0xe6, 0xed, 0xf3]) && !dark.has([0x24, 0x29, 0x2f]));

    // a draw.io export with adaptive colours: shapes, edges and HTML labels
    let drawio = format!(
        "<g style=\"color-scheme: light dark\">\
         <rect {SQUARE} fill=\"#ffffff\" stroke=\"#000000\" style=\"fill: light-dark(#ffffff, var(--ge-dark-color, #121212)); stroke: light-dark(rgb(0, 0, 0), rgb(255, 255, 255));\"/>\
         <path d=\"M60 90H300\" stroke=\"#000000\" stroke-width=\"4\" style=\"stroke: light-dark(rgb(0, 0, 0), rgb(255, 255, 255));\"/>\
         <foreignObject x=\"60\" y=\"0\" width=\"250\" height=\"60\"><div {XHTML} style=\"color: light-dark(#000000, #ffffff); font-size: 30px\">label</div></foreignObject></g>"
    );
    let light = draw_in(&svg(&drawio), 320, 100, ColorScheme::Light);
    let dark = draw_in(&svg(&drawio), 320, 100, ColorScheme::Dark);
    assert_eq!(light.at(25, 25), [255, 255, 255, 255]);
    assert_eq!(dark.at(25, 25), [0x12, 0x12, 0x12, 255]);
    assert_eq!((light.at(200, 90), dark.at(200, 90)), ([0, 0, 0, 255], [255, 255, 255, 255]), "the edge");
    let ink = |d: &Drawn, rgb: [u8; 3]| (60..310).flat_map(|x| (0..60).map(move |y| (x, y))).filter(|&(x, y)| d.at(x, y)[3] > 200 && d.at(x, y)[..3] == rgb).count();
    assert!(ink(&light, [0, 0, 0]) > 50 && ink(&light, [255, 255, 255]) == 0, "the label in the light scheme");
    assert!(ink(&dark, [255, 255, 255]) > 50 && ink(&dark, [0, 0, 0]) == 0, "the label in the dark scheme");
}

#[test]
fn a_media_query_is_read_as_css_reads_it() {
    // Chrome's answers (`matchMedia`, and an SVG in an `img`, with each
    // preference): blanks and comments anywhere between the words, `or` and
    // parentheses inside one another (Media Queries 4), and a query that
    // mixes `and` with `or`, ends in `and` or has a stray word is false
    let with = |query: &str| sides(&format!("<style><![CDATA[rect{{fill:#00ff00}}@media {query} {{rect{{fill:#0000ff}}}}]]></style><rect {SQUARE}/>"));
    for query in [
        "screen and\n    (prefers-color-scheme: dark)",
        "screen\tand\t(prefers-color-scheme: dark)",
        "screen and\r\n(prefers-color-scheme: dark)",
        "screen and /* c */ (prefers-color-scheme: dark)",
        "/* dark */ (prefers-color-scheme: dark)",
        "screen and/**/(prefers-color-scheme: dark)",
        "screen/**/and (prefers-color-scheme: dark)",
        "(prefers-color-scheme:/* x */dark)",
        "( prefers-color-scheme : dark )",
        "(prefers-color-scheme: dark) or (min-width: 10000px)",
        "(min-width: 10000px) or (prefers-color-scheme: dark)",
        "((prefers-color-scheme: dark))",
        "not ((prefers-color-scheme: light) or (min-width: 10000px))",
        "(prefers-color-scheme: dark) and ((min-width: 10000px) or (orientation: landscape))",
        "screen and ((prefers-color-scheme: dark) or (min-width: 10000px))",
        "(foo: bar) or (prefers-color-scheme: dark)",
        "not ((prefers-color-scheme: light) and (foo: bar))",
        "func(x) or (prefers-color-scheme: dark)",
        "(prefers-color-scheme: dark) OR (min-width: 10000px)",
        "SCREEN AND (prefers-color-scheme: dark)",
        "not screen and (prefers-color-scheme: light)",
        "only screen and (prefers-color-scheme: dark)",
        "screen and not (prefers-color-scheme: light)",
        "screen and (not (prefers-color-scheme: light))",
        "print, (prefers-color-scheme: dark)",
        "(prefers-color-scheme: dark),",
        ",(prefers-color-scheme: dark)",
        "print,\n(prefers-color-scheme: dark)",
        // what ends the query is a `{` or `;` outside comments, strings and brackets
        "/* ; */ (prefers-color-scheme: dark)",
        "/* { */ (prefers-color-scheme: dark)",
        "(prefers-color-scheme: dark) or (foo: \"{\")",
        "(foo: \";\") or (prefers-color-scheme: dark)",
        "\";\", (prefers-color-scheme: dark)",
        "\"{\", (prefers-color-scheme: dark)",
        "(prefers-color-scheme: dark) or (foo: [;])",
        // a `[` opens a block in which a `;` ends nothing, as a `(` does
        "[;], (prefers-color-scheme: dark)",
        "(foo;bar), (prefers-color-scheme: dark)",
        "(;), (prefers-color-scheme: dark)",
    ] {
        assert_eq!(with(query), (GREEN, BLUE), "{query:?}");
    }
    assert_eq!(with("not ((foo: bar) and (prefers-color-scheme: dark))"), (BLUE, GREEN));
    for query in [
        "(min-width: 10000px) or (orientation: portrait)",
        "(prefers-color-scheme: dark) and (orientation: landscape) or (min-width: 1px)",
        "screen and (prefers-color-scheme: dark) or (min-width: 1px)",
        "not (prefers-color-scheme: light) or (min-width: 10000px)",
        "not ((foo: bar) or (prefers-color-scheme: light))",
        "(prefers-color-scheme: dark) and (foo: bar)",
        "OR (prefers-color-scheme: dark)",
        "screen or (prefers-color-scheme: dark)",
        "(prefers-color-scheme: dark) and",
        "screen and",
        "not",
        "and",
        "only",
        "foo",
        "not screen",
        "[x] or (prefers-color-scheme: dark)",
        "(prefers-color-scheme: dark) and(orientation: landscape)",
        // the words of the grammar are no media type
        "not layer",
        "only only",
        // a function is unknown, whatever stands in it
        "func((prefers-color-scheme: dark))",
        // a `{` in parentheses opens a block that swallows the rest, as in brackets
        "(foo{bar), (prefers-color-scheme: dark)",
    ] {
        assert_eq!(with(query), (GREEN, GREEN), "{query:?}");
    }
    for query in ["not foo", "screen, print", "screen /* and print */"] {
        assert_eq!(with(query), (BLUE, BLUE), "{query:?}");
    }

    // The features of a screen that an SVG in an `img` has none of, as Chrome 157
    // answers each (`matchMedia` has no say here: the picture is its own
    // document, with no input device, no colour depth and a screen of no size):
    // `hover: none`, `pointer: none`, `color: 0`, `monochrome: 0`,
    // `color-gamut: srgb`, `dynamic-range: standard`, `update: fast`,
    // `display-mode: browser`, `overflow-block: scroll`, `grid: 0`, one
    // viewport segment, a device of 0 x 0 px (so `device-aspect-ratio` is any
    // ratio). Features Chrome does not know stay false, `not` or not.
    for query in [
        "(hover: none)", "(any-hover: none)", "(pointer: none)", "(any-pointer: none)", "(color: 0)", "(min-color: 0)", "(max-color: 0)",
        "(max-color: 100)", "(color-index: 0)", "(min-color-index: 0)", "(max-color-index: 0)", "(monochrome: 0)", "(min-monochrome: 0)",
        "(max-monochrome: 0)", "(color-gamut)", "(color-gamut: srgb)", "(dynamic-range)", "(dynamic-range: standard)", "(update)", "(update: fast)",
        "(display-mode)", "(display-mode: browser)", "(overflow-block)", "(overflow-block: scroll)", "(overflow-inline)",
        "(overflow-inline: scroll)", "(grid: 0)", "(horizontal-viewport-segments)", "(horizontal-viewport-segments: 1)",
        "(vertical-viewport-segments)", "(vertical-viewport-segments: 1)", "(device-posture)", "(device-posture: continuous)",
        "(prefers-color-scheme)", "(color-gamut: srgb) and (dynamic-range: standard)", "(hover: none) and (pointer: none)",
        "(any-pointer: none) and (any-hover: none)", "(min-width: 0)", "(grid: 0) and (update: fast)", "(width: 320px)", "(height: 100px)",
        "(resolution)", "(min-resolution: 0dppx)", "(monochrome >= 0)", "(monochrome = 0)", "(0 = monochrome)", "(color >= 0)", "(color-index >= 0)",
        "(color = 0)", "(horizontal-viewport-segments = 1)", "(horizontal-viewport-segments > 0)", "(horizontal-viewport-segments >= 1)",
        "(1 <= horizontal-viewport-segments <= 1)", "not (display-mode: tabbed)", "not (hover: hover)", "not (pointer: coarse)",
        "not (any-pointer: fine)", "not (update: slow)", "not (color-gamut: p3)", "not (dynamic-range: high)", "not (device-posture: folded)",
        "(grid: 0.0)", "(grid: 00)", "(grid: -0)", "(color: -0)", "(min-monochrome: -1)", "(min-color: -1)", "(device-width: 0)",
        "(device-width: 0em)", "(device-width: 0vw)", "(device-width: 1e-5px)", "(device-width: 0.0001px)", "(device-width: -0px)",
        "(min-device-width: 0vw)", "(min-device-width: -1px)", "(device-height > -1px)", "(device-height < 1px)", "(0px <= device-height <= 0px)",
        "(1px > device-height)", "(device-aspect-ratio >= 1/1)", "(device-aspect-ratio <= 1/1)", "(device-aspect-ratio = 1/1)",
        "(device-aspect-ratio = 1/0)", "(device-aspect-ratio: 0/0)", "(device-aspect-ratio: 1)",
        "(device-aspect-ratio: 16/9) and (min-device-aspect-ratio: 5/1)", "(min-device-aspect-ratio: 0/0)", "(min-device-aspect-ratio: 16)",
        "(device-aspect-ratio: 16 / 9)", "(device-aspect-ratio: 16/9.5)", "(horizontal-viewport-segments < 2)",
        "(horizontal-viewport-segments <= 1)", "(1 = vertical-viewport-segments)", "(vertical-viewport-segments >= 1)",
        "(vertical-viewport-segments: 1) and (horizontal-viewport-segments: 1)", "(any-hover: none) and (any-pointer: none)", "(hover: NONE)",
        "(HOVER: none)", "(Color-Gamut: SRGB)", "(Update: FAST)", "(device-width: 0PX)", "(DEVICE-WIDTH)", "(MIN-COLOR: 0)",
        "(color: 0) and (monochrome: 0) and (grid: 0)", "(hover:none)", "( hover : none )", "(hover:/**/none)",
        "(update:fast)and (color-gamut:srgb)", "(pointer: none), (hover: hover)", "not (overflow-block: none)", "not (overflow-block: paged)",
        "not (overflow-inline: none)", "not (grid: 1)", "not (grid: 1.0)", "not (color: 1)", "not (color: 8)", "not (color: -1)",
        "not (color-index: 1)", "not (monochrome: 1)", "not (horizontal-viewport-segments: 2)", "not (horizontal-viewport-segments: -1)",
        "not (device-width: 100px)", "not (device-aspect-ratio > 1/1)", "not (hover)", "not (any-hover)", "not (pointer)", "not (grid)",
        "not (color)", "not (min-color: 1)", "(color-gamut: srgb) or (foo)", "(horizontal-viewport-segments: +1)",
        "(horizontal-viewport-segments: 01)", "(color: +0)", "(color: 00)", "(device-width)", "(device-height)", "(device-aspect-ratio)",
        "(min-device-width: 0px)", "(max-device-width: 0px)", "(max-device-width: 100000px)", "(device-width: 0px)", "(device-height: 0px)",
        "(max-device-height: 0px)", "(device-aspect-ratio: 16/9)", "(device-aspect-ratio: 1/1)", "(device-aspect-ratio: 3/1)",
        "(device-aspect-ratio: 32/10)", "(device-aspect-ratio: 5/3)", "(min-device-aspect-ratio: 1/1)", "(max-device-aspect-ratio: 1/1)",
        "(min-device-aspect-ratio: 100/1)", "(max-device-aspect-ratio: 100/1)", "(device-width >= 0px)", "(device-width <= 0px)", "(width)",
        "(height)", "(aspect-ratio)",
    ] {
        assert_eq!(with(query), (BLUE, BLUE), "Chrome: this holds: {query:?}");
    }
    for query in [
        "(hover)", "(hover: hover)", "(hover: on-demand)", "(any-hover)", "(any-hover: hover)", "(any-hover: on-demand)", "(pointer)",
        "(pointer: coarse)", "(pointer: fine)", "(any-pointer)", "(any-pointer: coarse)", "(any-pointer: fine)", "(color)", "(color: 8)",
        "(min-color: 1)", "(color-index)", "(min-color-index: 1)", "(monochrome)", "(monochrome: 1)", "(min-monochrome: 1)", "(color-gamut: p3)",
        "(color-gamut: rec2020)", "(dynamic-range: high)", "(video-dynamic-range)", "(video-dynamic-range: standard)", "(video-dynamic-range: high)",
        "(update: none)", "(update: slow)", "(display-mode: fullscreen)", "(display-mode: standalone)", "(display-mode: minimal-ui)",
        "(display-mode: picture-in-picture)", "(display-mode: window-controls-overlay)", "(overflow-block: none)", "(overflow-block: paged)",
        "(overflow-block: optional-paged)", "(overflow-inline: none)", "(grid)", "(grid: 1)", "(horizontal-viewport-segments: 2)",
        "(min-horizontal-viewport-segments: 1)", "(max-horizontal-viewport-segments: 1)", "(vertical-viewport-segments: 2)", "(scan)",
        "(scan: progressive)", "(scan: interlace)", "(inverted-colors)", "(inverted-colors: none)", "(inverted-colors: inverted)",
        "(prefers-reduced-data)", "(prefers-reduced-data: no-preference)", "(prefers-reduced-data: reduce)", "(environment-blending)",
        "(environment-blending: opaque)", "(environment-blending: additive)", "(nav-controls)", "(nav-controls: none)", "(nav-controls: back)",
        "(light-level)", "(light-level: normal)", "(prefers-reduced-motion)", "(forced-colors)", "(-webkit-transform-3d)", "(-webkit-animation)",
        "(-webkit-transition)", "(-webkit-transform-2d)", "(any-hover: foo)", "(hover: 0)", "not (hover: none)", "(monochrome > 0)", "(color > 0)",
        "(grid >= 0)", "(grid = 0)", "not (display-mode: borderless)", "not (display-mode: foo)", "not (display-mode: browser)",
        "not (overflow-block: optional-paged)", "not (overflow-block: foo)", "not (overflow-inline: paged)", "not (overflow-inline: optional-paged)",
        "not (hover: on-demand)", "not (hover: foo)", "not (pointer: foo)", "not (update: foo)", "not (color-gamut: foo)",
        "not (dynamic-range: foo)", "not (device-posture: foo)", "(min-grid: 0)", "(max-grid: 0)", "(grid: 0.5)", "(grid: 0px)", "(color: 0.0)",
        "(color: 0px)", "(color: 0.5)", "(color: 1)", "(color: 1.0)", "(color-index: 0.0)", "(monochrome: 0.0)", "(monochrome: 0px)",
        "(max-monochrome: -1)", "(device-width: 100vw)", "(max-device-width: -1px)", "(0 < device-height < 1px)", "(0px < device-height)",
        "(device-aspect-ratio > 1/1)", "(device-aspect-ratio < 1/1)", "(device-aspect-ratio: foo)", "(device-aspect-ratio: -1/1)",
        "(min-horizontal-viewport-segments: 0)", "(horizontal-viewport-segments: 1.0)", "(horizontal-viewport-segments: 0)",
        "(horizontal-viewport-segments < 1)", "(horizontal-viewport-segments > 1)", "(-webkit-min-color: 0)", "(min-device-pixel-ratio: 1)",
        "(max-device-pixel-ratio: 1)", "(device-pixel-ratio: 1)", "not (overflow-block: scroll)", "not (overflow-inline: scroll)", "not (grid: 2)",
        "not (grid: -1)", "not (color: 1.5)", "not (color: 1.0)", "not (monochrome: 1.5)", "not (horizontal-viewport-segments: 2.0)",
        "not (device-width: foo)", "not (device-aspect-ratio: 1/1)", "not (device-aspect-ratio: foo)", "not (color-gamut)", "not (dynamic-range)",
        "not (update)", "not (display-mode)", "not (device-width)", "not (min-grid: 1)", "not (min-horizontal-viewport-segments: 1)",
        "(min-resolution)", "not (-webkit-min-device-pixel-ratio: 1)", "not (any-hover: hover) and (any-pointer: none)", "not ((hover: none))",
        "(display-mode: tabbed)", "(color: 0e0)", "(color: 0e1)", "(color: 0.)", "(color: .0)", "(min-device-width: 1px)", "(device-width: 320px)",
        "(device-width: 100px)", "(device-height: 100px)", "(min-device-height: 1px)", "(device-width > 0px)",
    ] {
        assert_eq!(with(query), (GREEN, GREEN), "Chrome: this does not hold: {query:?}");
    }
}

#[test]
fn a_media_query_in_parentheses_inside_one_another_is_read() {
    let with = |query: &str| sides(&format!("<style><![CDATA[rect{{fill:#00ff00}}@media {query} {{rect{{fill:#0000ff}}}}]]></style><rect {SQUARE}/>"));
    let nested = |depth: usize| format!("{}(prefers-color-scheme: dark){}", "(".repeat(depth - 1), ")".repeat(depth - 1));
    assert_eq!(with(&nested(64)), (GREEN, BLUE));
    // a hostile depth ends, on a sixteenth of the stack a worker has, in no
    // time: what is past 64 levels is not read
    for depth in [100_000, 1_000_000] {
        let deep = format!("<style><![CDATA[rect{{fill:#00ff00}}@media {} {{rect{{fill:#0000ff}}}}]]></style><rect {SQUARE}/>", nested(depth));
        let t = std::time::Instant::now();
        let drawn = std::thread::Builder::new().stack_size(1 << 20).spawn(move || colour(&deep)).unwrap().join().unwrap();
        assert_eq!(drawn, GREEN);
        eprintln!("a media query {depth} parentheses deep: {:?}", t.elapsed());
    }
    let unclosed = format!("<style>rect{{fill:#00ff00}}</style><style media=\"{}\">rect{{fill:#0000ff}}</style><rect {SQUARE}/>", "(".repeat(100_000));
    let drawn = std::thread::Builder::new().stack_size(1 << 20).spawn(move || colour(&unclosed)).unwrap().join().unwrap();
    assert_eq!(drawn, GREEN);
}

#[test]
fn a_brace_inside_brackets_in_an_at_rule_opens_a_block_there() {
    // CSS Syntax 3 consumes `[` and `{` as simple blocks, each closed by its
    // own mirror: a `{` inside `[ ]` opens a block that swallows what follows
    // up to its `}`, and so the rest of the sheet here. Chrome leaves `.b`
    // unapplied (`@media (prefers-color-scheme: dark)` is inside that block)
    let sheet = |at: &str| sides(&format!("<style><![CDATA[.b{{fill:#00ff00}}{at}]]></style><rect class=\"b\" {SQUARE}/>"));
    let dark = "@media (prefers-color-scheme: dark) {.b{fill:#0000ff}}";
    assert_eq!(sheet(&format!("@media [{{], (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, GREEN));
    assert_eq!(sheet(&format!("@media (foo: [{{]) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, GREEN));
    assert_eq!(sheet(&format!("@media ({{), (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, GREEN));
    // a closer that is not the mirror of the open block is a token inside it
    assert_eq!(sheet(&format!("@media [(], (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, GREEN));
    assert_eq!(sheet(&format!("@media ([)], (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, GREEN));
    // blocks that close themselves end where they end
    assert_eq!(sheet(&format!("@media [], (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, BLUE));
    assert_eq!(sheet(&format!("@media [{{}}], (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, BLUE));
    assert_eq!(sheet(&format!("@media ([]), (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, BLUE));
    assert_eq!(sheet(&format!("@media [(]), (min-width: 1px) {{.a{{fill:#ff0000}}}} {dark}")), (GREEN, GREEN));
    // a hostile prelude of blocks that never close costs a pass over it, on a thread with a small stack
    for open in ["[{", "([{", "{{{{", "((((((("] {
        let hostile = format!("<style><![CDATA[.b{{fill:#00ff00}}@media {} {{.b{{fill:#0000ff}}}}]]></style><rect class=\"b\" {SQUARE}/>", open.repeat(200_000));
        let t = std::time::Instant::now();
        // a picture, or the engine's message that it holds too much: never a panic or a wait
        let drawn = std::thread::Builder::new()
            .stack_size(1 << 20)
            .spawn(move || {
                let cancel = AtomicBool::new(false);
                let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
                render_svg(hostile.as_bytes(), 320, 100, ColorScheme::Dark, Duration::ZERO, &cx).map(|r| [r.data[(25 * 320 + 25) * 4], r.data[(25 * 320 + 25) * 4 + 1], r.data[(25 * 320 + 25) * 4 + 2]])
            })
            .unwrap()
            .join()
            .unwrap();
        if let Ok(rgb) = drawn {
            assert_eq!(rgb, GREEN, "{open}");
        }
        assert!(t.elapsed() < Duration::from_secs(5), "{open}: {:?}", t.elapsed());
    }
}

#[test]
fn the_media_of_a_style_element_is_asked_too() {
    // as the `media` attribute of an HTML `style`: an empty one is all media
    let with = |media: &str| sides(&format!("<style>rect{{fill:#00ff00}}</style><style media=\"{media}\">rect{{fill:#0000ff}}</style><rect {SQUARE}/>"));
    assert_eq!(with("(prefers-color-scheme: dark)"), (GREEN, BLUE));
    assert_eq!(with("screen and (prefers-color-scheme: light)"), (BLUE, GREEN));
    assert_eq!(with("print"), (GREEN, GREEN));
    assert_eq!(with("screen"), (BLUE, BLUE));
    assert_eq!(with(""), (BLUE, BLUE));
    assert_eq!(with("print, (min-width: 300px)"), (BLUE, BLUE));
}

/// `text` in base 64, for a `data:` URL.
fn base64(text: &str) -> String {
    const ABC: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in text.as_bytes().chunks(3) {
        let n = chunk.iter().enumerate().fold(0u32, |n, (i, &b)| n | (b as u32) << (16 - 8 * i));
        for i in 0..4 {
            out.push(if i <= chunk.len() { ABC[(n >> (18 - 6 * i) & 63) as usize] as char } else { '=' });
        }
    }
    out
}

#[test]
fn an_svg_picture_inside_an_svg_is_shown_in_the_same_scheme() {
    let inner = format!("<svg {NS} width=\"100\" height=\"100\"><style>rect{{fill:#00ff00}}@media (prefers-color-scheme: dark){{rect{{fill:#0000ff}}}}</style><rect width=\"100\" height=\"100\"/></svg>");
    let body = format!("<image width=\"50\" height=\"50\" href=\"data:image/svg+xml;base64,{}\"/>", base64(&inner));
    assert_eq!(sides(&body), (GREEN, BLUE));
    let adaptive = format!("<svg {NS} width=\"100\" height=\"100\" style=\"color-scheme:light dark\"><rect width=\"100\" height=\"100\" fill=\"light-dark(#00ff00, #0000ff)\"/></svg>");
    let body = format!("<image width=\"50\" height=\"50\" href=\"data:image/svg+xml;base64,{}\"/>", base64(&adaptive));
    assert_eq!(sides(&body), (GREEN, BLUE));
}

#[test]
fn system_colours_are_those_of_the_scheme_used() {
    // Chrome's system colours in a light and a dark used scheme
    let fill = |scheme: &str, colour: &str| sides(&format!("<g style=\"color-scheme:{scheme}\"><rect {SQUARE} fill=\"{colour}\"/></g>"));
    assert_eq!(fill("normal", "canvastext"), ([0, 0, 0], [0, 0, 0]));
    assert_eq!(fill("normal", "Canvas"), ([255, 255, 255], [255, 255, 255]));
    assert_eq!(fill("dark", "CanvasText"), ([255, 255, 255], [255, 255, 255]));
    assert_eq!(fill("dark", "canvas"), ([18, 18, 18], [18, 18, 18]));
    assert_eq!(fill("light dark", "canvas"), ([255, 255, 255], [18, 18, 18]));
    assert_eq!(fill("light dark", "LinkText"), ([0, 0, 238], [158, 158, 255]));
    assert_eq!(fill("light dark", "ButtonFace"), ([239, 239, 239], [107, 107, 107]));
    assert_eq!(fill("light dark", "Field"), ([255, 255, 255], [59, 59, 59]));
    assert_eq!(fill("light dark", "GrayText"), ([128, 128, 128], [128, 128, 128]));
    assert_eq!(fill("light dark", "Mark"), ([255, 255, 0], [255, 255, 0]));
    assert_eq!(fill("light dark", "AccentColor"), ([0, 117, 255], [0, 117, 255]));
    assert_eq!(fill("light dark", "WindowText"), ([0, 0, 0], [255, 255, 255]));
    // in a style sheet, in `stroke` and in the HTML of a `foreignObject` too
    let sheet = format!("<style>svg{{color-scheme:light dark}}rect{{fill:Canvas}}</style><rect {SQUARE}/>");
    assert_eq!(sides(&sheet), ([255, 255, 255], [18, 18, 18]));
    let stroke = format!("<g style=\"color-scheme:dark\"><rect {SQUARE} fill=\"none\" stroke=\"canvastext\" stroke-width=\"60\"/></g>");
    assert_eq!(sides(&stroke), ([255, 255, 255], [255, 255, 255]));
    let html = format!("<foreignObject width=\"100\" height=\"60\"><div {XHTML} style=\"color-scheme:dark;background:Canvas;color:CanvasText;height:60px\">x</div></foreignObject>");
    assert_eq!(sides(&html), ([18, 18, 18], [18, 18, 18]));
}

#[test]
fn media_features_a_picture_has_one_answer_for_are_read() {
    // what Chrome answers for an SVG in an `img`: nothing asks for less
    // motion, contrast or transparency, no colours are forced, no script
    // runs, and one CSS pixel is one pixel of the drawing
    let with = |query: &str| colour(&format!("<style><![CDATA[rect{{fill:#ff0000}}@media {query} {{rect{{fill:#00ff00}}}}]]></style><rect {SQUARE}/>"));
    for query in [
        "(prefers-reduced-motion: no-preference)",
        "(prefers-reduced-transparency: no-preference)",
        "(prefers-contrast: no-preference)",
        "(forced-colors: none)",
        "(scripting: none)",
        "(min-resolution: 1dppx)",
        "(resolution: 1dppx)",
        "(resolution: 1x)",
        "(resolution: 96dpi)",
        "(max-resolution: 1dppx)",
        "(min-resolution: 2.54dpcm)",
        "(resolution > 0.5dppx)",
        "(-webkit-min-device-pixel-ratio: 1)",
        "(-webkit-max-device-pixel-ratio: 1)",
        "not (prefers-reduced-motion)",
        "not (forced-colors)",
    ] {
        assert_eq!(with(query), GREEN, "{query}");
    }
    for query in [
        "(prefers-reduced-motion: reduce)",
        "(prefers-reduced-motion)",
        "(prefers-reduced-transparency: reduce)",
        "(prefers-contrast: more)",
        "(prefers-contrast: less)",
        "(prefers-contrast: custom)",
        "(prefers-contrast)",
        "(forced-colors: active)",
        "(forced-colors)",
        "(scripting: enabled)",
        "(scripting: initial-only)",
        "(scripting)",
        "(min-resolution: 2dppx)",
        "(resolution: 2x)",
        "(-webkit-device-pixel-ratio: 2)",
        "(prefers-reduced-motion: sometimes)",
    ] {
        assert_eq!(with(query), [255, 0, 0], "{query}");
    }
}

// ------------------------------------------------ values nothing can read

#[test]
fn a_declaration_nothing_can_read_is_dropped() {
    assert_eq!(colour(&format!("<rect {SQUARE} fill=\"#0000ff\" style=\"fill:notacolor\"/>")), [0, 0, 255]);
    let stroke = ("<rect x=\"33\" y=\"33\" width=\"60\" height=\"60\" fill=\"none\" stroke=\"#000\" stroke-width=\"20\" style=\"stroke-width:bogus\"/>").to_string();
    assert_eq!(colour(&stroke), [0, 0, 0]);
    let sheet = format!("<style>rect{{fill:notacolor}}</style><rect {SQUARE} fill=\"#0000ff\"/>");
    assert_eq!(colour(&sheet), [0, 0, 255]);
}

#[test]
fn an_attribute_nothing_can_read_is_not_there() {
    assert_eq!(colour(&format!("<g fill=\"#ff0000\"><rect {SQUARE} fill=\"notacolor\"/></g>")), [255, 0, 0]);
}

#[test]
fn what_comes_after_a_function_in_a_declaration_list_is_read() {
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"filter: drop-shadow(0 0 2px rgba(0, 0, 0, 0.5)); fill: #00ff00\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"1bad: x; fill: #00ff00\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"background: url('a;b.png') ; fill: #00ff00\"/>")), [0, 255, 0]);
    let sheet = format!("<style>rect{{1bad:x;stroke:none;fill:#00ff00}}</style><rect {SQUARE}/>");
    assert_eq!(colour(&sheet), [0, 255, 0]);
}

#[test]
fn the_font_shorthand_may_name_a_line_height() {
    same(
        "<text x=\"5\" y=\"40\" style=\"font:20px/1.2 monospace;fill:#aa0000\">label</text>",
        "<text x=\"5\" y=\"40\" font-size=\"20\" font-family=\"monospace\" fill=\"#aa0000\">label</text>",
    );
}

#[test]
fn the_words_every_property_takes_are_read() {
    assert_eq!(colour(&format!("<g fill=\"#ff0000\"><rect {SQUARE} fill=\"#0000ff\" style=\"fill:unset\"/></g>")), [255, 0, 0]);
    assert_eq!(colour(&format!("<g fill=\"#ff0000\"><rect {SQUARE} fill=\"#0000ff\" style=\"fill:revert\"/></g>")), [255, 0, 0]);
    assert_eq!(colour(&format!("<g fill=\"#ff0000\"><rect {SQUARE} style=\"fill:initial\"/></g>")), [0, 0, 0]);
}

#[test]
fn keywords_and_units_go_in_any_case() {
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"fill:currentcolor;color:#00ff00\"/>")), [0, 255, 0]);
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"fill:RED\"/>")), [255, 0, 0]);
    let wide = "<rect x=\"33\" y=\"33\" width=\"60\" height=\"60\" fill=\"none\" stroke=\"#000\" style=\"stroke-width:20PX\"/>";
    assert_eq!(colour(wide), [0, 0, 0]);
}

/// What real Chrome paints for each, read back from a canvas. Two of 255 is
/// what rounding can leave between the two.
#[test]
fn the_colour_functions_of_css_come_to_the_colours_of_a_browser() {
    for (value, want, alpha) in [
        ("rgb(0 128 0 / 50%)", [0, 128, 0], 128),
        ("hsl(120deg 100% 25%)", [0, 128, 0], 255),
        ("hwb(120 0% 50%)", [0, 128, 0], 255),
        ("oklch(0.7 0.2 150)", [0, 191, 84], 255),
        ("oklch(62.8% 0.25 29)", [252, 23, 18], 255),
        ("oklab(0.5 0.1 0.1)", [161, 66, 3], 255),
        ("lab(50% 40 59)", [191, 87, 2], 255),
        ("lch(50% 70 60)", [185, 92, 0], 255),
        ("color(srgb-linear 0.5 0.5 0.5)", [188, 188, 188], 255),
        ("color(display-p3 1 0 0)", [255, 0, 0], 255),
        ("color-mix(in srgb, red, blue)", [128, 0, 128], 255),
        ("color-mix(in srgb, red 25%, blue)", [64, 0, 191], 255),
        ("color-mix(in oklab, red, blue)", [140, 83, 162], 255),
        ("color-mix(in oklch, red, blue)", [186, 0, 194], 255),
        ("color-mix(in hsl, red, blue)", [255, 0, 255], 255),
        ("color-mix(in lab, red 30%, blue)", [156, 0, 183], 255),
        ("color-mix(in srgb, transparent, blue)", [0, 0, 255], 128),
    ] {
        let d = draw(&svg(&format!("<rect {SQUARE} style=\"fill:{value}\"/>")));
        let p = d.at(25, 25);
        for i in 0..3 {
            assert!((p[i] as i32 - want[i]).abs() <= 2, "{value}: {p:?} against {want:?}");
        }
        assert!((p[3] as i32 - alpha).abs() <= 2, "{value}: alpha {}", p[3]);
    }
}

#[test]
fn math_functions_come_to_a_length() {
    let box_ = |width: &str| format!("<rect x=\"33\" y=\"33\" width=\"60\" height=\"60\" fill=\"none\" stroke=\"#000\" style=\"stroke-width:{width}\"/>");
    assert_eq!(colour(&box_("calc(10px + 2 * 5px)")), [0, 0, 0]);
    assert_eq!(colour(&box_("min(40px, 20px)")), [0, 0, 0]);
    assert_eq!(colour(&box_("clamp(5px, 90px, 20px)")), [0, 0, 0]);
    assert_eq!(colour(&box_("calc(var(--w, 10px) * 2)")), [0, 0, 0]);
    same("<text x=\"5\" y=\"40\" style=\"font-size:calc(10px + 8px)\">label</text>", "<text x=\"5\" y=\"40\" font-size=\"18\">label</text>");
    same("<text x=\"5\" y=\"40\" style=\"font-size:calc(1.5em)\">label</text>", "<text x=\"5\" y=\"40\" font-size=\"24\">label</text>");
}

#[test]
fn the_accent_colours_are_only_for_presentation_attributes() {
    // Chrome takes AccentColor and AccentColorText in an attribute, and drops
    // them in author CSS, a style sheet or a `style` attribute: the
    // declaration is invalid and what the cascade had stays
    for (name, rgb) in [("AccentColor", [0, 117, 255]), ("accentcolortext", [255, 255, 255])] {
        for scheme in ["normal", "dark", "light dark"] {
            let fill = |attrs: &str, style: &str| sides(&format!("<g style=\"color-scheme:{scheme}\"><style>{style}</style><rect {SQUARE} {attrs}/></g>"));
            assert_eq!(fill(&format!("fill=\"{name}\""), ""), (rgb, rgb), "{name} as an attribute, {scheme}");
            // dropped: the green the attribute gives stays, or the black of the initial value
            assert_eq!(fill(&format!("fill=\"#00ff00\" style=\"fill:{name}\""), ""), (GREEN, GREEN), "{name} in style, {scheme}");
            assert_eq!(fill("fill=\"#00ff00\"", &format!("rect{{fill:{name}}}")), (GREEN, GREEN), "{name} in a sheet, {scheme}");
            assert_eq!(fill(&format!("style=\"fill:{name}\""), ""), ([0, 0, 0], [0, 0, 0]), "{name} in style alone, {scheme}");
            assert_eq!(fill("", &format!("rect{{fill:{name}}}")), ([0, 0, 0], [0, 0, 0]), "{name} in a sheet alone, {scheme}");
            // the other system colours are read there, in the scheme in use
            let text = match scheme {
                "normal" => ([0, 0, 0], [0, 0, 0]),
                "dark" => ([255, 255, 255], [255, 255, 255]),
                _ => ([0, 0, 0], [255, 255, 255]),
            };
            assert_eq!(fill("", "rect{fill:CanvasText}"), text, "CanvasText in a sheet, {scheme}");
        }
        // in the HTML of a `foreignObject` as well: no backdrop, and the colour stays the one it was
        let back = |style: &str| {
            let d = draw_at(&svg(&format!("<foreignObject width=\"100\" height=\"60\"><div {XHTML} style=\"color:#00ff00\"><div style=\"{style}\">x</div></div></foreignObject>")), 320, 100);
            d.at(60, 8)
        };
        assert_eq!(back(&format!("background:{name}")), [0, 0, 0, 0], "{name} as a background in HTML");
        assert_eq!(back(&format!("background-color:{name}")), [0, 0, 0, 0], "{name} as a background-color in HTML");
        // the colour declaration is dropped: the colour of the parent stays
        assert_eq!(back(&format!("color:{name};background:currentColor")), [0, 255, 0, 255], "{name} as a colour in HTML");
        let sheet = |css: &str| {
            let d = draw_at(&svg(&format!("<style>{css}</style><foreignObject width=\"100\" height=\"60\"><div {XHTML} style=\"color:#00ff00\"><div class=\"k\">x</div></div></foreignObject>")), 320, 100);
            d.at(60, 8)
        };
        assert_eq!(sheet(&format!(".k{{background:{name}}}")), [0, 0, 0, 0], "{name} as a background in a sheet in HTML");
        assert_eq!(sheet(&format!(".k{{color:{name};background:currentColor}}")), [0, 255, 0, 255], "{name} as a colour in a sheet in HTML");
        // and the other system colours work in HTML
        assert_eq!(sheet(".k{background:Mark}"), [255, 255, 0, 255]);
    }
}

#[test]
fn a_media_query_that_holds_is_read() {
    let with = |css: &str| colour(&format!("<style>rect{{fill:#ff0000}}{css}</style><rect {SQUARE}/>"));
    let green = "{rect{fill:#00ff00}}";
    for query in ["all", "screen", "only screen", "(prefers-color-scheme: light)", "screen and (prefers-color-scheme: light)", "print, screen", "not print"] {
        assert_eq!(with(&format!("@media {query} {green}")), [0, 255, 0], "{query}");
    }
    for query in ["print", "(prefers-color-scheme: dark)", "screen and (prefers-color-scheme: dark)", "not screen", "(min-width: 600px)"] {
        assert_eq!(with(&format!("@media {query} {green}")), [255, 0, 0], "{query}");
    }
    assert_eq!(with(&format!("@media all {{@media screen {green}}}")), [0, 255, 0]);
    // what follows the block is read in both cases
    assert_eq!(with(&format!("@media print {green}rect{{fill:#0000ff}}")), [0, 0, 255]);
    assert_eq!(with(&format!("@media screen {green}rect{{stroke:none}}")), [0, 255, 0]);
}

#[test]
fn a_media_query_of_a_size_asks_the_size_of_the_picture() {
    // an SVG in an `img` is its own viewport: here 320 x 100 CSS pixels
    let with = |css: &str| colour(&format!("<style><![CDATA[rect{{fill:#ff0000}}{css}]]></style><rect {SQUARE}/>"));
    let green = "{rect{fill:#00ff00}}";
    for query in [
        "(min-width: 300px)", "screen and (min-width: 1px)", "(max-width: 320px)", "(width: 320px)", "(min-height: 100px)",
        "(max-height: 6.25em)", "(min-width: 3in)", "(orientation: landscape)", "(width >= 320px)", "(300px < width)",
        "(200px < width <= 320px)", "(height < 101px)", "(width)", "not (max-width: 319px)", "(min-width: 0)",
        "(width >= 1vw)", "(min-width: 100vw)", "(max-height: 100vh)", "(min-height: 100vmin)", "(max-width: 100vmax)",
        // the aspect ratio is the width over the height: 16 / 5
        "(min-aspect-ratio: 1/1)", "(aspect-ratio: 16/5)", "(aspect-ratio: 32 / 10)", "(aspect-ratio: 3.2)", "(min-aspect-ratio: 3/1)",
        "(max-aspect-ratio: 4/1)", "(aspect-ratio > 3)", "(aspect-ratio >= 16/5)", "(3 < aspect-ratio < 4)", "(aspect-ratio)",
        // Chrome reads a number in pixels in a ratio as the number
        "(aspect-ratio: 16px/5)", "(min-aspect-ratio: 1px/1)",
    ] {
        assert_eq!(with(&format!("@media {query} {green}")), [0, 255, 0], "{query}");
    }
    for query in [
        "(min-width: 321px)", "(max-width: 300px)", "(width: 300px)", "(orientation: portrait)", "(width > 320px)",
        "(height >= 101px)", "(min-width: 600)", "not (min-width: 1px)",
        "(320px < width < 300px)", "(min-width: 101vw)", "(max-height: 99vh)", "(min-height: 101vmin)",
        "(max-aspect-ratio: 3/1)", "(aspect-ratio < 3)", "(aspect-ratio: 3/1)", "(aspect-ratio: 1/0)", "(aspect-ratio: 0/1)",
        "(min-aspect-ratio: 0/0)", "(aspect-ratio: -1/2)", "(min-aspect-ratio: -1/2)", "(aspect-ratio: 16/5px)", "(min-aspect-ratio: 1em/1)",
    ] {
        assert_eq!(with(&format!("@media {query} {green}")), [255, 0, 0], "{query}");
    }
    // a picture sized by its viewBox alone is drawn at that size, which its queries ask about
    let boxed = format!("<svg {NS} viewBox=\"0 0 400 300\"><style>rect{{fill:#ff0000}}@media (width: 400px) and (height: 300px){green}</style><rect {SQUARE}/></svg>");
    assert_eq!(draw(&boxed).at(25, 25), [0, 255, 0, 255]);
}

#[test]
fn what_a_media_block_holds_is_read_as_a_browser_reads_it() {
    // Chrome's answers: an empty list is all media, a query nothing can read
    // is false with `not` too, odd statements inside a block end where they
    // end, and a stray `}` takes the rule after it with it
    let with = |css: &str| colour(&format!("<style><![CDATA[rect{{fill:#ff0000}}{css}]]></style><rect {SQUARE}/>"));
    let green = "rect{fill:#00ff00}";
    for css in [
        format!("@media {{{green}}}"),
        format!("@media not screen and (prefers-color-scheme: dark) {{{green}}}"),
        format!("@media all{{;}}{green}"),
        format!("@media all{{@}}{green}"),
        format!("@media all{{#}}{green}"),
        format!("@media all{{,}}{green}"),
        format!("@media all{{{{}}}}{green}"),
        format!("@media all{{:}}{green}"),
        format!("@media all{{{green}"),
    ] {
        assert_eq!(with(&css), [0, 255, 0], "{css}");
    }
    for css in [format!("@media not (foo: bar) {{{green}}}"), format!("@media all{{}}}}{green}"), format!("@media only print {{{green}}}"), format!("@media tv {{{green}}}")] {
        assert_eq!(with(&css), [255, 0, 0], "{css}");
    }
}

#[test]
fn media_rules_nest_as_deep_as_a_style_sheet_goes() {
    // Chrome applies a rule inside 17 `@media` blocks, and deeper
    let nested = |depth: usize| format!("<style>rect{{fill:#ff0000}}{}rect{{fill:#00ff00}}{}</style><rect {SQUARE}/>", "@media all{".repeat(depth), "}".repeat(depth));
    assert_eq!(colour(&nested(17)), [0, 255, 0]);
    // as deep as the 10,000 rules a style sheet may have, on a thread with
    // a sixteenth of the stack a worker has (16 MiB): the stack is no limit
    let deep = nested(9_998);
    let drawn = std::thread::Builder::new().stack_size(1 << 20).spawn(move || colour(&deep)).unwrap().join().unwrap();
    assert_eq!(drawn, [0, 255, 0]);
}

#[test]
fn transparent_is_a_colour() {
    let d = draw(&svg(&format!("<rect {SQUARE} fill=\"transparent\" stroke=\"transparent\" stroke-width=\"3\"/>")));
    assert_eq!(d.at(25, 25)[3], 0);
    assert_eq!(d.at(0, 25)[3], 0);
}

#[test]
fn css_can_set_the_geometry_of_an_element() {
    assert_eq!(colour("<rect style=\"width:50px;height:50px\" fill=\"#00ff00\"/>"), [0, 255, 0]);
    assert_eq!(colour("<rect width=\"1\" height=\"1\" fill=\"#00ff00\" style=\"width:50px;height:50px\"/>"), [0, 255, 0]);
    assert_eq!(colour("<style>circle{cx:25px;cy:25px;r:20px}</style><circle fill=\"#00ff00\"/>"), [0, 255, 0]);
    let box_ = format!("<foreignObject style=\"width:200px;height:50px\"><div {XHTML}>label</div></foreignObject>");
    assert!(draw(&svg(&box_)).ink().is_some());
    // on the root it is for the page around the picture
    assert_eq!(size_of(&format!("<svg {NS} width=\"20\" height=\"10\" style=\"width:100%;height:auto\"/>")), (20, 10));
    // a value it cannot use leaves the attribute
    assert_eq!(colour(&format!("<rect {SQUARE} style=\"width:auto\" fill=\"#00ff00\"/>")), [0, 255, 0]);
}

#[test]
fn white_space_pre_keeps_runs_of_spaces() {
    same("<text x=\"5\" y=\"40\" style=\"white-space:pre\">a    b  c</text>", "<text x=\"5\" y=\"40\" xml:space=\"preserve\">a    b  c</text>");
    same("<g style=\"white-space:pre-wrap\"><text x=\"5\" y=\"40\">a    b</text></g>", "<text x=\"5\" y=\"40\" xml:space=\"preserve\">a    b</text>");
    // the property goes before the attribute, and `normal` collapses
    same("<text x=\"5\" y=\"40\" xml:space=\"preserve\" style=\"white-space:normal\">a    b</text>", "<text x=\"5\" y=\"40\">a b</text>");
}

#[test]
fn the_background_shorthand_paints_the_root() {
    let root = |style: &str| draw(&format!("<svg {NS} width=\"20\" height=\"20\" style=\"{style}\"><rect width=\"1\" height=\"1\"/></svg>")).at(10, 10);
    assert_eq!(root("background:#ffdd00"), [0xff, 0xdd, 0, 255]);
    assert_eq!(root("background: rgb(200, 255, 200)"), [200, 255, 200, 255]);
    assert_eq!(root("background: url(x.png) no-repeat #102030"), [0x10, 0x20, 0x30, 255]);
    assert_eq!(root("background-color: var(--bg, #405060)"), [0x40, 0x50, 0x60, 255]);
    assert_eq!(root("background: url(x.png)")[3], 0, "no colour in it");
    assert_eq!(root("background: #000; background: none")[3], 0, "the later one sets all of it");
}

// ---------------------------------------------------------- the size of it

#[test]
fn a_picture_with_no_size_is_300_by_150_and_clipped() {
    let rect = "<rect width=\"400\" height=\"200\" fill=\"#cc3333\"/>";
    for (root, want) in [
        ("", (300, 150)),
        ("width=\"100%\" height=\"100%\"", (300, 150)),
        ("width=\"50%\"", (300, 150)),
        ("width=\"200\"", (200, 150)),
        ("height=\"50\"", (300, 50)),
    ] {
        assert_eq!(size_of(&format!("<svg {NS} {root}>{rect}</svg>")), want, "{root}");
    }
    let d = draw(&format!("<svg {NS}><rect x=\"280\" width=\"100\" height=\"100\" fill=\"#cc3333\"/></svg>"));
    assert_eq!((d.w, d.h), (300, 150));
    assert_eq!(d.at(299, 50)[3], 255);
}

#[test]
fn a_view_box_still_gives_the_size() {
    assert_eq!(size_of(&format!("<svg {NS} viewBox=\"0 0 400 200\"/>")), (400, 200));
    assert_eq!(size_of(&format!("<svg {NS} width=\"100\" viewBox=\"0 0 400 200\"/>")), (100, 50));
    assert_eq!(size_of(&format!("<svg {NS} width=\"100%\" viewBox=\"0 0 400 200\"/>")), (400, 200));
}

// ---------------------------------------------------------- foreignObject

/// HTML in a box of `w` x `h` at (10, 10).
fn html(w: u32, h: u32, inner: &str) -> Drawn {
    draw(&svg(&format!("<foreignObject x=\"10\" y=\"10\" width=\"{w}\" height=\"{h}\"><div {XHTML}>{inner}</div></foreignObject>")))
}

#[test]
fn every_label_of_a_mermaid_flowchart_is_drawn() {
    let p = format!("{}/../../tests/fixtures/images/mermaid_flowchart.svg", env!("CARGO_MANIFEST_DIR"));
    let src = std::fs::read_to_string(&p).unwrap_or_else(|e| panic!("{p}: {e}"));
    let d = draw(&src);
    assert_eq!((d.w, d.h), (197, 174));

    // the two nodes are of one colour inside, but for their labels in #333
    for (what, top, bottom) in [("Load the dataset", 12, 58), ("Train the model", 116, 162)] {
        let dark = (40..157).flat_map(|x| (top..bottom).map(move |y| (x, y))).filter(|&(x, y)| {
            let p = d.at(x, y);
            p[3] == 255 && p[0] < 120
        });
        let xs: Vec<usize> = dark.map(|c| c.0).collect();
        assert!(xs.len() > 150, "{what}: {} dark pixels", xs.len());
        let (l, r) = (*xs.iter().min().unwrap(), *xs.iter().max().unwrap());
        // centred on the node, whose middle is x = 98.5
        assert!((l as i32 + r as i32 - 197).abs() <= 8, "{what}: from {l} to {r}");
    }
    assert!(d.has([0x33, 0x33, 0x33]), "the labels are in the colour the style sheet gives them");
}

#[test]
fn css_gives_html_its_font_and_its_colour() {
    let d = html(280, 60, "<div style=\"color:#cc0000;font:bold 20px monospace\">label</div>");
    assert!(d.has([0xcc, 0, 0]));
    let plain = draw(&svg("<text x=\"10\" y=\"40\" font-size=\"20\" font-family=\"monospace\" font-weight=\"700\" fill=\"#cc0000\">label</text>"));
    let (a, b) = (d.ink().unwrap(), plain.ink().unwrap());
    assert_eq!((a.2 - a.0, a.3 - a.1), (b.2 - b.0, b.3 - b.1), "the same text in the same font has the same size");

    // a style sheet reaches HTML, by element, by class and through the SVG around it
    let sheet = "<style>.a span{color:#00aa00} p.b{color:#0000aa;margin:0}</style>";
    let body = format!("<g class=\"a\"><foreignObject width=\"200\" height=\"60\"><div {XHTML}><span>x</span><p class=\"b\">y</p></div></foreignObject></g>");
    let d = draw(&svg(&format!("{sheet}{body}")));
    assert!(d.has([0, 0xaa, 0]) && d.has([0, 0, 0xaa]));
}

#[test]
fn html_inherits_from_the_svg_around_it() {
    let at = |font: &str| draw(&svg(&format!("<g {font}><foreignObject width=\"300\" height=\"80\"><div {XHTML}>label</div></foreignObject></g>")));
    let (small, big) = (at("font-size=\"12\""), at("font-size=\"36\""));
    let (a, b) = (small.ink().unwrap(), big.ink().unwrap());
    assert!(b.2 - b.0 >= (a.2 - a.0) * 5 / 2, "{a:?} {b:?}");
    assert!(at("color=\"#00aa00\"").has([0, 0xaa, 0]));
    // the paint of SVG is not the colour of HTML
    assert!(at("fill=\"#00aa00\"").has([0, 0, 0]));
}

#[test]
fn text_align_places_the_lines() {
    let mid = |align: &str| {
        let d = html(300, 40, &format!("<div style=\"text-align:{align}\">label</div>"));
        let b = d.ink().unwrap();
        (b.0, b.2)
    };
    let (left, center, right) = (mid("left"), mid("center"), mid("right"));
    assert!(left.0 <= 12, "{left:?}");
    assert!((center.0 + center.1).abs_diff(320) <= 4, "{center:?}");
    assert!(right.1 >= 306, "{right:?}");
    assert_eq!(mid("start"), left);
    assert_eq!(mid("end"), right);
    // it comes down from the SVG around it too
    let up = draw(&svg(&format!("<style>g{{text-align:right}}</style><g><foreignObject width=\"300\" height=\"40\"><div {XHTML}>label</div></foreignObject></g>")));
    assert!(up.ink().unwrap().2 >= 296);
}

#[test]
fn line_breaks_and_blocks_are_lines() {
    assert_eq!(html(280, 80, "one<br/>two").lines(), 2);
    assert_eq!(html(280, 80, "<div>one</div><div>two</div>").lines(), 2);
    assert_eq!(html(280, 80, "<p style=\"margin:0\">one</p><p style=\"margin:0\">two</p><p style=\"margin:0\">three</p>").lines(), 3);
    assert_eq!(html(280, 80, "one two").lines(), 1);
    // a break at the end of a block opens no line, two breaks leave a blank one
    let one = html(280, 80, "<div>one<br/></div><div>two</div>").ink().unwrap();
    let two = html(280, 80, "<div>one</div><div>two</div>").ink().unwrap();
    assert_eq!(one, two);
    let blank = html(280, 80, "one<br/><br/>two").ink().unwrap();
    assert!(blank.3 > two.3, "{blank:?} {two:?}");
}

#[test]
fn long_text_wraps_at_the_width_of_the_box() {
    let text = "the quick brown fox jumps over the lazy dog again and again";
    let d = html(100, 80, text);
    assert!(d.lines() >= 3, "{} lines", d.lines());
    assert!(d.ink().unwrap().2 <= 110);

    // Mermaid sets this on a label past its width
    let style = "display: table; white-space: break-spaces; line-height: 1.5; max-width: 200px; text-align: center; width: 200px;";
    let d = html(200, 80, &format!("<span><p style=\"margin:0\">{text}</p></span>").replace("<span>", &format!("<span style=\"{style}\">")));
    assert!(d.lines() >= 2);

    // and this one on a label that fits: it does not wrap, whatever the box
    let d = html(280, 24, &format!("<div style=\"white-space:nowrap\">{text}</div>"));
    assert_eq!(d.lines(), 1);

    // a word that does not fit overflows, unless it may break
    let word = "unbreakablewordthatgoesonandon";
    assert_eq!(html(280, 80, &format!("<div style=\"width:40px\">{word}</div>")).lines(), 1);
    assert!(html(280, 80, &format!("<div style=\"width:40px;overflow-wrap:anywhere\">{word}</div>")).lines() >= 2);
}

#[test]
fn white_space_of_html_is_read() {
    let spaced = html(280, 40, "<div style=\"white-space:pre\">a      b</div>").ink().unwrap();
    let plain = html(280, 40, "<div>a      b</div>").ink().unwrap();
    assert!(spaced.2 > plain.2, "{spaced:?} {plain:?}");
    assert_eq!(html(280, 80, "<div style=\"white-space:pre\">a\nb</div>").lines(), 2);
    assert_eq!(html(280, 80, "<div style=\"white-space:pre-line\">a\nb</div>").lines(), 2);
    assert_eq!(html(280, 80, "<div>a\nb</div>").lines(), 1);
    assert_eq!(html(280, 80, "\n   <div>a</div>\n   <div>b</div>\n").lines(), 2);
}

#[test]
fn what_css_hides_is_not_drawn() {
    assert_eq!(html(280, 80, "<div style=\"display:none\">x</div>").ink(), None);
    assert_eq!(html(280, 80, "<div hidden=\"\">x</div>").ink(), None);
    assert_eq!(html(280, 80, "<script>x</script><style>p{}</style>").ink(), None);
    assert_eq!(html(280, 80, "<div style=\"visibility:hidden\">x</div>").ink(), None);
    assert!(html(280, 80, "<div style=\"visibility:hidden\"><span style=\"visibility:visible\">x</span></div>").ink().is_some());
}

#[test]
fn a_box_with_no_area_draws_nothing() {
    let no_size = format!("<foreignObject><div {XHTML}>label</div></foreignObject><rect {SQUARE} fill-opacity=\"0\"/>");
    assert_eq!(draw(&svg(&no_size)).ink(), None);
    let no_width = format!("<foreignObject width=\"0\" height=\"50\"><div {XHTML}>label</div></foreignObject><rect {SQUARE} fill-opacity=\"0\"/>");
    assert_eq!(draw(&svg(&no_width)).ink(), None);
}

#[test]
fn the_box_clips_what_goes_past_it_unless_it_says_otherwise() {
    let long = "<div style=\"white-space:nowrap\">a long line that goes past the box</div>";
    let clipped = html(60, 24, long).ink().unwrap();
    assert!(clipped.2 <= 70, "{clipped:?}");
    let body = format!("<foreignObject x=\"10\" y=\"10\" width=\"60\" height=\"24\" style=\"overflow:visible\"><div {XHTML}>{long}</div></foreignObject>");
    let open = draw(&svg(&body)).ink().unwrap();
    assert!(open.2 > 100, "{open:?}");
}

#[test]
fn a_switch_takes_the_html_as_a_browser_does() {
    // what draw.io writes: the text after it is the label cut short
    let html = format!("<foreignObject width=\"280\" height=\"60\" requiredFeatures=\"http://www.w3.org/TR/SVG11/feature#Extensibility\"><div {XHTML} style=\"font-size:18px\">the whole of a long label</div></foreignObject>");
    let text = "<text x=\"10\" y=\"30\" font-size=\"18\">the whole...</text>";
    let whole = draw(&svg(&format!("<switch>{html}{text}</switch>"))).ink().unwrap();
    let cut = draw(&svg(text)).ink().unwrap();
    assert!(whole.2 > cut.2 + 40, "{whole:?} {cut:?}");
    // the same with the group draw.io puts around all of a page
    let group = format!("<switch><g requiredFeatures=\"http://www.w3.org/TR/SVG11/feature#Extensibility\">{html}</g><text y=\"30\">Text is not SVG</text></switch>");
    assert_eq!(draw(&svg(&group)).ink().unwrap(), whole);
    // a condition that does not hold goes on to what follows
    let other = format!("<switch><foreignObject width=\"280\" height=\"60\" systemLanguage=\"xx\"><div {XHTML}>no</div></foreignObject>{text}</switch>");
    same(&other, text);
}

#[test]
fn a_switch_takes_a_foreign_object_that_needs_html_or_mathml() {
    // the MDN example: the HTML when the viewer has it, else the text after it
    let fo = |ext: &str| format!("<switch><foreignObject width=\"280\" height=\"60\" requiredExtensions=\"{ext}\"><div {XHTML} style=\"width:50px;height:50px;background:#0000ff\"></div></foreignObject><rect {SQUARE} fill=\"#00ff00\"/></switch>");
    for ext in ["http://www.w3.org/1999/xhtml", "http://www.w3.org/1998/Math/MathML", " http://www.w3.org/1999/xhtml\thttp://www.w3.org/1998/Math/MathML "] {
        assert_eq!(colour(&fo(ext)), [0, 0, 255], "{ext:?}");
    }
    // a namespace no viewer here draws, or none at all, goes on to what follows
    for ext in ["http://ns.adobe.com/AdobeIllustrator/10.0/", "http://www.w3.org/1999/xhtml http://example.com/x", "", "  "] {
        assert_eq!(colour(&fo(ext)), [0, 255, 0], "{ext:?}");
    }
    // outside a switch an element that needs what is not here is not drawn
    assert_eq!(colour(&format!("<rect {SQUARE} fill=\"#00ff00\"/><rect {SQUARE} fill=\"#0000ff\" requiredExtensions=\"http://example.com/x\"/>")), [0, 255, 0]);
}

#[test]
fn a_use_draws_no_foreign_object() {
    let body = format!("<defs><g id=\"g\"><foreignObject width=\"280\" height=\"60\"><div {XHTML}>label</div></foreignObject></g></defs><use href=\"#g\"/><rect {SQUARE} fill-opacity=\"0\"/>");
    assert_eq!(draw(&svg(&body)).ink(), None);
}

#[test]
fn a_source_with_no_text_element_still_gets_fonts() {
    // no word `text` in the whole file, and the HTML is the only text
    let src = format!("<svg {NS} width=\"100\" height=\"40\"><foreignObject width=\"100\" height=\"40\"><div {XHTML}>label</div></foreignObject></svg>");
    assert!(!src.contains("text"));
    assert!(draw(&src).ink().is_some());
}

#[test]
fn the_backgrounds_of_html_are_drawn() {
    // a block fills its width, what shrinks to its text does not
    let d = html(200, 40, "<div style=\"background:#00ff00\">x</div>");
    assert_eq!(d.at(190, 15), [0, 255, 0, 255]);
    let d = html(200, 40, "<div style=\"background-color:#00ff00;display:table-cell\">x</div>");
    assert_eq!(d.at(190, 15)[3], 0);
    assert_eq!(d.at(11, 15)[3], 255);
    let d = html(200, 40, "<span style=\"background:#00ff00\">xxxx</span>");
    assert!(d.has([0, 255, 0]));
    assert_eq!(d.at(190, 15)[3], 0);
    // an edge label of Mermaid hides the arrow under it
    let label = format!("<path d=\"M0 25H200\" stroke=\"#000\" stroke-width=\"4\"/><foreignObject x=\"50\" y=\"13\" width=\"100\" height=\"24\"><div {XHTML} style=\"display: table-cell; line-height: 1.5\"><span><p style=\"margin:0;background-color:#e8e8e8\">xxxxxxxxxxxx</p></span></div></foreignObject>");
    let d = draw(&svg(&label));
    assert_eq!(d.at(10, 25), [0, 0, 0, 255]);
    assert!(d.has([0xe8, 0xe8, 0xe8]));
}

#[test]
fn a_shrunk_cell_lays_out_what_it_holds_at_its_own_width() {
    // a Mermaid edge label whose box was measured in a wider face than the
    // one that draws it (an SVG made on another machine): the grey of its
    // `p` ends with the text, as in Chrome, however wide the box
    let p = format!("{}/../../tests/fixtures/images/mermaid_flowchart.svg", env!("CARGO_MANIFEST_DIR"));
    let src = std::fs::read_to_string(&p).unwrap_or_else(|e| panic!("{p}: {e}"));
    let style = &src[src.find("<style>").unwrap()..src.find("</style>").unwrap() + 8];
    let label = |w: usize| {
        format!(
            "<svg {NS} id=\"my-svg\" width=\"400\" height=\"40\">{style}<g class=\"edgeLabels\"><g class=\"edgeLabel\"><g class=\"label\" transform=\"translate(10, 8)\">\
             <foreignObject height=\"24\" width=\"{w}\"><div style=\"display: table-cell; white-space: nowrap; line-height: 1.5; max-width: 200px; text-align: center;\" class=\"labelBkg\" {XHTML}>\
             <span class=\"edgeLabel\"><p>processed data</p></span></div></foreignObject></g></g></g></svg>"
        )
    };
    // the text's ink, and the grey past it
    let measure = |w: usize| {
        let d = draw(&label(w));
        let text: Vec<usize> = d.inked().filter(|&(x, y)| d.at(x, y)[0] < 0x80).map(|c| c.0).collect();
        assert!(text.len() > 100, "the label is drawn at {w}");
        let right = *text.iter().max().unwrap();
        let grey = d.inked().filter(|&(x, y)| d.at(x, y)[0] > 0xd0).map(|c| c.0).collect::<Vec<_>>();
        assert!(grey.iter().any(|&x| x < right), "the grey is drawn at {w}");
        (right, grey.into_iter().filter(|&x| x > right + 2).count())
    };
    let (right, past) = measure(190);
    assert_eq!(past, 0, "the grey goes past the text in a box of 190");
    // a box 20 px wider than the text, as the face that measured it gave
    let (_, past) = measure(right - 10 + 20);
    assert_eq!(past, 0, "the grey goes past the text in a box 20 px wider than it");

    // what is inside takes its paddings and margins along: the text stays on
    // one line, and the blue of the `p` goes 10 px past it, as in Chrome
    let padded = html(280, 60, "<div style=\"display:table-cell;background:#00ff00\"><p style=\"margin:0 4px 0 0;padding:0 10px;background:#0000ff\">label text</p></div>");
    assert_eq!(padded.lines(), 1, "the label is one line");
    let ink = |rgb: [u8; 3]| padded.inked().filter(|&(x, y)| padded.at(x, y)[..3] == rgb).map(|c| c.0).max().unwrap();
    let text = padded.inked().filter(|&(x, y)| padded.at(x, y)[..3].iter().all(|&c| c < 0x80)).map(|c| c.0).max().unwrap();
    let (blue, green) = (ink([0, 0, 255]), ink([0, 255, 0]));
    assert!((text as i32 + 10 - blue as i32).abs() <= 2, "the blue ends at {blue}, the text at {text}");
    assert_eq!(green, blue + 4, "the green ends past the margin of the p");
    // and a block of its own width makes the cell that wide
    let fixed = html(280, 60, "<div style=\"display:table-cell;background:#00ff00\"><div style=\"width:150px\">x</div></div>");
    assert_eq!((fixed.at(10 + 149, 12), fixed.at(10 + 151, 12)[3]), ([0, 255, 0, 255], 0));

    // a cell whose text is wider than its room takes all of it, as in Chrome,
    // though each line it wraps into is narrower
    let d = html(100, 60, "<div style=\"display:table-cell;background:#00ff00\">xxxxxxxx xxxxxxxx</div>");
    assert_eq!(d.at(10 + 97, 12), [0, 255, 0, 255]);
    assert_eq!(d.at(10 + 103, 12)[3], 0);
}

#[test]
fn a_measured_cell_lays_out_as_if_nothing_had_been_measured() {
    // a cell is measured by laying out what it holds on trial; what the trial
    // leaves behind is taken back, so a cell of a width it is given draws its
    // text where a cell that shrinks to the same text does
    let ink_rows = |d: &Drawn| (0..d.h).filter(|&y| (0..d.w).any(|x| d.at(x, y)[3] == 255 && d.at(x, y)[..3].iter().all(|&c| c < 0x80))).collect::<Vec<_>>();
    let top = |inner: &str| ink_rows(&html(300, 90, inner))[0];
    // the margin under the trial's last block is not waiting above the first line
    // (a cell that names its `width` and its `max-width` is laid out with no trial at all)
    let shrunk = top("<div style=\"display:table-cell;background:#00ff00\"><b>Title</b><p style=\"background:#0000ff;color:#fff\">text under it</p></div>");
    let given = top("<div style=\"display:table-cell;width:200px;max-width:200px;background:#00ff00\"><b>Title</b><p style=\"background:#0000ff;color:#fff\">text under it</p></div>");
    assert_eq!(shrunk, given, "the title is drawn at the top of its cell");

    // what the text before a nested cell reached counts, so the line stays one line
    let d = html(300, 90, "<div style=\"display:table-cell;background:#00ff00\">a much longer first line<div style=\"display:table-cell;background:#0000ff;color:#fff\">x</div></div>");
    let rows = ink_rows(&d);
    assert!(rows.last().unwrap() - rows[0] < 24, "the first line wraps: {rows:?}");
    let text_right = (0..d.w).filter(|&x| rows.iter().any(|&y| d.at(x, y)[..3].iter().all(|&c| c < 0x80) && d.at(x, y)[3] == 255)).max().unwrap();
    assert!(d.at(text_right, 10) == [0, 255, 0, 255], "the cell is as wide as the line");

    // the items of a list in a cell are counted once
    let list = |cell: &str| html(300, 90, &format!("<ol style=\"margin:0\"><div style=\"display:table-cell;{cell}\"><li>a</li></div><li>b</li></ol>"));
    let (shrunk, given) = (list(""), list("width:200px;max-width:200px"));
    assert!(shrunk.ink().is_some());
    assert!(shrunk.px == given.px, "the items are numbered as they are without a measure");
}

#[test]
fn a_block_of_a_bounded_width_counts_that_width_in_its_cell() {
    // what a block brings to the width of the cell around it is what it
    // holds, but no more than its `max-width`, and all of a `width` it names;
    // a percentage of the cell's own width is no width while the cell is
    // measured, as in Chrome
    let green_right = |inner: &str| {
        let d = html(300, 90, inner);
        (0..d.w).filter(|&x| d.at(x, 10) == [0, 255, 0, 255]).max().unwrap()
    };
    let words = "aaa bbb ccc ddd eee fff";
    assert_eq!(green_right(&format!("<div style=\"display:table-cell;background:#00ff00\"><p style=\"margin:0;max-width:100px\">{words}</p></div>")), 10 + 99);
    assert_eq!(green_right(&format!("<div style=\"display:table-cell;background:#00ff00;padding:2px\"><div style=\"display:table-cell;max-width:100px\">{words}</div></div>")), 10 + 103);
    assert_eq!(green_right(&format!("<div style=\"display:table-cell;background:#00ff00\"><p style=\"margin:0;width:120px\">{words}</p></div>")), 10 + 119);
    // an empty block brings its paddings
    assert_eq!(green_right("<div style=\"display:table-cell;background:#00ff00\">x<div style=\"padding:0 60px;height:10px\"></div></div>"), 10 + 119);
    // and its margins, in a cell that a `max-width` caps (which is not as wide as its narrowest content)
    assert_eq!(green_right("<div style=\"display:table-cell;max-width:300px;background:#00ff00\">x<div style=\"padding:0 60px;height:10px\"></div></div>"), 10 + 119);
    assert_eq!(green_right("<div style=\"display:table-cell;max-width:300px;background:#00ff00\">x<div style=\"margin:0 40px;height:10px\"></div></div>"), 10 + 79);
    // `width: 50%` takes half of the cell, which is as wide as the line after it
    let line = green_right("<div style=\"display:table-cell;background:#00ff00\">a short line</div>");
    let half = green_right("<div style=\"display:table-cell;background:#00ff00\"><div style=\"width:50%\">half</div>a short line</div>");
    assert_eq!(half, line);
}

#[test]
fn a_table_is_at_least_as_wide_as_its_longest_word() {
    // Mermaid writes a wrapped label as a table of `width: 200px; max-width:
    // 200px`; a word that is wider than that makes the table as wide as the
    // word (CSS 2.1, 17.5.2: a table is at least as wide as its min-content),
    // and the lines centre in the table, in Chrome too
    let style = mermaid_style();
    // the advance of the long word alone, in whatever face this machine draws
    let word = "preprocess_customer_transactions()";
    let one = format!("<svg {NS} id=\"my-svg\" width=\"600\" height=\"60\">{style}<g class=\"label\"><foreignObject width=\"600\" height=\"40\"><div style=\"display: table-cell; white-space: nowrap; line-height: 1.5;\" {XHTML}><span class=\"nodeLabel\"><p>{word}</p></span></div></foreignObject></g></svg>");
    let (l, r) = draw(&one).bands()[0];
    let long = r + 4; // the table is as wide as the word (its ink plus side bearings)
    assert!(long > 210, "the word is wider than the 200 px Mermaid wraps at: {}", r - l);
    // Mermaid's wrapped label, its foreignObject as wide as the table Chrome lays out
    let label = format!("<svg {NS} id=\"my-svg\" width=\"{long}\" height=\"100\">{style}<g class=\"label\"><foreignObject width=\"{long}\" height=\"90\"><div style=\"display: table; white-space: break-spaces; line-height: 1.5; max-width: 200px; text-align: center; width: 200px;\" {XHTML}><span class=\"nodeLabel\"><p>run {word} then aggregate</p></span></div></foreignObject></g></svg>");
    let d = draw(&label);
    let lines = d.bands();
    assert_eq!(lines.len(), 3, "{lines:?}");
    let centre = |(a, b): (usize, usize)| (a + b) as f32 / 2.0;
    // the short lines are centred in the table, which is as wide as the long word
    assert!((centre(lines[0]) - long as f32 / 2.0).abs() < 4.0, "\"run\" is centred in 200 px, not in the {long} px table: {lines:?}");
    assert!((centre(lines[2]) - long as f32 / 2.0).abs() < 4.0, "{lines:?}");
    // and in a table that is as wide as the word, not wider
    assert!(lines[1].1 + 6 >= long && lines[1].1 < long + 2, "the long word ends where the table does: {lines:?}");
}

#[test]
fn a_table_covers_the_longest_word_it_holds() {
    // as the backdrop of a table: what `width` and `max-width` say is a
    // minimum and a maximum that stop where a word cannot be broken
    let word = "averyveryverylongunbreakableword";
    let drawn = |style: &str, text: &str| {
        let d = html(300, 60, &format!("<div style=\"{style};background:#00ff00\">{text}</div>"));
        let green = (0..d.w).filter(|&x| d.at(x, 12) == [0, 255, 0, 255]).max().unwrap();
        let ink = d.inked().filter(|&(x, y)| d.at(x, y)[..3].iter().all(|&c| c < 0x80)).map(|c| c.0).max().unwrap();
        (green, ink)
    };
    let (green, ink) = drawn("display:table;width:100px", &format!("{word} and more"));
    assert!(ink > 10 + 110, "the word is wider than the table: {ink}");
    assert!(green >= ink && green <= ink + 6, "the backdrop covers the word: green to {green}, text to {ink}");
    // `max-width` never takes a table below its longest word
    for style in ["display:table;max-width:50px", "display:table;width:30px;max-width:50px", "display:inline-table;width:100px"] {
        let (green, ink) = drawn(style, &format!("{word} and more"));
        assert!(green >= ink && green <= ink + 6, "{style}: green to {green}, text to {ink}");
    }
    for style in ["display:table;width:100px;max-width:100px", "display:table-cell;width:100px"] {
        let (green, ink) = drawn(style, &format!("{word} and more"));
        assert!(green >= ink && green <= ink + 6, "{style}: green to {green}, text to {ink}");
    }
    // a cell with no width is as wide as its text (or the room it has, which a wide face fills)
    let (green, ink) = drawn("display:table-cell;width:auto", &format!("{word} and more"));
    assert!(green >= ink, "display:table-cell;width:auto: green to {green}, text to {ink}");
    // a cell is capped by its `max-width`, which a table's is not
    for style in ["display:table-cell;max-width:100px", "display:table-cell;width:100px;max-width:100px", "display:table-cell;width:300px;max-width:100px"] {
        assert_eq!(drawn(style, &format!("{word} and more")).0, 10 + 99, "{style}");
    }
    // `overflow-wrap: break-word` breaks a word only when nothing else does, and
    // takes no break into the narrowest a table can be; `anywhere` and `word-break` do
    let (green, ink) = drawn("display:table;width:100px;overflow-wrap:break-word", &format!("{word} and more"));
    assert!(green >= ink && green <= ink + 6, "break-word: green to {green}, text to {ink}");
    assert!(ink > 10 + 150, "break-word leaves the word whole: text to {ink}");
    for style in ["overflow-wrap:anywhere", "word-break:break-all", "word-break:break-word"] {
        assert_eq!(drawn(&format!("display:table;width:100px;{style}"), &format!("{word} and more")).0, 10 + 99, "{style}");
    }
    // a table whose words all fit is as wide as it says, and `max-width` caps it
    assert_eq!(drawn("display:table;width:200px", "a b c").0, 10 + 199);
    assert_eq!(drawn("display:table;max-width:60px", "aaa bbb ccc ddd eee fff ggg").0, 10 + 59);
    // text that cannot break (`nowrap`, `pre`) has its whole line as its longest word
    for space in ["nowrap", "pre"] {
        let (green, ink) = drawn(&format!("display:table;width:100px;white-space:{space}"), "text that has no place to wrap at all");
        assert!(green >= ink && green <= ink + 6, "{space}: green to {green}, text to {ink}");
    }
    // the blank that ends a line hangs, and is no part of the narrowest a table can be,
    // unless `break-spaces` keeps it
    for space in ["normal", "pre-wrap"] {
        let (green, ink) = drawn(&format!("display:table;width:10px;white-space:{space}"), "aaa bbb ccc");
        assert!(green >= ink && green <= ink + 2, "{space}: green to {green}, text to {ink}");
    }
    let (green, ink) = drawn("display:table;width:10px;white-space:break-spaces", "aaa bbb ccc");
    assert!(green >= ink + 3, "break-spaces keeps the blank: green to {green}, text to {ink}");
    // a hyphen is a place to break: the longest piece is the word
    let (green, ink) = drawn("display:table;width:20px", "well-known");
    assert!(green >= ink && green < 10 + 60, "{green} {ink}");
    // a table in a cell: the cell is as wide as the table
    let d = html(300, 90, &format!("<div style=\"display:table-cell;background:#0000ff\"><div style=\"display:table;width:100px;background:#00ff00\">{word} and more</div></div>"));
    let ink = d.inked().filter(|&(x, y)| d.at(x, y)[..3].iter().all(|&c| c < 0x80) || d.at(x, y) == [0, 0, 0, 255]).map(|c| c.0).max().unwrap();
    let blue = (0..d.w).filter(|&x| d.at(x, 12)[..3] == [0, 255, 0] || d.at(x, 12)[..3] == [0, 0, 255]).max().unwrap();
    assert!(blue >= ink, "the cell and the table cover the word: to {blue}, text to {ink}");
}

#[test]
fn what_a_table_holds_brings_its_width_to_the_narrowest_it_can_be() {
    // a block inside a table brings the width it names, or the longest word it
    // holds, but no more than its `max-width` (and its margins and paddings
    // besides): in Chrome the table is as wide as the largest of them
    let word = "averyveryverylongunbreakableword";
    let drawn = |inner: &str| {
        let d = html(300, 60, &format!("<div style=\"display:table;width:50px;background:#00ff00\">{inner}</div>"));
        let green = (0..d.w).filter(|&x| d.at(x, 12) == [0, 255, 0, 255]).max().unwrap();
        let ink = d.inked().filter(|&(x, y)| d.at(x, y)[..3].iter().all(|&c| c < 0x80)).map(|c| c.0).max().unwrap_or(0);
        (green, ink)
    };
    for (inner, right) in [
        // an empty block brings its paddings and its margins
        ("<div style=\"padding:0 60px;height:10px\"></div>", 10 + 119),
        ("<div style=\"margin:0 40px;height:10px\"></div>", 10 + 79),
        ("<p style=\"margin:0;max-width:80px\">W</p>", 10 + 79),
        ("<p style=\"margin:0;width:120px\">W</p>", 10 + 119),
        ("<div style=\"margin:0 5px;padding:0 3px;max-width:80px\">W</div>", 10 + 95),
        ("<div style=\"display:table-cell;max-width:80px\">W</div>", 10 + 79),
        ("<div style=\"width:auto;max-width:80px\">W</div>", 10 + 79),
    ] {
        assert_eq!(drawn(&inner.replace('W', word)).0, right, "{inner}");
    }
    for inner in [
        "<p style=\"margin:0;max-width:300px\">W</p>",
        "<p style=\"margin:0;max-width:50%\">W</p>",
        "<div style=\"max-width:none\">W</div>",
        "<div style=\"display:table;width:70px\">W</div>",
        "<div style=\"display:table-cell;width:70px\">W</div>",
    ] {
        let (green, ink) = drawn(&inner.replace('W', word));
        assert!(green >= ink && green <= ink + 6, "{inner}: green to {green}, text to {ink}");
    }
}

#[test]
fn a_width_that_is_a_word_is_no_width() {
    // `auto`, `fit-content`, `max-content` and `min-content` are no length:
    // the block counts what it holds in the cell around it, and a cell with
    // such a width is as wide as its text, as in Chrome
    let green_right = |inner: &str| {
        let d = html(300, 90, inner);
        (0..d.w).filter(|&x| d.at(x, 10) == [0, 255, 0, 255]).max().unwrap()
    };
    let plain = green_right("<div style=\"display:table-cell;background:#00ff00\">short</div>");
    assert!(plain < 10 + 60, "the cell is as wide as its text: {plain}");
    for width in ["auto", "fit-content", "max-content", "min-content", "AUTO", "Fit-Content"] {
        let inner = green_right(&format!("<div style=\"display:table-cell;background:#00ff00\"><div style=\"width:{width}\">short</div></div>"));
        assert_eq!(inner, plain, "a block of width: {width} in a cell");
        let cell = green_right(&format!("<div style=\"display:table-cell;width:{width};background:#00ff00\">short</div>"));
        assert_eq!(cell, plain, "a cell of width: {width}");
    }
    // a length stays a width
    assert_eq!(green_right("<div style=\"display:table-cell;background:#00ff00\"><div style=\"width:120px\">short</div></div>"), 10 + 119);
}

#[test]
fn a_background_of_current_colour_is_the_colour_of_the_element() {
    let at = |inner: &str| html(100, 40, inner).at(60, 15);
    assert_eq!(at("<div style=\"color:red;background:currentColor\">x</div>"), [255, 0, 0, 255]);
    assert_eq!(at("<div style=\"color:#00f;background-color:CURRENTCOLOR\">x</div>"), [0, 0, 255, 255]);
    // the colour of the element, which it may inherit
    assert_eq!(at("<div style=\"color:#0000ff\"><div style=\"background:currentcolor\">x</div></div>"), [0, 0, 255, 255]);
    assert_eq!(at("<div style=\"color:#0000ff\"><div style=\"color:#00ff00;background:currentcolor\">x</div></div>"), [0, 255, 0, 255]);
    // behind the text of an inline element
    let d = html(100, 40, "<span style=\"color:#ff0000;background:currentColor\">xxxx</span>");
    assert_eq!(d.at(11, 11), [255, 0, 0, 255], "the span has a backdrop in its colour, where no letter is");
    // and in a cell
    assert_eq!(at("<div style=\"display:table-cell;color:#ff0000;background:currentColor\">xxxxxxxx</div>"), [255, 0, 0, 255]);
}

/// The style sheet of the Mermaid flowchart of the fixtures.
fn mermaid_style() -> String {
    let p = format!("{}/../../tests/fixtures/images/mermaid_flowchart.svg", env!("CARGO_MANIFEST_DIR"));
    let src = std::fs::read_to_string(&p).unwrap_or_else(|e| panic!("{p}: {e}"));
    src[src.find("<style>").unwrap()..src.find("</style>").unwrap() + 8].to_string()
}

/// The advance of `text` in the face of a Mermaid label, in whole pixels:
/// the width of the backdrop of a cell that shrinks to it.
fn label_advance(style: &str, text: &str) -> usize {
    let src = format!(
        "<svg {NS} id=\"my-svg\" width=\"640\" height=\"60\">{style}<g class=\"label\" transform=\"translate(20, 10)\">\
         <foreignObject height=\"40\" width=\"600\"><div style=\"display: table-cell; white-space: pre; line-height: 1.5; background-color: #00ff00;\" {XHTML}>\
         <span class=\"nodeLabel\"><p>{text}</p></span></div></foreignObject></g></svg>"
    );
    let d = draw(&src);
    (0..d.w).filter(|&x| d.at(x, 11)[3] >= 128).count()
}

/// A node label as Mermaid writes one that wraps (`createText`): a table of
/// `width` px, centred, its blanks kept by `white-space`.
fn wrapped_label(style: &str, space: &str, width: usize, label: &str) -> Drawn {
    draw(&format!(
        "<svg {NS} id=\"my-svg\" width=\"{}\" height=\"200\">{style}<g class=\"label\" transform=\"translate(20, 10)\">\
         <foreignObject height=\"180\" width=\"{width}\"><div style=\"display: table; white-space: {space}; line-height: 1.5; max-width: {width}px; text-align: center; width: {width}px;\" {XHTML}>\
         <span class=\"nodeLabel\"><p>{label}</p></span></div></foreignObject></g></svg>",
        width + 40
    ))
}

#[test]
fn a_wrapped_mermaid_label_breaks_where_chrome_breaks_it() {
    // Mermaid wraps a long label with `white-space: break-spaces`, where a
    // blank takes room at the end of a line as any letter does: when the
    // blank after a word passes the width, the word goes to the next line,
    // as in Chrome. The width is set so that "metrics data from disk save"
    // fits and its blank does not, in whatever face this machine draws with.
    let style = mermaid_style();
    let width = label_advance(&style, "metrics data from disk save") + 1;
    assert!(label_advance(&style, "metrics data from disk save ") > width + 1, "a blank is wider than 2 px");
    let text = "metrics data from disk save bucket export every cloud";
    let wrapped = wrapped_label(&style, "break-spaces", width, text);
    let broken = wrapped_label(&style, "break-spaces", width, "metrics data from disk <br/>save bucket export every cloud");
    assert!(wrapped.lines() >= 2);
    assert!(wrapped.px == broken.px, "\"save\" is not on the first line");
    // with `pre-wrap` the blank hangs past the width, and the word stays
    let wrapped = wrapped_label(&style, "pre-wrap", width, text);
    let broken = wrapped_label(&style, "pre-wrap", width, "metrics data from disk save<br/>bucket export every cloud");
    assert!(wrapped.px == broken.px, "\"save\" is on the first line with pre-wrap");

    // a line may end between two blanks: the second one starts the next line
    let width = label_advance(&style, "metrics data from disk ") + 1;
    let wrapped = wrapped_label(&style, "break-spaces", width, "metrics data from disk  save bucket");
    let broken = wrapped_label(&style, "break-spaces", width, "metrics data from disk <br/> save bucket");
    assert!(wrapped.px == broken.px, "the second blank is not on the first line");
    // and a blank that is the first chance to end a line stays past the width
    let width = label_advance(&style, "metrics") + 1;
    let wrapped = wrapped_label(&style, "break-spaces", width, "metrics data");
    let broken = wrapped_label(&style, "break-spaces", width, "metrics <br/>data");
    assert!(wrapped.px == broken.px, "the blank after the first word stays with it");
}

#[test]
fn shrunk_cells_inside_one_another_are_each_measured_once() {
    // each cell is measured before it is laid out: without the measure kept,
    // a cell inside 100 others would be laid out 2^100 times
    let words = "word ".repeat(2_000);
    let cells = format!("{}{words}{}", "<div style=\"display:table-cell;background:#00ff00\">".repeat(100), "</div>".repeat(100));
    let t = std::time::Instant::now();
    let d = html(280, 60, &cells);
    assert!(d.has([0, 255, 0]), "the cells are drawn");
    eprintln!("100 shrunk cells inside one another: {:?}", t.elapsed());
}

#[test]
fn the_default_style_of_a_browser_is_there() {
    let big = |tag: &str| {
        let b = html(280, 80, &format!("<{tag} style=\"margin:0\">x</{tag}>")).ink().unwrap();
        b.3 - b.1
    };
    assert!(big("h1") > big("div") * 3 / 2);
    assert!(big("h2") > big("div"));

    // a paragraph stands a line away from the top and from the next
    let top = |inner: &str| html(280, 80, inner).ink().unwrap().1;
    assert!(top("<p>x</p>") >= top("<div>x</div>") + 12);

    let weight = |inner: &str| html(280, 40, inner).inked().count();
    assert!(weight("<b>label</b>") > weight("label"));
    assert!(html(280, 40, "<u>label</u>").inked().count() > weight("label"));
    assert!(html(280, 40, "<s>label</s>").inked().count() > weight("label"));
    // the rows of ink of the letter and of what follows it
    let rows = |d: &Drawn, xs: std::ops::Range<usize>| {
        let inked: Vec<usize> = (0..d.h).filter(|&y| xs.clone().any(|x| d.at(x, y)[3] > 100)).collect();
        (inked[0], *inked.last().unwrap())
    };
    let raised = html(280, 40, "xx<sup>2</sup>");
    assert!(rows(&raised, 26..36).0 < rows(&raised, 10..24).0, "sup goes above the letters");
    let lowered = html(280, 40, "xx<sub>2</sub>");
    assert!(rows(&lowered, 26..36).1 > rows(&lowered, 10..24).1, "sub goes below the letters");

    // the items of a list have their markers
    assert_eq!(html(280, 80, "<ul style=\"margin:0\"><li>x</li><li>z</li></ul>").lines(), 2);
    let plain = html(280, 80, "<ul style=\"margin:0;padding:0 0 0 40px;list-style-type:none\"><li style=\"list-style-type:none\">x</li></ul>").inked().count();
    let marked = html(280, 80, "<ul style=\"margin:0;padding:0 0 0 40px\"><li>x</li></ul>").inked().count();
    assert!(marked > plain, "{marked} {plain}");
    let ordered = html(280, 80, "<ol style=\"margin:0\"><li>x</li></ol>").ink().unwrap();
    assert!(ordered.0 < 40);

    // the cells of a row are in a line
    assert_eq!(html(280, 80, "<table><tr><td>a</td><td>b</td></tr></table>").lines(), 1);
}

#[test]
fn margins_collapse_as_in_a_browser() {
    let at = |inner: &str| {
        let d = html(200, 80, inner);
        let top = (10..90).find(|&y| d.at(100, y)[3] == 255);
        top.unwrap_or_else(|| panic!("no background in {inner}"))
    };
    // the margin of what is inside goes out through the top of its block
    assert_eq!(at("<div style=\"background:#0f0\"><p style=\"margin:20px 0 0 0\">x</p></div>"), 30);
    // with padding in the way it stays inside
    assert_eq!(at("<div style=\"background:#0f0;padding-top:1px\"><p style=\"margin:20px 0 0 0\">x</p></div>"), 10);
    // two margins next to each other are the larger one
    assert_eq!(at("<div style=\"margin-bottom:10px\"></div><div style=\"margin-top:20px;background:#0f0\">x</div>"), 30);
}

#[test]
fn a_cell_keeps_the_margins_of_what_it_holds() {
    // a cell lays out what it holds on its own, so the margins inside it
    // stay inside, as in Chrome; and a cell has no margins of its own
    let d = html(300, 90, "<div style=\"display:table-cell;background:#00ff00\"><b>Title</b><p style=\"background:#0000ff;color:#fff\">text under it</p></div>");
    let blue = (0..d.h).filter(|&y| d.at(12, y) == [0, 0, 255, 255]).max().unwrap();
    assert_eq!(d.at(12, blue + 16), [0, 255, 0, 255], "the margin under the p is in the cell");
    assert_eq!(d.at(12, blue + 17)[3], 0, "and the cell ends there");
    let d = html(300, 90, "<div style=\"display:table-cell;background:#00ff00\"><p style=\"margin:20px 0\">x</p></div>");
    assert_eq!(d.at(12, 10), [0, 255, 0, 255], "the margin above the p is in the cell");
    let d = html(300, 90, "<div style=\"display:table-cell;margin-left:40px;background:#00ff00\">margin</div>");
    assert_eq!(d.at(11, 12), [0, 255, 0, 255], "a cell has no margins");
    // the margin above the box is outside it, and does not take the place
    // of the margin of what it holds
    let below_top = |inner: &str| {
        let d = html(300, 90, inner);
        let green = (0..d.h).find(|&y| d.at(200, y) == [0, 255, 0, 255]).unwrap();
        let ink = (green..d.h).find(|&y| (10..100).any(|x| d.at(x, y)[3] == 255 && d.at(x, y)[..3].iter().all(|&c| c < 0x80))).unwrap();
        ink - green
    };
    let alone = below_top("<div style=\"display:flow-root;background:#00ff00\"><p style=\"margin:20px 0\">x</p></div>");
    let after = below_top("<p style=\"margin:0 0 16px 0\">a</p><div style=\"display:flow-root;background:#00ff00\"><p style=\"margin:20px 0\">x</p></div>");
    assert_eq!(after, alone, "the margin of the p in the box is all inside it");
}

#[test]
fn a_flex_box_centres_its_text() {
    let body = format!("<foreignObject width=\"300\" height=\"100\"><div {XHTML} style=\"display:flex;align-items:center;justify-content:center;height:100%\">label</div></foreignObject>");
    let b = draw(&svg(&body)).ink().unwrap();
    assert!((b.0 + b.2).abs_diff(300) <= 4, "{b:?}");
    assert!((b.1 + b.3).abs_diff(100) <= 6, "{b:?}");
}

#[test]
fn custom_properties_and_functions_reach_html() {
    let body = format!("<style>:root{{--c:#00aa00}}</style><foreignObject width=\"200\" height=\"40\"><div {XHTML} style=\"--d:#0000aa;color:var(--c)\">x<span style=\"color:var(--d)\">y</span></div></foreignObject>");
    let d = draw(&svg(&body));
    assert!(d.has([0, 0xaa, 0]) && d.has([0, 0, 0xaa]));
    assert!(html(200, 40, "<div style=\"color:oklch(0.7 0.2 150)\">xxx</div>").has([0, 191, 84]));
    assert!(html(200, 40, "<div style=\"color:light-dark(#00aa00,#0000aa)\">xxx</div>").has([0, 0xaa, 0]));
    let wide = html(200, 40, "<div style=\"font-size:calc(10px + 20px)\">xxx</div>").ink().unwrap();
    let plain = html(200, 40, "<div style=\"font-size:30px\">xxx</div>").ink().unwrap();
    assert_eq!(wide, plain);
}

/// A probe, not a check: what CoreText names for a character under each face of a list (JNV_PRIMARIES, comma
/// separated PostScript names, and JNV_CHARS).
#[cfg(target_os = "macos")]
#[test]
#[ignore]
fn ask_coretext_for_proofs() {
    let (Ok(primaries), Ok(chars)) = (std::env::var("JNV_PRIMARIES"), std::env::var("JNV_CHARS")) else { panic!("JNV_PRIMARIES and JNV_CHARS") };
    for p in primaries.split(',') {
        for c in chars.chars() {
            let a = jupynvim::image::cascade::ask(p, c);
            println!("PROBE {p} U+{:04X} -> {:?}", c as u32, a.map(|e| (e.postscript, e.path.display().to_string())));
        }
    }
}

/// A probe for the proofs against a browser, not a check: every `NAME.WxH.svg` of the folder JNV_SVG_IN is drawn
/// at W x H pixels by the library, with the fonts of this machine, into JNV_SVG_OUT as `NAME.png` (straight alpha).
/// Run it with `--ignored` and the two variables set.
#[test]
#[ignore]
fn draw_files_for_proofs() {
    let (Ok(input), Ok(output)) = (std::env::var("JNV_SVG_IN"), std::env::var("JNV_SVG_OUT")) else {
        panic!("JNV_SVG_IN and JNV_SVG_OUT name the folders to read and write");
    };
    std::fs::create_dir_all(&output).unwrap();
    for entry in std::fs::read_dir(&input).unwrap().flatten() {
        let file = entry.file_name().to_string_lossy().into_owned();
        let Some(stem) = file.strip_suffix(".svg") else { continue };
        let Some((name, size)) = stem.rsplit_once('.') else { continue };
        let Some((w, h)) = size.split_once('x').and_then(|(w, h)| Some((w.parse::<u32>().ok()?, h.parse::<u32>().ok()?))) else { continue };
        let bytes = std::fs::read(entry.path()).unwrap();
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let drawn = render_svg(&bytes, w, h, ColorScheme::Light, Duration::ZERO, &cx).unwrap_or_else(|e| panic!("{file}: {e:?}"));
        image::RgbaImage::from_raw(w, h, drawn.data).unwrap().save(format!("{output}/{name}.png")).unwrap();
    }
}

// ------------------------------------------------------------------ faces (D24)

/// The faces of scripts and serif: what ships with the library, and what a machine with no face for a
/// character gets from the plugin's fetch. Every test here draws with a database of the shipped faces only,
/// in this process, so it means the same on any machine; the fonts of the machine are never asked.
mod faces {
    use super::*;
    use jupynvim::image::fonts::{self, System};
    use jupynvim::image::scripts;
    use resvg::usvg;
    use std::path::PathBuf;

    fn root() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
    }

    /// The machine this library runs on when it has no font at all.
    fn bare() -> System {
        fonts::system_with(|_| {})
    }

    struct Made {
        tree: usvg::Tree,
        px: Vec<u8>,
        notes: fonts::Notes,
        beyond: bool,
    }

    fn draw_with(sys: &System, svg: &str) -> Made {
        let mut opt = usvg::Options { font_size: 16.0, default_size: usvg::Size::from_wh(300.0, 150.0).unwrap(), ..Default::default() };
        sys.apply(&mut opt);
        let _ = fonts::take_notes();
        let _ = usvg::take_beyond();
        let tree = usvg::Tree::from_data(svg.as_bytes(), &opt).expect("the SVG parses");
        let (w, h) = (tree.size().width().ceil() as u32, tree.size().height().ceil() as u32);
        let mut pm = resvg::tiny_skia::Pixmap::new(w, h).unwrap();
        resvg::render(&tree, resvg::tiny_skia::Transform::identity(), &mut pm.as_mut());
        let (notes, beyond) = (fonts::take_notes(), usvg::take_beyond());
        Made { tree, px: pm.data().to_vec(), notes, beyond }
    }

    fn text_svg(attrs: &str, text: &str) -> String {
        let size = if attrs.contains("font-size") { "" } else { "font-size=\"32\" " };
        format!("<svg {NS} width=\"300\" height=\"60\"><text x=\"10\" y=\"40\" {size}{attrs}>{text}</text></svg>")
    }

    fn ink(m: &Made) -> usize {
        m.px.chunks_exact(4).filter(|p| p[3] > 100).count()
    }

    fn be16(b: &[u8], at: usize) -> usize {
        u16::from_be_bytes([b[at], b[at + 1]]) as usize
    }

    fn be32(b: &[u8], at: usize) -> usize {
        u32::from_be_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]]) as usize
    }

    fn table(font: &[u8], tag: &[u8; 4]) -> usize {
        (0..be16(font, 4)).map(|i| 12 + 16 * i).find(|&at| &font[at..at + 4] == tag).map(|at| be32(font, at + 8)).unwrap_or_else(|| panic!("no {tag:?} table"))
    }

    /// The glyph of `c` by the format 4 table of the font's cmap.
    fn glyph_of(font: &[u8], c: char) -> usize {
        let cmap = table(font, b"cmap");
        let sub = (0..be16(font, cmap + 2))
            .map(|i| cmap + 4 + 8 * i)
            .find(|&at| be16(font, at) == 3 && be16(font, at + 2) == 1)
            .map(|at| cmap + be32(font, at + 4))
            .expect("a format 4 cmap");
        assert_eq!(be16(font, sub), 4);
        let segs = be16(font, sub + 6) / 2;
        let (ends, starts) = (sub + 14, sub + 16 + 2 * segs);
        let (deltas, ranges) = (starts + 2 * segs, starts + 4 * segs);
        let c = c as usize;
        for i in 0..segs {
            if c <= be16(font, ends + 2 * i) {
                let start = be16(font, starts + 2 * i);
                assert!(c >= start, "{c} is not in the font");
                let (delta, range) = (be16(font, deltas + 2 * i), be16(font, ranges + 2 * i));
                if range == 0 {
                    return (c + delta) & 0xffff;
                }
                let at = ranges + 2 * i + range + 2 * (c - start);
                return (be16(font, at) + delta) & 0xffff;
            }
        }
        panic!("{c} is not in the font");
    }

    /// The advance of `text` in em: the sum of the advances of its glyphs in `hmtx`.
    fn advance(font: &[u8], text: &str) -> f64 {
        let upem = be16(font, table(font, b"head") + 18) as f64;
        let n = be16(font, table(font, b"hhea") + 34);
        let hmtx = table(font, b"hmtx");
        text.chars()
            .map(|c| {
                let g = glyph_of(font, c).min(n - 1);
                be16(font, hmtx + 4 * g) as f64 / upem
            })
            .sum()
    }

    /// Where each glyph of the first text of the tree starts, in user units.
    fn starts(m: &Made) -> Vec<f32> {
        for node in m.tree.root().children() {
            if let usvg::Node::Text(t) = node {
                return t.layouted().iter().flat_map(|s| s.positioned_glyphs.iter().map(|g| g.transform().tx)).collect();
            }
        }
        panic!("no text in the tree");
    }

    #[test]
    fn times_and_serif_are_liberation_serif_with_the_advances_of_times() {
        let sys = bare();
        let font = std::fs::read(root().join("vendor/fonts/LiberationSerif-Regular.ttf")).unwrap();
        let liberation = draw_with(&sys, &text_svg("font-family=\"Liberation Serif\"", "a label"));
        assert!(ink(&liberation) > 100);
        for family in ["Times", "Times New Roman", "times new roman", "serif", "Georgia, serif", "NoSuchFace"] {
            let m = draw_with(&sys, &text_svg(&format!("font-family=\"{family}\""), "a label"));
            assert!(m.px == liberation.px, "{family}: not drawn in Liberation Serif");
        }
        // the advance of "a label" is what the face's hmtx table says, to a hundredth of a pixel: a label sized
        // for Times New Roman (the advances of Liberation Serif are the same) fits. A marker after the text
        // starts where the advances of the text end (kerning off, so only the table speaks).
        let m = draw_with(&sys, &text_svg("font-family=\"Times New Roman\" font-kerning=\"none\" font-size=\"32\"", "a label|"));
        let x = starts(&m);
        assert_eq!(x.len(), 8);
        let want = advance(&font, "a label") * 32.0;
        let got = (x[7] - x[0]) as f64;
        assert!((got - want).abs() < 0.01, "the advance of \"a label\" is {got}, the hmtx sum is {want}");
        // bold and italic are Liberation Serif's own faces
        let bold = draw_with(&sys, &text_svg("font-family=\"serif\" font-weight=\"bold\"", "a label"));
        let italic = draw_with(&sys, &text_svg("font-family=\"serif\" font-style=\"italic\"", "a label"));
        assert!(ink(&bold) > ink(&liberation) + ink(&liberation) / 20, "bold is not heavier");
        assert!(italic.px != liberation.px && ink(&italic) > 100, "italic is not a face of its own");
    }

    #[test]
    fn arabic_and_hebrew_are_drawn_from_the_shipped_faces_not_as_boxes() {
        let sys = bare();
        for (text, face) in [("\u{0645}\u{0631}\u{062D}\u{0628}\u{0627}", "Noto Sans Arabic"), ("\u{05E9}\u{05DC}\u{05D5}\u{05DD}", "Noto Sans Hebrew")] {
            let m = draw_with(&sys, &text_svg("font-family=\"sans-serif\"", text));
            assert!(ink(&m) > 200, "{face}: nothing drawn");
            // every glyph is a glyph of the shipped face: none is .notdef (the box of the sans face)
            let glyphs: Vec<(u32, String)> = m
                .tree
                .root()
                .children()
                .iter()
                .filter_map(|n| if let usvg::Node::Text(t) = n { Some(t) } else { None })
                .flat_map(|t| t.layouted().iter().flat_map(|s| s.positioned_glyphs.iter().map(|g| (g.id.0, m.tree.fontdb().face(g.font).unwrap().families[0].0.clone()))))
                .collect();
            assert!(!glyphs.is_empty() && glyphs.iter().all(|(id, family)| *id != 0 && family == face), "{face}: {glyphs:?}");
            assert_eq!(m.notes.mask, 0, "{face}: a script that ships is never asked for");
        }
    }

    #[test]
    fn a_script_no_face_has_sets_its_bit_and_is_drawn_once_the_pack_is_there() {
        let sys = bare();
        let folder = root().join("../../tests/fixtures/fonts");
        let with_pack = fonts::with_dirs(&sys, &[folder]);
        for (text, bit, pack_face) in [
            ("\u{65E5}\u{672C}\u{8A9E}", scripts::CJK, "Noto Sans CJK SC"),
            ("\u{1F600}", scripts::EMOJI, "Noto Color Emoji"),
            ("\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947}", scripts::FIRST_SCRIPT, "Noto Sans Devanagari"),
        ] {
            let before = draw_with(&sys, &text_svg("font-family=\"sans-serif\"", text));
            assert_eq!(before.notes.mask, 1 << bit, "{text:?}: the pack {bit} is asked for");
            let after = draw_with(&with_pack, &text_svg("font-family=\"sans-serif\"", text));
            assert_eq!(after.notes.mask, 0, "{text:?}: still asked for once the pack is in");
            // (before, the boxes of a missing glyph: a picture of ink too, and not the same one)
            assert!(after.px != before.px && ink(&after) > 100, "{text:?}: not drawn from the pack");
            // by name, the pack's own family draws the same
            let named = draw_with(&with_pack, &text_svg(&format!("font-family=\"{pack_face}\""), text));
            assert!(named.px == after.px, "{text:?}: the fallback is not the pack's face");
        }
    }

    #[test]
    fn a_table_in_a_foreign_object_is_beyond_the_layout_and_a_label_is_not() {
        let sys = bare();
        let page = |html: &str| format!("<svg {NS} width=\"300\" height=\"100\"><foreignObject x=\"0\" y=\"0\" width=\"300\" height=\"100\">{html}</foreignObject></svg>");
        let div = format!("<div {XHTML}>a label</div>");
        let span = format!("<div {XHTML} style=\"display: table-cell; text-align: center\"><span class=\"nodeLabel\">a label</span><br/>b</div>");
        let table = format!("<table {XHTML}><tr><td>a</td><td>b</td></tr></table>");
        let image = format!("<div {XHTML}><img src=\"data:image/gif;base64,R0lGODlhAQABAAAAACw=\"/>a</div>");
        let float = format!("<div {XHTML}><div style=\"float: right\">x</div>a</div>");
        for (html, beyond) in [(&div, false), (&span, false), (&table, true), (&image, true), (&float, true)] {
            let m = draw_with(&sys, &page(html));
            assert_eq!(m.beyond, beyond, "{html}");
        }
        // the flag is read once and starts afresh
        assert!(!draw_with(&sys, &page(&div)).beyond);
    }

    #[test]
    fn a_character_nothing_has_is_asked_for_by_any_job_on_any_machine() {
        // U+34000 is in the plane of ideographs still to come: no face has it (a Mac's Last Resort face has a
        // glyph for every code point, so there the mask is read in the Linux container run instead)
        use jupynvim::image::decode::render_svg_noted;
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        #[cfg(not(target_os = "macos"))]
        {
            let svg = format!("<svg {NS} width=\"100\" height=\"40\"><text x=\"5\" y=\"30\" font-size=\"24\">a\u{34000}</text></svg>");
            let (_, missing) = render_svg_noted(svg.as_bytes(), 100, 40, ColorScheme::Light, Duration::ZERO, &cx).unwrap();
            assert_eq!(missing, 1 << scripts::CJK, "the CJK pack is asked for, by the job as the library runs it");
        }
        let (_, none) = render_svg_noted(format!("<svg {NS} width=\"100\" height=\"40\"><text x=\"5\" y=\"30\" font-size=\"24\">plain</text></svg>").as_bytes(), 100, 40, ColorScheme::Light, Duration::ZERO, &cx).unwrap();
        assert_eq!(none, 0);
        let table = format!("<svg {NS} width=\"100\" height=\"40\"><foreignObject width=\"100\" height=\"40\"><table {XHTML}><tr><td>a</td></tr></table></foreignObject></svg>");
        let (_, flag) = render_svg_noted(table.as_bytes(), 100, 40, ColorScheme::Light, Duration::ZERO, &cx).unwrap();
        assert_eq!(flag, scripts::FLAG_HTML_BEYOND, "the HTML flag comes back from the process the SVG is drawn in");
    }

    #[test]
    fn a_folder_of_faces_joins_the_fonts_of_the_process() {
        // FONT_DIR as the library runs it: a folder in, the number of font files out, the faces read by the
        // next job that needs the fonts
        let folder = root().join("../../tests/fixtures/fonts");
        let req = folder.to_str().unwrap().as_bytes();
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: false, shm: None };
        let out = jupynvim::runtime::jobs::run(1289, req, &cx).unwrap().unwrap();
        assert_eq!(u32::from_le_bytes(out[..4].try_into().unwrap()), 3, "three font files");
        let sys = fonts::system();
        assert!(sys.db.faces().any(|f| f.families.iter().any(|(n, _)| n == "Noto Sans CJK SC")), "the CJK face is in the database");
        // the same folder again adds nothing
        let before = fonts::system().db.len();
        jupynvim::runtime::jobs::run(1289, req, &cx).unwrap();
        assert_eq!(fonts::system().db.len(), before);
        for (bad, why) in [(&b"relative/folder"[..], "absolute"), (b"/no/such/folder/here", "not a folder"), (b"\xff\xfe", "UTF-8")] {
            let e = jupynvim::runtime::jobs::run(1289, bad, &cx).unwrap_err();
            let m = format!("{e:?}");
            assert!(m.contains(why), "{m}");
        }
    }

    /// A proof for the report, not a check (it needs the fetched packs): the folder JNV_FONT_PACKS holds the files of
    /// the plugin's fetch table (as the plugin put them there), and a text in each script they stand for is drawn
    /// with the shipped faces and that folder only: every glyph is a glyph of a face, none is .notdef, and the mask
    /// of the drawing is 0. On a machine with no fonts at all this is the bare server of G4-032.
    #[test]
    #[ignore]
    fn the_fetched_packs_draw_every_script_without_notdef() {
        let dir = PathBuf::from(std::env::var("JNV_FONT_PACKS").expect("JNV_FONT_PACKS"));
        let sys = bare();
        let with_packs = fonts::with_dirs(&sys, &[dir]);
        let texts = [
            ("cjk", "\u{4E2D}\u{6587}\u{65E5}\u{672C}\u{8A9E}\u{D55C}\u{AD6D}\u{C5B4}"),
            ("arabic", "\u{0645}\u{0631}\u{062D}\u{0628}\u{0627}"),
            ("hebrew", "\u{05E9}\u{05DC}\u{05D5}\u{05DD}"),
            ("emoji", "\u{1F600}\u{1F680}"),
            ("devanagari", "\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947}"),
            ("thai", "\u{0E2A}\u{0E27}\u{0E31}\u{0E2A}\u{0E14}\u{0E35}"),
            ("georgian", "\u{10D2}\u{10D0}\u{10DB}\u{10D0}\u{10E0}\u{10EF}\u{10DD}\u{10D1}\u{10D0}"),
            ("armenian", "\u{0532}\u{0561}\u{0580}\u{0565}\u{0582}"),
        ];
        for (script, text) in texts {
            let before = draw_with(&sys, &text_svg("font-family=\"sans-serif\"", text));
            let m = draw_with(&with_packs, &text_svg("font-family=\"sans-serif\"", text));
            let glyphs: Vec<u32> = m
                .tree
                .root()
                .children()
                .iter()
                .filter_map(|n| if let usvg::Node::Text(t) = n { Some(t) } else { None })
                .flat_map(|t| t.layouted().iter().flat_map(|s| s.positioned_glyphs.iter().map(|g| g.id.0)))
                .collect();
            println!("PROOF {script}: {} glyphs, notdef {}, mask before {:#x}, after {:#x}, ink {} (before {})", glyphs.len(), glyphs.iter().filter(|g| **g == 0).count(), before.notes.mask, m.notes.mask, ink(&m), ink(&before));
            assert!(!glyphs.is_empty() && glyphs.iter().all(|g| *g != 0), "{script}: a glyph is .notdef");
            assert_eq!(m.notes.mask, 0, "{script}: still asked for");
        }
    }

    /// A proof for the report, not a check: the labels of a graphviz SVG (`font-family="Times,serif"`), JNV_DOT_SVG,
    /// are drawn with the shipped faces only; each is in Liberation Serif, its advance is the sum of the advances
    /// of Times New Roman (the file JNV_TNR) for its characters, and its ink is inside the box of its node.
    #[test]
    #[ignore]
    fn graphviz_labels_are_liberation_serif_and_fit_their_boxes() {
        let svg = std::fs::read_to_string(std::env::var("JNV_DOT_SVG").expect("JNV_DOT_SVG")).unwrap();
        let tnr = std::fs::read(std::env::var("JNV_TNR").expect("JNV_TNR")).unwrap();
        let sys = bare();
        let m = draw_with(&sys, &svg);
        let lib = std::fs::read(root().join("vendor/fonts/LiberationSerif-Regular.ttf")).unwrap();
        let (mut labels, mut inside) = (0, 0);
        fn walk(g: &usvg::Group, f: &mut dyn FnMut(&usvg::Group)) {
            f(g);
            for n in g.children() {
                if let usvg::Node::Group(c) = n {
                    walk(c, f);
                }
            }
        }
        let mut worst = 0.0f32;
        walk(m.tree.root(), &mut |g| {
            let mut shape = None;
            for n in g.children() {
                match n {
                    usvg::Node::Path(p) if shape.is_none() => shape = Some(p.abs_bounding_box()),
                    usvg::Node::Text(t) => {
                        let Some(b) = shape else { continue };
                        labels += 1;
                        let ink = t.abs_bounding_box();
                        let slack = (b.left() - ink.left()).max(ink.right() - b.right()).max(b.top() - ink.top()).max(ink.bottom() - b.bottom());
                        worst = worst.max(slack);
                        if slack <= 0.01 {
                            inside += 1;
                        }
                        // the advance: Liberation Serif's hmtx sums equal Times New Roman's for the text
                        let text: String = t.chunks().iter().map(|c| c.text()).collect();
                        let (a, b) = (advance(&lib, &text), advance(&tnr, &text));
                        assert!((a - b).abs() < 1e-9, "{text:?}: Liberation Serif {a} em, Times New Roman {b} em");
                        // and every glyph the label is drawn with is Liberation Serif's
                        for s in t.layouted() {
                            for g in &s.positioned_glyphs {
                                let face = m.tree.fontdb().face(g.font).unwrap();
                                assert!(face.families.iter().any(|(n, _)| n == "Liberation Serif"), "{text:?}: a glyph is from {:?}", face.families);
                            }
                        }
                    }
                    _ => {}
                }
            }
        });
        println!("PROOF graphviz: {labels} labels, {inside} inside their node's box, the worst overshoot {worst:.2} px");
        assert!(labels > 0 && inside == labels, "{inside} of {labels} labels are inside their boxes (worst overshoot {worst})");
    }

    /// On a Mac Chrome draws Hebrew, Arabic, Greek and Cyrillic of a `sans-serif` text in Arial and of a `serif` text
    /// in Times New Roman, whether or not Helvetica and Times have the characters (measured): the same pictures as the
    /// text in those families by name.
    #[cfg(target_os = "macos")]
    #[test]
    fn cyrillic_and_greek_take_arial_and_times_new_roman_under_the_generics_on_a_mac() {
        let sys = fonts::system();
        // (the scripts the generic's face has the characters of: for those it has not, the second pass of a drawing
        // gives the same face, see the test of Hebrew)
        for text in ["\u{041F}\u{0440}\u{0438}\u{0432}\u{0435}\u{0442}", "\u{0393}\u{03B5}\u{03B9}\u{03AC}"] {
            for (generic, named) in [("sans-serif", "Arial"), ("serif", "Times New Roman")] {
                let g = draw_with(sys, &text_svg(&format!("font-family=\"{generic}\""), text));
                let n = draw_with(sys, &text_svg(&format!("font-family=\"{named}\""), text));
                assert!(ink(&g) > 200 && g.px == n.px, "{text:?} under {generic} is not drawn in {named}");
            }
        }
        // the Latin of the same text stays in the generic's own face (Helvetica is not Arial)
        let (g, n) = (draw_with(sys, &text_svg("font-family=\"sans-serif\"", "Rag")), draw_with(sys, &text_svg("font-family=\"Arial\"", "Rag")));
        assert!(ink(&g) > 100 && g.px != n.px, "the Latin of a sans-serif text is Helvetica's");
    }

    /// On a Mac an emoji advances as Chrome measures it (23 px at 22 px, where the font's table says 22), so the
    /// text after it starts where a browser's does.
    #[cfg(target_os = "macos")]
    #[test]
    fn an_emoji_advances_as_chrome_measures_it() {
        let sys = fonts::system();
        for (size, want) in [(22.0f32, 23.0f32), (16.0, 20.0), (24.0, 24.0), (13.0, 16.0)] {
            let m = draw_with(sys, &text_svg(&format!("font-family=\"sans-serif\" font-kerning=\"none\" font-size=\"{size}\""), "\u{1F600}|"));
            let x = starts(&m);
            assert_eq!(x.len(), 2, "{size}: {x:?}");
            // (the layout keeps advances in the units of the font: 800 to the em, so a hundredth of a pixel)
            assert!((x[1] - x[0] - want).abs() < 0.02, "the advance of the emoji at {size} px is {}", x[1] - x[0]);
        }
    }

    /// A Mac's system: a character the face of a text lacks takes the face CoreText names for it, which a
    /// browser there uses (Hebrew in Arial Hebrew or Lucida Grande, emoji in Apple Color Emoji), in a
    /// second pass that the first one asks for. The pairs of pass 1 and the answers are read here too.
    #[cfg(target_os = "macos")]
    #[test]
    fn hebrew_under_sans_serif_and_an_emoji_take_the_faces_coretext_names_in_a_second_pass() {
        use jupynvim::image::cascade;
        use jupynvim::image::decode::render_svg_noted;
        use resvg::usvg::fontdb::{Family, Query, Stretch, Style, Weight};
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let sys = fonts::system();
        let id = sys.db.query(&Query { families: &[Family::SansSerif], weight: Weight::NORMAL, stretch: Stretch::Normal, style: Style::Normal }).expect("a sans face");
        let primary = sys.db.face(id).unwrap().post_script_name.clone();
        for c in ['\u{05D0}', '\u{1F600}'] {
            let svg = text_svg("font-family=\"sans-serif\"", &c.to_string());
            let (drawn, _) = render_svg_noted(svg.as_bytes(), 300, 60, ColorScheme::Light, Duration::ZERO, &cx).unwrap();
            let entry = cascade::snapshot().and_then(|t| t.get(&primary, c)).unwrap_or_else(|| panic!("CoreText was not asked about U+{:04X} under {primary}", c as u32)).clone();
            // Chrome draws Hebrew in Arial under sans-serif (measured), and an emoji in Apple Color Emoji
            let want = if c == '\u{05D0}' { "ArialMT" } else { "AppleColorEmoji" };
            assert_eq!(entry.postscript, want, "the face for U+{:04X} under {primary}", c as u32);
            // the face CoreText named is the face that drew it: the text in that face's own family is the same picture
            let family = sys.db.faces().find(|f| f.post_script_name == entry.postscript).map(|f| f.families[0].0.clone()).unwrap_or_else(|| panic!("{} is not in the database", entry.postscript));
            let (own, _) = render_svg_noted(text_svg(&format!("font-family=\"{family}\""), &c.to_string()).as_bytes(), 300, 60, ColorScheme::Light, Duration::ZERO, &cx).unwrap();
            assert!(drawn.data.chunks_exact(4).filter(|p| p[3] > 100).count() > 100, "U+{:04X}: nothing drawn", c as u32);
            assert!(drawn.data == own.data, "U+{:04X} is not drawn in {family} ({})", c as u32, entry.postscript);
        }
    }
}
