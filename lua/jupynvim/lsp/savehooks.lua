-- The hooks of a save, for a notebook.
--
-- :w of a notebook fires BufWritePre and BufWritePost (lua/jupynvim/init.lua,
-- M._bufwrite), as the write of a file does, so the hooks of an editor setup
-- run: a user's `autocmd BufWritePre * %s/\s\+$//e`, a whitespace plugin's
-- strip on save, `normal! gg=G`, a format on save. They all work on the
-- notebook's buffer, which is the rendered notebook (separator rows, markdown
-- cells, outputs), where a program has only its code. A hook may change the
-- source rows of the code cells, as it changes a file's rows, and no other
-- row: a markdown cell, a separator or an output row keeps its text (the
-- trailing spaces of a markdown hard break, an output the renderer wrote).
--
-- M.fire is the one place every synchronous hook passes, whatever it edits
-- the buffer with (a command, setline, nvim_buf_set_lines, a normal! command,
-- the language server's edits, conform's). When a hook other than the
-- plugin's own is registered for the event:
--   * the notebook is modifiable while the event runs, as it is for the
--     plugin's own cell operations and for a language server's edit
--     (lsp/init.lua): a notebook in cell command mode is not, and a hook would
--     fail with E21 there where it works in edit mode;
--   * the rows are read before (a snapshot) and, when the buffer changed,
--     compared with the rows after (M.protect): a change of rows outside the
--     code cells is undone, and what the hook did to them leaves no trace a
--     file of the code view would not show: the undo history has one step
--     for the change of the code rows, which u takes back with the cursor on
--     its first code row, or none when the hook changed no code row (one u
--     after the save takes back the user's own last edit, and the modified
--     flag is what it was); the cursor and view of each window on the
--     notebook stay where the user had them, unless the hook left the cursor
--     on a code row;
--   * no command of the hooks gives its line-count report ('report': "5
--     substitutions on 5 lines", "8 lines indented", "3 fewer lines") while
--     the event runs: it would count the rows outside the code cells the
--     guard puts back, on every save, where a file of the code view says
--     nothing (its rows have nothing left to trim, or the write message
--     covers the report). The option is back to its value once the hooks ran
--     (a hook that set it keeps what it set). Neovim gives no count of the
--     code rows alone, so a hook's report of code rows is not given either.
-- With no such hook nothing is read and nothing is changed.
--
-- A hunk (lsp/edits.lua, ED.hunks) of the rows before and after is kept when
-- its old rows are all code rows, or when it only adds rows next to a code
-- row (inside a cell, or at its end). Otherwise:
--   * a hunk that kept its row count (a trim, a reindent, a retab, a setline
--     on rows) gives back, row by row, the old text of the rows outside the
--     code cells and keeps the new text of the code rows;
--   * any other hunk (rows added or taken away, mixed with a code row) is put
--     back whole. When that takes back a change of a code row the user is told
--     once (M.DROPPED): the exact way to apply part of such a hunk does not
--     exist, as the rows are not paired.
--
-- A formatter plugin that formats the whole buffer it runs in (formatter.nvim's
-- :Format family, neoformat's :Neoformat, ALE's :ALEFix and its fix on save) would
-- read the rendered notebook, where black meets separator rows, markdown and
-- outputs, and ALE's whitespace fixers trim a markdown hard break. For a
-- notebook the adapters below stand in front of those commands (M.install puts
-- the plugin's own commands on each notebook, as buffer-local commands, only
-- where the global command is the plugin's): the plugin's own command runs on a
-- hidden scratch buffer that holds the notebook's code view with every other
-- row marked (M.view), under the notebook's name plus the language's extension
-- and the notebook's filetype, so the plugin formats a file of the kernel's
-- language, and what the scratch holds afterwards is written to the notebook's
-- code rows only, whole or not at all (M.write_back, M.result_edits). A
-- synchronous plugin (neoformat) is done when its command returns; an
-- asynchronous one (formatter.nvim, ALE) is copied back when its result reaches
-- the scratch (M.copy_back): when the notebook's code changed meanwhile the
-- result is not applied (one WARN, as the plugins do for a buffer that
-- changed), when only the plugin's own drawing changed it (outputs, separators)
-- the result goes on the rows now (CV.map). ALE's fix on save is moved from the
-- notebook to the scratch for the BufWritePost event (M.fire).

local M = {}

local api = vim.api
local Log = require("jupynvim.log")
local Notebook = require("jupynvim.notebook")
local CM = require("jupynvim.notebook.cellmode")
local ED = require("jupynvim.lsp.edits")
local CV = require("jupynvim.lsp.codeview")

-- what a write says, once, at WARN, when a hook's change of a code row was put back with the rows around it
M.DROPPED = "jupynvim: a save hook changed rows outside the code cells; that change was not applied"

-- 'report' while the hooks of a notebook run: above any count of rows, so no command gives its line-count report
M.QUIET_REPORT = 2147483647

local function is_notebook(buf)
  return type(buf) == "number" and api.nvim_buf_is_valid(buf) and Notebook.get(buf) ~= nil
end

-- The groups of the autocmds that are not a user's hook: the plugin's own, and Neovim's save hooks of the
-- language clients of a buffer (willSave, willSaveWaitUntil and didSave, group nvim.lsp.b_<buffer>_save). Every
-- notebook has them while it has a client (the plugin's own kernel client is one), and the edits they make
-- (willSaveWaitUntil) end in vim.lsp.util.apply_text_edits, which changes a notebook's code rows only (lsp/init.lua).
local function own_group(g)
  return g ~= nil and (g:sub(1, 8) == "jupynvim" or g:find("^nvim%.lsp%.b_%d+_save$") ~= nil)
end

-- Whether an autocmd of `event` that can change the rows of `buf` and is not the plugin's own can run for
-- it: one of a user's, a plugin's, or one of no group. A buffer-local autocmd of another buffer does not count.
function M.foreign(event, buf)
  for _, a in ipairs(api.nvim_get_autocmds({ event = event })) do
    if not own_group(a.group_name) and not (a.buflocal and a.buffer ~= buf) then return true end
  end
  return false
end

local function same_rows(x, y)
  if #x ~= #y then return false end
  for i = 1, #x do
    if x[i] ~= y[i] then return false end
  end
  return true
end

-- the number of the undo state `buf` is at (changenr(), undotree().seq_cur)
local function undo_state(buf)
  if api.nvim_get_current_buf() == buf then return vim.fn.changenr() end
  return api.nvim_buf_call(buf, vim.fn.changenr)
end

-- every window that shows `buf`, in every tab page, with its view (winsaveview())
local function views_of(buf)
  local views = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local ok, view = pcall(api.nvim_win_call, win, vim.fn.winsaveview)
    if ok then views[win] = view end
  end
  return views
end

-- The rows of notebook `buf`, with the 0-based rows that are source of a code cell (what the cell ranges
-- and the cell types say: the same rows as the code view's CV.layout(buf).is_code, with no row of the
-- code view built), the changedtick, whether the buffer is modified, the undo state and the view of each
-- window on it.
function M.snapshot(buf)
  local nb = Notebook.get(buf)
  if not nb then return nil end
  local is_code = {}
  for i, r in ipairs(CM.ranges(buf)) do
    local cell = nb.cells[i]
    if (cell and cell.cell_type or "code") == "code" then
      for row = r.start, r.stop - 1 do is_code[row] = true end
    end
  end
  return {
    tick = api.nvim_buf_get_changedtick(buf),
    lines = api.nvim_buf_get_lines(buf, 0, -1, false),
    is_code = is_code,
    modified = vim.bo[buf].modified,
    seq = undo_state(buf),
    views = views_of(buf),
  }
end

-- Row r0 (0-based) of `buf`, now `o`, becomes `w`: only the bytes that differ are set, as :s changes a row, so
-- the marks before and after them (a border's virtual lines, a highlight, a diagnostic) stay where they are.
local function set_row(buf, r0, o, w)
  local lo, lw = #o, #w
  local p = 0
  while p < lo and p < lw and o:byte(p + 1) == w:byte(p + 1) do p = p + 1 end
  local q = 0
  while q < lo - p and q < lw - p and o:byte(lo - q) == w:byte(lw - q) do q = q + 1 end
  -- (whole characters: never between the bytes of one)
  while p > 0 and (o:byte(p + 1) or 0) >= 0x80 and (o:byte(p + 1) or 0) < 0xC0 do p = p - 1 end
  while q > 0 and (o:byte(lo - q + 1) or 0) >= 0x80 and (o:byte(lo - q + 1) or 0) < 0xC0 do q = q - 1 end
  api.nvim_buf_set_text(buf, r0, p, r0, lo - q, { w:sub(p + 1, lw - q) })
end

-- Makes the rows of `buf`, now `from`, the rows `to`, from the first hunk to the last (the last change is the
-- lowest, as after :s). A row of a hunk that keeps its row count is set with set_row; any other hunk as rows.
local function set_rows(buf, from, to)
  local shift = 0
  for _, h in ipairs(ED.hunks(from, to)) do
    local a, m, b, n = h[1], h[2], h[3], h[4]
    if m == n then
      for i = 0, n - 1 do
        if from[a + i] ~= to[b + i] then set_row(buf, a + i - 1 + shift, from[a + i], to[b + i]) end
      end
    else
      local rows = {}
      for i = b, b + n - 1 do rows[#rows + 1] = to[i] end
      local first = (m == 0 and a or a - 1) + shift
      api.nvim_buf_set_lines(buf, first, first + m, false, rows)
      shift = shift + n - m
    end
  end
end

-- Whether row p (1-based) of the rows a hook left is a code row the guard keeps: a row of a hunk kept whole, a
-- code row of a hunk put back row by row, or a code row the hook did not change.
local function hook_row_is_code(p, hunks, kept, code)
  local delta = 0
  for k, h in ipairs(hunks) do
    local a, m, b, n = h[1], h[2], h[3], h[4]
    -- (n == 0: the hook took rows away after its row b)
    if p < (n > 0 and b or b + 1) then break end
    if n > 0 and p <= b + n - 1 then
      if kept[k] then return true end
      if m == n then return code[a + (p - b) - 1] == true end
      return false
    end
    delta = delta + n - m
  end
  return code[p - delta - 1] == true
end

-- the row the guard leaves where the hook left row p (1-based), p not a row the guard set (`sets`, 0-based
-- end-exclusive ranges of the hook's rows, each with the rows put there)
local function row_after_sets(p, sets)
  local d = 0
  for _, s in ipairs(sets) do
    if (s[2] > s[1] and s[2] <= p - 1) or (s[2] == s[1] and s[1] <= p - 1) then d = d + #s[3] - (s[2] - s[1]) end
  end
  return p + d
end

-- the row the guard leaves where row r (1-based) was before the hook: the hunks the guard kept moved it
local function row_after_kept(r, hunks, kept)
  local d = 0
  for k, h in ipairs(hunks) do
    local a, m, n = h[1], h[2], h[4]
    if r < (m > 0 and a or a + 1) then break end
    if kept[k] and m ~= n then
      if m > 0 and r <= a + m - 1 then return a + d + math.min(r - a, math.max(n - 1, 0)) end
      d = d + n - m
    end
  end
  return r + d
end

-- `view` (winsaveview()) with its cursor on row `lnum` of a buffer of `count` rows, the top row moved with it
local function view_at(view, lnum, count)
  local v = vim.deepcopy(view)
  lnum = math.max(1, math.min(lnum, count))
  v.topline = math.max(1, math.min(view.topline + (lnum - view.lnum), count))
  v.lnum = lnum
  return v
end

-- Puts back the change a hook made to the rows outside the code cells of notebook `buf` (`snap` is its
-- snapshot from before the hook, `event` the hook's event, for the log), and the undo history, the modified
-- flag and the windows with it (the header of this file). The buffer is modifiable. Returns the number of
-- rows put back and whether a change of a code row went with them.
function M.protect(buf, snap, event)
  local old = snap.lines
  local post = api.nvim_buf_get_lines(buf, 0, -1, false)
  local hunks = ED.hunks(old, post)
  if #hunks == 0 then return 0, false end
  local code = snap.is_code
  local sets, back, dropped, kept = {}, 0, false, {}
  for hk, h in ipairs(hunks) do
    local a, m, b, n = h[1], h[2], h[3], h[4]
    local keep
    if m == 0 then
      -- rows added after old row a (0: at the top): inside a code cell, or next to one
      keep = code[a - 1] or code[a]
    else
      keep = true
      for i = a, a + m - 1 do
        if not code[i - 1] then
          keep = false
          break
        end
      end
    end
    kept[hk] = keep
    if not keep then
      if m == n then
        -- the rows are paired: the rows outside the code cells get their text back, in runs
        local i = 0
        while i < n do
          local o = a + i
          if not code[o - 1] and post[b + i] ~= old[o] then
            local j = i
            while j + 1 < n and not code[a + j] and post[b + j + 1] ~= old[a + j + 1] do j = j + 1 end
            local rows = {}
            for k = i, j do rows[#rows + 1] = old[a + k] end
            sets[#sets + 1] = { b - 1 + i, b + j, rows }
            back = back + (j - i + 1)
            i = j + 1
          else
            i = i + 1
          end
        end
      else
        local rows = {}
        for i = a, a + m - 1 do
          rows[#rows + 1] = old[i]
          if code[i - 1] then dropped = true end
        end
        -- (rows taken away, n == 0: b is the row they were after)
        local first = n == 0 and b or b - 1
        sets[#sets + 1] = { first, first + n, rows }
        back = back + (m == 0 and n or m)
      end
    end
  end
  if #sets == 0 then return 0, false end
  -- whether the first row the hook changed is a code row the guard keeps: undo and redo put the cursor on the
  -- first row their step changes
  local h1 = hunks[1]
  local first_code = kept[1]
  if not first_code and h1[2] == h1[4] then
    for i = 0, h1[2] - 1 do
      if post[h1[3] + i] ~= old[h1[1] + i] then
        first_code = code[h1[1] + i - 1] == true
        break
      end
    end
  end
  -- where the hook left the cursor of each window
  local hooked = {}
  for win in pairs(snap.views or {}) do
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      local ok, view = pcall(api.nvim_win_call, win, vim.fn.winsaveview)
      if ok then hooked[win] = view end
    end
  end
  local same
  api.nvim_buf_call(buf, function()
    -- the hook's change and this one are one undo step, which holds no change outside the code cells
    pcall(vim.cmd, "undojoin")
    for k = #sets, 1, -1 do
      local s = sets[k]
      api.nvim_buf_set_lines(buf, s[1], s[2], false, s[3])
    end
    local final = api.nvim_buf_get_lines(buf, 0, -1, false)
    same = same_rows(final, old)
    -- That step is right as it is when the hook changed code rows and the first row it changed is one of them
    -- (u and <C-r> go to that row, as in a file of the code view). Otherwise, when the hook made an undo step
    -- of its own (or more): a file of the code view has no step for a hook that changed none of its rows, and
    -- u would go to the first row the hook changed, outside the code cells. The history goes back to the state
    -- before the hook, which gives back the modified flag of then, and, when the hook changed code rows, gets
    -- that change as one step of its own, made from where the user was. The hook's step, which holds no change
    -- outside the code cells, is left as a branch of the undo tree that no u reaches.
    if not same and first_code then return end
    if snap.seq == nil or vim.fn.changenr() == snap.seq then return end
    local ok = pcall(vim.cmd, "silent keepjumps undo " .. snap.seq)
    local now = api.nvim_buf_get_lines(buf, 0, -1, false)
    if ok and same_rows(now, old) then
      if not same then
        local view = snap.views and snap.views[api.nvim_get_current_win()]
        if view then vim.fn.winrestview(view) end
        set_rows(buf, old, final)
      end
    elseif not same_rows(now, final) then
      -- the history did not reach that state as it was (a hook that undid on its own): the rows the guard chose
      set_rows(buf, now, final)
    end
  end)
  -- a buffer that was saved and holds the saved rows again is saved
  if snap.modified == false and vim.bo[buf].modified and same_rows(api.nvim_buf_get_lines(buf, 0, -1, false), old) then
    vim.bo[buf].modified = false
  end
  -- each window on the notebook: where the user had it, or where the hook left the cursor on a code row
  local count = api.nvim_buf_line_count(buf)
  for win, view in pairs(snap.views or {}) do
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      local h, v = hooked[win], nil
      if same then
        v = view
      elseif h and hook_row_is_code(h.lnum, hunks, kept, code) then
        v = view_at(h, row_after_sets(h.lnum, sets), count)
      else
        v = view_at(view, row_after_kept(view.lnum, hunks, kept), count)
      end
      pcall(api.nvim_win_call, win, function() vim.fn.winrestview(v) end)
    end
  end
  Log.info(("savehooks: %s put back %d rows outside the code cells of %s"):format(event or "?", back, require("jupynvim")._file_name(buf)))
  if dropped then Log.warn("savehooks: " .. (event or "?") .. ": " .. M.DROPPED) end
  return back, dropped
end

-- The autocmds of `event` through the guard (M.fire, below, adds ALE's fix on save).
local function fire_guarded(buf, event, run)
  if not is_notebook(buf) then return run() end
  local foreign = M.foreign(event, buf)
  if not foreign then return run() end
  local ok, err, warn
  local function go()
    local snap
    local sok, s = pcall(M.snapshot, buf)
    if sok then
      snap = s
    else
      Log.error("savehooks: " .. event .. ": the rows could not be read before the hooks: " .. tostring(s))
    end
    -- no line-count report of a hook's command while the guard is on (the header of this file), the option
    -- back after the hooks on every path
    local report
    if snap then
      report = vim.go.report
      vim.go.report = M.QUIET_REPORT
    end
    local rok, a, b = pcall(run)
    if report ~= nil and vim.go.report == M.QUIET_REPORT then vim.go.report = report end
    if rok then ok, err = a, b else ok, err = false, a end
    if snap and api.nvim_buf_is_valid(buf) and api.nvim_buf_get_changedtick(buf) ~= snap.tick then
      local pok, back, dropped = pcall(M.protect, buf, snap, event)
      if not pok then
        Log.error("savehooks: " .. event .. ": rows outside the code cells could not be put back: " .. tostring(back))
        if ok then ok, err = false, "the rows outside the code cells could not be put back: " .. tostring(back):match("^[^\n]*") end
      elseif dropped then
        warn = M.DROPPED
      end
    end
  end
  local gok, gerr
  if CM.is_command(buf) and not vim.bo[buf].modifiable then
    gok, gerr = pcall(CM.with_modifiable, buf, go)
  else
    gok, gerr = pcall(go)
  end
  if not gok then
    Log.error("savehooks: " .. event .. ": " .. tostring(gerr))
    if ok == nil then ok, err = false, tostring(gerr):match("^[^\n]*") end
  end
  return ok, err, warn
end

-- ── the formatter plugins that read the whole buffer ─────────────────────────

local LEVELS = vim.log.levels

-- Each plugin whose command formats the buffer it runs in: its name for the user, a plain substring that
-- the definition of its global command holds (a global command of the same name without it, a user's own
-- `Format`, is never shadowed), whether its run is over when the command returns (sync) or later (async),
-- and its commands (`write`: the command saves the buffer when it changed it).
M.ADAPTERS = {
  { kind = "formatter.nvim", sig = "formatter.format", mode = "async",
    names = { Format = {}, FormatWrite = { write = true }, FormatLock = {}, FormatWriteLock = { write = true } } },
  { kind = "neoformat", sig = "neoformat#Neoformat", mode = "sync", names = { Neoformat = {} } },
  { kind = "ale", sig = "ale#fix#Fix", mode = "async", names = { ALEFix = {} } },
}

local AD_NAMES = {}
for _, ad in ipairs(M.ADAPTERS) do
  for name in pairs(ad.names) do AD_NAMES[#AD_NAMES + 1] = name end
end
table.sort(AD_NAMES)
-- one expression for the six commands: whether each exists (the cost of M.install on every save)
local VEC_EXPR
do
  local parts = {}
  for i, name in ipairs(AD_NAMES) do parts[i] = "exists(':" .. name .. "')" end
  VEC_EXPR = table.concat(parts, " . ',' . ")
end

-- the buffer-local commands made for each notebook: buf -> { nb, vec, stub, made = { [name] = { range } } }
local inst = {}
-- the scratch of each asynchronous plugin of each notebook: buf -> { [kind] = scratch buffer }
local scratches = {}
-- the state of each persistent scratch: scratch -> { nb, kind, pending, resetting, run }
local st = {}

-- Runs `fn` with no autocommand: a scratch is no buffer a user's autocmd (BufNew, FileType, BufWinEnter, a
-- language client's attach) is for.
local function quiet(fn)
  local ei = vim.go.eventignore
  vim.go.eventignore = "all"
  local ok, a, b = pcall(fn)
  vim.go.eventignore = ei
  if not ok then error(a, 0) end
  return a, b
end

-- ALE's own state in the variables of a buffer (autoload/ale: setbufvar and `let b:ale_`), which a scratch does
-- not take from the notebook; every other `b:ale_` variable is a setting and goes
local ALE_STATE = {
  ale_job_type = true, ale_symbol_request_made = true, ale_save_event_fired = true, ale_quitting = true,
  ale_original_filetype = true, ale_history = true, ale_file_changed = true, ale_winview = true,
  ale_tsserver_completion_names = true, ale_highlight_items = true, ale_enabled = true, ale_completion_info = true,
  ale_completion_result = true, ale_old_completeopt = true, ale_old_omnifunc = true, ale_preview_item_list = true,
  ale_preview_item_open_in = true, ale_fix_on_save = true,
}

-- the options a formatter reads from the buffer it runs in
local COPIED_OPTIONS = {
  "shiftwidth", "tabstop", "softtabstop", "expandtab", "textwidth", "fileformat", "formatprg", "indentexpr",
  "indentkeys", "autoindent", "smartindent", "cindent",
}

local EXT_OF = { python = ".py", r = ".R", julia = ".jl" }

-- the extension of a file of the notebook's language: the one its metadata names when that is a plain extension (a
-- dot and 1 to 16 ASCII letters and digits: ".py", ".r", ".jl"), else the language's usual one. The value comes from
-- the notebook file, and the extension goes into names of files and documents next to the notebook (the file
-- conform's formatters are told they format and their temporary file, the scratch of formatter.nvim, neoformat and
-- ALE, a text-mode server's format document), so a value that holds a path ("./../../x.pth") or anything a format
-- document's name does not end in (lsp/textformat.lua, is_doc) is not taken.
local function plain_extension(fe)
  return type(fe) == "string" and #fe <= 17 and fe:match("^%.[A-Za-z0-9]+$") ~= nil
end
M._plain_extension = plain_extension

local function extension(buf)
  local nb = Notebook.get(buf)
  local li = nb and nb.metadata and nb.metadata.language_info
  local fe = type(li) == "table" and li.file_extension
  if plain_extension(fe) then return fe end
  local ft = vim.bo[buf].filetype
  return EXT_OF[ft] or (ft ~= "" and ("." .. ft) or "")
end
M.extension = extension

-- name, filetype, options and the plugins' own variables of the scratch `S`, from notebook `buf` (no
-- autocommand: the caller is in quiet)
local function sync_settings(S, buf)
  -- (the notebook's own name: while a save event runs, a notebook of a remote is named by its address)
  local name = require("jupynvim")._file_name(buf) .. extension(buf)
  if api.nvim_buf_get_name(S) ~= name then pcall(api.nvim_buf_set_name, S, name) end
  local ft = vim.bo[buf].filetype
  if vim.bo[S].filetype ~= ft then vim.bo[S].filetype = ft end
  for _, o in ipairs(COPIED_OPTIONS) do
    pcall(function() vim.bo[S][o] = vim.bo[buf][o] end)
  end
  local ok, vars = pcall(vim.fn.getbufvar, buf, "")
  if ok and type(vars) == "table" then
    for k, v in pairs(vars) do
      if type(k) == "string" and (k:find("^formatter_") or k:find("^neoformat_") or (k:find("^ale_") and not ALE_STATE[k])) then
        pcall(api.nvim_buf_set_var, S, k, v)
      end
    end
  end
  -- (ALE's fix does not read it; ALE never lints the scratch)
  pcall(api.nvim_buf_set_var, S, "ale_enabled", 0)
end

-- ── the view a whole-text formatter is given ────────────────────────────────
-- A formatter that reads the whole buffer (formatter.nvim, neoformat, ALE, conform's command-line formatters
-- through lsp/format.lua) is given notebook `buf` as its code view would be in a .py file of it, with the rows
-- that are not code marked: every editable row (a source row of a code cell that the code view shows as it is,
-- ED.editable) as it is, and every other row (markdown, raw, separator and output rows, a code cell's magic,
-- shell and help rows, the rows of a cell a cell magic hides) as one comment of the language that names that row,
-- `# jnv:<tag>:<row>` (indented as the row is inside a code cell). A formatter keeps comments, so its result says
-- which rows stand between which two rows of the notebook: the rows between two marks take the place of the
-- editable rows that were between them, all of one code cell. Blank rows in the place of those rows would not
-- say it: black and ruff take a file's leading blank rows away, cut a run of blank rows to two and add blank rows
-- before a def, and a line diff then pairs the blank rows of one gap between cells with those of another (a
-- formatted row written to the wrong cell).
-- A mark never joins the user's own comment rows: black and ruff keep a block of comment rows with the code right
-- below it (two blank rows go above the whole block before a def, a class or a decorator; ruff's blank row after
-- imports goes above it too), and the marks of the rows between two cells, joined to a cell's last comment rows
-- (`# df.head()`), would make them one block with the next cell's code, where a .py file of the code view has
-- blank rows between them. So where editable rows end in a comment row and marks follow, a blank row stands
-- between them: the first row of the marks, unmarked (never written), when there are two or more of them, else a
-- row of its own, which the notebook does not have (the only rows the view adds: `vrow` maps a row of the notebook
-- to its row in the view, for a range given to the plugin).
-- A cell gains no blank row at an edge of the editable rows between two marks: its first or last source row, or
-- a row next to a magic row (a formatter's two blank rows before a def stay out of the cell above it, as its blank
-- row after imports stays out of the rows before `%matplotlib inline`). A result is applied whole or not at all:
-- when a mark is lost, moved out of order or shares its row, or code lands where no editable row of one code cell
-- was (between two cells), nothing is applied (one WARN). The rows a mark stands for are never written. The edits
-- are whole rows of one code cell each, in one call (one undo step).

local CS_OF = {} -- filetype -> { opening, closing } of a one-row comment

local function comment_of(ft)
  local v = CS_OF[ft]
  if v then return v[1], v[2] end
  local cs
  if ft ~= "" then
    local ok, o = pcall(vim.filetype.get_option, ft, "commentstring")
    if ok and type(o) == "string" and o:find("%s", 1, true) then cs = o end
  end
  local pre, post = (cs or "# %s"):match("^(.-)%%s(.*)$")
  pre, post = vim.trim(pre or ""), vim.trim(post or "")
  if pre == "" then pre, post = "#", "" end
  v = { pre .. " ", post ~= "" and (" " .. post) or "" }
  CS_OF[ft] = v
  return v[1], v[2]
end

local view_seq = 0

-- whether row `l` is a comment of its own (the comment opening `open` first, spaces aside)
local function comment_row(l, open)
  local s = string.find(l, "%S")
  return s ~= nil and string.sub(l, s, s + #open - 1) == open
end

-- The view of notebook `buf` (nil for no notebook): { lay, rows, lines, marks, cell, tag, pre, post, n, vrow, pad }.
-- rows: what the formatter is given; lines: the notebook's rows as they were (n of them); marks: the 1-based rows of
-- the notebook that are marks, in order; cell[i]: the code cell (layout entry) of row i when that row is editable or
-- a mark inside a code cell; vrow[i]: the 1-based row of rows that row i of the notebook is; pad[i]: row i is a blank
-- row in rows, with no mark (the first row of the marks after a comment row). Never changes the layout's tables.
function M.view(buf)
  local lay = CV.layout(buf)
  if not lay then return nil end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local n = #lines
  local crow = lay.rows
  local find = string.find
  local editable, cell = {}, {}
  for _, c in ipairs(lay.cells) do
    if c.type == "code" and c.stop > c.start then
      -- (a cell that shows nothing of its own rows to a server and holds text: a cell magic hides it)
      local live = c.first_code ~= nil
      if not live then
        live = true
        for r = c.start + 1, c.stop do
          if find(lines[r] or "", "%S") then
            live = false
            break
          end
        end
      end
      for r = c.start + 1, math.min(c.stop, n) do
        cell[r] = c
        if live and lines[r] == (crow[r] or "") then editable[r] = true end
      end
    end
  end
  view_seq = view_seq + 1
  local tag = ("jnv:%x%x:"):format(view_seq, vim.uv.hrtime() % 0x1000000)
  local pre, post = comment_of(vim.bo[buf].filetype)
  local open = vim.trim(pre)
  local rows, marks, vrow, pad = {}, {}, {}, {}
  local nr, nm = 0, 0
  local r = 1
  while r <= n do
    if editable[r] then
      nr = nr + 1
      rows[nr] = lines[r]
      vrow[r] = nr
      r = r + 1
    else
      -- rows r .. e are not editable: each a mark
      local e = r
      while e < n and not editable[e + 1] do e = e + 1 end
      local q = r
      if r > 1 and editable[r - 1] and comment_row(lines[r - 1], open) then
        -- (a blank row between the user's comment row and the marks: the first row of them, or a row of its own)
        nr = nr + 1
        rows[nr] = ""
        if e > r then
          vrow[r] = nr
          pad[r] = true
          q = r + 1
        end
      end
      for k = q, e do
        nm = nm + 1
        marks[nm] = k
        local ind = cell[k] and lines[k]:match("^[ \t]*") or ""
        nr = nr + 1
        rows[nr] = ind .. pre .. tag .. k .. post
        vrow[k] = nr
      end
      r = e + 1
    end
  end
  return {
    lay = lay, rows = rows, lines = lines, marks = marks, cell = cell, tag = tag, pre = pre, post = post, n = n,
    vrow = vrow, pad = pad,
  }
end

-- the text a result row holds when it is the mark of row `id` (spaces aside)
local function mark_id(v, l)
  local s, e = string.find(l, v.tag, 1, true)
  if not s then return nil end
  local id = l:match("^%d+", e + 1)
  if not id then return false end
  if (l:gsub("%s", "")) ~= ((v.pre .. v.tag .. id .. v.post):gsub("%s", "")) then return false end
  return tonumber(id)
end

local function blank(l) return not string.find(l, "%S") end

-- `L` with no more than `keep` blank rows at its start (`head`) or its end
local function limit_blank(L, keep, head)
  local n = #L
  local cnt = 0
  if head then
    while cnt < n and blank(L[cnt + 1]) do cnt = cnt + 1 end
    if cnt <= keep then return L end
    return vim.list_slice(L, cnt - keep + 1, n)
  end
  while cnt < n and blank(L[n - cnt]) do cnt = cnt + 1 end
  if cnt <= keep then return L end
  return vim.list_slice(L, 1, n - cnt + keep)
end

-- the blank rows at the start (`head`) or the end of rows a .. b of `lines`
local function count_blank(lines, a, b, head)
  local cnt = 0
  if head then
    while a + cnt <= b and blank(lines[a + cnt]) do cnt = cnt + 1 end
  else
    while b - cnt >= a and blank(lines[b - cnt]) do cnt = cnt + 1 end
  end
  return cnt
end

-- The edits that write `res` (the rows a formatter made of view `v`) to the code rows of notebook `buf`, made
-- against layout `now` (the notebook as it is when the result is applied; nil: as it was when `v` was made, or a
-- layout whose code is the same, CV.code_key, where only the plugin's own drawing moved the cells). Answers the
-- edits ({} when nothing changes), or nil and why: "apart" (the result does not keep the cells apart), "changed"
-- (a code row is not where and what it was).
function M.result_edits(buf, v, res, now)
  local marks, lines, n = v.marks, v.lines, v.n
  local nm = #marks
  local pos, k = {}, 0
  for i = 1, #res do
    local l = res[i]
    if type(l) ~= "string" then return nil, "apart" end
    local id = mark_id(v, l)
    if id == false then return nil, "apart" end
    if id then
      k = k + 1
      if marks[k] ~= id then return nil, "apart" end
      pos[k] = i
    end
  end
  if k ~= nm then return nil, "apart" end
  -- { first row, end row (exclusive), lines, anchor }: 0-based rows of the notebook as `v` saw it; an insertion
  -- (first == end) goes before row `anchor` of its cell, or after it when the anchor is negative (-1 - row)
  local ops = {}
  for s = 0, nm do
    local a = s == 0 and 1 or marks[s] + 1 -- the stretch of editable rows a .. b between two marks (1-based)
    local b = s == nm and n or marks[s + 1] - 1
    if b >= a and v.pad[b] then b = b - 1 end -- (the blank row before the marks, which stands for a row of them)
    local p = s == 0 and 1 or pos[s] + 1 -- and the rows p .. q of the result in their place
    local q = s == nm and #res or pos[s + 1] - 1
    local L = {}
    for i = p, q do L[#L + 1] = res[i] end
    if b >= a then
      local c = v.cell[a]
      local first, last = a - 1 == c.start, b == math.min(c.stop, n)
      -- (both edges touch a mark, the blank row before the marks, or the cell's first or last row)
      L = limit_blank(L, count_blank(lines, a, b, true), true)
      L = limit_blank(L, count_blank(lines, a, b, false), false)
      if #L == 0 and first and last then L = { "" } end
      -- one edit per hunk of the stretch (conform keeps the hunks that touch a range; the cursor and the marks of
      -- the rows that stay keep their place)
      local old = table.move(lines, a, b, 1, {})
      for _, h in ipairs(ED.hunks(old, L)) do
        local ha, hm, hb, hn = h[1], h[2], h[3], h[4]
        local ls = table.move(L, hb, hb + hn - 1, 1, {})
        if hm > 0 then
          local r0 = a - 1 + ha - 1
          ops[#ops + 1] = { r0, r0 + hm, ls }
        else
          local r0 = a - 1 + ha -- (after old row ha of the stretch: before its next row, else after its last)
          ops[#ops + 1] = { r0, r0, ls, r0 < b and r0 or (-1 - (r0 - 1)) }
        end
      end
    elseif #L > 0 then
      -- no editable row between these two marks: rows come here only between two marked rows of one code cell
      local prev, nxt = marks[s], marks[s + 1]
      local c = prev and nxt and v.cell[prev]
      if c and v.cell[nxt] == c then
        ops[#ops + 1] = { prev, prev, L, -1 - (prev - 1) }
      else
        for i = 1, #L do
          if not blank(L[i]) then return nil, "apart" end
        end
      end
    end
  end
  if #ops == 0 then return {} end
  local f = now and now ~= v.lay and CV.map(v.lay, now) or nil
  local count = api.nvim_buf_line_count(buf)
  local edits = {}
  for i, op in ipairs(ops) do
    local r0, r1, L, anchor = op[1], op[2], op[3], op[4]
    if f then
      if r1 > r0 then
        local m0, m1 = f(r0), f(r1 - 1)
        if not m0 or not m1 or m1 - m0 ~= r1 - 1 - r0 then return nil, "changed" end
        r0, r1 = m0, m1 + 1
      else
        local m = f(anchor >= 0 and anchor or (-1 - anchor))
        if not m then return nil, "changed" end
        if anchor < 0 then m = m + 1 end
        r0, r1 = m, m
      end
    end
    -- the rows replaced are the rows the formatter was given
    if r1 > r0 then
      local got = api.nvim_buf_get_lines(buf, r0, r1, false)
      for j = 1, #got do
        if got[j] ~= lines[op[1] + j] then return nil, "changed" end
      end
    end
    if r0 >= count then
      -- after the last row of the buffer: that row is replaced by itself and the new rows
      local lastl = api.nvim_buf_get_lines(buf, count - 1, count, false)[1] or ""
      L = vim.list_extend({ lastl }, L)
      r0, r1 = count - 1, count
    end
    edits[i] = {
      range = { start = { line = r0, character = 0 }, ["end"] = { line = r1, character = 0 } },
      newText = #L > 0 and (table.concat(L, "\n") .. "\n") or "",
      -- (made against the cell's own rows: lsp/init.lua applies it as it is)
      [ED.CELL] = true,
    }
  end
  return edits
end

-- the one WARN of a result that does not keep the notebook's cells apart
function M.apart_message(kind)
  return ("jupynvim: %s moved code across the notebook's cells; its result was not applied"):format(kind)
end

-- A new scratch buffer for notebook `buf`, holding its view (M.view), and the view.
function M.scratch_new(buf)
  local v = M.view(buf)
  if not v then error("no code view", 0) end
  return quiet(function()
    local S = api.nvim_create_buf(false, true)
    vim.bo[S].undolevels = -1
    sync_settings(S, buf)
    api.nvim_buf_set_lines(S, 0, -1, false, v.rows)
    return S
  end), v
end

-- The persistent scratch of asynchronous plugin `kind` of notebook `buf`, with the view (M.view) as its rows, as
-- they are now, and the view. Made once; what the plugin does to it later (on_lines) is copied back to the notebook
-- (M.copy_back). The rows are reset on each run, under `resetting`, whatever the plugin did to them before.
function M.scratch(buf, kind)
  local v = M.view(buf)
  if not v then error("no code view", 0) end
  local rows = v.rows
  local per = scratches[buf]
  if not per then
    per = {}
    scratches[buf] = per
  end
  local S = per[kind]
  if not (S and api.nvim_buf_is_valid(S)) then
    S = quiet(function()
      local b = api.nvim_create_buf(false, true)
      vim.bo[b].undolevels = -1
      return b
    end)
    per[kind] = S
    local s = { nb = buf, kind = kind, pending = false, resetting = false }
    st[S] = s
    api.nvim_buf_attach(S, false, {
      on_lines = function()
        if s.resetting or s.pending then return end
        s.pending = true
        vim.schedule(function() M.copy_back(S) end)
      end,
    })
  end
  local s = st[S]
  quiet(function() sync_settings(S, buf) end)
  s.resetting = true
  local ok, err = pcall(function()
    vim.bo[S].modifiable = true
    api.nvim_buf_set_lines(S, 0, -1, false, rows)
  end)
  s.resetting = false
  if not ok then error(err, 0) end
  return S, v
end

-- The scratches and commands of notebook `buf` go with it. This runs in the BufWipeout of the notebook (init.lua),
-- inside Neovim's own wipe, and Neovim has chosen the buffer it enters next before the autocmds of the wipe ran: when
-- the notebook is the only listed buffer that can be one of its scratch buffers, and Neovim 0.11 enters it after an
-- autocmd deleted it (a segfault in enter_buffer, met on `:bwipeout` of the only notebook after formatter.nvim's
-- `:Format`). So a scratch is deleted once the wipe is over.
function M.forget(buf)
  local per = scratches[buf]
  if per then
    for _, S in pairs(per) do
      st[S] = nil
      vim.schedule(function()
        if api.nvim_buf_is_valid(S) then pcall(quiet, function() api.nvim_buf_delete(S, { force = true }) end) end
      end)
    end
  end
  scratches[buf] = nil
  inst[buf] = nil
end

-- the attributes of a user command made after the global command `info` (nvim_get_commands)
local function command_attrs(info, kind)
  local a = { desc = "jupynvim: " .. kind .. " on the code cells" }
  if type(info.nargs) == "string" and info.nargs ~= "0" then a.nargs = info.nargs end
  if info.range == "%" then
    a.range = "%"
  elseif info.range then
    a.range = true
  end
  if info.bang then a.bang = true end
  if info.bar then a.bar = true end
  local c = info.complete
  if type(c) == "string" and c ~= "" then
    if c == "custom" or c == "customlist" then
      local arg = info.complete_arg
      if type(arg) == "string" and arg ~= "" and not arg:find("^s:") and not arg:find("^<SNR>") then
        a.complete = c .. "," .. arg
      elseif kind == "formatter.nvim" then
        -- (a function local to the plugin's script cannot be named from here: the Lua function it calls is)
        a.complete = function(lead, line, pos)
          local ok, list = pcall(function() return require("formatter.complete").complete({ lead, line, pos }) end)
          return ok and type(list) == "table" and list or {}
        end
      end
    else
      a.complete = c
    end
  end
  return a
end

-- The plugins of lazy.nvim that are not loaded and have `name` among their `cmd`: lazy.nvim has a stub for the
-- command, which loads them on its first use. nil when lazy.nvim is not in use.
local function lazy_stub_plugins(name)
  local cfg = package.loaded["lazy.core.config"]
  if type(cfg) ~= "table" or type(cfg.plugins) ~= "table" then return nil end
  local list = {}
  for _, p in pairs(cfg.plugins) do
    if type(p) == "table" and not (type(p._) == "table" and p._.loaded) then
      local cmd = type(p.cmd) == "string" and { p.cmd } or p.cmd
      if type(cmd) == "table" and vim.tbl_contains(cmd, name) and type(p.name) == "string" then list[#list + 1] = p.name end
    end
  end
  return #list > 0 and list or nil
end

-- Puts the plugins' commands on notebook `buf`: a buffer-local command of the plugin's own name, for each
-- command whose global definition is the plugin's. A buffer-local command wins over the global one in that
-- buffer, also inside an autocmd fired for it. Cheap when nothing changed: the six commands are asked for
-- their existence in one expression (a plugin loaded since makes a command exist), and the global commands
-- are read only then, or while a global command of such a name is not the plugin's (a lazy loader's stub
-- that the plugin's own command replaces without a change of what exists), or `force`.
function M.install(buf, force)
  if not is_notebook(buf) then return end
  local nb = Notebook.get(buf)
  local vec = api.nvim_eval(VEC_EXPR)
  local i = inst[buf]
  if i and i.nb ~= nb then i = nil end
  if i and i.vec == vec and not i.stub and not force then return end
  if not i then
    i = { nb = nb, made = {} }
    inst[buf] = i
  end
  i.vec = vec
  i.stub = false
  local globals = api.nvim_get_commands({ builtin = false })
  local locals
  for _, ad in ipairs(M.ADAPTERS) do
    for name in pairs(ad.names) do
      local info = globals[name]
      local made = i.made[name]
      if info and (not made or made.stub) then
        -- (a command of that name the user made for this buffer is theirs)
        locals = locals or api.nvim_buf_get_commands(buf, { builtin = false })
        if locals[name] == nil or made then
          if type(info.definition) == "string" and info.definition:find(ad.sig, 1, true) then
            local attrs = command_attrs(info, ad.kind)
            local ok, err = pcall(api.nvim_buf_create_user_command, buf, name, function(ev)
              M.run(buf, ad, name, ev)
            end, attrs)
            if ok then
              i.made[name] = { range = attrs.range ~= nil }
            else
              Log.warn(("savehooks: %s on %s: %s"):format(name, require("jupynvim")._file_name(buf), tostring(err)))
            end
          else
            -- a global command of that name that is not the plugin's: a user's own, or the stub of a loader that
            -- loads the plugin on the command's first use. lazy.nvim's stub gets a command of the notebook that
            -- loads the plugin and then runs on the code view (M.run_stub).
            i.stub = true
            local plugins = not made and lazy_stub_plugins(name) or nil
            if plugins then
              local ok = pcall(api.nvim_buf_create_user_command, buf, name, function(ev)
                M.run_stub(buf, name, plugins, ev)
              end, { nargs = "*", bang = true, range = true,
                     desc = "jupynvim: " .. name .. " loads its plugin, then runs on the code cells" })
              if ok then i.made[name] = { stub = true } end
            end
          end
        end
      end
    end
  end
end

-- Every loaded notebook (a plugin was loaded)
function M.install_all(force)
  for buf in pairs(Notebook.all()) do pcall(M.install, buf, force) end
end

-- The first run of a command whose plugin lazy.nvim loads on it: lazy.nvim's stub loads the plugin and runs the
-- command again at once, and the plugin's own command would then run on the notebook's rendered rows (lazy.nvim
-- tells its LazyLoad event later, and a script sourced inside an autocmd, as the stub is when a save's own hook
-- starts it, fires no event). This command loads the plugin as the stub does, puts the plugin's commands on the
-- notebook and runs the command again, which is now the one that runs on the code view. A command that is not an
-- adapter's after the load runs as the stub would have run it.
function M.run_stub(buf, name, plugins, ev)
  local ok, lazy = pcall(require, "lazy")
  if ok then pcall(lazy.load, { plugins = plugins }) end
  M.install(buf, true)
  local made = inst[buf] and inst[buf].made[name]
  if not made or made.stub then
    pcall(api.nvim_buf_del_user_command, buf, name)
    if inst[buf] then inst[buf].made[name] = nil end
  end
  local cmd = { cmd = name, bang = ev.bang or nil, mods = ev.smods, args = ev.fargs }
  if ev.range == 1 then
    cmd.range = { ev.line1 }
  elseif ev.range == 2 then
    cmd.range = { ev.line1, ev.line2 }
  end
  vim.cmd(cmd)
end

-- A plugin's commands exist once its script has been sourced: a loader that loads a plugin when its command is
-- first used (lazy.nvim's command stub, vim-plug's `on`, packer's `cmd`, :packadd) runs the command again right after
-- the load, before any event of its own (lazy.nvim's LazyLoad is scheduled), so the notebook has the plugin's
-- command by then only when it is put there as the script ends. Nothing is polled; with no notebook open the
-- event costs a table lookup.
function M.setup()
  api.nvim_create_autocmd("SourcePost", {
    group = api.nvim_create_augroup("jupynvim.lsp.savehooks", { clear = true }),
    callback = function()
      if next(Notebook.all()) ~= nil then M.install_all() end
    end,
  })
  M.install_all()
end

-- the one WARN a result that came after the code changed gets (formatter.nvim's own rule for a buffer that
-- changed while it formatted)
function M.changed_message(kind)
  return ("jupynvim: the notebook changed while %s formatted it; the result was not applied"):format(kind)
end

-- Writes `rows` (what plugin `kind` made of view `v`) to the code rows of notebook `buf` (M.result_edits, against
-- layout `now`, nil: the notebook as `v` saw it): a row outside the code cells is never changed, and a result is
-- applied whole or not at all (one WARN). One undo step in either cell mode. Answers whether a code row changed.
function M.write_back(buf, v, rows, kind, now)
  local edits, why = M.result_edits(buf, v, rows, now)
  if not edits then
    local msg = why == "changed" and M.changed_message(kind) or M.apart_message(kind)
    Log.warn("savehooks: " .. msg)
    vim.schedule(function() vim.notify(msg, LEVELS.WARN) end)
    return false
  end
  if #edits == 0 then return false end
  vim.lsp.util.apply_text_edits(edits, buf, "utf-8")
  return true
end

-- What the result of an asynchronous plugin did to scratch `S`, now that it is over: written to the notebook (the
-- notebook changed since the run started: one WARN when its code did, else the result laid on the rows now), and
-- the notebook saved when the plugin's command writes (FormatWrite and FormatWriteLock write what they changed,
-- ALE's fix on save too).
function M.copy_back(S)
  local s = st[S]
  if not s then return end
  -- (Neovim 0.11's vim.lsp.util.apply_text_edits, which formatter.nvim writes its result with, lists the buffer it edits:
  -- the scratch would show in :ls and in buffer lists, and Neovim could go to it when the notebook goes)
  if api.nvim_buf_is_valid(S) and vim.bo[S].buflisted then vim.bo[S].buflisted = false end
  s.pending = false
  local run = s.run
  if not run then return end
  s.run = nil
  local nb = s.nb
  if not (api.nvim_buf_is_valid(nb) and Notebook.get(nb) and api.nvim_buf_is_valid(S)) then return end
  local rows = api.nvim_buf_get_lines(S, 0, -1, false)
  local now
  if api.nvim_buf_get_changedtick(nb) ~= run.tick then
    now = CV.layout(nb)
    if not now or CV.code_key(now) ~= run.key then
      local msg = M.changed_message(run.kind)
      Log.warn("savehooks: " .. msg)
      vim.notify(msg, LEVELS.WARN)
      return
    end
    -- only the plugin's own drawing changed the notebook: the formatter's change goes on the rows now
  end
  local changed = M.write_back(nb, run.view, rows, run.kind, now)
  if not (changed and run.write) then return end
  if run.kind == "formatter.nvim" then
    -- formatter.nvim writes the current buffer only, with its own guard on the write it makes
    if api.nvim_get_current_buf() ~= nb then return end
    local fmt = package.loaded["formatter.format"]
    if type(fmt) == "table" then fmt.saving_currently = true end
    pcall(api.nvim_buf_call, nb, function() vim.cmd("update") end)
    if type(fmt) == "table" then fmt.saving_currently = false end
  else
    -- (ALE's own save is `noautocmd :w!`: no save event)
    local J = require("jupynvim")
    J._save_events[nb] = true
    pcall(api.nvim_buf_call, nb, function() vim.cmd("update") end)
    J._save_events[nb] = nil
  end
end

-- `fn` in scratch `S`: the plugin's global command runs there, so its bufnr(''), `%`, &filetype, buffer name
-- and getcwd() are the scratch's
local function in_scratch(S, fn)
  return pcall(api.nvim_buf_call, S, fn)
end

-- A command of a plugin, called by the user (or an autocmd) on notebook `buf`: `ev` is what Neovim hands the
-- callback of a user command.
function M.run(buf, ad, name, ev)
  if not is_notebook(buf) then return end
  local cmd = { cmd = name }
  if ev.bang then cmd.bang = true end
  if ev.fargs and #ev.fargs > 0 then cmd.args = ev.fargs end
  if ev.smods then cmd.mods = ev.smods end
  local made = inst[buf] and inst[buf].made[name]
  -- (the range given is the notebook's: the same rows of the view, M.view's vrow)
  local function line(v)
    if made and made.range then cmd.range = { v.vrow[ev.line1] or ev.line1, v.vrow[ev.line2] or ev.line2 } end
    vim.cmd(cmd)
  end
  if ad.mode == "sync" then
    -- neoformat: the command is over when it returns; its result is what the scratch holds
    local S, v = M.scratch_new(buf)
    local ok, err = in_scratch(S, function() line(v) end)
    local rows = api.nvim_buf_get_lines(S, 0, -1, false)
    pcall(quiet, function() api.nvim_buf_delete(S, { force = true }) end)
    M.write_back(buf, v, rows, ad.kind)
    -- (the plugin's own error, as for a .py file)
    if not ok then error(err, 0) end
    return
  end
  -- (formatter.nvim does nothing while it writes the buffer it formatted: the plugin's own command says so, in the
  -- scratch as on a file, so copy_back sets `saving_currently` around the write it makes)
  local S, v = M.scratch(buf, ad.kind)
  st[S].run = {
    tick = api.nvim_buf_get_changedtick(buf), key = CV.code_key(v.lay), view = v, kind = ad.kind,
    write = ad.names[name].write,
  }
  local ok, err = in_scratch(S, function() line(v) end)
  if not ok then error(err, 0) end
end

-- Whether ALE would fix notebook `buf` on save (fix_on_save, as ALE reads it for a buffer)
local function ale_fix_on_save(buf)
  if not vim.g.loaded_ale then return false end
  local ok, on = pcall(vim.fn["ale#Var"], buf, "fix_on_save")
  return ok and type(on) == "number" and on ~= 0
end

-- ALE's fix on save of notebook `buf`, as ALE starts it on a file after the write (with its own check of a
-- quit): on the scratch of the code view; the result is written to the notebook and the notebook saved without
-- the save events (ALE's own save is `noautocmd :w!`).
function M.ale_fix(buf)
  local ok, quit = pcall(vim.fn["ale#events#QuitRecently"], buf)
  if ok and quit == 1 then return end
  local S, v = M.scratch(buf, "ale")
  st[S].run = { tick = api.nvim_buf_get_changedtick(buf), key = CV.code_key(v.lay), view = v, kind = "ale", write = true }
  -- ('!': the flag of a fix ALE starts on its own and says nothing about, as it does for a save: no message for
  -- a filetype that has no fixers, and never the write of the scratch's name that ALE's flag for a save makes)
  in_scratch(S, function() vim.fn["ale#fix#Fix"](S, "!") end)
end

-- Fires the autocmds of `event` for `buf`, through `run`, a function that fires them and answers what a pcall
-- does (ok, err): `ok, err, warn`, where `warn` is the line to say once after the write (M.DROPPED) or nil.
-- A buffer that is no notebook is fired as it is. Never raises: a fault of the guard is logged, said as an
-- error of the event, and the save goes on.
--
-- ALE's fix on save of a notebook (g:ale_fix_on_save) is moved from the notebook to the scratch of its code view:
-- ALE's own autocmd of BufWritePost sees the setting off while the event fires, and the fix starts once it has.
function M.fire(buf, event, run)
  if not is_notebook(buf) or event ~= "BufWritePost" or not ale_fix_on_save(buf) then
    return fire_guarded(buf, event, run)
  end
  local old = vim.b[buf].ale_fix_on_save
  vim.b[buf].ale_fix_on_save = 0
  local pok, ok, err, warn = pcall(fire_guarded, buf, event, run)
  if api.nvim_buf_is_valid(buf) then vim.b[buf].ale_fix_on_save = old end
  if not pok then
    Log.error("savehooks: " .. event .. ": " .. tostring(ok))
    return false, tostring(ok):match("^[^\n]*")
  end
  if api.nvim_buf_is_valid(buf) and is_notebook(buf) then
    local fok, ferr = pcall(M.ale_fix, buf)
    if not fok then
      Log.error("savehooks: " .. event .. ": ALE's fix on save: " .. tostring(ferr))
      if ok then ok, err = false, "ALE's fix on save: " .. tostring(ferr):match("^[^\n]*") end
    end
  end
  return ok, err, warn
end

return M
