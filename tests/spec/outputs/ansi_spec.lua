-- ANSI colors in notebook outputs, seen from Lua: lua/jupynvim/notebook/ansi.lua
-- turns the styles the output builder reports (a foreground, a background, an
-- underline color and attribute bits, colors as the library encodes them) into
-- the highlight groups a decoration provider paints with, and keeps the 16
-- terminal colors those groups use.
--
--   nvim --headless -u NONE -c "luafile tests/spec/outputs/ansi_spec.lua" -c "cquit 3"
--   nvim --headless -u NONE -c "lua ANSI_PARTS='A'" -c "luafile tests/spec/outputs/ansi_spec.lua" -c "cquit 3"
--
-- ANSI_PARTS (a global, default "ABC") picks the parts to run.
--
-- A  the groups: the sources of the 16 colors (a color set by the user, the
--    terminal's answer to OSC 4, the colorscheme's terminal colors, VS Code's
--    defaults), the families (palette index, exact color, dim, background,
--    underline color, attributes), a call Neovim refuses (a fast event), the
--    bounded memo, the caps on exact colors, redefinition on a new
--    colorscheme, 'background' or palette, the OSC 4 sequence (never before
--    VimEnter, one question at a time, only an answer or the timeout moves it
--    on, a silent terminal ends it, a start turned down or stopped by a failed
--    write is tried again) and the :checkhealth line
-- B  the output builder and the decoration provider
-- C  the language label in a cell's footer
--
-- Part A needs no terminal: the module's seams stand in for it (the writes are
-- recorded, the answers are TermResponse events handed to the module).
--
-- It needs the library only for :checkhealth, which section 1 of
-- tests/run_all.sh builds: cd core && cargo build --release. A missing one is a
-- failure, never a skip.

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
local function finish()
  if fails == 0 then
    io.write("\nALL ANSI CHECKS PASSED\n")
    vim.cmd("qa!")
  else
    io.write(("\n%d ANSI CHECKS FAILED\n"):format(fails))
    vim.cmd("cquit 1")
  end
end
local function section(title) io.write("\n-- " .. title .. "\n") end

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local EXT = jit.os == "OSX" and "dylib" or "so"
local LIB = REPO .. "/core/target/release/libjupynvim." .. EXT

local PARTS = rawget(_G, "ANSI_PARTS") or "ABC"
local function has_part(p) return PARTS:find(p, 1, true) ~= nil end

local bit = require("bit")
local IDX = 0x01000000
local RGB = 0x02000000
local MODNAME = "jupynvim.notebook.ansi"

local function hl(name) return vim.api.nvim_get_hl(0, { name = name, link = false, create = false }) end
local function hexn(s) return tonumber(s:sub(2), 16) end
local function hexs(n) return ("#%06x"):format(n) end
-- the dim blend of the module's own formula (per channel floor(a * 0.5 + b * 0.5 + 0.5))
local function blend(a, b)
  local out = 0
  for _, sh in ipairs({ 16, 8, 0 }) do
    local x = bit.band(bit.rshift(hexn(a), sh), 255)
    local y = bit.band(bit.rshift(hexn(b), sh), 255)
    out = out + math.floor(x * 0.5 + y * 0.5 + 0.5) * 2 ^ sh
  end
  return hexs(out)
end
local function wait(ms, pred) return vim.wait(ms, pred, 5) end
local function count_prefixed()
  local n = 0
  for name in pairs(vim.api.nvim_get_hl(0, {})) do
    if name:find("^JupynvimAnsi") then n = n + 1 end
  end
  return n
end
-- the autocmds of a group ({} when the group does not exist)
local function autocmds_in(group)
  local ok, list = pcall(vim.api.nvim_get_autocmds, { group = group })
  return ok and list or {}
end

-- The simulated terminal: what the module writes is recorded, and for each
-- write whether it asked to be held for Neovim's next flush (noflush).
local sent, sent_nf = {}, {}
local function record_send(s, noflush)
  sent[#sent + 1] = s
  sent_nf[#sent] = noflush == true
  return 1
end
local function clear_sent() sent, sent_nf = {}, {} end
local TTY, STARTED = false, true
-- The module, loaded fresh (its state is per instance), with the seams set.
local CUR
local function fresh()
  if CUR then
    -- the instance it replaces asks nothing more (a start it scheduled may still be queued)
    CUR._has_tty_ui = function() return false end
    CUR._reset_osc()
  end
  package.loaded[MODNAME] = nil
  local m = require(MODNAME)
  CUR = m
  m._send = record_send
  m._has_tty_ui = function() return TTY end
  m._started = function() return STARTED end
  m._timeout_ms = 30
  m._force_no_palette = true
  return m
end
local function q(n) return "\27]4;" .. n .. ";?\7" end

vim.o.termguicolors = true
vim.o.background = "dark"
local function plain_colors()
  vim.cmd("hi clear")
  vim.api.nvim_set_hl(0, "Normal", { fg = "#c8d3f5", bg = "#222436" })
  vim.api.nvim_set_hl(0, "JupynvimOutputText", { fg = "#dde3ff" })
  for n = 0, 15 do vim.g["terminal_color_" .. n] = nil end
end
plain_colors()

section("the module")
local okA, A = pcall(require, MODNAME)
chk("require(\"" .. MODNAME .. "\") works", okA and type(A) == "table", A)
if not okA or type(A) ~= "table" then finish() return end
chk("it loads no library and no palette (they load when something asks)",
    package.loaded["jupynvim.native"] == nil and package.loaded["jupynvim.palette"] == nil)
chk("NS is the namespace jupynvim.ansi", A.NS == vim.api.nvim_create_namespace("jupynvim.ansi"))
chk("PRIORITY is 5002", A.PRIORITY == 5002)
chk("CAP is 1024 foreground, 1024 background, 128 underline", vim.deep_equal(A.CAP, { fg = 1024, bg = 1024, ul = 128 }), vim.inspect(A.CAP))
local DARK = { "#000000", "#cd3131", "#0dbc79", "#e5e510", "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
               "#666666", "#f14c4c", "#23d18b", "#f5f543", "#3b8eea", "#d670d6", "#29b8db", "#e5e5e5" }
local LIGHT = { "#000000", "#cd3131", "#107c10", "#949800", "#0451a5", "#bc05bc", "#0598bc", "#555555",
                "#666666", "#cd3131", "#14ce14", "#b5ba00", "#0451a5", "#bc05bc", "#0598bc", "#a5a5a5" }
chk("the question timeout is 200 ms (a silent terminal ends a sequence within 16 x 200 ms)", A._timeout_ms == 200, A._timeout_ms)
do
  -- the seams default to the palette's (one terminal write in the plugin, one idea of a terminal UI and of VimEnter)
  local calls = {}
  local saved = package.loaded["jupynvim.palette"]
  package.loaded["jupynvim.palette"] = {
    _send = function(str, noflush) calls[#calls + 1] = { str, noflush }; return 1, true end,
    _has_tty_ui = function() return true end,
    _started = function() return false end,
  }
  chk("the default _send is the palette's write, and a question the palette holds for the next flush counts as sent",
      A._send("\27]4;0;?\7", true) == 1 and calls[1] and calls[1][1] == "\27]4;0;?\7" and calls[1][2] == true, vim.inspect(calls))
  chk("the default _has_tty_ui and _started are the palette's", A._has_tty_ui() == true and A._started() == false)
  package.loaded["jupynvim.palette"] = { _send = function() return false end }
  chk("a write the palette could not make is not sent", A._send("x") == false)
  package.loaded["jupynvim.palette"] = saved
end
chk("VSCODE.dark is VS Code's dark defaults", vim.deep_equal(A.VSCODE.dark, DARK), vim.inspect(A.VSCODE.dark))
chk("VSCODE.light is VS Code's light defaults", vim.deep_equal(A.VSCODE.light, LIGHT), vim.inspect(A.VSCODE.light))

if has_part("A") then
-- ── A1 ───────────────────────────────────────────────────────────────────
section("A1 the sources of the 16 colors")
do
  A = fresh()
  TTY = false
  local all_default = true
  for n = 0, 15 do
    local c, s = A.color16(n)
    if c ~= DARK[n + 1] or s ~= "default" then all_default = false end
  end
  chk("nothing set: all 16 are VS Code's dark defaults, source default", all_default)
  local c1, s1 = A.color16(1)
  chk("color16(1) is #cd3131 from the default", c1 == "#cd3131" and s1 == "default", c1 .. " " .. s1)

  vim.o.background = "light"
  A.redefine()
  local all_light = true
  for n = 0, 15 do
    local c, s = A.color16(n)
    if c ~= LIGHT[n + 1] or s ~= "default" then all_light = false end
  end
  chk("'background' light then redefine(): the light list", all_light)
  chk("the base group follows (JupynvimAnsi2 is the light green)", hl("JupynvimAnsi2").fg == hexn(LIGHT[3]), vim.inspect(hl("JupynvimAnsi2")))
  vim.o.background = "dark"
  A.redefine()
  chk("back to dark: the dark list", A.color16(2) == DARK[3])

  vim.g.terminal_color_1 = "#f7768e"
  local c, s = A.color16(1)
  chk("g:terminal_color_1 = #f7768e: that color, source terminal_color", c == "#f7768e" and s == "terminal_color", c .. " " .. s)
  vim.g.terminal_color_2 = "Red"
  c, s = A.color16(2)
  chk("g:terminal_color_2 = Red: #ff0000 (nvim_get_color_by_name)", c == "#ff0000" and s == "terminal_color", c .. " " .. s)
  vim.g.terminal_color_3 = "not a color"
  c, s = A.color16(3)
  chk("g:terminal_color_3 that is no color: the default", c == DARK[4] and s == "default", c .. " " .. s)
  vim.g.terminal_color_3 = nil
  A.redefine()
  chk("redefine() applies the terminal color to its group", hl("JupynvimAnsi1").fg == 0xf7768e, vim.inspect(hl("JupynvimAnsi1")))

  -- the terminal's answer to OSC 4, while its question is outstanding
  -- (the timeout is far longer than the wait: only the answer can move the sequence on)
  TTY = true
  clear_sent()
  A._timeout_ms = 5000
  A.groups(IDX + 0, 0, 0, 0)
  chk("a use of a color under 16 starts a sequence (on the next tick)", wait(1000, function() return #sent >= 1 end), vim.inspect(sent))
  A._on_term_response({ data = { sequence = "\27]4;0;rgb:0000/0000/0000\27\\" } })
  chk("the answer for 0 sends the question for 1 at once (the timeout is 5 s)", wait(1000, function() return #sent >= 2 end) and sent[2] == q(1), vim.inspect(sent))
  A._timeout_ms = 30 -- the questions after 1 time out quickly (this terminal answers no more)
  A._on_term_response({ data = { sequence = "\27]4;1;rgb:ffff/7575/7f7f\27\\" } })
  c, s = A.color16(1)
  chk("an OSC 4 answer for 1: #ff757f, source terminal (it wins over g:terminal_color_1)", c == "#ff757f" and s == "terminal", c .. " " .. s)
  chk("...and the sequence ends and redefines (the group has the terminal's color)",
      wait(2000, function() return A.info().query == "done" end) and hl("JupynvimAnsi1").fg == 0xff757f, vim.inspect(hl("JupynvimAnsi1")))
  TTY = false

  vim.cmd("hi JupynvimAnsi1 guifg=#123456")
  A.redefine()
  c, s = A.color16(1)
  chk("a group the user defined: its color, source user", c == "#123456" and s == "user", c .. " " .. s)
  chk("...and redefine() leaves the group alone", hl("JupynvimAnsi1").fg == 0x123456, vim.inspect(hl("JupynvimAnsi1")))
  chk("...and the family follows it (F_i1 has the user's color)",
      (function() A.groups(IDX + 1, 0, 0, 0); return hl("JupynvimAnsiF_i1").fg == 0x123456 end)(), vim.inspect(hl("JupynvimAnsiF_i1")))

  vim.cmd("hi clear")
  A.redefine()
  c, s = A.color16(1)
  chk("hi clear then redefine(): back to the terminal's #ff757f", c == "#ff757f" and s == "terminal", c .. " " .. s)
  chk("...and the group is ours again", hl("JupynvimAnsi1").fg == 0xff757f and hl("JupynvimAnsi1").ctermfg == 1, vim.inspect(hl("JupynvimAnsi1")))
  chk("...and so is the family's", hl("JupynvimAnsiF_i1").fg == 0xff757f, vim.inspect(hl("JupynvimAnsiF_i1")))

  local info = A.info()
  local nsrc = 0
  for n = 0, 15 do if info.sources[n] and info.colors[n] then nsrc = nsrc + 1 end end
  chk("info() lists a color and a source for each of the 16", nsrc == 16 and info.sources[1] == "terminal" and info.colors[1] == "#ff757f", vim.inspect(info))
  chk("info().groups counts the groups made, info().query says done", type(info.groups) == "number" and info.groups >= 16 and info.query == "done", vim.inspect(info))
end

-- ── A2 ───────────────────────────────────────────────────────────────────
section("A2 the families")
do
  A._reset_osc()
  plain_colors()
  A.redefine()
  TTY = false
  local function g(fg, bg, ul, attrs) return A.groups(fg or 0, bg or 0, ul or 0, attrs or 0) end

  chk("groups(0x01000001, 0, 0, 0) is { JupynvimAnsiF_i1 }", vim.deep_equal(g(IDX + 1), { "JupynvimAnsiF_i1" }), vim.inspect(g(IDX + 1)))
  local f1 = hl("JupynvimAnsiF_i1")
  chk("...with fg color16(1) and ctermfg 1", f1.fg == hexn(A.color16(1)) and f1.ctermfg == 1, vim.inspect(f1))
  chk("...and it is #cd3131 (nothing set)", f1.fg == 0xcd3131)
  chk("the same call gives the same list", g(IDX + 1) == g(IDX + 1))

  for _, c in ipairs({ { 196, 0xff0000 }, { 46, 0x00ff00 }, { 244, 0x808080 }, { 16, 0x000000 }, { 231, 0xffffff }, { 232, 0x080808 },
                       { 21, 0x0000ff }, { 59, 0x5f5f5f }, { 255, 0xeeeeee } }) do
    local name = g(IDX + c[1])[1]
    local d = hl(name)
    chk(("index %d is %s"):format(c[1], hexs(c[2])), name == "JupynvimAnsiF_i" .. c[1] and d.fg == c[2] and d.ctermfg == c[1], name .. " " .. vim.inspect(d))
  end

  local x = g(RGB + 0x0a141e)
  local xd = hl(x[1])
  chk("rgb 0x0a141e is JupynvimAnsiF_x0a141e, fg #0a141e", x[1] == "JupynvimAnsiF_x0a141e" and xd.fg == 0x0a141e, vim.inspect({ x, xd }))
  chk("...ctermfg is 233, the gray #121212 nearer than any cube color", xd.ctermfg == 233, vim.inspect(xd))
  local xs = hl(g(RGB + 0xff8700)[1])
  chk("rgb 0xff8700 has ctermfg 208, the cube color it is", xs.fg == 0xff8700 and xs.ctermfg == 208, vim.inspect(xs))
  chk("rgb codes are lower-case hex", g(RGB + 0xABCDEF)[1] == "JupynvimAnsiF_xabcdef", vim.inspect(g(RGB + 0xABCDEF)))

  -- dim: halfway to the canvas (Normal's background here)
  local d1 = g(IDX + 1, 0, 0, 2)
  chk("index 1 dim is JupynvimAnsiF_i1_d", vim.deep_equal(d1, { "JupynvimAnsiF_i1_d" }), vim.inspect(d1))
  local d1d = hl("JupynvimAnsiF_i1_d")
  chk("...fg is #cd3131 blended halfway to the canvas #222436", d1d.fg == hexn(blend("#cd3131", "#222436")) and d1d.ctermfg == 1,
      vim.inspect(d1d) .. " want " .. blend("#cd3131", "#222436"))
  local dx = g(RGB + 0x0a141e, 0, 0, 2)
  chk("an rgb color dim is JupynvimAnsiF_x0a141e_d", vim.deep_equal(dx, { "JupynvimAnsiF_x0a141e_d" }), vim.inspect(dx))
  chk("...blended, with the plain color's ctermfg", hl(dx[1]).fg == hexn(blend("#0a141e", "#222436")) and hl(dx[1]).ctermfg == 233, vim.inspect(hl(dx[1])))
  local dd = g(0, 0, 0, 2)
  chk("the default foreground dim is JupynvimAnsiF_d", vim.deep_equal(dd, { "JupynvimAnsiF_d" }), vim.inspect(dd))
  chk("...the output text color blended toward the canvas, no ctermfg", hl("JupynvimAnsiF_d").fg == hexn(blend("#dde3ff", "#222436"))
      and hl("JupynvimAnsiF_d").ctermfg == nil, vim.inspect(hl("JupynvimAnsiF_d")))
  chk("the default foreground without dim has no group", vim.deep_equal(g(0, 0, 0, 0), {}), vim.inspect(g(0, 0, 0, 0)))

  -- background and underline color
  local b4 = g(0, IDX + 4)
  chk("a background index is JupynvimAnsiB_i4 with bg and ctermbg", vim.deep_equal(b4, { "JupynvimAnsiB_i4" })
      and hl(b4[1]).bg == hexn(A.color16(4)) and hl(b4[1]).ctermbg == 4 and hl(b4[1]).fg == nil, vim.inspect(hl("JupynvimAnsiB_i4")))
  local b200 = g(0, IDX + 200)
  chk("index 200 as a background", b200[1] == "JupynvimAnsiB_i200" and hl(b200[1]).bg == 0xff00d7 and hl(b200[1]).ctermbg == 200, vim.inspect(hl("JupynvimAnsiB_i200")))
  local bx = g(0, RGB + 0x010203)
  chk("an rgb background is JupynvimAnsiB_x010203 with ctermbg 16", bx[1] == "JupynvimAnsiB_x010203" and hl(bx[1]).bg == 0x010203
      and hl(bx[1]).ctermbg == 16, vim.inspect(hl(bx[1])))
  chk("a background has no dim variant (the dim bit touches the foreground family only)",
      vim.deep_equal(g(IDX + 1, IDX + 4, 0, 2), { "JupynvimAnsiF_i1_d", "JupynvimAnsiB_i4" }), vim.inspect(g(IDX + 1, IDX + 4, 0, 2)))
  local u5 = g(0, 0, IDX + 5, 256)
  chk("an underline color is JupynvimAnsiU_i5 (sp only) after the underline", vim.deep_equal(u5, { "JupynvimAnsiU_i5", "JupynvimAnsiA_256" }), vim.inspect(u5))
  chk("...it carries sp and nothing else", hl("JupynvimAnsiU_i5").sp == hexn(A.color16(5)) and hl("JupynvimAnsiU_i5").fg == nil
      and hl("JupynvimAnsiU_i5").bg == nil, vim.inspect(hl("JupynvimAnsiU_i5")))
  chk("an rgb underline color is JupynvimAnsiU_x102030 with sp", g(0, 0, RGB + 0x102030, 256)[1] == "JupynvimAnsiU_x102030"
      and hl("JupynvimAnsiU_x102030").sp == 0x102030, vim.inspect(hl("JupynvimAnsiU_x102030")))
  chk("an underline color without an underline style has no group", vim.deep_equal(g(0, 0, IDX + 5, 0), {}), vim.inspect(g(0, 0, IDX + 5, 0)))
  chk("...nor with other attributes alone", vim.deep_equal(g(0, 0, IDX + 5, 1), { "JupynvimAnsiA_1" }), vim.inspect(g(0, 0, IDX + 5, 1)))

  -- attributes
  local function attr(bits, key)
    local name = "JupynvimAnsiA_" .. bits
    local list = g(0, 0, 0, bits)
    local d = hl(name)
    local want = vim.deep_equal(list, { name }) and d[key] == true and (d.cterm or {})[key] == true
    chk(("attribute bits %d is %s with %s, also under cterm"):format(bits, name, key), want, vim.inspect({ list, d }))
  end
  attr(1, "bold")
  attr(4, "italic")
  attr(8, "strikethrough")
  attr(16, "reverse")
  attr(256, "underline")
  attr(512, "underdouble")
  attr(768, "undercurl")
  attr(1024, "underdotted")
  attr(1280, "underdashed")
  local combo = g(IDX + 1, IDX + 2, IDX + 3, 1 + 256)
  chk("the list is the foreground, the background, the underline color, the attributes, in that order",
      vim.deep_equal(combo, { "JupynvimAnsiF_i1", "JupynvimAnsiB_i2", "JupynvimAnsiU_i3", "JupynvimAnsiA_257" }), vim.inspect(combo))
  chk("one group holds several attributes (bold and italic and strikethrough)", (function()
    local d = hl(g(0, 0, 0, 1 + 4 + 8)[1])
    return d.bold and d.italic and d.strikethrough and not d.reverse
  end)())
  chk("the dim bit never makes an attribute group alone", vim.deep_equal(g(0, 0, 0, 2), { "JupynvimAnsiF_d" }), vim.inspect(g(0, 0, 0, 2)))
  chk("...and is left out of the attribute group's name", vim.deep_equal(g(0, 0, 0, 3), { "JupynvimAnsiF_d", "JupynvimAnsiA_1" }), vim.inspect(g(0, 0, 0, 3)))
  chk("an underline style past 5 makes no group", vim.deep_equal(g(0, 0, 0, 1536), {}), vim.inspect(g(0, 0, 0, 1536)))
  chk("a color tag it does not know makes no group", vim.deep_equal(g(0x03000001, 0x04000001, 0, 0), {}), vim.inspect(g(0x03000001, 0x04000001, 0, 0)))
  chk("an index past 255 makes no group", vim.deep_equal(g(IDX + 256), {}), vim.inspect(g(IDX + 256)))

  -- A call where Neovim refuses to define a group (a fast event, here a luv
  -- timer callback; the same as a full table of highlight groups): it raises
  -- nothing, the list it gives is not remembered, and the next call on the main
  -- loop makes the groups, the 16 base ones included. A fresh instance after
  -- :hi clear each time, so its first call is the refused one: once with the
  -- canvas still unknown, once with it known (then the 16 base groups are the
  -- first thing Neovim refuses).
  for _, case in ipairs({ { what = "the canvas unknown" }, { what = "the canvas known", canvas = "#222436" } }) do
    A = fresh()
    TTY = false
    plain_colors()
    A._canvas_override = case.canvas
    local fast = {}
    local timer = vim.uv.new_timer()
    timer:start(0, 0, function()
      fast.in_fast = vim.in_fast_event()
      fast.ok, fast.list = pcall(A.groups, IDX + 1, RGB + 0x0b0c0d, 0, 0)
      timer:close()
      fast.done = true
    end)
    wait(2000, function() return fast.done end)
    chk(("groups() called inside a fast event (%s) does not raise"):format(case.what), fast.done and fast.in_fast and fast.ok == true, vim.inspect(fast))
    chk("...and makes no group there (Neovim refuses nvim_set_hl in a fast event)", fast.ok and vim.deep_equal(fast.list, {}), vim.inspect(fast.list))
    local main = g(IDX + 1, RGB + 0x0b0c0d)
    chk("...the same style on the main loop then gives the full list (the refused list was not remembered)",
        vim.deep_equal(main, { "JupynvimAnsiF_i1", "JupynvimAnsiB_x0b0c0d" }), vim.inspect(main))
    chk("...with its groups defined", hl("JupynvimAnsiF_i1").fg == 0xcd3131 and hl("JupynvimAnsiB_x0b0c0d").bg == 0x0b0c0d,
        vim.inspect({ hl("JupynvimAnsiF_i1"), hl("JupynvimAnsiB_x0b0c0d") }))
    chk("...and the 16 base groups defined (the refused first call did not count them as done)",
        hl("JupynvimAnsi1").fg == 0xcd3131 and hl("JupynvimAnsi15").fg == hexn(DARK[16]), vim.inspect(hl("JupynvimAnsi1")))
    A._canvas_override = nil
  end

  -- the memo of lists is bounded: 16,384 styles, then it starts again
  A = fresh()
  TTY = false
  A.redefine()
  local function memo_count() return type(A._memo_count) == "function" and A._memo_count() or -1 end
  chk("_memo_count() starts at 0", memo_count() == 0, memo_count())
  local first = g(IDX + 1, IDX + 2)
  local most = 0
  for i = 0, 19999 do
    g(IDX + i % 256, IDX + math.floor(i / 256) % 256, 0, 1)
    local n = memo_count()
    if n > most then most = n end
  end
  chk("20,001 distinct styles: the memo never holds more than 16,384 lists", most == 16384, most)
  chk("...it started again when full (20,001 - 16,384 = 3,617 lists now)", memo_count() == 3617, memo_count())
  local again = g(IDX + 1, IDX + 2)
  chk("...and a style whose list was dropped gets an equal list", vim.deep_equal(again, first) and vim.deep_equal(again, { "JupynvimAnsiF_i1", "JupynvimAnsiB_i2" }),
      vim.inspect({ first, again }))
end

-- ── A3 ───────────────────────────────────────────────────────────────────
section("A3 the caps (B5)")
do
  A = fresh()
  A.redefine()
  TTY = false
  local LEVELS = { 0, 36, 73, 109, 146, 182, 219, 255 }
  local function snap(c) -- the grid color a value snaps to
    local out = 0
    for _, sh in ipairs({ 16, 8, 0 }) do
      local ch = bit.band(bit.rshift(c, sh), 255)
      out = out + LEVELS[math.floor(ch * 7 / 255 + 0.5) + 1] * 2 ^ sh
    end
    return out
  end
  local function on_grid(c) return snap(c) == c end
  local function col(i) return (i * 9973 + 17) % 0x1000000 end
  local base_total = count_prefixed() -- groups of the earlier checks, outside this module's count
  local before_names = {}
  for name in pairs(vim.api.nvim_get_hl(0, {})) do before_names[name] = true end
  local seen, grid_hit = {}, false
  for i = 1, 10000 do
    local c = col(i)
    if seen[c] or on_grid(c) then grid_hit = true end
    seen[c] = true
  end
  chk("the test colors are distinct and none is a grid color", not grid_hit)

  local exact, snapped, wrong = 0, 0, nil
  for i = 1, 1100 do
    local c = col(i)
    local name = A.groups(RGB + c, 0, 0, 0)[1]
    if name == ("JupynvimAnsiF_x%06x"):format(c) then exact = exact + 1
    elseif name == ("JupynvimAnsiF_x%06x"):format(snap(c)) then snapped = snapped + 1
    else wrong = wrong or ("%d: %s"):format(i, tostring(name)) end
  end
  chk("1,100 distinct rgb foregrounds: exactly 1,024 get their own group", exact == 1024, exact)
  chk("...the other 76 get the group of their grid snap", snapped == 76 and not wrong, tostring(snapped) .. " " .. tostring(wrong))
  local g1025 = A.groups(RGB + col(1025), 0, 0, 0)[1]
  chk("the 1,025th is the x group of its snap", g1025 == ("JupynvimAnsiF_x%06x"):format(snap(col(1025))), g1025)
  chk("...whose color is the snap, within 18 of 255 per channel", (function()
    local want, got = col(1025), hl(g1025).fg
    for _, sh in ipairs({ 16, 8, 0 }) do
      if math.abs(bit.band(bit.rshift(want, sh), 255) - bit.band(bit.rshift(got, sh), 255)) > 18 then return false end
    end
    return true
  end)())
  chk("a color made before the cap keeps its group (an earlier one is still exact)",
      A.groups(RGB + col(1), 0, 0, 0)[1] == ("JupynvimAnsiF_x%06x"):format(col(1)))
  chk("a grid color asked for exactly after the cap gets its own name", A.groups(RGB + snap(col(1030)), 0, 0, 0)[1]
      == ("JupynvimAnsiF_x%06x"):format(snap(col(1030))))

  for i = 1, 10000 do
    local c = col(i)
    A.groups(RGB + c, 0, 0, 0)
    A.groups(RGB + c, 0, 0, 2)
    A.groups(0, RGB + c, 0, 0)
    A.groups(0, 0, RGB + c, 256)
  end
  -- the groups this module made: the names that did not exist before it
  local nF, nB, nU, nA = 0, 0, 0, 0
  for name in pairs(vim.api.nvim_get_hl(0, {})) do
    if not before_names[name] then
      if name:find("^JupynvimAnsiF_x") then nF = nF + 1
      elseif name:find("^JupynvimAnsiB_x") then nB = nB + 1
      elseif name:find("^JupynvimAnsiU_x") then nU = nU + 1
      elseif name:find("^JupynvimAnsiA_") then nA = nA + 1 end
    end
  end
  local total = count_prefixed()
  io.write(("  (10,000 colors in each family: F_x %d, B_x %d, U_x %d, A %d, all JupynvimAnsi groups %d, this module's %d)\n")
    :format(nF, nB, nU, nA, total, A.info().groups))
  chk("10,000 foregrounds, plain and dim: at most 1,024 exact and 1,024 grid groups", nF <= 2048, nF)
  chk("10,000 backgrounds: at most 1,024 exact and 512 grid groups", nB <= 1536, nB)
  chk("10,000 underline colors: at most 128 exact and 512 grid groups", nU <= 640, nU)
  chk("...and the caps are reached (the colors were not dropped)", nF >= 1024 and nB >= 1024 and nU >= 128, ("%d %d %d"):format(nF, nB, nU))
  chk("every JupynvimAnsi group this module made stays within 5,361", A.info().groups <= 5361 and total - base_total <= 5361,
      ("%d %d"):format(A.info().groups, total - base_total))
  chk("info().groups counts what was made (the 16 base groups and the families)", A.info().groups >= 16 + 1024 + 1024 + 128
      and A.info().groups <= total, A.info().groups)

  -- every index, in every family, plus the attributes: the whole inventory stays within the bound
  for n = 0, 255 do
    A.groups(IDX + n, IDX + n, IDX + n, 256)
    A.groups(IDX + n, 0, 0, 2)
  end
  for attrs = 0, 31 do
    for st = 0, 5 do A.groups(0, 0, 0, attrs + st * 256) end
  end
  total = count_prefixed()
  io.write(("  (everything: this module's %d groups, %d new names)\n"):format(A.info().groups, total - base_total))
  chk("all indexes, dim variants and attributes added: still within 5,361", A.info().groups <= 5361 and total - base_total <= 5361,
      ("%d %d"):format(A.info().groups, total - base_total))

  -- the caps are read from M.CAP when a color is made, so changing that table changes them
  A = fresh()
  A.redefine()
  A.CAP.ul = 2
  local u = {}
  for i = 1, 3 do u[i] = A.groups(0, 0, RGB + col(i), 256)[1] end
  A.CAP.ul = 128
  chk("with CAP.ul set to 2, the third underline color takes the group of its grid snap",
      u[1] == ("JupynvimAnsiU_x%06x"):format(col(1)) and u[2] == ("JupynvimAnsiU_x%06x"):format(col(2))
      and u[3] == ("JupynvimAnsiU_x%06x"):format(snap(col(3))), vim.inspect(u))
end

-- ── A4 ───────────────────────────────────────────────────────────────────
section("A4 redefine")
local Render
do
  A = fresh()
  plain_colors()
  A.setup()
  A.setup()
  local cmds = autocmds_in("jupynvim_ansi")
  local ev = {}
  for _, c in ipairs(cmds) do ev[#ev + 1] = c.event .. ":" .. tostring(c.pattern) end
  table.sort(ev)
  chk("setup() twice leaves one OptionSet(background) and one User(JupynvimPalette) autocmd", vim.deep_equal(ev, { "OptionSet:background", "User:JupynvimPalette" }), vim.inspect(ev))
  local rev = {}
  for _, c in ipairs(autocmds_in("jupynvim_ansi_retry")) do rev[#rev + 1] = c.event .. ":" .. tostring(c.pattern) end
  table.sort(rev)
  chk("...and in jupynvim_ansi_retry one OptionSet(termguicolors) and one UIEnter autocmd (a start turned down is tried again)",
      vim.deep_equal(rev, { "OptionSet:termguicolors", "UIEnter:*" }), vim.inspect(rev))
  A.redefine()
  A.groups(IDX + 1, IDX + 4, IDX + 3, 1 + 256)
  local okR, R = pcall(require, "jupynvim.notebook.render")
  chk("render.lua loads", okR, R)
  Render = okR and R or nil
  if Render then
    vim.cmd("hi clear")
    vim.api.nvim_set_hl(0, "Normal", { fg = "#c8d3f5", bg = "#222436" })
    chk("hi clear took the groups' colors away", hl("JupynvimAnsiF_i1").fg == nil)
    local r0 = A._stats.redefines
    local okh, errh = pcall(Render.setup_highlights)
    chk("setup_highlights() runs", okh, errh)
    chk("...and calls redefine() (once)", A._stats.redefines == r0 + 1, A._stats.redefines - r0)
    chk("...the base group has its color", hl("JupynvimAnsi1").fg == 0xcd3131 and hl("JupynvimAnsi1").ctermfg == 1, vim.inspect(hl("JupynvimAnsi1")))
    chk("...an F_i1 group has its fg again", hl("JupynvimAnsiF_i1").fg == 0xcd3131 and hl("JupynvimAnsiF_i1").ctermfg == 1, vim.inspect(hl("JupynvimAnsiF_i1")))
    chk("...every family keeps its name and color (B_i4, U_i3, and the attributes A_257)", hl("JupynvimAnsiB_i4").bg == hexn(A.color16(4))
        and hl("JupynvimAnsiU_i3").sp == hexn(A.color16(3)) and hl("JupynvimAnsiA_257").bold == true
        and hl("JupynvimAnsiA_257").underline == true,
        vim.inspect({ hl("JupynvimAnsiB_i4"), hl("JupynvimAnsiU_i3"), hl("JupynvimAnsiA_257") }))
  end

  -- a dim group follows the canvas
  vim.api.nvim_set_hl(0, "Normal", { fg = "#c8d3f5", bg = "#222436" })
  A.redefine()
  local dim = A.groups(IDX + 1, 0, 0, 2)[1]
  local before = hl(dim).fg
  chk("a dim group starts halfway to Normal's background", before == hexn(blend("#cd3131", "#222436")), before)
  A._canvas_override = "#000000"
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette", modeline = false })
  chk("User JupynvimPalette redefines: the dim group follows the palette's canvas", hl(dim).fg == hexn(blend("#cd3131", "#000000")) and hl(dim).fg ~= before,
      vim.inspect(hl(dim)))
  A._canvas_override = nil
  vim.api.nvim_exec_autocmds("User", { pattern = "JupynvimPalette", modeline = false })
  chk("...and back with Normal's background when the palette has none", hl(dim).fg == before)

  -- 'background' changes the defaults and redefines
  -- (OptionSet does not fire while Neovim starts, which is when this spec runs: the event is sent by hand)
  local r1 = A._stats.redefines
  vim.o.background = "light"
  A._on_option_background("dark", "light")
  chk("OptionSet background runs _on_background (a redefine)", A._stats.redefines == r1 + 1, A._stats.redefines - r1)
  chk("...the base groups hold the light defaults", hl("JupynvimAnsi2").fg == hexn(LIGHT[3]) and A.color16(2) == LIGHT[3], vim.inspect(hl("JupynvimAnsi2")))
  r1 = A._stats.redefines
  local sequences1 = A._stats.sequences
  A._on_option_background("light", "light")
  chk("...a set to the same value (Neovim's OSC 11 handler, on every answer) redefines nothing and asks nothing",
      A._stats.redefines == r1 and A._stats.sequences == sequences1, A._stats.redefines - r1)
  -- the real event, with v:option_old and v:option_new as this spec has them (equal, read only)
  vim.api.nvim_exec_autocmds("OptionSet", { pattern = "background", group = "jupynvim_ansi", modeline = false })
  chk("...and the autocmd goes through that compare", A._stats.redefines == r1, A._stats.redefines - r1)
  vim.o.background = "dark"
  A._on_option_background("light", "dark")
  chk("...and the dark ones again", hl("JupynvimAnsi2").fg == hexn(DARK[3]), vim.inspect(hl("JupynvimAnsi2")))

  -- the canvas is the palette's once the library is up (and loads nothing before)
  vim.api.nvim_set_hl(0, "Normal", { fg = "#c8d3f5", bg = "#222436" })
  A._force_no_palette = false
  A.redefine()
  chk("before the output builder is loaded the canvas is Normal's background (asking the palette loads nothing)",
      hl(dim).fg == hexn(blend("#cd3131", "#222436")) and package.loaded["jupynvim.native"] == nil
      and package.loaded["jupynvim.palette"] == nil, vim.inspect(hl(dim)))
  local OT = require("jupynvim.notebook.outtext")
  OT.warm()
  OT._wait_ready(10000)
  chk("the output builder is ready (the library is up)", OT.native_ready())
  local P = require("jupynvim.palette")
  P.setup({ canvas = "#101010" })
  local tokens
  P.when_ready(function(t) tokens = t end)
  chk("the palette derives with canvas #101010", wait(10000, function() return tokens ~= nil end) and tokens.canvas == "#101010", vim.inspect(tokens))
  A.redefine()
  chk("redefine() takes the palette's canvas: the dim group blends toward #101010", hl(dim).fg == hexn(blend("#cd3131", "#101010")), vim.inspect(hl(dim)))
  A._force_no_palette = true
  A.redefine()
  chk("...and _force_no_palette puts Normal's background back", hl(dim).fg == hexn(blend("#cd3131", "#222436")), vim.inspect(hl(dim)))
  -- let the palette settle (its derivation fires User JupynvimPalette, which redefines) before the next part counts redefines
  P.setup({})
  local settled = false
  P.when_ready(function() settled = true end)
  wait(10000, function() return settled end)
  wait(150, function() return false end)
end

-- ── A5 ───────────────────────────────────────────────────────────────────
section("A5 the OSC 4 sequence (B6)")
do
  local function osc4_group_gone() return #autocmds_in("jupynvim_ansi_osc4") == 0 end
  local function reset()
    A._reset_osc()
    clear_sent()
    TTY, STARTED = true, true
    vim.o.termguicolors = true
    A._timeout_ms = 30
  end
  local function in_order(list, from, to)
    for i = from, to do
      if list[i] ~= q((i - from) % 16) then return false, i end
    end
    return true
  end

  -- The wait for an answer is counted from the question, even behind a long tick: the
  -- loop's clock stands still while Lua runs, and a timer started on it runs short.
  do
    reset()
    A._timeout_ms = 100
    local t0, t1
    local real_send = A._send
    A._send = function(s, noflush)
      if s == q(0) then -- the question goes out at the end of a tick longer than the wait
        local stop = vim.uv.hrtime() + 150e6
        while vim.uv.hrtime() < stop do end
        t0 = vim.uv.hrtime()
      elseif s == q(1) and not t1 then
        t1 = vim.uv.hrtime()
      end
      return real_send(s, noflush)
    end
    A.groups(IDX + 0, 0, 0, 0)
    wait(3000, function() return t1 ~= nil end)
    A._send = real_send
    local ms = t1 and t0 and (t1 - t0) / 1e6 or -1
    chk(("the 100 ms wait for an answer runs from the question, behind a 150 ms tick (%.1f ms)"):format(ms), ms >= 95, ms)
    A._timeout_ms = 1
    wait(1000, function() return A.info().query == "done" end)
  end

  reset()
  -- Far longer than any wait below: until it is lowered, only an answer can
  -- move the sequence on (a question that timed out would look the same).
  A._timeout_ms = 5000
  local r0 = A._stats.redefines
  local seq0 = A._stats.sequences
  A.groups(IDX + 3, 0, 0, 0)
  chk("groups() writes nothing itself (the start is scheduled)", #sent == 0, vim.inspect(sent))
  chk("the first use of index 3 starts a sequence: question 0", wait(1000, function() return #sent >= 1 end) and sent[1] == q(0), vim.inspect(sent))
  chk("...written with a flush (Neovim has started, so it is not held)", sent_nf[1] == false, vim.inspect(sent_nf))
  chk("...info().query says running", A.info().query == "running", A.info().query)
  A.groups(IDX + 5, 0, 0, 0)
  wait(100, function() return #sent > 1 end)
  chk("...a second use does not start another sequence", #sent == 1 and A._stats.sequences == seq0 + 1, #sent)
  A._on_term_response({ data = "\27]4;0;rgb:0000/0000/0000\7" })
  chk("the answer for 0 sends question 1 at once (the timeout is 5 s)", wait(1000, function() return #sent >= 2 end) and sent[2] == q(1), vim.inspect(sent))
  A._on_term_response({ data = { sequence = "\27]4;rgb:c3c3/e8e8/8d8d\7" } })
  chk("an answer without an index sets the outstanding one (1) and sends question 2 at once",
      wait(1000, function() return #sent >= 3 end) and sent[3] == q(2) and A.color16(1) == "#c3e88d" and select(2, A.color16(1)) == "terminal", vim.inspect({ sent, A.color16(1) }))
  chk("...and color 2 is untouched", A.color16(2) == DARK[3], A.color16(2))
  A._on_term_response({ data = "\27]4;7;rgb:1111/2222/3333\7" })
  wait(150, function() return #sent > 3 end)
  chk("an answer for an index that is not outstanding sets that index and does not move the sequence",
      A.color16(7) == "#112233" and #sent == 3, vim.inspect({ A.color16(7), sent }))
  -- two answers for the outstanding index back to back (two terminal UIs attached, each answers)
  A._on_term_response({ data = "\27]4;2;rgb:2222/2222/2222\7" })
  A._on_term_response({ data = "\27]4;2;rgb:2222/2222/2222\7" })
  chk("two answers for 2 send question 3", wait(1000, function() return #sent >= 4 end) and sent[4] == q(3), vim.inspect(sent))
  wait(150, function() return #sent > 4 end)
  chk("...once: question 4 waits for the answer for 3 (none skipped, none asked twice)", #sent == 4, vim.inspect(sent))
  A._timeout_ms = 20 -- from here the terminal is silent
  A._on_term_response({ data = "\27]4;3;rgb:3333/3333/3333\7" })
  chk("the answer for 3 sends question 4", wait(1000, function() return #sent >= 5 end) and sent[5] == q(4), vim.inspect(sent))
  chk("no answer: after the timeout the next question is sent", wait(1000, function() return #sent >= 6 end) and sent[6] == q(5), vim.inspect(sent))
  chk("a silent terminal ends the sequence (16 questions, in order, then done)",
      wait(3000, function() return A.info().query == "done" end) and #sent == 16 and in_order(sent, 1, 16), #sent)
  chk("...the TermResponse autocmd group is gone", osc4_group_gone())
  chk("...redefine() ran once, because colors changed", A._stats.redefines == r0 + 1, A._stats.redefines - r0)
  chk("...the base groups have the terminal's colors", hl("JupynvimAnsi1").fg == 0xc3e88d and hl("JupynvimAnsi7").fg == 0x112233
      and hl("JupynvimAnsi2").fg == 0x222222 and hl("JupynvimAnsi3").fg == 0x333333, vim.inspect({ hl("JupynvimAnsi1"), hl("JupynvimAnsi7") }))
  chk("...one sequence ran", A._stats.sequences == seq0 + 1, A._stats.sequences - seq0)
  A.groups(IDX + 9, 0, 0, 0)
  wait(150, function() return false end)
  chk("a second groups() with index 5 or 9 starts nothing", #sent == 16 and A.info().query == "done", #sent)

  -- 'background' asks again; a trigger while a sequence runs asks once more after it
  local rb = A._stats.redefines
  A._on_background()
  chk("_on_background redefines at once", A._stats.redefines == rb + 1)
  chk("...and runs one more sequence", wait(3000, function() return #sent >= 32 and A.info().query == "done" end) and #sent == 32 and in_order(sent, 17, 32), #sent)
  chk("...with no change from a silent terminal, no extra redefine", A._stats.redefines == rb + 1, A._stats.redefines - rb)
  A._on_background()
  wait(1000, function() return #sent >= 34 end)
  A._on_background()
  A._on_background()
  chk("a trigger during a sequence runs exactly one more after it",
      wait(5000, function() return #sent >= 64 and A.info().query == "done" end), #sent)
  wait(250, function() return false end)
  chk("...(32 questions in all, two sequences, one at a time, none interleaved)", #sent == 32 + 32 and in_order(sent, 33, 64), #sent)

  -- hex widths
  reset()
  A._on_term_response({ data = "\27]4;4;rgb:f/0/0\7" })
  A._on_term_response({ data = "\27]4;5;rgb:ff/75/7f\7" })
  A._on_term_response({ data = "\27]4;6;rgb:ffff/7575/7f7f\27\\" })
  A._on_term_response({ data = "\27]4;8;rgb:8/8/8\7" })
  A._on_term_response({ data = "\27]4;9;rgb:00/ff/00" })
  chk("1 hex digit per channel (rgb:f/0/0)", A.color16(4) == "#ff0000" and select(2, A.color16(4)) == "terminal", A.color16(4))
  chk("2 hex digits (rgb:ff/75/7f)", A.color16(5) == "#ff757f", A.color16(5))
  chk("4 hex digits (rgb:ffff/7575/7f7f)", A.color16(6) == "#ff757f", A.color16(6))
  chk("1 hex digit scales to 8 bits (8 is #888888)", A.color16(8) == "#888888", A.color16(8))
  chk("an answer without a terminator", A.color16(9) == "#00ff00", A.color16(9))

  -- malformed
  reset()
  local snap0 = vim.inspect(A.info().colors) .. vim.inspect(A.info().sources)
  for _, bad in ipairs({ "\27]4;1;rgb:zz/00/00\7", "\27]4;99;rgb:ff/00/00\7", "\27]11;rgb:0000/0000/0000\7", "\27]4;1;rgb:fffff/00/00\7",
                         "\27]4;1;rgb:ff/00\7", "\27]4;16;rgb:ff/00/00\7", "\27]4;-1;rgb:ff/00/00\7", "\27]4;1;#ff0000\7", "\27[0n", "",
                         "\27]4;rgb:ff/00/00\7" }) do
    A._on_term_response({ data = bad })
  end
  A._on_term_response({ data = nil })
  A._on_term_response({ data = {} })
  A._on_term_response({})
  A._on_term_response(nil)
  chk("malformed or unrelated answers change nothing (no color, no source)", vim.inspect(A.info().colors) .. vim.inspect(A.info().sources) == snap0, vim.inspect(A.info().colors))
  chk("...and an index-less answer with nothing outstanding changes nothing either", A.color16(1) == DARK[2])

  -- where nothing is asked, and the retries of a start that was turned down
  -- (OptionSet and UIEnter do not fire while Neovim starts, which is when this
  -- spec runs: the events are sent by hand to the group setup() made)
  A.setup()
  reset()
  vim.o.termguicolors = false
  A.groups(IDX + 2, 0, 0, 0)
  wait(120, function() return false end)
  chk("with termguicolors off nothing is sent", #sent == 0 and A.info().query == "idle", vim.inspect(sent))
  vim.o.termguicolors = true
  pcall(vim.api.nvim_exec_autocmds, "OptionSet", { pattern = "termguicolors", group = "jupynvim_ansi_retry", modeline = false })
  chk("...switching termguicolors on later (OptionSet termguicolors) asks then: question 0",
      wait(1000, function() return #sent >= 1 end) and sent[1] == q(0) and A.info().query == "running", vim.inspect(sent))

  reset()
  TTY = false
  A.groups(IDX + 2, 0, 0, 0)
  wait(120, function() return false end)
  chk("with no terminal UI nothing is sent", #sent == 0 and A.info().query == "idle", vim.inspect(sent))
  chk("...and no VimEnter autocmd waits", #autocmds_in("jupynvim_ansi_q") == 0)
  TTY = true
  A.redefine()
  chk("...a redefine() (a new colorscheme) once a terminal UI is there asks: question 0",
      wait(1000, function() return #sent >= 1 end) and sent[1] == q(0), vim.inspect(sent))

  reset()
  TTY = false
  A.groups(IDX + 2, 0, 0, 0)
  wait(120, function() return false end)
  TTY = true
  pcall(vim.api.nvim_exec_autocmds, "UIEnter", { group = "jupynvim_ansi_retry", modeline = false })
  chk("a terminal UI that attaches later (UIEnter) is asked: question 0",
      wait(1000, function() return #sent >= 1 end) and sent[1] == q(0), vim.inspect(sent))
  local n_ui = #sent
  pcall(vim.api.nvim_exec_autocmds, "UIEnter", { group = "jupynvim_ansi_retry", modeline = false })
  chk("...a UIEnter while a sequence runs adds nothing (as Neovim's own after VimEnter)",
      wait(3000, function() return A.info().query == "done" end) and #sent == 16 and in_order(sent, 1, 16), vim.inspect(sent))
  wait(150, function() return #sent > 16 end)
  chk("...no second sequence follows", #sent == 16 and A.info().query == "done", #sent)
  pcall(vim.api.nvim_exec_autocmds, "UIEnter", { group = "jupynvim_ansi_retry", modeline = false })
  chk("a terminal UI that attaches after a sequence ended is asked again (another terminal may have other colors)",
      wait(1000, function() return #sent >= 17 end) and sent[17] == q(0), vim.inspect({ n_ui, #sent }))
  chk("...one more sequence, to its end", wait(3000, function() return #sent >= 32 and A.info().query == "done" end)
      and #sent == 32 and in_order(sent, 17, 32), #sent)

  reset()
  STARTED = false
  A.groups(IDX + 2, 0, 0, 0)
  A.groups(IDX + 3, 0, 0, 0)
  wait(150, function() return #sent > 0 end)
  chk("before VimEnter nothing is sent", #sent == 0, vim.inspect(sent))
  local waiting = autocmds_in("jupynvim_ansi_q")
  chk("...one VimEnter autocmd waits in jupynvim_ansi_q", #waiting == 1 and waiting[1].event == "VimEnter", vim.inspect(waiting))
  chk("...info().query says deferred", A.info().query == "deferred", A.info().query)
  STARTED = true
  pcall(vim.api.nvim_exec_autocmds, "VimEnter", { group = "jupynvim_ansi_q", modeline = false })
  chk("VimEnter starts the sequence", wait(1000, function() return #sent >= 1 end) and sent[1] == q(0), vim.inspect(sent))
  chk("...its question 0 is held for Neovim's next flush (noflush: Neovim is still starting)", sent_nf[1] == true, vim.inspect(sent_nf))
  chk("...and the autocmd is gone", #autocmds_in("jupynvim_ansi_q") == 0)
  chk("...question 1 (from the main loop) is written with a flush", wait(1000, function() return #sent >= 2 end) and sent[2] == q(1)
      and sent_nf[2] == false, vim.inspect(sent_nf))
  chk("...the sequence runs on to its end", wait(3000, function() return A.info().query == "done" end) and #sent == 16, #sent)

  reset()
  STARTED = false
  A.groups(IDX + 2, 0, 0, 0)
  wait(100, function() return false end)
  vim.o.termguicolors = false
  STARTED = true
  pcall(vim.api.nvim_exec_autocmds, "VimEnter", { group = "jupynvim_ansi_q", modeline = false })
  wait(100, function() return false end)
  chk("a VimEnter that finds termguicolors off sends nothing", #sent == 0 and A.info().query == "idle", vim.inspect(sent))
  vim.o.termguicolors = true

  -- a question that could not be written (the terminal UI went away): the
  -- sequence stops, the query is idle again and a later event asks again
  reset()
  local tries = 0
  A._send = function() tries = tries + 1; return false end
  local seq1 = A._stats.sequences
  A.groups(IDX + 2, 0, 0, 0)
  chk("a question that could not be written stops the sequence: the query is idle again",
      wait(1000, function() return tries >= 1 end) and A.info().query == "idle" and A._stats.sequences == seq1 + 1, A.info().query)
  chk("...and leaves no TermResponse autocmd", osc4_group_gone())
  wait(150, function() return tries > 1 end)
  chk("...and nothing tries again by itself (no loop of writes)", tries == 1, tries)
  A._send = record_send
  A.redefine()
  chk("...a later redefine() (a colorscheme, a terminal UI back) asks again: question 0",
      wait(1000, function() return #sent >= 1 end) and sent[1] == q(0) and A.info().query == "running", vim.inspect(sent))

  -- answers that came before a write failed still apply
  reset()
  A._timeout_ms = 5000
  local allow, refused = 1, 0
  A._send = function(s, nf)
    if allow <= 0 then refused = refused + 1; return false end
    allow = allow - 1
    return record_send(s, nf)
  end
  A.groups(IDX + 2, 0, 0, 0)
  wait(1000, function() return #sent >= 1 end)
  A._on_term_response({ data = "\27]4;0;rgb:0101/0202/0303\7" })
  chk("an answer, then a question that could not be written: the answer's color is applied and the query is idle",
      wait(1000, function() return A.info().query == "idle" and hl("JupynvimAnsi0").fg == 0x010203 end), vim.inspect({ A.info().query, hl("JupynvimAnsi0") }))
  wait(150, function() return refused > 1 end)
  chk("...and the redefine that applied it did not try a write again", refused == 1 and #sent == 1, ("%d %d"):format(refused, #sent))
  A._send = record_send
  reset()
end

-- ── A6 ───────────────────────────────────────────────────────────────────
section("A6 :checkhealth")
do
  A._reset_osc()
  plain_colors()
  -- a different count from each source, so a line that mixes two of them up shows
  vim.g.terminal_color_2 = "#00ff00"
  vim.g.terminal_color_3 = "#00ee00"
  vim.g.terminal_color_8 = "#00dd00"
  A._on_term_response({ data = "\27]4;4;rgb:ffff/0000/0000\7" })
  A._on_term_response({ data = "\27]4;5;rgb:eeee/0000/0000\7" })
  vim.cmd("hi JupynvimAnsi6 guifg=#654321")
  A.redefine()
  local srcs = { terminal = 0, terminal_color = 0, default = 0, user = 0 }
  for n = 0, 15 do srcs[A.info().sources[n]] = srcs[A.info().sources[n]] + 1 end
  chk("the setup gives 2 terminal, 3 terminal color, 1 user and 10 default", srcs.terminal == 2 and srcs.terminal_color == 3 and srcs.user == 1 and srcs.default == 10,
      vim.inspect(srcs))
  local WANT = "ANSI colors in outputs: 2 from the terminal, 3 from the colorscheme's terminal colors, 10 from VS Code's defaults, 1 set by you"

  local LIB_HEAD = "jupynvim: in-process library (libjupynvim)"
  local PAL_HEAD = "jupynvim: palette"
  local COL_HEAD = "jupynvim: output colors"
  local INSTALL_HEAD = "jupynvim: installing the prebuilt"
  local function health_part(text, head)
    local a = text:find(head, 1, true)
    if not a then return "" end
    local b = text:find("\n%S[^\n]* ~\n", a + #head)
    return text:sub(a, b or #text)
  end
  local function line_with(text, sub)
    for l in text:gmatch("[^\n]+") do if l:find(sub, 1, true) then return l end end
  end
  local function health_here()
    local notices = 0
    local orig = vim.notify
    vim.notify = function() notices = notices + 1 end
    local ok, err = pcall(vim.cmd, "checkhealth jupynvim")
    vim.notify = orig
    local buf = vim.api.nvim_get_current_buf()
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    pcall(vim.cmd, "bwipe! " .. buf)
    return text, notices, ok, err
  end
  chk("the library is built (" .. LIB .. ")", vim.uv.fs_stat(LIB) ~= nil, "build it: cd core && cargo build --release")
  local q0, s0 = A._stats.sequences, #sent
  local text, notices, ok, err = health_here()
  chk("A6 :checkhealth jupynvim runs, and no check of the report failed to run", ok and not text:find("Failed to run healthcheck", 1, true),
      err or text:match("Failed to run healthcheck[^\n]*\n[^\n]*\n[^\n]*"))
  local at = { lib = text:find(LIB_HEAD, 1, true), pal = text:find(PAL_HEAD .. " ~", 1, true), col = text:find(COL_HEAD .. " ~", 1, true),
               inst = text:find(INSTALL_HEAD, 1, true) }
  chk("A6 the output colors have a section of their own, after the palette's and before the installer's",
      at.lib and at.pal and at.col and at.inst and at.lib < at.pal and at.pal < at.col and at.col < at.inst, vim.inspect(at))
  local part = health_part(text, COL_HEAD .. " ~")
  local l = line_with(part, "ANSI colors in outputs:")
  chk("A6 the line counts each source in its place (2 from the terminal, 3 from the colorscheme, 10 defaults, 1 set by you)",
      l == "- " .. WANT, tostring(l))
  chk("A6 with the library the report does not say colors need it", not part:find("need libjupynvim", 1, true), part)
  chk("A6 nothing in the section warns", not part:find("WARNING", 1, true) and not part:find("ERROR", 1, true), part)
  chk("A6 :checkhealth makes no vim.notify call", notices == 0, notices)
  chk("A6 :checkhealth asks the terminal nothing and starts no sequence", A._stats.sequences == q0 and #sent == s0, ("%d %d"):format(A._stats.sequences - q0, #sent - s0))

  -- without the library: the line says so
  local H = require("jupynvim.health")
  local function run_ansi(state)
    local lines = {}
    local h = {
      start = function(t) lines[#lines + 1] = "START " .. t end,
      info = function(m) lines[#lines + 1] = "INFO " .. m end,
      ok = function(m) lines[#lines + 1] = "OK " .. m end,
      warn = function(m) lines[#lines + 1] = "WARN " .. m end,
      error = function(m) lines[#lines + 1] = "ERROR " .. m end,
    }
    local saved = package.loaded["jupynvim.native"]
    package.loaded["jupynvim.native"] = { status = function() return { state = state } end }
    local okh, errh = pcall(H._ansi, h)
    package.loaded["jupynvim.native"] = saved
    return table.concat(lines, "\n"), okh, errh
  end
  local HEAD = "START jupynvim: output colors"
  local missing, okm, errm = run_ansi("missing")
  chk("A6 without the library: the counts and a line that colors need it", okm and missing == table.concat({ HEAD, "INFO " .. WANT,
      "INFO ANSI colors in outputs need libjupynvim; without it escape codes are removed and the text is plain" }, "\n"), tostring(errm) .. "\n" .. missing)
  local unloaded, oku = run_ansi("unloaded")
  chk("A6 while the library opens for the first time it says so, not that it is absent", oku and unloaded == table.concat({ HEAD, "INFO " .. WANT,
      "INFO ANSI colors in outputs: libjupynvim is still being opened for the first time; run :checkhealth jupynvim again" }, "\n"), unloaded)
  local okline, oko = run_ansi("ok")
  chk("A6 with the library: the counts and no other line", oko and okline == HEAD .. "\nINFO " .. WANT, okline)
end
end -- part A

-- the parts not written yet are named, never passed over in silence
-- ── part B ───────────────────────────────────────────────────────────────
-- The output builder (lua/jupynvim/notebook/init.lua) gives the rows a cell
-- shows with no escape in them, and the colors as references into the
-- records of lua/jupynvim/notebook/outtext.lua; the decoration provider of
-- ansi.lua paints them. A notebook comes from Notebook.create and a populated
-- scratch buffer (as tests/spec/cells/cellui_spec.lua does), or a plain cell table for
-- the builder alone.
if has_part("B") then
section("part B: the output builder and the decoration provider")
do
  local J = require("jupynvim")
  local Notebook = require("jupynvim.notebook")
  local OT = require("jupynvim.notebook.outtext")
  local Widgets = require("jupynvim.notebook.widgets")
  local CellMode = require("jupynvim.notebook.cellmode")
  local Render = require("jupynvim.notebook.render")
  local E = "\27"
  -- a section that raises is one failed check, and the sections after it still run
  local function run(fn)
    local ok, err = pcall(fn)
    if not ok then chk("B a section ran without an error", false, err) end
  end
  local hrtime = vim.uv.hrtime
  local TMPD = vim.fn.tempname()
  vim.fn.mkdir(TMPD, "p")

  plain_colors()
  vim.o.termguicolors = true
  vim.o.background = "dark"
  J.setup({ log_level = "warn" })
  local A = require(MODNAME)
  A._has_tty_ui = function() return false end -- nothing here asks a terminal
  A.redefine()
  OT.warm()
  chk("B the output builder is ready (the library is up)", OT._wait_ready(10000) == true and OT.native_ready())
  Notebook.max_output_lines = 500

  local function code(outs, id) return { id = id or "x", cell_type = "code", outputs = outs } end
  local function stream(text, name) return { output_type = "stream", name = name or "stdout", text = text } end
  local function result(text, kind) return { output_type = kind or "execute_result", data = { ["text/plain"] = text }, metadata = {} } end
  local function failure(ename, evalue, tb) return { output_type = "error", ename = ename, evalue = evalue, traceback = tb or {} } end
  local function settle(ms) return OT.await(ms or 5000) end
  local function calls()
    local st = debug.getregistry().jupynvim_native -- exists once the library module was required
    local c = st and st.ctx and st.ctx.stats.calls or {}
    return (c[1536] or 0) + (c[1537] or 0)
  end
  local function eq(a, b) return vim.deep_equal(a, b) end
  local IR, IG, IY = "JupynvimAnsiF_i1", "JupynvimAnsiF_i2", "JupynvimAnsiF_i3"
  local BOLD = "JupynvimAnsiA_1"

  -- a notebook in a scratch buffer, shown in the current window and populated
  local SEQ = 0
  local function mk_nb(cells, widgets)
    SEQ = SEQ + 1
    local b = vim.api.nvim_create_buf(false, true)
    vim.bo[b].buftype = "acwrite"
    vim.bo[b].swapfile = false
    vim.api.nvim_set_current_buf(b)
    local sid = "ansi-spec-" .. SEQ
    local nb = Notebook.create(b, TMPD .. "/ansi-" .. SEQ .. ".ipynb", sid, { cells = cells, widgets = widgets or {} })
    J._populate_buffer(nb)
    return nb, b, sid
  end
  local function dcell(id, outputs, src)
    return { id = id, cell_type = "code", source = src or id, metadata = vim.empty_dict(), execution_count = 1, outputs = outputs }
  end
  local function region(nb, i)
    local r = CellMode.ranges(nb.buf)[i]
    return r, r.out_sep and vim.api.nvim_buf_get_lines(nb.buf, r.out_sep + 1, r.out_stop, false) or {}
  end
  local function drop(nb)
    Notebook.remove(nb.buf)
    pcall(vim.api.nvim_buf_delete, nb.buf, { force = true })
  end
  -- the resolved spans of every row of a build's result (lines, ansi)
  local function resolved(lines, ansi)
    local out = {}
    for k = 1, #lines do
      local r = Notebook._resolve({ lines = lines, ansi = ansi }, k)
      if r then out[k] = r end
    end
    return out
  end
  -- the first 3 rows, "...", then the last 9 of a capped build (a short literal for a long list)
  local function summary(l)
    local o = {}
    for i = 1, 3 do o[#o + 1] = l[i] end
    o[#o + 1] = "..."
    for i = math.max(4, #l - 8), #l do o[#o + 1] = l[i] end
    return o
  end

  -- ── B1 ─────────────────────────────────────────────────────────────────
  section("B1 a result: clean row, spans from the record")
  run(function()
    local STATUS = E .. "[31mred" .. E .. "[0m and " .. E .. "[1;32mbold green" .. E .. "[0m"
    for _, kind in ipairs({ "execute_result", "display_data" }) do
      local cell = code({ result(STATUS, kind) })
      local lines = Notebook.output_lines(cell)
      chk("B1 " .. kind .. ": one row without an escape", eq(lines, { "  red and bold green" }), vim.inspect(lines))
      chk("B1 " .. kind .. ": no span until the record has arrived", next(Notebook.output_ansi(cell)) == nil, vim.inspect(Notebook.output_ansi(cell)))
      chk("B1 " .. kind .. ": the record arrives", settle() == true)
      chk("B1 " .. kind .. ": red over `red`, bold green over `bold green`, columns of the buffer line",
          eq(Notebook.output_ansi(cell), { [1] = { { 2, 5, { IR } }, { 10, 20, { IG, BOLD } } } }), vim.inspect(Notebook.output_ansi(cell)))
    end
    local fig = { output_type = "display_data", data = { ["text/plain"] = "<Figure size 640x480 with 1 Axes>", ["image/png"] = "iVBORw0KGgo=" }, metadata = {} }
    local cell = code({ fig })
    chk("B1 a figure repr behind an image shows nothing: no row, no span", #Notebook.output_lines(cell) == 0 and next(Notebook.output_ansi(cell)) == nil)
    local plain = code({ result("1 + 1 = 2") })
    chk("B1 a plain result has a row and no span", eq(Notebook.output_lines(plain), { "  1 + 1 = 2" }) and settle() and next(Notebook.output_ansi(plain)) == nil)
  end)

  -- ── B2 ─────────────────────────────────────────────────────────────────
  section("B2 a 20,000-row colored stream under the cap")
  run(function()
    local rows = {}
    for i = 1, 20000 do rows[i] = E .. "[38;5;33mline " .. i .. E .. "[0m" end
    local cell = code({ stream(table.concat(rows, "\n")) })
    local hr0 = OT._stats.hidden_reads
    local lines = Notebook.output_lines(cell)
    chk("B2 506 rows: the first 500, a marker, the last 5", #lines == 506 and lines[500] == "  line 500" and lines[502] == "  line 19996" and lines[506] == "  line 20000", #lines)
    chk("B2 the marker is row 501", lines[501] == "  \u{22EF} 19495 lines hidden (20000 total)", lines[501])
    chk("B2 the record arrives", settle(10000) == true)
    local sp = Notebook.output_ansi(cell)
    local bad
    for k = 1, 506 do
      if k ~= 501 then
        local n = k <= 500 and k or (19995 + k - 501)
        local want = { { 2, 2 + #("line " .. n), { "JupynvimAnsiF_i33" } } }
        if not eq(sp[k], want) then bad = bad or (k .. " " .. vim.inspect(sp[k])) end
      end
    end
    chk("B2 rows 1 to 500 and 502 to 506 carry the span of their word, the marker none", bad == nil and sp[501] == nil, bad)
    chk("B2 no row was read from outside the window (hidden_reads unchanged)", OT._stats.hidden_reads == hr0, OT._stats.hidden_reads - hr0)

    -- a stream that ends in blank lines before a blank output: the rows of the builder before this change (literals from a run of it)
    local r600 = {}
    for i = 1, 600 do r600[i] = E .. "[31mrow " .. i .. E .. "[0m" end
    local t600 = table.concat(r600, "\n")
    local function rows_of(outs) return summary(Notebook.output_lines(code(outs))) end
    local TAIL1 = { "  row 1", "  row 2", "  row 3", "...", "  row 498", "  row 499", "  row 500" }
    local function want(marker, tail) local w = vim.deepcopy(TAIL1); w[#w + 1] = marker; vim.list_extend(w, tail); return w end
    chk("B2 600 rows, `\\n\\n\\n`, then a blank stream: the rows of the builder before this change",
        eq(rows_of({ stream(t600 .. "\n\n\n"), stream("  \n", "stderr") }), want("  \u{22EF} 96 lines hidden (601 total)", { "  row 597", "  row 598", "  row 599", "  row 600", "    " })),
        vim.inspect(rows_of({ stream(t600 .. "\n\n\n"), stream("  \n", "stderr") })))
    chk("B2 ...with nothing after it: the rows of the builder before this change",
        eq(rows_of({ stream(t600 .. "\n\n\n") }), want("  \u{22EF} 95 lines hidden (600 total)", { "  row 596", "  row 597", "  row 598", "  row 599", "  row 600" })),
        vim.inspect(rows_of({ stream(t600 .. "\n\n\n") })))
    chk("B2 ...with a real output after it: the rows of the builder before this change (the blank rows stay)",
        eq(rows_of({ stream(t600 .. "\n\n\n"), stream("tail\n", "stderr") }), want("  \u{22EF} 98 lines hidden (603 total)", { "  row 599", "  row 600", "  ", "  ", "  tail" })),
        vim.inspect(rows_of({ stream(t600 .. "\n\n\n"), stream("tail\n", "stderr") })))
    chk("B2 ...with a blank result after it: the rows of the builder before this change",
        eq(rows_of({ stream(t600 .. "\n\n\n"), result("  ") }), want("  \u{22EF} 96 lines hidden (601 total)", { "  row 597", "  row 598", "  row 599", "  row 600", "    " })),
        vim.inspect(rows_of({ stream(t600 .. "\n\n\n"), result("  ") })))
  end)

  -- ── B3 ─────────────────────────────────────────────────────────────────
  section("B3 errors")
  run(function()
    local cell = code({ failure(E .. "[31mValueError" .. E .. "[0m", E .. "[1mbad" .. E .. "[0m value", { "tb line one", "tb line two" }) })
    local lines = Notebook.output_lines(cell)
    chk("B3 escaped ename and evalue give clean rows (the escape-stripped rows of the builder before this change)", eq(lines, { "  ValueError: bad value", "  tb line one", "  tb line two" }), vim.inspect(lines))
    settle()
    chk("B3 the name is red and `bad` bold, in the message row", eq(Notebook.output_ansi(cell), { [1] = { { 2, 12, { IR } }, { 14, 17, { BOLD } } } }), vim.inspect(Notebook.output_ansi(cell)))

    local c2 = code({ failure("ZeroDivisionError", "division by zero", { "first " .. E .. "[31m", "second line\nthird line " .. E .. "[0mdone" }) })
    local l2 = Notebook.output_lines(c2)
    chk("B3 a two-entry traceback: the rows of the builder before this change", eq(l2, { "  ZeroDivisionError: division by zero", "  first ", "  second line", "  third line done" }), vim.inspect(l2))
    settle()
    chk("B3 the first entry ends inside ESC[31m: the second entry's first row is red, and so is `third line `",
        eq(Notebook.output_ansi(c2), { [3] = { { 2, 13, { IR } } }, [4] = { { 2, 13, { IR } } } }), vim.inspect(Notebook.output_ansi(c2)))

    local c3 = code({ failure("", "", { "only tb" }) })
    chk("B3 an empty name and message leave the traceback alone", eq(Notebook.output_lines(c3), { "  only tb" }))
    local c4 = code({ failure("KeyError", "k", { E .. "[0;31m---------" .. E .. "[0m", "Cell " .. E .. "[1;32mIn[1]" .. E .. "[0m" }) })
    local l4 = Notebook.output_lines(c4)
    chk("B3 an IPython-style traceback has no escape in any row", #l4 == 3 and not table.concat(l4):find(E, 1, true), vim.inspect(l4))
  end)

  -- ── B4 / B5 ────────────────────────────────────────────────────────────
  section("B4 an Output widget beside a label, B5 a data URI row")
  run(function()
    local VIEW = Widgets.VIEW_MIME
    local OUTPUT_MOD = "@jupyter-widgets/output"
    local function wm(id, name, state, opts)
      opts = opts or {}
      return { model_id = id, model_name = name, model_module = opts.module or "@jupyter-widgets/controls",
        model_module_version = "2.0.0", state = state, buffers = {}, live = true }
    end
    local function refs(...)
      local t = {}
      for k, id in ipairs({ ... }) do t[k] = "IPY_MODEL_" .. id end
      return t
    end
    local function vout(mid)
      return { output_type = "execute_result", execution_count = 1, metadata = vim.empty_dict(),
        data = { ["text/plain"] = "unused", [VIEW] = { model_id = mid, version_major = 2, version_minor = 0 } } }
    end
    local long = E .. "[31m" .. ("x"):rep(130) .. E .. "[0m"
    local outs = {
      stream(E .. "[31mred stream" .. E .. "[0m\n"),
      result(E .. "[32mgreen result" .. E .. "[0m"),
      failure("Boom", E .. "[1mbold" .. E .. "[0m msg", { "plain tb" }),
      stream(long .. "\n", "stderr"),
      stream("data:image/png;base64,AAAA\n", "stderr"),
    }
    local nb = mk_nb({ dcell("w1", { vout("hb") }), dcell("w2", { vout("ow") }) }, {
      wm("hb", "HBoxModel", { children = refs("lb", "ow") }),
      wm("lb", "LabelModel", { value = "lbl" }),
      wm("ow", "OutputModel", { msg_id = "", outputs = outs }, { module = OUTPUT_MOD }),
    })
    local boxed, alone = nb.cells[1], nb.cells[2]
    local lines = Notebook.output_lines(boxed)
    local a_lines = Notebook.output_lines(alone)
    chk("B4 the widget shows its rows without an escape, beside the label", #lines >= 6 and lines[1] == "  lbl red stream" and not table.concat(lines):find(E, 1, true), vim.inspect(lines))
    chk("B4 the same widget alone", a_lines[1] == "  red stream" and not table.concat(a_lines):find(E, 1, true), vim.inspect(a_lines))
    chk("B4 the records of the widget's text arrive", settle() == true)
    local sp, sa = Notebook.output_ansi(boxed), Notebook.output_ansi(alone)
    -- the label and the space before the stream shift it by 4 columns: the text starts at 2 + 3 + 1
    chk("B4 beside the label the stream's span is shifted by the label's width and a space", eq(sp[1], { { 6, 6 + #"red stream", { IR } } }), vim.inspect(sp[1]))
    chk("B4 alone the same span starts at the indent", eq(sa[1], { { 2, 2 + #"red stream", { IR } } }), vim.inspect(sa[1]))
    chk("B4 the result's row (green) is shifted too", eq(sp[2], { { 6, 6 + #"green result", { IG } } }), vim.inspect(sp[2]))
    chk("B4 the error's message row: the name is plain, `bold` is bold", sp[3] ~= nil and eq(sp[3], { { 6 + #"Boom: ", 6 + #"Boom: bold", { BOLD } } }), vim.inspect(sp[3]))
    -- the 130-character row is cut at COLUMN_MAX (120 cells: 119 characters and the cut mark)
    local at
    for k, l in ipairs(lines) do if l:find("xxxx", 1, true) then at = k end end
    chk("B4 the long row is cut to the column bound with the cut mark", at ~= nil and lines[at]:find("\u{2026}$") ~= nil and #lines[at] > 100, at and #lines[at])
    chk("B4 a span past the cut is cut with it: it keeps the 119 characters before the mark",
        at ~= nil and eq(sp[at], { { 6, 6 + 119, { IR } } }), vim.inspect(at and sp[at]))
    local m
    for k, l in ipairs(lines) do if l:find("[embedded image data]", 1, true) then m = k end end
    chk("B5 a data URI row in the widget is the marker, with no span", m ~= nil and sp[m] == nil, vim.inspect(m))
    drop(nb)
  end)
  run(function()
    local cell = code({ stream(E .. "[31mdata:image/png;base64,AAAA" .. E .. "[0m\n" .. E .. "[32mnext" .. E .. "[0m") })
    local lines = Notebook.output_lines(cell)
    settle()
    local sp = Notebook.output_ansi(cell)
    chk("B5 a data URI row of a stream is the marker and has no span, the next row keeps its span",
        eq(lines, { "  [embedded image data]", "  next" }) and sp[1] == nil and eq(sp[2], { { 2, 6, { IG } } }), vim.inspect({ lines, sp }))
  end)

  -- ── B6 ─────────────────────────────────────────────────────────────────
  section("B6 _peek")
  run(function()
    local cell = code({ stream(E .. "[31mone" .. E .. "[0m\n") })
    chk("B6 _peek is nil before the first build", Notebook._peek(cell) == nil)
    local lines = Notebook.output_lines(cell)
    local e = Notebook._peek(cell)
    chk("B6 ...set after it, and it is the memo entry (same lines table, no build made)", e ~= nil and e.lines == lines and Notebook._peek(cell) == e)
    cell.outputs[1].text = cell.outputs[1].text .. "two\n"
    chk("B6 ...nil after the stream grew", Notebook._peek(cell) == nil)
    local l2 = Notebook.output_lines(cell)
    chk("B6 ...and the rebuild has the new row", eq(l2, { "  one", "  two" }), vim.inspect(l2))
    local g0 = OT.gen()
    OT._on_loaded(true)
    chk("B6 the generation went up", OT.gen() == g0 + 1)
    chk("B6 ...so _peek is nil", Notebook._peek(cell) == nil)
    chk("B6 ...and the rebuild gives the same lines", eq(Notebook.output_lines(cell), l2))
    chk("B6 _peek never builds: a cell never built stays nil", Notebook._peek(code({ stream("x") })) == nil)
    chk("B6 a hidden output has an entry with no span", (function()
      local c = code({ stream(E .. "[31mx" .. E .. "[0m\n") })
      c._output_hidden = true
      Notebook.output_lines(c)
      local pe = Notebook._peek(c)
      return pe ~= nil and next(pe.ansi) == nil
    end)())
  end)

  -- ── B7 ─────────────────────────────────────────────────────────────────
  section("B7 rows are the same with and without the library")
  run(function()
    local f = io.open(REPO .. "/tests/fixtures/ansi/corpus.json", "rb")
    local corpus = f and vim.json.decode(f:read("*a"))
    if f then f:close() end
    chk("B7 the corpus is there", type(corpus) == "table" and #corpus > 100)
    local function cells_of(prefix)
      local cells = {}
      for i, en in ipairs(corpus or {}) do
        cells[#cells + 1] = dcell(prefix .. "s" .. i, { stream(en.text) }, "src")
        cells[#cells + 1] = dcell(prefix .. "r" .. i, { result(en.text) }, "src")
        cells[#cells + 1] = dcell(prefix .. "e" .. i, { failure("Err", "m", { en.text, "second entry" }) }, "src")
      end
      return cells
    end
    for _, cap in ipairs({ 500, 3 }) do
      Notebook.max_output_lines = cap
      local function snapshot(mode)
        local b = vim.api.nvim_create_buf(false, true)
        local nb = Notebook.create(b, TMPD .. "/corpus.ipynb", "ansi-corpus-" .. cap .. mode, { cells = cells_of(mode) })
        if mode == "lib" then
          for _, c in ipairs(nb.cells) do Notebook.prefetch(c) end
          settle(30000)
        else
          OT._force("fallback")
        end
        local lines = nb:to_lines()
        local with_spans = 0
        for _, c in ipairs(nb.cells) do
          if next(Notebook.output_ansi(c)) then with_spans = with_spans + 1 end
        end
        OT._force(nil)
        drop(nb)
        return lines, with_spans
      end
      local a, spans_a = snapshot("lib")
      local b, spans_b = snapshot("fb")
      local diff
      if #a ~= #b then diff = ("%d rows against %d"):format(#a, #b) end
      for i = 1, math.min(#a, #b) do
        if a[i] ~= b[i] then diff = diff or ("row %d: %q against %q"):format(i, a[i], b[i]) end
      end
      chk(("B7 cap %d: to_lines of the corpus (%d cells) is equal with the library and with the Lua builder"):format(cap, #corpus * 3), diff == nil, diff)
      chk(("B7 cap %d: the library gives spans (%d cells), the Lua builder none (%d)"):format(cap, spans_a, spans_b), spans_a > 100 and spans_b == 0)
    end
    Notebook.max_output_lines = 500

    -- a buffer filled by the Lua builder, then the library ready: nothing in the buffer changes
    local colored = {}
    for i = 1, 12 do colored[i] = E .. "[3" .. (i % 7 + 1) .. "mrow " .. i .. E .. "[0m" end
    local text = table.concat(colored, "\n") .. "\n"
    OT._force("fallback")
    local nb, buf = mk_nb({ dcell("f1", { stream(text) }), dcell("f2", { result(E .. "[31mresult" .. E .. "[0m") }) })
    OT._force(nil)
    local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    OT._on_loaded(true)
    for _, c in ipairs(nb.cells) do Notebook.output_lines(c) end
    chk("B7 the library becomes ready: the docs of the rebuilt outputs arrive", settle() == true)
    J._resync_outputs(nb)
    chk("B7 _resync_outputs leaves the buffer as it was (changedtick unchanged, same lines)",
        vim.api.nvim_buf_get_changedtick(buf) == tick and eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before),
        ("%d -> %d"):format(tick, vim.api.nvim_buf_get_changedtick(buf)))
    chk("B7 ...and the rows now have their colors", next(Notebook.output_ansi(nb.cells[1])) ~= nil and next(Notebook.output_ansi(nb.cells[2])) ~= nil)
    -- the readiness callback refreshes the notebooks with identical text
    local refreshed = {}
    local real_refresh = Render.refresh
    Render.refresh = function(n, ...) refreshed[n] = (refreshed[n] or 0) + 1; return real_refresh(n, ...) end
    OT._on_loaded(true)
    Render.refresh = real_refresh
    chk("B7 readiness refreshes every open notebook (J._on_outtext_ready)", (refreshed[nb] or 0) >= 1, vim.inspect(refreshed[nb]))
    chk("B7 ...and writes nothing", vim.api.nvim_buf_get_changedtick(buf) == tick)
    wait(100, function() return false end)
    drop(nb)
  end)

  -- ── B8 ─────────────────────────────────────────────────────────────────
  section("B8 _marks_for")
  run(function()
    local nb, buf = mk_nb({ dcell("m1", { stream(E .. "[31mred" .. E .. "[0m and " .. E .. "[1;32mbold green" .. E .. "[0m\n" .. E .. "[33mthree" .. E .. "[0m\n") }) })
    settle()
    local r = CellMode.ranges(buf)[1]
    local o = r.out_sep
    local all = A._marks_for(buf, 0, vim.api.nvim_buf_line_count(buf) - 1)
    chk("B8 the rows of the region carry their spans, columns as B1 (0-based rows)",
        eq(all, { [o + 1] = { { 2, 5, { IR } }, { 10, 20, { IG, BOLD } } }, [o + 2] = { { 2, 7, { IY } } } }), vim.inspect(all))
    chk("B8 only the rows in [top, bot]", eq(A._marks_for(buf, o + 2, o + 2), { [o + 2] = { { 2, 7, { IY } } } }), vim.inspect(A._marks_for(buf, o + 2, o + 2)))
    chk("B8 no row above the output region has a mark", next(A._marks_for(buf, 0, o)) == nil)
    -- a row edited by hand loses its colors (the buffer text is not the row's text)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, o + 1, o + 2, false, { "  red and bold gree" })
    local edited = A._marks_for(buf, 0, vim.api.nvim_buf_line_count(buf) - 1)
    chk("B8 a hand-edited row has no mark, the other row keeps its own", edited[o + 1] == nil and eq(edited[o + 2], { { 2, 7, { IY } } }), vim.inspect(edited))
    vim.api.nvim_buf_set_lines(buf, o + 1, o + 2, false, { "  red and bold green" })
    chk("B8 ...and the marks come back when the text does", eq(A._marks_for(buf, 0, vim.api.nvim_buf_line_count(buf) - 1)[o + 1], { { 2, 5, { IR } }, { 10, 20, { IG, BOLD } } }))
    -- a hidden output: the region is the stand-in line, which has no color
    nb.cells[1]._output_hidden = true
    J._sync_keep_clean(nb, { m1 = true })
    chk("B8 a hidden output: no mark", next(A._marks_for(buf, 0, vim.api.nvim_buf_line_count(buf) - 1)) == nil)
    nb.cells[1]._output_hidden = nil
    J._sync_keep_clean(nb, { m1 = true })
    settle()
    chk("B8 ...shown again, the marks are back", next(A._marks_for(buf, 0, vim.api.nvim_buf_line_count(buf) - 1)) ~= nil)
    -- not a notebook
    local plain = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(plain, 0, -1, false, { "  red", "# %%[jupynvim:out]", "  red" })
    chk("B8 a buffer that is no notebook has no mark", next(A._marks_for(plain, 0, 2)) == nil)
    pcall(vim.api.nvim_buf_delete, plain, { force = true })
    drop(nb)
  end)

  -- ── B9 ─────────────────────────────────────────────────────────────────
  section("B9 _more_after")
  run(function()
    local more = Notebook._more_after
    chk("B9 only escapes after: nothing more", more({ stream(E .. "[31m" .. E .. "[0m") }, 0) == false)
    chk("B9 `abc\\r   ` is blank (a carriage return overwrites it with spaces)", more({ stream("abc\r   ") }, 0) == false)
    chk("B9 `ESC[31mx` is not blank", more({ stream(E .. "[31mx") }, 0) == true)
    chk("B9 whitespace and line feeds after: nothing more", more({ stream(" \t\n\n  ") }, 0) == false)
    chk("B9 an error with a traceback after", more({ failure("", "", { E .. "[0m", "tb" }) }, 0) == true)
    chk("B9 the outputs after the i-th only", more({ stream("text"), stream("") }, 1) == false and more({ stream(""), stream("text") }, 1) == true)
    chk("B9 a vim.NIL in the list shows nothing", more({ vim.NIL }, 0) == false)

    -- An error is read as the text its rows show (D15): the message when it is not
    -- ": ", and the traceback entries joined with a line feed. A carriage return that
    -- ends one entry, or the evalue, overwrites nothing in the next.
    chk("B9 an error whose traceback entry ends in a carriage return shows that entry",
        more({ failure("", "", { "abc\r", "   " }) }, 0) == true)
    chk("B9 an error whose evalue ends in a carriage return before a blank entry shows the message",
        more({ failure("", "x\r", { "   " }) }, 0) == true)
    chk("B9 an error whose message is only the colon and a blank evalue shows the colon",
        more({ failure("", " ", {}) }, 0) == true)
    chk("B9 an error with no message and no traceback shows nothing", more({ failure("", "", {}) }, 0) == false)
    local okn, rn = pcall(more, { { output_type = "error", ename = "", evalue = "", traceback = vim.NIL } }, 0)
    chk("B9 an error whose traceback is not a list (JSON null) and no message shows nothing", okn and rn == false, rn)
    local r600 = {}
    for i = 1, 600 do r600[i] = "row " .. i end
    local s600 = table.concat(r600, "\n") .. "\n\n\n"
    local function tail_of(cell, n)
      local l, t = Notebook.output_lines(cell), {}
      for i = math.max(1, #l - n + 1), #l do t[#t + 1] = l[i] end
      return t, l
    end
    local t1, l1 = tail_of(code({ stream(s600), failure("", "", { "abc\r", "   " }) }, "b9e1"), 5)
    chk("B9 a cut stream before that error keeps its two trailing blank rows (604 lines, as before this change)",
        #l1 == 506 and l1[501] == "  " .. Notebook.OUT_TRUNC_MARK .. " 99 lines hidden (604 total)"
        and eq(t1, { "  row 600", "  ", "  ", "  abc", "     " }), vim.inspect(t1) .. " " .. tostring(l1[501]))
    local t2, l2 = tail_of(code({ stream(s600), failure("", " ", {}) }, "b9e2"), 4)
    chk("B9 a cut stream before an error that shows only `:  ` keeps its trailing blank rows (603 lines)",
        l2[501] == "  " .. Notebook.OUT_TRUNC_MARK .. " 98 lines hidden (603 total)"
        and eq(t2, { "  row 600", "  ", "  ", "  :  " }), vim.inspect(t2) .. " " .. tostring(l2[501]))

    -- is_blank (the rule _more_after uses) answers as the rows do, on generated texts
    -- of every byte class the row rule treats apart: blanks, line feeds, carriage
    -- returns, CRLF, visible bytes, controls, and complete, cut and malformed escapes
    local TOK = { " ", "\t", "\v", "\f", "\n", "\r", "\r\n", "x", "\195\169", "\8", "\0", "\127",
      E .. "[31m", E .. "[", E .. "[3", E .. "[2K", E .. "[38;5;196m", E .. "[ q", E .. "[3\r",
      E .. "]0;t\7", E .. "]8;;", E .. "]0;t" .. E .. "\\", E .. "]0;\r", E .. "P1", E .. "_x", E .. "^",
      E .. "\\", E .. "(B", E .. "(", E .. "(\r", E, E .. "\r", E .. E, E .. "\n", E .. "\t" }
    local seed, bad, n_blank = 12345, {}, 0
    local function rnd(m) seed = (seed * 1103515245 + 12345) % 2147483648; return seed % m + 1 end
    for _ = 1, 30000 do
      local parts = {}
      for k = 1, rnd(12) - 1 do parts[k] = TOK[rnd(#TOK)] end
      local t = table.concat(parts)
      local want = table.concat(OT.rows(t)):find("[^ \t\v\f]") == nil
      if want then n_blank = n_blank + 1 end
      if OT.is_blank(t) ~= want and #bad < 6 then bad[#bad + 1] = { t = t, want = want } end
    end
    chk(("B9 is_blank answers as the rows on 30,000 generated texts (%d of them blank)"):format(n_blank),
        #bad == 0 and n_blank > 3000, vim.inspect(bad))
    -- the same with rows of more than 4 KB, which is_blank searches in place
    local LONG = { ("x"):rep(4100), (" "):rep(4100), ("\r"):rep(4100), ("a\r"):rep(2100), (E .. "[0m"):rep(1100) }
    local bad2, n_long, n_blank2 = {}, 0, 0
    for _ = 1, 4000 do
      local parts, long = {}, false
      for k = 1, rnd(10) do
        if rnd(5) == 1 then parts[k] = LONG[rnd(#LONG)]; long = true else parts[k] = TOK[rnd(#TOK)] end
      end
      local t = table.concat(parts)
      if long then n_long = n_long + 1 end
      local want = table.concat(OT.rows(t)):find("[^ \t\v\f]") == nil
      if want then n_blank2 = n_blank2 + 1 end
      if OT.is_blank(t) ~= want and #bad2 < 3 then bad2[#bad2 + 1] = { t = t:sub(1, 80), n = #t, want = want } end
    end
    chk(("B9 is_blank answers as the rows on 4,000 generated texts with rows over 4 KB (%d with a long part, %d blank)"):format(n_long, n_blank2),
        #bad2 == 0 and n_long > 2000 and n_blank2 > 300, vim.inspect(bad2))

    -- The budget (B9b): a later output is read up to its first row that shows, and a
    -- progress bar's row (carriage return updates) back to its last update: never
    -- scanned whole by a Lua pattern. Each is a multi-MB stderr after a stream the cap
    -- cuts, so every build of such a cell runs it; before this budget it took 40 to
    -- 70 ms per build on 4 MB.
    local function big(f)
      local parts, n, size = {}, 0, 0
      while size < 4e6 do n = n + 1; parts[n] = f(n); size = size + #parts[n] end
      return table.concat(parts)
    end
    local later = {
      { "4 MB of plain log lines", big(function(n) return "INFO:root:processing item " .. n .. " ok\n" end) },
      { "a 4 MB progress bar row of carriage return updates",
        big(function(n) return ("\r%3d%%|#####     | %d/100000 [00:10<00:12, 44.2it/s]"):format(n % 100, n) end) .. "\n" },
      { "a 4 MB colored progress bar row",
        big(function(n) return ("\r" .. E .. "[32m%3d%%|#####     | %d/100000" .. E .. "[0m"):format(n % 100, n) end) .. "\n" },
      { "a 4 MB plain row with no line feed", big(function(n) return "token" .. n .. " " end) },
      { "4 MB of CRLF log lines", big(function(n) return "item " .. n .. " ok\r\n" end) },
      { "4 MB of colored log lines", big(function(n) return E .. "[33mWARNING" .. E .. "[0m item " .. n .. "\n" end) },
    }
    local cut = stream(s600)
    for _, k in ipairs(later) do
      local outs = { cut, stream(k[2], "stderr") }
      local best, ans = math.huge, nil
      for _ = 1, 5 do
        local t0 = hrtime()
        ans = more(outs, 1)
        best = math.min(best, (hrtime() - t0) / 1e6)
      end
      chk(("B9b _more_after over %s after a cut stream: shows, at most 1 ms (%.3f ms, best of 5)"):format(k[1], best),
          ans == true and best <= 1, best)
    end
  end)

  -- ── B10 ────────────────────────────────────────────────────────────────
  section("B10 results and errors under a cap: the window is the whole answer (D20)")
  run(function()
    Notebook.max_output_lines = 20 -- fit = 26
    local FIT = 26
    local seed = 12345
    local function rnd(n) seed = (seed * 48271) % 2147483647; return seed % n end
    local function rows_text(n, empties)
      local t = {}
      for i = 1, n do t[i] = E .. "[3" .. (i % 7 + 1) .. "mrow " .. i .. E .. "[0m" end
      for _ = 1, empties do t[#t + 1] = "" end
      return table.concat(t, "\n")
    end
    local sizes = { FIT - 1, FIT, FIT + 1, FIT + 2, 3 * FIT }
    local cells = {}
    for i = 1, 60 do
      local n = sizes[i % #sizes + 1]
      local empties = rnd(4)
      local outs
      local kind = i % 3
      if kind == 0 then outs = { result(rows_text(n, empties)) }
      elseif kind == 1 then outs = { failure("Err" .. i, "msg " .. i, { rows_text(n, empties), "last entry " .. i }) }
      else outs = { stream(rows_text(n, empties)) } end
      local after = rnd(4)
      if after == 1 then outs[#outs + 1] = stream("  \n", "stderr")
      elseif after == 2 then outs[#outs + 1] = result("short " .. i)
      elseif after == 3 then outs[#outs + 1] = failure("E", "short error " .. i, {}) end
      cells[i] = code(outs, "g" .. i)
    end
    local rb0 = Notebook._stats.full_rebuilds
    local hr0 = OT._stats.hidden_reads
    local bad, nul = {}, 0
    for i, cell in ipairs(cells) do
      local lines = Notebook.output_lines(cell)
      for _, l in ipairs(lines) do if l == "\0" then nul = nul + 1 end end
      settle()
      local fl, _, _, _, _, fansi = Notebook._build_full(cell)
      settle()
      if not eq(lines, fl) then bad[#bad + 1] = ("%d lines"):format(i) end
      if not eq(Notebook.output_ansi(cell), resolved(fl, fansi)) then bad[#bad + 1] = ("%d spans"):format(i) end
    end
    chk("B10 60 generated cells: output_lines and output_ansi equal a build with full docs", #bad == 0, table.concat(bad, ", "))
    chk("B10 no placeholder line in any output", nul == 0, nul)
    chk("B10 the window held for all of them: full_rebuilds unchanged", Notebook._stats.full_rebuilds == rb0, Notebook._stats.full_rebuilds - rb0)
    chk("B10 no row a window hides was read (a hidden row is a placeholder, not parsed)", OT._stats.hidden_reads == hr0, OT._stats.hidden_reads - hr0)

    -- a window made too short shows the guard: the build runs again with full docs
    Notebook._window_tail_delta = -4
    local c3 = code({ result(rows_text(3 * FIT, 0)) }, "tail3")
    local r0 = Notebook._stats.full_rebuilds
    local l3 = Notebook.output_lines(c3)
    settle()
    local full3, _, _, _, _, ansi3 = Notebook._build_full(c3)
    settle()
    chk("B10 a window with a too short tail: the build ran again with full docs once", Notebook._stats.full_rebuilds == r0 + 1, Notebook._stats.full_rebuilds - r0)
    chk("B10 ...and its rows and spans equal the full build's, without a placeholder", eq(l3, full3) and eq(Notebook.output_ansi(c3), resolved(full3, ansi3)) and not table.concat(l3, "\n"):find("%z"))
    local c2 = code({ result("one\ntwo") }, "tail2")
    local l2 = Notebook.output_lines(c2)
    chk("B10 a 2-row result with the same delta needs no second run", eq(l2, { "  one", "  two" }) and Notebook._stats.full_rebuilds == r0 + 1, Notebook._stats.full_rebuilds - r0)
    Notebook._window_tail_delta = 0
    Notebook.max_output_lines = 500
  end)

  -- ── B11 ────────────────────────────────────────────────────────────────
  section("B11 a stream grown in the model before the buffer catches up (D23)")
  run(function()
    local nb, buf = mk_nb({ dcell("d1", {}) })
    local cell = nb.cells[1]
    nb:apply_cell_event("d1", { kind = "stream", name = "stdout", text = E .. "[31mone" .. E .. "[0m\n" .. E .. "[32mtwo" .. E .. "[0m\n" })
    Notebook.prefetch(cell)
    settle()
    J._apply_output_sync(nb, { d1 = true })
    settle()
    local o = CellMode.ranges(buf)[1].out_sep
    local function marks() return A._marks_for(buf, 0, vim.api.nvim_buf_line_count(buf) - 1) end
    chk("B11 the sync wrote two rows", o ~= nil and eq(select(2, region(nb, 1)), { "  one", "  two" }))
    chk("B11 and they are colored", eq(marks(), { [o + 1] = { { 2, 5, { IR } } }, [o + 2] = { { 2, 5, { IG } } } }), vim.inspect(marks()))
    -- the model grows; the buffer still holds the rows written
    nb:apply_cell_event("d1", { kind = "stream", name = "stdout", text = E .. "[33mthree" .. E .. "[0m\n" })
    Notebook.prefetch(cell)
    settle()
    chk("B11 the memo is stale (the model grew)", Notebook._peek(cell) == nil)
    chk("B11 every buffer row of the region is still colored from the rows written (not from the newer build)",
        eq(marks(), { [o + 1] = { { 2, 5, { IR } } }, [o + 2] = { { 2, 5, { IG } } } }), vim.inspect(marks()))
    J._apply_output_sync(nb, { d1 = true })
    settle()
    chk("B11 after the sync the new row is colored too",
        eq(marks(), { [o + 1] = { { 2, 5, { IR } } }, [o + 2] = { { 2, 5, { IG } } }, [o + 3] = { { 2, 7, { IY } } } }), vim.inspect(marks()))
    -- the same text in both builds with another color: the rows written win until the sync
    cell.outputs = { stream(E .. "[34mone" .. E .. "[0m\n") }
    Notebook.output_lines(cell)
    settle()
    local before = A._marks_for(buf, o + 1, o + 1)
    chk("B11 the rows written keep their own color for the text they hold (red `one`, not the model's blue)", eq(before, { [o + 1] = { { 2, 5, { IR } } } }), vim.inspect(before))
    drop(nb)
  end)

  -- ── B12 ────────────────────────────────────────────────────────────────
  section("B12 no library call on the UI thread, every build a pool job (AN-07, B4)")
  run(function()
    local c0 = calls()
    local s0 = OT._stats.submits
    local nb, buf, sid = mk_nb({ dcell("p1", {}) })
    local cell = nb.cells[1]
    -- The output event's frame (notebook/frame.lua) prefetches the cell, then writes its rows:
    -- the build must be a pool job submitted before the rows are read, not one made while
    -- they are read. The sync is watched for what had been submitted when it began.
    local real_apply, at_sync = J._apply_output_sync, nil
    J._apply_output_sync = function(...) at_sync = at_sync or OT._stats.submits; return real_apply(...) end
    J._handle_cell_event({ session_id = sid, cell_id = "p1", event = { kind = "stream", name = "stdout", text = E .. "[31mred" .. E .. "[0m\n" } })
    wait(3000, function() return at_sync ~= nil and not J._output_sync_pending(buf) end)
    J._apply_output_sync = real_apply
    chk("B12 the output event's frame submitted the build (prefetch) before its sync read the rows", at_sync ~= nil and at_sync > s0, tostring(at_sync and at_sync - s0))
    local s1 = OT._stats.submits
    chk("B12 the event's record arrives", settle() == true)
    local fb0 = OT._stats.fallback_docs
    local lines = Notebook.output_lines(cell)
    chk("B12 the sync's build after the prefetch makes 0 submits and no Lua builder doc", OT._stats.submits == s1 and OT._stats.fallback_docs == fb0 and eq(lines, { "  red" }),
        ("%d submits, %d docs"):format(OT._stats.submits - s1, OT._stats.fallback_docs - fb0))
    cell._widget_rev = (cell._widget_rev or 0) + 1
    local again = Notebook.output_lines(cell)
    chk("B12 a build after a bump of cell._widget_rev makes 0 submits and 0 fallback docs", OT._stats.submits == s1 and OT._stats.fallback_docs == fb0 and eq(again, lines),
        ("%d submits, %d docs"):format(OT._stats.submits - s1, OT._stats.fallback_docs - fb0))
    -- the debounced sync, then a render
    chk("B12 the debounced sync writes the row", wait(3000, function() return not J._output_sync_pending(buf) and #select(2, region(nb, 1)) == 1 end))
    Render.refresh_sync(nb, vim.fn.bufwinid(buf))
    wait(50, function() return false end)
    chk("B12 after an event, the sync and a render: no jnv_call of kind 1536 or 1537 ran, and builds were submitted", calls() == c0 and OT._stats.submits > s0,
        ("%d calls, %d submits"):format(calls() - c0, OT._stats.submits - s0))

    -- a doc that arrives after the write changes no text, and its colors show after the on_doc redraw
    local real_await = OT.await
    OT.await = function() return false end -- the sync does not wait for the library
    cell.outputs = { stream(E .. "[35mlate" .. E .. "[0m\n") }
    J._apply_output_sync(nb, { p1 = true })
    OT.await = real_await
    local o = CellMode.ranges(buf)[1].out_sep
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local pending = OT._pending()
    chk("B12 written while the record was still running: the row is plain text and has no mark yet",
        eq(select(2, region(nb, 1)), { "  late" }) and pending > 0 and next(A._marks_for(buf, 0, o + 1)) == nil, ("pending %d"):format(pending))
    local redraws = {}
    local real_redraw = vim.api.nvim__redraw
    vim.api.nvim__redraw = function(opts) redraws[#redraws + 1] = opts; return real_redraw(opts) end
    chk("B12 the record arrives (the main loop delivers it)", wait(3000, function() return OT._pending() == 0 end))
    wait(100, function() return #redraws > 0 end)
    vim.api.nvim__redraw = real_redraw
    chk("B12 the arrival changed no text (changedtick unchanged)", vim.api.nvim_buf_get_changedtick(buf) == tick)
    chk("B12 the on_doc redraw asked for the window showing the notebook", #redraws >= 1 and redraws[1].win == vim.fn.bufwinid(buf) and redraws[1].valid == false, vim.inspect(redraws))
    chk("B12 and the colors are there", eq(A._marks_for(buf, 0, o + 1), { [o + 1] = { { 2, 6, { "JupynvimAnsiF_i5" } } } }), vim.inspect(A._marks_for(buf, 0, o + 1)))
    -- the sync waits a moment (8 ms at most) for the records of the rows it writes: for text nobody
    -- asked the pool about earlier, their colors are there when it returns (three tries: a loaded
    -- machine may run the worker late)
    local got_colors = false
    for attempt = 1, 3 do
      cell.outputs = { stream(E .. "[36mwait" .. attempt .. E .. "[0m\n") }
      J._apply_output_sync(nb, { p1 = true })
      local o2 = CellMode.ranges(buf)[1].out_sep
      if next(A._marks_for(buf, 0, o2 + 1)) ~= nil then got_colors = true; break end
      settle()
    end
    chk("B12 a sync waits for the records of the rows it writes: their colors are there when it returns", got_colors)
    drop(nb)

    -- M.open warms the library once the open goes ahead, past the backend check and before the request
    local warmed = 0
    local real_warm = OT.warm
    OT.warm = function(...) warmed = warmed + 1; return real_warm(...) end
    local real_notify, real_ensure = vim.notify, J._ensure_client
    vim.notify = function() end
    -- an open that stops at the backend check loads nothing (the installer's case "a session that found the library missing" relies on it)
    J._ensure_client = function() error("no backend in this spec") end
    pcall(J.open, TMPD .. "/nothing.ipynb")
    local stopped = warmed
    -- an open that goes ahead warms the library, before it asks the backend for anything
    -- a local open waits for its answer with call_blocking (a remote one with call_sync): both refuse
    local refuse = function() return "no backend in this spec" end
    local stub = { call_sync = refuse, call_blocking = refuse }
    J._ensure_client = function() return stub end
    local open_ok, open_err = pcall(J.open, TMPD .. "/nothing.ipynb")
    vim.notify, J._ensure_client, OT.warm = real_notify, real_ensure, real_warm
    chk("B12 M.open ends cleanly on the backend's refusal", open_ok, tostring(open_err))
    chk("B12 M.open stopped at the backend check does not warm the library", stopped == 0, stopped)
    chk("B12 M.open that goes ahead calls OT.warm()", warmed == 1, warmed)
  end)

  -- ── B13 ────────────────────────────────────────────────────────────────
  section("B13 shared groups (AN-08)")
  run(function()
    local script = ([==[
      vim.opt.runtimepath:prepend(%q)
      package.path = %q .. "/lua/?.lua;" .. %q .. "/lua/?/init.lua;" .. package.path
      vim.o.termguicolors = true
      local Notebook = require("jupynvim.notebook")
      local OT = require("jupynvim.notebook.outtext")
      OT.warm()
      OT._wait_ready(10000)
      local E = "\27"
      local function cell(text) return { id = "c", cell_type = "code", outputs = { { output_type = "stream", name = "stdout", text = text } } } end
      local cells = { cell(E .. "[31mone" .. E .. "[0m\n"), cell(E .. "[31mtwo" .. E .. "[0m\n"), cell(E .. "[38;2;1;2;3mthree" .. E .. "[0m\n") }
      for _, c in ipairs(cells) do Notebook.output_lines(c) end
      OT.await(5000)
      local names, n = {}, 0
      for _, c in ipairs(cells) do
        local sp = Notebook.output_ansi(c)
        names[#names + 1] = table.concat(sp[1][1][3], ",")
      end
      for name in pairs(vim.api.nvim_get_hl(0, {})) do if name:find("^JupynvimAnsi") then n = n + 1 end end
      io.write("RESULT " .. vim.json.encode({ names = names, count = n, ready = OT.native_ready() }) .. "\n")
      vim.cmd("qa!")
    ]==]):format(REPO, REPO, REPO)
    local oneline = script:gsub("\n", " ")
    local res = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", "lua " .. oneline }, { text = true, timeout = 60000 }):wait()
    local line = (res.stdout or ""):match("RESULT (%b{})") or (res.stderr or ""):match("RESULT (%b{})")
    local ok, v = pcall(vim.json.decode, line or "null")
    chk("B13 a clean Neovim ran the three cells", ok and type(v) == "table" and v.ready == true, (res.stdout or "") .. (res.stderr or ""))
    if ok and type(v) == "table" then
      chk("B13 both reds use JupynvimAnsiF_i1, the truecolor one its own group", v.names and v.names[1] == "JupynvimAnsiF_i1" and v.names[2] == "JupynvimAnsiF_i1" and v.names[3] == "JupynvimAnsiF_x010203", vim.inspect(v.names))
      chk("B13 the JupynvimAnsi group count is 16 plus the 2 distinct values", v.count == 18, v.count)
    end
  end)

  -- ── B14 ────────────────────────────────────────────────────────────────
  section("B14 every output type with every SGR form (AN-04)")
  run(function()
    local FORMS = {
      { "bold", "1", { "JupynvimAnsiA_1" } },
      { "dim", "2", { "JupynvimAnsiF_d" } },
      { "red", "31", { "JupynvimAnsiF_i1" } },
      { "bright", "91", { "JupynvimAnsiF_i9" } },
      { "bgred", "41", { "JupynvimAnsiB_i1" } },
      { "c196", "38;5;196", { "JupynvimAnsiF_i196" } },
      { "bg21", "48;5;21", { "JupynvimAnsiB_i21" } },
      { "rgb", "38;2;10;200;30", { "JupynvimAnsiF_x0ac81e" } },
      { "bgrgb", "48;2;1;2;3", { "JupynvimAnsiB_x010203" } },
      { "italic", "3", { "JupynvimAnsiA_4" } },
      { "under", "4", { "JupynvimAnsiA_256" } },
      { "curly", "4:3", { "JupynvimAnsiA_768" } },
      { "strike", "9", { "JupynvimAnsiA_8" } },
      { "rev", "7", { "JupynvimAnsiA_16" } },
    }
    local rows = {}
    for i, f in ipairs(FORMS) do rows[i] = "pre " .. E .. "[" .. f[2] .. "mw" .. f[1] .. E .. "[0m post" end
    local text = table.concat(rows, "\n")
    local cases = {
      { "stdout", code({ stream(text, "stdout") }) },
      { "stderr", code({ stream(text, "stderr") }) },
      { "execute_result", code({ result(text, "execute_result") }) },
      { "display_data", code({ result(text, "display_data") }) },
      { "error evalue", code({ failure("E", text, {}) }) },
      { "traceback", code({ failure("", "", { text }) }) },
    }
    for _, case in ipairs(cases) do
      local lines = Notebook.output_lines(case[2])
      settle()
      local sp = Notebook.output_ansi(case[2])
      local bad = {}
      for _, f in ipairs(FORMS) do
        local word = "w" .. f[1]
        local at
        for k, l in ipairs(lines) do
          local c = l:find(word .. " post", 1, true)
          if c then at = { k, c - 1 } end
        end
        local got
        if at then
          for _, s in ipairs(sp[at[1]] or {}) do
            if s[1] == at[2] and s[2] == at[2] + #word then got = s[3] end
          end
        end
        if not eq(got, f[3]) then bad[#bad + 1] = ("%s: %s"):format(f[1], vim.inspect(got)) end
      end
      chk(("B14 %s: all %d forms give their groups over exactly their word"):format(case[1], #FORMS), #bad == 0, table.concat(bad, "; "))
      chk(("B14 %s: no escape in any row, and the words around the colors have no span"):format(case[1]),
          not table.concat(lines):find(E, 1, true) and (function()
            for k, l in ipairs(lines) do
              for _, s in ipairs(sp[k] or {}) do
                local t = l:sub(s[1] + 1, s[2])
                if t:find("pre", 1, true) or t:find("post", 1, true) then return false end
              end
            end
            return true
          end)())
    end
  end)

  -- ── B15 ────────────────────────────────────────────────────────────────
  section("B15 the decoration provider draws the marks (ephemeral, priority 5002), within its budget")
  run(function()
    local rows = {}
    for i = 1, 40 do
      local parts = {}
      for s = 1, 8 do parts[s] = E .. "[3" .. (s % 7 + 1) .. ";1mw" .. s .. E .. "[0m" end
      rows[i] = table.concat(parts, " ")
    end
    local nb, buf = mk_nb({ dcell("v1", { stream(table.concat(rows, "\n") .. "\n") }) })
    settle()
    local win = vim.fn.bufwinid(buf)
    local lines0 = vim.o.lines
    pcall(function() vim.o.lines = 60 end)
    local seen = {}
    local real_set = vim.api.nvim_buf_set_extmark
    vim.api.nvim_buf_set_extmark = function(b, ns, row, col, opts)
      if ns == A.NS then
        seen[#seen + 1] = { row = row, col = col, end_col = opts.end_col, hl = opts.hl_group, eph = opts.ephemeral, prio = opts.priority }
      end
      return real_set(b, ns, row, col, opts)
    end
    -- The provider runs in the interpreter (ansi.lua _provider_fns): no trace starts in
    -- its functions. The traces earlier sections compiled are flushed first, so a loop
    -- of the provider that the JIT may take is hot again here.
    local in_provider = {}
    for _, f in ipairs(A._provider_fns()) do in_provider[f] = true end
    in_provider[Notebook._resolve] = true
    local starts_in, starts_all, has_jit = 0, 0, type(jit) == "table" and type(jit.attach) == "function"
    local function on_trace(what, _, func)
      if what == "start" then
        starts_all = starts_all + 1
        if in_provider[func] then starts_in = starts_in + 1 end
      end
    end
    if has_jit then jit.flush(); jit.attach(on_trace, "trace") end
    local w0, r0, m0, t0 = A._stats.wins, A._stats.rows, A._stats.marks, A._stats.ns
    vim.cmd("redraw!")
    vim.api.nvim_buf_set_extmark = real_set
    local o = CellMode.ranges(buf)[1].out_sep
    chk("B15 a redraw ran the provider for the window", A._stats.wins > w0, A._stats.wins - w0)
    local first = {}
    for _, m in ipairs(seen) do if m.row == o + 1 then first[#first + 1] = m end end
    chk("B15 every mark is one group over one span, ephemeral, at priority 5002",
        #seen > 0 and (function() for _, m in ipairs(seen) do if m.eph ~= true or m.prio ~= 5002 or type(m.hl) ~= "string" then return false end end return true end)(),
        vim.inspect(seen[1]))
    chk("B15 the first colored row got 8 spans of 2 groups: 16 marks, each group over the span's columns", #first == 16 and first[1].col == 2 and first[1].end_col == 4 and first[2].hl == "JupynvimAnsiA_1",
        vim.inspect(first[1]) .. vim.inspect(first[2]) .. " " .. #first)
    chk("B15 the provider looked at the visible rows only, and set a mark per group", A._stats.rows - r0 <= vim.fn.winheight(win) + 2 and A._stats.marks - m0 == #seen,
        ("%d rows, %d marks, %d seen"):format(A._stats.rows - r0, A._stats.marks - m0, #seen))
    -- The best of at least 3 and at most 10 means of 10 redraws, 25 ms apart: the time
    -- is nearly all Neovim's own extmark calls (640 here), so it is decided by the core
    -- the scheduler runs Neovim on. Under load a run can stay on a slower core for a
    -- few batches in a row (about 4 times as long), and a pause lets it move.
    local per, all_ran, means = math.huge, true, {}
    local tall, nred = 0, 0
    for b = 1, 10 do
      if b > 3 and per <= 1 then break end
      if b > 1 then vim.wait(25) end
      local w1, t1, ts = A._stats.wins, A._stats.ns, hrtime()
      for _ = 1, 10 do vim.api.nvim__redraw({ win = win, valid = false, flush = true }) end
      tall, nred = tall + (hrtime() - ts), nred + 10
      local ran = A._stats.wins - w1
      if ran < 1 then all_ran = false end
      means[b] = ("%.3f"):format((A._stats.ns - t1) / 1e6 / math.max(1, ran))
      per = math.min(per, tonumber(means[b]))
    end
    io.write(("  B15 the provider took %.3f ms per redraw of the window (best of %d means of 10 redraws: %s; %.1f ms each with the redraw itself)\n")
      :format(per, #means, table.concat(means, ", "), tall / 1e6 / nred))
    chk(("B15 at most 1 ms per redraw of 40 colored rows of 8 spans and 2 groups (%.3f ms, best of %d means of 10)"):format(per, #means), all_ran and per <= 1, per)
    if has_jit then jit.attach(on_trace) end
    chk(("B15 no trace started in the provider's functions over %d redraws (%d started elsewhere)"):format(nred + 1, starts_all - starts_in),
        has_jit and starts_in == 0, starts_in)
    pcall(function() vim.o.lines = lines0 end)
    drop(nb)
  end)

  -- ── B15b ───────────────────────────────────────────────────────────────
  section("B15b a change of the 16 base groups reaches what is on screen, with no redefine() from anyone")
  run(function()
    local nb, buf = mk_nb({ dcell("v1", { stream(E .. "[31mred" .. E .. "[0m " .. E .. "[2;31mdim" .. E .. "[0m " .. E .. "[41mback" .. E .. "[0m\n") }) })
    settle()
    vim.cmd("redraw!")
    local F, D, B = A.groups(IDX + 1, 0, 0, 0)[1], A.groups(IDX + 1, 0, 0, 2)[1], A.groups(0, IDX + 1, 0, 0)[1]
    chk("B15b the families the output uses", F == "JupynvimAnsiF_i1" and D == "JupynvimAnsiF_i1_d" and B == "JupynvimAnsiB_i1", ("%s %s %s"):format(F, D, B))
    local function settled(fg)
      return wait(1000, function()
        vim.cmd("redraw")
        return hl(F).fg == fg
      end)
    end
    A._canvas_override = "#222436"
    A.redefine()
    local r0 = A._stats.redefines
    -- one :hi, as a user types it: nothing else runs but the redraw Neovim does after it
    vim.cmd("hi JupynvimAnsi1 guifg=#ff5555")
    chk("B15b :hi: the foreground the output is painted with follows", settled(0xff5555), vim.inspect(hl(F)))
    chk("B15b :hi: so do the background", hl(B).bg == 0xff5555, vim.inspect(hl(B)))
    chk("B15b :hi: and the dimmed foreground, halfway to the canvas", hl(D).fg == hexn(blend("#ff5555", "#222436")), vim.inspect(hl(D)))
    chk("B15b :hi: one redefine, and it settles (a redraw after it sets nothing again)", A._stats.redefines == r0 + 1, A._stats.redefines - r0)
    vim.cmd("redraw!")
    vim.wait(30)
    chk("B15b ...another redraw changes nothing", A._stats.redefines == r0 + 1, A._stats.redefines - r0)
    chk("B15b color16 and the base group agree with the screen", A.color16(1) == "#ff5555" and select(2, A.color16(1)) == "user")

    -- nvim_set_hl, the same
    vim.api.nvim_set_hl(0, "JupynvimAnsi1", { fg = "#00ff88" })
    chk("B15b nvim_set_hl: followed too", settled(0x00ff88) and hl(B).bg == 0x00ff88 and hl(D).fg == hexn(blend("#00ff88", "#222436")),
        vim.inspect({ hl(F), hl(B), hl(D) }))

    -- a link is a change of what the group draws
    vim.api.nvim_set_hl(0, "JnvTestRed", { fg = "#aa0011" })
    vim.cmd("hi! link JupynvimAnsi1 JnvTestRed")
    chk("B15b a link: followed", settled(0xaa0011), vim.inspect(hl(F)))
    vim.cmd("hi! link JupynvimAnsi1 NONE")

    -- a ColorScheme autocommand made after setup() runs after jupynvim's own handler
    local group = vim.api.nvim_create_augroup("jnv_test_user_colors", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = function() vim.cmd("hi JupynvimAnsi1 guifg=#abcdef") end })
    vim.cmd("colorscheme default")
    chk("B15b a user's ColorScheme autocommand that runs after ours: followed", settled(0xabcdef) and hl(B).bg == 0xabcdef, vim.inspect(hl(F)))
    vim.api.nvim_del_augroup_by_id(group)

    -- 'termguicolors' off: the terminal color follows, the user's ctermfg first
    vim.cmd("hi JupynvimAnsi1 guifg=#ff5555")
    chk("B15b text mode: a guifg gives the family its nearest terminal color", settled(0xff5555) and hl(F).ctermfg == 203 and hl(B).ctermbg == 203, vim.inspect(hl(F)))
    vim.cmd("hi JupynvimAnsi1 ctermfg=9")
    chk("B15b text mode: a ctermfg goes to the family as it is", wait(1000, function() vim.cmd("redraw"); return hl(F).ctermfg == 9 end) and hl(B).ctermbg == 9, vim.inspect(hl(F)))

    -- given back: the color the terminal, the colorscheme or the defaults say
    vim.cmd("hi clear JupynvimAnsi1")
    chk("B15b hi clear of the one group: the family goes back, with its terminal color",
        wait(1000, function() vim.cmd("redraw"); return hl(F).fg ~= 0xff5555 end) and select(2, A.color16(1)) ~= "user" and hl(F).ctermfg == 1, vim.inspect(hl(F)))

    -- the dimmed groups copy the default foreground and the canvas too
    do
      local FD = A.groups(0, 0, 0, 2)[1]
      local text0, normal0, no_palette0 = hl("JupynvimOutputText"), hl("Normal"), A._force_no_palette
      vim.cmd("hi JupynvimOutputText guifg=#aabbcc")
      chk("B15b the default foreground dimmed follows JupynvimOutputText", FD == "JupynvimAnsiF_d"
          and wait(1000, function() vim.cmd("redraw"); return hl(FD).fg == hexn(blend("#aabbcc", "#222436")) end), vim.inspect(hl(FD)))
      A._canvas_override, A._force_no_palette = nil, true
      vim.cmd("hi Normal guibg=#101010")
      chk("B15b the dimmed groups follow a canvas changed by hand", wait(1000, function()
        vim.cmd("redraw")
        return hl(FD).fg == hexn(blend("#aabbcc", "#101010"))
      end), vim.inspect(hl(FD)))
      A._force_no_palette = no_palette0
      vim.api.nvim_set_hl(0, "JupynvimOutputText", text0)
      vim.api.nvim_set_hl(0, "Normal", normal0)
      A._canvas_override = "#222436"
      A.redefine()
    end

    -- only a redraw of a notebook window looks: with none on screen the change waits for one
    local win = vim.fn.bufwinid(buf)
    local n0 = A._stats.redefines
    vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(false, true))
    vim.cmd("hi JupynvimAnsi1 guifg=#123123")
    vim.cmd("redraw!")
    vim.wait(30)
    chk("B15b no notebook on screen: nothing is compared or set again", A._stats.redefines == n0, A._stats.redefines - n0)
    vim.api.nvim_win_set_buf(win, buf)
    chk("B15b back on screen: followed", settled(0x123123), vim.inspect(hl(F)))
    vim.cmd("hi clear JupynvimAnsi1")
    A._canvas_override = nil
    A.redefine()
    drop(nb)
  end)

  -- ── B16 ────────────────────────────────────────────────────────────────
  section("B16 the builder's parts")
  run(function()
    local cap = { head = 500, tail = 5, fit = 506 }
    local h, t = Notebook._text_params(cap, false)
    chk("B16 _text_params: capped gives (fit + 1, OUTPUT_TAIL)", h == 507 and t == 5, tostring(h) .. " " .. tostring(t))
    chk("B16 ...a full build and no cap give nil", Notebook._text_params(cap, true) == nil and Notebook._text_params(nil, false) == nil)
    local o = stream("a\n" .. E .. "[31mb" .. E .. "[0m\nc\n")
    local rows, mark, hidden, refs = Notebook._stream_rows(o.text, nil, nil, o)
    chk("B16 _stream_rows without a cap: the rows, no marker, a reference per row into one record",
        eq(rows, { "a", "b", "c" }) and mark == nil and hidden == 0 and #refs == 3 and refs[1].rec == refs[2].rec and refs[2].i == 2, vim.inspect({ rows, refs }))
    local big = {}
    for i = 1, 600 do big[i] = "r" .. i end
    local ob = stream(table.concat(big, "\n"))
    local r2, m2, h2, f2 = Notebook._stream_rows(ob.text, cap, function() return false end, ob)
    chk("B16 _stream_rows under a cap: 500 rows, the marker, 5 rows; the marker has no reference",
        #r2 == 506 and m2 == 501 and h2 == 95 and f2[501] == nil and f2[1] ~= nil and f2[506].i == 600, ("%d %s %s"):format(#r2, tostring(m2), tostring(h2)))
    chk("B16 _strip_ansi keeps its meaning for other callers", Notebook._strip_ansi(E .. "[31mx" .. E .. "[0m\r\ny") == "x\ny")
    local nilcell = { id = "n", cell_type = "code", outputs = { stream("x"), vim.NIL } }
    chk("B16 prefetch survives a vim.NIL output and a cell without outputs", pcall(Notebook.prefetch, nilcell) and pcall(Notebook.prefetch, { id = "q", cell_type = "code" }))
  end)

  -- ── B17 ────────────────────────────────────────────────────────────────
  -- setup() and every ColorScheme end in ansi.redefine(); with the output builder loaded
  -- and the library up (as in every notebook session) it must not call get() of a palette
  -- that has derived nothing: that starts a derivation, and nothing may start there.
  section("B17 the canvas does not start the palette")
  run(function()
    local gets, state = 0, "waiting"
    local saved, was_forced = package.loaded["jupynvim.palette"], A._force_no_palette
    package.loaded["jupynvim.palette"] = {
      setup = function() end,
      when_ready = function() end,
      info = function() return { state = state } end,
      get = function() gets = gets + 1; return state == "ok" and { canvas = "#101010" } or nil end,
    }
    A._force_no_palette = false
    vim.api.nvim_set_hl(0, "Normal", { fg = "#c8d3f5", bg = "#222436" })
    local dim = A.groups(0x01000001, 0, 0, 2)[1]
    A.redefine()
    local before = gets
    local fg0 = hl(dim).fg
    state = "ok"
    A.redefine()
    local fg1 = hl(dim).fg
    package.loaded["jupynvim.palette"], A._force_no_palette = saved, was_forced
    A.redefine()
    chk("B17 redefine() with the library up and nothing derived does not call get()", before == 0, before)
    chk("B17 ...the canvas is Normal's background then", fg0 == hexn(blend(A.color16(1), "#222436")), vim.inspect(hl(dim)))
    chk("B17 ...and the palette's once it derived", gets >= 1 and fg1 == hexn(blend(A.color16(1), "#101010")), ("%d gets, %s"):format(gets, tostring(fg1)))
  end)

  Notebook.max_output_lines = 500
end
end -- part B
-- ═══════════════════════════════════════════════════════════════════════════
-- Part C: the language label in a cell's footer (the name VS Code shows, #42)
-- ═══════════════════════════════════════════════════════════════════════════
if has_part("C") then
section("part C: the language label")
do
  local J = require("jupynvim")
  local Notebook = require("jupynvim.notebook")
  local Render = require("jupynvim.notebook.render")
  local CellMode = require("jupynvim.notebook.cellmode")
  -- a section that raises is one failed check, and the sections after it still run
  local function run(fn)
    local ok, err = pcall(fn)
    if not ok then chk("C a section ran without an error", false, err) end
  end
  local TMPD = vim.fn.tempname()
  vim.fn.mkdir(TMPD, "p")

  plain_colors()
  vim.o.termguicolors = true
  vim.o.background = "dark"
  J.setup({ log_level = "warn", auto_venv = false })
  J.config.auto_venv = false

  -- ── C1 ─────────────────────────────────────────────────────────────────
  section("C1 language_name")
  run(function()
    chk("C1 the functions exist", type(Notebook.language_name) == "function" and type(Notebook.LANG_NAMES) == "table"
      and type(Notebook.label_from_metadata) == "function" and type(Notebook.language_label) == "function")
    local LN = Notebook.language_name
    if type(LN) ~= "function" then return end
    local function table_chk(name, cases)
      local bad = {}
      for _, c in ipairs(cases) do
        local ok, got = pcall(LN, c[1])
        if not ok or got ~= c[2] then
          bad[#bad + 1] = ("%s -> %s (want %s)"):format(vim.inspect(c[1]), ok and vim.inspect(got) or ("error " .. tostring(got)), vim.inspect(c[2]))
        end
      end
      chk(name, #bad == 0, table.concat(bad, "; "))
    end
    table_chk("C1 Python in every spelling a kernelspec uses", {
      { "python", "Python" }, { "Python 3", "Python" }, { "python3", "Python" }, { "python3.12", "Python" },
      { "ipython", "Python" }, { "IPython", "Python" }, { "ipython3", "Python" }, { "  python  ", "Python" },
    })
    table_chk("C1 Julia, with and without a version", {
      { "julia", "Julia" }, { "Julia", "Julia" }, { "julia-1.12", "Julia" }, { "Julia 1.10.4", "Julia" },
      { "julia_1.9", "Julia" }, { "JULIA", "Julia" },
    })
    table_chk("C1 R", { { "R", "R" }, { "r", "R" }, { "R 4.3", "R" } })
    table_chk("C1 names VS Code spells its own way", {
      { "C++17", "C++" }, { "c++11", "C++" }, { "cpp", "C++" }, { "c#", "C#" }, { "csharp", "C#" }, { "F#", "F#" },
      { "bash", "Shell Script" }, { "zsh", "Shell Script" }, { "sh", "Shell Script" },
      { "javascript", "JavaScript" }, { "node", "JavaScript" }, { "typescript", "TypeScript" },
      { "powershell", "PowerShell" }, { "matlab", "MATLAB" }, { "sql", "SQL" }, { "php", "PHP" },
      { "ocaml", "OCaml" }, { "sas", "SAS" }, { "q#", "Q#" }, { "SageMath", "SageMath" }, { "sage", "SageMath" },
      { "Wolfram Language", "Wolfram Language" }, { "mathematica", "Wolfram Language" }, { "markdown", "Markdown" },
      { "scala", "Scala" }, { "kotlin", "Kotlin" }, { "go", "Go" }, { "rust", "Rust" }, { "haskell", "Haskell" },
    })
    table_chk("C1 a language the table does not know keeps its name, a lower-case one with a capital", {
      { "coconut", "Coconut" }, { "Coconut", "Coconut" }, { "xeus-cling", "xeus-cling" }, { "Gnu Octave", "Gnu Octave" },
      { "nix2", "Nix2" }, { "Vala", "Vala" },
    })
    table_chk("C1 no language at all", {
      { "", nil }, { "   ", nil }, { "plaintext", nil }, { "Plain Text", nil }, { "text", nil }, { "TEXT", nil },
      { " plaintext ", nil }, { nil, nil }, { 42, nil }, { true, nil }, { {}, nil }, { vim.NIL, nil },
    })
    table_chk("C1 control characters are removed", {
      { "ju\27lia", "Julia" }, { "py\0thon", "Python" }, { "\n\t", nil },
      { "julia\n", "Julia" },
    })
    local long = LN(("ab"):rep(20))
    local capped = "A" .. ("ab"):rep(20):sub(2)
    chk("C1 a 40-character name is its first 23 characters and an ellipsis", long == capped:sub(1, 23) .. "…", vim.inspect(long))
    chk("C1 ...which is 24 cells wide", type(long) == "string" and vim.fn.strwidth(long) == 24, vim.inspect(long))
    chk("C1 a name of 24 cells is left alone", LN(("Q"):rep(24)) == ("Q"):rep(24) and LN(("é"):rep(24)) == ("é"):rep(24))
    local wide = LN(("语"):rep(30))
    chk("C1 wide characters are cut by display cells, never past 24", type(wide) == "string" and vim.fn.strwidth(wide) <= 24
      and wide:sub(-3) == "…" and vim.startswith(wide, "语语语"), vim.inspect(wide))
    chk("C1 every table entry is a name VS Code shows (no empty or padded value)", (function()
      for k, v in pairs(Notebook.LANG_NAMES) do
        if type(k) ~= "string" or k ~= k:lower() or type(v) ~= "string" or v == "" or v ~= vim.trim(v) then return false, k end
      end
      return true
    end)())
    -- the same call again gives the same answer (a cache must not change one)
    chk("C1 a repeated call gives the same answer", LN("Julia 1.9") == "Julia" and LN("Julia 1.9") == "Julia" and LN(nil) == nil)
  end)

  -- ── C2 ─────────────────────────────────────────────────────────────────
  section("C2 label_from_metadata")
  run(function()
    local LM = Notebook.label_from_metadata
    if type(LM) ~= "function" then chk("C2 label_from_metadata exists", false); return end
    local function m(info, spec)
      local t = {}
      if info ~= nil then t.language_info = { name = info } end
      if spec ~= nil then t.kernelspec = { language = spec } end
      return t
    end
    chk("C2 language_info.name wins over kernelspec.language", LM(m("julia", "python")) == "Julia", tostring(LM(m("julia", "python"))))
    chk("C2 only kernelspec.language gives that", LM(m(nil, "R")) == "R", tostring(LM(m(nil, "R"))))
    chk("C2 only language_info.name gives that", LM(m("Python", nil)) == "Python")
    chk("C2 language_info.name plaintext (no kernel picked) falls to kernelspec.language", LM(m("plaintext", "python")) == "Python",
      tostring(LM(m("plaintext", "python"))))
    chk("C2 ...and to nothing when kernelspec.language is no language either", LM(m("plaintext", "text")) == nil)
    chk("C2 an empty table and nil give nil", LM({}) == nil and LM(nil) == nil)
    chk("C2 a metadata of the wrong shape gives nil, never an error",
      LM({ language_info = "x", kernelspec = 3 }) == nil and LM({ language_info = vim.NIL, kernelspec = vim.NIL }) == nil
      and LM({ language_info = { name = 5 }, kernelspec = { language = {} } }) == nil and LM("x") == nil)
    chk("C2 a version in the name is dropped", LM(m("julia-1.12", nil)) == "Julia" and LM({ kernelspec = { language = "C++17" } }) == "C++")
  end)

  -- ── C3 ─────────────────────────────────────────────────────────────────
  section("C3 language_label")
  run(function()
    local LL = Notebook.language_label
    if type(LL) ~= "function" then chk("C3 language_label exists", false); return end
    chk("C3 the started kernel's language wins over the metadata's", LL({ kernel_language = "R", notebook_meta = { label = "Julia" } }) == "R")
    chk("C3 with no kernel the metadata's label", LL({ notebook_meta = { label = "Julia" } }) == "Julia")
    chk("C3 neither gives Python", LL({}) == "Python" and LL({ notebook_meta = {} }) == "Python" and LL(nil) == "Python")
    chk("C3 a kernel language that is no language falls to the label", LL({ kernel_language = "plaintext", notebook_meta = { label = "Julia" } }) == "Julia"
      and LL({ kernel_language = "", notebook_meta = { label = "R" } }) == "R")
    chk("C3 the kernel's language is shown the VS Code way", LL({ kernel_language = "julia" }) == "Julia" and LL({ kernel_language = "coconut" }) == "Coconut"
      and LL({ kernel_language = "python" }) == "Python" and LL({ kernel_language = "Wolfram Language" }) == "Wolfram Language")
  end)

  -- ── the footers a notebook draws ───────────────────────────────────────
  local SEQ = 0
  local function mk_nb(cells, meta)
    SEQ = SEQ + 1
    local b = vim.api.nvim_create_buf(false, true)
    vim.bo[b].buftype = "acwrite"
    vim.bo[b].swapfile = false
    vim.api.nvim_set_current_buf(b)
    local nb = Notebook.create(b, TMPD .. "/lang-" .. SEQ .. ".ipynb", "lang-spec-" .. SEQ, { cells = cells })
    -- what M.open stores from the snapshot's metadata
    nb.notebook_meta = { language = "python", label = Notebook.label_from_metadata and Notebook.label_from_metadata(meta) or nil }
    J._populate_buffer(nb)
    return nb, b
  end
  -- every row below a cell's box that ends the box: the bottom border with the label
  local function footers(nb)
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(nb.buf, nb.border_ns, 0, -1, { details = true })) do
      for _, vl in ipairs(m[4].virt_lines or {}) do
        local s = ""
        for _, c in ipairs(vl) do s = s .. c[1] end
        if vim.endswith(s, "╯") then out[#out + 1] = s end
      end
    end
    return out
  end
  local function drop(nb)
    Notebook.remove(nb.buf)
    pcall(vim.api.nvim_buf_delete, nb.buf, { force = true })
  end

  -- ── C4 ─────────────────────────────────────────────────────────────────
  section("C4 the footer")
  run(function()
    local meta = { kernelspec = { name = "julia-1.12", language = "julia", display_name = "Julia 1.12" }, language_info = { name = "julia" } }
    local nb, b = mk_nb({
      { id = "m1", cell_type = "markdown", source = "# Title" },
      { id = "c1", cell_type = "code", source = "x = 1", metadata = vim.empty_dict(), execution_count = 1, outputs = {} },
      { id = "r1", cell_type = "raw", source = "raw text" },
      { id = "c2", cell_type = "code", source = "y = 2", metadata = vim.empty_dict(), execution_count = 2, outputs = {} },
    }, meta)
    local win = vim.api.nvim_get_current_win()
    CellMode.attach(b, J)
    local R = CellMode.ranges(b)
    vim.api.nvim_win_set_cursor(win, { R[2].start + 1, 0 })
    Render.refresh_sync(nb, win)
    local f = footers(nb)
    chk("C4 a Julia notebook: both code cells end their box with Julia", #f == 2 and vim.endswith(f[1], "─ Julia ─╯") and vim.endswith(f[2], "─ Julia ─╯"),
      vim.inspect(f))
    chk("C4 ...and nothing says Python", not table.concat(f, "\n"):find("Python", 1, true))
    -- :JupynvimDebugFrames lists a frame row by its corners, whatever the label says
    do
      local setreg = vim.fn.setreg
      vim.fn.setreg = function() end -- the command copies its dump to the clipboard
      local ok, dump = pcall(vim.api.nvim_exec2, "JupynvimDebugFrames", { output = true })
      vim.fn.setreg = setreg
      local _, bottoms = tostring(ok and dump.output or dump):gsub("row %d+ +width=%d+ +\"%s*╰", "")
      chk("C4 :JupynvimDebugFrames lists the footers of a Julia notebook", ok and bottoms >= 2, ok and dump.output or dump)
    end
    chk("C4 ...the label sits where the old one did, after the status and before the corner", f[1] ~= nil
      and (f[1]:find("[1]", 1, true) or 1e9) < (f[1]:find("Julia", 1, true) or 0), vim.inspect(f))
    nb.kernel_language = "R"
    Render.refresh_sync(nb, win)
    f = footers(nb)
    chk("C4 after the started kernel says R, every code cell ends with R", #f == 2 and vim.endswith(f[1], "─ R ─╯") and vim.endswith(f[2], "─ R ─╯"),
      vim.inspect(f))
    -- the frame keeps its width whatever the label
    local w0 = vim.fn.strwidth(f[1] or "")
    nb.kernel_language = "Wolfram Language"
    Render.refresh_sync(nb, win)
    f = footers(nb)
    chk("C4 a long label keeps the footer's width", #f == 2 and vim.endswith(f[1], "─ Wolfram Language ─╯") and vim.fn.strwidth(f[1]) == w0,
      ("%s vs %d"):format(vim.inspect(f), w0))
    nb.kernel_language = "R"
    -- a raw cell being edited and a markdown cell being edited
    vim.api.nvim_win_set_cursor(win, { R[3].start + 1, 0 })
    CellMode.enter_edit(b)
    Render.refresh_sync(nb, win)
    f = footers(nb)
    chk("C4 a raw cell being edited ends its box with Raw", #f == 3 and vim.endswith(f[2], "─ Raw ─╯") and vim.endswith(f[1], "─ R ─╯") and vim.endswith(f[3], "─ R ─╯"),
      vim.inspect(f))
    CellMode.enter_command(b)
    vim.api.nvim_win_set_cursor(win, { R[1].start + 1, 0 })
    CellMode.enter_edit(b)
    Render.refresh_sync(nb, win)
    f = footers(nb)
    chk("C4 a markdown cell being edited ends its box with Markdown", #f == 3 and vim.endswith(f[1], "─ Markdown ─╯") and vim.endswith(f[2], "─ R ─╯"),
      vim.inspect(f))
    CellMode.enter_command(b)
    -- a notebook with no language anywhere
    drop(nb)
    local nb2, b2 = mk_nb({ { id = "c1", cell_type = "code", source = "1", metadata = vim.empty_dict(), execution_count = 1, outputs = {} } }, {})
    local win2 = vim.api.nvim_get_current_win()
    Render.refresh_sync(nb2, win2)
    f = footers(nb2)
    chk("C4 a notebook with no language metadata and no kernel says Python", #f == 1 and vim.endswith(f[1], "─ Python ─╯"), vim.inspect(f))
    drop(nb2)
  end)

  -- ── C5 ─────────────────────────────────────────────────────────────────
  section("C5 start_kernel's reply sets the language")
  run(function()
    local meta = { kernelspec = { name = "julia-1.12", language = "julia" }, language_info = { name = "julia" } }
    local nb, b = mk_nb({
      { id = "c1", cell_type = "code", source = "x = 1", metadata = vim.empty_dict(), execution_count = 1, outputs = {} },
    }, meta)
    nb.notebook_meta.language = "julia"
    local win = vim.api.nvim_get_current_win()
    local replies, calls = {}, {}
    local saved_client, saved_notify, saved_av = J.client, vim.notify, J.config.auto_venv
    J.config.auto_venv = false
    J.client = {
      job = 1,
      call = function(_, method, params, cb)
        calls[#calls + 1] = method
        if method == "start_kernel" then
          local r = table.remove(replies, 1)
          if r.err then cb(r.err, nil) else cb(nil, r.res) end
        else
          cb(nil, {})
        end
      end,
    }
    vim.notify = function() end
    local body_ok, body_err = pcall(function()
      local function start(reply, kernel_name)
        replies[#replies + 1] = reply
        J.start_kernel(b, kernel_name)
      end
      local function wait_footer(suffix)
        return vim.wait(2000, function()
          local f = footers(nb)
          return #f == 1 and vim.endswith(f[1], suffix)
        end, 5)
      end
      Render.refresh_sync(nb, win)
      chk("C5 before any kernel the footer is the metadata's", vim.endswith(footers(nb)[1] or "", "─ Julia ─╯"), vim.inspect(footers(nb)))
      start({ res = { kernel_name = "jnvfake-r", language = "R", argv = { "x" } } }, "jnvfake-r")
      chk("C5 the reply's language is stored", nb.kernel_language == "R", vim.inspect(nb.kernel_language))
      chk("C5 ...and is the label", Notebook.language_label(nb) == "R")
      chk("C5 ...and the callback's own render draws it (no refresh by the test)", wait_footer("─ R ─╯"), vim.inspect(footers(nb)))
      start({ res = { kernel_name = "other", argv = { "x" } } }, "other")
      chk("C5 a reply without a language keeps the earlier label", nb.kernel_language == "R" and Notebook.language_label(nb) == "R", vim.inspect(nb.kernel_language))
      start({ res = { kernel_name = "other", language = "", argv = { "x" } } }, "other")
      chk("C5 ...an empty one too", nb.kernel_language == "R")
      start({ res = { kernel_name = "other", language = 5, argv = { "x" } } }, "other")
      chk("C5 ...and one that is no string", nb.kernel_language == "R")
      start({ err = "boom" }, "jnvfake-julia")
      chk("C5 a failed start changes nothing", nb.kernel_language == "R" and nb.kernel_error ~= nil and not nb.kernel_starting, vim.inspect(nb.kernel_language))
      start({ res = { kernel_name = "jnvfake-julia", language = "julia", argv = { "x" } } }, "jnvfake-julia")
      chk("C5 a switch to another kernel changes it", nb.kernel_language == "julia" and Notebook.language_label(nb) == "Julia", vim.inspect(nb.kernel_language))
      chk("C5 ...and the footer follows", wait_footer("─ Julia ─╯"), vim.inspect(footers(nb)))
      chk("C5 the stub answered only start_kernel calls for a julia kernel (no python-only call)", (function()
        for _, c in ipairs(calls) do if c ~= "start_kernel" then return false end end
        return true
      end)(), vim.inspect(calls))
    end)
    -- the stub client never outlives this section, whatever happened in it
    J.client, vim.notify, J.config.auto_venv = saved_client, saved_notify, saved_av
    drop(nb)
    if not body_ok then error(body_err, 0) end
  end)

  -- ── C6 ─────────────────────────────────────────────────────────────────
  -- The real backend, headless, with kernels that name another language: the footer
  -- before and after the start, the reply of the real start_kernel, and a switch.
  section("C6 the real backend: Julia, R and Python kernels (AN-06)")
  run(function()
    local env_ok = (vim.env.JNV_RUN_ROOT or "") ~= "" and (vim.env.JUPYTER_PATH or "") ~= "" and (vim.env.JNV_KERNEL_PYTHON or "") ~= ""
      and vim.startswith(vim.env.JUPYTER_PATH, vim.env.JNV_RUN_ROOT)
    chk("C6 runs in the test environment (tests/lib/suite/test_env.sh: its own JUPYTER_PATH and kernel python)", env_ok,
      "JNV_RUN_ROOT=" .. tostring(vim.env.JNV_RUN_ROOT) .. " JUPYTER_PATH=" .. tostring(vim.env.JUPYTER_PATH))
    if not env_ok then return end
    local fake = REPO .. "/tests/fixtures/kernels/fakelang.py"
    chk("C6 the fake kernel file exists", vim.uv.fs_stat(fake) ~= nil, fake)
    local function write(path, text)
      local f = assert(io.open(path, "w")); f:write(text); f:close()
    end
    for _, k in ipairs({ { "jnvfake-julia", "julia", "Fake Julia" }, { "jnvfake-r", "R", "Fake R" } }) do
      local dir = vim.env.JUPYTER_PATH .. "/kernels/" .. k[1]
      vim.fn.mkdir(dir, "p")
      write(dir .. "/kernel.json", vim.json.encode({
        argv = { vim.env.JNV_KERNEL_PYTHON, fake, "-f", "{connection_file}", "--lang", k[2] },
        display_name = k[3],
        language = k[2],
        metadata = { jupynvim = { ports = "reserved" } },
      }))
    end
    local function notebook(name, cells, ksname, lang, display)
      local path = TMPD .. "/" .. name .. ".ipynb"
      local out = {}
      for i, c in ipairs(cells) do
        out[i] = { cell_type = "code", id = "c" .. i, metadata = vim.empty_dict(), source = c, execution_count = vim.NIL, outputs = {} }
      end
      write(path, vim.json.encode({
        cells = out,
        metadata = {
          kernelspec = { name = ksname, language = lang, display_name = display },
          language_info = { name = lang },
        },
        nbformat = 4, nbformat_minor = 5,
      }))
      return path
    end
    local function wait_until(pred, ms) return vim.wait(ms or 30000, pred, 20) end
    local function started(buf)
      local nb = Notebook.get(buf)
      wait_until(function() nb = Notebook.get(buf); return nb ~= nil and (nb.kernel_started == true or nb.kernel_error ~= nil) end)
      nb = Notebook.get(buf)
      return nb ~= nil and nb.kernel_started == true, nb and nb.kernel_error
    end
    local function footer_now(nb, win)
      Render.refresh_sync(nb, win)
      local f = footers(nb)
      return f[1]
    end
    local function last_output(nb, id)
      local c = nb:get_cell(id)
      return c and c.outputs and c.outputs[#c.outputs]
    end
    local function run_cell_at(buf, nb, idx)
      local r = CellMode.ranges(buf)[idx]
      vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
      J.run_cell(buf, { advance = false })
    end

    local cases = {
      { "julia", "jnvfake-julia", "julia", "Julia", "Julia", "julia" },
      { "r", "jnvfake-r", "R", "R", "R", "r" },
      { "python", "python3", "python", "Python 3 (ipykernel)", "Python", "python" },
    }
    local bufs = {}
    for _, c in ipairs(cases) do
      local tag, ksname, lang, display, want, kl = c[1], c[2], c[3], c[4], c[5], c[6]
      local path = notebook("real-" .. tag, { "hello \\e[31mred\\e[0m", "error:boom" }, ksname, lang, display)
      local buf = J.open(path)
      chk("C6 " .. tag .. ": the notebook opens", type(buf) == "number" and buf > 0, tostring(buf))
      if type(buf) ~= "number" or buf <= 0 then goto continue end
      bufs[#bufs + 1] = buf
      do
        vim.api.nvim_set_current_buf(buf)
        local nb = Notebook.get(buf)
        local win = vim.api.nvim_get_current_win()
        chk("C6 " .. tag .. ": open stores the label from the metadata", nb and nb.notebook_meta and nb.notebook_meta.label == want
          and nb.notebook_meta.language ~= nil, vim.inspect(nb and nb.notebook_meta))
        if nb and not nb.kernel_started then
          local row = footer_now(nb, win)
          chk("C6 " .. tag .. ": the footer before the kernel starts is " .. want, row ~= nil and vim.endswith(row, "─ " .. want .. " ─╯"), tostring(row))
        end
        local ok, kerr = started(buf)
        nb = Notebook.get(buf)
        chk("C6 " .. tag .. ": the kernel starts", ok, tostring(kerr))
        if ok then
          chk("C6 " .. tag .. ": the start reply's language is stored", type(nb.kernel_language) == "string" and nb.kernel_language:lower() == kl,
            vim.inspect(nb.kernel_language))
          local row = footer_now(nb, win)
          chk("C6 " .. tag .. ": the footer after the start is " .. want, row ~= nil and vim.endswith(row, "─ " .. want .. " ─╯"), tostring(row))
          if tag ~= "python" then
            -- the fake kernel answers: a stream with the escape turned into ESC, and an error
            run_cell_at(buf, nb, 1)
            wait_until(function() local o = last_output(nb, "c1"); return o ~= nil end, 30000)
            local o = last_output(nb, "c1")
            chk("C6 " .. tag .. ": the fake kernel answers with a stream holding ESC", o ~= nil and o.output_type == "stream" and o.text == "hello \27[31mred\27[0m",
              vim.inspect(o))
            -- the first cell is done (its reply is in) before the second goes
            wait_until(function() local st = nb.cell_state["c1"]; return st ~= nil and st.exec_state == "idle" end, 30000)
            run_cell_at(buf, nb, 2)
            wait_until(function() local o2 = last_output(nb, "c2"); return o2 ~= nil end, 30000)
            local e = last_output(nb, "c2")
            chk("C6 " .. tag .. ": ...and with an error output", e ~= nil and e.output_type == "error" and e.ename == "LoadError" and e.evalue == "boom"
              and type(e.traceback) == "table" and e.traceback[1] == "\27[91mERROR: \27[39mboom", vim.inspect(e))
          end
        end
      end
      ::continue::
    end

    -- a notebook saved for Python, a kernel picked from another language (the picker's path)
    local path = notebook("real-switch", { "1" }, "python3", "python", "Python 3 (ipykernel)")
    local buf = J.open(path)
    if type(buf) == "number" and buf > 0 then
      bufs[#bufs + 1] = buf
      vim.api.nvim_set_current_buf(buf)
      local win = vim.api.nvim_get_current_win()
      local ok = started(buf)
      local nb = Notebook.get(buf)
      chk("C6 switch: the Python notebook's own kernel starts and the footer says Python", ok and vim.endswith(footer_now(nb, win) or "", "─ Python ─╯"),
        tostring(footer_now(nb, win)))
      J.start_kernel(buf, "jnvfake-julia")
      local seen = wait_until(function() return nb.kernel_language ~= nil and nb.kernel_language:lower() == "julia" end, 30000)
      chk("C6 switch: after picking the Julia kernel the footer says Julia", seen and vim.endswith(footer_now(nb, win) or "", "─ Julia ─╯"),
        ("%s %s"):format(vim.inspect(nb.kernel_language), tostring(footer_now(nb, win))))
      J.start_kernel(buf, "jnvfake-r")
      seen = wait_until(function() return nb.kernel_language == "R" end, 30000)
      chk("C6 switch: ...and after picking the R kernel it says R", seen and vim.endswith(footer_now(nb, win) or "", "─ R ─╯"),
        ("%s %s"):format(vim.inspect(nb.kernel_language), tostring(footer_now(nb, win))))
    else
      chk("C6 switch: the notebook opens", false, tostring(buf))
    end
    -- the kernels this section started
    for _, b in ipairs(bufs) do pcall(J.stop_kernel, b) end
    vim.wait(300)
  end)
end
end -- part C

finish()
