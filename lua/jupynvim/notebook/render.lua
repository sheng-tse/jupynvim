-- Render a Notebook into its buffer using extmarks, VSCode-notebook style.
--
-- Visual layout per CODE cell:
--   ╭─────────────────────────── #3 ─╮     input editor box (rounded)
--   │ <cell source line 1>           │     (statuscolumn numbers each cell
--   │ <cell source line 2>           │      from 1, like a private gutter)
--   │                                │     spacer row, inside the box
--   ╰─ [1] ✓ 0.1s ────────── Python ─╯     bottom border, execution bar inline
--                                          one blank row (gap) before outputs
--     <output lines, frameless,            outputs are a linked chunk under
--      clamped at output_max_lines>         the editor, not boxed
--
-- The gap under the bottom border is one blank row: a virtual row of its own
-- before images, the concealed marker line that starts the output lines
-- before text.
--
-- MARKDOWN cells render frameless: just the styled text/images flowing like
-- a document (VSCode never frames rendered markdown).
--
-- Implementation:
--   • One extmark per cell on its first line: virt_lines_above = header
--   • Two extmarks on the last source line, in this order: the blank spacer
--     row (a mark of its own, left gravity, not leftcol: the statuscolumn
--     draws its bar and left border), then one leftcol mark with the footer
--     box edge (exec bar inline), the gap row and the image rows (and the
--     blank row between cells, unless text outputs carry it)
--   • The right border of a code cell (and of a markdown cell while it is
--     edited) comes from a decoration provider, one per screen row, in the
--     window's last column and only where no text is; the left border is the
--     statuscolumn's
--   • Output images via Kitty graphics protocol (image.lua), placed from the
--     rows recorded where those virtual lines are built (nb.image_spans)

local Notebook = require("jupynvim.notebook")
local image = require("jupynvim.notebook.image")
local Widgets = require("jupynvim.notebook.widgets")
local log = require("jupynvim.log")
local MD = require("jupynvim.notebook.markdiff")
local Diag = require("jupynvim.notebook.diag")

local M = {}

-- Highlight groups (defined in setup_highlights)
local HL_BORDER     = "JupynvimBorder"
local HL_BORDER_SEL = "JupynvimBorderSel"
local HL_HEADER     = "JupynvimCellHeader"
local HL_BUSY       = "JupynvimBusy"
local HL_QUEUED     = "JupynvimQueued"
local HL_OUTPUT     = "JupynvimOutput"
local HL_ERROR      = "JupynvimError"
local HL_STREAM     = "JupynvimStream"
local HL_RESULT     = "JupynvimResult"
local HL_OK         = "JupynvimExecOk"
local HL_MORE       = "JupynvimOutputMore"
local HL_SEPARATOR  = "JupynvimSeparator"

local function repeat_char(ch, n)
  if n <= 0 then return "" end
  return string.rep(ch, n)
end

-- Display width for frame/layout math. Use strwidth, NOT strdisplaywidth:
-- strdisplaywidth expands tabs and, in practice, returned an inflated and
-- UNSTABLE width for box-drawing strings (e.g. 86-88 for an 80-cell line,
-- varying by call), which made the header/footer fill overshoot the window
-- and the frame wrap into a broken border. strwidth is the true cell width
-- (tabs are pre-expanded via expand_tabs before any wrapping).
local function dw(s) return vim.fn.strwidth(s) end

-- Input-box edges. The box's LEFT side lives in the statuscolumn (drawn by
-- cellmode.statuscol); header/footer are full-window virt lines
-- (virt_lines_leftcol) prefixed so the corners line up with that gutter
-- border column. Selection is shown by the far-left gutter bar, NOT the
-- frame: every box stays the same calm thin style.
local function box_chars(_)
  return { tl = "╭", tr = "╮", bl = "╰", br = "╯", h = "─", v = "│" }
end

-- VSCode layout: the top edge carries only the cell number badge; the
-- language label sits at the BOTTOM-RIGHT of the cell (see VSCode's
-- notebook editor), right above the "[n] ✓ 0.1s" execution bar.
local function header_line(total_w, gut, cellno, busy, bc)
  local prefix = repeat_char(" ", math.max(gut - 2, 0))
  local main = prefix .. bc.tl .. (busy and (bc.h .. " (running) ") or "")
  local tail = bc.h .. " #" .. cellno .. " " .. bc.h .. bc.tr
  local pad = total_w - dw(main) - dw(tail)
  return main .. repeat_char(bc.h, math.max(pad, 0)) .. tail
end

local function footer_line(total_w, gut, bc, label)
  local prefix = repeat_char(" ", math.max(gut - 2, 0))
  local main = prefix .. bc.bl
  local tail = label and (bc.h .. " " .. label .. " " .. bc.h .. bc.br) or bc.br
  local pad = total_w - dw(main) - dw(tail)
  return main .. repeat_char(bc.h, math.max(pad, 0)) .. tail
end

-- Wrap a single line to `width` DISPLAY COLUMNS, breaking at space
-- boundaries when possible so words don't split mid-character. Falls back
-- to a hard char break for runs longer than `width` with no whitespace.
-- Uses display widths (not byte lengths) so multi-byte UTF-8 stays intact.
local function wrap(line, width)
  if width <= 0 then return { line } end
  if vim.fn.strdisplaywidth(line) <= width then return { line } end
  local out = {}
  local n = vim.fn.strchars(line)
  local pos = 0
  while pos < n do
    local start = pos
    local cur_w = 0
    local last_space = -1
    while pos < n do
      local ch = vim.fn.strcharpart(line, pos, 1)
      local cw = vim.fn.strdisplaywidth(ch)
      if cur_w + cw > width then break end
      if ch == " " then last_space = pos end
      cur_w = cur_w + cw
      pos = pos + 1
    end
    if pos < n and last_space > start then
      table.insert(out, vim.fn.strcharpart(line, start, last_space - start))
      pos = last_space + 1
    else
      if pos == start then pos = pos + 1 end
      table.insert(out, vim.fn.strcharpart(line, start, pos - start))
    end
  end
  return out
end

-- nbformat stores text fields as either a single string or an array of
-- strings (lines). Normalize to one string.
local function as_str(v)
  if type(v) == "table" then return table.concat(v, "") end
  if type(v) == "string" then return v end
  return ""
end

-- Expand tabs to spaces so wrap computes the same width that virt_text
-- actually renders (virt_text doesn't honour tabstop).
local function expand_tabs(s, tabstop)
  tabstop = tabstop or 8
  local out, col = {}, 0
  local i = 1
  while i <= #s do
    local c = s:sub(i, i)
    if c == "\t" then
      local pad = tabstop - (col % tabstop)
      table.insert(out, string.rep(" ", pad))
      col = col + pad
    elseif c == "\n" then
      table.insert(out, c)
      col = 0
    else
      table.insert(out, c)
      col = col + 1
    end
    i = i + 1
  end
  return table.concat(out)
end

-- Indent every output row slightly so outputs read as the linked chunk
-- under the input editor (VSCode's output gutter).
local OUT_INDENT = "  "

-- Every image output of a code cell, in output order, each as { key, src,
-- mime, meta }: src is the value as the model holds it (raw image bytes, an
-- SVG's text), meta the output's own metadata for that type (its width and
-- height; nil when it has none). Each has its own registry key, so
-- its own kitty image id, placement and rows: two plt.show() calls in one cell
-- are two images (#34). They used to share one slot keyed by the cell, so the
-- render kept only the first while the live path kept overwriting it with the
-- latest. Image.first_image picks the type within one output (gif, svg, png,
-- jpeg, webp, bmp), so a bundle carrying both animates.
-- A hidden output shows no image: the list is empty, unless `hidden_too`
-- asks for the images it keeps (place_images: they stay in the terminal as
-- far pictures, Image.hide, so showing the output again draws them with
-- nothing sent).
local function image_outputs(nb, cell, hidden_too)
  local list = {}
  if cell._output_hidden and not hidden_too then return list end
  for i, o in ipairs(cell.outputs or {}) do
    if o.output_type == "execute_result" or o.output_type == "display_data" then
      local m, v = image.first_image(o.data)
      if m then
        local meta = type(o.metadata) == "table" and o.metadata[m] or nil
        list[#list + 1] = { key = image.output_key(image.output_owner(nb.buf, cell.id), i),
                            src = v, mime = m, meta = type(meta) == "table" and meta or nil,
                            hint = image.hint_of(o.data, m) }
      end
      -- the images of an Output widget this output shows, after its own; each
      -- keeps its own key (the output and the widget's model and output index)
      for _, img in ipairs(Widgets.view_images(nb, cell, o)) do
        list[#list + 1] = { key = image.output_key(image.output_owner(nb.buf, cell.id), i .. "w" .. img.suffix),
                            src = img.src, mime = img.mime, meta = img.meta }
      end
    end
  end
  return list
end
M._image_outputs = image_outputs

-- The registry hooks of one key: what the image module asks to know whether
-- the image is in view (view) and to draw the cell again when the image is
-- ready (refresh). One pair per key, made once, so a render allocates none.
local function image_hooks(nb, cell_id, key, markdown)
  nb.image_hooks = nb.image_hooks or {}
  local h = nb.image_hooks[key]
  if h then return h end
  h = {
    view = function()
      if markdown then return M.md_image_view(cell_id, key) end
      return M.output_view(nb, cell_id, nil, key)
    end,
    -- (`up`: the picture has just gone up to the terminal, and its rows are drawn in
    -- the next tick: Frame.request's `now`)
    refresh = function(_, up)
      if not vim.api.nvim_buf_is_valid(nb.buf) then return end
      if up then
        require("jupynvim.notebook.frame").request(nb, { render = true, win = vim.fn.bufwinid(nb.buf), now = true })
      else
        M.refresh(nb, vim.fn.bufwinid(nb.buf))
      end
    end,
  }
  nb.image_hooks[key] = h
  return h
end

-- Does this terminal or setup show images at all: a terminal that speaks the
-- Kitty protocol, or the text mode (every terminal).
local function images_shown()
  return image.supported() or image.renderer() == "text"
end

-- Ask the registry for one output's image; its box (nil while not known).
-- `max_cols` is the room the rows have beside their lead.
-- A stand-in (an image the open sent as its box) is fetched from this
-- notebook's backend when it nears a window: `fetch` names the notebook and
-- the reference, made once for each.
local function request_output(nb, cell, img, max_cols)
  local h = image_hooks(nb, cell.id, img.key, false)
  local fetch
  if image.is_lazy(img.src) then
    fetch = h.fetch
    if not fetch or fetch.ref ~= img.src.jnv_ref then
      fetch = { buf = nb.buf, ref = img.src.jnv_ref }
      h.fetch = fetch
    end
  end
  return image.request(img.key, img.src, {
    mime = img.mime, meta = img.meta, max_cols = max_cols, view = h.view, refresh = h.refresh,
    group = "notebook", cell = cell.id, fetch = fetch, hint = img.hint,
  })
end

-- The pictures of a cell's outputs asked for at once, with the width the
-- frame's render gives them: an output with a picture that has just arrived
-- (the cell event's handler) has its header read and its picture made while
-- the frame clock waits, so the frame that draws the output finds it up, and
-- one that goes up after that frame is drawn in the next tick (the refresh
-- hook's `up`, Frame.request's `now`). Nothing is drawn here.
function M.request_images(nb, cell)
  if not (cell and cell.cell_type == "code" and images_shown()) then return end
  local win = vim.fn.bufwinid(nb.buf)
  local info = win ~= -1 and vim.fn.getwininfo(win)[1]
  if not info then return end
  local width = math.max(info.width - require("jupynvim.notebook.cellmode").GUTTER, 30)
  for _, img in ipairs(image_outputs(nb, cell)) do
    request_output(nb, cell, img, math.max(width - #OUT_INDENT, 1))
  end
end

-- Output IMAGES as virt rows. Text outputs are REAL buffer lines now (the
-- OUT_SEP region emitted by Notebook:to_lines), so only the image rows
-- remain virtual. `lead` prefixes every row (these rows render with
-- virt_lines_leftcol). Images stack in output order with a blank row
-- between them. With `spans`, each image key gets { off, rows }: the index of
-- its first row among the rows returned (0-based) and how many it has. The
-- rows are the registry's: blank while the image is not in the terminal, the
-- placeholder cells (or the half blocks of text mode) once it is.
local function build_image_virt_lines(cell, width, nb, lead, spans)
  lead = (lead or "") .. OUT_INDENT
  local rows = {}
  local shown = images_shown()
  for n, img in ipairs(image_outputs(nb, cell)) do
    local first = #rows
    local irows
    if shown then
      request_output(nb, cell, img, math.max(width - #OUT_INDENT, 1))
      irows = image.rows(img.key, lead, HL_OUTPUT)
    end
    if irows and #irows > 0 then
      if n > 1 then table.insert(rows, { { lead, HL_OUTPUT } }); first = #rows end
      for _, row in ipairs(irows) do table.insert(rows, row) end
    end
    if spans then spans[img.key] = { off = first, rows = #rows - first } end
  end
  return rows
end
M._build_image_virt_lines = build_image_virt_lines

-- Where the rows of a cell's images are among the virtual lines hanging under
-- its last source line: nb.image_spans[cell_id] = { keys = { key -> { off,
-- rows } }, off, rows } (off counted from the first virtual line under the
-- line among this cell's own marks, the rows of a code cell's lead mark
-- included (the messages of the line's diagnostics, then the blank spacer
-- row): `lead` names that mark, not the first row of the mark that holds the
-- images; `rows` of the image, and `off`/`rows` of the whole span covering
-- every image of the cell), with the
-- number of virtual lines in all (n). Recorded where those lines are built,
-- so a layout change moves the offsets with no second rule; output_on_screen
-- and the kitty placement read them. `mark` is the id of the extmark (in the
-- notebook's border namespace) that holds the lines, which tells where other
-- extmarks' virtual lines on the anchor line fall (other_rows: the marks
-- other than `mark` and `lead`). `spans` holds offsets counted from the first
-- row an image builder returned; base moves them to the first row under the
-- line.
local function note_image_spans(nb, cell_id, spans, base, total, mark, lead)
  nb.image_spans = nb.image_spans or {}
  local keys, lo, hi = {}, nil, nil
  for key, sp in pairs(spans or {}) do
    if sp.rows > 0 then
      keys[key] = { off = base + sp.off, rows = sp.rows, n = total }
      lo = math.min(lo or math.huge, base + sp.off)
      hi = math.max(hi or 0, base + sp.off + sp.rows)
    end
  end
  nb.image_spans[cell_id] = lo and { keys = keys, off = lo, rows = hi - lo, n = total, mark = mark, lead = lead } or nil
end

-- VSCode's execution bar: "[1] ✓ 0.1s" under the input box. Live elapsed
-- time with a spinner glyph while running; ✗ on error. A cell queued behind
-- another (Run all, run below) shows JupyterLab's "[*]" with the running
-- dot grayed out, so the one cell in the busy color is the one running.
local function fmt_duration(ns)
  local s = ns / 1e9
  if s < 10 then return string.format("%.1fs", s) end
  if s < 60 then return string.format("%.0fs", s) end
  return string.format("%dm %ds", math.floor(s / 60), math.floor(s % 60))
end
M._fmt_duration = fmt_duration

local function exec_status_chunks(cell, st)
  local ec = cell.execution_count
  if ec == vim.NIL then ec = nil end
  st = st or {}
  if st.exec_state == "busy" then
    local el = st.started_ns and (vim.uv.hrtime() - st.started_ns) or 0
    return { { " [*] ", HL_BUSY }, { "● " .. fmt_duration(el), HL_BUSY } }
  end
  if st.exec_state == "queued" then
    return { { " [*] ", HL_HEADER }, { "●", HL_QUEUED } }
  end
  local badge = " [" .. (ec or " ") .. "] "
  if st.failed then
    return { { badge, HL_HEADER },
             { "✗" .. (st.duration_ns and (" " .. fmt_duration(st.duration_ns)) or ""), HL_ERROR } }
  end
  if st.duration_ns then
    return { { badge, HL_HEADER }, { "✓ " .. fmt_duration(st.duration_ns), HL_OK } }
  end
  if ec then
    return { { badge, HL_HEADER }, { "✓", HL_OK } }
  end
  return { { " [ ]", HL_HEADER } }
end
M._exec_status_chunks = exec_status_chunks

-- Bottom border WITH the execution status embedded inline on the left, so the
-- "[n] ✓ 0.1s" badge rides in the frame instead of floating on its own line
-- below the box. Returns a virt_line chunk array (the exec badge keeps its own
-- highlights; the dashes/corners use HL_BORDER). Layout:
--   ╰─ [n] ✓ 0.1s ───────────────────────────────────── Python ─╯
local function footer_chunks(total_w, gut, bc, label, cell, st, border_hl)
  border_hl = border_hl or HL_BORDER   -- busy cells pass HL_BUSY for a full-frame running color
  local prefix = repeat_char(" ", math.max(gut - 2, 0))
  local left = prefix .. bc.bl                                   -- "     ╰"
  local tail = label and (bc.h .. " " .. label .. " " .. bc.h .. bc.br) or bc.br
  local chunks = { { left, border_hl } }
  local mid_w = 0
  if cell and cell.cell_type == "code" then
    local exec = exec_status_chunks(cell, st)   -- {{" [n] ", hl}, {"✓ 0.1s", hl}}
    local lead = bc.h                            -- "─" (exec badge already starts with a space)
    chunks[#chunks + 1] = { lead, border_hl }
    mid_w = mid_w + dw(lead)
    for _, c in ipairs(exec) do
      chunks[#chunks + 1] = c
      mid_w = mid_w + dw(c[1])
    end
    local sep = " " .. bc.h                       -- " ─" after the badge
    chunks[#chunks + 1] = { sep, border_hl }
    mid_w = mid_w + dw(sep)
  end
  local pad = total_w - dw(left) - mid_w - dw(tail)
  chunks[#chunks + 1] = { repeat_char(bc.h, math.max(pad, 0)), border_hl }
  chunks[#chunks + 1] = { tail, border_hl }
  return chunks
end
M._footer_chunks = footer_chunks

-- What can wait for the end of the pass (an image's transmission is a request
-- to the backend whose answer Neovim waits for, where it cannot encode the
-- escape itself) is queued in geom.after and runs once every cell has its
-- frames. A wait inside the pass would let queued callbacks run and paint,
-- and a paint must show the finished frames, never half of them.
local function after_pass(geom, fn)
  if geom.after then geom.after[#geom.after + 1] = fn else fn() end
end

-- Render a single cell. `geom` = { gut, width, total_w, text_w }: statuscolumn
-- width, text-area width for the layout math, full window width, and the
-- text area Neovim really gives (where a non-leftcol row ends). `editing` = this cell is the
-- one being edited (markdown cells get a source-editor box while edited,
-- like VSCode's markdown edit view).
local function render_cell(nb, cell, range, geom, win, cellno, selected, editing)
  local buf = nb.buf
  local st = nb.cell_state[cell.id]
  local busy = st and st.exec_state == "busy"
  local total = vim.api.nvim_buf_line_count(buf)
  if range.start >= total then return end

  local gut, width, total_w = geom.gut, geom.width, geom.total_w
  local boxed = cell.cell_type == "code" or editing

  -- ── markdown / raw, not being edited: frameless document flow ──
  if not boxed then
    -- NOTE: no selection bar in any extmark row. Bars are drawn ONLY by
    -- the statuscolumn (live per redraw), so selection changes never wait
    -- on an extmark re-render and can never linger over the gif/image.
    local md_lead = repeat_char(" ", gut)
    local lines_below = {}
    local md_spans = {}
    if cell.cell_type == "markdown" then
      local Embedded = require("jupynvim.notebook.embedded")
      local src = cell.source or ""
      for _, img in ipairs(Embedded.list_images(cell.id) or {}) do
        if src:find("jupynvim%-img:" .. img.idx .. "%)") then
          local key = cell.id .. "_md_" .. img.idx
          local first = #lines_below
          if images_shown() then
            local h = image_hooks(nb, cell.id, key, true)
            image.request(key, img.b64, {
              mime = img.mime, enc = "base64", max_cols = width, view = h.view, refresh = h.refresh,
              group = "notebook", cell = cell.id,
            })
            for _, row in ipairs(image.rows(key, md_lead) or {}) do table.insert(lines_below, row) end
          end
          md_spans[key] = { off = first, rows = #lines_below - first }
        end
      end
    end
    -- breathing room between a markdown cell and whatever follows
    table.insert(lines_below, { { " " } })
    local last = math.max(range.stop - 1, range.start)
    if last >= total then last = total - 1 end
    local mark
    if last >= 0 then
      mark = MD.put_strict(nb, cell.id, last, 0, {
        virt_lines = lines_below,
        virt_lines_leftcol = true,
      })
    end
    note_image_spans(nb, cell.id, md_spans, 0, #lines_below, mark)
    if cell.cell_type == "markdown" then
      -- the markdown module's marks go through the pass too (owner: this cell), whatever raises
      local Markdown = require("jupynvim.notebook.markdown")
      Markdown._put = function(lnum, col, opts) return MD.put(nb, cell.id, lnum, col, opts) end
      local okm, errm = pcall(Markdown.render, buf, nb.border_ns,
        range.start, math.min(range.stop - 1, total - 1), width)
      Markdown._put = nil
      if not okm then error(errm, 0) end
      -- a deleted image keeps its data for undo; the registry holds only the
      -- ones the source still shows
      local Embedded = require("jupynvim.notebook.embedded")
      local src = cell.source or ""
      local live = {}
      for _, img in ipairs(Embedded.list_images(cell.id) or {}) do
        if src:find("jupynvim%-img:" .. img.idx .. "%)") then live[cell.id .. "_md_" .. img.idx] = true end
      end
      for _, img in ipairs(Embedded.list_images(cell.id) or {}) do
        local key = cell.id .. "_md_" .. img.idx
        if not live[key] then
          image.clear_for_cell(key)
          if nb.image_hooks then nb.image_hooks[key] = nil end
        end
      end
    end
    return
  end

  -- ── boxed editor: code cells always; markdown while being edited ──
  local bc = box_chars(selected)
  local border_hl = busy and HL_BUSY or HL_BORDER   -- whole frame runs the busy color while executing
  local label = cell.cell_type == "code" and Notebook.language_label(nb)
    or (cell.cell_type == "raw" and "Raw" or "Markdown")
  local hdr = header_line(total_w, gut, cellno, busy, bc)
  MD.put_strict(nb, cell.id, range.start, 0, {
    virt_lines = { { { hdr, border_hl } } },
    virt_lines_above = true,
    virt_lines_leftcol = true,
  })

  -- Under the last source line hang two extmarks, in this order: the rows
  -- inside the frame (its own mark, set below: the messages of that line's
  -- diagnostics when they show as rows, then the blank spacer row), then one
  -- leftcol mark for the rest (footer, gap row, images, the blank row between
  -- cells), where row order inside a single extmark is guaranteed.
  -- No selection bars here: bars are statuscolumn-only (live), so these
  -- rows are selection-independent and never re-render on j/k.
  local lines_below = {}
  -- Bottom border carries the exec status inline (see footer_chunks); no
  -- separate "[n] ✓ 0.1s" line below the box anymore.
  table.insert(lines_below, footer_chunks(total_w, gut, bc, label, cell, st, border_hl))
  local sub_lead = repeat_char(" ", gut)
  local img_spans, img_base = {}, #lines_below
  if cell.cell_type == "code" then
    if #(cell.outputs or {}) > 0 then
      local img_rows = build_image_virt_lines(cell, width, nb, sub_lead, img_spans)
      if #img_rows > 0 then
        -- one blank row between the border and the first image, as text
        -- outputs get one from the concealed marker line
        table.insert(lines_below, { { " " } })
        img_base = #lines_below
        for _, l in ipairs(img_rows) do
          table.insert(lines_below, l)
        end
      end
    end
  end
  -- spacer so the next cell's top border doesn't glue to our outputs;
  -- when the cell has a real output region it goes after THOSE lines
  if range.out_sep and range.out_stop then
    local last_out = math.min(range.out_stop, total) - 1
    if last_out >= 0 then
      MD.put(nb, cell.id, last_out, 0, {
        virt_lines = { { { " " } } },
        virt_lines_leftcol = true,
      })
    end
  else
    table.insert(lines_below, { { " " } })
  end
  local last = math.max(range.stop - 1, range.start)
  if last >= total then last = total - 1 end
  if last < 0 then
    nb._lead_rows[cell.id] = nil
    note_image_spans(nb, cell.id, img_spans, img_base + 1, #lines_below + 1)
    return
  end
  -- The messages of the cell's diagnostics (`virtual_lines`), each under its
  -- line and inside the frame (notebook/diag.lua takes them from Neovim's own
  -- marks). Under a line in the middle of the cell they are a mark of their
  -- own, by an owner of their own, so that a message that comes or goes leaves
  -- the slots of the cell's other marks alone; under the last line they are
  -- the first rows of the mark below.
  local lead = {}
  for _, e in ipairs(geom.diag and geom.diag[cellno] or {}) do
    local rows = Diag.framed_rows(e.rows, geom.text_w, bc.v, border_hl)
    if e.row < last then
      MD.put(nb, "\0d" .. cell.id, e.row, 0, { virt_lines = rows })
    else
      vim.list_extend(lead, rows)
    end
  end
  -- The blank row between the last source line and the bottom border, inside
  -- the frame. Not leftcol: the statuscolumn draws its gutter, so the cell's
  -- far-left bar and left border are live there (cellmode _statuscol_for,
  -- for the first nb._lead_rows[cell.id] filler rows under the line) and need
  -- no render when the selection moves. The text chunk is one cell short of
  -- the text area, so
  -- the right border lands in the window's last column, and it names no
  -- highlight group: a group (Normal) would paint the row with Normal's
  -- background in a window drawn with NormalNC, a band beside the source
  -- rows; with none it takes the window's own, as every blank row and image
  -- lead of a cell does. It hangs on the same
  -- line as the footer, so it follows the last line when one is added.
  -- Left gravity keeps it first: marks at one position are drawn left
  -- gravity first, whatever the order they were made in. Busy cells run
  -- the whole frame in the busy color, this row included.
  lead[#lead + 1] = { { repeat_char(" ", math.max(geom.text_w - 1, 0)) }, { bc.v, border_hl } }
  nb._lead_rows[cell.id] = #lead
  local lead_mark = MD.put_strict(nb, cell.id, last, 0, { virt_lines = lead, right_gravity = false })
  local mark = MD.put_strict(nb, cell.id, last, 0, {
    virt_lines = lines_below,
    virt_lines_leftcol = true,
  })
  -- Offsets are counted from the first row under the last line, the rows of
  -- the lead mark included (the first is row 0), so output_on_screen,
  -- span_in_topfill and the kitty placement read the same numbers wherever
  -- the rows are built.
  note_image_spans(nb, cell.id, img_spans, img_base + #lead, #lines_below + #lead, mark, lead_mark)

  -- RIGHT border: no mark per source line. The color of this cell's border
  -- is recorded for the decoration provider below, which draws one border
  -- per screen row, in the window's last column, where Neovim has laid the
  -- row out and only where no text is (a static mark cannot know either,
  -- and goes stale with a scroll or an inlay hint). The LEFT border is part
  -- of the statuscolumn (so the insert cursor aligns even on empty lines).
  -- No cell-background fill: the VSCode-style dark fill reads as gray bands
  -- on a transparent colorscheme (and stale paint smears it onto output rows
  -- on scroll); the borders alone mark the cell.
  nb._rborder[cell.id] = border_hl

  -- Output regions are real buffer lines in a python-filetype buffer, so
  -- treesitter/semantic tokens would paint them like code. Mask the whole
  -- region with a high-priority plain foreground: outputs read as TEXT.
  if range.out_sep and range.out_stop then
    local out_last = math.min(range.out_stop, total) - 1
    if out_last > range.out_sep then
      local ltxt = vim.api.nvim_buf_get_lines(buf, out_last, out_last + 1, false)[1] or ""
      MD.put(nb, cell.id, range.out_sep, 0, {
        end_row = out_last,
        end_col = #ltxt,
        hl_group = "JupynvimOutputText",
        -- REPLACE, not combine: Vim's regex syntax (when active alongside
        -- treesitter) colors any output line starting with "#" as
        -- pythonComment, which bled through a combine mask and made printed
        -- output like `# transpose` render gray. replace ignores the
        -- underlying syntax/treesitter entirely so output is pure plain text.
        hl_mode = "replace",
        -- Win over treesitter (100), LSP semantic tokens (125) and anything
        -- else. 250 was not always enough in real configs.
        priority = 5000,
      })
    end
    -- After a marker line, the key that shows what it stands for. It stays
    -- out of the text because the undo file read back on the next open has
    -- to match the buffer, and the keys can change in between.
    local cfg = require("jupynvim").config
    local K = require("jupynvim.notebook.keymaps")
    for i, what in pairs(Notebook.output_marks(cell)) do
      local row = range.out_sep + i
      local lhs = K.lhs_for(what == "hidden" and "hide_output" or "expand_output", cfg)
      local l = lhs and row < math.min(range.out_stop, total)
        and vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
      if l and l:find(Notebook.OUT_TRUNC_MARK, 1, true) == 3 then
        MD.put(nb, cell.id, row, 0, {
          virt_text = { { (" %s to %s"):format(lhs, what == "hidden" and "show" or "expand"), HL_MORE } },
          virt_text_pos = "eol",
          priority = 5001,
        })
      end
    end
  end

  -- Widget spans (the bars of a progress view) go over the output rows they were
  -- built for. A row whose buffer line is not the row's text (a region that lags
  -- the model, after an undo) gets none.
  if range.out_sep and range.out_stop then
    local rows = Notebook.output_lines(cell)
    local last = math.min(range.out_stop, total)
    for row, list in pairs(Notebook.output_spans(cell)) do
      local lnum = range.out_sep + row
      if lnum < last and rows[row]
          and vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)[1] == rows[row] then
        for _, sp in ipairs(list) do
          MD.put(nb, cell.id, lnum, sp[1], {
            end_col = sp[2], hl_group = sp[3], priority = 5001,
          })
        end
      end
    end
  end

  -- the kitty renderer's direct placements and the images of outputs that are
  -- gone, once every cell has its frames
  if cell.cell_type == "code" and images_shown() then
    after_pass(geom, function() M.place_images(nb, cell, range, win, gut) end)
  end
end

-- Rows the top border of floating window `w` takes above its text: 1 when the
-- border has a top edge (item 2 of the border list, a string or { char, hl }),
-- else 0. getwininfo().winrow is the float's outer row, the border's, while
-- screenpos() gives text rows, so the two meet only with this added. A split,
-- a float without a border and one whose border has no top edge (the shadow
-- style, a bottom-only list) take none. nil when it cannot be told.
local function top_border_rows(w)
  local ok, cfg = pcall(vim.api.nvim_win_get_config, w)
  if not ok or type(cfg) ~= "table" then return nil end
  if (cfg.relative or "") == "" then return 0 end
  local b = cfg.border
  if type(b) == "string" then
    -- a named style, should a Neovim report one instead of the list
    return (b == "single" or b == "double" or b == "rounded" or b == "solid") and 1 or 0
  end
  if type(b) ~= "table" then return 0 end
  local top = b[2]
  if type(top) == "table" then top = top[1] end
  return (type(top) == "string" and top ~= "") and 1 or 0
end

-- Screen rows of window `w` left below the last text row of line `anchor`
-- (1-based, in view), where the virtual lines under it show; nil when they
-- cannot be told (the caller then counts the image as on screen). The line
-- the window ends on can have all of them cut off (line("w$") is the anchor
-- while it fills the window's last row), so the line numbers alone are not
-- enough. The window's last text row is worked out in the frame of
-- reference screenpos() uses: the top border of a float and a winbar come
-- before its first text row.
local function rows_below(w, anchor)
  local sp = vim.fn.screenpos(w, anchor, 1)
  if type(sp) ~= "table" or (sp.row or 0) < 1 then return nil end
  local wi = (vim.fn.getwininfo(w) or {})[1]
  if not wi then return nil end
  local border = top_border_rows(w)
  if not border then return nil end
  local ok, th = pcall(vim.api.nvim_win_text_height, w, { start_row = anchor - 1, end_row = anchor - 1 })
  if not ok or type(th) ~= "table" or not th.all then return nil end
  -- all counts the line's wrapped rows and the fill above it
  local text_rows = math.max(th.all - (th.fill or 0), 1)
  return (wi.winrow + border + wi.winbar + wi.height - 1) - (sp.row + text_rows - 1)
end

-- Rows of virtual lines above line `lnum` (1-based) of `buf`, all extmarks.
-- Exported: CellMode.reveal_first_border asks for exactly this many.
local function fill_above(buf, lnum)
  local n = 0
  local ok, marks = pcall(vim.api.nvim_buf_get_extmarks, buf, -1, { lnum - 1, 0 }, { lnum - 1, -1 },
    { details = true, type = "virt_lines" })
  for _, m in ipairs(ok and marks or {}) do
    local d = m[4]
    if type(d) == "table" and d.virt_lines_above and type(d.virt_lines) == "table" then n = n + #d.virt_lines end
  end
  return n
end
M.fill_above = fill_above

-- The windows on `buf` at line 1, each with its topfill. Read before a render:
-- with the marks changed under it, the first look at a view can drop its topfill.
local function views_at_top(buf)
  local tops = {}
  for _, w in ipairs(vim.fn.win_findbuf(buf)) do
    local ok, v = pcall(vim.api.nvim_win_call, w, vim.fn.winsaveview)
    if ok and v.topline == 1 then tops[w] = v.topfill end
  end
  return tops
end

-- A render took the rows above line 1 from `before` to `after` (a first markdown
-- cell that starts with a table too wide for the window renders several, its
-- edit box has one): every way out of the box and into it changes the count, so
-- the view is taken along here and no path can miss it. `tops` is views_at_top
-- from before the render. A window on all the old rows goes to all the new ones,
-- or row 1 would be the table's last border row. A topfill over what is left goes
-- there too: Neovim's update_topline would drop it to none and hide the border.
-- Any other view, one scrolled down the cell among them, is the user's. The
-- cursor stays.
local function follow_fill(tops, before, after)
  for w, topfill in pairs(tops) do
    if topfill == before or topfill > after then
      pcall(vim.api.nvim_win_call, w, function()
        vim.fn.winrestview({ topline = 1, topfill = after })
      end)
    end
  end
end

-- Is any row of `span` (see note_image_spans) shown at the top of window `w`
-- while the anchor line is just above its top line `top`? The filler at the
-- top (`tf` rows, as winsaveview counts them) is the end of the virtual lines
-- under the anchor followed by those above the top line (the next cell's top
-- border), so what is left of the anchor's own lines is tf less the top
-- line's own filler. Extmarks of other plugins on the anchor line only push
-- these rows down, which makes this err toward on screen.
local function span_in_topfill(buf, top, tf, span, before, after)
  local shown = tf - fill_above(buf, top)
  if shown <= 0 then return false end
  before, after = before or 0, after or 0
  return span.off + before + span.rows > span.n + before + after - shown
end

-- The virtual lines other extmarks hang under line `lnum` (1-based) of `buf`,
-- split by where they are drawn against our extmark `mark` of namespace `ns`:
-- before (above our lines, so they push them down) and after. Marks come in a
-- listing in the order the screen draws them (checked on Neovim 0.11 and 0.12
-- with two namespaces and several marks on one line), whatever their
-- namespace, priority or age. Lines above the anchor line are not under it.
-- Asked for every image in view on every sync_view and gif tick, so the rows
-- of our own mark (the image's rows, tens of them) are never listed: the
-- marks are counted first, and only a line that holds another namespace's
-- lines is listed with their details. A line with our marks alone (our mark,
-- and in a cell of one line the header above it) asks each of the others by
-- its id, in the listing's order, which is the order of the full listing.
-- `lead`, when given, is another of our marks whose rows the offsets already
-- count (a code cell's lead mark, see note_image_spans): it is no
-- other mark. The rows of Neovim's diagnostics are in that mark too: the
-- render draws them (notebook/diag.lua), and Neovim's own marks are empty.
local function other_rows(buf, lnum, ns, mark, lead)
  if mark == nil then return 0, 0 end
  local from, to = { lnum - 1, 0 }, { lnum - 1, -1 }
  local ok, all = pcall(vim.api.nvim_buf_get_extmarks, buf, -1, from, to, { type = "virt_lines" })
  if not ok or #all < 2 then return 0, 0 end
  local oko, own = pcall(vim.api.nvim_buf_get_extmarks, buf, ns, from, to, { type = "virt_lines" })
  if oko and #own == #all then
    local before, after, seen = 0, 0, false
    for _, m in ipairs(own) do
      if m[1] == mark then
        seen = true
      elseif m[1] ~= lead then
        local okd, got = pcall(vim.api.nvim_buf_get_extmark_by_id, buf, ns, m[1], { details = true })
        local d = okd and type(got) == "table" and got[3] or nil
        if type(d) == "table" and not d.virt_lines_above and type(d.virt_lines) == "table" then
          if seen then after = after + #d.virt_lines else before = before + #d.virt_lines end
        end
      end
    end
    if not seen then return 0, 0 end
    return before, after
  end
  local marks
  ok, marks = pcall(vim.api.nvim_buf_get_extmarks, buf, -1, from, to, { details = true, type = "virt_lines" })
  if not ok or #marks < 2 then return 0, 0 end
  local before, after, seen = 0, 0, false
  for _, m in ipairs(marks) do
    local d = m[4]
    if type(d) == "table" then
      if m[1] == mark and d.ns_id == ns then
        seen = true
      elseif not (m[1] == lead and d.ns_id == ns) and not d.virt_lines_above and type(d.virt_lines) == "table" then
        if seen then after = after + #d.virt_lines else before = before + #d.virt_lines end
      end
    end
  end
  if not seen then return 0, 0 end
  return before, after
end

-- Where a cell is in its notebook's list of cells. Asked for every image on
-- every scroll (Image.sync_view), so the list is not searched each time: one
-- map per notebook, cell id to index. An index is taken only when the cell at
-- it is the one asked for; else the map is made again. A cell missing from a
-- map made while sync_view asks the views is not in the notebook (nothing
-- changes the cells during that pass), so a notebook is walked at most once a
-- pass, however many images ask.
local function cell_index(nb, cell_id)
  local map = nb._cell_index
  local pass = image._view_pass
  if map then
    local i = map[cell_id]
    local c = i and nb.cells[i]
    if c and c.id == cell_id then return i end
    if pass and nb._cell_index_pass == pass then return nil end
  end
  map = {}
  for i, c in ipairs(nb.cells) do
    local id = c.id
    if id ~= nil and map[id] == nil then map[id] = i end
  end
  nb._cell_index, nb._cell_index_pass = map, pass
  return map[cell_id]
end
M._cell_index = cell_index

-- The windows of the current tab page that show `buf`, each with its first
-- and last line and its height. While Image.sync_view asks the views (one
-- pass: nothing scrolls or resizes meanwhile) they are found once for a
-- notebook, not once for every image; at any other time, on each call.
local win_cache = {}
local function wins_of(buf)
  local pass = image._view_pass
  if pass then
    if win_cache.pass ~= pass then win_cache = { pass = pass } end
    local hit = win_cache[buf]
    if hit ~= nil then return hit or nil end
  end
  local list
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == buf then
      list = list or {}
      list[#list + 1] = { w = w, top = vim.fn.line("w0", w), bot = vim.fn.line("w$", w), h = vim.api.nvim_win_get_height(w) }
    end
  end
  if pass then win_cache[buf] = list or false end
  return list
end

-- Are the image rows of `cell_id` on screen in a window of the current tab
-- page? With `key`, the rows of that image; without it, those of every image
-- of the cell. They are virt_lines hanging under the cell's last source line
-- (a blank spacer row, the bottom border and a gap row first, after the
-- messages of the line's diagnostics if they show as rows, then the images
-- a blank row apart; in a markdown cell the images directly), so they can
-- show while that line is in view and has room below it for them, or right
-- after it scrolled off the top (then the top filler, topfill > 0, holds the
-- end of them). An image that is not at the start of the lines (a gif after a
-- plot) can hang below the window while the anchor line shows; the offsets
-- recorded where the lines were built
-- (note_image_spans) tell. Without a record, or when the window's geometry
-- cannot be told, the image counts as on screen. With `markdown`, a cell open
-- in the boxed editor shows none: the editor draws no markdown images.
-- Called on every gif frame tick, so it stays cheap: windows first, the cell
-- ranges are cached per changedtick, and the geometry is asked only for a
-- cell whose anchor line is in view.
function M.output_on_screen(nb, cell_id, markdown, key)
  local buf = nb.buf
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  local wins = wins_of(buf)
  if not wins then return false end
  local idx = cell_index(nb, cell_id)
  if not idx then return false end
  local CellMode = require("jupynvim.notebook.cellmode")
  -- the same test do_render uses to draw a cell as the boxed editor
  if markdown and not CellMode.is_command(buf) and CellMode.selected_idx(buf) == idx then
    return false
  end
  local r = CellMode.ranges(buf)[idx]
  if not r then return false end
  local anchor = math.max(r.stop, r.start + 1)  -- 1-based last source line
  local cell_spans = nb.image_spans and nb.image_spans[cell_id]
  local span = cell_spans and ((key and cell_spans.keys[key]) or (not key and cell_spans))
  -- other plugins' virtual lines on the anchor line (diagnostics, git blame
  -- blocks) are drawn in the order the marks come in a listing: those before
  -- our mark push our rows down by their count, those after it only add to
  -- what the cell's last lines need. Listed only for a cell whose anchor is
  -- in a window or just above it (the others are off screen whatever they are).
  local before, after
  local function others()
    if before == nil then before, after = other_rows(buf, anchor, nb.border_ns, cell_spans.mark, cell_spans.lead) end
  end
  for _, wi in ipairs(wins) do
    local w, top, bot = wi.w, wi.top, wi.bot
    if anchor >= top and anchor <= bot then
      if not span then return true end
      others()
      local left = rows_below(w, anchor)
      if left == nil or span.off + before < left then return true end
    elseif anchor == top - 1 then
      local tf = vim.api.nvim_win_call(w, function() return vim.fn.winsaveview().topfill end)
      if tf > 0 then
        if not span then return true end
        others()
        if span_in_topfill(buf, top, tf, span, before, after) then return true end
      end
    end
  end
  return false
end

-- A markdown image's key holds only its cell id, which every copy of a
-- notebook shares, so its probe asks every open notebook: the image is on
-- screen when any notebook that holds the cell shows it.
function M.md_image_on_screen(cell_id, key)
  for _, onb in pairs(Notebook.all()) do
    if M.output_on_screen(onb, cell_id, true, key) then return true end
  end
  return false
end

-- Is the anchor line of this cell within a window height of the lines a window
-- of the current tab page shows? An image there is prepared before it is
-- scrolled to, so it is up when it arrives. Counted in buffer lines, not
-- screen rows: Neovim scrolls by lines, and one CTRL-E or wheel step onto the
-- line below an anchor shows the end of the anchor's virtual lines at once
-- (the filler at the top is held to the window height), so an image a few
-- lines away can show after one step however many rows lie before it.
-- Returns that, and how many lines the anchor is from the lines of the
-- nearest such window (0 among them; nil when no window shows the notebook).
local function anchor_near(nb, cell_id, markdown)
  local buf = nb.buf
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  local idx = cell_index(nb, cell_id)
  if not idx then return false end
  local CellMode = require("jupynvim.notebook.cellmode")
  if markdown and not CellMode.is_command(buf) and CellMode.selected_idx(buf) == idx then return false end
  local r = CellMode.ranges(buf)[idx]
  if not r then return false end
  local anchor = math.max(r.stop, r.start + 1)
  local near, dist = false, nil
  for _, wi in ipairs(wins_of(buf) or {}) do
    local d = (anchor < wi.top and wi.top - anchor) or (anchor > wi.bot and anchor - wi.bot) or 0
    if d <= wi.h then near = true end
    if not dist or d < dist then dist = d end
  end
  return near, dist
end

-- Where an image's rows are against the window: "visible" (some row shows),
-- "near" (within a window height of the shown lines) or "far", and how many
-- lines its anchor is from the shown lines. The image module prepares the
-- first two, the nearest first, and keeps the terminal's storage by the
-- third, the farthest going first (Image.sync_view).
function M.output_view(nb, cell_id, markdown, key)
  -- (a hidden output's pictures are far wherever its cell is: place_images marks them, Image.hide, and this holds
  -- in the views asked before it does)
  if not markdown then
    local idx = cell_index(nb, cell_id)
    local c = idx and nb.cells[idx]
    if c and c._output_hidden then return "far" end
  end
  if M.output_on_screen(nb, cell_id, markdown, key) then return "visible", 0 end
  local near, dist = anchor_near(nb, cell_id, markdown)
  return near and "near" or "far", dist
end

-- The cells of the notebooks in the windows of this tab page whose images could show or be near: every cell whose
-- anchor line is within a window height of the lines a window shows (anchor_near's rule; output_on_screen needs the
-- anchor in view or just above it, which is inside it). Image.sync_view asks the views of these cells' images only
-- (group "notebook", the cell id: an output's and a markdown image's alike) and takes the others as far. The anchors
-- grow with the cell's index (the cells are the buffer's regions in order), so each window costs a binary search and
-- the cells it shows or nears, not the notebook.
local function cells_near()
  local near = {}
  local CellMode = require("jupynvim.notebook.cellmode")
  for _, nb in pairs(Notebook.all()) do
    local buf = nb.buf
    local wins = vim.api.nvim_buf_is_valid(buf) and wins_of(buf) or nil
    if wins then
      local ranges = CellMode.ranges(buf)
      for _, wi in ipairs(wins) do
        local lo, hi = wi.top - wi.h, wi.bot + wi.h
        local a, b = 1, #ranges + 1
        while a < b do
          local m = math.floor((a + b) / 2)
          local r = ranges[m]
          if math.max(r.stop, r.start + 1) < lo then a = m + 1 else b = m end
        end
        for i = a, #ranges do
          local r = ranges[i]
          if math.max(r.stop, r.start + 1) > hi then break end
          local c = nb.cells[i]
          if c and c.id ~= nil then near[c.id] = true end
        end
      end
    end
  end
  return near
end
M._cells_near = cells_near
image.set_view_group("notebook", cells_near)

-- A markdown image's view: the best of every open notebook that holds the cell.
function M.md_image_view(cell_id, key)
  local best, dist = "far", nil
  for _, onb in pairs(Notebook.all()) do
    local v, d = M.output_view(onb, cell_id, true, key)
    if v == "visible" then return v, 0 end
    if v == "near" and best ~= "near" then
      best, dist = v, d
    elseif v == best and d and (not dist or d < dist) then
      dist = d
    end
  end
  return best, dist
end

-- The images of a cell's outputs that are gone (a re-run with fewer plots, a
-- clear) are freed, with the hooks of their keys; with the kitty renderer
-- each image is placed directly once it is in the terminal, at its own box
-- (the picture is drawn 1:1 on a canvas of cols x rows cells) over the blank
-- rows reserved for it (the placeholder renderer needs nothing here: its rows
-- are text, see build_image_virt_lines).
function M.place_images(nb, cell, range, win, gut)
  nb.image_ids = nb.image_ids or {}
  local imgs = image_outputs(nb, cell)
  local keep = {}
  for _, img in ipairs(imgs) do keep[img.key] = true end
  -- The pictures of a hidden output (<leader>nO) stay, in the registry and
  -- in the terminal, as far pictures: no row shows them, an animation among
  -- them stops, and the memory budget evicts them among the first; showing
  -- the output again asks for them (render's request clears the mark) and
  -- their placeholders draw them with nothing sent, unless they were evicted
  -- meanwhile. Not with the kitty renderer, whose placement is made once at
  -- a screen position and would stay on the screen: they go there, as before.
  if cell._output_hidden and image.renderer() ~= "kitty" then
    local hidden = {}
    for _, img in ipairs(image_outputs(nb, cell, true)) do
      keep[img.key] = true
      hidden[#hidden + 1] = img.key
    end
    image.hide(hidden)
  end
  -- A run clears its cell's outputs as it starts and the kernel gives the new
  -- ones as it makes them: a frame drawn in between found the pictures of the
  -- old outputs gone, deleted them from the terminal and gave their ids back,
  -- so a run that showed the same picture again sent it again, and a new
  -- picture could take the id of the one it replaced. Until the run ends they
  -- stay, as far pictures, as a hidden output's do: an output that shows one
  -- of them again draws it with nothing sent, one that shows another picture
  -- replaces it under a new id, and the first frame after the run's end frees
  -- what no output took. Not with the kitty renderer (as above).
  local st = nb.cell_state and nb.cell_state[cell.id]
  if st and st.exec_state == "busy" and type(st.cleared) == "table" and #st.cleared > 0
      and image.renderer() ~= "kitty" then
    local held = {}
    for _, img in ipairs(image_outputs(nb, setmetatable({ outputs = st.cleared, _output_hidden = false },
        { __index = cell }), true)) do
      if not keep[img.key] then
        keep[img.key] = true
        held[#held + 1] = img.key
      end
    end
    image.hide(held)
  end
  for _, key in ipairs(image.clear_outputs_for_cell(image.output_owner(nb.buf, cell.id), keep)) do
    nb.image_ids[key] = nil
    if nb.image_hooks then nb.image_hooks[key] = nil end
  end
  if #imgs == 0 then return end
  local cfg = require("jupynvim").config or {}
  if (cfg.image_renderer or "placeholder") ~= "kitty" then return end
  local cell_id = cell.id
  for _, img in ipairs(imgs) do
    local id = image.image_id_of(img.key)
    if id then
      nb.image_ids[img.key] = id
      vim.schedule(function()
        -- (the notebook may be gone by now)
        if not vim.api.nvim_buf_is_valid(nb.buf) then return end
        if not win or not vim.api.nvim_win_is_valid(win) then
          win = vim.fn.bufwinid(nb.buf)
        end
        if not win or win == -1 then return end
        -- The anchor line (the cell's last source line) and the span are
        -- both read now, not when the render asked: a line typed into the
        -- cell, or a render, since then has moved them, and a placed image
        -- stays where it was put. No range or no span (no image rows) means
        -- nothing to place.
        local idx = cell_index(nb, cell_id)
        local r = idx and require("jupynvim.notebook.cellmode").ranges(nb.buf)[idx]
        if not r then return end
        local anchor_lnum = math.min(math.max(r.stop, r.start + 1), vim.api.nvim_buf_line_count(nb.buf))
        local box = image.box(img.key)
        local spans = nb.image_spans and nb.image_spans[cell_id]
        local sp = spans and spans.keys[img.key]
        if not (box and sp) then return end
        local pos = vim.fn.screenpos(win, anchor_lnum, 1)
        if pos and pos.row and pos.row > 0 then
          -- the image's first row: after the anchor line's own rows (a line
          -- that wraps counts all its rows), the lines other extmarks draw
          -- before ours, and its offset under the line (note_image_spans)
          local ok, th = pcall(vim.api.nvim_win_text_height, win, { start_row = anchor_lnum - 1, end_row = anchor_lnum - 1 })
          local text_rows = (ok and type(th) == "table" and th.all) and math.max(th.all - (th.fill or 0), 1) or 1
          local before = other_rows(nb.buf, anchor_lnum, nb.border_ns, spans.mark, spans.lead)
          local img_row = pos.row + text_rows + before + sp.off
          local img_col = (gut or 7) + 3
          image.place_at_screen_row(img.key, img_row, img_col, box.rows, box.cols)
        end
      end)
    end
  end
end

-- The owners of the conceal marks (markdiff.lua): NUL "s" and the id of the cell after the separator, NUL "o" and
-- the id of the cell whose output marker line it hides (the NUL keeps them apart from every cell's own marks).
local function clear_separators(nb, ranges)
  local buf = nb.buf
  local total = vim.api.nvim_buf_line_count(buf)
  for i = 1, #ranges - 1 do
    local sep_line = ranges[i].out_stop or ranges[i].stop
    if sep_line < total then
      local line_text = vim.api.nvim_buf_get_lines(buf, sep_line, sep_line + 1, false)[1] or ""
      local after = nb.cells[i + 1]
      MD.put_strict(nb, "\0s" .. (after and after.id or ("#" .. (i + 1))), sep_line, 0, {
        end_col = #line_text,
        conceal = "",
        priority = 200,
      })
    end
  end
  -- conceal every OUT_SEP marker line as well
  for i, r in ipairs(ranges) do
    if r.out_sep and r.out_sep < total then
      local t = vim.api.nvim_buf_get_lines(buf, r.out_sep, r.out_sep + 1, false)[1] or ""
      local cell = nb.cells[i]
      MD.put(nb, "\0o" .. (cell and cell.id or ("#" .. i)), r.out_sep, 0, {
        end_col = #t,
        conceal = "",
        priority = 200,
      })
    end
  end
end

-- ── The right border ─────────────────────────────────────────────────────
-- The border in the window's last column of a source row is drawn when
-- Neovim draws the row, by a decoration provider: one ephemeral right_align
-- mark per screen row that shows it, at a byte column of that row, skipped
-- on a row where the last column holds text (a line that fills its row
-- exactly, a dot or a wide character that lands there, an inline hint), so
-- the border never covers a character. It is decided at draw time, so it
-- needs no render when a hint arrives, the view scrolls or a line is typed.
-- The marks of the view are read at the first row a redraw draws and not in
-- on_win: vim.lsp.inlay_hint sets its hints in its own on_win, and when that
-- module loaded after this one that runs after ours.
-- Never eol_right_align: with exactly one free column it draws nothing, and
-- it hides another plugin's end-of-line text. Conceal changes what a row's last
-- cell shows, never where the row ends: see rborder_conceal.lua.
-- nb._rborder[cell.id] is the border's highlight for each boxed cell, set by
-- render_cell; the border cell's glyph is the box's vertical edge.
-- A page is drawn again on every keystroke and only one line changed, so what a
-- line came to is kept: see rb_memo. New text, which a scroll brings, takes a
-- row at a time: see rb_lane. And text no redraw has asked for yet is walked
-- ahead of it, in idle time, nearest the view first: see rb_warm_note.
local RB_CHAR = box_chars(false).v
local BF = require("jupynvim.notebook.rborder_float")
local BC = require("jupynvim.notebook.rborder_conceal")
BF.char = RB_CHAR
M._rborder_ns = vim.api.nvim_create_namespace("jupynvim.notebook.rborder")
M._rborder_walks = 0    -- lines walked so far, which a test reads
local rb_ctx = {}       -- win -> the context of the redraw in progress
local rb_warned = false
local find, sub, byte = string.find, string.sub, string.byte

-- The highlight a cell's right border is drawn in, or nil: the cell has none
-- (a markdown cell that is not being edited) or is not in the notebook.
function M.right_border_hl(nb, idx)
  local cell = nb.cells[idx]
  if not (nb._rborder and cell) then return nil end
  return nb._rborder[cell.id]
end

-- 'breakat' as a set of bytes, a pattern for the last place a row can break
-- (it captures the position behind a break character with a character that is
-- none behind it) and whether its bytes are all ASCII. Rebuilt only when the
-- option changes.
local rb_brk_src, rb_brk, rb_brk_last, rb_brk_ascii, rb_brk_fill
local function rb_breakat(s)
  if s ~= rb_brk_src then
    rb_brk_src, rb_brk, rb_brk_ascii = s, {}, true
    rb_brk_fill = s:match("[!-~]")
    local class = {}
    for i = 1, #s do
      local b = s:byte(i)
      rb_brk[b] = true
      rb_brk_ascii = rb_brk_ascii and b < 128
      class[i] = (s:sub(i, i):find("%w") and "" or "%") .. s:sub(i, i)
    end
    class = table.concat(class)
    rb_brk_last = #s > 0 and "^.*[" .. class .. "]()[^" .. class .. "]" or nil
  end
  return rb_brk, rb_brk_last, rb_brk_ascii, rb_brk_fill
end

-- 'listchars' as the characters Neovim draws (set_chars_option): the name of each item and its
-- characters ("tab" and "leadtab" three at most, "multispace" and "leadmultispace" any number),
-- by the string. Only a window with 'list' on asks.
local rb_lcs_cache = {}
local function rb_listchars(s)
  local lcs = rb_lcs_cache[s]
  if lcs then return lcs end
  lcs = {}
  for item in s:gmatch("[^,]+") do
    local name, value = item:match("^(%a+):(.*)$")
    if name then
      local chars = vim.fn.split(value, "\\zs")
      if name == "tab" or name == "leadtab" then
        lcs[name .. "1"], lcs[name .. "2"], lcs[name .. "3"] = chars[1], chars[2], chars[3]
      elseif name == "multispace" or name == "leadmultispace" then
        if #chars > 0 then lcs[name] = chars end
      else
        lcs[name] = chars[1]
      end
    end
  end
  if vim.tbl_count(rb_lcs_cache) > 64 then rb_lcs_cache = {} end
  rb_lcs_cache[s] = lcs
  return lcs
end

-- 'vartabstop' as the list of its widths, by the string.
local rb_vts_cache = {}
local function rb_vts(s)
  local vts = rb_vts_cache[s]
  if vts == nil then
    vts = {}
    for n in s:gmatch("%d+") do vts[#vts + 1] = tonumber(n) end
    if #vts == 0 or vts[1] == 0 then vts = false end
    if vim.tbl_count(rb_vts_cache) > 16 then rb_vts_cache = {} end
    rb_vts_cache[s] = vts
  end
  return vts or nil
end

-- The cells a tab takes in virtual text at text-area column `col`: draw_virt_text_item() in
-- drawline.c takes tabstop_padding() of the buffer's 'tabstop' and 'vartabstop' (indent.c)
-- at the column it draws in, v0.12.6 and v0.11.5 alike. That is the column of the row
-- itself, its head included, which is why a tab in end-of-line text is no count of cells.
local function rb_tab_pad(ctx, col)
  local vts = ctx.vts
  if not vts then return ctx.tabstop - col % ctx.tabstop end
  local tabcol = 0
  for _, step in ipairs(vts) do
    tabcol = tabcol + step
    if tabcol > col then return tabcol - col end
  end
  local last = vts[#vts]
  return last - (col - tabcol) % last
end

-- Whether 'list' draws the plain blank at byte i of line t (a blank of one byte, no mark joined to
-- it) as something else, which is text, not a blank. Neovim's rule, ported from win_line() in
-- drawline.c as of v0.12.6 and v0.11.5 (the same in both for a blank; 0.12 adds "leadtab"):
-- trailcol is the start of the line's trailing blanks and leadcol the cell after its first
-- non-blank, each only when an item of 'listchars' asks for it (a line of blanks only has all
-- of them trailing); a blank in a run of two or more takes the next "multispace" (or
-- "leadmultispace") character; ptr is already past the character, so the position compared
-- is its byte index. st is the walk's memory for the line: leadcol, trailcol, and the run
-- the last blank was in.
local RB_NO_TRAIL = math.huge
local function rb_lcs_blank(t, lcs, i, st)
  local L, T = st.L, st.T
  if not L then
    L, T = 0, RB_NO_TRAIL
    if lcs.trail then
      local e = #t
      while e > 0 do
        local c = byte(t, e)
        if c ~= 32 and c ~= 9 then break end
        e = e - 1
      end
      T = e
    end
    if lcs.lead or lcs.leadmultispace or lcs.leadtab1 then
      local s = 0
      while true do
        local c = byte(t, s + 1)
        if c ~= 32 and c ~= 9 then break end
        s = s + 1
      end
      if byte(t, s + 1) then L = s + 1 end
    end
    st.L, st.T = L, T
  end
  local prev_sp = i > 1 and byte(t, i - 1) == 32
  local ms = prev_sp or byte(t, i + 1) == 32
  local k = 0
  if ms then
    if prev_sp and st.i == i - 1 then
      k = st.k + 1
    else
      local j = i - 1
      while j >= 1 and byte(t, j) == 32 do j = j - 1 end
      k = i - 1 - j
    end
  end
  st.i, st.k = i, k
  local ch = " "
  if (lcs.space or (ms and lcs.multispace)) and i >= L and i <= T then
    if ms and lcs.multispace then ch = lcs.multispace[k % #lcs.multispace + 1] else ch = lcs.space end
  end
  if ch == " " and ((T ~= RB_NO_TRAIL and i > T) or (L ~= 0 and i < L)) then
    if L ~= 0 and ms and i < L and lcs.leadmultispace then
      ch = lcs.leadmultispace[k % #lcs.leadmultispace + 1]
    elseif i > T and lcs.trail then
      ch = lcs.trail
    elseif i < L and lcs.lead then
      ch = lcs.lead
    elseif L ~= 0 and lcs.space then
      ch = lcs.space
    end
  end
  return ch ~= " "
end

-- Whether cell `idx` (from 0) of a tab `n` cells wide is drawn as something but a blank by 'list'
-- (v0.12.6 and v0.11.5 alike): the first cell takes the first character of "tab", the last the third
-- if there is one, the others the second; a tab of one cell the third, else the first. With no
-- "tab" a tab is ^I, text. `lead` is the leading blank case of "leadtab" (0.12).
local function rb_tab_cell(lcs, n, idx, lead)
  local t1, t2, t3 = lcs.tab1, lcs.tab2, lcs.tab3
  if lead and lcs.leadtab1 then t1, t2, t3 = lcs.leadtab1, lcs.leadtab2, lcs.leadtab3 end
  if not t1 then return true end
  local ch
  if n == 1 then ch = t3 or t1
  elseif idx == 0 then ch = t1
  elseif idx == n - 1 then ch = t3 or t2
  else ch = t2 end
  return ch ~= " "
end

-- What is kept from one redraw to the next, per layout: a line's marks by its
-- text (cols), what characters measure (widths, cells, steps: see rb_chars,
-- rb_cells and rb_step) and what a continuation row starts with (heads: see
-- rb_line_head). A layout is everything the walk reads, directly or through
-- Neovim's columns, so a line is only taken from here where nothing it was
-- walked with has moved: a change of any of them is another layout. A line with
-- inline or end-of-line text is kept by its text and those marks together (see
-- rb_hints). The cursor and the view are none of it: a smooth scroll's first row
-- does not come here at all (M._rborder_cols). Lines are let go past RB_MEMO_SIZE,
-- a few pages many times over, layouts past RB_MEMO_LAYOUTS (dragging a window's
-- edge makes many).
local RB_WIN_OPTS = { "breakindent", "breakindentopt", "linebreak", "list", "listchars", "showbreak" }
local RB_BUF_OPTS = { "tabstop", "vartabstop" }
local RB_OPTS = { "ambiwidth", "arabicshape", "cpoptions", "display", "emoji", "isprint", "termbidi" }
local RB_MEMO_SIZE = 2 * 1024 * 1024
local RB_MEMO_LAYOUTS = 8
-- a line over this is never kept: a few of them on one page would clear the memo
-- on every redraw, and one line that long is walked from the view's rows only
local RB_MEMO_LINE = RB_MEMO_SIZE / 16
local rb_memos, rb_memo_layouts, rb_memo_size = {}, 0, 0
local rb_memo_added, rb_memo_clears = 0, 0   -- bytes remembered and times the memo was cleared, which a warm-up pass reads
local rb_memo_made = 0                       -- memos made: each one's id, by which a warm-up pass names it

-- The memo as a fresh start has it, which a test uses to measure from nothing.
function M._rborder_forget()
  rb_memos, rb_memo_layouts, rb_memo_size = {}, 0, 0
end

local function rb_memo(key, listpat)
  local memo = rb_memos[key]
  if not memo then
    if rb_memo_layouts >= RB_MEMO_LAYOUTS then
      rb_memos, rb_memo_layouts, rb_memo_size = {}, 0, 0
      rb_memo_clears = rb_memo_clears + 1
    end
    local ok, pat = pcall(vim.regex, listpat)
    rb_memo_made = rb_memo_made + 1
    memo = { id = rb_memo_made, cols = {}, widths = {}, cells = {}, steps = {}, heads = {},
      listpat = listpat ~= "" and ok and pat or nil }
    rb_memos[key], rb_memo_layouts = memo, rb_memo_layouts + 1
  end
  return memo
end

-- The key a line has in memo.cols: its length, its text and then the name of its marks (rb_hints). A line
-- that holds NULs can spell out another line's text and the name of that line's marks, so the length comes
-- first: no key is a prefix-and-rest of another with a different length. Every reader and writer of
-- memo.cols (`_rborder_cols`, the warm-up through it, the tests) makes it here.
local function rb_key(t, sig)
  return #t .. "\0" .. t .. (sig or "")
end
M._rborder_key = rb_key

-- The cell ranges of a buffer, as the border asks for them in every redraw. CellMode.ranges reads every line after
-- each edit, and a key typed in a line changes that one line: a notebook of 5,000 lines would pay a scan a key. The
-- ranges are kept while the edits since the last scan (nvim_buf_attach: each edit's rows) left the line count and
-- every separator line as they were: no row changed is one that was a separator (the scan's `seps`) or became
-- one. Any other edit is a scan.
local rb_rng = {}     -- buf -> { tick, ranges, seps (row -> true), bad (an edit that can move a range),
                      --         moved (how many edits put lines in or took lines out: on_win reads it) }
local function rb_rng_edit(c, buf, first, last, new_last)
  if last ~= new_last or new_last - first > 200 then
    c.bad = true
    return
  end
  local seps = c.seps
  local rows = new_last > first and vim.api.nvim_buf_get_lines(buf, first, new_last, false) or {}
  for i = 0, new_last - first - 1 do
    local t = rows[i + 1]
    if seps[first + i] or t == Notebook.CELL_SEP or t == Notebook.OUT_SEP then
      c.bad = true
      return
    end
  end
end
local function rb_ranges(buf)
  local CellMode = require("jupynvim.notebook.cellmode")
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = rb_rng[buf]
  if c and (c.tick == tick or not c.bad) then
    c.tick = tick
    return c.ranges
  end
  local ranges = CellMode.ranges(buf)
  if c then
    -- scanned again: the separators' rows are read anew
    c.tick, c.ranges, c.bad = tick, ranges, false
  else
    c = { tick = tick, ranges = ranges, bad = false }
    rb_rng[buf] = c
    local ok = pcall(vim.api.nvim_buf_attach, buf, false, {
      on_lines = function(_, b, _, first, last, new_last)
        local k = rb_rng[b]
        if not k then return true end
        if last ~= new_last then k.moved = (k.moved or 0) + 1 end
        if not k.bad then rb_rng_edit(k, b, first, last, new_last) end
      end,
      on_reload = function() local k = rb_rng[buf] if k then k.bad = true end end,
      on_detach = function() rb_rng[buf] = nil end,
    })
    if not ok then
      rb_rng[buf] = nil
      return ranges
    end
  end
  local seps = {}
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l == Notebook.CELL_SEP or l == Notebook.OUT_SEP then seps[i - 1] = true end
  end
  c.seps = seps
  return ranges
end

-- The name of 'setcellwidths()' in the layout key. The table is read once per redraw cycle (on_start bumps
-- `rb_cycle`, on_end ends it): the calls of a cycle share it, and a call outside one (the warm-up's, a test's)
-- reads it. What was read is compared with the last table element by element, and the key string is
-- rebuilt only on a difference.
local rb_cycle, rb_in_cycle, rb_cw_cycle = 0, false, -1
local rb_cw_list, rb_cw_key = {}, ""
local function rb_cellwidths()
  if rb_in_cycle and rb_cw_cycle == rb_cycle then return rb_cw_key end
  local list = vim.fn.getcellwidths()
  local same = #list == #rb_cw_list
  if same then
    for i = 1, #list do
      local a, b = list[i], rb_cw_list[i]
      if a[1] ~= b[1] or a[2] ~= b[2] or a[3] ~= b[3] then
        same = false
        break
      end
    end
  end
  if not same then
    local parts = {}
    for i = 1, #list do
      local e = list[i]
      parts[i] = e[1] .. "," .. e[2] .. "," .. e[3]
    end
    rb_cw_list, rb_cw_key = list, table.concat(parts, ";")
  end
  if rb_in_cycle then rb_cw_cycle = rb_cycle end
  return rb_cw_key
end

local function rb_remember(memo, key, cols)
  if #key > RB_MEMO_LINE then return end
  rb_memo_size = rb_memo_size + #key + 128
  rb_memo_added = rb_memo_added + #key + 128
  if rb_memo_size > RB_MEMO_SIZE then
    for _, m in pairs(rb_memos) do m.cols = {} end
    rb_memo_size = #key + 128
    rb_memo_clears = rb_memo_clears + 1
  end
  memo.cols[key] = cols
end

-- The virtual text of rows top to bot, by row: inline text moves what follows it,
-- end-of-line text can reach the last cell, any other can share it. See rb_hints.
local RB_MARK_ROWS = 4   -- rows of a redraw that read their own marks before the page is read (_rborder_cols)
local function rb_read_marks(buf, top, bot)
  local marks = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { top, 0 }, { bot, -1 },
    { details = true, type = "virt_text" })) do
    if not m[4].invalid then
      local of_row = marks[m[2]]
      if of_row then of_row[#of_row + 1] = m else marks[m[2]] = { m } end
    end
  end
  return marks
end

-- What one redraw of `win` (showing `buf`, rows top..bot) needs for every
-- line: the text width Neovim wraps at, the view, the options that lay a row
-- out, the marks of the rows (with `later` they are read when the first row
-- asks: from on_win that is after every provider's on_win) and the cell ranges.
-- The text width is the window less the statuscolumn: textoff is what Neovim wraps at,
-- and a value below GUTTER is the transient bare number width the frame
-- convention warns about: it is taken as GUTTER, the width the statuscolumn has once evaluated,
-- and `transient` says so (see _rborder_cols). ts is nil when a tab's width is not one
-- tabstop rule ('list' without "tab", 'vartabstop'): see rb_rows. lcs is 'listchars' parsed
-- (rb_listchars) when 'list' is on, lcs_blank the same when it changes some plain blank
-- (rb_lcs_blank); list_eol and list_extends are what 'list' draws where there is no text
-- otherwise: a cell behind the line's last one (its cells: 0 or 1), the window's edge.
-- exact, which a test sets, makes the walk go a character at a time.
function M._rborder_ctx(win, buf, top, bot, later)
  local CellMode = require("jupynvim.notebook.cellmode")
  -- (winsaveview reads the current window: the one a redraw draws, usually, which needs no switch)
  local v = win == vim.api.nvim_get_current_win() and vim.fn.winsaveview() or vim.api.nvim_win_call(win, vim.fn.winsaveview)
  local get = vim.api.nvim_get_option_value
  local wo, bo, go = { win = win }, { buf = buf }, {}
  -- each option is read once: the ones the key names too are kept
  local list = get("list", wo)
  local lcs_s, lbr, sbr_s = get("listchars", wo), get("linebreak", wo), get("showbreak", wo)
  local lcs = list and rb_listchars(lcs_s) or nil
  -- a tab is a plain number of cells ('tabstop') unless 'vartabstop' is set, or 'list' shows it as ^I
  -- (no "tab" in 'listchars') or by a "leadtab", whose leading blanks the walk does not tell apart
  local vts_s = get("vartabstop", bo)
  local plain_tabs = vts_s == "" and (not lcs or (lcs.tab1 ~= nil and lcs.leadtab1 == nil))
  local tabstop = get("tabstop", bo)
  local info = vim.fn.getwininfo(win)[1]
  local textoff = info.textoff
  -- a width below GUTTER is the bare number width Neovim reports right after the statuscolumn was invalidated (a
  -- redraw!, and CellMode's layout and WinEnter handlers, which redraw it on a split, :only or a return to the window)
  -- and before it is evaluated again, which a redraw does while drawing its first line: what Neovim's own column
  -- functions answer meanwhile is for a text width that is not the one drawn
  local transient = textoff < CellMode.GUTTER
  if transient then textoff = CellMode.GUTTER end
  local W = vim.api.nvim_win_get_width(win) - textoff
  -- the rows of text: nvim_win_get_height counts a winbar's row too
  local H = info.height
  local breakat = get("breakat", go)
  local brk, brk_last, brk_ascii, brk_fill = rb_breakat(breakat)
  -- an empty local value is the global one to Neovim
  local listpat = get("formatlistpat", bo)
  if listpat == "" then listpat = get("formatlistpat", { scope = "global" }) end
  local key = { W, H, textoff, breakat, listpat, rb_cellwidths() }
  local kept = { list = list, listchars = lcs_s, linebreak = lbr, showbreak = sbr_s, tabstop = tabstop, vartabstop = vts_s }
  for _, name in ipairs(RB_WIN_OPTS) do
    local v = kept[name]
    if v == nil then v = get(name, wo) end
    key[#key + 1] = tostring(v)
  end
  for _, name in ipairs(RB_BUF_OPTS) do
    local v = kept[name]
    if v == nil then v = get(name, bo) end
    key[#key + 1] = tostring(v)
  end
  for _, name in ipairs(RB_OPTS) do key[#key + 1] = tostring(get(name, go)) end
  local memo = rb_memo(table.concat(key, "\0"), listpat)
  return {
    W = W,
    H = H,
    -- see above: while it lasts a line is read from the memo of the layout it really has, or left for the redraw
    -- (`repaint`) that follows, as are the floats (BF.active)
    transient = transient,
    top = top, bot = bot,
    skip = v.skipcol or 0, left = v.leftcol or 0, topfill = v.topfill or 0,
    width = vim.api.nvim_win_get_width(win),
    wrap = get("wrap", wo),
    lbr = lbr,
    list = list,
    lcs = lcs,
    -- the items of 'listchars' that change a plain blank: the walk asks rb_lcs_blank for each blank
    lcs_blank = lcs and (lcs.space or lcs.multispace or lcs.lead or lcs.leadmultispace or lcs.trail) and lcs or nil,
    list_eol = lcs and lcs.eol and 1 or 0,
    list_extends = lcs ~= nil and lcs.extends ~= nil,
    ts = plain_tabs and tabstop or nil,
    -- the tab stops of virtual text, which 'list' does not change (rb_tab_pad)
    tabstop = tabstop, vts = vts_s ~= "" and rb_vts(vts_s) or nil,
    -- 'list' with no "tab": a tab is ^I, two cells of text like any control character
    tab_ctl = lcs ~= nil and lcs.tab1 == nil and lcs.leadtab1 == nil and vts_s == "",
    sbr = vim.fn.strchars(sbr_s),
    brk = brk, brk_last = brk_last, brk_ascii = brk_ascii,
    -- what rb_asked_head pads with: nil under 'linebreak' when 'breakat' has no printable character
    head_fill = (not lbr) and "x" or brk_fill,
    memo = memo,
    listpat = memo.listpat,
    conceal = BC.ctx(win, buf, top, bot),
    marks = not later and rb_read_marks(buf, top, bot) or nil,
    ranges = rb_ranges(buf),
    nb = Notebook.get(buf),
  }
end

-- All that a line that stays in its row asks of its marks, with nothing built: a page is
-- drawn on every keystroke, and most lines with marks are such lines. The cells of
-- its inline text and whether it has other text than inline (end-of-line text, or any text
-- that can share the last cell).
local function rb_marks_size(marks)
  local cells, other = 0, false
  for _, m in ipairs(marks) do
    local d = m[4]
    if d.virt_text_pos == "inline" then
      for _, chunk in ipairs(d.virt_text) do cells = cells + vim.api.nvim_strwidth(chunk[1]) end
    else
      other = true
    end
  end
  return cells, other
end

-- The order Neovim draws the text of a line at its end in: by priority, an overlay after the other
-- text of its priority (probed on both versions), then by id; a later text is over an earlier one.
local function rb_item_order(a, b)
  if a.priority ~= b.priority then return a.priority < b.priority end
  local a_over, b_over = a.kind == "overlay", b.kind == "overlay"
  if a_over ~= b_over then return b_over end
  return a.id < b.id
end

-- A highlight as one string, to name it in a memo key.
local function rb_hl_key(hl)
  if type(hl) == "table" then return table.concat(hl, "+") end
  return hl and tostring(hl) or ""
end

-- What the marks of a line (rb_read_marks) come to. The inline text, nil when it has
-- none: { [0-based byte column] = its cells, cells = all of its cells, at = the bytes
-- it stands before, in order and from 1, text = { [0-based byte column] = what it
-- says }, chunks = { [0-based byte column] = its chunks, to read the highlight of a cell },
-- priority = { [0-based byte column] = the highest of its marks } }; a mark
-- at #line is text after the last character. The end-of-line text, nil when it has
-- none: a list of { cells, text, chunks, priority, at = the place among the end-of-line
-- marks, id, tab = whether it holds a tab }. The rest, nil when there is none: the text that
-- can share the row's last cell with the line, in the order Neovim draws it (priority, then
-- id): { kind = "right_align", "eol_right_align", "overlay" or "win_col", at = its byte column,
-- priority, id, cells, text, chunks, win_col, repeat }. Of those a "win_col" text that
-- ends before the last cell (`W`, the text width), and an "overlay" that cannot reach it from
-- a byte `bound` cells in or less, are left out, since they change nothing. And what
-- names all of it in the memo, behind the line's text, nil when it has none.
local function rb_hints(marks, W, bound)
  local hints, eol, others
  local sig = {}
  for _, m in ipairs(marks) do
    local d = m[4]
    local kind = d.virt_text_pos
    local w, text, hl = 0, "", ""
    for _, chunk in ipairs(d.virt_text) do
      w = w + vim.api.nvim_strwidth(chunk[1])
      text = text .. chunk[1]
      hl = hl .. rb_hl_key(chunk[2]) .. "\1"
    end
    local priority = d.priority or 4096
    -- text drawn with hl_mode "replace" (the default) takes its own colors over the window's, not the cursor line's
    local replace = d.hl_mode ~= "combine" and d.hl_mode ~= "blend"
    if kind == "eol" then
      eol = eol or {}
      eol[#eol + 1] = { kind = "eol", cells = w, text = text, chunks = d.virt_text, priority = priority, at = #eol, id = m[1],
        tab = text:find("\t", 1, true) ~= nil, replace = replace }
      sig[#sig + 1] = "e\0" .. priority .. "\0" .. text .. "\0" .. hl .. (replace and "" or "\0c")
    elseif kind == "inline" then
      if w > 0 then
        hints = hints or { cells = 0, at = {}, text = {}, chunks = {}, priority = {} }
        hints.cells = hints.cells + w
        if not hints[m[3]] then hints.at[#hints.at + 1] = m[3] + 1 end
        hints[m[3]] = (hints[m[3]] or 0) + w
        hints.text[m[3]] = (hints.text[m[3]] or "") .. text
        hints.chunks[m[3]] = vim.list_extend(hints.chunks[m[3]] or {}, d.virt_text)
        hints.priority[m[3]] = math.max(hints.priority[m[3]] or 0, priority)
        sig[#sig + 1] = m[3] .. "\0" .. priority .. "\0" .. text .. "\0" .. hl
      end
    else
      local wc = d.virt_text_win_col
      if kind == "win_col" and wc and wc + w < (W or 0) then
        -- ends before the last cell, in any row: nothing
      elseif kind == "overlay" and bound and bound + w < (W or 0) then
        -- from a byte this far in, it cannot reach the last cell
      elseif w > 0 then
        others = others or {}
        others[#others + 1] = { kind = kind, priority = priority, id = m[1], at = m[3], cells = w, text = text,
          chunks = d.virt_text, win_col = wc, ["repeat"] = d.virt_text_repeat_linebreak and true or false,
          tab = text:find("\t", 1, true) ~= nil, replace = replace }
      end
    end
  end
  if others then
    table.sort(others, rb_item_order)
    for _, o in ipairs(others) do
      local hl = {}
      for _, chunk in ipairs(o.chunks) do hl[#hl + 1] = rb_hl_key(chunk[2]) end
      sig[#sig + 1] = "o\0" .. o.kind .. "\0" .. o.priority .. "\0" .. o.at .. "\0" .. tostring(o.win_col) .. "\0"
        .. tostring(o["repeat"]) .. "\0" .. o.text .. "\0" .. table.concat(hl, "\1") .. (o.replace and "" or "\0c")
    end
    -- the order among end-of-line text and the rest is by priority and then id: keep each id's rank
    if eol then
      for _, e in ipairs(eol) do
        local rank = 0
        for _, o in ipairs(others) do
          if rb_item_order(o, e) then rank = rank + 1 end
        end
        sig[#sig + 1] = "k\0" .. rank
      end
    end
  end
  return hints, eol, #sig > 0 and "\0" .. table.concat(sig, "\0") or nil, others
end

-- Whether cell `at` (from 0) of inline text is a blank, which is no text: a type
-- hint starts with one. And the highlight of the chunk that has the cell.
local function rb_hint_cell(chunks, at)
  local x = 0
  for _, chunk in ipairs(chunks) do
    for _, s in ipairs(vim.fn.split(chunk[1], "\\zs")) do
      x = x + vim.api.nvim_strwidth(s)
      if at < x then return s == " ", chunk[2] end
    end
  end
  return false
end

-- Characters of a line as Neovim steps through them (a base character and
-- what combines with it is one step), a chunk at a time and only as far as
-- the walk goes: the width of a character comes from Neovim, kept in `widths`.
-- Returns a function, byte index -> bytes, cells, and a
-- table whose `from` and `to` bound the last run of bytes found to be one ASCII
-- character each. A run says nothing about the bytes outside it: a look-ahead
-- reads a chunk the walk has not reached, and the run then moves past
-- characters still to come.
local RB_CHUNK = 512
local RB_CHUNK_SHORT = 32      -- on a line with inline text: the walk reads a few characters at a time (vim.fn.split costs by the byte, and the walk asks for few)
-- The characters of a piece of text as Neovim splits them (\zs, which 'arabicshape' and the other options of the layout
-- change, so the pieces are kept in the layout's memo). A key typed in a line splits the same pieces of it again (the
-- rows before the edit are as they were), and vim.fn.split costs by the byte: the last few pieces are kept (at most
-- RB_SPLITS; the lot is dropped when full).
local RB_SPLITS = 32
local function rb_split(memo, seg)
  local kept = memo.splits
  if not kept then
    kept = {}
    memo.splits, memo.nsplits = kept, 0
  end
  local parts = kept[seg]
  if parts then return parts end
  parts = vim.fn.split(seg, "\\zs")
  if memo.nsplits >= RB_SPLITS then
    kept = {}
    memo.splits, memo.nsplits = kept, 0
  end
  kept[seg] = parts
  memo.nsplits = memo.nsplits + 1
  return parts
end

local function rb_chars(t, memo, chunk)
  local widths = memo.widths
  local n, byte = #t, string.byte
  local ascii = { from = 1, to = 0 }
  local len, cells = {}, {}
  local function fill(i)
    local seg = t:sub(i, i + chunk - 1)
    local at_end = i + #seg > n
    local high = seg:find("[\128-\255]")
    -- a character outside ASCII can combine with the byte before it
    if not high then
      ascii.from, ascii.to = i, at_end and n or i + #seg - 2
      return
    elseif high > 2 then
      ascii.from, ascii.to = i, i + high - 3
      return
    end
    if not at_end then
      -- the chunk's last character goes, whole or cut: a cut one reads as broken
      -- bytes, which would end the step before it
      local e = #seg
      for _ = 1, 3 do
        local c = byte(seg, e)
        if c < 128 or c >= 192 then break end
        e = e - 1
      end
      seg = seg:sub(1, e - 1)
    end
    local parts = rb_split(memo, (seg:gsub("%z", "\1")))
    -- what follows the chunk can still combine with its last character
    local keep = (at_end or #parts == 1) and #parts or #parts - 1
    local p = i
    for j = 1, keep do
      local s = parts[j]
      local w = widths[s]
      if not w then
        w = vim.fn.strdisplaywidth(s)
        widths[s] = w
      end
      len[p], cells[p] = #s, w
      p = p + #s
    end
  end
  return function(i)
    local in_run = i >= ascii.from and i <= ascii.to
    if not in_run and not len[i] then
      fill(i)
      in_run = i >= ascii.from and i <= ascii.to
    end
    if in_run then
      local b = byte(t, i)
      return 1, (b < 32 or b == 127) and 2 or 1
    end
    return len[i], cells[i]
  end, ascii
end

-- What Neovim measures for the character at byte i, starting at virtual column
-- `from`, with `hint` cells of inline text at it (past the line's end, the text
-- alone): its cells, and 1 if they count the filler of a double-width character
-- that moved. nil for a tab with no tabstop rule.
local function rb_size(t, i, from, hint, ctx, char)
  local c = t:byte(i)
  if not c then return hint, 0 end
  if c == 9 then
    local ts = ctx.ts
    if not ts then return nil end
    return hint + ts - (from + hint) % ts, 0
  end
  local _, w = char(i)
  if w == 2 and c >= 128 and (from + hint) % ctx.W == ctx.W - 1 then
    return hint + 3, 1
  end
  return hint + w, 0
end

-- The cells Neovim adds to `size` cells starting at virtual column `from` for
-- a head of `h` cells: the rest of the head when `from` is inside one, and the
-- head of each row the cells run onto. It goes by the virtual column alone.
local function rb_added(from, size, W, h)
  local x, added = from % W, 0
  if from >= W and x < h then
    added = h - x
    x = h
  end
  if x + size > W then
    added = added + math.ceil((size - (W - x)) / math.max(W - h, 1)) * h
  end
  return added
end

-- The cells a continuation row starts with ('showbreak' and 'breakindent'),
-- from Neovim's columns: the start it gives a row's first character is that
-- far past the row start, and a character that runs over a row start, or has
-- inline text, has them in its width (unless 'linebreak' padded it, to that
-- row's end). The start Neovim gives a character with inline text counts the
-- rows of the text, so there the character before it tells. nil when no row
-- can tell.
local function rb_head(win, ln, t, ctx, char, hints)
  local W = ctx.W
  for k = 1, 8 do
    local start = k * W + 1
    local b = vim.fn.virtcol2col(win, ln, start)
    if b < 1 then return nil end
    local span = vim.fn.virtcol({ ln, b }, true, win)
    if span[2] < start then return nil end
    local hint = hints and hints[b - 1] or 0
    if span[1] >= start and hint == 0 then return span[1] - start end
    if span[2] ~= (k + 1) * W then
      local from = span[1] - 1
      if hint > 0 then from = b > 1 and vim.fn.virtcol({ ln, b - 1 }, true, win)[2] or 0 end
      local size = rb_size(t, b, from, hint, ctx, char)
      if not size then return nil end
      local added = span[2] - from - size
      for h = 0, W - 1 do
        if rb_added(from, size, W, h) == added then return h end
      end
    end
  end
  return nil
end

-- The same where the line's own columns cannot tell: only text at its end runs
-- over a row end, or inline text moves them. All Neovim makes of a line for its
-- head is its indent and what 'formatlistpat' matches at it, and strdisplaywidth()
-- goes through the code that draws, in the current window, on any string: so a
-- line made for the question says it, one that starts alike and runs one cell
-- over the row's end. The filler is a break character, so 'linebreak' pads
-- nothing. nil with no such character, or a start that does not fit a row.
local function rb_asked_head(win, t, ctx, to)
  local fill = ctx.head_fill
  if not fill then return nil end
  local W, start = ctx.W, sub(t, 1, to)
  return vim.api.nvim_win_call(win, function()
    local w = vim.fn.strdisplaywidth(start)
    if w >= W then return nil end
    return vim.fn.strdisplaywidth(start .. string.rep(fill, W - w + 1)) - W - 1
  end)
end

-- 'breakindentopt' as Neovim reads it (briopt_check in indent.c, v0.12.6 and v0.11.5 alike).
local function rb_briopt(s)
  local o = { shift = 0, min = 20, sbr = false, list = 0, column = 0 }
  for item in s:gmatch("[^,]+") do
    local key, value = item:match("^(%a+):(%-?%d+)$")
    if key == "shift" then o.shift = tonumber(value)
    elseif key == "min" then o.min = tonumber(value)
    elseif key == "list" then o.list = tonumber(value)
    elseif key == "column" then o.column = tonumber(value)
    elseif item == "sbr" then o.sbr = true end
  end
  return o
end

-- The head by Neovim's own rule where no printable break character can be padded with: the cells a
-- continuation row starts with are 'showbreak' and, with 'breakindent', get_breakindent_win() of
-- indent.c (v0.12.6 and v0.11.5 alike; the head is the sum in win_lbr_chartabsize of plines.c): the
-- line's indent (tabs by 'tabstop' or 'vartabstop'; with 'list' and no "tab" in 'listchars' a tab is ^I)
-- plus 'breakindentopt' shift, or its column; or, with list:n and a match of 'formatlistpat' in the
-- line, n more (n > 0) or the match's width instead of the indent (n < 0); less the width of
-- 'showbreak' with sbr; kept inside 0 and the text width less min. nil when it cannot be read: a
-- number column counted into the text ('cpoptions' n).
local function rb_formula_head(win, t, ctx)
  local get = vim.api.nvim_get_option_value
  local wo = { win = win }
  local sbw = vim.fn.strwidth(get("showbreak", wo))
  if not get("breakindent", wo) then return sbw end
  if get("cpoptions", { scope = "global" }):find("n", 1, true) and (get("number", wo) or get("relativenumber", wo)) then
    return nil
  end
  local o = rb_briopt(get("breakindentopt", wo))
  local lcs = ctx.lcs
  local tab_cells = get("display", { scope = "global" }):find("uhex", 1, true) and 4 or 2
  local no_ts = lcs and not lcs.tab1
  local function width(s0, from)
    local x = from
    for _, c in ipairs(vim.fn.split(s0, "\\zs")) do
      if c == "\t" then x = x + (no_ts and tab_cells or rb_tab_pad(ctx, x)) else x = x + vim.api.nvim_strwidth(c) end
    end
    return x - from
  end
  local bri, listed = 0, 0
  if o.column ~= 0 then
    bri = o.column
  else
    local _, to = find(t, "^[ \t]*")
    local indent = 0
    for i = 1, to do
      local c = byte(t, i)
      if c == 32 then indent = indent + 1
      else indent = indent + (no_ts and tab_cells or rb_tab_pad(ctx, indent)) end
    end
    if o.list ~= 0 and ctx.listpat then
      local from, list_to = ctx.listpat:match_str(t)
      if from then
        if o.list > 0 then listed = o.list else indent = width(sub(t, from + 1, list_to), 0) end
      end
    end
    bri = indent + o.shift
  end
  if o.list > 0 then bri = bri + listed end
  if o.sbr then bri = bri - sbw end
  local room = ctx.W - o.min
  if bri < 0 then bri = 0 elseif bri > room then bri = math.max(room, 0) end
  return bri + sbw
end

-- The same, read once per kind of line: all Neovim makes of a line for its
-- head is its indent and what 'formatlistpat' matches at it, so lines that have
-- those alike have the same head in one layout.
local function rb_line_head(win, ln, t, ctx, char, hints)
  local memo = ctx.memo
  local _, to = find(t, "^[ \t]*")
  local key = sub(t, 1, to)
  if ctx.listpat then
    local from, list_to = ctx.listpat:match_str(t)
    if from then
      key = key .. "\0" .. sub(t, from + 1, list_to)
      to = math.max(to, list_to)
    end
  end
  -- inline text moves the columns rb_head reads, and a long one past reading. Where neither the line's
  -- own columns nor a line made for the question tell (an indent that reaches the text width), the head is
  -- Neovim's rule, the last fallback in each way
  if hints then
    return rb_asked_head(win, t, ctx, to) or rb_head(win, ln, t, ctx, char, hints) or rb_formula_head(win, t, ctx) or nil
  end
  if ctx.exact then
    return rb_head(win, ln, t, ctx, char) or rb_asked_head(win, t, ctx, to) or rb_formula_head(win, t, ctx) or nil
  end
  local head = memo.heads[key]
  if not head then
    head = rb_head(win, ln, t, ctx, char) or rb_asked_head(win, t, ctx, to) or rb_formula_head(win, t, ctx) or nil
    memo.heads[key] = head
  end
  return head
end

-- Test hooks: the head by the rule (rb_formula_head) and the head asked of Neovim (rb_asked_head),
-- for a line, which R43b holds equal wherever asking works.
function M._rborder_head_formula(win, t, ctx) return rb_formula_head(win, t, ctx) end
function M._rborder_head_asked(win, t, ctx)
  local _, to = find(t, "^[ \t]*")
  if ctx.listpat then
    local from, list_to = ctx.listpat:match_str(t)
    if from then to = math.max(to, list_to) end
  end
  return rb_asked_head(win, t, ctx, to)
end

-- Where Neovim starts a line that a smooth scroll has moved into: the first
-- character it draws, the virtual column of that character and how many of the
-- cells from there on stay hidden. It takes the character that holds the
-- view's skipcol, starts at that character's own virtual column and hides the
-- cells up to the skipcol less the head its measure counts in them: the filler
-- of a double-width character that moved, and the head of the rows it runs over.
-- The row's own head comes first and hides nothing. So a row can start at a
-- virtual column short of the row's first one, and stays that much short for
-- the rest of the line. nil when no such start can be told.
local function rb_start(win, ln, t, ctx, head, hints, char)
  local S, W = ctx.skip, ctx.W
  local f = vim.fn.virtcol2col(win, ln, S + 1)
  if f < 1 then return nil end
  local c = t:byte(f)
  if not hints and c and c >= 32 and c < 127 then
    return f, S, 0      -- one cell: it can only start the row
  end
  local from = f > 1 and vim.fn.virtcol({ ln, f - 1 }, true, win)[2] or 0
  if from >= S then return f, from, 0 end
  local last = vim.fn.virtcol({ ln, f }, true, win)[2]
  if last <= S then
    -- past the last character, in the text after it
    f, from = #t + 1, last
  end
  local hint = hints and hints[f - 1] or 0
  local size, counted = rb_size(t, f, from, hint, ctx, char)
  if not size then return nil end
  local x = from % W
  if from >= W and x < head then
    counted = counted + head - x
    x = head
  end
  local row_end = from + W - from % W
  if x + size > W and S > row_end then
    counted = counted + math.ceil((S - row_end) / W) * head
  end
  return f, from, math.max(S - from - counted, 0)
end

-- What a character of several bytes takes in a row, for rb_lane: its cells, 1 or
-- 2, when it is a step of its own beside any character, 0 when it only adds to
-- the character before it, RB_AFTER_LAM for one cell unless a lam stands before it
-- (an alef, as common as any letter), and false otherwise. Which characters join
-- others (combining marks, emoji sequences, Hangul jamo, Indic conjuncts) is what
-- Neovim says of them, by the steps strchars() counts: no list of them is
-- written down here.
local RB_AFTER_LAM = -1
local RB_LAM, RB_KA, RB_HEART, RB_WOMAN = "\217\132", "\224\164\149", "\226\157\164", "\240\159\145\169"
local function rb_cells(s)
  local count, width = vim.fn.strchars, vim.fn.strdisplaywidth
  if count(s) ~= 1 then return false end   -- broken bytes
  if count("a" .. s, 1) == 1 then
    -- it adds to what stands before it, unless it also takes in what comes
    -- after it or changes the cells of what it joins
    if count(RB_WOMAN .. s .. RB_WOMAN, 1) == 1 or count(RB_KA .. s .. RB_KA, 1) == 1
      or width(RB_HEART .. s) ~= width(RB_HEART) then
      return false
    end
    return 0
  end
  local w = width(s)
  if (w ~= 1 and w ~= 2) or count(s .. "a", 1) ~= 2 or count(s .. s, 1) ~= 2 then return false end
  if count(RB_LAM .. s, 1) ~= 2 then return w == 1 and RB_AFTER_LAM end
  return w
end

-- The step at byte p as Neovim takes it, whatever joins there: its bytes and
-- cells, nil when it cannot be told from a piece of the line.
local RB_STEP_MAX = 59
local function rb_read_step(t, p, widths)
  local s = sub(t, p, p + RB_STEP_MAX + 4)
  if find(s, "\0", 1, true) then s = s:gsub("%z", "\1") end
  local len = vim.fn.byteidx(s, 1)
  if len < 1 or len > RB_STEP_MAX then return nil end
  local part = sub(s, 1, len)
  local w = widths[part]
  if not w then
    w = vim.fn.strdisplaywidth(part)
    widths[part] = w
  end
  return len, w
end

-- The same, as far as the walk needs it to go on, and kept: `asked` ends the
-- character the question is about. Neovim's answer goes by the bytes from p to
-- the character after the step, so it is kept by the bytes up to the character
-- after `asked`. A step that goes on past that character stops there: what
-- comes next either adds to it (rb_cells says 0), or is asked about in turn, or
-- stands apart, which a character with no joining of its own always does.
-- When that next character is one that joins, the whole step is read each time.
local function rb_step(t, p, asked, memo)
  local c = byte(t, asked + 1)
  local next_len = not c and 0 or c < 128 and 1 or c < 224 and 2 or c < 240 and 3 or 4
  local key = sub(t, p, asked + next_len)
  local known = memo.steps[key]
  if known then return known[1], known[2] end
  local len, w = rb_read_step(t, p, memo.widths)
  if known == nil and len then
    local seen = asked - p + 1
    if len > seen and not rb_cells(sub(t, asked + 1, asked + next_len)) then
      memo.steps[key] = false
    else
      len = math.min(len, seen + next_len)
      memo.steps[key] = { len, w }
    end
  end
  return len, w
end

-- A row, or what is left of it, in one step: most of a page of text. A row ends
-- at x, its first character that does not fit, and with 'linebreak' the padding
-- rule below comes down to this: a break character pads the row when the next
-- one does not land on it, so the only one that can is the last one before x, and
-- it does (leading blanks aside). So all a row asks for is x and one look back
-- from it, in C, over its runs of ASCII: 'breakat' here has no other bytes. Runs
-- of plain ASCII are taken whole, other characters one at a time by what rb_cells
-- knows; nothing is looked at past x.
-- rb_rows comes here only where nothing else is in play: nothing hidden and no
-- inline text up to `stop`, the first byte that has some (math.huge on a line with
-- none), which ends a row's step like a control character. What stands behind
-- inline text is measured as ever, by the virtual column. A line with inline text
-- has no end check (rb_rows), so on one a character that can join goes to the walk,
-- with the one before it. In a row a smooth scroll left short of its virtual column
-- (aligned false) what Neovim measures of a break character is off by that much,
-- so such a row stays here only for characters outside ASCII, a line of Chinese.
-- t, n: the line and its bytes; i, vcol, row_end: where the walk stands; plain_to:
-- the last byte known to be plain ASCII from i on.
-- Returns where the walk stands now (i, vcol), whether the row's last cell holds
-- text if it reached it, the last character placed whole (nil if the walk is to
-- place the next one anyway), the byte from which to come back here, plain_to,
-- and the bytes of a character of two cells it stopped at, which the row's last
-- cell cannot hold.
-- A stop short of the row hands the rest to the walk, which knows every case: a
-- control character, a tab that starts the row or stands near its end, a character
-- of several cells, a double-width one that leaves a filler, and a break character
-- something joins.
local RB_RUN = 1024
local RB_SHORT_ROW_STEP = 32
local rb_runs_from, rb_runs_to, rb_runs_v = {}, {}, {}   -- the row's runs of ASCII, in order
-- Whether the character at `j` and the one at `before` are of one script whose marks join their base (Arabic, U+0600
-- to U+06FF; Devanagari to Malayalam and Thai, U+0900 to U+0E7F), as their UTF-8 lead bytes tell.
-- Whether the cells of an alef (RB_AFTER_LAM: one cell, none behind a lam, which it joins into one character) are known
-- from what stands right before it: nothing (the line's first character), a character of ASCII (a blank, a digit: not a
-- lam), or the character the walk has just placed, ending where the alef starts (no mark and no hint between), which is a
-- lam or is not. After a hint or a mark it is the walk's to say.
local function rb_after_lam_known(t, before, j)
  local p = byte(t, j - 1)
  if not p or p < 128 then return true end
  if not before then return false end
  local c = byte(t, before)
  return before + (c < 128 and 1 or c < 224 and 2 or c < 240 and 3 or 4) == j
end
local function rb_joins(t, before, j)
  if not before then return false end
  local a, a2 = byte(t, before, before + 1)
  local b, b2 = byte(t, j, j + 1)
  if a >= 0xD8 and a <= 0xDB then return b >= 0xD8 and b <= 0xDB end
  if a == 0xE0 and a2 and a2 >= 0xA4 and a2 <= 0xB9 then return b == 0xE0 and b2 ~= nil and b2 >= 0xA4 and b2 <= 0xB9 end
  return false
end
local function rb_lane(t, n, i, vcol, row_end, aligned, ctx, first_word, plain_to, stop)
  local memo = ctx.memo
  local cells, brk, ts, last_break = memo.cells, ctx.brk, ctx.ts, ctx.lbr and ctx.brk_last
  local j, v = i, vcol
  local before, before_v    -- the character before j
  local run, runs = nil, 0  -- where the last run started, how many there are
  local last_tab            -- the last tab this took
  -- the last place the row can break before byte e, if there is one, and the
  -- virtual column it stands at
  local function break_before(e)
    if not last_break then return nil end
    for k = runs, 1, -1 do
      local from, to = rb_runs_from[k], rb_runs_to[k]
      local _, _, p = find(sub(t, from, to < e and to + 1 or e), last_break)
      if p then
        p = from + p - 2
        if p < first_word then return nil end
        return p, rb_runs_v[k] + p - from
      end
    end
    return nil
  end
  -- With a tab behind a break character, Neovim's measure of what follows that
  -- character is no longer where it is drawn, so from the last break up to the
  -- last tab the walk decides, up to byte e. What stands before that break is
  -- settled: this takes only tabs that end well short of the row end.
  local function past_tab(e)
    if not last_tab then return nil end
    local p, p_v = break_before(last_tab + 1)
    if p then return p, p_v, false, nil, e + 1, p + 1 < run and 0 or plain_to end
    return nil
  end
  -- whether the character at p, the last before e, is text in the row's last cell:
  -- all but a plain blank (with 'breakat' holding no blank a mark on one stays here)
  local function is_text(p, e) return byte(t, p) ~= 32 or (p ~= nil and e > p + 1) end
  -- the walk goes on from byte e, standing at e_v, with the character before it
  -- placed, up to a break that what it stopped at can still make pad the row
  local function hand_over(e, e_v, placed)
    local to, to_v, filled, none, next_at, kept = past_tab(e)
    if to then return to, to_v, filled, none, next_at, kept end
    local p, p_v = break_before(e)
    if not p then
      return e, e_v, e_v == row_end and is_text(placed, e), placed, e + 1, plain_to
    end
    return p, p_v, false, nil, e + 1, p + 1 < run and 0 or plain_to
  end
  -- the row ends: x is the first character that does not fit, standing at x_v.
  -- Going back to a break character behind the last run forgets where that ended
  local function row_ends(x, x_v)
    local to, to_v, filled, none, next_at, kept = past_tab(x)
    if to then return to, to_v, filled, none, next_at, kept end
    local p = break_before(x)
    if p then
      return p + 1, row_end, byte(t, p) ~= 32 and p + 1 == x and x_v == row_end, p, p + 1,
        p + 1 < run and 0 or plain_to
    end
    if x_v == row_end then return x, x_v, is_text(before, x), before, x, plain_to end
    -- two cells and one left: the walk moves it, with what joins it
    return x, x_v, false, nil, x, plain_to, (rb_read_step(t, x, memo.widths))
  end

  while true do
    local c, c2, c3 = byte(t, j, j + 2)
    if not c then
      -- the line ends in this row, and every break character on it has its next one
      local to, to_v, filled, none, next_at, kept = past_tab(j)
      if to then return to, to_v, filled, none, next_at, kept end
      return j, v, v == row_end and is_text(before, j), before, j, plain_to
    end
    if j >= stop then
      -- it can stand inside a step: the walk goes from the character before it, whole steps at a time
      if c >= 128 and before then return hand_over(before, before_v, nil) end
      return hand_over(j, v, before)
    end
    if c >= 128 then
      local len, key = 4, nil
      if c < 224 then
        len, key = 2, c2 and c * 256 + c2
      elseif c < 240 then
        len, key = 3, c3 and (c * 256 + c2) * 256 + c3
      else
        local c4 = c3 and byte(t, j + 3)
        key = c4 and ((c * 256 + c2) * 256 + c3) * 256 + c4
      end
      local w = cells[key]
      if w == 1 or w == 2 then
        if v + w > row_end then return row_ends(j, v) end
        before, before_v = j, v
        v, j = v + w, j + len
      else
        if w == nil and key then
          w = rb_cells(sub(t, j, j + len - 1))
          cells[key] = w
        end
        -- Where the line has inline text (`stop` is finite) there is no end check to catch a character the
        -- row walk misreads, such as a mark after a soft hyphen, which Neovim does not join to it: such a line is
        -- handed to the character at a time walk at the first character that joins (or is not measured yet). Except
        -- where what joins is a script whose marks join their base as read here (Arabic, the Indic scripts, Thai: a
        -- mark after a base of the same range): there is no soft hyphen among them, and the row lane goes on
        -- (R56 reads it against the exact walk). A line of Thai, Hindi or Arabic with hints went a character at a
        -- time from its first mark on before, five times the cost of the same line with none.
        if stop ~= math.huge and w ~= 1 and w ~= 2 and not (w == RB_AFTER_LAM and rb_after_lam_known(t, before, j))
          and not rb_joins(t, before, j) then
          if before then return hand_over(before, before_v, nil) end
          return i, vcol, false, nil, j + 1, plain_to
        end
        if w == RB_AFTER_LAM then
          -- the character right before it, also behind what joined a lam
          w = byte(t, j - 2) == 217 and byte(t, j - 1) == 132 and 0 or 1
        end
        if w == 0 and before and before ~= last_tab and not brk[byte(t, before)] then
          j = j + len
        else
          if not w or w == 0 then
            -- a character that joins: what Neovim makes of the step before it,
            -- and of this one if it stands apart
            local asked = math.min(j + len - 1, n)
            local l2, w2, stop, read
            if before then l2, w2 = rb_step(t, before, asked, memo) end
            if l2 and before + l2 > j then
              -- a break character keeps its own rules when something joins it
              read, stop = true, brk[byte(t, before)]
              j, v, len, w = before, before_v, l2, w2
            elseif l2 or not before then
              len, w = rb_step(t, j, asked, memo)
              read = len ~= nil
            end
            if stop or not read or (w ~= 1 and w ~= 2) then
              if read then return hand_over(j, v, j ~= before and before or nil) end
              if before then return hand_over(before, before_v, nil) end
              return i, vcol, false, nil, j + 1, plain_to
            end
          end
          if v + w > row_end then return row_ends(j, v) end
          before, before_v = j, v
          v, j = v + w, j + len
        end
      end
    elseif c < 127 and c >= 32 and not aligned then
      local to, to_v, filled, placed, next_at, kept = hand_over(j, v, before)
      return to, to_v, filled, placed, next_at + RB_SHORT_ROW_STEP, kept
    elseif c >= 32 and c < 127 then
      local x = j + row_end - v
      run, runs = j, runs + 1
      rb_runs_from[runs], rb_runs_v[runs] = j, v
      if c2 and c2 >= 128 and x > j then
        -- one character, as a blank between words of another script is
        rb_runs_to[runs] = j
        before, before_v = j, v
        v, j = v + 1, j + 1
      else
        if x > plain_to then
          local more = byte(t, plain_to + 1)
          if j > plain_to or (more and more >= 32 and more < 127) then
            local _, e = find(sub(t, j, x + RB_RUN), "^[ -~]*")
            plain_to = j + e - 1
          end
        end
        if plain_to >= stop then plain_to = stop - 1 end
        if x <= plain_to then
          before, rb_runs_to[runs] = x - 1, x - 1
          return row_ends(x, row_end)
        end
        rb_runs_to[runs] = plain_to
        before, before_v = plain_to, v + plain_to - j
        v, j = before_v + 1, plain_to + 1
      end
    elseif c == 9 and aligned and ts and before and v + 2 * ts - v % ts < row_end then
      -- a tab well inside the row. What Neovim measures of a tab looks ahead from
      -- a column up to a tab's width short of where it is drawn, and that only
      -- tells near the row end: the walk takes the ones there
      run, runs, last_tab = j, runs + 1, j
      rb_runs_from[runs], rb_runs_to[runs], rb_runs_v[runs] = j, j, v
      before, before_v = j, v
      v, j = v + ts - v % ts, j + 1
    else
      -- no character joins one of these
      return hand_over(j, v, before)
    end
  end
end

-- Wrapped line: the marks, in one pass from the first drawn row, walking the
-- characters as Neovim draws them. Neovim has no call that starts mid-line
-- (virtcol2col and the like walk from the line start, so one per row makes a
-- long line quadratic) and the ones it has do not describe a tab across a row
-- end: they say what the cursor code assumes, not what is drawn. So the rows
-- are worked out here, at most the window's height of them, from these rules
-- of drawing (a virtual column counts every cell, so row k is the columns
-- k * W up to (k + 1) * W, and a continuation row starts with the head cells;
-- after a smooth scroll's start, rb_start, the rows sit that much lower while
-- what Neovim measures still goes by the virtual column):
--   - a character that does not fit runs on after the next row's head, except
--     a double-width one: it leaves a filler cell, no text, and moves whole;
--   - 'linebreak': a break character before a non-break one is padded to the
--     row end when what follows it, up to and with the next break characters,
--     does not fit there, once the line's leading break characters are past;
--   - a tab is drawn to the next tab stop when that padding would cross the
--     row end (the cursor code pads it to the end of the next row instead),
--     and a tab first on a continuation row counts its stop without
--     'showbreak' unless the padding rule applied.
-- A mark sits on the first character whose drawing starts in the row, so two
-- rows never share one and a row where none starts gets none. Neovim attaches
-- a mark to where it reaches the byte: a double-width character that moved
-- and a character behind a hint that filled the row are reached on the row
-- before, so they anchor nothing on the row they show in. Behind a hint that
-- ran on and ended inside a row a mark of a higher priority than the hint's is
-- reached there (a lower one on the row the hint began on), so the character
-- anchors that row if nothing else does: the list's `late`, by index, names the
-- priority such a mark takes. A mark on the line's end does the same for text
-- there that runs on: it is reached where that text ends. Inline text that
-- runs over two row ends has rows between that no byte reaches: they have no
-- mark, and nothing is covered. End-of-line text changes the line's last row
-- alone: see rb_eol_row.
-- Inline text is drawn by these rules too: a double-width character in it moves
-- whole. It says nothing of the head, so that is asked for: see rb_asked_head.
-- The last cell holds text unless it is a blank, padding or a filler; a blank
-- that carries a mark is text, the mark is what shows, and so is any blank where
-- 'list' can draw one (where it does not, that row goes without its border).
-- Rows rb_lane can take in one step go through it; ctx.exact turns that off. The
-- two place every mark alike on the text real notebooks have, and the end check
-- below is what keeps them honest on any other: a line where Neovim's columns
-- are what is drawn (no hint, no tab at a row's edge, no start inside a
-- character) has the walk's end checked against them, up to RB_CHECK_TO bytes
-- (the check walks from the line start). Where it fails and the walk was not
-- exact already (a character the row walk misreads, such as a mark after a soft
-- hyphen, which Neovim does not join to it), the line is walked again a character
-- at a time and that is what it gets, so the marks are right whatever the row
-- walk read wrong.
-- Where the walk cannot tell, it stops and the rows from there on get no
-- mark, which can never cover text: a tab with 'list' or 'vartabstop', or a head
-- nothing can tell; and a line whose exact walk fails the check too gets none.
-- From Neovim 0.12.6 a tab over the end of any row is measured against the
-- next row's end; before, only on the line's first row, and on the others it
-- is padded to its own row's end.
local RB_TAB_NEXT_ROW = vim.version.ge(vim.version(), { 0, 12, 6 })
local RB_PRIORITY = 100         -- of a border's mark
local RB_PRIORITY_MAX = 65535   -- of any mark
local RB_CHECK_TO = 16384

-- Whether cell `at` (from 0) of virtual text of `chunks` drawn from text-area column `col0`
-- holds text, cut at the window's edge: a double-width character with one cell left there
-- shows as a blank, a tab is blanks; and the highlight of the chunk that has the cell.
local function rb_virt_cell(chunks, at, col0, ctx)
  local x = 0
  for _, chunk in ipairs(chunks) do
    for _, s in ipairs(vim.fn.split(chunk[1], "\\zs")) do
      local tab = s == "\t"
      local w = tab and rb_tab_pad(ctx, col0 + x) or vim.api.nvim_strwidth(s)
      if at < x + w then
        if tab then return false, chunk[2] end
        return s ~= " " and not (w == 2 and at == x), chunk[2]
      end
      x = x + w
    end
  end
  return false
end

-- The cells of virtual text from text-area column `col0`: tabs by where they land.
local function rb_virt_width(chunks, col0, ctx)
  local x = 0
  for _, chunk in ipairs(chunks) do
    for _, s in ipairs(vim.fn.split(chunk[1], "\\zs")) do
      x = x + (s == "\t" and rb_tab_pad(ctx, col0 + x) or vim.api.nvim_strwidth(s))
    end
  end
  return x
end

-- A row's border that no mark can carry, to be drawn by a float over the row's last cell (see
-- rborder_float.lua): row `k` of the line from its first, the highlight of the text whose blank
-- fills the cell, if it is such a blank, and `bare` when that text is drawn with hl_mode "replace"
-- (end-of-line, right_align, overlay and win_col text by default): its colors are over the window's
-- and not the cursor line's, which 'cursorline' paints under the line's own cells and inline text.
local function rb_float(out, k, hl, bare)
  local floats = out.floats
  if not floats then
    floats = {}
    out.floats = floats
  end
  floats[#floats + 1] = k
  if hl then
    out.float_hl = out.float_hl or {}
    out.float_hl[#floats] = hl
  end
  if bare then
    out.float_bare = out.float_bare or {}
    out.float_bare[#floats] = true
  end
end

-- End-of-line text on the line's last row, which has `left` cells from the line's end to
-- the row's end and its mark last in `cols`. The text starts one cell past the line's
-- end, each next one a cell past the one before, by priority, and is drawn over any
-- mark it outranks. So where a letter of it lands in the last cell the row has no
-- mark, and where a blank of it does the mark goes above it. Nothing outranks text of the
-- highest priority: its blank in the last cell takes the border's float (the row's index in
-- cols.floats is `k`).
local function rb_eol_row(cols, left, eol, ctx, k)
  if #eol > 1 then
    table.sort(eol, function(a, b)
      if a.priority ~= b.priority then return a.priority < b.priority end
      return a.at < b.at
    end)
  end
  local last, from, top, letter, hl, bare = left - 1, 1, 0, nil, nil, nil
  local W = ctx.W
  for _, e in ipairs(eol) do
    top = math.max(top, e.priority)
    if letter == nil and from <= last then
      local col0 = W - left + from
      local cells = e.tab and rb_virt_width(e.chunks, col0, ctx) or e.cells
      if from + cells > last then
        letter, hl = rb_virt_cell(e.chunks, last - from, col0, ctx)
        bare = e.replace
      end
      from = from + cells + 1
    end
  end
  local n = #cols
  if letter then
    cols[n] = nil
  elseif letter == false and top >= RB_PRIORITY then
    if top < RB_PRIORITY_MAX then
      cols.late = cols.late or {}
      cols.late[n] = math.max(cols.late[n] or 0, top + 1)
    else
      cols[n] = nil
      rb_float(cols, k, hl, bare)
    end
  end
end

-- The marks of a line that ends in its one row, `left` cells from the row's end, and those
-- of most lines, which nothing changes.
local RB_ONE_MARK = { 0 }
-- A redraw's walk has a budget: once its walks have taken it, a line the memo lacks gets no walk and is given this
-- shared empty list (`pending`), drawn without a border and completed by the redraw `on_end` asks for. A key typed
-- in the last 50 ms has the smaller one.
local RB_REDRAW_BUDGET = 3200000     -- ns: the share of a redraw is 4 ms at most (B10), and the redraws that finish a page are few
local RB_TYPING_BUDGET = 400000      -- ns
local RB_TYPING_WINDOW = 50000000    -- ns since the last key
local RB_PENDING = { pending = true }
M._rborder_pending = RB_PENDING
M._rborder_pending_redraws = 0       -- completion redraws asked for, which a test reads
M._rborder_budget_ns = nil           -- a test sets the budget
local RB_NONE = {}            -- a line left for the redraw that follows (a transient one), shared and never changed
local function rb_one_row(left, eol, ctx)
  if not eol then return RB_ONE_MARK end
  local cols = { 0 }
  rb_eol_row(cols, left, eol, ctx, 0)
  return cols
end

-- What lies in the last cell of row `k` once Neovim has drawn the row's text that is not the
-- line's own. `items` are the line's end-of-line text and other texts (rb_hints), sorted by
-- priority and id; each has `row` (the row it was reached on, nil for end-of-line text, which
-- draws on the last row only: `last`) and, for an overlay, `col` (the row's column it
-- stands at). draw_virt_text() in drawline.c (v0.12.6 and v0.11.5 alike) takes them in that
-- order, one pass at the end of each screen row: a right_align text takes the next
-- `right_pos` cells from the edge, a win_col text its column, end-of-line text the column
-- after the last (`eol_col`, one past the line's end to begin with), an eol_right_align text
-- the same but right-aligned when all of them fit; one that is out of the window is not
-- drawn, and a later text draws over an earlier one. A text with 'repeat' keeps its column
-- for the rows after. Overlay text is put in as the line is, so every text of that pass is
-- over it. An overlay (put in as the line is) stands in that order by its priority, and after
-- any other text of its priority: probed on both versions, it is over a right_align text of a lower
-- or equal priority and under one of a higher. Returns whether the winner holds text in the last
-- cell (true a letter, false a blank, nil nothing is there) and its highlight, and `unsure` for a
-- text this cannot place (a tab in text that is not end-of-line text).
local function rb_cover(items, ctx, k, last, eol_col)
  local W = ctx.W
  local right_pos, eol_total = W, 0
  local top, top_hl, unsure, top_bare
  for idx, it in ipairs(items) do
    local kind = it.kind
    if kind == "overlay" then
      if it.row == k and it.col < W and it.col + it.cells > W - 1 then
        if it.tab then unsure = true end
        top, top_hl = rb_virt_cell(it.chunks, W - 1 - it.col, it.col, ctx)
        top_bare = it.replace
      end
    else
      local eol_kind = kind == "eol" or kind == "eol_right_align"
      local active
      if eol_kind then active = last else active = it.row and (it.row == k or (it["repeat"] and it.row < k)) end
      if active then
        local draw = it.dc
        if draw == nil then
          if kind == "right_align" then
            right_pos = right_pos - it.cells
            draw = right_pos
          elseif kind == "win_col" then
            draw = math.max(it.win_col, 0)
          elseif kind == "eol" then
            draw = eol_col
          else
            local offset = 0
            if eol_total == 0 then
              for j = idx, #items do
                local o = items[j]
                if o.kind == "eol_right_align" then eol_total = eol_total + o.cells + 1 end
              end
              eol_total = eol_total - 1
              if eol_total <= right_pos - eol_col then offset = right_pos - eol_total - eol_col end
            end
            draw = eol_col + offset
          end
          if draw < 0 or draw >= W then draw = false end
          if it["repeat"] then it.dc = draw end
        end
        if draw then
          if it.tab and not eol_kind then unsure = true end
          local cells = it.tab and eol_kind and rb_virt_width(it.chunks, draw, ctx) or it.cells
          if eol_kind then eol_col = math.min(draw + cells, W) + 1 end
          if draw + cells > W - 1 then
            top, top_hl = rb_virt_cell(it.chunks, W - 1 - draw, draw, ctx)
            top_bare = it.replace
          end
        end
      end
    end
  end
  return top, top_hl, unsure, top_bare
end

local rb_rows
function rb_rows(win, ln, row, t, ctx, hints, eol, others, runs)
  M._rborder_walks = M._rborder_walks + 1
  local W, brk, ts, sbr = ctx.W, ctx.brk, ctx.ts, ctx.sbr
  local n = #t
  local char, ascii = rb_chars(t, ctx.memo, hints and not ctx.exact and RB_CHUNK_SHORT or RB_CHUNK)
  local head                -- nil until a row wraps
  local function need_head()
    head = head or rb_line_head(win, ln, t, ctx, char, hints)
    return head and head < W
  end

  local k, i, vcol, row_end = 0, 1, 0, W
  local skip = 0            -- cells still hidden by a smooth scroll
  local unchecked = hints ~= nil
  local k0 = 0              -- the rows a smooth scroll hides above the first drawn one
  -- a tab that starts a row or reaches a row end: Neovim's cursor code counts what 'linebreak' pads it to, win_line
  -- draws it to its tab stop, so Neovim's count of the line's rows is not what is drawn (see `rows` below)
  local crossed = false
  if row == ctx.top and ctx.skip > 0 then
    -- rows a smooth scroll hides: the first shown row is the first drawn
    k = math.floor(ctx.skip / W)
    k0 = k
    if not need_head() then return {} end
    local from
    i, from, skip = rb_start(win, ln, t, ctx, head, hints, char)
    if not i then return {} end
    vcol, row_end = from + head, from + W
    unchecked = unchecked or from ~= ctx.skip
  end
  local kmax = k + ctx.H - 1
  local sbr_vcol = (k > 0 and sbr > 0) and vcol or -1

  -- The text that shares the last cell (rb_hints `others`), with end-of-line text, in the order
  -- Neovim draws it; `reach` has it by the byte it is reached at (rb_cover).
  local items, reach
  if others then
    items, reach = {}, {}
    for _, o in ipairs(others) do
      o.row, o.col, o.dc, o.unsure = nil, nil, nil, nil
      items[#items + 1] = o
      if o.at + 1 < i then
        -- reached on a row the scroll hides: a text that repeats is drawn on every row from there
        if o["repeat"] then
          o.row = -1
          o.unsure = o.kind ~= "win_col"
        end
      else
        reach[o.at + 1] = reach[o.at + 1] or {}
        table.insert(reach[o.at + 1], o)
      end
    end
    for _, e in ipairs(eol or {}) do
      e.kind = "eol"
      items[#items + 1] = e
    end
    table.sort(items, rb_item_order)
  end

  local out = {}
  local anchor              -- byte column of the row's first character
  local behind              -- byte column of the character behind a hint that ended in this row
  local full = false        -- the row's last cell holds text
  local row_hl              -- the highlight of the hint whose blank fills the row's last cell
  local stop = false
  -- The row `k` is over. Its border is a mark at byte column `at` (with priority `late` when it has to
  -- outrank a hint), or, when no byte can carry one, a float over the cell (rb_float). Neither where
  -- the last cell holds text: the line's, or what other text put there (rb_cover); a blank of
  -- other text takes a float, since a mark beside it would join its stack.
  local function settle(last, at, late, eol_col)
    local top, top_hl, unsure, top_bare
    if items then top, top_hl, unsure, top_bare = rb_cover(items, ctx, k, last, eol_col) end
    if unsure or top == true then return end
    if top == false then
      rb_float(out, k, top_hl, top_bare)
      return
    end
    local text, hl = full, row_hl
    -- Concealed text only empties cells at a row's end (rborder_conceal.lua): a row read full that gives cells
    -- back ends in a blank, and a concealed blank shown as a character of its own takes the last cell. Rows
    -- with inline text are left as read.
    if runs and anchor and not hints then
      local gone, shows = BC.row(runs, anchor + 1, last and n or i - 1, char)
      if gone then
        if text and gone > 0 then
          text = false
        elseif not text and shows and gone <= 0 then
          text = true
        end
      end
    end
    if text then return end
    if at then
      out[#out + 1] = at
      if late then
        out.late = out.late or {}
        out.late[#out] = late
      end
    else
      rb_float(out, k, hl)
    end
  end
  local function next_row()
    local at, late = anchor, nil
    if not at and behind and hints.priority[behind] < RB_PRIORITY_MAX then
      at, late = behind, hints.priority[behind] + 1
    end
    settle(false, at, late)
    behind, row_hl = nil, nil
    k = k + 1
    if k > kmax or not need_head() then
      stop = true
      return
    end
    row_end = row_end + W
    vcol = vcol + head
    sbr_vcol = sbr > 0 and vcol or -1
    anchor, full = nil, false
  end
  -- chunks, base: the inline text these cells are, from its cell `base`, to read the one that ends a row
  local function put(n_cells, text, chunks, base)
    local all = n_cells
    if skip > 0 then
      -- a hidden cell moves the virtual column and not the screen's
      local hidden = math.min(skip, n_cells)
      skip, n_cells = skip - hidden, n_cells - hidden
      vcol, row_end = vcol + hidden, row_end + hidden
    end
    while n_cells > 0 do
      if vcol == row_end then
        next_row()
        if stop then return end
      end
      local room = row_end - vcol
      if n_cells < room then
        vcol = vcol + n_cells
        return
      end
      vcol, n_cells, full, row_hl = row_end, n_cells - room, text, nil
      if chunks then
        local blank, hl = rb_hint_cell(chunks, base + all - n_cells - 1)
        full = not blank
        if blank then row_hl = hl end
      end
    end
  end

  -- Inline text: its cells, and where it holds a double-width character its
  -- characters, since that one moves whole over a row end as in the line itself
  local function put_hint(cells, at)
    local text, chunks = hints.text[at], hints.chunks[at]
    if #text == cells then return put(cells, true, chunks, 0) end
    local x = 0
    for _, c in ipairs(vim.fn.split(text, "\\zs")) do
      local w = vim.api.nvim_strwidth(c)
      if w == 2 and skip == 0 and vcol == row_end - 1 then put(1, false) end
      if stop then return end
      put(w, true, chunks, x)
      if stop then return end
      x = x + w
    end
  end

  -- 'linebreak' looks at the line from its first non-break character on
  local first_word = 1
  if ctx.lbr then
    while brk[byte(t, first_word)] do first_word = first_word + 1 end
  end
  -- The cells Neovim gives the break character at i, starting at vcol: it
  -- measures from the virtual column alone, so a row a smooth scroll left short
  -- of its first column can look to it like the row's head
  local function padded(i0, len, natural)
    local size, x = natural, vcol % W
    if x + natural > W or (head and x < head) then
      if not need_head() then return nil end
      size = natural + rb_added(vcol, natural, W, head)
    end
    if i0 < first_word then return size end
    local adj = size - 1
    local colmax = W - adj
    if vcol >= colmax then
      colmax = W
      -- a division that rounds toward zero, as Neovim's
      local q = vcol + (RB_TAB_NEXT_ROW and adj or 0) - colmax
      q = q >= 0 and (q - q % W) / W or -((-q - -q % W) / W)
      colmax = colmax + (q + 1) * W - adj
    end
    local s, sl, prev, v2 = i0, len, byte(t, i0), vcol
    while true do
      s = s + sl
      local c = byte(t, s)
      if not c or not (brk[c] or v2 == vcol or not brk[prev]) then return size end
      if c > 32 and c < 127 and not brk[c] and s >= ascii.from and s <= ascii.to then
        -- a word of one cell characters, as far as it can still fit
        local j, last = s + 1, math.min(ascii.to, s + colmax - v2 - 1)
        while j <= last do
          local d = byte(t, j)
          if d <= 32 or d >= 127 or brk[d] then break end
          j = j + 1
        end
        v2 = v2 + j - s
        s, sl, prev = j - 1, 1, byte(t, j - 1)
      else
        local l2, w2 = char(s)
        if c == 9 then
          if ts then w2 = ts - v2 % ts elseif ctx.tab_ctl then w2 = 2 else return nil end
        end
        v2 = v2 + w2
        prev, sl = c, l2
      end
      if v2 >= colmax then return colmax - vcol + adj end
    end
  end

  local last_i, last_vcol   -- the last character placed whole, and its end
  local lbr = ctx.lbr
  -- 'list' can draw some plain blanks as something else (rb_lcs_blank), and a tab by its "tab" characters
  local lcs, lcs_all, lst = ctx.lcs_blank, ctx.lcs, {}
  -- A tab of `natural` cells that 'linebreak' padded to `total`: with 'list' its cells are the "tab"
  -- characters of 'listchars' (rb_tab_cell), the padding after them blanks.
  local function put_tab(total, natural)
    natural = natural or total
    if not lcs_all then return put(total, false) end
    local t1, t2, t3 = lcs_all.tab1, lcs_all.tab2, lcs_all.tab3
    if natural == 1 then
      put(1, (t3 or t1) ~= " ")
    else
      put(1, t1 ~= " ")
      put(natural - 2, t2 ~= " ")
      put(1, (t3 or t2) ~= " ")
    end
    put(total - natural, false)
  end
  local lane = not ctx.exact and ctx.brk_ascii and not lcs
  local lane_next, plain_to = 1, 0
  local stops, stop_at = hints and hints.at, 1
  if others then
    -- the lane stops at each byte of other text too: the row it is reached on is the walk's to tell
    stops = {}
    for _, p in ipairs(hints and hints.at or {}) do stops[#stops + 1] = p end
    for _, o in ipairs(others) do
      if o.at < n then stops[#stops + 1] = o.at + 1 end
    end
    table.sort(stops)
  end
  while i <= n do
    if vcol == row_end then
      next_row()
      if stop then break end
    end
    if not anchor then anchor = i - 1 end
    row_hl = nil
    if reach and reach[i] then
      for _, o in ipairs(reach[i]) do o.row, o.col = k, vcol - (row_end - W) end
    end
    local moved, wide = false, nil
    if lane and i >= lane_next and skip == 0 then
      local to, to_vcol, filled, placed
      while stops and stops[stop_at] and stops[stop_at] < i do stop_at = stop_at + 1 end
      to, to_vcol, filled, placed, lane_next, plain_to, wide =
        rb_lane(t, n, i, vcol, row_end, row_end % W == 0, ctx, first_word, plain_to, stops and (stops[stop_at] or n + 2) or math.huge)
      if to ~= i then
        moved, i, vcol, full = not wide, to, to_vcol, filled
        if placed then last_i, last_vcol = placed, to_vcol end
      end
    end
    if not moved then
      local hint = hints and hints[i - 1]
      local late = 0
      if hint then
        if skip >= hint then
          -- all of it hidden: Neovim reads the character behind it before it
          -- counts these cells
          skip, late = skip - hint, hint
        else
          put_hint(hint, i - 1)
          if vcol == row_end and not stop then
            next_row()
          elseif not anchor then
            behind = i - 1
          end
          if stop then break end
        end
      end
      local b = byte(t, i)
      local len, w = 1, 1
      if wide then
        len, w = wide, 2
      elseif b < 32 or b >= 127 or i < ascii.from or i > ascii.to then
        len, w = char(i)
        -- a character of several bytes that is partly hidden shows as a filler
        if skip > 0 and len > 1 and w == 1 then w = 2 end
      end
      local ctl_tab = b == 9 and not ts and ctx.tab_ctl
      if b == 9 and not ctl_tab then
        if not ts then
          stop, anchor, full = true, nil, true
          break
        end
        -- from a tab that starts a row or ends over a row end on, what is drawn
        -- can differ from Neovim's columns
        local over = vcol == sbr_vcol or vcol + ts - vcol % ts >= row_end
        unchecked = unchecked or over
        crossed = crossed or over
      end
      -- a blank that 'list' draws as something else is text
      local shows = false
      if b == 32 then shows = (len ~= 1 and ctx.list) or (lcs ~= nil and len == 1 and rb_lcs_blank(t, lcs, i, lst)) end
      if lbr and b < 128 and brk[b] and not brk[byte(t, i + len)] then
        local natural = b == 9 and (ts and ts - vcol % ts or w) or w
        local size = padded(i, len, natural)
        if not size then
          stop, anchor, full = true, nil, true
          break
        end
        local extra = size - 1
        if b == 9 and extra + vcol - row_end + W > W then extra = natural - 1 end
        -- a blank that can pad shows as a plain one, what joins it gone, but with 'list'
        if ctl_tab then
          -- ^I, then the padding
          put(w, true)
          put(extra + 1 - w, false)
        elseif b == 9 then
          put_tab(extra + 1, natural)
        elseif b == 32 and not shows then
          put(extra + 1, false)
        else
          put(1, true)
          put(extra, false)
        end
      elseif b == 9 and not ctl_tab then
        put_tab(ts - (vcol == sbr_vcol and vcol - sbr or vcol) % ts)
      elseif b == 32 and len == 1 and skip == 0 and not shows then
        vcol = vcol + 1
        if vcol == row_end then full = false end
      elseif b == 32 and len == 1 and not shows then
        put(1, false)
      elseif w == 2 and b >= 128 and vcol == row_end - 1 then
        put(1, false)
        put(2, true)
      else
        put(w, true)
      end
      if stop then break end
      vcol, row_end = vcol + late, row_end + late
      last_i, last_vcol = i, vcol
      i = i + len
    end
  end

  if not stop then
    local eol_hint = hints and hints[n]
    -- other text at the line's end is reached there, on the row the line ends in
    local function reached()
      if reach and reach[n + 1] then
        for _, o in ipairs(reach[n + 1]) do o.row, o.col = k, vcol - (row_end - W) end
      end
    end
    if eol_hint or ctx.list_eol > 0 then
      if vcol == row_end then next_row() end
      if not stop then
        anchor = anchor or n
        reached()
        if eol_hint then put_hint(eol_hint, n) end
        if ctx.list_eol > 0 and not stop then put(1, true) end
      end
    else
      reached()
    end
    -- the end of the line is reached before the text at it, and a mark there
    -- that outranks it after it: so text that runs onto a row of its own has
    -- that row's mark at the line's end, in `late`
    if not stop then
      local at, late = anchor or n, nil
      if not anchor and eol_hint then
        if hints.priority[n] < RB_PRIORITY_MAX then at, late = n, hints.priority[n] + 1 else at = nil end
      end
      -- 'list' keeps end-of-line text where it goes without it: the end of line takes the cell before it
      local left = row_end - vcol + ctx.list_eol
      if at == nil and eol and not items and not full then
        -- no mark can outrank the hint: a float, unless a letter of the end-of-line text holds the cell
        local c = { 0 }
        rb_eol_row(c, left, eol, ctx, k)
        if c[1] or c.floats then
          rb_float(out, k, c.floats and c.float_hl and c.float_hl[1] or row_hl, c.floats and c.float_bare and c.float_bare[1])
        end
      else
        local made = #out
        settle(true, at, late, W - left + 1)
        if eol and not items and at and #out == made + 1 then rb_eol_row(out, left, eol, ctx, k) end
      end
    end
  end
  if last_i and last_i <= RB_CHECK_TO and not unchecked
    and vim.fn.virtcol({ ln, last_i }, true, win)[2] ~= last_vcol then
    if ctx.exact then return {} end
    ctx.exact = true
    local again = rb_rows(win, ln, row, t, ctx, hints, eol, others, runs)
    ctx.exact = nil
    return again
  end
  -- The rows of the line as drawn, from its first row (`rows`), and for the view's top line under a smooth
  -- scroll the ones above the first drawn row (`rows_above`): given only for a line where a tab was padded
  -- across a row end and the walk reached the line's end. nvim_win_text_height counts such a line one row more
  -- (or less, from a smooth scroll's start) than is drawn, which puts the floats of a line below it off
  -- (rborder_float.lua); every other line has the rows Neovim counts (R49c).
  if (crossed or (hints and k > 0)) and not stop then
    out.rows = k + 1
    if k0 > 0 then out.rows_above = k0 end
  end
  return out
end

-- Nowrap: one row, the line start carries its mark (Neovim shows it from any
-- leftcol). The window's last column is virtual column left + W; a blank
-- there is no text, unless it carries a mark, and neither is a double-width
-- character that starts there, which shows as a filler.
local function rb_nowrap_row(win, ln, t, ctx, hints, eol)
  local v = ctx.left + ctx.W
  local b = #t > 0 and vim.fn.virtcol2col(win, ln, v) or 0
  local span = b > 0 and vim.fn.virtcol({ ln, b }, true, win) or { 0, 0 }
  if span[2] < v then
    local after = hints and hints[#t]
    if ctx.list_eol > 0 and span[2] + (after or 0) + 1 == v then return {} end
    -- a line that ends left of the window ends at its first cell
    if not after or span[2] + after < v then return rb_one_row(math.min(v - span[2] - (after or 0), ctx.W), eol, ctx) end
    return rb_hint_cell(hints.chunks[#t], v - span[2] - 1) and { 0 } or {}
  end
  local hint = hints and hints[b - 1]
  if hint and v - span[1] < hint then
    return rb_hint_cell(hints.chunks[b - 1], v - span[1]) and { 0 } or {}
  end
  -- past the edge 'extends' takes the last cell
  if ctx.list_extends and (b < #t or span[2] > v) then return {} end
  local c = t:byte(b)
  if c == 32 and (t:byte(b + 1) or 0) >= 128 and (rb_read_step(t, b, ctx.memo.widths) or 2) > 1 then return {} end
  local lcs = ctx.lcs
  if lcs then
    if c == 32 and ctx.lcs_blank and rb_lcs_blank(t, lcs, b, {}) then return {} end
    if c == 9 then
      -- the cell of the tab that stands in the window's last column
      local lead = false
      if lcs.leadtab1 then
        local s = 0
        while t:byte(s + 1) == 32 or t:byte(s + 1) == 9 do s = s + 1 end
        lead = t:byte(s + 1) ~= nil and b <= s
      end
      if rb_tab_cell(lcs, span[2] - span[1] + 1, v - span[1], lead) then return {} end
    end
  end
  if c == 32 or c == 9 or (c >= 128 and span[2] == v + 1 and span[1] == v) then return { 0 } end
  return {}
end

-- The same with text beside the line's own that shares the cell (rb_hints `others`, and the
-- end-of-line text with it): what it leaves in the window's last cell is read by rb_cover.
local function rb_nowrap(win, ln, t, ctx, hints, eol, others)
  if not others then return rb_nowrap_row(win, ln, t, ctx, hints, eol) end
  local res = rb_nowrap_row(win, ln, t, ctx, hints, nil)
  local n = #t
  local vend = (n > 0 and vim.fn.virtcol({ ln, n }, true, win)[2] or 0) + (hints and hints[n] or 0)
  local items = {}
  for _, o in ipairs(others) do
    o.row, o.dc, o.unsure = 0, nil, nil
    if o.kind == "overlay" then
      o.col = (o.at < n and vim.fn.virtcol({ ln, o.at + 1 }, true, win)[1] - 1 or vend) - ctx.left
    end
    items[#items + 1] = o
  end
  for _, e in ipairs(eol or {}) do
    e.kind = "eol"
    items[#items + 1] = e
  end
  table.sort(items, rb_item_order)
  local top, top_hl, unsure, top_bare = rb_cover(items, ctx, 0, true, vend - ctx.left + 1)
  if unsure or top == true then return {} end
  if top == false then
    local out = {}
    rb_float(out, 0, top_hl, top_bare)
    return out
  end
  return res
end

-- The 0-based byte columns of line `row` where a right_align mark draws the
-- border: one per screen row that shows it, each a byte of that row, never
-- more than the window holds (the rows of a long line past the window's
-- height are not drawn, and the walk stops there: the cost of a line is what
-- it shows, not its length). A mark that has to outrank a hint has its priority
-- in the list's `late`, by index (rb_rows).
--   1. a window too narrow for a text area: none.
--   2. fast path, a line that cannot reach the last column: one border at the
--      line start (fewer bytes and inline text than the row has cells and no
--      character that shows wider than its bytes: a control character, or any
--      character outside ASCII, is measured by its cells).
--   3. nowrap: rb_nowrap. Wrap: rb_rows, after the rows a smooth scroll hides
--      (above the view's skipcol), whose marks would stack on the first drawn
--      row. With a tab rb_rows cannot lay out, a line that ends in its first
--      row still has its border.
--   4. a line that a smooth scroll did not move is taken from the last time its
--      text and its marks were walked in this layout, if there was one.
function M._rborder_cols(win, buf, row, ctx)
  local W = ctx.W
  if W < 2 then return {} end
  local t = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local marks
  if row < ctx.top or row > ctx.bot then
    marks = rb_read_marks(buf, row, row)[row]
  elseif ctx.marks then
    marks = ctx.marks[row]
  else
    -- the first few rows of a redraw ask for their own marks (a key typed draws two or three rows: the marks of the
    -- page, tables of details each, would be most of the garbage the key makes); from the fifth row on the page is read
    ctx.mark_rows = (ctx.mark_rows or 0) + 1
    if ctx.mark_rows <= RB_MARK_ROWS then
      marks = rb_read_marks(buf, row, row)[row]
    else
      ctx.marks = rb_read_marks(buf, ctx.top, ctx.bot)
      marks = ctx.marks[row]
    end
  end
  local free = W - ctx.list_eol   -- cells a line can take and leave the last one empty
  local added, special = 0, false
  if marks then added, special = rb_marks_size(marks) end
  -- one scan for what the fast path cannot take as it is: a control character (two cells, or a tab) or a
  -- character outside ASCII (measured by its cells: a question for Neovim, which a line that comes again need
  -- not ask), a line of the second kind with no marks is looked up in the memo first and kept once measured
  local odd = (#t + added < free) and t:find("[%c\128-\255]") or nil
  local fast_key
  if odd and not marks and t:byte(odd) >= 128 and not (row == ctx.top and ctx.skip > 0) then
    fast_key = rb_key(t, nil)
    local kept = ctx.memo.cols[fast_key]
    if kept then return kept end
  end
  if #t + added < free and (not odd or (t:byte(odd) >= 128 and not t:find("%c", odd))) then
    local wide = odd
    local used = (wide and vim.fn.strdisplaywidth(t) or #t) + added
    if used < free then
      if not special then
        if fast_key then rb_remember(ctx.memo, fast_key, RB_ONE_MARK) end
        return RB_ONE_MARK
      end
      -- inside a step inline text is not drawn: where end-of-line text starts is the walk's to say
      if not (wide and added > 0) then
        local _, eol, _, others = rb_hints(marks, W, used)
        if not others then return rb_one_row(math.min(W - used + ctx.left, W), eol, ctx) end
      end
    end
  end
  local hints, eol, sig, others
  if marks then hints, eol, sig, others = rb_hints(marks, W) end
  local ln = row + 1
  if not ctx.wrap then return rb_nowrap(win, ln, t, ctx, hints, eol, others) end
  if not ctx.ts and not hints and t:find("\t", 1, true) then
    local used = vim.fn.virtcol({ ln, "$" }, false, win) - 1
    if used < free and not others then return rb_one_row(W - used, eol, ctx) end
  end
  -- the concealed text of a line that wraps names it in the memo, as its marks do
  local runs
  local cc = ctx.conceal
  if cc and not cc.none and not (row == ctx.top and ctx.skip > 0) then
    runs = BC.line(cc, row, t)
    if runs then sig = (sig or "") .. BC.sig(runs) end
  end
  if ctx.warm and (sig or #t > RB_MEMO_LINE) then return {} end
  -- While the statuscolumn width is the bare number width, the columns Neovim answers are for a text width that
  -- is not drawn, and a walk of a wrapped line reads them: a line the memo has for the real layout (`transient`
  -- keys it as GUTTER) is as it was, any other gets no mark now and a redraw (`repaint`) once the width is back,
  -- which the lines already drawn are not given by Neovim again.
  if ctx.transient then
    local cols = not (row == ctx.top and ctx.skip > 0) and ctx.memo.cols[rb_key(t, sig)] or nil
    if cols then return cols end
    ctx.repaint = true
    return RB_NONE
  end
  if row == ctx.top and ctx.skip > 0 then
    return rb_rows(win, ln, row, t, ctx, hints, eol, others)
  end
  local memo = ctx.memo
  local key = rb_key(t, sig)
  local cols = memo.cols[key]
  if not cols then
    -- A redraw's walk has a budget (D12): once the walks of this redraw have taken it, a line the memo lacks is left
    -- for the redraw that follows. What counts is the border's own time: Neovim draws the rows between two lines, and
    -- at a large window that alone takes a good part of a millisecond, which no walk can give back.
    if ctx.t0 then
      if (ctx.spent or 0) >= (ctx.budget or M._rborder_budget_ns or RB_REDRAW_BUDGET) then
        return RB_PENDING
      end
      local w0 = vim.uv.hrtime()
      cols = rb_rows(win, ln, row, t, ctx, hints, eol, others, runs)
      ctx.spent = (ctx.spent or 0) + (vim.uv.hrtime() - w0)
    else
      cols = rb_rows(win, ln, row, t, ctx, hints, eol, others, runs)
    end
    rb_remember(memo, key, cols)
  end
  return cols
end

local function rb_warn(err)
  if rb_warned then return end
  rb_warned = true
  log.warn("right border: " .. tostring(err))
end

local function rb_cell_at(ranges, row)
  local lo, hi = 1, #ranges
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local r = ranges[mid]
    if row < r.start then
      hi = mid - 1
    elseif row >= r.stop then
      lo = mid + 1
    else
      return mid
    end
  end
end

-- Walking ahead. A line the memo has never seen costs a walk, and a page of new
-- text at the largest windows (380x100, Thai or tab separated Chinese: 5 to 6 ms)
-- goes past the 4 ms a scroll has for the right border, as a whole page of it
-- does when <C-f> moves on (half a page scrolled is half seen already). What a
-- line came to costs a table lookup, so after a redraw the lines of the code
-- cells are walked in idle time, in slices, nearest the view first, before a
-- scroll asks for them. One pass per window starts from the view when a redraw
-- finds nothing walked there (rb_warm_note). It stops when both ends of the
-- notebook are reached, when it has added half the memo or the memo is nearly
-- full (a pass never clears the memo, so a notebook larger than the memo is not
-- walked over and over; a view that goes past where a pass stopped starts another
-- from there, which can add as much again until the memo is full), or when its
-- window, buffer or layout goes. A key waits behind at most one slice, and every
-- redraw puts the next slice off, so a held key or a busy render is never slowed.
local RB_WARM_SLICE = 500000           -- ns of walking at a time: what a key can wait behind
local RB_WARM_WAIT = 20                -- ms after the last redraw before a pass's first slice
local RB_WARM_IDLE = 300               -- ms the same for a pass that only looks over an edited notebook
local RB_WARM_GAP = 2                  -- ms between slices
local RB_WARM_BLOCK = 64               -- rows a slice takes under one context (one _rborder_ctx)
local RB_WARM_SIZE = RB_MEMO_SIZE / 2  -- bytes of lines one pass may add to the memo
M._rborder_warm_on = true              -- a test turns the warm-up off to count walks
M._rborder_passes = 0                  -- passes started, which a test reads
-- rb_passes[win]: the pass of a window, { buf, memo, boxed, tick, top, wait, down, up, below, added, clears, done }
-- (memo the id of the layout's memo, so a pass never keeps one alive, down and up the next rows to
-- walk each way, below which way goes next, added and clears the memo's counters when it began);
-- rb_pending: a pass has work left; rb_wait: the wait of the newest
local rb_passes, rb_pending, rb_timer, rb_wait = {}, false, nil, RB_WARM_WAIT
-- rb_complete[win]: the rows a redraw left pending and no slice has walked yet (D12b, see the provider)
local rb_complete = {}
local rb_warm_tick

local function rb_warm_arm(ms)
  rb_timer = rb_timer or vim.uv.new_timer()
  rb_timer:start(ms, 0, rb_warm_tick)
end

function M._rborder_warming() return rb_pending end
-- the wait, in ms, of the newest pass, which a test reads
function M._rborder_warm_wait() return rb_wait end

-- Walk blocks of RB_WARM_BLOCK rows, below and above the view in turn (a block that the
-- deadline cuts short counts as taken: the next slice goes the other way), nearest first,
-- until the deadline: exactly the rows the provider draws (a boxed cell's source lines,
-- never an output or a rendered markdown cell), each through _rborder_cols with
-- ctx.warm so that what the memo would not keep, and a line with marks, which may
-- not stand when it is drawn, is not walked. A pass is done when both ends are
-- reached, RB_WARM_SIZE is added or the memo is nearly full, or the layout is not
-- the one it began in.
local function rb_warm_rows(win, p, deadline, last)
  while vim.uv.hrtime() < deadline do
    local down
    if p.down > last then
      down = false
    elseif p.up < 0 then
      down = true
    else
      down = p.below
    end
    if not down and p.up < 0 then p.done = true return end
    local from = down and p.down or p.up
    local to = down and math.min(from + RB_WARM_BLOCK - 1, last) or math.max(from - RB_WARM_BLOCK + 1, 0)
    local ctx = M._rborder_ctx(win, p.buf, math.min(from, to), math.max(from, to))
    if ctx.memo.id ~= p.memo or not ctx.nb then p.done = true return end
    ctx.skip, ctx.warm = 0, true
    for row = from, to, down and 1 or -1 do
      if rb_memo_added - p.added > RB_WARM_SIZE or rb_memo_size + RB_MEMO_LINE + 128 >= RB_MEMO_SIZE then
        p.done = true
        return
      end
      local idx = rb_cell_at(ctx.ranges, row)
      local cell = idx and ctx.nb.cells[idx]
      if cell and ctx.nb._rborder[cell.id] then M._rborder_cols(win, p.buf, row, ctx) end
      if down then p.down = row + 1 else p.up = row - 1 end
      if vim.uv.hrtime() >= deadline then
        p.below = not p.below   -- the next slice goes the other way: a slice is shorter than a block
        return
      end
    end
    p.below = not p.below
  end
end

-- One slice of the first window with a pass not done (passes of closed windows, deleted
-- buffers and windows now showing another buffer are dropped); false when none is left.
function M._rborder_warm_step()
  local win, p
  for w, q in pairs(rb_passes) do
    if not vim.api.nvim_win_is_valid(w) or not vim.api.nvim_buf_is_valid(q.buf)
      or vim.api.nvim_win_get_buf(w) ~= q.buf then
      rb_passes[w] = nil
    elseif not q.done then
      win, p = w, q
      break
    end
  end
  if not p then
    rb_pending = false
    return false
  end
  local ok, err = pcall(rb_warm_rows, win, p, vim.uv.hrtime() + RB_WARM_SLICE,
    vim.api.nvim_buf_line_count(p.buf) - 1)
  if not ok then
    rb_warn(err)
    p.done = true
  end
  rb_warm_arm(RB_WARM_GAP)
  return true
end

-- What the timer brings. A redraw that got in after the timer fired has armed it again, for
-- later: then this one is put off too, and that timer brings the slice.
local function rb_warm_due()
  if rb_timer:is_active() then return end
  -- rows a redraw left pending are walked first: the idle pass waits for them
  if next(rb_complete) ~= nil then
    rb_warm_arm(RB_WARM_GAP)
  else
    M._rborder_warm_step()
  end
end
rb_warm_tick = vim.schedule_wrap(rb_warm_due)

-- From on_win with the view (rows top to bot). Warm-up off or nowrap (which keeps no memo):
-- no pass. No pass for this window, or one for another buffer, layout or set of boxed
-- cells (nb._rborder_sig: a markdown cell's edit box adds one): a new pass from the view,
-- after RB_WARM_WAIT. The same top: nothing, so typing starts nothing (a changed line is
-- walked as it is drawn). A moved top, the pass done, the text unchanged, the memo not
-- cleared since and the view at least a window's height inside what it walked: nothing,
-- so scrolling through walked text costs nothing. Anything else (an edit since, a far jump,
-- a pass cut short): a new pass from the view. After an edit it waits RB_WARM_IDLE (it finds
-- the changed lines and looks up the rest, never between a typist's keys); with the text as
-- it was (a view that went past what a pass that hit its size limit had reached, a far jump)
-- it waits RB_WARM_WAIT, so the page after the next key is walked before the key comes; a
-- pass still running keeps the wait it had.
local function rb_warm_note(win, buf, top, bot, ctx, nb)
  if not M._rborder_warm_on or not ctx.wrap then
    rb_passes[win] = nil
    return
  end
  local p = rb_passes[win]
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local wait = RB_WARM_WAIT
  if p and p.buf == buf and p.memo == ctx.memo.id and p.boxed == nb._rborder_sig then
    if p.top == top then return end
    local last = vim.api.nvim_buf_line_count(buf) - 1
    if p.done and p.tick == tick and p.clears == rb_memo_clears
      and (p.up < 0 or top - ctx.H > p.up) and (p.down > last or bot + ctx.H < p.down) then
      p.top = top
      return
    end
    if p.done and p.tick ~= tick then
      wait = RB_WARM_IDLE
    elseif not p.done then
      wait = p.wait
    end
  end
  M._rborder_passes = M._rborder_passes + 1
  -- from the view's own edge rows: the bot Neovim gives is a guess, and the row after the last
  -- one drawn may not have been, and a top cut by a smooth scroll is walked as drawn but not kept
  rb_passes[win] = { buf = buf, memo = ctx.memo.id, boxed = nb._rborder_sig, tick = tick, top = top, wait = wait,
    down = bot, up = top, below = true, added = rb_memo_added, clears = rb_memo_clears, done = false }
  rb_pending, rb_wait = true, wait
end

-- The windows a redraw just ended asks to have drawn again: those with a line left for it (`repaint`) or, while
-- the statuscolumn width was the bare number width, with floats placed from the API's counts of rows (BF.active).
-- A redraw asked for is not asked for again when it was transient too (it would only repeat): the window
-- is left as it is until the next one, and asked for again after that. `ctxs` is the window -> context table of
-- the redraw; a window asked for that has closed since is forgotten.
local rb_repainted = {}
local function rb_repaint_wins(ctxs)
  local again
  for win in pairs(rb_repainted) do
    if not ctxs[win] and not vim.api.nvim_win_is_valid(win) then rb_repainted[win] = nil end
  end
  for win, ctx in pairs(ctxs) do
    if ctx.repaint or (ctx.transient and BF.active(win)) then
      if rb_repainted[win] then
        rb_repainted[win] = nil
      else
        rb_repainted[win] = true
        again = again or {}
        again[#again + 1] = win
      end
    else
      rb_repainted[win] = nil
    end
  end
  return again
end
M._rborder_repaint_wins = rb_repaint_wins
M._rborder_repainted = rb_repainted

-- What a border's mark is set with, by highlight: a page takes one per row, on every
-- keystroke. The priority is the only thing that changes.
local rb_mark_opts = {}
-- When the last key came (vim.on_key sees every one): a redraw soon after one is a keystroke's and has the
-- smaller walk budget.
local rb_key_at = 0
vim.on_key(function() rb_key_at = vim.uv.hrtime() end, vim.api.nvim_create_namespace("jupynvim.notebook.rborder.keys"))
-- The rows a redraw left pending (D12b). Past its budget a redraw leaves the lines the memo lacks (RB_PENDING) and
-- on_end queues them here, one range per window (a second queue before the first is walked widens it). Idle slices of
-- at most M._rborder_complete_slice_ns walk them, as one redraw would, into the memo, none while a key came within
-- RB_TYPING_WINDOW (a typist's keys are never kept waiting behind them: the slice looks again when the window is
-- over), and when a window's range is walked one redraw of exactly those rows draws them, every line a memo hit.
-- rb_complete[win] = { buf, memo, sig, lo, hi, at }: the layout's memo and the boxed set the rows were pending in (a
-- layout or boxed-set change drops the range: the redraw it brings walks what it needs), at the next row to walk.
M._rborder_complete_slice_ns = 1000000 -- ns of walking in a slice (B7); a test lowers it to count the slices
local rb_complete_timer
M._rborder_completion_slices = 0       -- slices run, which a test reads
-- a test's key: what vim.on_key stamps (a redraw soon after one has the typing budget, a slice waits for it to pass)
function M._rborder_key_at(ago_ns) rb_key_at = vim.uv.hrtime() - (ago_ns or 0) end
-- the queued ranges, copied, which a test reads
function M._rborder_queued()
  local out = {}
  for win, q in pairs(rb_complete) do out[win] = { lo = q.lo, hi = q.hi, at = q.at } end
  return out
end
-- a completion is under way: rows queued and not yet drawn
function M._rborder_completing() return next(rb_complete) ~= nil end
local rb_complete_run, rb_complete_step

M._rborder_complete_auto = true        -- a test sets it false to walk the queue by hand (_rborder_complete_step)
local function rb_complete_arm(ms)
  if not M._rborder_complete_auto then return end
  if not rb_complete_timer then
    rb_complete_timer = vim.uv.new_timer()
  end
  rb_complete_timer:start(ms, 0, rb_complete_run)
end
-- The next slice runs on the next turn of the event loop, by a timer of no delay and not by vim.schedule: a chain of
-- scheduled callbacks is processed to its end before the loop reads input, so a key typed meanwhile would wait for all
-- of it, and a timer turns the loop once between two slices (a key typed is read, and then stops the slices).
local function rb_complete_kick()
  rb_complete_arm(0)
end

-- The lines of a queued range from q.at on that the memo lacks, walked as a redraw walks them (with the marks the
-- lines have now), until the deadline.
local function rb_complete_rows(win, q, deadline)
  local ctx = M._rborder_ctx(win, q.buf, q.lo, q.hi)
  if ctx.memo.id ~= q.memo or not ctx.nb or ctx.nb._rborder_sig ~= q.sig then
    q.at = q.hi + 1
    q.stale = true
    return
  end
  ctx.skip = 0
  local last = vim.api.nvim_buf_line_count(q.buf) - 1
  for row = q.at, math.min(q.hi, last) do
    local idx = rb_cell_at(ctx.ranges, row)
    local cell = idx and ctx.nb.cells[idx]
    if cell and ctx.nb._rborder[cell.id] then M._rborder_cols(win, q.buf, row, ctx) end
    q.at = row + 1
    if vim.uv.hrtime() >= deadline then return end
  end
  q.at = q.hi + 1
end

-- One slice. A key within RB_TYPING_WINDOW: none, and the next look is when its window is over; false then. The
-- range of a window that is walked to its end is drawn by one redraw of exactly its rows.
rb_complete_step = function()
  if next(rb_complete) == nil then return false end
  local since = vim.uv.hrtime() - rb_key_at
  if since < RB_TYPING_WINDOW then
    rb_complete_arm(math.ceil((RB_TYPING_WINDOW - since) / 1e6) + 1)
    return false
  end
  M._rborder_completion_slices = M._rborder_completion_slices + 1
  local deadline = vim.uv.hrtime() + M._rborder_complete_slice_ns
  local redraw
  for win, q in pairs(rb_complete) do
    if not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(q.buf) and vim.api.nvim_win_get_buf(win) == q.buf) then
      rb_complete[win] = nil
    else
      local ok, err = pcall(rb_complete_rows, win, q, deadline)
      if not ok then
        rb_warn(err)
        q.at, q.stale = q.hi + 1, true
      end
      if q.at > q.hi then
        rb_complete[win] = nil
        if not q.stale then
          redraw = redraw or {}
          redraw[#redraw + 1] = { win, q.lo, q.hi }
        end
      end
    end
    if vim.uv.hrtime() >= deadline then break end
  end
  if redraw then
    for _, r in ipairs(redraw) do
      -- one redraw of exactly the rows the walks left (it walks nothing: every line is a memo hit). Neovim draws a range
      -- of a window again only when it starts above the window's botline, the first line not shown whole: a range of
      -- the line shown in part at the window's end ('display' lastline) alone would be dropped, and its rows would
      -- wait for another redraw to get their border. Such a range starts at the last line shown whole. (A window whose
      -- first line is taller than the window counts that line as shown: line("w$") is never below the topline.)
      M._rborder_pending_redraws = M._rborder_pending_redraws + 1
      local lo = r[2]
      local okw, whole = pcall(vim.fn.line, "w$", r[1])
      if okw and whole >= 1 and lo == whole then lo = whole - 1 end
      pcall(vim.api.nvim__redraw, { win = r[1], range = { lo, r[3] + 1 } })
    end
  end
  if next(rb_complete) ~= nil then rb_complete_kick() end
  return true
end
M._rborder_complete_step = rb_complete_step
rb_complete_run = vim.schedule_wrap(rb_complete_step)
-- What each notebook window was last drawn with (on_win): its buffer, the cursor's line and rb_rng's `moved`
local rb_seen = {}
local rb_provider = {
  -- Each cycle of redraws is one: its calls share the cell widths table (rb_cellwidths). Returns nothing: false
  -- would skip the provider.
  on_start = function()
    rb_cycle = rb_cycle + 1
    rb_in_cycle = true
  end,
  -- a window that shows a notebook with boxed cells
  on_win = function(_, win, buf, top, bot)
    -- the topline's own gutter (CellMode._stc_top): for every window drawn, before any early return
    local stc = package.loaded["jupynvim.notebook.cellmode"]
    if stc then stc._stc_top[win], stc._stc_at[win], stc._stc_measure[win] = top + 1, nil, nil end
    local nb = Notebook.get(buf)
    if not (nb and nb._rborder and next(nb._rborder)) then
      BF.idle(win)
      return false
    end
    local ok, ctx = pcall(M._rborder_ctx, win, buf, top, bot, true)
    if not ok then
      rb_warn(ctx)
      rb_ctx[win] = nil
      BF.idle(win)
      return false
    end
    local now = vim.uv.hrtime()
    ctx.t0 = now
    ctx.budget = M._rborder_budget_ns or (now - rb_key_at < RB_TYPING_WINDOW and RB_TYPING_BUDGET or RB_REDRAW_BUDGET)
    rb_ctx[win] = ctx
    -- which line a filler row drawn with no on_line is under (CellMode._stc_at): the ones before any line are above the
    -- topline in a redraw that goes through every gutter, else under the last line
    if stc then
      local wo, get = { win = win }, vim.api.nvim_get_option_value
      local cur, count = vim.api.nvim_win_get_cursor(win)[1], vim.api.nvim_buf_line_count(buf)
      local moved = rb_rng[buf] and rb_rng[buf].moved
      local seen = rb_seen[win]
      if not seen then
        seen = {}
        rb_seen[win] = seen
      end
      local every = seen.buf ~= buf
      if not every and get("relativenumber", wo) then
        every = seen.cur ~= cur or seen.moved ~= moved
      elseif not every and get("number", wo) then
        every = seen.moved ~= moved
      end
      seen.cur, seen.moved, seen.buf = cur, moved, buf
      stc._stc_measure[win] = ctx.transient or nil
      stc._stc_rest[win] = not every and count or nil
      stc._stc_at[win] = -(every and ctx.topfill > 0 and top or count)
    end
    rb_warm_note(win, buf, top, bot, ctx, nb)
    BF.begin(win, ctx)
  end,
  on_line = function(_, win, buf, row)
    local ctx = rb_ctx[win]
    if not ctx then return end
    local stc = package.loaded["jupynvim.notebook.cellmode"]
    if stc then stc._stc_at[win] = row + 1 end
    -- the cell whose source holds the row (ranges are in order)
    local idx = rb_cell_at(ctx.ranges, row)
    local cell = idx and ctx.nb.cells[idx]
    local hl = cell and ctx.nb._rborder[cell.id]
    if not hl then
      BF.note(win, row, nil, ctx)
      return
    end
    local ok, cols = pcall(M._rborder_cols, win, buf, row, ctx)
    if not ok then
      rb_warn(cols)
      BF.note(win, row, nil, ctx)
      return
    end
    if cols.pending then
      -- left for the redraw on_end asks for: no border now, and no float
      ctx.pending_lo = math.min(ctx.pending_lo or row, row)
      ctx.pending_hi = math.max(ctx.pending_hi or row, row)
      BF.note(win, row, nil, ctx)
      return
    end
    BF.note(win, row, cols, ctx, hl)
    local opts = rb_mark_opts[hl]
    if not opts then
      opts = { ephemeral = true, virt_text = { { RB_CHAR, hl } }, virt_text_pos = "right_align", hl_mode = "combine" }
      rb_mark_opts[hl] = opts
    end
    for i, col in ipairs(cols) do
      opts.priority = cols.late and cols.late[i] or RB_PRIORITY
      vim.api.nvim_buf_set_extmark(buf, M._rborder_ns, row, col, opts)
    end
  end,
  -- no context outlives its redraw
  on_end = function()
    rb_in_cycle = false
    local stc = package.loaded["jupynvim.notebook.cellmode"]
    if stc then
      local tops = stc._stc_top
      for w in pairs(tops) do
        tops[w], stc._stc_at[w], stc._stc_rest[w], stc._stc_measure[w] = nil, nil, nil, nil
      end
    end
    for w in pairs(rb_seen) do
      if not rb_ctx[w] and not vim.api.nvim_win_is_valid(w) then rb_seen[w] = nil end
    end
    local again = rb_repaint_wins(rb_ctx)
    local queued
    for win, ctx in pairs(rb_ctx) do
      if ctx.pending_lo then
        local q = rb_complete[win]
        if q and q.buf == ctx.nb.buf and q.memo == ctx.memo.id then
          q.lo, q.hi, q.at = math.min(q.lo, ctx.pending_lo), math.max(q.hi, ctx.pending_hi), math.min(q.lo, ctx.pending_lo)
        else
          rb_complete[win] = { buf = ctx.nb.buf, memo = ctx.memo.id, sig = ctx.nb._rborder_sig,
            lo = ctx.pending_lo, hi = ctx.pending_hi, at = ctx.pending_lo }
        end
        queued = true
      end
    end
    rb_ctx = {}
    BF.finish()
    -- the lines this redraw left (D12b) are walked in idle slices, then drawn by one redraw of exactly their rows
    if queued and not (rb_complete_timer and rb_complete_timer:is_active()) then rb_complete_kick() end
    if again then
      -- a window drawn while the statuscolumn width was the bare number width is drawn again
      vim.schedule(function()
        for _, win in ipairs(again) do
          if vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim__redraw, { win = win, valid = false }) end
        end
      end)
    end
    if rb_pending then rb_warm_arm(rb_wait) end
  end,
}

-- All of this stays in the interpreter. On some starts of the prebuilt Neovim
-- for macOS arm64 the JIT finishes no trace at all, and code it keeps trying
-- to trace runs many times slower than interpreted: a page of wrapped lines
-- then passes the redraw budget. Interpreted, the walk meets it on every start.
if jit then
  for _, fn in ipairs({ rb_breakat, rb_memo, rb_remember, rb_key, rb_repaint_wins, rb_read_marks, rb_size, rb_added, rb_chars, rb_marks_size, rb_hints, rb_hint_cell, rb_listchars, rb_lcs_blank, rb_tab_cell, rb_hl_key, rb_tab_pad, rb_virt_cell, rb_virt_width, rb_float, rb_cover, rb_item_order, rb_nowrap_row, rb_briopt, rb_formula_head, rb_vts,
    rb_eol_row, rb_one_row,
    rb_head, rb_asked_head, rb_line_head, rb_start, rb_cells, rb_read_step, rb_step, rb_split, rb_after_lam_known, rb_joins, rb_lane, rb_rows, rb_nowrap,
    rb_cell_at, rb_warm_arm, rb_warm_rows, rb_warm_due, rb_warm_note, M._rborder_warm_step, M._rborder_warming, M._rborder_warm_wait,
    M._rborder_forget,
    M._rborder_ctx, M._rborder_cols, rb_cellwidths, rb_ranges, rb_rng_edit, rb_provider.on_start, rb_provider.on_win, rb_provider.on_line, rb_provider.on_end }) do
    jit.off(fn, true)
  end
end

M._rborder_provider = rb_provider    -- test hook: a spec drives the callbacks as a redraw does
vim.api.nvim_set_decoration_provider(M._rborder_ns, rb_provider)

-- While any cell is busy, refresh ~2×/s so the execution bar's elapsed
-- time ticks like VSCode's.
local function manage_busy_ticker(nb)
  local any_busy = false
  for _, c in ipairs(nb.cells) do
    local st = nb.cell_state[c.id]
    if st and st.exec_state == "busy" then any_busy = true; break end
  end
  if any_busy and not nb._tick_timer then
    nb._tick_timer = vim.uv.new_timer()
    nb._tick_timer:start(500, 500, vim.schedule_wrap(function()
      -- closed: nothing draws it, and a render that does not run cannot stop this
      if not vim.api.nvim_buf_is_loaded(nb.buf) then
        if nb._tick_timer then nb._tick_timer:stop(); nb._tick_timer:close(); nb._tick_timer = nil end
        return
      end
      M.refresh(nb, vim.fn.bufwinid(nb.buf), { exec_tick = true })
    end))
  elseif not any_busy and nb._tick_timer then
    nb._tick_timer:stop()
    nb._tick_timer:close()
    nb._tick_timer = nil
  end
end

-- What a cell's rows read when Neovim draws them, other than the marks a render writes (those redraw their own
-- lines): the selection bar and the numbers of the statuscolumn (sel, anchor), the right border's color and
-- whether the cell has one (hl: the border provider reads nb._rborder, which is the busy color while the cell runs),
-- and where its rows end (olen). nb._gut[cell.id] keeps what the last render saw;
-- a cell whose record differs, or has none, is drawn again, by the one range of lines its rows are on (the line
-- after its last holds the rows below its last line). A change to which cells are boxed (nb._rborder_sig) redraws
-- the whole buffer, as the right border's walks and the floats depend on all of it. Records of cells gone are
-- dropped. M._gut_redraws counts the calls, which a test reads.
M._gut_redraws = 0
local function redraw_changed(nb, ranges, sel_idx, edit_idx, whole)
  local buf = nb.buf
  local line_count = vim.api.nvim_buf_line_count(buf)
  local old = nb._gut or {}
  local new = {}
  local positions = require("jupynvim.notebook.cellmode").get_positions(buf)
  local lo, hi
  for i, r in ipairs(ranges) do
    local cell = nb.cells[i]
    if cell then
      local pos = positions[i]
      local line = pos and pos[1] - 1
      local g = old[cell.id]
      local changed = false
      if g then old[cell.id] = nil else g, changed = {}, true end
      local sel, edit = i == sel_idx, i == edit_idx
      -- (the color is the busy one exactly while the cell runs, and a cell has a border exactly when it is code or being
      -- edited: both are in it, so the cell's type, its busy state and whether it is boxed are not kept apart; the edited
      -- cell's anchor is -2, so that it is not kept apart either, and the length of the source is part of the length with
      -- the output)
      local hl = nb._rborder[cell.id] or false
      -- the line the gutter counts from: the cell's saved position, except in the cell being edited, whose gutter
      -- counts from the live cursor, which Neovim draws again as it moves (-2: no saved position is read)
      local anchor = edit and -2 or (line and line >= r.start and line < r.stop and line - r.start or -1)
      local olen = (r.out_stop or r.stop) - r.start
      if g.sel ~= sel or g.hl ~= hl or g.anchor ~= anchor or g.olen ~= olen then changed = true end
      g.sel, g.hl, g.anchor, g.olen = sel, hl, anchor, olen
      new[cell.id] = g
      if changed and not whole then
        local a, b = r.start, math.min((r.out_stop or r.stop) + 1, line_count)
        if a >= b then
          -- no line of it in the buffer
        elseif hi and a <= hi then
          hi = math.max(hi, b)
        else
          if hi then
            M._gut_redraws = M._gut_redraws + 1
            pcall(vim.api.nvim__redraw, { buf = buf, range = { lo, hi } })
          end
          lo, hi = a, b
        end
      end
    end
  end
  nb._gut = new
  if whole then
    M._gut_redraws = M._gut_redraws + 1
    pcall(vim.api.nvim__redraw, { buf = buf, range = { 0, line_count } })
  elseif hi then
    M._gut_redraws = M._gut_redraws + 1
    pcall(vim.api.nvim__redraw, { buf = buf, range = { lo, hi } })
  end
end

-- The marks the last render kept, set (new or changed), moved and deleted, which a test reads
function M._md_stats(nb) return nb._md and nb._md.stats end

-- The rows of the notebook's diagnostics by the index of the cell they are in: { [i] = { { row, rows }, ... } }, by row.
-- One whose line is no cell's source now (its text was cut, and the server has not answered yet) shows nowhere. nil when
-- there are none, as in every notebook without `virtual_lines`.
local function diagnostic_rows(nb, ranges)
  local ok, err = pcall(Diag.take_rows, nb)
  if not ok then
    require("jupynvim.log").warn("the rows of the diagnostics could not be read: " .. tostring(err))
  end
  local list = nb._diag_rows
  if not (list and list[1]) then return nil end
  local out, i = {}, 1
  for _, e in ipairs(list) do
    while ranges[i] and e.row >= ranges[i].stop do i = i + 1 end
    if not ranges[i] then break end
    if e.row >= ranges[i].start then
      out[i] = out[i] or {}
      table.insert(out[i], e)
    end
  end
  return out
end

-- The actual render: put the frame extmarks at the window's CURRENT width
-- (only those that changed are written: markdiff.lua). Synchronous, so callers can run it before a
-- redraw (no flash). Idempotent: it always reads live geometry.
local function do_render(nb, win, opts)
  local buf = nb.buf
  -- Closed, or being read again, or replaced: the buffer does not hold this
  -- notebook.
  if not vim.api.nvim_buf_is_loaded(buf) or nb.reloading then return end
  M._render_n = (M._render_n or 0) + 1
  BF.attach(buf)
  local fill_before, tops = fill_above(buf, 1), views_at_top(buf)

  -- Geometry must come from a window CURRENTLY showing this buffer (not a
  -- float, and not a stale handle captured while a transient split briefly
  -- showed it). textoff = the statuscolumn gutter; width = full window.
  local CellMode = require("jupynvim.notebook.cellmode")
  local function is_float(w)
    local ok, cfg = pcall(vim.api.nvim_win_get_config, w)
    return ok and cfg.relative ~= nil and cfg.relative ~= ""
  end
  local function shows_buf(w)
    return vim.api.nvim_win_is_valid(w) and not is_float(w)
      and vim.api.nvim_win_get_buf(w) == buf
  end
  if not (win and shows_buf(win)) then
    win = nil
    for _, w in ipairs(vim.fn.win_findbuf(buf)) do
      if not is_float(w) then win = w; break end
    end
    win = win or vim.api.nvim_get_current_win()
  end
  -- gut = the statuscolumn (left frame) width. jupynvim FIXES this at
  -- CellMode.GUTTER and forces signcolumn=no for notebook windows, so the
  -- gutter is always exactly GUTTER cells. Do NOT read info.textoff: right
  -- after a layout change (terminal split, explorer, popup) it transiently
  -- reports the bare numberwidth before the statuscolumn is re-evaluated, which
  -- drew the header/footer ~3 columns too far left and left them misaligned
  -- with the source rows' │ edge (reproduced via a terminal-split capture).
  -- GUTTER is the true, stable width and never moves under us.
  local geom = { gut = CellMode.GUTTER, width = 80, total_w = 87, text_w = 80 }
  if win and vim.api.nvim_win_is_valid(win) then
    local info = vim.fn.getwininfo(win)[1]
    if info then
      geom.total_w = info.width
      geom.width = math.max(info.width - geom.gut, 30)
      -- The text area, where a row that is not over the gutter (the blank
      -- row under a cell's last line) ends: the window less what Neovim
      -- gives the statuscolumn. A textoff below GUTTER is the transient
      -- value warned about above and is ignored; a larger one is a real
      -- 'numberwidth' and a narrower text area.
      geom.text_w = info.width - math.max(info.textoff, geom.gut)
    end
  end

  local ranges = CellMode.ranges(buf)
  local sel_idx = CellMode.selected_idx(buf)
  local edit_idx = (not CellMode.is_command(buf)) and sel_idx or nil

  -- One synchronous pass so no half-state is ever shown: every mark is put, and only the ones that differ from the
  -- last pass are written (markdiff.lua); the rest stay where they are, and Neovim draws what a write changed.
  -- Nothing in the pass waits: what does (the images' requests) runs after it.
  geom.after = {}
  MD.begin(nb)
  nb._rborder = {}   -- the right border's color per boxed cell, set below
  nb._lead_rows = {} -- the rows inside the frame under each boxed cell's last line, set below
  geom.diag = diagnostic_rows(nb, ranges)
  for i, r in ipairs(ranges) do
    local cell = nb.cells[i]
    if cell then
      local ok, err = pcall(render_cell, nb, cell, r, geom, win, i,
        i == sel_idx, i == edit_idx)
      if not ok then
        require("jupynvim.log").warn("render_cell failed for cell " .. tostring(i) .. ": " .. tostring(err))
      end
    end
  end
  clear_separators(nb, ranges)
  MD.finish(nb)
  local boxed = 0
  for _ in pairs(nb._rborder) do boxed = boxed + 1 end
  local edited = edit_idx and nb.cells[edit_idx]
  local sig = boxed .. ":" .. tostring(edited and edited.cell_type == "markdown" and edited.id or nil)
  local sig_changed = nb._rborder_sig ~= sig
  nb._rborder_sig = sig
  -- The view follows the rows above line 1 before anything is drawn: the
  -- gutter's redraw below paints at once (nvim__redraw of a range flushes), and
  -- a paint at the old topfill showed an open without the first cell's top
  -- border, which came with the next paint and moved the notebook down a row.
  local fill_after = fill_above(buf, 1)
  if fill_after ~= fill_before then follow_fill(tops, fill_before, fill_after) end
  redraw_changed(nb, ranges, sel_idx, edit_idx, sig_changed)
  manage_busy_ticker(nb)
  local after = geom.after
  geom.after = nil
  local function send_images()
    for _, fn in ipairs(after) do
      local ok, err = pcall(fn)
      if not ok then
        require("jupynvim.log").warn("render: an image request failed: " .. tostring(err))
      end
    end
  end
  if ((opts and opts.defer_images) or nb._images_deferred) and #after > 0 then
    -- The first frame of an open is painted before any picture is sent: the
    -- requests wait for their answers (or run a converter) and nothing needs
    -- them to be answered before the first paint. A render made before those
    -- requests went out (a split in the same turn as the open, whose layout
    -- handler renders at once) defers its own too: a request's wait inside it
    -- would run the main loop in the middle of the command that split, and
    -- what that runs (the duplicate window check of the notebook's buffer)
    -- would find the half-done layout.
    nb._images_deferred = true
    vim.schedule(function()
      nb._images_deferred = nil
      if vim.api.nvim_buf_is_valid(buf) and Notebook.get(buf) == nb then send_images() end
    end)
  else
    send_images()
  end
  -- re-assert image placements: only those whose placement generation moved
  -- (image.invalidate_placements), plus, without nvim_ui_send (Neovim
  -- 0.11), a heal of the images on screen at most once per second. Skipped
  -- on the busy-ticker tick: that fires every 500ms only to advance the live
  -- "[*] 0.3s" timer.
  if not (opts and (opts.exec_tick or opts.no_image)) then
    pcall(image.reassert_virtual_placements)
    -- what the render asked for that is in view or near it is prepared now;
    -- the first frame of an open (defer_images) is painted first, and its
    -- pictures are asked for in the next tick, with the requests above
    if opts and opts.defer_images then
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(buf) and Notebook.get(buf) == nb then pcall(image.sync_view) end
      end)
    else
      pcall(image.sync_view)
    end
  end
end

-- Asks for a render. It goes through the buffer's frame clock (notebook/frame.lua):
-- at most one frame per 33 ms, the first after a quiet spell on the next main loop
-- tick, and every request of the wait is served by the one frame that ends it. Use
-- for content changes (output, edits, selection) where a tick of latency is fine.
function M.refresh(nb, win, opts)
  if not vim.api.nvim_buf_is_valid(nb.buf) then return end
  require("jupynvim.notebook.frame").request(nb, { render = true, win = win, opts = opts })
end

-- The render a frame makes (notebook/frame.lua): do_render, with its errors raised.
function M.frame_render(nb, win, opts)
  do_render(nb, win, opts)
end

-- Renders at once. A render the frame clock waits to make would show the
-- same state, so the frame on its way makes none (the rest of its work
-- stays); one requested after it renders as usual. The open uses it so the
-- frames exist before anything can paint, and the pictures' requests follow
-- in the next tick, after the first paint.
function M.render_now(nb, win)
  require("jupynvim.notebook.frame").take_render(nb.buf)
  pcall(do_render, nb, win, { defer_images = true })
end

-- SYNCHRONOUS refresh: rebuilds frames right now. Use when the layout has
-- just changed and the caller wants the correct frames on the very next
-- redraw with no intermediate stale frame (the explorer/terminal toggles).
function M.refresh_sync(nb, win, opts)
  pcall(do_render, nb, win, opts)
end

function M.setup_highlights()
  local hl = vim.api.nvim_set_hl
  -- Visible borders; the selected cell's border goes bright + heavy glyphs.
  hl(0, HL_BORDER,     { default = true, link = "FloatBorder" })
  hl(0, HL_BORDER_SEL, { default = true, link = "DiagnosticInfo" })   --unused
  hl(0, HL_HEADER,     { default = true, link = "Comment" })
  hl(0, HL_BUSY,       { default = true, link = "DiagnosticWarn" })
  hl(0, HL_QUEUED,     { default = true, link = "Comment" })   -- waiting behind another cell
  hl(0, HL_OUTPUT,     { default = true, link = "NonText" })
  hl(0, HL_ERROR,      { default = true, link = "DiagnosticError" })
  hl(0, HL_STREAM,     { default = true, link = "Normal" })           --unused
  hl(0, HL_RESULT,     { default = true, link = "Constant" })         --unused
  hl(0, HL_OK,         { default = true, link = "DiagnosticOk" })
  hl(0, HL_MORE,       { default = true, link = "Comment" })
  hl(0, HL_SEPARATOR,  { default = true, link = "WinSeparator" })     --unused
  -- Output regions render as plain TEXT (mask treesitter/LSP code colors).
  -- A whole block of output drawn in the theme's plain Normal can read as
  -- "gray" sitting next to syntax-highlighted code. So by default lift the
  -- color a bit above Normal toward white on dark themes (kept theme-adaptive
  -- by deriving from the live Normal, and recomputed on ColorScheme). On light
  -- themes, or when the user sets `output_color`, use the explicit value.
  -- setup({ output_color = "#rrggbb" }) overrides entirely. This runs again on
  -- ColorScheme, so it always reflects the active Normal, never a stale snap.
  local out_color = (require("jupynvim").config or {}).output_color
  if type(out_color) == "string" and out_color ~= "" then
    -- explicit user config: a hard set so it always overrides, no `default`.
    hl(0, "JupynvimOutputText", { fg = out_color })
  else
    local nrm = vim.api.nvim_get_hl(0, { name = "Normal" })
    if vim.o.background ~= "light" and type(nrm.fg) == "number" then
      local r = math.floor(nrm.fg / 65536) % 256
      local g = math.floor(nrm.fg / 256) % 256
      local b = nrm.fg % 256
      local function lift(c) return math.floor(c + (255 - c) * 0.45) end
      hl(0, "JupynvimOutputText",
        { default = true, fg = string.format("#%02x%02x%02x", lift(r), lift(g), lift(b)) })
    else
      hl(0, "JupynvimOutputText", { default = true, link = "Normal" })
    end
  end
  pcall(vim.fn.sign_define, "JupynvimBar", { text = "│", texthl = HL_BORDER })
  require("jupynvim.notebook.markdown").setup_hl()
  require("jupynvim.notebook.cellmode").setup_hl()
  require("jupynvim.notebook.widgets").setup_hl()
  -- the colors of ANSI escape codes in outputs, after JupynvimOutputText is set
  local oka, ansi = pcall(require, "jupynvim.notebook.ansi")
  if oka then pcall(ansi.redefine) end
end

return M
