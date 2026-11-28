-- ANSI colors in notebook outputs: the highlight groups a style maps to, and
-- the 16 terminal colors those groups use.
--
-- libjupynvim's output builder (notebook/outtext.lua) reports a style as four
-- numbers: a foreground, a background and an underline color, each 0 (the
-- default), 0x01000000 | n (palette index n, 0 to 255) or 0x02000000 | 0xRRGGBB,
-- and attribute bits (bold 1, dim 2, italic 4, strikethrough 8, reverse 16, the
-- underline style in bits 8 to 10: 1 single, 2 double, 3 curly, 4 dotted, 5
-- dashed). M.groups(fg, bg, ul, attrs) turns that into a list of highlight
-- group names, made on first use and reused, and the decoration provider
-- paints a span with those groups.
--
-- The groups:
--   JupynvimAnsi<n>           the 16 terminal colors (n 0 to 15)
--   JupynvimAnsiF_<code>      a foreground, JupynvimAnsiB_<code> a background,
--   JupynvimAnsiU_<code>      an underline color (sp only)
--       code: i<n> palette index n; x<rrggbb> an exact color (lower-case hex)
--       F_<code>_d: the foreground dimmed (halfway to the canvas); F_d is the
--       default foreground dimmed
--   JupynvimAnsiA_<bits>      the attributes (bold, italic, strikethrough,
--                             reverse, the underline style), bits without dim
--
-- Every group carries RGB colors and the nearest cterm color, so it draws the
-- same with 'termguicolors' on or off. A group is one entry in Neovim's table
-- of highlight groups, which holds about 20,000 in all (beyond that every
-- plugin's highlights break), so the exact colors are capped per family (1,024
-- foregrounds counting their dimmed variants, 1,024 backgrounds, 128 underline
-- colors); a color past the cap takes the group of its nearest color on a
-- 512-color grid (8 levels per channel). Real logs, tracebacks and progress
-- bars stay far below the cap; a picture printed with one truecolor cell per
-- pixel does not, and it comes out in 512 colors. At most 5,361 groups are
-- ever made.
--
-- The 16 colors, in the order the first one that has a value wins:
--   1. the user's own definition of JupynvimAnsi<n> (a color we did not set),
--      seen at the next redraw of a notebook however it was made (Neovim tells
--      nobody about a :hi): every group that copies the color is set again then
--   2. the terminal's answer to OSC 4, asked one index at a time after VimEnter
--      (only with 'termguicolors' on and a terminal UI, never before VimEnter,
--      each question waits for its answer for M._timeout_ms; a start turned
--      down, or stopped by a write that failed, is tried again when
--      'termguicolors' is switched on, a UI attaches or the groups are set again)
--   3. g:terminal_color_<n> (a colorscheme's terminal colors)
--   4. VS Code's default terminal colors for the dark or the light background
--
-- Names that start with an underscore are seams for the tests.

local bit = require("bit")
local band, rshift = bit.band, bit.rshift
local floor = math.floor
local fmt = string.format

local M = {}

M.NS = vim.api.nvim_create_namespace("jupynvim.ansi")
M.PRIORITY = 5002

-- VS Code's default terminal.ansi* colors, black to bright white.
M.VSCODE = {
  dark = { "#000000", "#cd3131", "#0dbc79", "#e5e510", "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
           "#666666", "#f14c4c", "#23d18b", "#f5f543", "#3b8eea", "#d670d6", "#29b8db", "#e5e5e5" },
  light = { "#000000", "#cd3131", "#107c10", "#949800", "#0451a5", "#bc05bc", "#0598bc", "#555555",
            "#666666", "#cd3131", "#14ce14", "#b5ba00", "#0451a5", "#bc05bc", "#0598bc", "#a5a5a5" },
}

-- Exact colors per family (the foreground's count includes its dimmed variants).
-- Read each time an exact color is made.
M.CAP = { fg = 1024, bg = 1024, ul = 128 }
local CAP_KEY = { F = "fg", B = "bg", U = "ul" }

M._stats = { wins = 0, rows = 0, marks = 0, ns = 0, redefines = 0, sequences = 0 }
local stats = M._stats

M._force_no_palette = false -- tests: canvas() leaves the palette out
M._canvas_override = nil -- tests: canvas() is this hex

-- Seams for the OSC 4 sequence.
M._timeout_ms = 200
-- Write `s` to the terminal; true when it was written (or is held for the
-- next flush of the screen, which counts as sent: the wait for its answer
-- runs from the send). The palette owns the one terminal write.
function M._send(s, noflush)
  local ok, P = pcall(require, "jupynvim.palette")
  if not ok then return false end
  local okw, written = pcall(P._send, s, noflush)
  return okw and written or false
end
function M._has_tty_ui()
  local ok, P = pcall(require, "jupynvim.palette")
  return ok and P._has_tty_ui() or false
end
function M._started()
  local ok, P = pcall(require, "jupynvim.palette")
  if ok then return P._started() end
  return vim.v.vim_did_enter == 1
end

-- State.
--   canvas, crgb   the background everything is drawn on ("#rrggbb", {r, g, b})
--   ours[n]        the fg number we set on JupynvimAnsi<n> (a different one is the user's)
--   seen[i]        what WATCHED[i] held when the groups were last set: { fg, ctermfg, bg }
--   recheck        a redefine() is scheduled because a base group changed
--   term[n]        the terminal's answer for color n ("#rrggbb")
--   src[n]         where color n came from at the last redefine()
--   made           group name -> entry { fam, kind, v, dim } (what redefine() sets again)
--   nmade          how many groups the families hold
--   exact[fam]     exact colors made per family (the cap counts these)
--   query          the OSC 4 sequence: "idle" | "deferred" (waits for VimEnter) | "running" | "done"
--   q              the running sequence { out, changed, timer }
--   again          one more sequence is owed when the running one ends
--   sched          a start is scheduled
--   wanted16       something used a color under 16 (a sequence is wanted)
local S = {
  ours = {}, seen = {}, term = {}, src = {}, made = {}, nmade = 0, exact = { F = 0, B = 0, U = 0 },
  query = "idle", again = false, sched = false, wanted16 = false, base_done = false, recheck = false,
}

local function hexn(s) return tonumber(s:sub(2), 16) end
local function hexs(n) return fmt("#%06x", n) end

local function nvim_hl(name)
  local ok, d = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false, create = false })
  return ok and type(d) == "table" and d or {}
end

local BASE = {} -- n -> the name of the base group
for n = 0, 15 do BASE[n] = "JupynvimAnsi" .. n end
-- What the groups copy their colors from: the 16, the canvas and the default foreground.
local WATCHED = { "Normal", "JupynvimOutputText" }
for n = 0, 15 do WATCHED[#WATCHED + 1] = BASE[n] end

-- ── colors ───────────────────────────────────────────────────────────────

local LEVELS = { 0, 95, 135, 175, 215, 255 }
local IDX_HEX = {} -- index 16..255 -> "#rrggbb"
local function idx_hex(n)
  if n < 16 then return (M.color16(n)) end
  local h = IDX_HEX[n]
  if not h then
    if n < 232 then
      local c = n - 16
      h = fmt("#%02x%02x%02x", LEVELS[floor(c / 36) + 1], LEVELS[floor(c / 6) % 6 + 1], LEVELS[c % 6 + 1])
    else
      local v = 8 + 10 * (n - 232)
      h = fmt("#%02x%02x%02x", v, v, v)
    end
    IDX_HEX[n] = h
  end
  return h
end

-- The nearer of the nearest cube color and the nearest gray, 16..255.
local function nearest256(rgb)
  local r, g, b = band(rshift(rgb, 16), 255), band(rshift(rgb, 8), 255), band(rgb, 255)
  local function level(c)
    local best, bd = 0, math.huge
    for i = 1, 6 do
      local d = math.abs(c - LEVELS[i])
      if d < bd then best, bd = i - 1, d end
    end
    return best
  end
  local ri, gi, bi = level(r), level(g), level(b)
  local cr, cg, cb = LEVELS[ri + 1], LEVELS[gi + 1], LEVELS[bi + 1]
  local cd = (r - cr) ^ 2 + (g - cg) ^ 2 + (b - cb) ^ 2
  local gray = floor(((r + g + b) / 3 - 8) / 10 + 0.5)
  if gray < 0 then gray = 0 elseif gray > 23 then gray = 23 end
  local gv = 8 + 10 * gray
  local gd = (r - gv) ^ 2 + (g - gv) ^ 2 + (b - gv) ^ 2
  if gd < cd then return 232 + gray end
  return 16 + 36 * ri + 6 * gi + bi
end

-- The grid color a value snaps to: 8 levels per channel (0, 36, 73, 109, 146, 182, 219, 255).
local GRID = {}
for i = 0, 7 do GRID[i] = floor(i * 255 / 7 + 0.5) end
local function snap_grid(rgb)
  local out = 0
  for _, sh in ipairs({ 16, 8, 0 }) do
    out = out * 256 + GRID[floor(band(rshift(rgb, sh), 255) * 7 / 255 + 0.5)]
  end
  return out
end

-- Color n of the 16 and where it came from: "user" | "terminal" | "terminal_color" | "default".
function M.color16(n)
  local cur = nvim_hl(BASE[n])
  if cur.fg and cur.fg ~= S.ours[n] then return hexs(cur.fg), "user" end
  local t = S.term[n]
  if t then return t, "terminal" end
  local tc = vim.g["terminal_color_" .. n]
  if type(tc) == "string" and tc ~= "" then
    local okc, v = pcall(vim.api.nvim_get_color_by_name, tc)
    if okc and type(v) == "number" and v >= 0 then return hexs(v), "terminal_color" end
  end
  local list = vim.o.background == "light" and M.VSCODE.light or M.VSCODE.dark
  return list[n + 1], "default"
end

-- The terminal color n draws with when 'termguicolors' is off: the user's ctermfg
-- on the base group, else the nearest of the user's color, else color n itself.
local function cterm16(n)
  local cur = nvim_hl(BASE[n])
  if cur.ctermfg and cur.ctermfg ~= n then return cur.ctermfg end
  if cur.fg and cur.fg ~= S.ours[n] then return nearest256(cur.fg) end
  return n
end

local function normal_hl() return nvim_hl("Normal") end

-- The background the outputs are drawn on: the palette's canvas when the
-- library is up and the palette knows it, else Normal's background, else black
-- or white after 'background'. Computed here, never while an output is being
-- built, so building an output never starts a palette derivation.
local function refresh_canvas(with_palette)
  local c = M._canvas_override
  if not c and with_palette and not M._force_no_palette then
    -- the library is up only when the output builder was loaded and says so;
    -- asking must load nothing (setup() runs before any notebook is open)
    local OT = package.loaded["jupynvim.notebook.outtext"]
    if type(OT) == "table" and OT.native_ready and OT.native_ready() then
      -- the palette's tokens when it has derived them; get() on a palette that has not
      -- would start a derivation, and this runs from setup() and every ColorScheme,
      -- where nothing may start (the same rule as the widget bars'). When the tokens
      -- come, the palette's own User JupynvimPalette event redefines the groups.
      local P = package.loaded["jupynvim.palette"]
      if type(P) == "table" and type(P.info) == "function" and type(P.get) == "function" then
        local oki, info = pcall(P.info)
        if oki and type(info) == "table" and info.state == "ok" then
          local okg, t = pcall(P.get)
          if okg and type(t) == "table" and type(t.canvas) == "string" then c = t.canvas end
        end
      end
    end
  end
  if not (type(c) == "string" and c:match("^#%x%x%x%x%x%x$")) then
    local nbg = normal_hl().bg
    if nbg then c = hexs(nbg) else c = vim.o.background == "light" and "#ffffff" or "#000000" end
  end
  local n = hexn(c)
  S.canvas = c
  S.crgb = { band(rshift(n, 16), 255), band(rshift(n, 8), 255), band(n, 255) }
end

local function canvas()
  if not S.canvas then refresh_canvas(false) end
  return S.canvas
end

-- JupynvimOutputText's foreground, else Normal's, else white or black.
local function default_fg()
  local f = nvim_hl("JupynvimOutputText").fg or normal_hl().fg
  if f then return hexs(f) end
  return vim.o.background == "light" and "#000000" or "#ffffff"
end

-- `hex` halfway to the canvas.
local function dim(hex)
  canvas()
  local n = hexn(hex)
  local c = S.crgb
  return fmt("#%02x%02x%02x",
    floor(band(rshift(n, 16), 255) * 0.5 + c[1] * 0.5 + 0.5),
    floor(band(rshift(n, 8), 255) * 0.5 + c[2] * 0.5 + 0.5),
    floor(band(n, 255) * 0.5 + c[3] * 0.5 + 0.5))
end

-- ── groups ───────────────────────────────────────────────────────────────

local UL_KEYS = { "underline", "underdouble", "undercurl", "underdotted", "underdashed" }

-- The definition of a group entry.
local function definition(e)
  local fam, kind = e.fam, e.kind
  if kind == "d" then return { fg = dim(default_fg()) } end
  if kind == "a" then
    local bits = e.v
    local d = {}
    if band(bits, 1) ~= 0 then d.bold = true end
    if band(bits, 4) ~= 0 then d.italic = true end
    if band(bits, 8) ~= 0 then d.strikethrough = true end
    if band(bits, 16) ~= 0 then d.reverse = true end
    local st = band(rshift(bits, 8), 7)
    if st >= 1 and st <= 5 then d[UL_KEYS[st]] = true end
    d.cterm = vim.deepcopy(d)
    return d
  end
  local hex, ct
  if kind == "i" then
    hex, ct = idx_hex(e.v), e.v < 16 and cterm16(e.v) or e.v
  else
    hex, ct = hexs(e.v), nearest256(e.v)
  end
  if fam == "F" then
    if e.dim then hex = dim(hex) end
    return { fg = hex, ctermfg = ct }
  elseif fam == "B" then
    return { bg = hex, ctermbg = ct }
  end
  return { sp = hex }
end

-- Set the group `name` to the definition of `e`. Raises when Neovim refuses:
-- in a fast event (where reading an option or a highlight raises too, so the
-- definition is computed inside the same pcall) or with its table of
-- highlight groups full.
local function set_def(name, e) vim.api.nvim_set_hl(0, name, definition(e)) end

-- Make the group `name` (or set it again). False when Neovim refused: groups()
-- then leaves the name out and does not remember the list.
local make_failed = false
local function make(name, e)
  local ok = pcall(set_def, name, e)
  if not ok then
    make_failed = true
    return false
  end
  if not S.made[name] then S.nmade = S.nmade + 1 end
  S.made[name] = e
  return true
end

local NAME_I = { F = {}, B = {}, U = {} } -- fam -> index -> group name
local NAME_ID = {} -- index -> dimmed foreground group name
for _, fam in ipairs({ "F", "B", "U" }) do
  for n = 0, 255 do NAME_I[fam][n] = "JupynvimAnsi" .. fam .. "_i" .. n end
end
for n = 0, 255 do NAME_ID[n] = "JupynvimAnsiF_i" .. n .. "_d" end

local ensure_queried

-- The group of one color in a family, or nil for the default and for a value
-- that is no color.
local function color_group(fam, c, isdim)
  if c == 0 then return nil end
  local tag = rshift(c, 24)
  local low = band(c, 0xffffff)
  if tag == 1 then
    if low > 255 then return nil end
    local name = isdim and NAME_ID[low] or NAME_I[fam][low]
    if not S.made[name] then
      if not make(name, { fam = fam, kind = "i", v = low, dim = isdim }) then return nil end
    end
    if low < 16 then ensure_queried() end
    return name
  elseif tag == 2 then
    local suffix = isdim and "_d" or ""
    local name = fmt("JupynvimAnsi%s_x%06x%s", fam, low, suffix)
    if S.made[name] then return name end
    if S.exact[fam] < M.CAP[CAP_KEY[fam]] then
      if not make(name, { fam = fam, kind = "x", v = low, dim = isdim }) then return nil end
      S.exact[fam] = S.exact[fam] + 1
      return name
    end
    -- past the cap: the nearest grid color, whose group may exist already
    local snapped = snap_grid(low)
    name = fmt("JupynvimAnsi%s_x%06x%s", fam, snapped, suffix)
    if S.made[name] then return name end
    if not make(name, { fam = fam, kind = "x", v = snapped, dim = isdim }) then return nil end
    return name
  end
  return nil
end

local MEMO_MAX = 16384
local memo, memo_n = {}, 0

local function num(x)
  if type(x) ~= "number" or x ~= x then return 0 end
  return x
end

--- The highlight groups of a style, in this order and only those that apply:
--- the foreground, the background, the underline color (when the underline
--- style is not 0), the attributes. The same list for the same style (an equal
--- one once the memo of 16,384 styles was full and started again); do not
--- change it. Never raises: where Neovim refuses to define a group (a fast
--- event) the list leaves that group out and is not remembered.
function M.groups(fg, bg, ul, attrs)
  fg, bg, ul, attrs = num(fg), num(bg), num(ul), num(attrs)
  local a = memo[fg]
  local b = a and a[bg]
  local c = b and b[ul]
  local hit = c and c[attrs]
  if hit then return hit end
  if not S.canvas then pcall(refresh_canvas, false) end
  if not S.base_done then M._define_base() end

  make_failed = false
  local list = {}
  local isdim = band(attrs, 2) ~= 0
  if fg == 0 then
    if isdim then
      local name = "JupynvimAnsiF_d"
      if S.made[name] or make(name, { fam = "F", kind = "d" }) then list[#list + 1] = name end
    end
  else
    list[#list + 1] = color_group("F", fg, isdim)
  end
  list[#list + 1] = color_group("B", bg, false)
  local ulstyle = band(rshift(attrs, 8), 7)
  if ulstyle > 5 then ulstyle = 0 end -- the library sends 0 to 5
  if ulstyle ~= 0 and ul ~= 0 then list[#list + 1] = color_group("U", ul, false) end
  -- the attribute bits without dim (dim is the foreground family's)
  local bits = band(attrs, 1 + 4 + 8 + 16) + ulstyle * 256
  if bits ~= 0 then
    local name = "JupynvimAnsiA_" .. bits
    if S.made[name] or make(name, { fam = "A", kind = "a", v = bits }) then list[#list + 1] = name end
  end

  if make_failed then return list end
  if memo_n >= MEMO_MAX then memo, memo_n = {}, 0 end
  a = memo[fg]; if not a then a = {}; memo[fg] = a end
  b = a[bg]; if not b then b = {}; a[bg] = b end
  c = b[ul]; if not c then c = {}; b[ul] = c end
  c[attrs] = list
  memo_n = memo_n + 1
  return list
end

-- The 16 base groups: ours unless the user defined one. False when Neovim
-- refused (a fast event): they are not counted as done, so the next groups()
-- or redefine() sets them.
local function define_base()
  for n = 0, 15 do
    local hex, src = M.color16(n)
    S.src[n] = src
    if src ~= "user" then
      vim.api.nvim_set_hl(0, BASE[n], { fg = hex, ctermfg = cterm16(n) })
      S.ours[n] = hexn(hex)
    end
  end
end
local function remember_base()
  for i = 1, #WATCHED do
    local cur = nvim_hl(WATCHED[i])
    S.seen[i] = { cur.fg, cur.ctermfg, cur.bg }
  end
end
function M._define_base()
  local ok = pcall(define_base)
  S.base_done = ok
  remember_base()
  return ok
end

-- The families copy their colors when they are set, and Neovim has no event for a :hi
-- or nvim_set_hl, which do redraw: so each redraw of a notebook compares what they copy
-- with what it held the last time the groups were set, and on a difference sets them
-- all again. That takes in every way to change a color: a :hi by hand, a ColorScheme
-- autocommand that runs after ours, a link, a plugin. Scheduled, because a redraw is
-- under way.
local function check_base()
  if S.recheck or not S.base_done then return end
  for i = 1, #WATCHED do
    local cur, was = nvim_hl(WATCHED[i]), S.seen[i]
    if cur.fg ~= was[1] or cur.ctermfg ~= was[2] or cur.bg ~= was[3] then
      S.recheck = true
      vim.schedule(function()
        S.recheck = false
        -- what it could not set is not asked again at every redraw
        if not pcall(M.redefine) then remember_base() end
      end)
      return
    end
  end
end

-- How many lists the memo of groups() holds (tests).
function M._memo_count() return memo_n end

--- Where things stand: the 16 colors and their sources, how many groups exist
--- (the 16 base ones and the families), the state of the OSC 4 sequence.
function M.info()
  local colors, sources = {}, {}
  for n = 0, 15 do colors[n], sources[n] = M.color16(n) end
  return { colors = colors, sources = sources, groups = S.nmade + (S.base_done and 16 or 0), query = S.query }
end

--- Set every group again: after a colorscheme (which clears them), a change of
--- 'background', a new palette, an answer of the terminal.
function M.redefine()
  stats.redefines = stats.redefines + 1
  refresh_canvas(true)
  M._define_base()
  for name, e in pairs(S.made) do pcall(set_def, name, e) end
  if S.wanted16 and S.query == "idle" then ensure_queried() end
end

-- ── OSC 4: the terminal's 16 colors ──────────────────────────────────────

local AUGROUP_Q = "jupynvim_ansi_q"
local AUGROUP_OSC4 = "jupynvim_ansi_osc4"

local function can_ask()
  return vim.o.termguicolors and M._has_tty_ui()
end

local function stop_timer(q)
  local t = q.timer
  q.timer = nil
  if t then
    pcall(function()
      t:stop()
      if not t:is_closing() then t:close() end
    end)
  end
end

local ask, advance

local function finish(q)
  if S.q ~= q then return end
  stop_timer(q)
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_OSC4)
  S.q = nil
  S.query = "done"
  if q.changed then M.redefine() end
  if S.again then
    S.again = false
    S.query = "idle"
    ensure_queried()
  end
end

-- A question that could not be written (the terminal UI went away, the write
-- failed): the sequence stops, what was answered before is applied, and the
-- query is idle again, so a later redefine(), a change of 'termguicolors' or a
-- UI that attaches asks again. Nothing asks again from here (no loop of writes
-- that keep failing).
local function abort(q)
  if S.q ~= q then return end
  stop_timer(q)
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_OSC4)
  S.q = nil
  S.again = false
  S.query = "done" -- the redefine below must not start a sequence again at once
  if q.changed then M.redefine() end
  S.query = "idle"
end

-- The next question, once `from` (the one that was outstanding) is settled; it
-- does nothing when that was settled already (a second answer for the same
-- color, an answer and the timeout together).
advance = function(q, from)
  if S.q ~= q or q.out ~= from then return end
  local n = from + 1
  if n > 15 then
    finish(q)
  else
    ask(q, n)
  end
end

-- Question n (an OSC 4 query for color n); the next one goes out when it is
-- answered or M._timeout_ms passed.
ask = function(q, n, noflush)
  q.out = n
  local ok, written = pcall(M._send, "\27]4;" .. n .. ";?\7", noflush)
  if not (ok and written) then
    abort(q)
    return
  end
  stop_timer(q)
  local timer = vim.uv.new_timer()
  q.timer = timer
  -- the loop's clock is as old as this tick, and a long one would shorten the wait
  vim.uv.update_time()
  timer:start(M._timeout_ms, 0, vim.schedule_wrap(function()
    if q.timer == timer then advance(q, n) end
  end))
end

local function begin_sequence(noflush)
  S.query = "running"
  stats.sequences = stats.sequences + 1
  local q = { out = nil, changed = false }
  S.q = q
  local group = vim.api.nvim_create_augroup(AUGROUP_OSC4, { clear = true })
  vim.api.nvim_create_autocmd("TermResponse", {
    group = group,
    callback = function(ev) M._on_term_response(ev) end,
  })
  ask(q, 0, noflush)
end

local function defer_to_vimenter()
  S.query = "deferred"
  local group = vim.api.nvim_create_augroup(AUGROUP_Q, { clear = true })
  vim.api.nvim_create_autocmd("VimEnter", {
    group = group,
    once = true,
    callback = function()
      if S.query ~= "deferred" then return end
      S.query = "idle"
      if can_ask() then begin_sequence(true) end
    end,
  })
end

local function try_start()
  if S.query ~= "idle" or not can_ask() then return end
  if not M._started() then
    defer_to_vimenter()
    return
  end
  begin_sequence(false)
end

-- A color under 16 was used: ask the terminal for its 16 colors once. Only
-- schedules the start (nothing is written from inside groups(), which runs
-- while outputs are built and rendered, where a screen flush is not safe).
ensure_queried = function()
  S.wanted16 = true
  if S.query ~= "idle" or S.sched then return end
  S.sched = true
  vim.schedule(function()
    S.sched = false
    try_start()
  end)
end

-- "#rrggbb" from rgb:R/G/B (1 to 4 hex digits per channel, scaled to 8 bits).
local function parse_rgb(r, g, b)
  if #r > 4 or #g > 4 or #b > 4 then return nil end
  local function channel(c) return floor(tonumber(c, 16) / (16 ^ #c - 1) * 255 + 0.5) end
  return fmt("#%02x%02x%02x", channel(r), channel(g), channel(b))
end

local function set_term(n, hex)
  if S.term[n] ~= hex then
    S.term[n] = hex
    if S.q then S.q.changed = true end
  end
end

--- The body of the TermResponse autocmd of a sequence. An answer with an index
--- sets that color; one without sets the question that is outstanding. The
--- answer for the outstanding question ends its wait.
function M._on_term_response(ev)
  local seq = type(ev) == "table" and ev.data or nil
  if type(seq) == "table" then seq = seq.sequence end
  if type(seq) ~= "string" then return end
  seq = (seq:gsub("\7$", ""):gsub("\27\\$", ""))
  local q = S.q
  local idx, r, g, b = seq:match("^\27%]4;(%d+);rgb:(%x+)/(%x+)/(%x+)$")
  local n
  if idx then
    n = tonumber(idx)
    if n > 15 then return end
  else
    r, g, b = seq:match("^\27%]4;rgb:(%x+)/(%x+)/(%x+)$")
    if not r or not q or not q.out then return end
    n = q.out
  end
  local hex = parse_rgb(r, g, b)
  if not hex then return end
  set_term(n, hex)
  if q and q.out == n then
    stop_timer(q)
    vim.schedule(function() advance(q, n) end)
  end
end

--- 'background' changed: the defaults, the canvas and, if the terminal was
--- asked, its colors may have changed.
function M._on_background()
  M.redefine()
  if S.query == "running" then
    S.again = true
  elseif S.query == "done" then
    S.query = "idle"
    ensure_queried()
  end
end

--- The body of the OptionSet autocmd of 'background'. Neovim's own OSC 11 handler sets
--- it on every answer, mostly to the value it has.
function M._on_option_background(old, new)
  if old ~= new then M._on_background() end
end

--- Back to the state before any question (tests).
function M._reset_osc()
  if S.q then stop_timer(S.q) end
  S.q = nil
  S.query, S.again, S.sched, S.wanted16 = "idle", false, false, false
  S.term = {}
  memo, memo_n = {}, 0
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_OSC4)
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_Q)
end

--- A UI attached. A start that was turned down (no terminal UI) or stopped by
--- a write that failed asks now; after a sequence ended the terminal is asked
--- again, since a terminal UI that attached later (nvim --remote-ui from
--- another terminal) may have other colors. Not while a sequence runs: Neovim's
--- own UIEnter for its terminal comes right after VimEnter, which started one.
function M._on_ui_enter()
  if not S.wanted16 then return end
  if S.query == "done" then S.query = "idle" end
  if S.query == "idle" then ensure_queried() end
end

-- ── the decoration provider ─────────────────────────────────────────────

-- The marks of the rows top..bot (0-based, inclusive) of a notebook buffer:
-- { [row] = { { scol, ecol, groups }, ... } } with columns of the buffer line. Pure (it
-- sets nothing). A row is looked at only inside an output region and only when its
-- buffer text is the text the output builder made it from: the entries of
-- Notebook.paint_entries(cell) are tried in order, the rows the last write of the region
-- left first (the buffer still holds those until the next write, whatever the model
-- says now) and the newest build after them; the first whose row k is the buffer line
-- and has colors gives them. A row edited by hand, a hidden output and a buffer that is
-- no notebook have none.
function M._marks_for(buf, top, bot)
  local out = {}
  local Notebook = require("jupynvim.notebook")
  local nb = Notebook.get(buf)
  if not nb then return out end
  local ranges = require("jupynvim.notebook.cellmode").ranges(buf)
  local total = vim.api.nvim_buf_line_count(buf)
  if bot >= total then bot = total - 1 end
  if top < 0 then top = 0 end
  if top > bot then return out end
  local lines -- the lines top..bot, fetched once
  local cells = nb.cells
  for i = 1, #ranges do
    local r = ranges[i]
    if r.start > bot then break end
    local sep = r.out_sep
    local cell = cells[i]
    if sep and cell and cell.cell_type == "code" then
      -- the rows of the region: the 0-based lines sep + 1 up to the end of the region
      local first, last = sep + 1, math.min(r.out_stop, total) - 1
      if first <= bot and last >= top then
        local entries = Notebook.paint_entries(cell)
        if #entries > 0 then
          lines = lines or vim.api.nvim_buf_get_lines(buf, top, bot + 1, false)
          for row = math.max(first, top), math.min(last, bot) do
            stats.rows = stats.rows + 1
            local k = row - sep
            local line = lines[row - top + 1]
            for e = 1, #entries do
              local entry = entries[e]
              if entry.ansi[k] and entry.lines[k] == line then
                local res = Notebook._resolve(entry, k)
                if res then
                  -- never a mark past the end of its line (the line is the entry's row)
                  local n = #line
                  for j = #res, 1, -1 do
                    if res[j][2] > n then
                      if res[j][1] >= n then table.remove(res, j) else res[j][2] = n end
                    end
                  end
                  if #res > 0 then out[row] = res end
                  break
                end
              end
            end
          end
        end
      end
    end
  end
  return out
end

-- The marks for the window being redrawn: win -> { buf, top, bot, marks }
local drawing = {}
local drawing_n = 0

-- One group over a span of a row. Ephemeral: Neovim keeps none of them after the redraw,
-- so a refresh of the notebook (which rebuilds every extmark of its own) leaves these alone.
local MARK = { end_col = 0, hl_group = "", ephemeral = true, priority = M.PRIORITY }
local function paint(buf, row, list)
  local n = 0
  local set = vim.api.nvim_buf_set_extmark
  for i = 1, #list do
    local sp = list[i]
    local groups = sp[3]
    MARK.end_col = sp[2]
    for j = 1, #groups do
      MARK.hl_group = groups[j]
      set(buf, M.NS, row, sp[1], MARK)
      n = n + 1
    end
  end
  return n
end

-- The decoration provider's callbacks (also called by the tests). on_win works out the
-- marks of the rows the window is about to draw; a window that shows no notebook is not
-- drawn through on_line at all. An error in a callback must never reach Neovim, which
-- would switch the provider off.
function M._on_win(_, win, buf, top, bot)
  local Notebook = require("jupynvim.notebook")
  if not Notebook.get(buf) then
    drawing[win] = nil
    return false
  end
  local t0 = vim.uv.hrtime()
  pcall(check_base)
  local ok, marks = pcall(M._marks_for, buf, top, bot)
  if not ok then marks = {} end
  if drawing[win] == nil then
    drawing_n = drawing_n + 1
    if drawing_n > 32 then
      for w in pairs(drawing) do
        if not vim.api.nvim_win_is_valid(w) then drawing[w] = nil; drawing_n = drawing_n - 1 end
      end
    end
  end
  drawing[win] = { buf = buf, top = top, bot = bot, marks = marks }
  stats.wins = stats.wins + 1
  stats.ns = stats.ns + (vim.uv.hrtime() - t0)
  return true
end

function M._on_line(_, win, buf, row)
  local d = drawing[win]
  if not d or d.buf ~= buf then return end
  local t0 = vim.uv.hrtime()
  local list
  if row >= d.top and row <= d.bot then
    list = d.marks[row]
  else
    -- a row Neovim draws although the guess of the last row said otherwise
    local ok, more = pcall(M._marks_for, buf, row, row)
    list = ok and more[row] or nil
  end
  if list then
    local ok, n = pcall(paint, buf, row, list)
    if ok then stats.marks = stats.marks + n end
  end
  stats.ns = stats.ns + (vim.uv.hrtime() - t0)
end

--- The autocmds: 'background' and the palette redefine the groups; a start
--- that was turned down is tried again when 'termguicolors' is switched on
--- (Neovim may switch it on after VimEnter, from the terminal's answer) and
--- when a UI attaches. Safe to call again.
local function provider_win(...) return M._on_win(...) end
local function provider_line(...) return M._on_line(...) end

-- The provider's functions run in the interpreter (jit.off; Notebook._resolve too, in
-- its own module). Their work is Neovim's extmark calls, which no trace compiles, so
-- the JIT saves them little (B15: 0.19 against 0.22 ms per redraw of 640 marks). But
-- where LuaJIT gets no memory for machine code near its interpreter (Neovim 0.11.5's
-- LuaJIT on macOS arm64, about one process in seven), every trace it records fails
-- and flushes all the others, so the provider's loops, hot again on each redraw, are
-- recorded over and over: 1.2 ms per redraw.
function M._provider_fns()
  return { provider_win, provider_line, M._on_win, M._on_line, paint, M._marks_for, check_base }
end
if type(jit) == "table" and type(jit.off) == "function" then
  for _, f in ipairs(M._provider_fns()) do pcall(jit.off, f) end
end

function M.setup()
  -- the decoration provider that paints the colors of the output rows (once per
  -- process: registering again replaces it with the same one)
  vim.api.nvim_set_decoration_provider(M.NS, {
    on_win = provider_win,
    on_line = provider_line,
  })
  local group = vim.api.nvim_create_augroup("jupynvim_ansi", { clear = true })
  vim.api.nvim_create_autocmd("OptionSet", {
    group = group,
    pattern = "background",
    callback = function() M._on_option_background(vim.v.option_old, vim.v.option_new) end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "JupynvimPalette",
    callback = function() M.redefine() end,
  })
  local retry = vim.api.nvim_create_augroup("jupynvim_ansi_retry", { clear = true })
  vim.api.nvim_create_autocmd("OptionSet", {
    group = retry,
    pattern = "termguicolors",
    callback = function()
      if S.wanted16 and S.query == "idle" then ensure_queried() end
    end,
  })
  vim.api.nvim_create_autocmd("UIEnter", {
    group = retry,
    callback = function() M._on_ui_enter() end,
  })
end

return M
