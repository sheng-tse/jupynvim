#!/usr/bin/env bash
# Regenerates user_look.json, the colorscheme look tests/screen/outputs/ansi_screen.sh applies: the
# highlight groups of a Tokyo Night Storm setup with a transparent background, as the
# user whose look the reference renders (ansi_today.png, ansi_proposed.png) show.
#
#   bash tests/fixtures/ansi/make_user_look.sh [OUT]       (OUT defaults to user_look.json here)
#
# Run it by hand, never from the suite. It needs the tokyonight.nvim plugin
# (TOKYONIGHT_DIR, default ~/.local/share/nvim/lazy/tokyonight.nvim), which is only
# read: a headless `nvim --clean -i NONE` puts it on the runtimepath and sets it up
# with style "storm", transparent = true, transparent floats and sidebars, and the
# few group overrides the user's own setup has (the comments, three Lua groups). Every
# group of nvim_get_hl(0, {}) that a notebook can draw is written, with its attributes
# and its link, colors as "#rrggbb". The state, cache and data dirs of that nvim are the test run's own
# (tests/lib/suite/test_env.sh), so nothing is written outside it.
#
# It fails unless the 70 groups of tests/fixtures/palette/user_hl.json (the user's
# live setup; the file's 71st entry, _palette_storm, is a color table) match what the
# dump holds: every foreground, background, bold, italic and underline of each group,
# and no such attribute the file does not name.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
source "$ROOT/tests/lib/suite/test_env.sh"
OUT="${1:-$HERE/user_look.json}"
export TOKYO_DIR="${TOKYONIGHT_DIR:-$HOME/.local/share/nvim/lazy/tokyonight.nvim}"
[ -f "$TOKYO_DIR/lua/tokyonight/init.lua" ] || { echo "FAIL make_user_look: no tokyonight.nvim in $TOKYO_DIR (set TOKYONIGHT_DIR)" >&2; exit 1; }
export USER_HL="$ROOT/tests/fixtures/palette/user_hl.json"
export LOOK_OUT="$OUT.tmp"
cat > "$JNV_RUN_ROOT/make_user_look.lua" <<'LUA'
vim.opt.runtimepath:prepend(os.getenv("TOKYO_DIR"))
vim.o.termguicolors = true
require("tokyonight").setup({
  style = "storm",
  transparent = true,
  styles = { floats = "transparent", sidebars = "transparent" },
  on_highlights = function(hl)
    hl.Comment = { fg = "#989898", italic = true }
    hl["@comment"] = { fg = "#989898", italic = true }
    hl["@function.lua"] = { fg = "#bb9af7" }
    hl["@variable.lua"] = { fg = "#c3e88d" }
    hl["@module.lua"] = { fg = "#42a38f", italic = true }
  end,
})
vim.cmd.colorscheme("tokyonight-storm")

local function hex(n) return string.format("#%06x", n) end
local all = vim.api.nvim_get_hl(0, {})
-- keys sorted, so the same setup writes the same bytes
local function enc(v)
  if type(v) ~= "table" then return vim.json.encode(v) end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys)
  if #keys == 0 then return "{}" end
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = vim.json.encode(k) .. ":" .. enc(v[k]) end
  return "{" .. table.concat(parts, ",") .. "}"
end
local names = {}
-- what tokyonight defines for completion menus and inline suggestions: no notebook draws them
local function kept(name)
  return not (name:find("^CmpItemKind") or name:find("^BlinkCmpKind") or name:find("Suggestion$") or name:find("Annotation$"))
end
for name in pairs(all) do
  if kept(name) then names[#names + 1] = name end
end
table.sort(names)
local lines = {}
for _, name in ipairs(names) do
  local a = {}
  for k, v in pairs(all[name]) do
    if k == "fg" or k == "bg" or k == "sp" then v = hex(v) end
    a[k] = v
  end
  lines[#lines + 1] = "  " .. vim.json.encode(name) .. ": " .. enc(a)
end
local meta = enc({ colorscheme = "tokyonight-storm", background = vim.o.background,
  tokyonight = require("tokyonight.config").version or "?", groups = #names })
local f = assert(io.open(os.getenv("LOOK_OUT"), "w"))
f:write('{\n  "_look": ' .. meta .. ',\n' .. table.concat(lines, ",\n") .. "\n}\n")
f:close()

-- the user's live groups must be in the dump as they are in user_hl.json
local want = vim.json.decode(table.concat(vim.fn.readfile(os.getenv("USER_HL")), "\n"))
local KEYS = { "fg", "bg", "bold", "italic", "underline" }
local bad, checked = {}, 0
for name, a in pairs(want) do
  if name:sub(1, 1) ~= "_" and type(a) == "table" then
    checked = checked + 1
    local got = vim.api.nvim_get_hl(0, { name = name, link = false })
    for _, k in ipairs(KEYS) do
      local g, w = got[k], a[k]
      if type(g) == "number" then g = hex(g) end
      if g ~= w then bad[#bad + 1] = string.format("%s.%s: user %s, dump %s", name, k, vim.inspect(w), vim.inspect(g)) end
    end
  end
end
if #bad > 0 or checked ~= 70 then
  io.stderr:write("FAIL make_user_look: " .. checked .. " of the 70 groups of user_hl.json checked, " .. #bad .. " differ\n")
  for _, b in ipairs(bad) do io.stderr:write("  " .. b .. "\n") end
  vim.cmd("cquit 1")
end
io.stdout:write("ok make_user_look: " .. #names .. " groups, " .. checked .. " of user_hl.json match\n")
LUA
nvim --clean -i NONE --headless -n -c "luafile $JNV_RUN_ROOT/make_user_look.lua" -c "qa!"
mv "$OUT.tmp" "$OUT"
echo "wrote $OUT"
