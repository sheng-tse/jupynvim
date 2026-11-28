-- The code view of a notebook: what a language server without notebook
-- support is told the notebook holds.
--
-- A notebook buffer is the cells' source, separator rows, cells' rendered
-- outputs and markdown. A server that parses it as one file chokes on all of
-- that, so it sees this instead: the same number of rows (so a server's rows
-- are the buffer's rows, no mapping needed), with
--   * every row that is not source of a code cell blank (markdown, raw,
--     separators, output markers and output rows);
--   * the rows after the last non-blank code row dropped (no trailing blank
--     rows reach a server);
--   * the IPython and Julia REPL syntax a language server cannot parse blank:
--       Python: a row whose first non-space character is % (line magic), !
--       (shell) or ? (help), and a row that is nothing but obj? or obj??; a
--       cell whose first non-blank row starts with %% is blank whole, unless
--       the cell magic has a Python body (time, timeit, capture, prun, debug,
--       python, python3, pypy), when only that row is blank. A row that
--       continues a statement (inside brackets, inside a string, after a
--       backslash) is a continuation, never a magic: `% n)` on the row after
--       `print("%d items"` is Python.
--       Julia: a cell whose first non-blank character is ?, ; or ] (the help,
--       shell and Pkg modes of IJulia) is blank.
--
-- The language is the notebook's own (the started kernel's, else the file's),
-- lower-cased. Other languages have no rule.
--
-- Everything is cached with the layout, by the buffer's changedtick, the
-- notebook's `_lsp_gen` (bumped by a cell type change, which changes the code
-- view with no text change) and the language. A returned table is never
-- changed afterwards: callers keep it as "what the server was last sent".
--
-- A server is sent new text only when the notebook's code changes, not when
-- the plugin draws (a run's output rows, a markdown cell's rows, a separator):
-- CV.code_key is what "the code" is, and CV.map(from, to) is the row of the
-- layout `to` that a row of the layout `from` stands for, so that every row
-- between a server and the notebook can be moved from the layout the server
-- holds to the layout the buffer has now, and back (lsp/rowmap.lua).

local M = {}

local api = vim.api
local byte, find, sub = string.byte, string.find, string.sub
local concat = table.concat

local Notebook = require("jupynvim.notebook")
local CellMode = require("jupynvim.notebook.cellmode")

local OUT_SEP_LEN = #Notebook.OUT_SEP
local marker_ish = Notebook._marker_ish

-- cell magics whose body is Python
local PY_BODY = {
  time = true, timeit = true, capture = true, prun = true, debug = true,
  python = true, python3 = true, pypy = true,
}

-- a row that is nothing but an object (a dotted name, wildcards allowed) and ?
-- or ??: IPython's help
local HELP_ROW = "^%s*[%a_%*][%w_%.%*]*%?%??%s*$"

local cache = {} -- buf -> layout
local LAZY_MT

api.nvim_create_autocmd("BufWipeout", {
  group = api.nvim_create_augroup("jupynvim.lsp.codeview", { clear = true }),
  callback = function(args) cache[args.buf] = nil end,
})

-- ── what is built from a layout on demand ───────────────────────────────────
--   is_code  { [row] = true } for the rows that are source of a code cell
--   code     the code cells in order as { id, start, stop } (source rows, 0-based, stop exclusive)
--   sig      the rows of the code view and every code cell's start and stop, as one string: two layouts with
--            the same sig put every row where the other has it
--   by_id    { [cell id] = its index in `code` }
--   key      CV.code_key
local LAZY = {}

function LAZY.is_code(t)
  local is_code = {}
  for _, c in ipairs(t.cells) do
    if c.type == "code" then
      for row = c.start, c.stop - 1 do is_code[row] = true end
    end
  end
  return is_code
end

function LAZY.code(t)
  local code, n = {}, 0
  for _, c in ipairs(t.cells) do
    if c.type == "code" then
      n = n + 1
      code[n] = { id = c.id or ("#" .. c.idx), start = c.start, stop = c.stop }
    end
  end
  return code
end

function LAZY.sig(t)
  local parts = { #t.rows }
  local n = 1
  for _, c in ipairs(t.code) do
    parts[n + 1] = c.start
    parts[n + 2] = c.stop
    n = n + 2
  end
  return concat(parts, ",")
end

function LAZY.by_id(t)
  local by = {}
  for i, c in ipairs(t.code) do by[c.id] = i end
  return by
end

function LAZY.key(t) return M.code_key(t) end

LAZY_MT = {
  __index = function(t, k)
    local make = LAZY[k]
    if not make then return nil end
    local v = make(t)
    rawset(t, k, v)
    return v
  end,
}

-- The rows of a cell that begin inside a bracket, a string or after a
-- backslash continuation: a Python lexer reduced to what decides that. Rows
-- s..e (0-based, inclusive) of `lines`; returns { [row0] = true }.
local function continuation_rows(lines, s, e)
  local cont = {}
  local depth, instr, triple, q = 0, false, false, 0
  local bs = false
  for k = s, e do
    local l = lines[k + 1]
    if depth > 0 or instr or bs then cont[k] = true end
    bs = false
    local str_cont = false
    local i, n = 1, #l
    while i <= n do
      local c = byte(l, i)
      if instr then
        if c == 92 then
          if i == n then str_cont = true end
          i = i + 2
        elseif c == q then
          if triple then
            if byte(l, i + 1) == q and byte(l, i + 2) == q then instr = false; i = i + 3 else i = i + 1 end
          else
            instr = false
            i = i + 1
          end
        else
          i = i + 1
        end
      elseif c == 35 then
        break
      elseif c == 34 or c == 39 then
        if byte(l, i + 1) == c and byte(l, i + 2) == c then
          instr, triple, q = true, true, c
          i = i + 3
        else
          instr, triple, q = true, false, c
          i = i + 1
        end
      elseif c == 40 or c == 91 or c == 123 then
        depth = depth + 1
        i = i + 1
      elseif c == 41 or c == 93 or c == 125 then
        if depth > 0 then depth = depth - 1 end
        i = i + 1
      elseif c == 92 and i == n then
        bs = true
        i = i + 1
      else
        i = i + 1
      end
    end
    -- a short string ends with its row, unless the row ends in a backslash
    if instr and not triple and not str_cont then instr = false end
  end
  return cont
end
M.continuation_rows = continuation_rows

-- Is `l` (any row of a Python code cell) a magic, shell or help row, given
-- `b`, its first non-space byte? `cont` is asked for the row's continuation
-- state only when the row looks like one.
local function py_blank_row(l, b, last)
  if b == 37 or b == 33 or b == 63 then return true end -- % ! ?
  if last == 63 then return find(l, HELP_ROW) ~= nil end
  if last == 32 or last == 9 then return find(l, "%?%??[ \t]+$") ~= nil and find(l, HELP_ROW) ~= nil end
  return false
end

local function language_of(nb)
  return (Notebook.language_label(nb) or "Python"):lower()
end

local function build_layout(buf, nb, tick, gen, lang)
  local ranges = CellMode.ranges(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local py, jl = lang == "python", lang == "julia"
  local cells, rows = {}, {}
  local pos = 0           -- rows filled so far (1-based count)
  local keep = 0          -- rows up to the last non-blank code row
  for i = 1, #ranges do
    local r = ranges[i]
    local cell = nb.cells[i]
    local ty = cell and cell.cell_type or "code"
    local s, e = r.start, r.stop - 1
    local entry = { idx = i, id = cell and cell.id, type = ty, start = r.start, stop = r.stop }
    cells[i] = entry
    -- separators and output rows of the cell before, and this cell's own rows
    for k = pos + 1, s do rows[k] = "" end
    pos = s
    if ty ~= "code" or e < s then
      for k = pos + 1, e + 1 do rows[k] = "" end
      pos = e + 1
    else
      -- the first non-blank row decides the cell magics
      local fnb
      for k = s, e do
        if find(lines[k + 1], "%S") then fnb = k; break end
      end
      local blank_cell, blank_first = false, nil
      if fnb then
        local fl = lines[fnb + 1]
        if py then
          if byte(fl, 1) == 37 and byte(fl, 2) == 37 then
            local name = fl:match("^%%%%%s*([%w_]+)")
            if PY_BODY[name] then blank_first = fnb else blank_cell = true end
          end
        elseif jl then
          local fc = fl:match("^%s*(.)")
          if fc == "?" or fc == ";" or fc == "]" then blank_cell = true end
        end
      end
      if blank_cell then
        for k = pos + 1, e + 1 do rows[k] = "" end
        pos = e + 1
      else
        local first_code, last_code
        local cont
        for k = s, e do
          local l = lines[k + 1]
          -- a source row that reads like a marker carries one extra space
          if #l > OUT_SEP_LEN and byte(l, -1) == 32 and marker_ish(l) then l = sub(l, 1, -2) end
          local b = byte(l, 1)
          if b == 32 or b == 9 then
            local j = 2
            b = byte(l, j)
            while b == 32 or b == 9 do
              j = j + 1
              b = byte(l, j)
            end
          end
          local out = l
          if b == nil then
            -- a blank row stays as it is
          elseif k == blank_first then
            out = ""
          elseif py and py_blank_row(l, b, byte(l, -1)) then
            if not cont then cont = continuation_rows(lines, s, e) end
            if not cont[k] then out = "" end
          end
          rows[k + 1] = out
          if b ~= nil and out ~= "" then
            if not first_code then first_code = k end
            last_code = k
            keep = k + 1
          end
        end
        entry.first_code, entry.last_code = first_code, last_code
        pos = e + 1
      end
    end
  end
  for k = #rows, keep + 1, -1 do rows[k] = nil end
  local layout = {
    tick = tick, gen = gen, lang = lang, nb = nb,
    cells = cells, rows = rows, ranges = ranges,
  }
  layout.nlines = #lines
  -- fields built when a caller asks (the text sync needs only the key and the
  -- signature, a request only the map)
  return setmetatable(layout, LAZY_MT)
end

-- The layout of notebook buffer `buf`: { tick, gen, lang, cells, rows, nlines, is_code, code, sig, key }.
-- cells[i] = { idx, id, type, start, stop, first_code, last_code }: the rows
-- are 0-based, stop exclusive, first_code and last_code the first and last
-- non-blank row of the cell in the code view (nil when it has none).
-- rows is what CV.text_lines returns. nil for a buffer that is no notebook.
function M.layout(buf)
  if not api.nvim_buf_is_valid(buf) then return nil end
  local nb = Notebook.get(buf)
  if not nb then return nil end
  local tick = api.nvim_buf_get_changedtick(buf)
  local gen = nb._lsp_gen or 0
  local lang = language_of(nb)
  local c = cache[buf]
  if c and c.tick == tick and c.gen == gen and c.lang == lang and c.nb == nb then return c end
  c = build_layout(buf, nb, tick, gen, lang)
  cache[buf] = c
  return c
end

-- The code view's rows, row for row the buffer's own (trailing blank rows
-- dropped). Never change the table.
function M.text_lines(buf)
  local lay = M.layout(buf)
  return lay and lay.rows or nil
end

-- The code view as the text a server holds: the rows joined by "\n" and a
-- final "\n", or "" when there is no row.
function M.text(buf)
  local lay = M.layout(buf)
  if not lay then return nil end
  local text = rawget(lay, "text")
  if text == nil then
    local rows = lay.rows
    text = #rows == 0 and "" or (concat(rows, "\n") .. "\n")
    rawset(lay, "text", text)
  end
  return text
end

-- The exact source rows of a cell (its layout entry or its index), with the
-- escape of a marker-like row taken off: what the cell's source is.
function M.cell_lines(buf, cell)
  local lay = M.layout(buf)
  if not lay then return nil end
  if type(cell) == "number" then cell = lay.cells[cell] end
  if not cell then return nil end
  local rows = api.nvim_buf_get_lines(buf, cell.start, cell.stop, false)
  for i, l in ipairs(rows) do
    if #l > OUT_SEP_LEN and byte(l, -1) == 32 and marker_ish(l) then rows[i] = sub(l, 1, -2) end
  end
  return rows
end

-- The cell of the layout that holds 0-based buffer row `row` as source (nil
-- for a separator or an output row), by binary search.
function M.cell_at(lay, row)
  local cells = lay.cells
  local lo, hi = 1, #cells
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local c = cells[mid]
    if row < c.start then hi = mid - 1
    elseif row >= c.stop then lo = mid + 1
    else return c end
  end
  return nil
end

-- The code of a layout as one string: for each code cell its id, its row count
-- and its code view rows, the cells joined by a separator byte. Two layouts
-- with the same key give a server the same program, whatever else (output,
-- markdown, separator rows) the notebook shows between the code. Cached with
-- the layout.
function M.code_key(lay)
  local k = rawget(lay, "key")
  if k then return k end
  local rows, parts = lay.rows, {}
  local nrows = #rows
  for i, c in ipairs(lay.code) do
    local a, b = c.start + 1, c.stop
    if b > nrows then b = nrows end
    parts[i] = c.id .. "\1" .. (c.stop - c.start) .. "\1" .. (a <= b and concat(rows, "\n", a, b) or "")
  end
  k = concat(parts, "\2")
  rawset(lay, "key", k)
  return k
end

-- The map of a row that is itself.
local function identity(row) return row end
M.IDENTITY = identity

-- The row of layout `to` that row `row` of layout `from` stands for, as a
-- function (nil for a row that has no place there), or CV.IDENTITY when the
-- layouts put every row alike. A row in the source of a code cell is the same
-- row of the cell with the same id (clamped inside it; nil when `to` has no
-- such cell); a row between code cells (a separator, a markdown cell, an
-- output) is the same row of the gap after the same cell, by id (a cell `to`
-- lacks: the nearest earlier cell both have), clamped to that gap's last row;
-- a row at or past the end of `from`'s code view is as far past the end of
-- `to`'s. Never changes either layout.
function M.map(from, to)
  if from == to or from == nil or to == nil or from.sig == to.sig then return identity end
  local fcode, tcode, tid = from.code, to.code, to.by_id
  local nf, nt = #fcode, #tcode
  local fn, tn = #from.rows, #to.rows
  local last_row = to.nlines - 1
  return function(row)
    if type(row) ~= "number" or row < 0 then return row end
    if row >= fn then return tn + (row - fn) end
    -- the last code cell that starts at or before the row
    local lo, hi, k = 1, nf, 0
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      if fcode[mid].start <= row then
        k = mid
        lo = mid + 1
      else
        hi = mid - 1
      end
    end
    if k > 0 then
      local c = fcode[k]
      if row < c.stop then
        local ti = tid[c.id]
        if not ti then return nil end
        local t = tcode[ti]
        local last = t.stop - t.start - 1
        local off = row - c.start
        if off > last then off = last end
        if off < 0 then off = 0 end
        return t.start + off
      end
    end
    -- a row between code cells: the gap after code cell k (0: before the first)
    local tk = 0
    if k > 0 then
      tk = tid[fcode[k].id]
      if not tk then
        for j = k - 1, 1, -1 do
          tk = tid[fcode[j].id]
          if tk then break end
        end
        tk = tk or 0
      end
    end
    local gs = tk > 0 and tcode[tk].stop or 0
    local ge = tk < nt and (tcode[tk + 1].start - 1) or last_row
    if ge < gs then return nil end
    local off = row - (k > 0 and fcode[k].stop or 0)
    local r = gs + off
    if r > ge then r = ge end
    return r
  end
end

-- The rows of layout `to` with the change that took `rows0` to `rows1` made on them: what a formatter (or any
-- tool that was given the code view of layout `from` and answered later) did, laid on the rows the notebook has
-- now. The hunks of the change (ED.hunks, 1-based: old rows a .. a+m-1 become new rows b .. b+n-1; m == 0 inserts
-- after old row a) are put on a copy of `to.rows` at their rows moved by CV.map(from, to), from the last hunk to
-- the first, so each lands where the code it was made on is now. A hunk with a row that has no place in `to` is
-- left out. Returns the new rows (`to.rows` is never changed).
function M.rebase(rows0, rows1, from, to)
  local hunks = require("jupynvim.lsp.edits").hunks(rows0, rows1)
  local out = {}
  local src = to.rows
  local n = #src
  table.move(src, 1, n, 1, out)
  if #hunks == 0 then return out end
  local f = M.map(from, to)
  for h = #hunks, 1, -1 do
    local a, m, b, cnt = hunks[h][1], hunks[h][2], hunks[h][3], hunks[h][4]
    if m == 0 then
      -- an insertion: after the mapped row of old row `a` (before every row when a is 0)
      local at = 0
      if a > 0 then
        local r = f(a - 1)
        at = r ~= nil and r + 1 or nil
      end
      if at ~= nil and cnt > 0 then
        local len = #out
        if at > len then at = len end
        table.move(out, at + 1, len, at + cnt + 1)
        table.move(rows1, b, b + cnt - 1, at + 1, out)
      end
    else
      local s, e = f(a - 1), f(a + m - 2)
      if s ~= nil and e ~= nil and e >= s then
        s, e = s + 1, e + 1
        local len = #out
        if e > len then e = len end
        local drop = e - s + 1
        local tail = len - e
        if cnt ~= drop then
          table.move(out, e + 1, len, s + cnt)
          for k = s + cnt + tail, len do out[k] = nil end
        end
        if cnt > 0 then table.move(rows1, b, b + cnt - 1, s, out) end
      end
    end
  end
  return out
end

-- Forget the cache of one buffer (a test, or a buffer being closed).
function M.forget(buf) cache[buf] = nil end

return M
