-- Diagnostics in a notebook buffer: which are shown, and where the rows of
-- `virtual_lines` go.
--
-- 1. Only code cells have diagnostics. basedpyright (and any other Python LSP)
-- treats the whole notebook buffer as one Python file, so it complains about
-- markdown text, separator markers, and rendered Out[N] headers. This module
-- wraps `vim.diagnostic.handlers` so that for jupynvim buffers, diagnostics
-- outside code cells are filtered out before being shown. Non-jupynvim buffers
-- are untouched.
--
-- 2. With `vim.diagnostic.config({ virtual_lines = true })` Neovim hangs each
-- message under its line as a virtual line. Neovim cannot draw anything over
-- another mark's virtual line, so a cell's frame had a hole beside every
-- message, and the messages of a cell's last line came out below its bottom
-- border. So the render draws these rows itself, as part of the cell
-- (render.lua): `take_rows` empties Neovim's marks and keeps what they held.
-- The marks stay where they are, with no rows: they follow the text as it is
-- edited, and Neovim still clears them (hide) and sets them again (show, the
-- cursor's line with `current_line`). Whatever it sets has rows again, which
-- the next take finds.

local M = {}

local api = vim.api

local function filter_for_buf(bufnr, diagnostics)
  local ok, CV = pcall(require, "jupynvim.lsp.codeview")
  if not ok then return diagnostics end
  -- The rows that are source of a code cell: the layout is the one the text
  -- sync uses, built once per change of the buffer (never one per show).
  local layout = CV.layout(bufnr)
  if not layout then return diagnostics end
  local is_code = layout.is_code
  local out = {}
  for _, d in ipairs(diagnostics) do
    if is_code[d.lnum] then table.insert(out, d) end
  end
  return out, is_code
end

-- Neovim 0.12 hangs the rows of a diagnostic under the line it ends on (0.11
-- under the one it starts on). One that runs past its cell (a bracket never
-- closed: the server reads the cells as one file) would hang them in another
-- cell or on no cell's line, so it ends at its own cell's last line here.
local function end_in_cell(diagnostics, is_code)
  if not is_code then return diagnostics end
  local out = {}
  for i, d in ipairs(diagnostics) do
    local last = d.lnum
    while last < (d.end_lnum or d.lnum) and is_code[last + 1] do last = last + 1 end
    if d.end_lnum and last < d.end_lnum then
      d = vim.tbl_extend("force", d, { end_lnum = last })
    end
    out[i] = d
  end
  return out
end

-- The namespaces Neovim's virtual_lines handler draws in, in the order they were made
local function row_namespaces()
  local out = {}
  for _, ns in pairs(vim.diagnostic.get_namespaces()) do
    local v = ns.user_data and ns.user_data.virt_lines_ns
    if v then out[#out + 1] = v end
  end
  table.sort(out)
  return out
end

-- The rows of the notebook's diagnostics: a list of { row, rows }, by buffer row (0-based) and, for several servers
-- on one line, by namespace; `rows` are virtual lines as nvim_buf_set_extmark takes them. Kept in nb._diag_rows;
-- returns whether it changed. A `rows` table stays the same table while the message does, so what the render made
-- of it can be kept (framed_rows). An emptied mark is told by `ui_watched`, which says nothing on a terminal: an id alone
-- does not tell, as Neovim numbers the marks from 1 again after a clear, and a message that is blank (a `format` that
-- returns "") gives a mark that never had rows.
function M.take_rows(nb)
  local buf = nb.buf
  local equal = require("jupynvim.notebook.markdiff").equal
  local old, kept, list = nb._diag_marks or {}, {}, {}
  for _, ns in ipairs(row_namespaces()) do
    local ok, marks = pcall(api.nvim_buf_get_extmarks, buf, ns, 0, -1, { details = true })
    for _, m in ipairs(ok and marks or {}) do
      local id, d = m[1], m[4] or {}
      local was, rows = old[ns] and old[ns][id], d.virt_lines
      if rows then
        pcall(api.nvim_buf_set_extmark, buf, ns, m[2], m[3], { id = id, ui_watched = true })
        if was and equal(was, rows) then rows = was end
      elseif d.ui_watched then
        rows = was
      end
      if rows and #rows > 0 then
        kept[ns] = kept[ns] or {}
        kept[ns][id] = rows
        list[#list + 1] = { row = m[2], rows = rows, n = #list, ns = ns, id = id }
      end
    end
  end
  table.sort(list, function(a, b)
    if a.row ~= b.row then return a.row < b.row end
    return a.n < b.n
  end)
  local before = nb._diag_rows or {}
  -- Neovim numbers its marks anew on every show, so the same message can come back under another id
  for i, e in ipairs(list) do
    local b = before[i]
    if b and b.rows ~= e.rows and equal(b.rows, e.rows) then
      e.rows = b.rows
      kept[e.ns][e.id] = b.rows
    end
  end
  local changed = #before ~= #list
  for i, e in ipairs(list) do
    if changed then break end
    changed = before[i].row ~= e.row or before[i].rows ~= e.rows
  end
  nb._diag_marks, nb._diag_rows = kept, list
  return changed
end

-- `s` cut to `cells` display cells, never inside a character
local function cut(s, cells)
  local lo, hi = 0, vim.fn.strchars(s, 1)
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if api.nvim_strwidth(vim.fn.strcharpart(s, 0, mid, 1)) <= cells then lo = mid else hi = mid - 1 end
  end
  return vim.fn.strcharpart(s, 0, lo, 1)
end

local framed = setmetatable({}, { __mode = "k" })

-- `rows` as rows of a cell whose text area is `width` cells wide: each ends in the cell's right border `edge` (in
-- `hl`), in the last column. A message too long for the cell ends in an ellipsis before the border (Neovim cuts it at
-- the window's edge). The left border is the statuscolumn's, as on every row of a cell (cellmode.lua).
function M.framed_rows(rows, width, edge, hl)
  local memo = framed[rows]
  if memo and memo.width == width and memo.edge == edge and memo.hl == hl then return memo.out end
  local out = {}
  local room = math.max(width - 1, 0)
  for i, row in ipairs(rows) do
    local line, used = {}, 0
    for _, chunk in ipairs(row) do
      -- a control character (a tab in a message) has no width of its own that holds everywhere
      local text = chunk[1]:gsub("%c", " ")
      local w = api.nvim_strwidth(text)
      if used + w > room then
        text = room > used and (cut(text, room - used - 1) .. "\u{2026}") or ""
        w = api.nvim_strwidth(text)
        line[#line + 1] = { text, chunk[2] }
        used = used + w
        break
      end
      line[#line + 1] = { text, chunk[2] }
      used = used + w
    end
    if used < room then line[#line + 1] = { string.rep(" ", room - used) } end
    line[#line + 1] = { edge, hl }
    out[i] = line
  end
  framed[rows] = { width = width, edge = edge, hl = hl, out = out }
  return out
end

-- Takes the rows Neovim just set or cleared, before anything can paint them, and asks for a render when they are
-- not the rows the cells show.
local function rows_changed(buf)
  local ok, Notebook = pcall(require, "jupynvim.notebook")
  local nb = ok and Notebook.get(buf)
  if not nb or not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then return end
  if M.take_rows(nb) then
    require("jupynvim.notebook.render").refresh(nb, vim.fn.bufwinid(buf))
  end
end

local group

-- With `current_line` Neovim sets the rows of the cursor's line on every CursorMoved: they are taken after it, in the
-- same event (autocommands run in the order they were made, so this one is made after each show).
local function follow_cursor(ns, buf, on)
  group = group or api.nvim_create_augroup("JupynvimDiagnosticRows", { clear = true })
  local key = "jupynvim diagnostic rows " .. ns
  for _, au in ipairs(api.nvim_get_autocmds({ group = group, event = "CursorMoved", buffer = buf })) do
    if au.desc == key then pcall(api.nvim_del_autocmd, au.id) end
  end
  if not on then return end
  api.nvim_create_autocmd("CursorMoved", {
    group = group, buffer = buf, desc = key,
    callback = function() rows_changed(buf) end,
  })
end

local function is_notebook(buf)
  local ok, Notebook = pcall(require, "jupynvim.notebook")
  return ok and Notebook.get(buf) ~= nil
end

function M.setup()
  if M._installed then return end
  M._installed = true
  for _, name in ipairs({ "virtual_text", "signs", "underline", "virtual_lines" }) do
    local orig = vim.diagnostic.handlers[name]
    if orig and type(orig.show) == "function" then
      local rows = name == "virtual_lines"
      local wrapped = setmetatable({}, { __index = orig })
      wrapped.show = function(ns, bufnr, diagnostics, opts)
        local is_code
        diagnostics, is_code = filter_for_buf(bufnr, diagnostics)
        if not rows or not is_notebook(bufnr) then return orig.show(ns, bufnr, diagnostics, opts) end
        orig.show(ns, bufnr, end_in_cell(diagnostics, is_code), opts)
        local vl = opts and opts.virtual_lines
        follow_cursor(ns, bufnr, type(vl) == "table" and vl.current_line == true)
        rows_changed(bufnr)
      end
      if type(orig.hide) == "function" then
        wrapped.hide = function(ns, bufnr, ...)
          local ret = orig.hide(ns, bufnr, ...)
          if rows and is_notebook(bufnr) then
            follow_cursor(ns, bufnr, false)
            -- Later, not now: Neovim hides before every show, so a server that publishes what it published before
            -- would take every message away and bring it back, two renders for no change. The rows shown are the
            -- cell's own and stay until then.
            vim.schedule(function() rows_changed(bufnr) end)
          end
          return ret
        end
      end
      vim.diagnostic.handlers[name] = wrapped
    end
  end
end

return M
