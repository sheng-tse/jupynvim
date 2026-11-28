-- A stand-in for conform.nvim (the behavior of commit 016802d that a notebook
-- meets), for the specs of format on save (tests/spec/lsp/save_spec.lua). It is
-- written from conform's documentation and public behavior, not copied, and
-- keeps the parts the plugin reads or relies on:
--
--   * setup(opts) makes the augroup "Conform" with the autocmds "Format on
--     save" (BufWritePre) and "Format after save" (BufWritePost), pattern "*",
--     whose callbacks keep the setup's `opts` as an upvalue and return at once
--     for a buffer whose 'buftype' is not "" (a notebook's is "acwrite");
--   * format(opts, callback), format_lines(names, lines, opts, callback),
--     list_formatters(bufnr), list_formatters_for_buffer(bufnr),
--     list_formatters_to_run(bufnr), resolve_formatters, formatters_by_ft,
--     formatters, default_format_opts, notify_on_error, notify_no_formatters;
--   * the options timeout_ms, bufnr, async, dry_run, lsp_format ("never",
--     "fallback", "prefer", "first", "last"), quiet, stop_after_first,
--     undojoin, range, formatters, id, name, filter and formatting_options;
--     a filetype's entry of formatters_by_ft may carry options;
--   * the formatters are Lua ones (M.builtin, or in `formatters`): `format(self, ctx,
--     lines, callback)`; an asynchronous run
--     calls them from the event loop;
--   * the language-server step formats with the buffer's clients and converts
--     a single edit of the whole buffer into the rows that differ, as conform
--     does, before it applies the edits with vim.lsp.util.apply_text_edits;
--   * a formatter's error is notified as "Formatter failed. See :ConformInfo
--     for details" unless `quiet` or notify_on_error = false.
local M = {}

M.formatters_by_ft = {}
M.formatters = {}

-- The formatters the stand-in has built in (conform has a module for each, conform.formatters.<name>), all Lua
-- ones: `format(self, ctx, lines, callback)` calls callback(err, lines).
M.builtin = {
  -- reads a Python program: a row that is not Python (the separator rows of a notebook's buffer: a program holds
  -- none) is an error, as a real formatter's parse error is; `NAME=VALUE` becomes `NAME = VALUE`; every other row
  -- is kept as it is
  fakefmt = {
    format = function(_, _, lines, callback)
      local out = {}
      for i, line in ipairs(lines) do
        if line:find("^# %%%%%[jupynvim:") then
          return callback("fakefmt: row " .. i .. " is not Python: " .. line)
        end
        local name, value = line:match("^(%s*[%a_][%w_]*)=([^=].*)$")
        out[i] = name and (name .. " = " .. value) or line
      end
      callback(nil, out)
    end,
  },
  -- always fails, as a formatter that cannot read its input does
  failfmt = {
    format = function(_, _, _, callback) callback("failfmt: cannot format") end,
  },
}
M.notify_on_error = true
M.notify_no_formatters = true
M.default_format_opts = {}

local notify = vim.schedule_wrap(function(...) vim.notify(...) end)
local errors = require("conform.errors")

local DEFAULT_KEYS = { "timeout_ms", "lsp_format", "quiet", "stop_after_first" }
local FILETYPE_KEYS = { "name", "id", "filter" }

local function merge_default_opts(a, b, with_filetype_keys)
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

-- Neovim sets a buffer's changedtick to -1 as it exits; format_after_save keeps the last one (BufWinLeave)
local function buf_changedtick(bufnr)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  if tick == -1 then return vim.b[bufnr].last_changedtick or -1 end
  return tick
end

---@param opts? table
M.setup = function(opts)
  opts = opts or {}
  M.formatters = vim.tbl_extend("force", M.formatters, opts.formatters or {})
  M.formatters_by_ft = vim.tbl_extend("force", M.formatters_by_ft, opts.formatters_by_ft or {})
  M.default_format_opts = vim.tbl_extend("force", M.default_format_opts, opts.default_format_opts or {})
  if opts.notify_on_error ~= nil then M.notify_on_error = opts.notify_on_error end
  if opts.notify_no_formatters ~= nil then M.notify_no_formatters = opts.notify_no_formatters end

  local aug = vim.api.nvim_create_augroup("Conform", { clear = true })
  if opts.format_on_save then
    if type(opts.format_on_save) == "boolean" then opts.format_on_save = {} end
    vim.api.nvim_create_autocmd("BufWritePre", {
      desc = "Format on save",
      pattern = "*",
      group = aug,
      callback = function(args)
        if not vim.api.nvim_buf_is_valid(args.buf) or vim.bo[args.buf].buftype ~= "" then return end
        local format_args, callback = opts.format_on_save, nil
        if type(format_args) == "function" then format_args, callback = format_args(args.buf) end
        if format_args then
          local sync_format_opts = vim.tbl_deep_extend("force", format_args, { buf = args.buf, async = false })
          M.format(sync_format_opts, callback)
        end
      end,
    })
  end

  if opts.format_after_save then
    if type(opts.format_after_save) == "boolean" then opts.format_after_save = {} end
    local exit_timeout = 1000
    local num_running_format_jobs = 0
    vim.api.nvim_create_autocmd("BufWritePost", {
      desc = "Format after save",
      pattern = "*",
      group = aug,
      callback = function(args)
        if not vim.api.nvim_buf_is_valid(args.buf) or vim.b[args.buf].conform_applying_formatting
            or vim.bo[args.buf].buftype ~= "" then
          return
        end
        local format_args, callback = opts.format_after_save, nil
        if type(format_args) == "function" then format_args, callback = format_args(args.buf) end
        if format_args then
          exit_timeout = format_args.timeout_ms or exit_timeout
          num_running_format_jobs = num_running_format_jobs + 1
          local async_format_opts = vim.tbl_deep_extend("force", format_args, { buf = args.buf, async = true })
          M.format(async_format_opts, function(err)
            num_running_format_jobs = num_running_format_jobs - 1
            if not err and vim.api.nvim_buf_is_valid(args.buf) then
              vim.api.nvim_buf_call(args.buf, function()
                vim.b[args.buf].conform_applying_formatting = true
                vim.cmd.update()
                vim.b[args.buf].conform_applying_formatting = false
              end)
            end
            if callback then callback(err) end
          end)
        end
      end,
    })
    vim.api.nvim_create_autocmd("BufWinLeave", {
      desc = "conform.nvim store changedtick for use during Neovim exit",
      pattern = "*",
      group = aug,
      callback = function(args)
        vim.b[args.buf].last_changedtick = vim.api.nvim_buf_get_changedtick(args.buf)
      end,
    })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      desc = "conform.nvim wait for running formatters before exit",
      pattern = "*",
      group = aug,
      callback = function()
        if num_running_format_jobs == 0 then return end
        vim.wait(exit_timeout, function() return num_running_format_jobs == 0 end, 10)
      end,
    })
  end
end

-- ── which formatters a buffer has ────────────────────────────────────────────

---@param bufnr integer
---@return string|nil the filetype of formatters_by_ft that applies, "_" included
local function get_matching_filetype(bufnr)
  local ft = vim.bo[bufnr].filetype
  local list = { ft }
  local parts = vim.split(ft, ".", { plain = true })
  for i = #parts, 1, -1 do table.insert(list, parts[i]) end
  table.insert(list, "_")
  for _, name in ipairs(list) do
    local entry = M.formatters_by_ft[name]
    if entry and not (type(entry) == "table" and vim.tbl_isempty(entry)) then return name end
  end
end

---@private
M.list_formatters_for_buffer = function(bufnr)
  if not bufnr or bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  local formatters, seen = {}, {}
  local function add(names)
    for _, name in ipairs(names) do
      assert(type(name) == "string", "nested {} is not supported: use stop_after_first")
      if not seen[name] then
        table.insert(formatters, name)
        seen[name] = true
      end
    end
  end
  local filetypes = {}
  local matching = get_matching_filetype(bufnr)
  if matching then table.insert(filetypes, matching) end
  table.insert(filetypes, "*")
  for _, ft in ipairs(filetypes) do
    local entry = M.formatters_by_ft[ft]
    if entry then add(type(entry) == "function" and entry(bufnr) or entry) end
  end
  return formatters
end

---@param bufnr integer
---@return table
local function get_opts_from_filetype(bufnr)
  local matching = get_matching_filetype(bufnr)
  if not matching then return {} end
  local entry = M.formatters_by_ft[matching]
  if type(entry) == "function" then entry = entry(bufnr) end
  return merge_default_opts({}, entry, true)
end

---@private
-- (a config with no `stdin` reads its input from stdin, as conform's default says)
local function with_stdin(config)
  if config.stdin ~= nil then return config end
  local c = vim.tbl_extend("force", {}, config)
  c.stdin = true
  return c
end

M.get_formatter_config = function(name)
  local override = M.formatters[name]
  if type(override) == "function" then override = override() end
  local builtin = M.builtin[name]
  if builtin then
    return with_stdin(override and vim.tbl_deep_extend("force", builtin, override) or builtin)
  end
  if override and override.format then return with_stdin(override) end
  return nil, "Unknown formatter. Formatter config missing or incomplete"
end

---@private
M.get_formatter_info = function(name, bufnr)
  local config, msg = M.get_formatter_config(name)
  if not config then
    return { name = name, command = name, available = false, available_msg = msg, error = true }
  end
  local ctx = require("conform.runner").build_context(bufnr or 0, config)
  if config.condition and not config:condition(ctx) then
    return { name = name, command = name, available = false, available_msg = "Condition failed" }
  end
  return { name = name, command = name, available = true }
end

---@private
M.resolve_formatters = function(names, bufnr, warn_on_missing, stop_after_first)
  local all = {}
  for _, name in ipairs(names) do
    assert(type(name) == "string", "nested {} is not supported: use stop_after_first")
    local info = M.get_formatter_info(name, bufnr)
    if info.available then
      table.insert(all, info)
    elseif warn_on_missing then
      notify(string.format("Formatter '%s' unavailable: %s", info.name, info.available_msg), vim.log.levels.WARN)
    end
    if stop_after_first and #all > 0 then break end
  end
  return all
end

M.list_formatters = function(bufnr)
  if not bufnr or bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  return M.resolve_formatters(M.list_formatters_for_buffer(bufnr), bufnr, false, false)
end

-- ── the language-server step ─────────────────────────────────────────────────

local function get_format_clients(opts)
  local method = opts.range and "textDocument/rangeFormatting" or "textDocument/formatting"
  local clients = vim.lsp.get_clients({ id = opts.id, bufnr = opts.bufnr, name = opts.name, method = method })
  if opts.filter then clients = vim.tbl_filter(opts.filter, clients) end
  return clients
end

M.list_formatters_to_run = function(bufnr)
  if not bufnr or bufnr == 0 then bufnr = vim.api.nvim_get_current_buf() end
  local opts = vim.tbl_extend("keep", get_opts_from_filetype(bufnr), M.default_format_opts,
    { stop_after_first = false, lsp_format = "never", bufnr = bufnr })
  local formatters = M.resolve_formatters(M.list_formatters_for_buffer(bufnr), bufnr, false, opts.stop_after_first)
  local has_lsp = not vim.tbl_isempty(get_format_clients(opts))
  local any = not vim.tbl_isempty(formatters)
  if has_lsp and (opts.lsp_format == "prefer" or (opts.lsp_format ~= "never" and not any)) then
    return {}, true
  elseif has_lsp and opts.lsp_format == "first" then
    return formatters, true
  elseif any then
    return formatters, opts.lsp_format == "last" and has_lsp
  end
  return {}, false
end

-- the rows of `original` that differ from `new`, as edits on whole rows
local function rows_to_edits(original, new)
  local a = table.concat(original, "\n") .. "\n"
  local b = table.concat(new, "\n") .. "\n"
  local diff = vim.text and vim.text.diff or vim.diff
  local indices = diff(a, b, { result_type = "indices", algorithm = "histogram" })
  local edits = {}
  for _, idx in ipairs(indices) do
    local a_start, a_count, b_start, b_count = unpack(idx)
    local rows = vim.list_slice(new, b_start, b_start + b_count - 1)
    local text = #rows > 0 and (table.concat(rows, "\n") .. "\n") or ""
    local from = a_count == 0 and a_start or a_start - 1
    edits[#edits + 1] = {
      range = { start = { line = from, character = 0 }, ["end"] = { line = from + a_count, character = 0 } },
      newText = text,
    }
  end
  return edits
end

local function apply_text_edits(edits, bufnr, enc, dry_run, undojoin)
  if #edits == 1 and edits[1].range.start.line == 0 and edits[1].range.start.character == 0
      and edits[1].range["end"].line >= vim.api.nvim_buf_line_count(bufnr)
      and edits[1].range["end"].character == 0 then
    -- a single edit of the whole buffer: only the rows that differ are replaced
    local original = vim.api.nvim_buf_get_lines(bufnr, 0, -1, true)
    local new = vim.split(edits[1].newText, "\r?\n", {})
    if #new > 1 and new[#new] == "" then table.remove(new) end
    edits = rows_to_edits(original, new)
    enc = "utf-8"
  end
  if dry_run then return #edits > 0 end
  if undojoin then pcall(vim.cmd.undojoin) end
  vim.lsp.util.apply_text_edits(edits, bufnr, enc)
  return #edits > 0
end

---@param opts table
---@param callback fun(err?: string, did_edit?: boolean)
local function lsp_format_run(opts, callback)
  local bufnr = opts.bufnr
  local method = opts.range and "textDocument/rangeFormatting" or "textDocument/formatting"
  local clients = get_format_clients(opts)
  if #clients == 0 then return callback("[LSP] Format request failed, no matching language servers.") end
  local function params_for(client)
    local params = vim.lsp.util.make_formatting_params(opts.formatting_options)
    if opts.range then
      params.range = vim.lsp.util.make_given_range_params(opts.range.start, opts.range["end"], bufnr,
        client.offset_encoding).range
    end
    return params
  end
  if opts.async then
    local tick = buf_changedtick(bufnr)
    local did_edit = false
    local function step(idx, client)
      if not client then return callback(nil, did_edit) end
      client:request(method, params_for(client), function(err, result, ctx)
        if not result then return callback(err and tostring(err.message or err) or "No result returned from LSP formatter") end
        if not vim.api.nvim_buf_is_valid(bufnr) then return callback("buffer was deleted") end
        if tick ~= buf_changedtick(bufnr) then
          return callback("Async LSP formatter discarding changes: concurrent modification")
        end
        did_edit = apply_text_edits(result, ctx.bufnr, client.offset_encoding, opts.dry_run, opts.undojoin) or did_edit
        tick = buf_changedtick(bufnr)
        step(next(clients, idx))
      end, bufnr)
    end
    return step(next(clients))
  end
  local did_edit = false
  for _, client in pairs(clients) do
    local result, wait_error = client:request_sync(method, params_for(client), opts.timeout_ms or 1000, bufnr)
    local lsp_error = (result and result.err) or wait_error
    if result and result.result then
      did_edit = apply_text_edits(result.result, bufnr, client.offset_encoding, opts.dry_run, opts.undojoin) or did_edit
    elseif lsp_error then
      return callback(string.format("[LSP][%s] %s", client.name, tostring(lsp_error.message or lsp_error)))
    end
  end
  callback(nil, did_edit)
end

-- ── running formatters on lines ──────────────────────────────────────────────

-- one formatter on `lines`: callback(err, lines), err a { code, message } table
local function run_formatter(name, bufnr, lines, async, timeout_ms, callback)
  local config = M.get_formatter_config(name)
  local ctx = require("conform.runner").build_context(bufnr, config)
  local function done(err, out)
    if err then return callback({ code = errors.ERROR_CODE.RUNTIME, message = name .. ": " .. tostring(err) }) end
    callback(nil, out)
  end
  if async then
    vim.schedule(function() config.format(config, ctx, lines, done) end)
    return
  end
  local result
  config.format(config, ctx, lines, function(err, out) result = { err, out } end)
  if not vim.wait(timeout_ms, function() return result ~= nil end, 5) then
    return callback({ code = errors.ERROR_CODE.TIMEOUT, message = name .. ": timed out" })
  end
  done(result[1], result[2])
end

local function run_formatters(formatters, bufnr, lines, async, timeout_ms, callback)
  local idx, final_err = 1, nil
  local function next_one()
    local f = formatters[idx]
    if not f then return callback(final_err, lines) end
    idx = idx + 1
    run_formatter(f.name, bufnr, lines, async, timeout_ms, function(err, out)
      if err then final_err = final_err or err else lines = out or lines end
      next_one()
    end)
  end
  next_one()
end

---Process lines with formatters
---@param formatter_names string[]
---@param lines string[]
---@param opts? table
---@param callback? fun(err: nil|table, lines: nil|string[])
M.format_lines = function(formatter_names, lines, opts, callback)
  opts = vim.tbl_extend("keep", opts or {}, { timeout_ms = 1000, bufnr = 0, async = false, quiet = false,
                                              stop_after_first = false })
  if opts.bufnr == 0 then opts.bufnr = vim.api.nvim_get_current_buf() end
  callback = callback or function() end
  local formatters = M.resolve_formatters(formatter_names, opts.bufnr, not opts.quiet, opts.stop_after_first)
  if vim.tbl_isempty(formatters) then
    callback(nil, lines)
    return
  end
  if opts.async then
    run_formatters(formatters, opts.bufnr, lines, true, opts.timeout_ms, callback)
    return
  end
  local err, out
  run_formatters(formatters, opts.bufnr, lines, false, opts.timeout_ms, function(e, o) err, out = e, o end)
  callback(err, out)
  return err, out
end

-- ── format ───────────────────────────────────────────────────────────────────

local has_notified_ft_no_formatters = {}

---Format a buffer
---@param opts? table
---@param callback? fun(err: nil|string, did_edit: nil|boolean)
---@return boolean true if any formatters were attempted
M.format = function(opts, callback)
  opts = opts or {}
  local has_explicit_formatters = opts.formatters ~= nil
  if not has_explicit_formatters then
    merge_default_opts(opts, get_opts_from_filetype(opts.bufnr or vim.api.nvim_get_current_buf()), true)
  end
  merge_default_opts(opts, M.default_format_opts)
  opts = vim.tbl_extend("keep", opts, {
    timeout_ms = 1000, bufnr = 0, async = false, dry_run = false, lsp_format = "never", quiet = false,
    undojoin = false, stop_after_first = false,
  })
  if opts.bufnr == 0 then opts.bufnr = vim.api.nvim_get_current_buf() end
  callback = callback or function() end

  local names = opts.formatters or M.list_formatters_for_buffer(opts.bufnr)
  local formatters = M.resolve_formatters(names, opts.bufnr, not opts.quiet and has_explicit_formatters,
    opts.stop_after_first)
  local has_lsp = not vim.tbl_isempty(get_format_clients(opts))

  local function handle_result(err, did_edit)
    if err then
      local level = errors.level_for_code(err.code)
      local should_notify = not opts.quiet and level >= vim.log.levels.WARN
      local msg = err.message
      if errors.is_execution_error(err.code) then
        should_notify = should_notify and M.notify_on_error
        msg = "Formatter failed. See :ConformInfo for details"
      end
      if should_notify then notify(msg, level) end
      return callback(err.message)
    end
    if not vim.api.nvim_buf_is_valid(opts.bufnr) then return callback("buffer was deleted") end
    if opts.dry_run and did_edit then
      callback(nil, true)
    elseif opts.lsp_format == "last" and has_lsp then
      lsp_format_run(opts, callback)
    else
      callback(nil, did_edit)
    end
  end

  local function run_cli(cb)
    local bufnr = opts.bufnr
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local tick = buf_changedtick(bufnr)
    run_formatters(formatters, bufnr, lines, opts.async, opts.timeout_ms, function(err, out)
      if err then return cb(err) end
      if not vim.api.nvim_buf_is_valid(bufnr) then return cb(nil, false) end
      if opts.async and tick ~= buf_changedtick(bufnr) then
        return cb({ code = errors.ERROR_CODE.CONFLICT, message = "concurrent modification" })
      end
      if vim.deep_equal(out, lines) then return cb(nil, false) end
      if opts.dry_run then return cb(nil, true) end
      if opts.undojoin then pcall(vim.cmd.undojoin) end
      vim.lsp.util.apply_text_edits(rows_to_edits(lines, out), bufnr, "utf-8")
      cb(nil, true)
    end)
  end

  if has_lsp and (opts.lsp_format == "prefer" or (opts.lsp_format ~= "never" and #formatters == 0)) then
    lsp_format_run(opts, callback)
    return true
  elseif has_lsp and opts.lsp_format == "first" then
    lsp_format_run(opts, function(err, did_edit)
      if err or (did_edit and opts.dry_run) then return callback(err, did_edit) end
      run_cli(function(err2, did2) handle_result(err2, did_edit or did2) end)
    end)
    return true
  elseif #formatters > 0 then
    run_cli(handle_result)
    return true
  end
  local ft = vim.bo[opts.bufnr].filetype
  if not vim.tbl_isempty(names) and not has_notified_ft_no_formatters[ft] and not opts.quiet
      and M.notify_no_formatters then
    notify(string.format("Formatters unavailable for %s file", ft), vim.log.levels.WARN)
    has_notified_ft_no_formatters[ft] = true
  end
  callback("No formatters available for buffer")
  return false
end

return M
