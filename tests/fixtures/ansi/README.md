# ANSI output corpus

`corpus.json` holds the output texts that `tests/spec/outputs/outtext_spec.lua` builds with both output builders (the library's, as a full record and as window records for seven head and tail pairs, and the Lua fallback in `lua/jupynvim/notebook/outtext.lua`). The two must give the same rows for every entry and every row a record has, byte for byte, with the same row count, the same last visible row and the same hidden rows: output rows are real buffer lines, and a text that differs with and without the library would rewrite them and break the undo file.

The file is a list of objects:

| field | meaning |
|---|---|
| `name` | unique, says what the text is |
| `source` | `captured` (the python3 kernel), `IJulia 1.12 capture` or `IRkernel capture` (real Julia and R kernels), or `authored` |
| `channel` | every captured entry: `stdout`, `stderr`, `result` (text/plain of a result), `traceback` (the joined traceback of an error), `message` (`ename: evalue`) |
| `code` | every captured entry: the cell that was run |
| `text` | the output text, with real ESC bytes (JSON writes them as `\u001b`) |

## Regenerating

`capture.py` writes the whole file. It starts the python3 kernel of the test environment through `jupyter_client` and needs the test kernel's python (ipykernel, tqdm, pip and setuptools) and `7z` on the PATH:

```
bash -c 'source tests/lib/suite/test_env.sh; "$JNV_KERNEL_PYTHON" tests/fixtures/ansi/capture.py'
```

Run it by hand, never from the suite. Entries that hold a timing (the tqdm bars) change with each run; the committed file is the one the spec was written against, and a few spec checks name entries and rows (`status_repr`, `ipython_zero_division_traceback`, `tqdm_to_stdout`, `pip_style_progress`, `progress_row_cleared`, `progress_row_cleared_then_text`, `row_cleared_before_carriage_return`, the `ijulia_*` and `irkernel_*` entries). It cannot start a Julia or R kernel: it keeps the `IJulia 1.12 capture` and `IRkernel capture` entries that the file on disk holds, and stops when it holds none of either.

## Captured entries (source `captured`)

Captured on 2026-11-01 on macOS arm64 with Python 3.14.4, ipykernel 7.1.0, IPython 9.6.0, jupyter_client 8.6.3 and tqdm 4.70.0. The text is exactly what the kernel sent: the joined text of one stream name, the `text/plain` of the result, the traceback entries joined with a line feed (what the output builder does with them) and the error line.

- IPython errors, `traceback` and `message` each: `1/0`, a `NameError`, a `SyntaxError`, a `ValueError` whose message holds `ESC[31m...ESC[0m`, an exception raised from another one, a `RecursionError`. IPython colors its tracebacks with red names, cyan and green locations and a yellow background for the failing expression.
- `status_repr`: the repr of a small `Status` class, `ESC[31mred ESC[0m and ESC[1;32mbold green ESC[0m`, the example the feature's reference render is made from.
- `print_16_colors`, `print_256_colors`, `print_truecolor`, `print_attributes`: lines of every color form and attribute (bold, dim, italic, underline, blink, reverse, hidden, strike, double underline, overline, curly underline, underline color).
- `erase_line_and_column`, `cursor_movement`, `alternate_screen_and_private_modes`, `window_title_osc`: sequences that are removed with no effect on the text.
- `shell_printf` (a `!printf` shell line, which ends its line with CR LF), `tput_sgr0` (what `tput sgr0` writes), `osc8_link_ended_by_bel`, `osc8_link_ended_by_st`, `kitty_graphics_apc`.
- `tqdm_to_stdout`, `tqdm_to_stderr`, `pip_style_progress`, `carriage_return_counter`: carriage returns that redraw a row.
- `progress_row_cleared`, `progress_row_cleared_then_text`, `row_cleared_before_carriage_return`: a program that clears its own row, the loop `print(f'\rprocessing {i}', end='', flush=True)` ended by `print('\r\033[K', end='')` or `print('\r\033[Kdone')`, and `print('working', end='', flush=True)` ended by `print('\033[2K', end='\r', flush=True)`. A terminal shows nothing (or `done`) and so must the rows. Added on 2026-11-05 with the same versions, by running these three cases of `capture.py` alone, so the rest of the file stands as it was.
- `sevenzip_progress`, `pip_spinner`: what the real `7z a` (p7zip 17.05, its counter drawn with 2,020 backspaces) and the real `pip install` of a small local package (pip 26.0.1, `-\b \b` spinners) write on the pty IPython's `!` gives them, captured on 2026-11-05. One thing is changed: the local path after `Stored in directory:` is `/cache/wheels`.
- `keras_style_progress`: the frames keras' `Progbar` writes (`\b` for the whole bar, `\r`, the next bar), `bell_in_text`: `print("ding\a dong")` and a bell alone.
- `logging_with_colorlog_codes`: a `logging` handler whose format string holds the codes colorlog writes (typed in literally, colorlog itself is not used).
- `stderr_colored`, `plain_stderr_line`, `crlf_line_endings`, `unicode_in_color` (CJK, emoji, a combining mark, Hebrew and Arabic text inside colors), `blank_with_colors`, `long_line_with_one_color`, `many_colored_rows`.

## Real Julia and R kernels (sources `IJulia 1.12 capture` and `IRkernel capture`)

Captured on 2026-11-04 (the DataFrame entries on 2026-11-05) on macOS arm64 from the kernelspecs `julia-1.12` (Julia 1.12.1 with IJulia 1.34.4) and `ir` (R 4.5.3 with IRkernel 1.3.2 and cli 3.6.6), both as installed on the machine. Made by hand, never by the suite: a notebook of these cells was opened in Neovim in a tmux pane through `tests/lib/outputs/osc4_pty.py` with the plugin and the test environment (`tests/lib/suite/test_env.sh`, so nothing is written to the user's own state), the cells were run one after another, each only after the previous cell had gone idle, the screen was read with `capture-pane -e` (the colors on it, no `^[`, the footer `Julia` or `R`), the notebook was saved, and the saved outputs were copied here as they stand: the text of a stream, the `text/plain` of a result, the traceback entries joined with a line feed, `ename: evalue`.

- `ijulia_printstyled_red` and `ijulia_printstyled_bold`: `printstyled("red\n"; color = :red)` writes `ESC[31m` ended by `ESC[39m`, `printstyled("bold\n"; bold = true)` writes `ESC[0m ESC[1m` ended by `ESC[22m`.
- `ijulia_error_traceback` and `ijulia_error_message`: `error("boom")` arrives as a `LoadError` whose traceback holds the message, `Stacktrace:` and frames with light black locations (`ESC[90m`) and an underlined cell position (`ESC[4m`).
- `ijulia_matrix_result`: `[1 2; 3 4]`, the plain text of a result.
- `ijulia_warn_macro` and `ijulia_info_macro`: `@warn` and `@info`, yellow and cyan bold prefixes (`ESC[33m ESC[1m`, `ESC[36m ESC[1m`) ended by `ESC[22m ESC[39m`, the location light black.
- `ijulia_dataframe_result` and `ijulia_dataframe_missing_result`: the `text/plain` of a DataFrame result, `DataFrame(a = [1, 2, 3], b = ["x", "y", "z"])` (after `using DataFrames`) and `DataFrame(a = [1, missing], b = ["x", missing])`, the example of #42: the title and each header cell are bold (`ESC[1m` ended by `ESC[0m`), the type cells and each `missing` are light black (`ESC[90m`), the bars, rules and data are plain. These two were captured on 2026-11-05 the same way with DataFrames 1.8.2 and PrettyTables 3.5.1, installed in a project that exists only for the capture (a Julia project of its own and its own package depot, first on `JULIA_LOAD_PATH`, with the machine's environment behind it for IJulia). The kernel also sent `text/html` and `text/latex` for the result and, on that first load, precompile messages; only the `text/plain` is kept here. The multiplication sign, the vertical bar and the table rules are multi-byte, so their byte columns count in the spans `tests/spec/outputs/outtext_spec.lua` expects.
- `ijulia_dataframe_long_result` and `ijulia_dataframe_wide_result`: frames too large for the kernel's display, `DataFrame(a = 1:1000, b = string.(1:1000))` and `DataFrame(reshape(collect(1:120), 3, 40), :auto)`, captured the same way: the cells left out are plain ellipsis cells (`⋮`, `⋯`, 3 bytes each), and the last row, `979 rows omitted` or `30 columns omitted`, is cyan (`ESC[36m` ended by `ESC[0m`).
- `ijulia_nested_error_traceback`, `ijulia_nested_error_message` and `ijulia_world_age_warning`: an error two calls deep, with bold function names and type annotations (`ESC[0m ESC[1m ... ESC[22m`), magenta module names (`ESC[35m`), and the plain stderr text Julia 1.12 prints beside it for functions defined in one cell.
- `irkernel_cat_red`: `cat("\033[31mred\033[0m\n")`.
- `irkernel_message`: `message("note")`, plain stderr text that ends with two line feeds.
- `irkernel_stop_traceback` and `irkernel_stop_message`: `stop("boom")`, plain text (IRkernel colors nothing in an error).
- `irkernel_cli_alerts`: the cli alerts with `options(cli.num_colors = 256)`, a green tick, a cyan information sign, a yellow `!` and a red cross (`ESC[32m`, `ESC[36m`, `ESC[33m`, `ESC[31m`, each ended by `ESC[39m`).
- `irkernel_cli_hyperlink_and_styles`: cli with `options(cli.hyperlink = TRUE)`: an OSC 8 hyperlink ended by BEL, bold, italic and bright red (`ESC[91m`).
- `irkernel_warning`: `warning("careful")`, plain stderr text.

## Authored entries (source `authored`)

Written by hand from forms the named producer is known to send; none is a recording of a kernel.

- `rich_*`: the sequences the rich library writes: `1;31` bold red, `2` faint, `3` italic, `4` underline, `38;5;n`, `38;2;r;g;b` and `48;2;r;g;b`, a box table, a live redraw with a hidden cursor (`ESC[?25l`), CR and `ESC[2K`, and a traceback frame.
- `cut_*`: what a chunk boundary leaves at the end of a text: an ESC alone, a CSI that stops after its introducer or its parameters, an OSC, DCS or APC string with no end, an nF sequence cut after its first byte. Two entries put the cut in front of more text.
- `sequence_spans_a_line_feed`, `osc_spans_a_line_feed`: a sequence is never continued after a line feed.
- `style_carries_across_rows`, `style_then_cr_overwrite`, `only_resets`, `sgr_with_empty_and_large_parameters`, `sgr_colon_forms`, `private_and_intermediate_csi`: the SGR parameter rules of the output builder (empty parameters, a number past 65,535, `38;5;256`, a missing group, the colon forms of 38, 48, 58 and 4, the private and intermediate forms that are not colors).
- `c1_bytes_are_text`: bytes that look like controls but stay text (UTF-8 for the 8-bit C1 characters). `c0_controls_removed`: BEL, DEL, NUL, vertical tab and form feed, which the row rule removes, and a backspace, which takes what stands before it.
- `conda_spinner`, `overstrike_bold_and_underline`, `rubout`, `backspace_through_colors`, `backspace_over_wide_characters`, `more_backspaces_than_the_row_holds`: backspaces as conda and `man` write them, the terminal's rubout, and where they stop (colors, whole characters, the row start).
- `blank_rows_with_escapes`, `only_a_carriage_return`, `only_line_feeds`, `empty`, `whitespace_only`: the blank rule.
- `scan_001` and on: every literal that the escape scan tests and the row rule tests of `core/native/src/outtext/{scan.rs,mod.rs}` pass to their checks (the `end(b"...")`, `sgr_params`, `check_build`, `r("...")`, `rows("...")` and `doc("...")` calls), read from those files when `capture.py` runs; literals that are not valid UTF-8 are left out (the spec's fuzz section builds raw bytes itself).

## Screen test fixtures

`tests/screen/outputs/ansi_screen.sh` (a real Neovim in a tmux pane) reads only these committed files:

- `corpus.json`: S13 reads the text of `ijulia_dataframe_result` from it and saves it in a notebook as an `execute_result` with `text/plain` only (the Julia kernelspec, no kernel runs), so the screen shows #42's own content with no Julia installed, from the one corpus file.
- `ansi_demo.ipynb`: the two cells of the reference renders, `class Status:` with a `__repr__` that returns `red and bold green` in escape codes, and `x = 1`. Python kernelspec, no outputs.
- `ansi_today.png`, `ansi_proposed.png`: the reference renders of the screen before and after the feature (1308x800, 100x24 cells at 13x33 px, padding 4). The before picture is compared with the harness's own render of the demo screen on a tree without the feature (`ANSI_SCREEN_BEFORE=1 bash tests/screen/outputs/ansi_screen.sh 0`: SSIM at least 0.97 over the picture and 0.93 in each 33 px row band); the after picture gives the colors the output row's glyphs must have.
- `tokyonight_moon.palette`: the 16 terminal colors the OSC 4 wrapper answers with (`tests/lib/outputs/osc4_pty.py`), TokyoNight Moon's, one `N #rrggbb` per line.
- `user_look.json`: the 1,155 highlight groups of a Tokyo Night Storm look with a transparent background, leaving out what tokyonight defines for completion menus and inline suggestions, as `nvim_get_hl(0, {})` returns them (attributes and links, colors as `#rrggbb`). `make_user_look.sh` writes it from a tokyonight.nvim checkout that is only read (`TOKYONIGHT_DIR`, default `~/.local/share/nvim/lazy/tokyonight.nvim`) and fails unless the 70 groups of `tests/fixtures/palette/user_hl.json` match what it dumps. Run it by hand, never from the suite.
