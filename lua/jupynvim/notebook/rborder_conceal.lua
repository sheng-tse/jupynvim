-- Concealed text, as the right border's walk needs it (render.lua, the section "The right border").
--
-- Conceal never moves a row's end: Neovim breaks the rows where it would without it, and a concealed run
-- only empties cells at a row's end (a row it would fill to the last column is drawn short by the cells its
-- concealed text gives back). So the walk keeps its rows and reads the last cell again: this module says which
-- bytes of a line are concealed and what each run shows. Four sources, each as Neovim draws it:
--   - window matches with a conceal (getmatches(): matchadd patterns, matchaddpos positions)
--   - extmarks with `conceal` (one read of the redraw's rows)
--   - syntax items with `conceal` (synconcealed(), only where `:syntax list` shows a conceal item, which is
--     looked up once per Syntax event)
--   - treesitter highlight queries with a `conceal` directive (each tree of the buffer's highlighter whose
--     query has one, scanned once per query object; the captures of the redraw's rows read once)
-- Ephemeral conceal from another plugin's provider cannot be read: a known issue.
--
--   BC.ctx(win, buf, top, bot[, mode])  nil when 'conceallevel' is 0 or no source is active; else what one
--                                       redraw needs (the sources are read when a line first asks)
--   BC.line(cc, row0, t)                the runs of the line: { { from, to, shown, w }, ... }, bytes of `t` from 1,
--                                       both ends included, in order; nil when none, and on the cursor line of
--                                       the current window when the mode's letter is not in 'concealcursor'
--   BC.sig(runs)                        what names the runs in the memo (nil when there are none)
--   BC.row(runs, a, b, char)            what a row made of bytes a..b of the line shows: the cells its concealed
--                                       text gives back, and whether the row's last cell is a concealed blank's
--                                       visible character (see render.lua's `settle`)
local M = {}
local api = vim.api

local syn_gen = 0          -- Syntax events seen: a buffer's `:syntax list` is read once per one
local syn_cache = {}       -- buf -> { gen, has }
local has_conceal_q = setmetatable({}, { __mode = "k" })   -- a Query -> whether a pattern sets `conceal`
local regexes = {}         -- matchadd pattern -> vim.regex (nil: it does not compile)

api.nvim_create_autocmd({ "Syntax", "BufUnload" }, {
  group = api.nvim_create_augroup("jupynvim.notebook.rborder_conceal", { clear = true }),
  callback = function(args)
    syn_gen = syn_gen + 1
    if args.event == "BufUnload" then syn_cache[args.buf] = nil end
  end,
})

-- The letter 'concealcursor' knows the mode by (conceal_cursor_line in Neovim's drawscreen: visual first, then
-- insert, normal and command-line), or nil for a mode it has none for.
local function mode_letter(mode)
  local c = mode:sub(1, 1)
  if c == "v" or c == "V" or c == "\22" then return "v" end
  if c == "i" or c == "R" then return "i" end
  if c == "n" or c == "s" or c == "S" or c == "\19" then return "n" end
  if c == "c" then return "c" end
  return nil
end

local function query_has_conceal(q)
  local known = has_conceal_q[q]
  if known ~= nil then return known end
  local has = false
  local ok, patterns = pcall(function() return q.info.patterns end)
  if ok and patterns then
    for _, preds in pairs(patterns) do
      for _, p in ipairs(preds) do
        if p[1] == "set!" and (p[2] == "conceal" or p[3] == "conceal") then has = true end
      end
    end
  end
  has_conceal_q[q] = has
  return has
end

local function syntax_has_conceal(win, buf)
  local c = syn_cache[buf]
  if c and c.gen == syn_gen then return c.has end
  local has = false
  if vim.bo[buf].syntax ~= "" or vim.b[buf].current_syntax then
    local ok, out = pcall(api.nvim_win_call, win, function()
      return api.nvim_exec2("silent syntax list", { output = true }).output
    end)
    has = ok and type(out) == "string" and out:find("conceal", 1, true) ~= nil
  end
  syn_cache[buf] = { gen = syn_gen, has = has }
  return has
end

-- The treesitter highlighter's trees that have a query with a conceal directive: the highlighter and { lang -> query }
local ts_active
local function ts_queries(buf)
  if ts_active == nil then
    local ok, HL = pcall(require, "vim.treesitter.highlighter")
    ts_active = ok and HL.active or false
  end
  local hl = ts_active and ts_active[buf]
  if not hl then return nil end
  local queries = hl._queries
  if not queries then return nil end
  local found
  for lang, hq in pairs(queries) do
    local q = hq._query
    if q and query_has_conceal(q) then
      found = found or {}
      found[lang] = q
    end
  end
  if not found then return nil end
  return hl, found
end

function M.ctx(win, buf, top, bot, mode)
  local get = api.nvim_get_option_value
  local level = get("conceallevel", { win = win })
  if level == 0 then return nil end
  local cc = { win = win, buf = buf, top = top, bot = bot, level = level }
  local any = false
  -- window matches
  local ms = vim.fn.getmatches(win)
  if #ms > 0 then
    local list
    for _, m in ipairs(ms) do
      if m.conceal ~= nil then
        list = list or {}
        list[#list + 1] = m
      end
    end
    if list then cc.matches, any = list, true end
  end
  -- syntax
  if syntax_has_conceal(win, buf) then cc.syntax, any = true, true end
  -- treesitter
  local hl, queries = ts_queries(buf)
  if queries then cc.ts_hl, cc.ts_queries, any = hl, queries, true end
  -- extmarks are read when a line first asks (a page of lines that never reach the walk never pays for them);
  -- whether any exists is not known before
  cc.extmarks = true
  if not any then
    -- only extmarks can conceal: look for one conceal-capable mark before taking the redraw on
    cc.lazy_only = true
  end
  if level == 1 then
    local lcs = get("listchars", { win = win })
    for item in (lcs .. ","):gmatch("([^,]*),") do
      local v = item:match("^conceal:(.*)$")
      if v and v ~= "" then cc.lcs_conceal = vim.fn.strcharpart(v, 0, 1) end
    end
  end
  cc.mode = mode
  return cc
end

-- What a run shows, by 'conceallevel': level 1 its cchar or 'listchars' conceal (a blank when unset), level 2
-- its cchar or nothing, level 3 nothing
local function shown_of(cc, cchar)
  if cc.level >= 3 then return "" end
  if cchar and cchar ~= "" then return vim.fn.strcharpart(cchar, 0, 1) end
  if cc.level == 1 then return cc.lcs_conceal or " " end
  return ""
end

-- Each range as { from, to, cchar } for every row it covers, by row (rows `a`..`b`): bytes from 1, `to` nil for the
-- line's end
local function add_range(by_row, a, b, sr, sc, er, ec, cchar)
  for r = math.max(sr, a), math.min(er, b) do
    if not (r == er and r > sr and ec == 0) then
      local from = (r == sr) and sc + 1 or 1
      local to = (r == er) and ec or nil
      if not (to and to < from and not (sr == er and ec == sc)) then
        local list = by_row[r]
        if not list then list = {}; by_row[r] = list end
        list[#list + 1] = { from, to, cchar }
      end
    end
  end
end

-- The extmarks with a conceal of the redraw's rows (one read per redraw)
local function read_extmarks(cc)
  local by_row = {}
  local ok, marks = pcall(api.nvim_buf_get_extmarks, cc.buf, -1, { cc.top, 0 }, { cc.bot, -1 },
    { details = true, type = "highlight", overlap = true })
  if ok then
    for _, m in ipairs(marks) do
      local d = m[4]
      if d.conceal ~= nil and not d.ephemeral then
        add_range(by_row, cc.top, cc.bot, m[2], m[3], d.end_row or m[2], d.end_col or m[3], d.conceal)
      end
    end
  end
  cc.ext_rows = by_row
end

-- The treesitter captures with a conceal, kept by row with what invalidates them: a row is read again after an
-- edit of it (nvim_buf_attach), after any edit that moves lines, and where the parser says its tree changed
-- (on_changedtree). A tree reads the same until then, so a key typed in a line costs the reading of that line.
-- A buffer with injected languages (the trees of its regions come and go) is read whole every time.
local ts_cache = {}   -- buf -> { parser, queries, rows (row -> list), valid (row -> true), runs (row -> its runs) }
local function ts_cache_for(cc)
  local hl, buf = cc.ts_hl, cc.buf
  local c = ts_cache[buf]
  local same_queries = c ~= nil
  if c then
    for lang, q in pairs(cc.ts_queries) do
      if c.queries[lang] ~= q then same_queries = false end
    end
  end
  if c and c.parser == hl.tree and same_queries then return c end
  c = { parser = hl.tree, queries = cc.ts_queries, rows = {}, valid = {}, runs = {} }
  ts_cache[buf] = c
  pcall(api.nvim_buf_attach, buf, false, {
    on_lines = function(_, b, _, first, last, new_last)
      local k = ts_cache[b]
      if not k or k ~= c then return true end
      if last ~= new_last or new_last - first > 200 then
        k.rows, k.valid, k.runs = {}, {}, {}
      else
        for r = first, new_last - 1 do k.valid[r], k.runs[r] = nil, nil end
      end
    end,
    on_reload = function() c.rows, c.valid, c.runs = {}, {}, {} end,
    on_detach = function() if ts_cache[buf] == c then ts_cache[buf] = nil end end,
  })
  pcall(function()
    hl.tree:register_cbs({
      on_changedtree = function(changes)
        if ts_cache[buf] ~= c then return end
        for _, ch in ipairs(changes or {}) do
          if ch[4] - ch[1] > 200 then
            c.rows, c.valid, c.runs = {}, {}, {}
            return
          end
          for r = ch[1], ch[4] do c.valid[r], c.runs[r] = nil, nil end
        end
      end,
    })
  end)
  return c
end

local function scan_ts(cc, c, a, b)
  local hl = cc.ts_hl
  for r = a, b do c.rows[r] = nil end
  pcall(function()
    hl.tree:for_each_tree(function(tstree, ltree)
      local q = cc.ts_queries[ltree:lang()]
      if not q then return end
      for id, node, md in q:iter_captures(tstree:root(), cc.buf, a, b + 1) do
        local conceal = md and (md.conceal or (md[id] and md[id].conceal))
        if conceal ~= nil then
          local sr, sc, er, ec = node:range()
          add_range(c.rows, a, b, sr, sc, er, ec, conceal)
        end
      end
    end)
  end)
  for r = a, b do c.valid[r] = true end
end

-- The trees are up to date when a line asks: the highlighter parses the window before any of its lines is drawn
local function read_ts(cc)
  local hl = cc.ts_hl
  local has_children = false
  pcall(function() has_children = next(hl.tree:children()) ~= nil end)
  local c
  if has_children then
    c = { rows = {}, valid = {}, runs = {} }
  else
    c = ts_cache_for(cc)
  end
  -- the rows not read yet, as runs. The cursor's own line is left out where it is not concealed (M.line asks nothing of it): a
  -- key typed in it would read its captures for nothing. It stays unread (valid[r] is not set) and is read when it is asked for,
  -- once the cursor has left it.
  local a
  local skip = cc.cursor_row
  for r = cc.top, cc.bot + 1 do
    if r <= cc.bot and not c.valid[r] and r ~= skip then
      a = a or r
    elseif a then
      scan_ts(cc, c, a, r - 1)
      a = nil
    end
  end
  cc.ts_rows = c.rows
  -- the runs of a row are kept with it while nothing but the tree says what is hidden
  if not has_children and not cc.matches and not cc.syntax then cc.ts_c = c end
end

-- Collect the candidate byte ranges of the row: { from, to, cchar }, bytes from 1, `to` nil for the line's end
local function collect(cc, row, t, out)
  local lnum = row + 1
  -- extmarks and treesitter captures that cover this row
  for _, rows in ipairs({ cc.ext_rows, cc.ts_rows }) do
    local list = rows and rows[row]
    if list then
      for _, m in ipairs(list) do out[#out + 1] = m end
    end
  end
  -- window matches
  if cc.matches then
    for _, m in ipairs(cc.matches) do
      if m.pattern then
        local re = regexes[m.pattern]
        if re == nil then
          local ok, r = pcall(vim.regex, m.pattern)
          re = ok and r or false
          regexes[m.pattern] = re
        end
        if re then
          local start = 0
          while start <= #t do
            local s, e = re:match_str(t:sub(start + 1))
            if not s then break end
            if e > s then out[#out + 1] = { start + s + 1, start + e, m.conceal } end
            start = start + math.max(e, s + 1)
          end
        end
      else
        -- matchaddpos: positions are { lnum }, { lnum, col } or { lnum, col, len }
        for i = 1, 8 do
          local p = m["pos" .. i]
          if not p then break end
          if type(p) == "number" then p = { p } end
          if p[1] == lnum then
            if p[2] then
              out[#out + 1] = { p[2], p[3] and (p[2] + p[3] - 1) or p[2], m.conceal }
            else
              out[#out + 1] = { 1, nil, m.conceal }
            end
          end
        end
      end
    end
  end
  -- syntax: synconcealed() of each byte, a new run where its id changes. It steps the window's syntax state down
  -- the line, which the redraw is about to do for itself: left at the line's end that state draws the line with no
  -- conceal at all, so the state is put back at the line's start (synID() of its first byte restarts it).
  if cc.syntax and #t > 0 then
    pcall(api.nvim_win_call, cc.win, function()
      local prev_id, run
      for col = 1, #t do
        local c = vim.fn.synconcealed(lnum, col)
        if c[1] == 1 then
          if run and prev_id == c[3] then
            run[2] = col
          else
            run = { col, col, c[2] }
            out[#out + 1] = run
          end
          prev_id = c[3]
        else
          run, prev_id = nil, nil
        end
      end
      vim.fn.synID(lnum, 1, 0)
    end)
  end
end

function M.line(cc, row, t)
  if not cc or #t == 0 then return nil end
  if cc.cursor_row == nil then
    -- the cursor line is concealed only where 'concealcursor' has the mode's letter (in the current window)
    cc.cursor_row = false
    if cc.win == api.nvim_get_current_win() then
      local letter = mode_letter(cc.mode or api.nvim_get_mode().mode)
      local cocu = api.nvim_get_option_value("concealcursor", { win = cc.win })
      if not (letter and cocu:find(letter, 1, true)) then
        cc.cursor_row = api.nvim_win_get_cursor(cc.win)[1] - 1
      end
    end
  end
  if row == cc.cursor_row then return nil end
  if cc.extmarks and not cc.ext_rows then
    read_extmarks(cc)
    if cc.lazy_only and next(cc.ext_rows) == nil then cc.none = true end
  end
  if cc.ts_hl and not cc.ts_rows then read_ts(cc) end
  if cc.none then return nil end
  -- a row whose text, rules and captures are as they were has the runs it had
  local kept = cc.ts_c
  if kept and not (cc.ext_rows and cc.ext_rows[row]) then
    local hit = kept.runs[row]
    if hit and hit.t == t and hit.level == cc.level and hit.lcs == cc.lcs_conceal then return hit.runs or nil end
  end
  local cand = {}
  collect(cc, row, t, cand)
  if #cand == 0 then
    if kept and not (cc.ext_rows and cc.ext_rows[row]) then kept.runs[row] = { t = t, level = cc.level, lcs = cc.lcs_conceal, runs = false } end
    return nil
  end
  table.sort(cand, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return (a[2] or math.huge) > (b[2] or math.huge)
  end)
  -- runs: a range inside the run before it is part of it; one that only touches it is another run
  local runs, n = {}, #t
  for _, c in ipairs(cand) do
    local from, to = c[1], math.min(c[2] or n, n)
    if from <= n and to >= from then
      local last = runs[#runs]
      if last and from <= last.to then
        if to > last.to then last.to = to end
      else
        local shown = shown_of(cc, c[3])
        runs[#runs + 1] = { from = from, to = to, shown = shown, w = shown ~= "" and api.nvim_strwidth(shown) or 0 }
      end
    end
  end
  -- a run is whole characters: its ends are moved to character boundaries
  for _, r in ipairs(runs) do
    while r.from > 1 and t:byte(r.from) >= 128 and t:byte(r.from) < 192 do r.from = r.from - 1 end
    local e = r.to
    while e < n and t:byte(e + 1) >= 128 and t:byte(e + 1) < 192 do e = e + 1 end
    r.to = e
  end
  if #runs == 0 then return nil end
  runs.text = t
  if kept and not (cc.ext_rows and cc.ext_rows[row]) then kept.runs[row] = { t = t, level = cc.level, lcs = cc.lcs_conceal, runs = runs } end
  return runs
end

function M.sig(runs)
  if not runs then return nil end
  local s = {}
  for i, r in ipairs(runs) do s[i] = r.from .. "-" .. r.to .. ":" .. r.shown end
  return "\0c\0" .. table.concat(s, ",")
end

-- The row of bytes a..b: how many more cells its concealed text gives back than the characters shown for it take,
-- and whether its last cell shows a concealed blank's visible character. `char(i)` is the walk's step: the bytes
-- and the cells of the character at i. nil when a tab is concealed (its cells depend on its column: the caller
-- keeps what it read).
function M.row(runs, a, b, char)
  local gone, shown, last_text = 0, 0, false
  local text = runs.text
  for _, r in ipairs(runs) do
    if r.to >= a and r.from <= b then
      local p, to = math.max(r.from, a), math.min(r.to, b)
      local first_w, first_len
      while p <= to do
        if text:byte(p) == 9 then return nil end
        local len, w = char(p)
        if not first_len then first_len, first_w = len, w end
        gone = gone + w
        p = p + len
      end
      if r.from >= a then shown = shown + r.w end
      -- a run of one character a cell wide, the row's last: its visible character is what the last cell shows
      if r.to == b and r.from + (first_len or 0) - 1 == r.to and first_w == 1 and r.w == 1 and r.shown ~= " " then
        last_text = true
      end
    end
  end
  return gone - shown, last_text
end

-- All of this stays in the interpreter, as the border's walk does (render.lua, the end of the right border's
-- section): on some starts of the prebuilt Neovim for macOS arm64 the JIT finishes no trace at all.
if jit then
  for _, fn in ipairs({ mode_letter, query_has_conceal, syntax_has_conceal, ts_queries, M.ctx, shown_of, read_extmarks, read_ts,
    collect, M.line, M.sig, M.row }) do
    jit.off(fn, true)
  end
end

return M
