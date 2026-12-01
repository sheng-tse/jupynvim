#!/usr/bin/env bash
# Text mode on a real screen: tmux, a real nvim with the real library, a stored notebook with plot.png (640 x 480,
# 64 columns by 24 rows of cells at the 10 x 20 pixel cell this test sets), and the screen read back with its
# colours (capture-pane -p -e). The half-block rows of the picture are compared cell for cell with the golden
# tests/fixtures/images/text_golden.ansi: every cell the colour of its upper half and of its lower half, in true colour.
#
#   renderer   image_renderer = "text": the picture is half blocks
#   plain      the default renderer in a terminal that does not speak the Kitty graphics protocol (TERM=screen, none
#              of the variables of Ghostty or kitty, as under mosh): the terminal is asked, gives no answer, and the same
#              rows are chosen without any option
#   nokitty    the same terminal, and the escapes the terminal receives hold the one question (a=q) and no other
#              graphics command
#   switch     :JupynvimImageMode text on a notebook whose picture is up as placeholder cells: the half-block rows
#              are the golden's; :JupynvimImageMode placeholder: the placeholder cells are back and no half block
#   mask_ph    an SVG whose drawing lacks a face (its font pack is not there), fetch_fonts = false: the picture's
#              placeholder rows show and the cell keeps its frame (see run_mask)
#   mask_text  the same SVG in text mode with a fetch that fails: its half-block rows show and the cell keeps its frame
#   mask_land  the same in text mode with a fetch that lands (a curl that copies a face of the fixtures, pinned by its
#              SHA-256): the picture is drawn again once, and that new picture is what the screen shows, in its frame
#
# The golden is a normal form of what the screen holds: one line a row, each cell
# ESC[38;2;R;G;Bm ESC[48;2;R;G;Bm U+2580. JNV_TEXT_GOLDEN_UPDATE=1 writes it from this run's screen (then look at it:
# `cat` it in a terminal, or tests/lib/outputs/ansi_to_png.py).
#
#   bash tests/screen/outputs/image_text_screen.sh [case names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

pause() { perl -e "select(undef,undef,undef,$1)"; }
GOLDEN="$ROOT/tests/fixtures/images/text_golden.ansi"

make_notebook() {
  python3 -I -B - "$WORK/nb.ipynb" "$ROOT/tests/fixtures/images/plot.png" <<'PY'
import json, sys, base64
out, png = sys.argv[1], sys.argv[2]
data = base64.b64encode(open(png, "rb").read()).decode()
cells = [{"cell_type": "code", "id": "c1", "metadata": {}, "source": "plot", "execution_count": 1,
          "outputs": [{"output_type": "display_data", "metadata": {"image/png": {"width": 640}},
                       "data": {"image/png": data, "text/plain": "<IPython.core.display.Image object>"}}]}]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}}, open(out, "w"))
PY
}

# write_init SETUP [hand]: the editor's init. A canvas colour of the test's own, so the picture's cells never depend on a
# colour scheme, and a recorder of what the editor writes to the terminal. With `hand` the medium is taken by hand once
# the terminal is attached (the cases of placeholder cells: a tmux session with no client has no terminal behind it to
# answer the questions, and no answer within the timeout means text mode, which is not what they look at).
write_init() {
  cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
vim.o.termguicolors = true
vim.o.background = "dark"
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1$1 })
vim.api.nvim_set_hl(0, "Normal", { bg = "#14161b", fg = "#c8ccd4" })
-- a cell of 10 x 20 pixels whatever the terminal says: plot.png is 64 columns by 24 rows
require("jupynvim.notebook.image")._cell_override = { w = 10, h = 20 }
require("jupynvim.notebook.image").read_cell()
-- a tmux session with no client has no terminal behind it: the status request the plugin sends before an upload
-- (Neovim 0.11, where the editor cannot ask the terminal itself) is never answered, and the placeholder picture of
-- the switch case would wait for it. Markers off is what the plugin itself does for a terminal that is known not
-- to answer them.
require("jupynvim.notebook.image")._mark_off = true
$([ "${2:-}" = hand ] && echo 'do local I = require("jupynvim.notebook.image"); vim.api.nvim_create_autocmd("UIEnter", { once = true, callback = function() I.set_medium("direct") end }) end')
_G.__graphics = 0
do
  local real = vim.api.nvim_ui_send
  vim.api.nvim_ui_send = function(s)
    if s:find("\27_G", 1, true) or s:find("\27Ptmux;\27\27_G", 1, true) then
      _G.__graphics = _G.__graphics + 1
      _G.__first = _G.__first or vim.inspect(s:sub(1, 80))
    end
    return real(s)
  end
end
function _G.__poll()
  local Image = require("jupynvim.notebook.image")
  local up = 0
  for _, img in pairs(Image._registry.imgs) do if img.state == "up" then up = up + 1 end end
  local f = io.open("$WORK/poll.tmp", "w"); f:write(("%d\n"):format(up)); f:close()
  os.rename("$WORK/poll.tmp", "$WORK/poll")
end
function _G.__dump(dir)
  local Image = require("jupynvim.notebook.image")
  local f = io.open(dir .. "/stats.txt", "w")
  f:write(("renderer %s\n"):format(Image.renderer()))
  f:write(("graphics writes %d\n"):format(_G.__graphics))
  f:write(("first graphics write %s\n"):format(tostring(_G.__first)))
  f:write(("supported %s\n"):format(tostring(Image.supported())))
  f:write(("nvim %s\n"):format(tostring(vim.version())))
  f:close()
end
LUA
}

# normal NAME FILE: the half-block rows of a capture, one line a row, in true colour (the golden's form), to stdout
normalise() {
  python3 -I -B - "$1" <<'PY'
import re, sys
raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
def rows(raw):
    for line in raw.split("\n"):
        fg = bg = None
        cells = []
        for tok in re.split(r"(\x1b\[[0-9;]*m)", line):
            if tok.startswith("\x1b["):
                p = tok[2:-1].split(";")
                if p == [""]:
                    p = ["0"]
                i = 0
                while i < len(p):
                    v = p[i]
                    if v == "0": fg = bg = None
                    elif v == "39": fg = None
                    elif v == "49": bg = None
                    elif v in ("38", "48") and i + 4 < len(p) and p[i + 1] == "2":
                        c = tuple(int(x) for x in p[i + 2:i + 5])
                        if v == "38": fg = c
                        else: bg = c
                        i += 4
                    elif v in ("38", "48") and i + 2 < len(p) and p[i + 1] == "5":
                        i += 2
                    i += 1
                continue
            for ch in tok:
                if ch == "▀" and fg is not None and bg is not None:
                    cells.append("\x1b[38;2;%d;%d;%dm\x1b[48;2;%d;%d;%dm▀" % (fg + bg))
        if cells:
            yield "".join(cells) + "\x1b[0m"
for r in rows(raw):
    print(r)
PY
}

# pane_run NAME COMMAND: COMMAND run by the pane's shell, typed as `sh FILE` with FILE in $WORK holding it. A line
# typed before the shell has started its line editor goes through the terminal's canonical mode, which keeps at most
# MAX_CANON bytes (1024 on macOS): the launch line with a GitHub runner's PATH (about 900 bytes, which mask_text and
# mask_land put in front of their own bin) was cut there, the shell ran its pieces ("syntax error near unexpected
# token") and the editor never started. The typed line stays short whatever COMMAND holds.
pane_run() {
  printf '%s\n' "$2" > "$WORK/launch_$1.sh"
  tmux send-keys -t "$S" "sh $WORK/launch_$1.sh" Enter
}

run_case() {
  local name="$1" setup="$2" envs="$3" out="$WORK/out_$1"
  mkdir -p "$out"
  stop_session
  make_notebook
  write_init "$setup"
  rm -f "$WORK/poll"
  tmux new-session -d -s "$S" -x 120 -y 40
  tmux set-option -t "$S" status off
  pane_run "$name" "cd $WORK && $envs XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua nb.ipynb"
  local ready=0 i up
  for i in $(seq 1 90); do
    pause 1
    tmux send-keys -t "$S" Escape ":lua __poll()" Enter
    pause 0.3
    if [ -f "$WORK/poll" ]; then
      up="$(cut -d' ' -f1 "$WORK/poll")"
      if [ "$up" -ge 1 ]; then ready=1; break; fi
    fi
  done
  [ "$ready" = 1 ] || fail_later "$name: the picture never came up"
  pause 3
  tmux capture-pane -p -e -t "$S" > "$out/screen.ansi"
  tmux send-keys -t "$S" Escape ":lua __dump('$out')" Enter
  pause 1
  tmux send-keys -t "$S" Escape ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "$name: nvim did not quit within 15s of :qa!"
  stop_session
  normalise "$out/screen.ansi" > "$out/rows.ansi"
  if [ -n "${JNV_TEXT_GOLDEN_UPDATE:-}" ] && [ "$name" = renderer ]; then cp "$out/rows.ansi" "$GOLDEN"; fi
  local n
  n="$(wc -l < "$out/rows.ansi" | tr -d ' ')"
  if [ ! -f "$GOLDEN" ]; then fail_later "$name: no golden at $GOLDEN"; return; fi
  if cmp -s "$out/rows.ansi" "$GOLDEN"; then
    echo "ok $name: the $n half-block rows on the screen equal the golden cell for cell"
  else
    fail_later "$name: the rows on the screen ($n) differ from the golden"
    diff <(cat -v "$GOLDEN" | head -40) <(cat -v "$out/rows.ansi" | head -40) | head -10 >&2
  fi
  case "$name" in
    renderer) grep -q "^renderer text" "$out/stats.txt" || fail_later "$name: the renderer is not text: $(head -1 "$out/stats.txt")" ;;
    plain|nokitty)
      grep -q "^renderer text" "$out/stats.txt" || fail_later "$name: no automatic text mode: $(head -3 "$out/stats.txt" | tr '\n' ' ')"
      grep -q "^supported false" "$out/stats.txt" || fail_later "$name: the terminal counts as supporting graphics: $(cat "$out/stats.txt" | tr '\n' ' ')"
      ;;
  esac
  if [ "$name" != renderer ]; then
    # a terminal that names nothing is asked, once, and the silence makes it text mode: one write, the three questions
    # (a=q), nothing else ("No answer within the timeout means no graphics: text mode")
    grep -q "^graphics writes 1$" "$out/stats.txt" && grep -q "^first graphics write .*a=q" "$out/stats.txt" \
      || fail_later "$name: the editor wrote more than the one question: $(grep 'graphics' "$out/stats.txt" | tr '\n' ' ')"
    echo "ok $name: renderer text, supported() false, the question the only graphics write"
  fi
}

# switch: the command in a live notebook, both ways, read from the screen
run_switch() {
  local name=switch out="$WORK/out_switch"
  mkdir -p "$out"
  stop_session
  make_notebook
  write_init '' hand
  rm -f "$WORK/poll"
  tmux new-session -d -s "$S" -x 120 -y 40
  tmux set-option -t "$S" status off
  pane_run "$name" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua nb.ipynb"
  local i up ready=0
  for i in $(seq 1 90); do
    pause 1
    tmux send-keys -t "$S" Escape ":lua __poll()" Enter
    pause 0.3
    if [ -f "$WORK/poll" ] && [ "$(cut -d' ' -f1 "$WORK/poll")" -ge 1 ]; then ready=1; break; fi
  done
  [ "$ready" = 1 ] || fail_later "$name: the picture never came up"
  pause 3
  tmux capture-pane -p -e -t "$S" > "$out/placeholder.ansi"
  # to text: wait for the half blocks
  tmux send-keys -t "$S" Escape ":JupynvimImageMode text" Enter
  for i in $(seq 1 60); do
    pause 1
    tmux capture-pane -p -e -t "$S" > "$out/text.ansi"
    [ "$(grep -c "▀" "$out/text.ansi")" -ge 20 ] && break
  done
  pause 2
  tmux capture-pane -p -e -t "$S" > "$out/text.ansi"
  # and back
  tmux send-keys -t "$S" Escape ":JupynvimImageMode placeholder" Enter
  for i in $(seq 1 60); do
    pause 1
    tmux capture-pane -p -e -t "$S" > "$out/back.ansi"
    [ "$(grep -c "▀" "$out/back.ansi")" -eq 0 ] && grep -q $'\xf4\x8e\xbb\xae' "$out/back.ansi" && break
  done
  pause 2
  tmux capture-pane -p -e -t "$S" > "$out/back.ansi"
  tmux send-keys -t "$S" Escape ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "$name: nvim did not quit within 15s of :qa!"
  stop_session
  normalise "$out/text.ansi" > "$out/rows.ansi"
  local n; n="$(wc -l < "$out/rows.ansi" | tr -d ' ')"
  cmp -s "$out/rows.ansi" "$GOLDEN" && echo "ok $name: after :JupynvimImageMode text the $n rows on the screen equal the golden" || fail_later "$name: after :JupynvimImageMode text the rows ($n) differ from the golden"
  if [ "$(grep -c "▀" "$out/placeholder.ansi")" -eq 0 ] && grep -q $'\xf4\x8e\xbb\xae' "$out/placeholder.ansi"; then echo "ok $name: before it the picture is placeholder cells and no half block"; else fail_later "$name: the picture was not placeholder cells before the command"; fi
  if [ "$(grep -c "▀" "$out/back.ansi")" -eq 0 ] && grep -q $'\xf4\x8e\xbb\xae' "$out/back.ansi"; then echo "ok $name: after :JupynvimImageMode placeholder the placeholder cells are back and no half block is left"; else fail_later "$name: the placeholder cells did not come back (half blocks: $(grep -c "▀" "$out/back.ansi"))"; fi
}

# mask_ph, mask_text: an SVG output whose drawing lacks a face (a CJK title on a machine with no CJK face, the answer a
# Linux library gives; here added to the library's answer by a wrapper of Job.prepare, as this Mac has the faces), and
# a second cell after it. With fetch_fonts = false (mask_ph) and with a fetch that fails (mask_text: a curl that
# exits 22) the picture shows with boxes for those characters, its six rows of 32 cells, and the cell keeps its frame:
# the bottom border with its count, and the next cell below it. With a fetch that lands (mask_land) the same holds for
# the picture drawn again with the pack.
run_mask() {
  local name="$1" setup="$2" envs="$3" out="$WORK/out_$1"
  mkdir -p "$out" "$WORK/bin"
  stop_session
  python3 -I -B - "$WORK/nb.ipynb" <<'PY'
import json, sys
svg = ('<svg xmlns="http://www.w3.org/2000/svg" width="320" height="120"><rect width="320" height="120" fill="#3060c0"/>'
       '<text x="10" y="70" font-size="40" fill="#ffffff">chart 图表</text></svg>')
cells = [{"cell_type": "code", "id": "c1", "metadata": {}, "source": "svg_plot()", "execution_count": 1,
          "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/svg+xml": svg, "text/plain": "<Figure>"}}]},
         {"cell_type": "code", "id": "c2", "metadata": {}, "source": "print('after')", "execution_count": 2,
          "outputs": [{"output_type": "stream", "name": "stdout", "text": "after\n"}]}]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}}, open(sys.argv[1], "w"))
PY
  local font="$ROOT/tests/fixtures/fonts/NotoSansCJKsc-Subset.otf"
  if [ "$name" = mask_land ]; then
    printf '#!/bin/sh\necho "$@" >> %s/curl.log\nout=""; prev=""\nfor a in "$@"; do if [ "$prev" = "-o" ]; then out="$a"; fi; prev="$a"; done\ncp %s "$out"\n' "$WORK" "$font" > "$WORK/bin/curl"
  else
    printf '#!/bin/sh\necho "$@" >> %s/curl.log\nexit 22\n' "$WORK" > "$WORK/bin/curl"
  fi
  chmod 755 "$WORK/bin/curl"
  local sha
  sha="$( { shasum -a 256 "$font" 2>/dev/null || sha256sum "$font"; } | cut -d' ' -f1)"
  if [ "$name" = mask_ph ]; then write_init "$setup" hand; else write_init "$setup"; fi
  cat >> "$WORK/init.lua" <<LUA
do
  local Job = require("jupynvim.notebook.image_job")
  local real = Job.prepare
  Job.prepare = function(src, r, cb, o)
    return real(src, r, function(res, err)
      if res and tostring(src):find("<svg", 1, true) then res.missing = 1 end
      cb(res, err)
    end, o)
  end
  -- the CJK pack is a face of the fixtures, pinned by its SHA-256 (the curl on PATH copies it)
  require("jupynvim.notebook.image_fonts").FETCH[0] = { name = "Test CJK", script = "test", size = 9172,
    files = { { url = "https://example.invalid/a.otf", sha256 = "$sha", file = "NotoSansCJKsc-Subset.otf" } } }
end
-- landed: the pack was drawn with once and every picture drawn again with it is up
function _G.__landed()
  local Image = require("jupynvim.notebook.image")
  local R = Image._registry
  local n, ok = 0, (R.stat.font_refreshes or 0) >= 1
  for _, e in pairs(R.entries) do
    if (e.fgen or 0) >= 1 then n = n + 1; ok = ok and e.img ~= nil and e.img.state == "up" and e.img.ih:find("|f1", 1, true) ~= nil end
  end
  local f = io.open("$WORK/landed.tmp", "w"); f:write(("%s %d %d\n"):format(tostring(ok and n >= 1), R.stat.font_refreshes or 0, n)); f:close()
  os.rename("$WORK/landed.tmp", "$WORK/landed")
end
LUA
  rm -f "$WORK/poll" "$WORK/curl.log" "$WORK/landed"
  tmux new-session -d -s "$S" -x 120 -y 40
  tmux set-option -t "$S" status off
  # (a data folder of the case's own: the fonts folder of one case is never another's)
  # (the exit status is printed after it, so a run whose editor ended early shows why in the pane's history)
  pane_run "$name" "cd $WORK && $envs XDG_STATE_HOME=$WORK/state XDG_DATA_HOME=$WORK/data_$name nvim -u $WORK/init.lua nb.ipynb; echo \"nvim exited \$?\""
  local i ready=0
  # 90 looks, held at the machine factor (a clamped runner draws more slowly)
  for i in $(seq 1 "$(jnv_mf_scale 90)"); do
    pause 1
    tmux send-keys -t "$S" Escape ":lua __poll()" Enter
    pause 0.3
    if [ -f "$WORK/poll" ] && [ "$(cut -d' ' -f1 "$WORK/poll")" -ge 1 ]; then ready=1; break; fi
  done
  if [ "$ready" != 1 ]; then
    fail_later "$name: the picture never came up"
    # what the case saw, for a run whose screens are not kept: the screen, the editor's messages, the poll, the fetches
    echo "EVIDENCE $name: poll '$(cat "$WORK/poll" 2>/dev/null)', curl calls: $(wc -l < "$WORK/curl.log" 2>/dev/null || echo 0)"
    tmux capture-pane -p -S - -t "$S" | grep -v '__poll()' | sed -n '1,40p' | sed "s/^/EVIDENCE $name history: /"
    tmux send-keys -t "$S" Escape ":redir! > $WORK/messages.txt | silent messages | redir END" Enter
    pause 1
    sed -n '1,30p' "$WORK/messages.txt" 2>/dev/null | sed "s/^/EVIDENCE $name messages: /"
  fi
  if [ "$name" = mask_land ]; then
    ready=0
    for i in $(seq 1 60); do
      tmux send-keys -t "$S" Escape ":lua __landed()" Enter
      pause 0.5
      if [ -f "$WORK/landed" ] && [ "$(cut -d' ' -f1 "$WORK/landed")" = true ]; then ready=1; break; fi
    done
    if [ "$ready" = 1 ]; then echo "ok $name: the pack landed and the picture drawn again with it is up ($(cat "$WORK/landed"))"; else fail_later "$name: the picture was not drawn again once the pack landed: $(cat "$WORK/landed" 2>/dev/null)"; fi
  fi
  pause 3
  tmux capture-pane -p -t "$S" > "$out/screen.txt"
  tmux send-keys -t "$S" Escape ":lua __dump('$out')" Enter
  pause 1
  tmux send-keys -t "$S" Escape ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "$name: nvim did not quit within 15s of :qa!"
  stop_session
  local cells n
  if [ "$name" != mask_ph ]; then cells="$(grep -c "▀" "$out/screen.txt")"; else cells="$(grep -c $'\xf4\x8e\xbb\xae' "$out/screen.txt")"; fi
  if [ "$cells" -eq 6 ]; then echo "ok $name: the picture is on the screen, its 6 rows"; else fail_later "$name: the picture is not on the screen: $cells rows of it, not 6"; fi
  if grep -q "╰─ \[1\] .*╯" "$out/screen.txt"; then echo "ok $name: the cell keeps its bottom border with its count"; else fail_later "$name: the cell lost its bottom border"; fi
  n="$(grep -n "svg_plot()" "$out/screen.txt" | head -1 | cut -d: -f1)"
  if [ -n "$n" ] && sed -n "${n}p" "$out/screen.txt" | grep -q "│ *$"; then echo "ok $name: the cell keeps its right border"; else fail_later "$name: the cell's first line has no right border"; fi
  if grep -q "print('after')" "$out/screen.txt"; then echo "ok $name: the next cell is below it"; else fail_later "$name: the next cell is not on the screen"; fi
  if [ "$name" != mask_ph ]; then
    grep -q "^renderer text" "$out/stats.txt" || fail_later "$name: the renderer is not text: $(head -1 "$out/stats.txt")"
    [ "$(wc -l < "$WORK/curl.log" 2>/dev/null | tr -d ' ')" = 1 ] && echo "ok $name: one fetch of the pack was made" || fail_later "$name: not one fetch of the pack"
  else
    [ -e "$WORK/curl.log" ] && fail_later "$name: fetch_fonts = false and a fetch was tried" || echo "ok $name: fetch_fonts = false: no fetch"
  fi
}

WANT=("$@")
want() { [ ${#WANT[@]} -eq 0 ] || [[ " ${WANT[*]+"${WANT[*]}"} " == *" $1 "* ]]; }
# a terminal that speaks no Kitty graphics: none of the variables the plugin looks for
NOKITTY="env -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR -u GHOSTTY_BIN_DIR -u GHOSTTY_SURFACE_ID TERM_PROGRAM=tmux TERM=screen"
want renderer && run_case renderer ', image_renderer = "text"' ""
want plain && run_case plain '' "$NOKITTY"
want nokitty && run_case nokitty ', image_renderer = "placeholder"' "$NOKITTY"
want switch && run_switch
want mask_ph && run_mask mask_ph ', image_renderer = "placeholder", fetch_fonts = false' ""
want mask_text && run_mask mask_text ', image_renderer = "text"' "PATH='$WORK/bin:$PATH'"
want mask_land && run_mask mask_land ', image_renderer = "text"' "PATH='$WORK/bin:$PATH'"
finish "image text screen"
