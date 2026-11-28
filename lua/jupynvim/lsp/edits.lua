-- An edit applied to a notebook changes its code rows only.
--
-- A language server holds a notebook as a code view (lsp/codeview.lua): the
-- same rows as the buffer, every row that is not source of a code cell blank.
-- A server without notebook support answers an edit in that view, often one
-- edit that replaces the whole document (pylsp's rename, a formatter's result,
-- a code action that rewrites the document). Applied to the buffer as it is,
-- such an edit writes blank rows over the markdown cells, the separators and
-- the outputs, and over the magic rows the code view blanks. Every edit Neovim
-- applies to a buffer ends in vim.lsp.util.apply_text_edits (lsp/init.lua wraps
-- it), and for a notebook it asks this module what to apply instead.
--
-- An editable row is a source row of a code cell that the code view shows as it
-- is (a blank source row after the last code row is one). Markdown, raw,
-- separator and output rows, a code cell's blanked magic, shell and help rows,
-- and every other row after the last code row are never changed.
--
-- A server that holds the notebook as cell documents (notebook mode) is sent
-- each code cell's own text, magic, shell and help rows included, so its edits
-- are made against those rows, never against the code view. The bridge marks
-- every edit it moves from a cell document onto the notebook's rows (the field
-- ED.CELL, set by lsp/translate.lua and taken off again on the way back to a
-- server); such edits are applied as the server made them.
--
-- ED.to_cells(buf, edits, enc, apply, annotations) -> edits2, warning
--   * every edit is marked as a cell's and lies on the rows of one code cell:
--     the edits are returned as they are (a notebook-mode server's edits);
--   * every edit starts and ends on editable rows of one cell, with no
--     protected row between: the edits are returned as they are (fast path,
--     one classification per edit);
--   * edits that take in the text of a code-cell row the code view hides (a
--     magic row, say) and, applied to the notebook's own rows, keep that row
--     and change source rows of code cells only: returned as they are. They
--     were made against the cells' real text (no server of the code view saw
--     that row's text), by a caller that had it from elsewhere than the bridge;
--   * any other set: the edits are applied, with Neovim's own function
--     (`apply`), to a scratch buffer that holds the code view, and the rows it
--     ends with are written back to the notebook's rows hunk by hunk
--     (ED.from_code_view), as whole-row edits.
--
-- ED.from_code_view(buf, new_rows) -> edits, warning: `vim.diff` (indices) of
-- the code view and `new_rows` gives hunks. An edit is applied only when no
-- hunk takes away or changes a row that is not editable (D29, F24). The code
-- view shows every markdown, separator and output row as a blank row, so a
-- diff cannot tell which blank row is which cell's: a hunk that takes in such
-- a row places its new rows by a guess (a formatter's result moved `x = 1`
-- into the next cell this way, and wrote it twice). Such an edit is therefore
-- applied by no part, and the warning ("an edit changed rows outside the code
-- cells (cell i)" or "(cells i, j)") names the cells whose rows it takes in (an
-- output row or a separator is named by the cell above it). What passes is
-- placed exactly, one of two kinds of hunk:
--   H1  a pure insertion: it goes after the editable row above it, else before
--       the editable row below it, else before the first editable row after
--       it, else after the last editable row before it. Blank lines at its
--       ends are dropped unless it lies between two source rows of one cell
--       (so no cell gains a leading or a trailing blank row, whatever way the
--       diff aligned a run of blank rows); nothing left: nothing applied.
--   H2  a hunk of editable rows (all of one cell, a separator lies between
--       two cells): replaced; a cell gains no leading blank line when the hunk
--       starts at its first source row, and no trailing one when it ends at its
--       last.
--   A hunk that only adds, takes away or changes blank rows changes the blank
--   rows between two source rows of one cell and no others.
-- A text-mode server's formatting never comes here: it is asked about a format
-- document that carries a mark for every row that is not editable
-- (lsp/textformat.lua), and its result is placed by those marks.
-- The edits it returns are whole rows (character 0 at both ends), all made
-- against the notebook's rows as they are, so Neovim's function applies them
-- in one call, one undo step.

local M = {}

local api = vim.api
local find, byte = string.find, string.byte
local concat = table.concat

local CV = require("jupynvim.lsp.codeview")

local diff = (vim.text and vim.text.diff) or vim.diff

-- The field of an edit that the bridge moved from a cell document onto the
-- notebook's rows: the edit is made against the cell's own text.
M.CELL = "_jupynvim_cell"
local CELL = M.CELL

local function is_blank(s) return not find(s, "%S") end

-- The code cells of a layout that show nothing of their own rows to a server
-- (a cell magic blanks the whole cell) and hold text: their blank rows are not
-- source a server saw. { [layout] = { [cell index] = true | false } }
local live_cache = setmetatable({}, { __mode = "k" })

local function cell_live(buf, lay, cell)
  if cell.first_code ~= nil then return true end
  local c = live_cache[lay]
  if not c then
    c = {}
    live_cache[lay] = c
  end
  local v = c[cell.idx]
  if v == nil then
    v = true
    for _, l in ipairs(api.nvim_buf_get_lines(buf, cell.start, cell.stop, false)) do
      if find(l, "%S") then
        v = false
        break
      end
    end
    c[cell.idx] = v
  end
  return v
end

-- Is 0-based buffer row `row` an editable row of layout `lay` of `buf`: a
-- source row of a code cell that the code view shows as it is. The code view
-- ends at the last non-blank code row, so a blank source row after it (a
-- trailing blank row of the last code cell) is editable: it is shown as it is,
-- a blank row. (An edit made in the code view never reaches such a row: a
-- server cannot address a row it was not shown, but for the end of the
-- document.)
function M.editable(lay, row, buf)
  local rows = lay.rows
  if row < 0 then return false end
  local cell = CV.cell_at(lay, row)
  if not cell or cell.type ~= "code" then return false end
  local want = rows[row + 1] or "" -- the code view ends at the last code row: the rows after it are blank
  if api.nvim_buf_get_lines(buf, row, row + 1, false)[1] ~= want then return false end
  if want == "" and not cell_live(buf, lay, cell) then return false end
  return true
end

-- The rows an edit changes, 0-based and inclusive, or nil for an edit that has
-- no range Neovim could read. A range that ends at column 0 of a later row
-- leaves that row's own text as it is when the new text ends with a line break
-- (or is empty and starts at column 0): the row only moves.
local function span(edit)
  local rg = edit.range
  if type(rg) ~= "table" then return nil end
  local s, e = rg.start, rg["end"]
  if type(s) ~= "table" or type(e) ~= "table" then return nil end
  local sl, sc, el, ec = s.line, s.character, e.line, e.character
  if type(sl) ~= "number" or type(sc) ~= "number" or type(el) ~= "number" or type(ec) ~= "number" then return nil end
  if sl > el or (sl == el and sc > ec) then sl, sc, el, ec = el, ec, sl, sc end
  local hi = el
  if el > sl and ec == 0 then
    local t = edit.newText
    if type(t) ~= "string" then return nil end
    if t == "" then
      if sc == 0 then hi = el - 1 end
    else
      local last = byte(t, -1)
      if last == 10 or last == 13 then hi = el - 1 end
    end
  end
  return sl, hi
end

-- Rows lo..hi are source rows of one code cell.
local function in_code_cell(lay, lo, hi)
  if lo < 0 then return false end
  local cell = CV.cell_at(lay, lo)
  return cell ~= nil and cell.type == "code" and hi < cell.stop
end

-- Every edit lies on the source rows of one code cell (and, with `marked`,
-- carries the bridge's field).
local function on_code_cells(lay, edits, marked)
  for i = 1, #edits do
    local e = edits[i]
    local lo, hi
    if type(e) == "table" and (not marked or e[CELL]) then lo, hi = span(e) end
    if not lo or not in_code_cell(lay, lo, hi) then return false end
  end
  return true
end

-- Rows lo..hi are editable rows of one code cell.
local function inside_one_cell(buf, lay, lo, hi)
  local rows = lay.rows
  if lo < 0 then return false end
  local cell = CV.cell_at(lay, lo)
  if not cell or cell.type ~= "code" or hi >= cell.stop then return false end
  local got = api.nvim_buf_get_lines(buf, lo, hi + 1, false)
  local blank = false
  for i = 1, #got do
    local want = rows[lo + i] or "" -- after the code view's last row every row is blank in it
    if got[i] ~= want then return false end
    if want == "" then blank = true end
  end
  return not blank or cell_live(buf, lay, cell)
end

-- The hunks of two lists of rows: { a, m, b, n }, 1-based, the old rows
-- a .. a+m-1 become the new rows b .. b+n-1. m == 0: the new rows come after
-- old row a (0: before the first); n == 0: the old rows are taken away.
function M.hunks(old, new)
  local a = #old == 0 and "" or (concat(old, "\n") .. "\n")
  local b = #new == 0 and "" or (concat(new, "\n") .. "\n")
  if a == b then return {} end
  return diff(a, b, { result_type = "indices", indent_heuristic = true }) or {}
end

-- `L` without its leading (lead) and trailing (trail) blank lines
local function trim(L, lead, trail)
  local i, j = 1, #L
  if lead then
    while i <= j and is_blank(L[i]) do i = i + 1 end
  end
  if trail then
    while j >= i and is_blank(L[j]) do j = j - 1 end
  end
  if i == 1 and j == #L then return L end
  return vim.list_slice(L, i, j)
end

-- The cell a row is named by in a warning: the cell that holds the 0-based buffer row `row` as source, else the
-- cell above it (an output row and a separator belong to the cell they follow).
local function cell_index_of(lay, row)
  local cells = lay.cells
  local lo, hi, found = 1, #cells, 1
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if cells[mid].start <= row then
      found = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return cells[found].idx
end

-- The function that answers, for a 1-based row `i` of the code view `lay.rows`, the code cell that holds it as an
-- editable row, or nil: a row that the code view shows as it is (the buffer's row is the code view's), in a code
-- cell, and not a blank row of a cell that a cell magic blanks. `lines` are the notebook's rows, row for row the code
-- view's.
local function cell_of_fn(buf, lay, lines)
  local old = lay.rows
  local nold = #old
  local info = {}
  return function(i)
    local v = info[i]
    if v == nil then
      v = false
      if i >= 1 and i <= nold and lines[i] == old[i] then
        local c = CV.cell_at(lay, i - 1)
        if c and c.type == "code" and (old[i] ~= "" or cell_live(buf, lay, c)) then v = c end
      end
      info[i] = v
    end
    return v or nil
  end
end
M._cell_of = cell_of_fn

-- D29: the warning for an edit whose hunks take away or change a row that is not editable (nil when none does).
local function outside(lay, hunks, cell_of)
  local idx, seen
  for _, h in ipairs(hunks) do
    local a, m = h[1], h[2]
    for i = a, a + m - 1 do
      if not cell_of(i) then
        local k = cell_index_of(lay, i - 1)
        idx, seen = idx or {}, seen or {}
        if not seen[k] then
          seen[k] = true
          idx[#idx + 1] = k
        end
      end
    end
  end
  if not idx then return nil end
  table.sort(idx)
  return ("jupynvim: an edit changed rows outside the code cells (%s %s); it was not applied")
    :format(#idx > 1 and "cells" or "cell", concat(idx, ", "))
end
M._outside = outside

-- The edits that write the code view's `new` rows to the notebook's rows, and
-- the warning (or nil): an edit that takes in a row that is not editable is
-- applied by no part (the edits are then none, D29).
function M.from_code_view(buf, new, lay)
  lay = lay or CV.layout(buf)
  if not lay then return {}, nil end
  local old = lay.rows
  local nold = #old
  -- a code view with no row is one empty row in a buffer
  if nold == 0 and #new == 1 and new[1] == "" then new = {} end
  local hunks = M.hunks(old, new)
  if #hunks == 0 then return {}, nil end
  local lines = api.nvim_buf_get_lines(buf, 0, nold, false) -- the notebook's rows, row for row the code view's
  local count = api.nvim_buf_line_count(buf)

  -- the code cell of old row i (1-based) when the row is editable
  local cell_of = cell_of_fn(buf, lay, lines)
  local refusal = outside(lay, hunks, cell_of)
  if refusal then return {}, refusal end

  -- the gap after old row g lies between two source rows of one cell
  local function interior_gap(g)
    local c = cell_of(g)
    if not c or cell_of(g + 1) ~= c then return false end
    return c.first_code ~= nil and g - 1 >= c.first_code and g <= c.last_code
  end
  -- old rows a .. a+m-1 lie between two source rows of one cell
  local function interior_rows(a, m)
    local c = cell_of(a)
    if not c then return false end
    for i = a + 1, a + m - 1 do
      if cell_of(i) ~= c then return false end
    end
    return c.first_code ~= nil and a - 1 > c.first_code and a + m - 2 < c.last_code
  end

  local ops, seq = {}, 0 -- { first row, end row (exclusive), lines, seq }, 0-based rows
  local function add(r0, r1, ls)
    seq = seq + 1
    ops[#ops + 1] = { r0, r1, ls, seq }
  end
  local function replace(i, j, ls) -- old rows i .. j (1-based) become `ls`
    if #ls == 0 then
      -- a cell is never left with no row: an empty cell is one empty row
      local c = cell_of(i)
      if c and i - 1 == c.start and j == c.stop then ls = { "" } end
    end
    add(i - 1, j, ls)
  end
  local function insert(g, ls) add(g, g, ls) end -- after old row g

  -- H1: where an insertion between old row `above` and old row `below` goes
  local function place(above, below, L)
    local pos
    if above >= 1 and cell_of(above) then
      pos = above
    elseif below <= nold and cell_of(below) then
      pos = below - 1
    else
      for j = below + 1, nold do
        if cell_of(j) then
          pos = j - 1
          break
        end
      end
      if not pos then
        for i = above - 1, 1, -1 do
          if cell_of(i) then
            pos = i
            break
          end
        end
      end
    end
    if not pos then return end
    if not interior_gap(pos) then L = trim(L, true, true) end
    if #L > 0 then insert(pos, L) end
  end

  for _, h in ipairs(hunks) do
    local a, m, b, n = h[1], h[2], h[3], h[4]
    local L = {}
    for j = 0, n - 1 do L[j + 1] = new[b + j] end
    local blank = true
    for i = a, a + m - 1 do
      if not is_blank(old[i]) then
        blank = false
        break
      end
    end
    if blank then
      for j = 1, n do
        if not is_blank(L[j]) then
          blank = false
          break
        end
      end
    end
    if blank then
      -- only blank rows change: rows that hold blanks change as they are asked,
      -- the count of blank rows changes between two source rows of one cell only
      if m == n then
        for k = 0, m - 1 do
          if old[a + k] ~= L[k + 1] then replace(a + k, a + k, { L[k + 1] }) end
        end
      elseif m == 0 then
        if interior_gap(a) then insert(a, L) end
      elseif interior_rows(a, m) then
        replace(a, a + m - 1, L)
      end
    elseif m == 0 then
      -- H1
      place(a, a + 1, L)
    else
      -- H2: every old row of the hunk is an editable row, so they are the rows of one cell (a separator lies between two)
      local c = cell_of(a)
      replace(a, a + m - 1, trim(L, a - 1 == c.start, a + m - 2 == c.stop - 1))
    end
  end

  -- drop what changes nothing, order the rest, join what touches
  local kept = {}
  for _, op in ipairs(ops) do
    local same = op[2] > op[1] and op[2] - op[1] == #op[3]
    if same then
      for k = 1, #op[3] do
        if lines[op[1] + k] ~= op[3][k] then
          same = false
          break
        end
      end
    end
    if not same then kept[#kept + 1] = op end
  end
  table.sort(kept, function(x, y)
    if x[1] ~= y[1] then return x[1] < y[1] end
    if x[2] ~= y[2] then return x[2] < y[2] end
    return x[4] < y[4]
  end)
  local joined = {}
  for _, op in ipairs(kept) do
    local last = joined[#joined]
    if last and (op[1] < last[2] or op[1] == last[1]) then
      local ls = vim.list_extend(vim.list_extend({}, last[3]), op[3])
      last[2] = math.max(last[2], op[2])
      last[3] = ls
    else
      joined[#joined + 1] = { op[1], op[2], op[3] }
    end
  end

  local edits = {}
  for _, op in ipairs(joined) do
    local r0, r1, ls = op[1], op[2], op[3]
    if r0 >= count then
      -- after the last row of the buffer: that row is replaced by itself and the new rows
      local last = api.nvim_buf_get_lines(buf, count - 1, count, false)[1] or ""
      ls = vim.list_extend({ last }, ls)
      r0, r1 = count - 1, count
    end
    edits[#edits + 1] = {
      range = { start = { line = r0, character = 0 }, ["end"] = { line = r1, character = 0 } },
      newText = #ls > 0 and (concat(ls, "\n") .. "\n") or "",
    }
  end

  return edits, nil
end

-- `rows` with `edits` applied by Neovim's own function (`apply`) on a scratch
-- buffer (events ignored while it exists): the rows it ends with.
function M.applied_to(rows, edits, enc, apply, annotations)
  local out
  local ignore = vim.go.eventignore
  vim.go.eventignore = "all"
  local scratch
  local ok, err = pcall(function()
    scratch = api.nvim_create_buf(false, true)
    vim.bo[scratch].undolevels = -1
    api.nvim_buf_set_lines(scratch, 0, -1, false, rows)
    apply(edits, scratch, enc, annotations)
    out = api.nvim_buf_get_lines(scratch, 0, -1, false)
  end)
  if scratch then pcall(api.nvim_buf_delete, scratch, { force = true }) end
  vim.go.eventignore = ignore
  if not ok then error(err, 0) end
  return out
end

-- ── an edit moved between two layouts (F25) ─────────────────────────────────
--
-- ED.by_hunks(list, lay, enc): every edit of `list` that replaces more than one row (a range that ends on a later
-- row than it starts, with a text) of a server that held the code view of layout `lay` is written as what it
-- changes in those rows: ED.applied_to of that edit on the rows of `lay` (the code view, a missing row is blank), then
-- ED.hunks of the rows before and after, one edit of whole rows (character 0 at both ends) for each hunk. So an edit
-- that replaces the whole document is moved to another layout row by row: the rows the plugin drew since (output rows,
-- which the server never saw and the code view shows blank) are never replaced by it. An edit of one row, an edit that
-- cannot be applied to a scratch buffer, and an edit of a notebook-mode server (made against a cell's own text and
-- inside one cell, marked ED.CELL: its rows move as a block) stay as they are. The list is changed in place, and only
-- when an edit changed.
function M.by_hunks(list, lay, enc)
  local H = lay.rows
  local out, changed = {}, false
  for _, e in ipairs(list) do
    local rg = type(e) == "table" and e.range
    local s, f = type(rg) == "table" and rg.start, type(rg) == "table" and rg["end"]
    if type(s) == "table" and type(f) == "table" and type(s.line) == "number" and type(f.line) == "number"
        and f.line > s.line and type(e.newText) == "string" and not e[CELL] then
      local sub = {}
      for r = s.line, f.line do sub[#sub + 1] = H[r + 1] or "" end
      local shifted = { range = { start = { line = 0, character = s.character }, ["end"] = { line = f.line - s.line, character = f.character } },
                        newText = e.newText }
      local ok, sub2 = pcall(M.applied_to, sub, { shifted }, enc, vim.lsp.util.apply_text_edits)
      if ok then
        changed = true
        for _, h in ipairs(M.hunks(sub, sub2)) do
          local a, m, b, n = h[1], h[2], h[3], h[4]
          local first = s.line + (m > 0 and a - 1 or a)
          local text = n > 0 and (concat(sub2, "\n", b, b + n - 1) .. "\n") or ""
          out[#out + 1] = { range = { start = { line = first, character = 0 }, ["end"] = { line = first + m, character = 0 } }, newText = text }
        end
      else
        out[#out + 1] = e
      end
    else
      out[#out + 1] = e
    end
  end
  if changed then
    for i = 1, math.max(#list, #out) do list[i] = out[i] end
  end
end

-- ── an edit applied later than it was made (F22) ────────────────────────────
--
-- An edit the bridge hands Neovim for a notebook (a TextDocumentEdit, the list of a WorkspaceEdit's `changes`, a
-- completion item's additionalTextEdits) is applied when Neovim chooses to: after a menu, an input, a resolve. The
-- plugin draws meanwhile (the outputs of a cell that runs), so the rows it names are no longer the rows they were made
-- for, and a TextDocumentEdit's version is older than the buffer's. The bridge stamps each such table when it puts
-- its rows on the buffer (ED.stamp: the buffer, its changedtick, its layout and the offset encoding of then), and the
-- functions that apply an edit (lsp/init.lua wraps apply_text_document_edit and apply_text_edits) ask ED.restamp:
-- when the changedtick moved but the code is the one of the stamp (CV.code_key), the edit is moved from the stamp's
-- layout to the layout now and the version of a TextDocumentEdit becomes the changedtick now; when the code changed,
-- Neovim's own rule stands (a versioned edit is refused with `newer than edits`, an unversioned one is applied at its
-- rows, as on a file). One list is moved when the code has only the shape of the stamp's (the same cells with the same
-- number of rows): a completion item's additionalTextEdits, because the word being completed is inserted into the
-- buffer before the item's edits are applied.
M.STAMP = setmetatable({}, { __mode = "k" })
local STAMP = M.STAMP

-- Neovim's completion keeps its items in a Vim value (complete()'s user_data), so the additionalTextEdits it applies
-- are a copy of the list the bridge stamped: the lists of the items of the latest answers are also found by their
-- content (the buffer, every range and text), in a small table; a stamp is taken out when it is looked up
local COPIES = {}
local COPY_ANSWERS, COPY_MAX = {}, 8

local function content_key(buf, edits)
  local parts = { buf }
  for i, e in ipairs(edits) do
    local rg = type(e) == "table" and e.range
    local s, f = type(rg) == "table" and rg.start, type(rg) == "table" and rg["end"]
    if type(s) ~= "table" or type(f) ~= "table" then return nil end
    parts[i + 1] = s.line .. ":" .. s.character .. "-" .. f.line .. ":" .. f.character .. "=" .. tostring(e.newText)
  end
  return concat(parts, "\0")
end

-- Stamp `t` (a TextDocumentEdit, or a list of TextEdits) of notebook buffer `buf` as it is now.
function M.stamp(t, buf, enc)
  if type(t) ~= "table" or not api.nvim_buf_is_valid(buf) then return end
  local lay = CV.layout(buf)
  if not lay then return end
  local s = { buf = buf, tick = vim.lsp.util.buf_versions[buf], lay = lay, enc = enc }
  STAMP[t] = s
  return s
end

-- Stamp the additionalTextEdits lists of the items of one completion answer (or the one list of a resolved item):
-- each by its table and by its content.
function M.stamp_copies(lists, buf, enc)
  local keys = {}
  for _, t in ipairs(lists) do
    local s = M.stamp(t, buf, enc)
    if s then s.loose = true end
    local key = s and t[1] ~= nil and content_key(buf, t)
    if key then
      COPIES[key] = s
      keys[#keys + 1] = { key, s }
    end
  end
  COPY_ANSWERS[#COPY_ANSWERS + 1] = keys
  if #COPY_ANSWERS > COPY_MAX then
    for _, ks in ipairs(table.remove(COPY_ANSWERS, 1)) do
      if COPIES[ks[1]] == ks[2] then COPIES[ks[1]] = nil end
    end
  end
end

-- Move the rows of `edits` through `f` (a row map of lsp/codeview.lua); a row `f` has no place for stays.
local function move_rows(edits, f)
  for _, e in ipairs(edits) do
    local r = type(e) == "table" and e.range
    if type(r) == "table" then
      for _, p in ipairs({ r.start, r["end"] }) do
        if type(p) == "table" and type(p.line) == "number" then p.line = f(p.line) or p.line end
      end
    end
  end
end

-- Do layouts `a` and `b` have the same cells in the same order, each code cell the same number of rows? Then the rows
-- that differ between them are text inside rows (a word being completed) or rows the plugin drew, and CV.map is an exact
-- row for row correspondence of the code.
local function same_shape(a, b)
  local ca, cb = a.code, b.code
  if #ca ~= #cb then return false end
  for i = 1, #ca do
    local x, y = ca[i], cb[i]
    if x.id ~= y.id or x.stop - x.start ~= y.stop - y.start then return false end
  end
  return true
end

-- Called when `edits` (the list of TextEdits of `t`: the list itself, or the TextDocumentEdit that holds it) is about
-- to be applied to buffer `bufnr` (nil: the one `t` was stamped for). Returns the changedtick now when `t` was stamped
-- and only the plugin's drawing changed the buffer since (its edits are then on the rows now, and a version is to
-- become this number), else nil: nothing is changed.
function M.restamp(t, edits, bufnr)
  local s = STAMP[t]
  if s == nil and bufnr and next(COPIES) ~= nil and t[1] ~= nil then
    local key = content_key(bufnr, edits)
    s = key and COPIES[key]
    if s then
      COPIES[key] = nil
      -- (the copy is the table Neovim applies: it is stamped like the list it is a copy of)
      STAMP[t] = s
    end
  end
  if s == nil then return nil end
  local buf = s.buf
  if not api.nvim_buf_is_valid(buf) then
    STAMP[t] = nil
    return nil
  end
  local tick = vim.lsp.util.buf_versions[buf]
  if tick == s.tick then return nil end
  local now = CV.layout(buf)
  if not now then return nil end
  -- (the code is the code of the stamp; a completion's list only has the shape of it: the word being completed is
  -- inserted into the buffer before the item's edits are applied, so the code has always changed by then)
  if CV.code_key(now) ~= CV.code_key(s.lay) and not (s.loose and same_shape(s.lay, now)) then return nil end
  local f = CV.map(s.lay, now)
  if f ~= CV.IDENTITY then
    M.by_hunks(edits, s.lay, s.enc)
    move_rows(edits, f)
  end
  -- (a second application of the same table moves from here)
  s.tick, s.lay = tick, now
  return tick
end

-- The layout the rows of `t` (a table ED.stamp stamped: an edit, or a code action whose diagnostics name rows) are in,
-- when it was stamped for buffer `buf`; else nil. An item sent back to its server (a resolve) is read on these rows,
-- not on the rows now: the plugin may have drawn since.
function M.stamped_layout(t, buf)
  local s = type(t) == "table" and STAMP[t] or nil
  if s and s.buf == buf then return s.lay end
  return nil
end

-- Stamp `t` again as it is now (its rows were just moved to the layout now by the caller).
function M.restamp_now(t)
  local s = STAMP[t]
  if s and api.nvim_buf_is_valid(s.buf) then
    local lay = CV.layout(s.buf)
    if lay then s.tick, s.lay = vim.lsp.util.buf_versions[s.buf], lay end
  end
  return s ~= nil
end

-- Does an edit of `edits` take in text of a code-cell row that the code view
-- does not show as it is (a magic, shell or help row, a row of a cell a cell
-- magic blanks, a source row that reads like a marker)? A server of the code
-- view never saw that text.
local function meets_hidden(buf, lay, edits)
  local rows = lay.rows
  for i = 1, #edits do
    local rg = type(edits[i]) == "table" and edits[i].range
    local s, e = type(rg) == "table" and rg.start, type(rg) == "table" and rg["end"]
    if type(s) == "table" and type(e) == "table" and type(s.line) == "number" and type(e.line) == "number"
        and type(s.character) == "number" and type(e.character) == "number" then
      local lo, sc, hi, ec = s.line, s.character, e.line, e.character
      if lo > hi or (lo == hi and sc > ec) then lo, hi, ec = hi, lo, sc end
      -- a range that ends at column 0 of a row takes in none of that row's text
      if ec == 0 then hi = hi - 1 end
      if lo < 0 then lo = 0 end
      if lo <= hi then
        local got = api.nvim_buf_get_lines(buf, lo, hi + 1, false)
        for k = 1, #got do
          local l = got[k]
          if l ~= (rows[lo + k] or "") and find(l, "%S") then
            local c = CV.cell_at(lay, lo + k - 1)
            if c and c.type == "code" then return true end
          end
        end
      end
    end
  end
  return false
end

-- Do `edits` (each on the rows of one code cell), applied to the notebook's
-- own rows, keep every row the code view does not show as it is? Only an edit
-- made against the cells' real text keeps such a row's text while taking it in.
local function keeps_hidden(buf, lay, edits, enc, apply, annotations)
  local before = api.nvim_buf_get_lines(buf, 0, -1, false)
  local after = M.applied_to(before, edits, enc, apply, annotations)
  local rows = lay.rows
  for _, h in ipairs(M.hunks(before, after)) do
    for i = h[1], h[1] + h[2] - 1 do
      local l = before[i]
      if l ~= (rows[i] or "") and find(l, "%S") then return false end
    end
  end
  return true
end

-- The edits to apply to notebook `buf` in place of `edits` (positions in
-- encoding `enc`), and the warning (or nil) for what was not applied. `apply`
-- is Neovim's own apply_text_edits; `annotations` its fourth argument.
function M.to_cells(buf, edits, enc, apply, annotations)
  local lay = CV.layout(buf)
  if not lay then return edits end
  -- a notebook-mode server's edits, each on the rows of its cell: as they are
  if on_code_cells(lay, edits, true) then return edits end
  local inside = true
  for i = 1, #edits do
    local lo, hi = span(edits[i])
    if not lo or not inside_one_cell(buf, lay, lo, hi) then
      inside = false
      break
    end
  end
  if inside then return edits end

  -- edits made against the cells' real text by a caller other than the
  -- bridge: each on the rows of one code cell, taking in a row the code view
  -- hides and keeping it: as they are
  if on_code_cells(lay, edits, false) and meets_hidden(buf, lay, edits)
      and keeps_hidden(buf, lay, edits, enc, apply, annotations) then
    return edits
  end

  -- the edits meet the code view: apply them there, then write the result back
  return M.from_code_view(buf, M.applied_to(lay.rows, edits, enc, apply, annotations), lay)
end

return M
