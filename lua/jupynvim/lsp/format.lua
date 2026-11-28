-- Format on save for a notebook, with conform.nvim.
--
-- :w of a notebook fires BufWritePre and BufWritePost (init.lua, M._bufwrite),
-- so every hook of an editor setup runs for it as for a file. The two ways
-- conform.nvim formats on save need more than the event, because conform reads
-- the whole buffer, and a notebook's buffer is the rendered notebook (separator
-- rows, markdown cells, outputs), not a program:
--
--   * a BufWritePre autocmd that calls conform.format (LazyVim's autoformat),
--     or a key that does: M.install wraps `require("conform").format` once.
--     For a notebook buffer the wrapper formats the code view (lsp/codeview.lua)
--     with every row that is not code marked by a comment (lsp/savehooks.lua,
--     M.view): the command-line formatters run on it through conform's own
--     `format_lines`, and what they return is written to the code rows only,
--     whole or not at all (M.result_edits), so no formatter is ever given a
--     markdown cell, a separator or an output, no error comes of a save, and
--     no formatted row lands in another cell. Language-server formatting goes
--     through the original function, with no command-line formatter (the
--     bridge answers it per code cell: lsp/translate.lua), and the two are
--     ordered as conform orders them, by `lsp_format` (never, fallback,
--     prefer, first, last). Any other buffer goes to conform as it is.
--
--   * conform's own `format_on_save` and `format_after_save`: conform's autocmds
--     skip a buffer whose 'buftype' is not "", which a notebook's is
--     ("acwrite"). M.on_save runs what they would run, with the options conform
--     keeps in its setup (the `opts` upvalue of the autocmd's callback).
--
-- Nothing here is polled: conform is wrapped when it is loaded (M.setup, the
-- LazyLoad event lazy.nvim fires, a notebook's attach and its save).

local M = {}

local api = vim.api
local LEVELS = vim.log.levels

-- conform tables already wrapped (a table made again by a reload is wrapped again)
local wrapped = setmetatable({}, { __mode = "k" })

local function is_notebook(buf)
  return type(buf) == "number" and api.nvim_buf_is_valid(buf) and require("jupynvim.notebook").get(buf) ~= nil
end

local function log(level, msg)
  local Log = require("jupynvim.log")
  if level >= LEVELS.ERROR then Log.error(msg)
  elseif level >= LEVELS.WARN then Log.warn(msg)
  else Log.info(msg) end
end

-- ── conform's options for a call, as conform.format resolves them ────────────

local DEFAULT_KEYS = { "timeout_ms", "lsp_format", "quiet", "stop_after_first" }
local FILETYPE_KEYS = { "name", "id", "filter" }

local function merge_keys(a, b, with_filetype_keys)
  for _, k in ipairs(DEFAULT_KEYS) do
    if a[k] == nil then a[k] = b[k] end
  end
  if with_filetype_keys then
    for _, k in ipairs(FILETYPE_KEYS) do
      if a[k] == nil then a[k] = b[k] end
    end
  end
  return a
end

-- the options a filetype's entry of formatters_by_ft carries (conform's most
-- specific configured filetype of the buffer, then "_")
local function filetype_opts(conform, buf)
  local ft = vim.bo[buf].filetype
  local list = { ft }
  local parts = vim.split(ft, ".", { plain = true })
  for i = #parts, 1, -1 do list[#list + 1] = parts[i] end
  list[#list + 1] = "_"
  for _, name in ipairs(list) do
    local entry = (conform.formatters_by_ft or {})[name]
    if type(entry) == "table" and next(entry) ~= nil or type(entry) == "function" then
      if type(entry) == "function" then entry = entry(buf) end
      return merge_keys({}, entry or {}, true)
    end
  end
  return {}
end

-- conform's range of the visual selection, rows 1-based and columns 0-based
local function selection_range(buf, mode)
  local s, e = vim.fn.getpos("v"), vim.fn.getpos(".")
  local sr, sc, er, ec = s[2], s[3], e[2], e[3]
  if sr == er and ec < sc then
    sc, ec = ec, sc
  elseif er < sr then
    sr, er, sc, ec = er, sr, ec, sc
  end
  if mode == "V" then
    sc = 1
    ec = #api.nvim_buf_get_lines(buf, er - 1, er, true)[1]
  end
  return { start = { sr, sc - 1 }, ["end"] = { er, ec - 1 } }
end

-- The options of `opts` with what conform adds to them (the filetype's, the
-- defaults, the compatibility names). `explicit`: the caller named formatters.
local function resolve_opts(conform, buf, opts)
  local o = vim.tbl_extend("force", {}, opts)
  local explicit = o.formatters ~= nil
  if not explicit then merge_keys(o, filetype_opts(conform, buf), true) end
  merge_keys(o, conform.default_format_opts or {})
  o = vim.tbl_extend("keep", o, {
    timeout_ms = 1000, async = false, dry_run = false, lsp_format = "never",
    quiet = false, undojoin = false, stop_after_first = false,
  })
  o.bufnr = buf
  if o.lsp_fallback == true then o.lsp_format = "fallback"
  elseif o.lsp_fallback == "always" then o.lsp_format = "last" end
  local mode = api.nvim_get_mode().mode
  if not o.range and (mode == "v" or mode == "V") then o.range = selection_range(buf, mode) end
  return o, explicit
end

-- the clients that format the buffer (conform's lsp_format.get_format_clients)
local function format_clients(o)
  local method = o.range and "textDocument/rangeFormatting" or "textDocument/formatting"
  local clients = vim.lsp.get_clients({ id = o.id, bufnr = o.bufnr, name = o.name, method = method })
  if o.filter then clients = vim.tbl_filter(o.filter, clients) end
  return clients
end

-- ── the command-line formatters, on the code view ────────────────────────────

local notified = {}

local function say(msg, level)
  vim.schedule(function() vim.notify(msg, level) end)
end

-- What conform tells of an error of a formatter (conform.format's handle_result)
local function report(conform, o, err)
  local msg = type(err) == "table" and err.message or tostring(err)
  local code = type(err) == "table" and err.code or nil
  local ok, errors = pcall(require, "conform.errors")
  local level, execution = LEVELS.ERROR, true
  if ok and type(errors) == "table" and code ~= nil then
    level = errors.level_for_code(code)
    execution = errors.is_execution_error(code)
  end
  log(level, "conform on a notebook: " .. tostring(msg))
  local should = not o.quiet and level >= LEVELS.WARN
  if execution then
    should = should and conform.notify_on_error ~= false and not (type(err) == "table" and err.debounce_message)
    msg = "Formatter failed. See :ConformInfo for details"
  end
  if should then say(msg, level) end
  return type(err) == "table" and err.message or tostring(err)
end

-- the edits of `rows` (what the formatters made of view `v`, lsp/savehooks.lua M.view) on the notebook's code
-- rows as they are in layout `now` (nil: as `v` saw them), those that touch the range when there is one; nil
-- when the result is not applied (said once at WARN)
local function edits_of(buf, v, rows, range, now)
  local HK = require("jupynvim.lsp.savehooks")
  local edits, why = HK.result_edits(buf, v, rows, now)
  if not edits then
    local msg = why == "changed" and HK.changed_message("conform") or HK.apart_message("conform")
    log(LEVELS.WARN, "conform on a notebook: " .. msg)
    say(msg, LEVELS.WARN)
    return nil
  end
  if range and #edits > 0 then
    local keep = {}
    for _, e in ipairs(edits) do
      local r = e.range
      if r and r.start.line <= range["end"][1] - 1 and r["end"].line >= range.start[1] - 1 then keep[#keep + 1] = e end
    end
    edits = keep
  end
  return edits
end

-- Run the formatters `names` (available ones) on the code view of `buf`, write
-- the result to the notebook's code rows, and call cb(err, did_edit) once.
local function run_cli(conform, o, names, cb)
  local buf = o.bufnr
  local CV = require("jupynvim.lsp.codeview")
  -- what the formatters are given (the code view with every other row marked: lsp/savehooks.lua M.view), its
  -- layout and its code key: an asynchronous result is applied when the code is the same when it arrives, whatever
  -- the plugin drew meanwhile (output rows, markdown, separators)
  local v = require("jupynvim.lsp.savehooks").view(buf)
  if not v then return cb("buffer is no notebook") end
  local lay0 = v.lay
  local key0 = CV.code_key(lay0)
  local rows = v.rows
  -- Neovim sets a buffer's changedtick to -1 as it exits; conform's format_after_save
  -- keeps the last one in b:last_changedtick for that
  local function changedtick()
    local t = api.nvim_buf_get_changedtick(buf)
    if t == -1 then return vim.b[buf].last_changedtick or -1 end
    return t
  end
  local tick = changedtick()
  local fopts = { bufnr = buf, timeout_ms = o.timeout_ms, quiet = true, async = o.async, stop_after_first = false }

  local function apply(err, new_rows)
    if err then return cb(report(conform, o, err)) end
    if not api.nvim_buf_is_valid(buf) then return cb("buffer was deleted") end
    local range = o.range
    local now
    if o.async and changedtick() ~= tick then
      local lay = CV.layout(buf)
      if not lay or CV.code_key(lay) ~= key0 then
        local msg = ("Async formatter discarding changes for %s: concurrent modification"):format(api.nvim_buf_get_name(buf))
        log(LEVELS.WARN, msg)
        return cb(msg)
      end
      -- only the plugin's drawing changed the notebook: the formatter's change goes on the rows now
      now = lay
      if range then
        local f = CV.map(lay0, lay)
        local a, b = f(range.start[1] - 1), f(range["end"][1] - 1)
        if a and b then range = { start = { a + 1, range.start[2] }, ["end"] = { b + 1, range["end"][2] } } end
      end
    end
    local edits = edits_of(buf, v, new_rows or rows, range, now)
    if not edits or #edits == 0 then return cb(nil, false) end
    if o.dry_run then return cb(nil, true) end
    if o.undojoin then pcall(vim.cmd.undojoin) end
    vim.lsp.util.apply_text_edits(edits, buf, "utf-8")
    return cb(nil, true)
  end

  if o.async then
    conform.format_lines(names, rows, fopts, apply)
  else
    local err, new_rows = conform.format_lines(names, rows, fopts)
    apply(err, new_rows)
  end
end

-- ── the wrapper of conform.format ────────────────────────────────────────────

local function format_notebook(orig, conform, buf, opts, callback)
  local o, explicit = resolve_opts(conform, buf, opts)
  callback = callback or function() end
  local done = false
  local function finish(err, did_edit)
    if done then return end
    done = true
    return callback(err, did_edit)
  end

  -- the command-line formatters that will run: the names the caller gave, or
  -- those configured for the buffer, the available ones
  local names = opts.formatters
  if names == nil then
    if type(conform.list_formatters_for_buffer) == "function" then
      names = conform.list_formatters_for_buffer(buf)
    else
      names = vim.tbl_map(function(f) return f.name end, conform.list_formatters(buf))
    end
  end
  local cli = names
  if type(conform.resolve_formatters) == "function" then
    cli = vim.tbl_map(function(f) return f.name end,
      conform.resolve_formatters(names, buf, not o.quiet and explicit, o.stop_after_first))
  elseif o.stop_after_first then
    cli = { names[1] }
  end
  local any_cli = #cli > 0
  local has_lsp = #format_clients(o) > 0
  local lsp_format = o.lsp_format

  -- language-server formatting: the original function with no command-line
  -- formatter, which formats with the buffer's servers alone
  local function run_lsp(cb)
    local lo = {}
    for _, k in ipairs({ "timeout_ms", "async", "quiet", "range", "id", "name", "filter", "formatting_options",
                         "dry_run", "undojoin" }) do
      lo[k] = o[k]
    end
    lo.formatters = {}
    lo.bufnr = buf
    lo.lsp_format = "prefer"
    orig(lo, cb)
  end

  if has_lsp and (lsp_format == "prefer" or (lsp_format ~= "never" and not any_cli)) then
    run_lsp(finish)
    return true
  elseif has_lsp and lsp_format == "first" then
    run_lsp(function(err, did_edit)
      if err or (did_edit and o.dry_run) then return finish(err, did_edit) end
      if not any_cli then return finish(nil, did_edit) end
      run_cli(conform, o, cli, function(err2, did2) finish(err2, did_edit or did2) end)
    end)
    return true
  elseif any_cli then
    run_cli(conform, o, cli, function(err, did_edit)
      if err or (o.dry_run and did_edit) then return finish(err, did_edit) end
      if lsp_format == "last" and has_lsp then
        return run_lsp(function(err2, did2) finish(err2, did_edit or did2) end)
      end
      finish(nil, did_edit)
    end)
    return true
  end
  local ft = vim.bo[buf].filetype
  if next(names) ~= nil and not notified[ft] and not o.quiet and conform.notify_no_formatters ~= false then
    notified[ft] = true
    say(("Formatters unavailable for %s file"):format(ft), LEVELS.WARN)
  end
  finish("No formatters available for buffer")
  return false
end

-- ── the file a formatter is told it formats ─────────────────────────────────
-- conform takes a buffer with a 'buftype' (a notebook's is acwrite) for one
-- with no file: its formatters are told they format `<cwd>/unnamed_temp.<ext>`
-- in Neovim's working folder (conform.runner.build_context), so black and ruff
-- would read the pyproject.toml or ruff.toml of that folder, a formatter that
-- needs a root (require_cwd) would be unavailable, and one that reads a file
-- (stdin = false) would write its temporary file there. For a notebook the
-- context is that of a file of the kernel's language next to it,
-- `<notebook path><ext>` (the name HK.scratch_new gives), as conform makes it
-- for such a file: a formatter reads the configuration of the notebook's own
-- project, wherever Neovim was started. A notebook of a remote keeps conform's
-- context, as its folder is not on this machine.

-- `ctx` (what conform's build_context made for notebook `buf` and formatter config `config`) as for that file
local function notebook_context(ctx, buf, config)
  local nb = require("jupynvim.notebook").get(buf)
  if not nb or nb.alias then return ctx end
  local path = require("jupynvim")._file_name(buf)
  if path == "" then return ctx end
  local file = path .. require("jupynvim.lsp.savehooks").extension(buf)
  local dir = vim.fs.dirname(file)
  local filename = file
  if type(config) == "table" and not config.stdin then
    -- (conform's temporary file of a formatter that reads a file: its tmpfile_format, by default
    -- `.conform.$RANDOM.$FILENAME`, next to the file)
    local template = type(config.tmpfile_format) == "string" and config.tmpfile_format or ".conform.$RANDOM.$FILENAME"
    local base = vim.fs.basename(file):gsub("%%", "%%%%")
    local tmp = template:gsub("%$RANDOM", tostring(math.random(1000000, 9999999))):gsub("%$FILENAME", base)
    filename = tmp:sub(1, 1) == "/" and tmp or (dir .. "/" .. tmp)
  end
  ctx.filename, ctx.dirname = filename, dir
  return ctx
end

-- Wrap conform's build_context once (the module conform requires each time it uses it, so the wrapper is what every
-- formatter run and every availability check of a formatter reads).
local function install_context()
  local ok, runner = pcall(require, "conform.runner")
  if not ok or type(runner) ~= "table" or type(runner.build_context) ~= "function" or wrapped[runner] then return end
  wrapped[runner] = true
  local orig = runner.build_context
  runner.build_context = function(bufnr, config, range)
    local ctx = orig(bufnr, config, range)
    local buf = bufnr
    if buf == nil or buf == 0 then buf = api.nvim_get_current_buf() end
    if type(ctx) == "table" and is_notebook(buf) then
      local ok2, c2 = pcall(notebook_context, ctx, buf, config)
      if ok2 then return c2 end
      log(LEVELS.ERROR, "conform on a notebook: " .. tostring(c2))
    end
    return ctx
  end
end

-- Wrap `require("conform").format` once, when conform is loaded. Cheap to call
-- again: it is called from the setup, the LazyLoad event, a notebook's attach
-- and every save.
function M.install()
  local conform = package.loaded.conform
  if type(conform) ~= "table" or type(conform.format) ~= "function" then return end
  install_context()
  if wrapped[conform] then return end
  wrapped[conform] = true
  local orig = conform.format
  conform.format = function(opts, callback)
    local buf = type(opts) == "table" and (opts.bufnr or opts.buf) or 0
    if buf == nil or buf == 0 then buf = api.nvim_get_current_buf() end
    if not is_notebook(buf) then return orig(opts, callback) end
    local ok, res = pcall(format_notebook, orig, conform, buf, opts or {}, callback)
    if ok then return res end
    -- a fault of this path is never a formatter run on the notebook's whole
    -- buffer (the error every save would show)
    log(LEVELS.ERROR, "conform on a notebook: " .. tostring(res))
    if callback then callback(tostring(res):match("^[^\n]*")) end
    return false
  end
end

-- the Lua value of upvalue `name` of `fn`, and its index
local function upvalue(fn, name)
  for i = 1, 255 do
    local n, v = debug.getupvalue(fn, i)
    if n == nil then return nil end
    if n == name then return v, i end
  end
  return nil
end

local logged_missing = false

-- conform's autocmd callback of `desc` on `event`, and the `opts` it was set up
-- with; nil when conform has none (no format_on_save), or none that can be read
local function conform_callback(event, desc)
  local ok, list = pcall(api.nvim_get_autocmds, { group = "Conform", event = event })
  if not ok then return nil end
  for _, ac in ipairs(list) do
    if ac.desc == desc and type(ac.callback) == "function" then
      local opts = upvalue(ac.callback, "opts")
      if type(opts) == "table" then return ac.callback, opts end
      if not logged_missing then
        logged_missing = true
        log(LEVELS.INFO, "format on save: conform's options were not found in its autocmd; conform's own format on save does not run for a notebook")
      end
    end
  end
  return nil
end

-- What conform's own autocmd of the save does, for notebook (or jupynvim://
-- file) `buf`, whose 'buftype' conform's callback does not accept: phase "pre" is format_on_save
-- (before the file is written, synchronously), "post" is format_after_save
-- (asynchronously, followed by an update that writes the formatted notebook).
function M.on_save(buf, phase)
  local conform = package.loaded.conform
  -- a notebook, or a file of a remote (jupynvim://), which Neovim writes through a BufWriteCmd as well
  if type(conform) ~= "table" or not api.nvim_buf_is_valid(buf)
      or not (is_notebook(buf) or vim.b[buf].jupynvim_remote_path ~= nil) then
    return
  end
  M.install()
  if phase == "pre" then
    local _, opts = conform_callback("BufWritePre", "Format on save")
    if not opts then return end
    local args, callback = opts.format_on_save, nil
    if type(args) == "function" then args, callback = args(buf) end
    if args then
      conform.format(vim.tbl_deep_extend("force", args, { bufnr = buf, async = false }), callback)
    end
    return
  end
  local cb, opts = conform_callback("BufWritePost", "Format after save")
  if not opts or vim.b[buf].conform_applying_formatting then return end
  local args, callback = opts.format_after_save, nil
  if type(args) == "function" then args, callback = args(buf) end
  if not args then return end
  -- conform waits for what still runs when Neovim exits (its VimLeavePre): the
  -- count it keeps is an upvalue the callbacks of its autocmds share
  local function count(delta)
    local n, i = upvalue(cb, "num_running_format_jobs")
    if i then pcall(debug.setupvalue, cb, i, (tonumber(n) or 0) + delta) end
  end
  count(1)
  conform.format(vim.tbl_deep_extend("force", args, { bufnr = buf, async = true }), function(err, ...)
    count(-1)
    if not err and api.nvim_buf_is_valid(buf) then
      api.nvim_buf_call(buf, function()
        vim.b[buf].conform_applying_formatting = true
        -- (Neovim writes a buffer of type acwrite only through its BufWriteCmd, which an
        -- autocmd that is running cannot start: Neovim's exit waits for the formatter
        -- inside conform's VimLeavePre. The write is then the plugin's own.)
        if not pcall(vim.cmd.update) and vim.bo[buf].modified then
          pcall(function() require("jupynvim")._bufwrite(buf, "nb") end)
        end
        vim.b[buf].conform_applying_formatting = false
      end)
    end
    if callback then callback(err, ...) end
  end)
end

-- Wrap conform when it is loaded now, and when lazy.nvim loads it later.
function M.setup()
  api.nvim_create_autocmd("User", {
    group = api.nvim_create_augroup("jupynvim.lsp.format", { clear = true }),
    pattern = "LazyLoad",
    callback = function()
      M.install()
      -- (a plugin lazy.nvim loaded may be one whose commands read the whole buffer: a command stub it
      -- replaces with the plugin's own changes nothing that exists)
      pcall(function() require("jupynvim.lsp.savehooks").install_all(true) end)
    end,
  })
  M.install()
end

return M
