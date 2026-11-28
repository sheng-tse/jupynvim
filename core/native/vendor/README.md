# Vendored code and fonts

## simplecss 0.2.2 (`simplecss/`)

The CSS parser usvg uses, copied from crates.io as it is (Apache-2.0 OR MIT, the two licence files are beside the sources) and put in place of the registry copy by `[patch.crates-io]` in `core/Cargo.toml`. The `[[example]]` and `[[test]]` tables are dropped from its `Cargo.toml`, as their files are not copied.

Why a copy: it read a declaration value term by term, up to the first `)` of a function and the first sign it did not know, and gave up on the rest of the block at the first thing it could not read. Real SVG files hold what that loses: `fill: light-dark(#fff, var(--x, #121212))`, `filter: drop-shadow(0 0 2px rgba(0,0,0,.5))`, `font: 20px/1.2 Georgia, serif`, custom properties, `:root`. Everything after such a declaration was dropped with it.

What was changed (nothing else):

- `src/lib.rs`: `consume_value` replaces `consume_term`: a value is whatever comes before a `;`, a `}` or a `!` outside strings, comments and brackets, as CSS reads it. `consume_declaration` reads the name of a custom property, whose value may be empty. A declaration that cannot be read is skipped by `skip_bad_declaration`, and the next one is read, in a block and in a `style` attribute.
- `src/lib.rs`: the rules inside `@media` are read when the query holds for a picture on a screen (`media_applies`), asked about a `Media`: the colour scheme it is shown in (`prefers-color-scheme`) and its size, which is the viewport of an SVG in an `img` (`width`, `height` and `orientation`, in the `min-`, `max-` and range forms, with lengths in px, `em` and `rem` of 16 px, the absolute units and the viewport units); the features an SVG in an `img` has one answer for are read as Chrome answers them (no input device: `hover: none`, `pointer: none`; no colour depth: `color: 0`, `monochrome: 0`; `color-gamut: srgb`, `update: fast`, `display-mode: browser`, one viewport segment each way; a device of 0 x 0 px, so `device-aspect-ratio` is any ratio), and a value Chrome takes as no value (a decimal where an integer is due) is unknown; a query it cannot read is false, `not` or not. `prelude_len` keeps the simple blocks of an at-rule prelude open (`(`, `[`, `{`), each closed only by its own mirror, as CSS Syntax 3 reads them. `parse_more_in` reads the blocks with a count of those open, not a recursion, so no depth of nesting reaches the stack, and a statement in a block ends at its `}` (CSS Syntax 3).
- `src/selector.rs`: the pseudo-class `:root`.
- `src/stream.rs`: `gen_text_pos` gives a byte offset instead of walking the text to count rows and columns, which was quadratic now that a text can hold many errors; `follows_ignore_case` is new; `jump_to_end` is gone with its only caller.

To move to a newer simplecss: copy its `src/`, `Cargo.toml` and licence files over this folder, drop the tables above, reapply the changes, and run `cargo test --release -p libjupynvim --test image_svg` and `--test image_hostile`.

## usvg 0.48.1 (`usvg/`)

The SVG parser of resvg, copied from crates.io as it is (Apache-2.0 OR MIT, the two licence files are beside the sources) and put in place of the registry copy by `[patch.crates-io]` in `core/Cargo.toml`. `core/Cargo.toml` also lists this folder under `exclude` so that it is a patch, not a workspace member.

Why a copy: two reasons. The first is below; the second is that notebook outputs and Markdown images are made for browsers, and the parser reads less than a browser in ways that lose a drawing (the second list).

The parser recurses through masks, clip paths, patterns, markers and filter images with no limit, and a small file can make it overflow the stack, make it visit the same element exponentially often, or make it allocate gigabytes before anything is drawn. A bound has to sit inside the recursion, where each link is seen exactly, so it cannot be a check before or after the parse. It answers early and says what is wrong; what holds for every input, also for the code that runs before this one (the XML reader, the selector matcher), is the process an SVG is read and drawn in (`src/image/isolate.rs`).

What was changed for the bound (every change but the last of this list is marked by its use of `guard`):

- `src/parser/guard.rs` (new): per-thread counters for steps, depth, style-sheet tests and the heap the host reports (`set_heap_probe`). `MAX_STEPS` 2,000,000, `MAX_DEPTH` 512, `MAX_CSS_TESTS` 100,000,000, `MAX_HEAP` 512 MiB. A tree nested in another (an SVG picture inside an SVG) continues the budget of the one that holds it.
- `src/parser/converter.rs`: `convert_element` and `convert_clip_path_elements` count a step and a level (their old bodies are `*_inner`); `convert_doc` starts a scope and answers `Error::TooComplex` when a limit was reached.
- `src/parser/mask.rs`, `src/parser/clippath.rs`: the link of a mask to a mask, and of a clip path to a clip path, count a level (it recurses there, not through the element converter).
- `src/parser/svgtree/parse.rs`: the style-sheet rules tried on an element are counted.
- `src/parser/mod.rs`: `Error::TooComplex`, `Error::TooManyRules` and `Error::TooLarge`, `from_xmltree` starts the scope, `guard` is exported (`set_heap_probe`, `heap_now`).
- `src/tree/mod.rs`: the walks over a finished tree (`collect_clip_paths`, `collect_masks`, `collect_filters`, `collect_paint_servers`) count their steps and look shared items up by address (they searched a list, which made them quadratic).
- `src/parser/mod.rs`, `from_data_nested`: passes `font_family` to the options of a tree nested in another, as it passes `font_size`, so text with no family in an SVG picture inside an SVG has the default of the host. This is the one change not marked by `guard`: `grep -n font_family src/parser/mod.rs` finds it.

What was changed to read SVG as a browser does:

- `src/parser/options.rs`: `Options::color_scheme` (`ColorScheme`, light unless set), the scheme the picture is shown in; `Document::parse_tree_for` in `src/parser/svgtree/parse.rs` passes it and the picture's size to the style sheets.
- `src/parser/svgtree/css.rs` (new), used from `parse_svg_element` in `src/parser/svgtree/parse.rs`: the custom properties an element sees (`Scopes`; `NodeData.scope`, `Document.scopes`), `var()`, `light-dark()` and `color-scheme` (the scheme shown when the element names it, else the one it names, else light), `initial`, `unset` and `revert`, `rem`, and `read`, which says what a value of a presentation property comes to. A value nothing can read is dropped and leaves what was there, and one that turns out bad after `var()` leaves the property unset, as in CSS; before, any value replaced the attribute and a bad `fill` was black. The cost of what is made goes to the budget of the style sheets (`guard::charge_css`). The `background` shorthand gives `background-color`.
- `src/parser/svgtree/css_value.rs` (new): the colour functions of CSS Color 4 and 5 and `calc()`, `min()`, `max()`, `clamp()`, worked out into values the parser reads.
- `src/parser/svgtree/foreign.rs` (new) and `src/parser/foreign.rs` (new): `foreignObject`, read in `parse_xml_node` and drawn in `convert_element_impl`: its text as SVG text, in the box of the element, as the module docs say. `src/parser/switch.rs` knows the feature string a `foreignObject` carries, so a `switch` takes it as a browser does: what draw.io writes after it is a shortened copy of the label; a `requiredExtensions` holds when each of its namespaces is XHTML or MathML, as in Chrome. A block sized to fit what it holds (`display: table-cell` or `table`) is measured with no line wrapped first, its margins and paddings counted, and its content laid out once at the width that gives. A table, and a cell with no `max-width`, is never narrower than its narrowest content (the widest run of text with no break in it, found by laying the content out once more with every break taken), whatever its `width` and `max-width` say, as in a browser. `background: currentColor` is the colour of the element, and `AccentColor` and `AccentColorText` are system colours in a presentation attribute only (author CSS drops them). `EId::ForeignObject` and `AId::TextAlign` are added by hand in `src/parser/svgtree/names.rs`, next to the generated tables (the perfect hash stays as it was), and `AId::TextAlign` and `AId::LineHeight` are presentation attributes so they come down to the HTML. `chunks_of` in `src/parser/text.rs`, `chunk_clusters`, `select_font`, `line_metrics` and `ResolvedFont::line_gap` in `src/text/layout.rs` are what its layout measures with.
- `src/text/mod.rs`, `src/text/layout.rs`, `src/parser/mod.rs`: `FontResolver::select_advance` (`AdvanceFn`), a third function of the resolver that gives the advance of a glyph a face draws in place of the one its tables say (`adjust_advances` in `shape_text`; a picture inside a picture forwards it like the other two). The library gives one for Apple Color Emoji on a Mac, whose advance in a browser is not the `hmtx` one (`image/fonts.rs`, `apple_color_emoji_advance`).
- `src/parser/guard.rs`, `src/parser/svgtree/foreign.rs`: `take_beyond()` and `note_beyond()`: the HTML of a `foreignObject` that holds what `parser/foreign.rs` does not lay out as a browser does (a table, a picture, a canvas, a video, an inline SVG, a frame, a form control, a float, a positioned box) is noted in a flag of the thread, which the host reads after a drawing (`FLAG_HTML_BEYOND`, bit 20 of the answer's mask) to hand the SVG to a web engine.
- `src/parser/units.rs`: `FontSize`: the names of sizes are the table of CSS, and the generic `monospace` alone starts at 13 px, as in browsers.
- `src/parser/svgtree/text.rs`: `white-space` is read with `xml:space`, and goes first.
- `src/parser/converter.rs`, `resolve_svg_size`: a side with no size and no `viewBox` takes `default_size`, whatever its percentage, and the picture is clipped to it, where it took the size of what it drew (`calculate_svg_bbox`, removed).

To move to a newer usvg: copy its `src/`, `Cargo.toml` and licence files over this folder, then reapply the changes above (`grep -rn guard src`, `grep -rn select_advance src` and `grep -n font_family src/parser/mod.rs` list every place of the first list), run `cargo test --release -p libjupynvim --test image_hostile`, `--test image_pipeline` and `--test image_svg`, and check that `cargo tree -p libjupynvim -i usvg` still shows this path.

## fontdb 0.24.0 (`fontdb/`)

The font database resvg searches the system's fonts with, copied from crates.io (MIT, the licence file is beside the sources) and put in place of the registry copy by `[patch.crates-io]` in `core/Cargo.toml`. The `[[example]]` and `[[test]]` tables and the `[dev-dependencies]` are dropped from its `Cargo.toml`, as their files are not copied.

Why a copy: the library searches the fonts on a worker thread of the editor, for the first SVG with text, and `load_system_fonts` reads the environment (`HOME`, and on Linux `FONTCONFIG_FILE` and `XDG_CONFIG_HOME` too) with `std::env::var`. The editor can call `setenv` on its main thread at any moment, any plugin setting a variable, and C does not allow a `getenv` on another thread to meet a `setenv`: glibc's `getenv` takes no lock and `setenv` can move the `environ` array under it. So the thread that submits the job reads the environment (`fonts::FontEnv`, `src/image/fonts.rs`) and the search takes each variable from a lookup it is given.

What was changed (nothing else):

- `src/lib.rs`: `Database::load_system_fonts_with(&mut self, env: &dyn Fn(&str) -> Option<String>)` holds the old body of `load_system_fonts`, with every `std::env::var` and `std::env::var_os` read through `env`; `load_no_fontconfig(env)` and `load_fontconfig(env)` likewise, the latter calling `FontConfig::merge_config_with` of the next section. `load_system_fonts()` calls it with `std::env::var`, so its behavior is what it was. A value that is not text reads as not set (`var_os` of the Windows branch, which this library never builds, now gives text too).
- `src/lib.rs`, one doc comment (the `SansSerif` variant of `Family`, "plain, without any flaring"): an em dash written as a comma, as the tree has none.

To move to a newer fontdb: copy its `src/`, `Cargo.toml` and licence file over this folder, drop the tables above, reapply the change (`grep -n "std::env" src/lib.rs` must find only the one line of `load_system_fonts`), and run `cargo test --release -p libjupynvim --test worker_env`, `--test source_rules` and `--lib image::fonts`, and the last in a Linux container (`the_fontconfig_folders_come_from_the_environment_given`).

## fontconfig-parser 0.5.8 (`fontconfig-parser/`)

The parser of fontconfig's files that fontdb uses on Linux, copied from crates.io (MIT, the licence file is beside the sources) and put in place of the registry copy by `[patch.crates-io]` in `core/Cargo.toml`. The `[[example]]`, `[[test]]` and `[[bench]]` tables, the `[dev-dependencies]` and the `[profile]` tables are dropped from its `Cargo.toml`, as their files are not copied and a dependency's profiles do not apply.

Why a copy: the same as fontdb's. The parser reads `HOME` (for `~`) and the variable a `prefix="xdg"` folder names (`XDG_DATA_HOME`, `XDG_CACHE_HOME`, `XDG_CONFIG_HOME`) with `std::env::var`, in the search that runs on a worker.

What was changed (nothing else):

- `src/types/dir.rs`: `config_home(env)` and `expand_tilde(path, env)` read `HOME` through `env`; the macro that makes `calculate_path` also makes `calculate_path_with(&self, config_file_path, env: &dyn Fn(&str) -> Option<String>)`, which reads the `XDG_*` variable through `env`; `calculate_path(p)` calls it with `std::env::var`.
- `src/types/document.rs`: `FontConfig::merge_config_with(&mut self, path, env)` holds the old body of `merge_config`, every `calculate_path` there and the recursion through `include` going through `env`; `merge_config(path)` calls it with `std::env::var`.

To move to a newer fontconfig-parser: copy its `src/`, `Cargo.toml` and licence file over this folder, drop the tables above, reapply the two changes (`grep -rn "std::env" src` must find only the two lines that make the old entry points), and run the tests named for fontdb.

## Noto Sans and Noto Sans Mono (`fonts/`)

The open faces the library draws SVG text with when a machine lacks what a text asks for (`src/image/fonts.rs`): a server or a slim container can have no fonts at all. They are built into the library and used in place, so nothing is unpacked or installed. SIL Open Font License 1.1, in `fonts/OFL.txt`. The files are the unhinted TTFs of the Noto releases as they are, with no change; a drawing has no use for hinting, and it makes the files larger.

| File | Release | SHA-256 |
|---|---|---|
| `NotoSans-Regular.ttf` | `NotoSans-v2.015` | `f3961a9cde016d41a4879aecda1474d3a36d6bf54fa0e4643de029cc2248b0e8` |
| `NotoSans-Bold.ttf` | `NotoSans-v2.015` | `87cb2d84472a7d66da659ee47b6cdb9552326e8c128245231f191b6ac72529d9` |
| `NotoSans-Italic.ttf` | `NotoSans-v2.015` | `678288f868807d4d64a6f3b51466871d117d915780381ce9d0ed4b3bcbd06d37` |
| `NotoSansMono-Regular.ttf` | `NotoSansMono-v2.014` | `87f8ce0522a6c99b743ee5fc75b4073cfdd575639119672828b7b9944b65b4f4` |

The releases are at <https://github.com/notofonts/latin-greek-cyrillic/releases>; each file is `unhinted/ttf/` in its zip. They cover Latin, Greek and Cyrillic. Other scripts need a font on the machine: without one a character shows as the box of a missing glyph.

## Liberation Serif, Noto Sans Arabic and Noto Sans Hebrew (`fonts/`)

Three more faces built into the library, used in place like the ones above (`src/image/fonts.rs`). SIL Open Font License 1.1; the licence of Liberation Serif is `fonts/OFL-Liberation.txt` (its authors in `fonts/AUTHORS-Liberation.txt`), those of the Noto faces `fonts/OFL-NotoSansArabic.txt` and `fonts/OFL-NotoSansHebrew.txt`. The files are the unhinted TTFs as they are, with no change.

| File | Source | SHA-256 |
|---|---|---|
| `LiberationSerif-Regular.ttf` | liberation-fonts 2.1.5 | `058ea80864aef09a23f45cbec2bb5400bc3dfbdea01c3f10538a21fcb497fb74` |
| `LiberationSerif-Bold.ttf` | liberation-fonts 2.1.5 | `d754ba427cfe0bca54ae052384baa8f842da5bd6550ad4da024ac441e7a7d5ce` |
| `LiberationSerif-Italic.ttf` | liberation-fonts 2.1.5 | `0e3dea9f8d613e006ccfa62201f33e265d19167bd0907725c3e145368b04fc2e` |
| `NotoSansArabic-Regular.ttf` | notofonts site repository, commit `1daf901bd023a3811498e0b7e7284694ae06307e` (NotoSansArabic-v2.013) | `bd86ca02f087d7f3c3788ba458fb6b73744c7639ed276b8d870dba6def6c40d0` |
| `NotoSansHebrew-Regular.ttf` | notofonts site repository, commit `1daf901bd023a3811498e0b7e7284694ae06307e` (NotoSansHebrew-v3.001) | `04272f5600d0ec816d31d0df73b23aa8d3501ea359ebe820da31c11ffcf00853` |

The Liberation files are in <https://github.com/liberationfonts/liberation-fonts/files/7261482/liberation-fonts-ttf-2.1.5.tar.gz> (SHA-256 `7191c669bf38899f73a2094ed00f7b800553364f90e2637010a69c0e268f25d0`), the Noto ones at `fonts/<Family>/unhinted/ttf/` of <https://github.com/notofonts/notofonts.github.io>.

Liberation Serif is the face of `Times`, `Times New Roman` and `serif` only on a machine that has no serif face and no metric clone of Times New Roman (it has the same advances as Times New Roman, so a label sized for one fits the other). The Arabic and Hebrew faces come last in the database: a machine's own face with the character is used first, and a script with neither is drawn from these instead of boxes. Every other script (Han, Hiragana, Katakana, Hangul, emoji and the Indic, South East Asian, Georgian, Armenian and Ethiopic scripts) is not shipped: the library says which are missing in its answer and the plugin fetches them on first need (`lua/jupynvim/notebook/image_fonts.lua`, `fetch_fonts = false` turns it off), each file at a pinned commit with its SHA-256.
