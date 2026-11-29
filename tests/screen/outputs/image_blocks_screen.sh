#!/usr/bin/env bash
# The block characters of text mode on a real screen: tmux, a real nvim
# with the real library, the picture drawn as text, and the screen read back
# with its colours (capture-pane -p -e).
#
# Other plugins hold so many of Neovim's 20,000 highlight groups that text
# mode may take no further id. A cell that gets no group is drawn in the
# terminal's default colours as the block character of the library's answer
# (PREPARE bit 4), and a cell that got groups keeps its colours. Every case is
# an editor of its own with the table of groups set first, a notebook of two
# pictures (plot.png 64 x 24 cells, photo.jpg 48 columns wide), and the rows the
# pipeline made recorded as the pictures were taken in: each is looked for on
# the screen cell for cell, with the colours the cell has there.
#
#   plot17960   17,960 groups first: every row of plot.png on screen is the
#               library's characters, no cell of it carries a colour of the
#               pipeline, and each column of the plot area holds a cell that
#               is not a full block
#   photo17960  photo.jpg: rows equal cell for cell, no row blank, and the
#               three shades all occur
#   light       the same two over a light canvas (set background=light): the
#               paper of the plot is spaces and each column of its plot area
#               holds a character that is not a space
#   blue17960   17,960 groups first, the first picture a matplotlib figure of
#               pure blue on nothing (blocks_fig_blue_transparent.png, about as
#               bright as the dark canvas): its rows on the screen cell for cell
#               and at least 250 cells inside its axes not a space
#   plain3600   3600 groups first: every cell of both pictures is the upper
#               half in its colours and no PREPARE asked for the characters
#               (an ordinary session pays nothing)
#
#   bash tests/screen/outputs/image_blocks_screen.sh [case names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

pause() { perl -e "select(undef,undef,undef,$1)"; }

# make_pictures [FIRST]: nb.ipynb with FIRST (default plot.png, a 640 x 480 PNG) at 640 px (64 columns, 24 rows)
# and photo.jpg at 480 px (48 columns)
make_pictures() {
  python3 -I -B - "$WORK/nb.ipynb" "$ROOT/tests/fixtures/images" "${1:-plot.png}" <<'PY'
import json, sys, base64
out, dirn, first = sys.argv[1], sys.argv[2], sys.argv[3]
def cell(i, src, fname, mime, width):
    data = base64.b64encode(open(dirn + "/" + fname, "rb").read()).decode()
    return {"cell_type": "code", "id": i, "metadata": {}, "source": src, "execution_count": 1,
            "outputs": [{"output_type": "display_data", "metadata": {mime: {"width": width}},
                         "data": {mime: data, "text/plain": "<IPython.core.display.Image object>"}}]}
cells = [cell("c1", "plot", first, "image/png", 640), cell("c2", "photo", "photo.jpg", "image/jpeg", 480)]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "P", "language": "python"}}}, open(out, "w"))
PY
}

# write_init GROUPS BACKGROUND: the editor's init: other plugins' groups, the plugin in text mode, and the recorders
write_init() {
  cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
vim.o.termguicolors = true
vim.o.background = "$2"
-- another plugin's groups (a colour highlighter, a large scheme): the table holds $1 names
do
  local i = 0
  repeat
    i = i + 1
    vim.api.nvim_set_hl(0, "OtherPlugin_" .. i, { fg = i })
  until vim.fn.hlID("OtherPlugin_" .. i) >= $1
end
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1, image_renderer = "text" })
-- a cell of 10 x 20 pixels whatever the terminal says, so plot.png is 64 x 24 cells and photo.jpg 48 columns wide
require("jupynvim.notebook.image")._cell_override = { w = 10, h = 20 }
require("jupynvim.notebook.image").read_cell()
local Job = require("jupynvim.notebook.image_job")
local function blockch(k) return k == 0 and " " or vim.fn.nr2char(0x257f + k) end
_G.__made = {}      -- one line a row the pipeline made: kind, cols, rows, then a token a cell
_G.__flags = {}     -- the flags of every text PREPARE
_G.__bad = 0        -- cells with no group whose character is not the character of its byte
_G.__calls = { rows = 0, nil_rows = 0 }
do
  local real_prepare = Job.prepare
  Job.prepare = function(src, r, cb, o)
    if r.mode == "text" then _G.__flags[#_G.__flags + 1] = ("%d"):format(r.flags or 0) .. ":" .. ("%06x"):format(r.bg_rgb or 0) end
    return real_prepare(src, r, cb, o)
  end
  local orig = Job.text_rows
  Job.text_rows = function(res)
    local rows, hold, why = orig(res)
    if not rows then _G.__calls.nil_rows = _G.__calls.nil_rows + 1; return rows, hold, why end
    _G.__calls.rows = _G.__calls.rows + 1
    local kind = hold and "exact" or "fixed"
    local function snap(c)
      if hold then return c end
      local function st(v) return math.floor(v / 17 + 0.5) * 17 end
      return st(math.floor(c / 65536) % 256) * 65536 + st(math.floor(c / 256) % 256) * 256 + st(c % 256)
    end
    for r, runs in ipairs(res.runs) do
      local want = {}
      for _, run in ipairs(runs) do
        local p = ("%06x/%06x"):format(snap(run[2]), snap(run[3]))
        for _ = 1, run[1] do want[#want + 1] = p end
      end
      local t, col = {}, 0
      for _, ch in ipairs(rows[r]) do
        for i = 0, vim.fn.strchars(ch[1]) - 1 do
          col = col + 1
          if ch[2] == "Normal" then
            -- the character the answer's byte stands for, as this file's own sum
            local byte = res.blocks and res.blocks:byte((r - 1) * res.cols + col)
            local shown = vim.fn.strcharpart(ch[1], i, 1)
            if not byte or shown ~= blockch(byte) then _G.__bad = _G.__bad + 1 end
            t[#t + 1] = "B" .. shown
          else
            t[#t + 1] = want[col]
          end
        end
      end
      _G.__made[#_G.__made + 1] = kind .. "\t" .. res.cols .. "\t" .. res.rows .. "\t" .. table.concat(t, "\t")
    end
    return rows, hold, why
  end
end
function _G.__poll()
  local Image = require("jupynvim.notebook.image")
  local up = 0
  for _, img in pairs(Image._registry.imgs) do if img.state == "up" then up = up + 1 end end
  local f = io.open("$WORK/poll.tmp", "w"); f:write(("%d %d\n"):format(up, #_G.__made)); f:close()
  os.rename("$WORK/poll.tmp", "$WORK/poll")
end
function _G.__dump(dir)
  local f = io.open(dir .. "/made_rows.txt", "w")
  for _, row in ipairs(_G.__made) do f:write(row, "\n") end
  f:close()
  f = io.open(dir .. "/flags.txt", "w")
  f:write(table.concat(_G.__flags, " "), "\n")
  f:close()
  local Image = require("jupynvim.notebook.image")
  f = io.open(dir .. "/stats.txt", "w")
  f:write(("canvas %06x, the pipeline's scheme: %s, 'background' %s\n"):format(
    vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg or 0, Image.stats().scheme, vim.o.background))
  f:write(("text_rows: %d made rows, %d asked for characters first; cells whose character is not their byte's: %d; PREPAREs: %s\n"):format(
    _G.__calls.rows, _G.__calls.nil_rows, _G.__bad, table.concat(_G.__flags, " ")))
  f:write(("groups in the table now %d, JupynvimTx_ %d, JupynvimTf_ %d\n"):format(#vim.fn.getcompletion("", "highlight"),
    #vim.fn.getcompletion("JupynvimTx_", "highlight"), #vim.fn.getcompletion("JupynvimTf_", "highlight")))
  local msgs = vim.fn.execute("messages")
  f:write("E849 in :messages: " .. tostring(msgs:find("E849", 1, true) ~= nil) .. "\n")
  f:write(("nvim %s\n"):format(tostring(vim.version())))
  f:close()
end
LUA
}

# run_case NAME GROUPS BACKGROUND [FIRST]
run_case() {
  local name="$1" groups="$2" bg="$3" first="${4:-plot.png}" out="$WORK/out_$1"
  mkdir -p "$out"
  stop_session
  make_pictures "$first"
  write_init "$groups" "$bg"
  rm -f "$WORK/poll"
  tmux new-session -d -s "$S" -x 160 -y 90
  tmux set-option -t "$S" status off
  tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua nb.ipynb" Enter
  # both pictures up and their rows made (the count of made rows stops growing)
  local ready=0 i up made last=-1
  for i in $(seq 1 90); do
    pause 1
    tmux send-keys -t "$S" Escape ":lua __poll()" Enter
    pause 0.3
    if [ -f "$WORK/poll" ]; then
      up="$(cut -d' ' -f1 "$WORK/poll")"; made="$(cut -d' ' -f2 "$WORK/poll")"
      if [ "$up" -ge 2 ] && [ "$made" -ge 40 ] && [ "$made" = "$last" ]; then ready=1; break; fi
      last="$made"
    fi
  done
  [ "$ready" = 1 ] || fail_later "$name: the two pictures never came up (poll: $(cat "$WORK/poll" 2>/dev/null))"
  pause "${SETTLE:-3}"
  tmux capture-pane -p -e -t "$S" > "$out/open.ansi"
  tmux send-keys -t "$S" Escape ":lua __dump('$out')" Enter
  pause 2
  tmux send-keys -t "$S" Escape ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "$name: nvim did not quit within 15s of :qa!"
  stop_session
  # (JNV_BLOCKS_KEEP=DIR keeps each case's screen and recorded rows there)
  if [ -n "${JNV_BLOCKS_KEEP:-}" ]; then mkdir -p "$JNV_BLOCKS_KEEP/$name" && cp "$out"/* "$JNV_BLOCKS_KEEP/$name/"; fi
  python3 -I -B - "$name" "$out" "$groups" "$ROOT" "$first" <<'PY' | tee "$out/verdict.txt"
import re, sys
name, out, groups, first = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[5]
stats = open(out + "/stats.txt", encoding="utf-8").read().splitlines()
canvas = stats[0].split()[1].rstrip(",")
made = {}
for l in open(out + "/made_rows.txt", encoding="utf-8"):
    parts = l.rstrip("\n").split("\t")
    made.setdefault(int(parts[1]), []).append((int(parts[2]), parts[3:]))
# every picture's rows once (a picture drawn again repeats them): the last `rows` of its width. The first
# picture (plot.png unless the case names another) is the wider one (64 columns), the photograph the other.
def last_picture(cols):
    got = made.get(cols, [])
    if not got:
        return []
    n = got[-1][0]
    return [r for _, r in got[-n:]]
widths = sorted(made)
plot = last_picture(64)
photo = last_picture(48)
raw = open(out + "/open.ansi", encoding="utf-8", errors="replace").read()
SHAPES = {chr(c) for c in range(0x2580, 0x25a0)} | {" "}
lines = []
for line in raw.split("\n"):
    fg = bg = None
    toks = []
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
                    c = "%02x%02x%02x" % tuple(int(x) for x in p[i + 2:i + 5])
                    if v == "38": fg = c
                    # (the canvas colour written out is the default background all the same)
                    else: bg = None if c == canvas else c
                    i += 4
                elif v in ("38", "48") and i + 2 < len(p) and p[i + 1] == "5":
                    i += 2
                i += 1
            continue
        for ch in tok:
            if fg is None and bg is None:
                toks.append("B" + ch if ch in SHAPES else "?" + ch)
            elif ch == "▀":
                toks.append("%s/%s" % (fg, bg if bg is not None else canvas))
            else:
                toks.append("C" + ch)
    lines.append(toks)

def found(row):
    n = len(row)
    for toks in lines:
        t = toks + ["B "] * n     # (the screen drops the spaces at a line's end)
        for i in range(0, len(toks) + 1):
            if t[i:i + n] == row:
                return True
    return False

fails = 0
def check(label, cond, detail=""):
    global fails
    print(("ok " if cond else "FAIL ") + name + " " + label + ("" if cond else "  -- " + detail))
    if not cond:
        fails += 1

def chars(row): return [t[1:] for t in row if t.startswith("B")]
for label, rows, nrows in ((first, plot, 24), ("photo.jpg", photo, len(photo))):
    missing = [i for i, r in enumerate(rows) if not found(r)]
    check(f"{label}: {len(rows)} rows made, every one on the screen cell for cell with the colours it has there", len(rows) == nrows and nrows > 0 and not missing,
          f"{len(rows)} rows, not found: {missing[:6]}")
cells = [t for r in plot + photo for t in r]
blocks = [t for t in cells if t.startswith("B")]
coloured = [t for t in cells if not t.startswith("B")]
flags = open(out + "/flags.txt").read().split()
asked = [f for f in flags if int(f.split(":")[0]) & 16]
check("no cell drawn from a byte differs from its byte", "cells whose character is not their byte's: 0" in stats[1], stats[1])
if name == "plain3600":
    check("every cell of both pictures is the upper half in its colours", len(blocks) == 0 and all(t.count("/") == 1 for t in coloured) and len(coloured) == 24 * 64 + len(photo) * 48,
          f"{len(blocks)} cells without colour, {len(coloured)} in colour")
    check("no PREPARE asked for the characters", not asked and len(flags) == 2, " ".join(flags))
else:
    check("no cell of either picture carries a colour of the pipeline", len(coloured) == 0, f"{len(coloured)} cells in colour")
    # (the two pictures are prepared at once, so both first PREPAREs may start before either answer is read)
    check("each picture's rows came from a PREPARE with bit 4 (two of them) after one without it; the first PREPARE of the session carried no flag (the table's state was not known yet)",
          len(asked) == 2 and 3 <= len(flags) <= 4 and not int(flags[0].split(":")[0]) & 16, " ".join(flags))
    if name == "plot17960":
        ink = [[c for c in chars(r)] for r in plot]
        cols_ok = [all(r[c] == "█" for r in ink) for c in range(9, 59)]
        check("each column of the plot area holds a cell that is not a full block", not any(cols_ok), f"full-block-only columns: {[9 + i for i, v in enumerate(cols_ok) if v]}")
        full = sum(c == "█" for r in ink for c in r) / (64 * 24)
        check("the paper of the plot is full blocks over the dark canvas (45 to 70 percent)", 0.45 <= full <= 0.70, f"{full:.3f}")
    if name == "photo17960":
        rows = [chars(r) for r in photo]
        blank = [i for i, r in enumerate(rows) if all(c == " " for c in r)]
        shades = {c for r in rows for c in r}
        check("no row of the photograph is blank", not blank, f"blank rows {blank}")
        check("the three shades all occur", {"░", "▒", "▓"} <= shades, "".join(sorted(shades)))
    if name == "light":
        ink = [chars(r) for r in plot]
        cols_ok = [all(r[c] == " " for r in ink) for c in range(9, 59)]
        check("each column of the plot area holds a character that is not a space", not any(cols_ok), f"blank columns: {[9 + i for i, v in enumerate(cols_ok) if v]}")
        blank = sum(c == " " for r in ink for c in r) / (64 * 24)
        check("the paper of the plot is spaces over the light canvas (45 to 70 percent)", 0.45 <= blank <= 0.70, f"{blank:.3f}")
        check("the canvas is light", int(canvas, 16) >= 0x808080 and "scheme: light" in stats[0], stats[0])
    if name == "blue17960":
        ink = [chars(r) for r in plot]
        inside = sum(1 for r in ink[3:21] for c in r[9:56] if c != " ") if len(ink) == 24 and all(len(r) == 64 for r in ink) else 0
        check("at least 250 cells inside the figure's axes (rows 4 to 21, columns 10 to 56) are not a space", inside >= 250, f"{inside} cells")
        check("the canvas is dark", int(canvas, 16) < 0x808080 and "scheme: dark" in stats[0], stats[0])
for l in stats:
    print("  " + l)
sys.exit(1 if fails else 0)
PY
  [ "${PIPESTATUS[0]}" -eq 0 ] || FAILS=$((FAILS + 1))
}

WANT=("$@")
want() { [ ${#WANT[@]} -eq 0 ] || [[ " ${WANT[*]+"${WANT[*]}"} " == *" $1 "* ]]; }
want plot17960 && run_case plot17960 17960 dark
want photo17960 && run_case photo17960 17960 dark
want light && run_case light 17960 light
want plain3600 && run_case plain3600 3600 dark
want blue17960 && run_case blue17960 17960 dark blocks_fig_blue_transparent.png
finish "image blocks screen"
