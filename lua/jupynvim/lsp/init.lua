-- Language servers on notebook buffers.
--
-- A server never sees a notebook buffer's own rows. What it is told (a code
-- view for a server without notebook support, the notebook protocol for one
-- with it) is decided per client in lsp/bridge.lua, which wraps each client
-- once: M.attach installs it in the `on_init` of every client it starts, and
-- LspAttach (M.on_attach) installs it on one somebody else started. What every
-- client answers about another document, and says on its own, is placed on a
-- notebook's rows by one more LspAttach hook for every buffer (M.setup,
-- bridge.install_answers). The functions of Neovim this module wraps are
-- vim.lsp.util.apply_text_edits (M.setup, below), for the edits a server makes
-- to a notebook (they change its code rows only, whatever the cell mode), and
-- vim.lsp.util.apply_text_document_edit, for an edit that Neovim applies after
-- the plugin drew rows since the server answered (a code action picked from its
-- menu, an accepted completion: both are moved to the rows now),
-- vim.uri_from_bufnr and vim.uri_to_bufnr (wrap_uris), which keep the file URI
-- of a notebook of a remote while its save events name it by its address, and
-- the functions of Neovim's LSP client that find a buffer by its name or read
-- its name (M._wrap_file_names, before the first such save event): the change
-- tracking, which then never takes the address for a rename, and the
-- diagnostics handlers, which then place the diagnostics of such a notebook on
-- it, and
-- vim.lsp.enable, so that a server
-- enabled after a notebook opened reaches it (M.setup). The kernel's
-- environment (its interpreter, project or libraries) reaches every server a
-- local notebook has: M.attach starts a Julia or R server once the kernel's
-- probe has answered, M.on_kernel brings a kernel that started or changed
-- (lsp/env.lua). Nothing here polls: a notebook with no server to attach waits
-- for the event that brings one (vim.lsp.enable, a plugin's setup), never for a
-- timer. Format on save with conform.nvim is in lsp/format.lua.

local M = {}

-- vim.lsp.util.apply_text_edits and apply_text_document_edit are wrapped once per Neovim session
local edits_wrapped = false
local tde_wrapped = false

-- Every edit a language-server client applies to a buffer (rename, a code
-- action from the menu, codeAction/resolve, a server's workspace/applyEdit,
-- formatting, willSaveWaitUntil, a completion's additional edits, an edit made
-- to a buffer shown in another window) ends in vim.lsp.util.apply_text_edits,
-- which each caller looks up through the module table at the time of the call.
-- For a notebook buffer two things differ from Neovim's function:
--   * the edit changes the notebook's code rows only (lsp/edits.lua): a server
--     without notebook support answers in the code view, where the markdown,
--     separator, output and magic rows are blank, and the edits go to the
--     original function as whole rows of code cells, in one call (one undo
--     step); an edit inside the rows of one cell is applied as it is, and so
--     are the edits of a server that holds the notebook as cells (made against
--     the cells' own text, magic rows included). An edit
--     that cannot be put on the rows is said once at WARN (the notebook is left
--     as it was), an error of that translation at ERROR in the log with a WARN
--     line, and nothing is applied;
--   * a notebook in cell command mode is not modifiable, so Neovim refuses the
--     edit (E21, "Buffer is not 'modifiable'"); the edit is the same one a
--     typed edit would be, so it runs with the buffer modifiable, as the
--     plugin's own cell operations do (cellmode.with_modifiable), and the mode
--     and 'modifiable' are what they were afterwards. A notebook the user made
--     nomodifiable in edit mode goes to Neovim's function with its refusal.
-- Buffer number 0 is the current buffer when that is a notebook (Neovim's
-- function requires an explicit number). A buffer that is not a notebook goes to
-- Neovim's function unchanged.
local function wrap_apply_text_edits()
  if edits_wrapped then return end
  local util = vim.lsp and vim.lsp.util
  if not (util and type(util.apply_text_edits) == "function") then return end
  edits_wrapped = true
  local orig = util.apply_text_edits
  local Notebook, CM, ED, Log
  util.apply_text_edits = function(text_edits, bufnr, position_encoding, change_annotations)
    -- a number and a loaded buffer first: the cheap test that keeps every other
    -- buffer (a source file, a scratch buffer) on Neovim's own path
    if type(bufnr) == "number" then
      local buf = bufnr
      if buf == 0 then buf = vim.api.nvim_get_current_buf() end
      if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
        Notebook = Notebook or require("jupynvim.notebook")
        if Notebook.get(buf) and type(text_edits) == "table" and next(text_edits) ~= nil then
          ED = ED or require("jupynvim.lsp.edits")
          Log = Log or require("jupynvim.log")
          CM = CM or require("jupynvim.notebook.cellmode")
          -- an edit the bridge stamped (lsp/edits.lua, ED.stamp) that Neovim applies after the plugin drew rows
          -- since (a completion accepted after its menu, a code action's changes picked after its menu) is moved to the
          -- rows now first
          local okr, errr = pcall(ED.restamp, text_edits, text_edits, buf)
          if not okr then Log.error("lsp edits: an edit could not be moved to the rows now: " .. tostring(errr)) end
          local ok, edits2, warning = pcall(ED.to_cells, buf, text_edits, position_encoding, orig, change_annotations)
          if not ok then
            Log.error("lsp edits: an edit could not be put on the notebook's code rows: " .. tostring(edits2))
            vim.notify("jupynvim: an edit could not be applied to the notebook", vim.log.levels.WARN)
            return
          end
          if warning then
            Log.warn("lsp edits: " .. warning)
            vim.notify(warning, vim.log.levels.WARN)
          end
          if next(edits2) == nil then return end
          if CM.is_command(buf) and not vim.bo[buf].modifiable then
            local res
            CM.with_modifiable(buf, function()
              res = vim.F.pack_len(orig(edits2, buf, position_encoding, change_annotations))
            end)
            return vim.F.unpack_len(res)
          end
          return orig(edits2, buf, position_encoding, change_annotations)
        end
      end
    end
    return orig(text_edits, bufnr, position_encoding, change_annotations)
  end
end

-- vim.lsp.util.apply_text_document_edit (a WorkspaceEdit's `documentChanges`, a code action's or a rename's) is
-- wrapped once per Neovim session: a TextDocumentEdit the bridge stamped (lsp/edits.lua, ED.stamp) that Neovim applies
-- after the plugin drew rows since the answer (a code action picked from its menu) is moved to the rows now, and its
-- version becomes the changedtick now, as long as the code is the code of the stamp: Neovim refuses a versioned edit
-- of a buffer that is newer than it is. When the code changed meanwhile nothing is touched and Neovim's own rule
-- stands (`newer than edits`, as on a file).
local function wrap_apply_text_document_edit()
  if tde_wrapped then return end
  local util = vim.lsp and vim.lsp.util
  if not (util and type(util.apply_text_document_edit) == "function") then return end
  tde_wrapped = true
  local orig = util.apply_text_document_edit
  local ED, Log
  util.apply_text_document_edit = function(tde, ...)
    ED = ED or require("jupynvim.lsp.edits")
    if type(tde) == "table" and ED.STAMP[tde] ~= nil then
      local ok, v = pcall(ED.restamp, tde, tde.edits)
      if not ok then
        Log = Log or require("jupynvim.log")
        Log.error("lsp edits: an edit could not be moved to the rows now: " .. tostring(v))
      elseif v and type(tde.textDocument) == "table" and type(tde.textDocument.version) == "number" then
        tde.textDocument.version = v
      end
    end
    return orig(tde, ...)
  end
end

-- vim.uri_from_bufnr and vim.uri_to_bufnr are wrapped once per Neovim session. A notebook of a remote is named by its
-- address (jupynvim://<alias><path>) while the hooks of its save events run (init.lua, as_address), and a URI made from
-- a name with a scheme is the name itself: Neovim's willSave and didSave, and everything else a client sends or reads
-- for the buffer in that time, would name a document the server never opened. For such a buffer (M._renamed) the
-- wrappers answer the file URI the buffer has the rest of the time, and the buffer that URI belongs to; every other
-- buffer and URI goes to Neovim's function.
local uris_wrapped = false
local function wrap_uris()
  if uris_wrapped then return end
  if not (type(vim.uri_from_bufnr) == "function" and type(vim.uri_to_bufnr) == "function") then return end
  uris_wrapped = true
  local from, to = vim.uri_from_bufnr, vim.uri_to_bufnr
  local J
  vim.uri_from_bufnr = function(bufnr)
    J = J or require("jupynvim")
    if next(J._renamed) ~= nil then
      local r = J._renamed[(bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr]
      if r then return r.uri end
    end
    return from(bufnr)
  end
  vim.uri_to_bufnr = function(uri)
    J = J or require("jupynvim")
    for buf, r in pairs(J._renamed) do
      if r.uri == uri then return buf end
    end
    return to(uri)
  end
end

-- The functions of Neovim's LSP client that find a buffer by its name, or read the name of one, are wrapped once per
-- Neovim session. A notebook of a remote goes by its address while its save events run (M._renamed), and a server
-- that answers then must still meet the notebook under its own name:
--   * the change tracking (vim.lsp._changetracking) keeps the name of each buffer a client holds, read when the client
--     attaches (init), and compares it with the name the buffer has at each save (Neovim 0.12: _send_did_save reads
--     it; 0.11: the save handler reads it and gives it to _get_and_set_name). A name that changed is a rename, told to
--     the server as a close of the old document and an open of the new one: the server drops the notebook and reads
--     it again, and its diagnostics go away and come back;
--   * the diagnostics a server publishes or answers a pull with (vim.lsp.diagnostic, on_publish_diagnostics and
--     on_diagnostic) go to the buffer of the file their URI names, found by its name (bufexists, bufadd): the
--     buffer the rename left under the notebook's own name, unloaded, which the end of the event wipes, so the
--     notebook would never get them and they would stay on a buffer that is gone.
-- Inside these calls the notebook is found by its own name and that name is read for it, so the address is never
-- taken for a rename and nothing of it is kept. Every other buffer and name, and every call made while no notebook
-- goes by its address, goes to Neovim's functions as is.
-- They are wrapped before the first save event of a notebook of a remote (init.lua as_address), the first time one
-- goes by its address: nothing is loaded or wrapped before.
local names_wrapped = false
local api, fn = vim.api, vim.fn
local J

-- the buffer in M._renamed whose own name is `name`, a name Neovim made of a URI (the file URI of the buffer)
local function renamed_by_name(R, name)
  if type(name) ~= "string" then return nil end
  for b, r in pairs(R) do
    if name == r.name or (name:sub(1, 1) == "/" and vim.uri_from_fname(name) == r.uri) then return b end
  end
  return nil
end

-- `f` with the buffers in M._renamed found by their own names and that name read for them: Neovim's code reads them
-- through the tables vim.api and vim.fn at the time of the call, and the call is synchronous, so Neovim's functions
-- are put back as soon as it returns, on every path
local function own_names(f)
  return function(...)
    J = J or require("jupynvim")
    local R = J._renamed
    if next(R) == nil then return f(...) end
    local get, add, exists = api.nvim_buf_get_name, rawget(fn, "bufadd"), rawget(fn, "bufexists")
    local add0, exists0 = fn.bufadd, fn.bufexists
    api.nvim_buf_get_name = function(b)
      local r = R[b == 0 and api.nvim_get_current_buf() or b]
      if r then return r.name end
      return get(b)
    end
    rawset(fn, "bufadd", function(name) return renamed_by_name(R, name) or add0(name) end)
    rawset(fn, "bufexists", function(name)
      if renamed_by_name(R, name) then return 1 end
      return exists0(name)
    end)
    local res = vim.F.pack_len(pcall(f, ...))
    api.nvim_buf_get_name = get
    rawset(fn, "bufadd", add)
    rawset(fn, "bufexists", exists)
    if not res[1] then error(res[2], 0) end
    return unpack(res, 2, res.n)
  end
end

function M._wrap_file_names()
  if names_wrapped then return end
  names_wrapped = true
  local ok, ct = pcall(require, "vim.lsp._changetracking")
  if ok and type(ct) == "table" then
    for _, k in ipairs({ "init", "_send_did_save" }) do
      if type(ct[k]) == "function" then ct[k] = own_names(ct[k]) end
    end
    -- (Neovim 0.11: the name the save handler read, the address, is given; the notebook's own name is kept, and the
    -- answer, the name kept before, is the address the handler compares with when that was the notebook's own name)
    if type(ct._get_and_set_name) == "function" then
      local get_and_set = ct._get_and_set_name
      ct._get_and_set_name = function(client, bufnr, name)
        J = J or require("jupynvim")
        local r = next(J._renamed) ~= nil and J._renamed[bufnr]
        if not r then return get_and_set(client, bufnr, name) end
        local old = get_and_set(client, bufnr, r.name)
        if old == r.name then return name end
        return old
      end
    end
  end
  local okd, diag = pcall(require, "vim.lsp.diagnostic")
  if okd and type(diag) == "table" then
    for _, k in ipairs({ "on_publish_diagnostics", "on_diagnostic" }) do
      if type(diag[k]) == "function" then diag[k] = own_names(diag[k]) end
    end
  end
end

-- Every client attached to any buffer has its answers about a notebook placed
-- on the notebook's rows (lsp/bridge.lua, install_answers): a server asked
-- about a .py file next to a notebook names the notebook's cells, or its file
-- on disk, in its locations and edits. The clients that are attached already
-- when the plugin is set up (a .py file was opened before the plugin was
-- loaded) get it now; every other one at LspAttach. (The group is cleared
-- when it is made, so setting up again makes one autocmd, not two.)
local function hook_answers()
  vim.api.nvim_create_autocmd("LspAttach", {
    group = vim.api.nvim_create_augroup("jupynvim.lsp.answers", { clear = true }),
    callback = function(args)
      local id = args.data and args.data.client_id
      local client = id and vim.lsp.get_client_by_id(id)
      if client then pcall(require("jupynvim.lsp.bridge").install_answers, client) end
    end,
  })
  local clients = vim.lsp.get_clients()
  if #clients > 0 then
    local bridge = require("jupynvim.lsp.bridge")
    for _, client in ipairs(clients) do pcall(bridge.install_answers, client) end
  end
end

-- vim.lsp.enable is wrapped once per Neovim session
local enable_wrapped = false
-- the names enabled since the last attach, and whether that attach is scheduled
local enabled_since = {}
local enabled_pending = false

-- Attach every open notebook of a filetype the newly enabled configs name, with
-- only those names. Neovim attaches an enabled config to the buffers it finds
-- through its own FileType callback, which skips a notebook (buftype
-- "acwrite"), so a config enabled after a notebook opened (mason-lspconfig does
-- it once its registry is ready, a user's own code at any time) would never
-- reach it. One pass for every enable made in a tick, whatever their number.
-- A notebook on a remote is one of them: its buffer is named by its path on the
-- remote and it gets these servers at its open as a local one does (the relay
-- of remote/lsp.lua is for jupynvim:// plain files, never a notebook).
local function attach_enabled()
  enabled_pending = false
  local names = enabled_since
  enabled_since = {}
  if next(names) == nil then return end
  local Notebook = require("jupynvim.notebook")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local nb = vim.api.nvim_buf_is_loaded(buf) and Notebook.get(buf)
    local ft = nb and vim.b[buf].jupynvim_filetype ~= nil and nb.notebook_meta and nb.notebook_meta.language
    local only
    if ft then
      for name in pairs(names) do
        local config = vim.lsp.config[name]
        if config and (not config.filetypes or vim.tbl_contains(config.filetypes, ft)) then
          only = only or {}
          only[name] = true
        end
      end
    end
    if only then
      local ok, err = pcall(M.attach, buf, ft, nb.kernel_python_path, nb.kernel_extra_paths, only)
      if not ok then require("jupynvim.log").error("lsp attach after enable: " .. tostring(err)) end
    end
  end
end

-- The original runs first (its errors are Neovim's own, and nothing is
-- scheduled after one); a name it enabled is attached to the open notebooks one
-- scheduled pass later, when the caller (a plugin's setup, a loop over the
-- installed servers) is done. A disable attaches nothing.
local function wrap_enable()
  if enable_wrapped then return end
  local lsp = vim.lsp
  if not (lsp and type(lsp.enable) == "function") then return end
  enable_wrapped = true
  local orig = lsp.enable
  lsp.enable = function(name, enable, ...)
    local res = vim.F.pack_len(orig(name, enable, ...))
    if enable ~= false then
      for _, n in ipairs(type(name) == "table" and name or { name }) do
        if type(n) == "string" then enabled_since[n] = true end
      end
      if not enabled_pending and next(enabled_since) ~= nil then
        enabled_pending = true
        vim.schedule(attach_enabled)
      end
    end
    return vim.F.unpack_len(res)
  end
end

-- The diagnostic filter that hides diagnostics outside code cells, the edit
-- wrapper above, the enable wrapper and the hook that places every client's
-- answers.
function M.setup()
  require("jupynvim.notebook.diag").setup()
  wrap_apply_text_edits()
  wrap_apply_text_document_edit()
  wrap_uris()
  wrap_enable()
  hook_answers()
  -- format on save with conform.nvim (lsp/format.lua): wrapped when it is
  -- loaded, and when lazy.nvim loads it later
  require("jupynvim.lsp.format").setup()
  -- the commands of formatter.nvim, neoformat and ALE on the notebooks, as the plugins' scripts are sourced
  -- (lsp/savehooks.lua)
  pcall(function() require("jupynvim.lsp.savehooks").setup() end)
end

-- The starts M.attach has decided on whose client does not exist yet: the root of
-- the notebook is on its way (a remote notebook's walk, a root_dir function that
-- answers later) or a Julia or R server waits for the probe of the kernel's
-- environment. inflight[buf][name] is the record of that start: the interpreter
-- the latest attach that was told one named (`py`, `extra`), for the start to
-- read when it launches. A start is cleared when it launches, whichever way
-- that ends, and on every path that abandons it. With has_client it is what
-- makes one client of a name per notebook, whatever order the attaches (the
-- enable wrapper's pass, the kernel's, the open's) come in.
local inflight = {}

-- The clients the notebooks' starts made, by id. vim.lsp's exit handler stops
-- the clients get_clients() gives, which leaves out one that has not finished
-- its initialize: its server, started detached, would run on after Neovim (a
-- server that never answered keeps running for good). At VimLeavePre such a
-- client is stopped here, by force (its process is sent SIGTERM), as the
-- probes are. One that is initialized vim.lsp's handler has asked to shut down
-- (it runs first: it was defined when vim.lsp loaded, before the first start
-- here), and it does not wait for the server unless the config sets
-- exit_timeout: the server, detached, ends after Neovim, once it has read the
-- request or the end of its input, which a loaded machine makes seconds (a
-- pyright-langserver of the fast-open screen was still running when its
-- section ended on CI). So the exit waits here for the process of every
-- server started here to end, LEAVE_WAIT_MS at most (an initialized one gets
-- its shutdown answer and then its exit notification in that time), then
-- sends SIGTERM to what still runs and waits LEAVE_KILL_MS more.
local started = {}
local leave_hooked = false
M.LEAVE_WAIT_MS = 3000
M.LEAVE_KILL_MS = 1000
local function rpc_closed(c)
  local ok, closing = pcall(function() return c.rpc.is_closing() end)
  return not ok or closing == true
end
local function track(id)
  if type(id) ~= "number" then return end
  started[id] = true
  if leave_hooked then return end
  leave_hooked = true
  pcall(vim.api.nvim_create_autocmd, "VimLeavePre", {
    group = vim.api.nvim_create_augroup("jupynvim_lsp_leave", { clear = true }),
    callback = function()
      local mine = {}
      for cid in pairs(started) do
        local c = vim.lsp.get_client_by_id(cid)
        if c and not rpc_closed(c) then
          if not c.initialized and not c:is_stopped() then pcall(c.stop, c, true) end
          mine[#mine + 1] = c
        end
      end
      if #mine == 0 then return end
      local function gone()
        for _, c in ipairs(mine) do
          if not rpc_closed(c) then return false end
        end
        return true
      end
      if vim.wait(M.LEAVE_WAIT_MS, gone, 10) then return end
      for _, c in ipairs(mine) do
        if not rpc_closed(c) then pcall(c.stop, c, true) end
      end
      vim.wait(M.LEAVE_KILL_MS, gone, 10)
    end,
  })
end

local function release(buf, name, entry)
  local of = inflight[buf]
  if of and of[name] == entry then
    of[name] = nil
    if next(of) == nil then inflight[buf] = nil end
  end
end

-- A client that must not stay on `buf` lets go of it. Neovim's Client:on_attach
-- (0.12) fires LspAttach and only then records the buffer as attached, so a
-- detach made inside an LspAttach callback is undone by the attach that
-- called it: the detach is made once the attach has finished.
function M.detach(buf, client_id)
  vim.schedule(function()
    local client = vim.lsp.get_client_by_id(client_id)
    if client and vim.api.nvim_buf_is_valid(buf) and client.attached_buffers and client.attached_buffers[buf] then
      pcall(vim.lsp.buf_detach_client, buf, client_id)
    end
  end)
end

-- A client attached to notebook buffer `buf` (LspAttach): bridge it.
function M.on_attach(buf, client)
  return require("jupynvim.lsp.bridge").on_attach(buf, client)
end

-- The code view of `buf` changed with no change of its text (a cell's type,
-- the kernel's language): every bridged client of it is told.
function M.refresh(buf)
  return require("jupynvim.lsp.bridge").refresh(buf)
end

-- `buf` is going away, or being read again from its file: every server that
-- holds its notebook as a notebook is told it is closed.
function M.close(buf)
  -- the starts of the notebook that is going away are abandoned (the one that replaces it starts its own)
  inflight[buf] = nil
  -- the scratch buffers of the formatter plugins (lsp/savehooks.lua)
  pcall(function() require("jupynvim.lsp.savehooks").forget(buf) end)
  return require("jupynvim.lsp.bridge").close(buf)
end

-- The notebook's kernel started (init.lua: the reply of a start, which the
-- start key, the API, the kernel picker and a recovery all end in, the reply of
-- a restart, and the backend's note that comes before them, M._kernel_up):
-- its Julia and R servers learn the kernel's environment (lsp/env.lua). A
-- Python server's interpreter is told by init.lua's sync_kernel_python.
function M.on_kernel(buf, nb, info)
  return require("jupynvim.lsp.env").on_kernel(buf, nb, info)
end

-- A live client named `name` is attached to `buf`, one that is still starting
-- included (Neovim's get_clients lists initialized clients only).
local function has_client(buf, name)
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf, name = name, _uninitialized = true })) do
    if not c:is_stopped() then return true end
  end
  return false
end

-- The user's servers of the legacy framework of nvim-lspconfig
-- (require("lspconfig").name.setup{}) that have not reached `buf`. Its setup()
-- registers a FileType autocmd and attaches nothing that is loaded already, and
-- a setup() that lazy.nvim ran during M.attach came after the FileType event
-- that set this notebook's filetype, so each config with a manager that names
-- `ft` and has no client on the buffer is asked to add it, as its own autocmd
-- would have. The clients that makes are not started here: LspAttach bridges
-- them like any other client somebody else started. (A name vim.lsp.enable has
-- is the other path's, `skip`.) Nothing to ask unless the framework was
-- required: a setup() cannot have run without it. A notebook on a remote is
-- asked for like a local one: its own FileType autocmd adds it too (the buffer
-- is named by the remote path, an absolute one).
local function attach_legacy(buf, ft, blocklist, skip)
  local configs = package.loaded["lspconfig.configs"]
  if type(configs) ~= "table" then return end
  for name, config in pairs(configs) do
    local manager = type(config) == "table" and config.manager
    if type(manager) == "table" and not blocklist[name] and not skip[name] then
      local filetypes = type(manager.config) == "table" and manager.config.filetypes or config.filetypes
      if (not filetypes or vim.tbl_contains(filetypes, ft))
          and not has_client(buf, config.name or name)
          and type(manager.try_add_wrapper) == "function" then
        local ok, err = pcall(manager.try_add_wrapper, manager, buf)
        if not ok then
          require("jupynvim.log").warn(("lsp %s (nvim-lspconfig): %s"):format(name, tostring(err)))
        end
      end
    end
  end
end

-- Attach LSP clients manually. Problems we work around here:
--
-- 1. Many LazyVim-style configs lazy-load nvim-lspconfig / mason-lspconfig on
--    `BufReadPre, BufNewFile`. But .ipynb opens go through our `BufReadCmd`
--    hijack, and Vim's "Cmd" events SUPPRESS BufReadPre, so the LSP plugin
--    never loads → vim.lsp._enabled_configs stays empty. We force-load it
--    via lazy.nvim's API.
--
-- 2. Even with configs registered, Neovim's own FileType callback for
--    vim.lsp.enable bails on `buftype ~= ''` (runtime/lua/vim/lsp.lua,
--    lsp_enable_callback). We need buftype='acwrite' for save hijack, so
--    we replicate the callback body (filetype filter + vim.lsp.start) but
--    skip the buftype guard.
--
-- 3. The legacy framework of nvim-lspconfig registers no vim.lsp.enable config:
--    its configs are asked to add the buffer (attach_legacy).
--
-- A config that appears after the open is attached by the vim.lsp.enable
-- wrapper (M.setup), which calls this with `only`, the set of names it enabled:
-- those names alone are attached, and the plugin loading above is not run again.
-- With no config to attach there is nothing to wait for with a timer.
--
-- 4. One client of a name per notebook, whatever order the calls come in (the
--    enable wrapper's pass, the open's attach, the kernel's, the :e! path's):
--    a name is started only when no client of it is on the buffer (one still
--    starting counts: lsp.start does not reuse a client the bridge has not met)
--    and no start of it for the buffer is on its way (`inflight`). The kernel's
--    interpreter reaches the one client in every order: a start reads the
--    notebook's interpreter when it launches, and lsp/env.lua python_change
--    gives a client that is still starting the settings Neovim sends when it
--    initializes.
function M.attach(buf, ft, py_path, extra_paths, only)
  local lsp = vim.lsp
  -- conform.nvim, when it is loaded already, formats a notebook's code view, and so do the formatter plugins
  -- whose commands read the whole buffer (lsp/savehooks.lua): their commands are put on this notebook
  pcall(function() require("jupynvim.lsp.format").install() end)
  pcall(function() require("jupynvim.lsp.savehooks").install(buf) end)
  if not only then
    -- Force-load any LSP plugins gated on BufReadPre that our BufReadCmd skipped.
    -- Only attempt plugins lazy.nvim actually knows about. Without the per-name
    -- check, lazy.load emits "Plugin X not found" notifications for users who
    -- don't have nvim-lspconfig / mason installed. (Reported in #6 by medwatt.)
    pcall(function()
      local ok_lazy, lazy = pcall(require, "lazy")
      if not ok_lazy then return end
      local known = require("lazy.core.config").plugins or {}
      local to_load = {}
      for _, name in ipairs({ "nvim-lspconfig", "mason-lspconfig.nvim", "mason.nvim" }) do
        if known[name] then table.insert(to_load, name) end
      end
      if #to_load > 0 then lazy.load({ plugins = to_load }) end
    end)
    -- Some setups also register configs by firing BufReadPre at FileType time.
    pcall(vim.api.nvim_exec_autocmds, "BufReadPre", { buffer = buf, modeline = false })
  end

  if not (lsp and lsp.config and lsp._enabled_configs) then
    if not only then pcall(vim.cmd, "LspStart") end
    return
  end
  -- LSP servers the user blocked from attaching to jupynvim buffers. ty,
  -- for example, treats `.ipynb` URIs as raw notebooks and emits a
  -- "Failed to read notebook ... isn't valid JSON" diagnostic on every
  -- buffer because our rendered cell view isn't JSON.
  local blocklist = {}
  for _, n in ipairs(require("jupynvim").config.lsp_blocklist or {}) do blocklist[n] = true end
  if not only then
    -- the names the loop below attaches: the legacy framework leaves them to it
    local enabled = {}
    for name in pairs(lsp._enabled_configs) do
      local config = lsp.config[name]
      if config and (not config.filetypes or vim.tbl_contains(config.filetypes, ft)) then enabled[name] = true end
    end
    attach_legacy(buf, ft, blocklist, enabled)
  end
  for name in pairs(lsp._enabled_configs) do
    if blocklist[name] or (only and not only[name]) then goto continue end
    -- One client of a name per notebook, whichever attach comes first: the notebook
    -- has one already (initialized or still starting: lsp.start would not reuse a
    -- client the bridge has not met, so it would start a second), or an attach
    -- before this one decided on it and its start is still on its way. A start
    -- that is on its way launches with the interpreter of the latest attach
    -- (below, and the end of this function for a client that exists).
    if has_client(buf, name) then goto continue end
    do
      local started = inflight[buf] and inflight[buf][name]
      if started then
        if ft == "python" and type(py_path) == "string" and py_path ~= "" then
          started.py, started.extra = py_path, extra_paths
        end
        goto continue
      end
    end
    local config = lsp.config[name]
    local ft_ok = config
      and (not config.filetypes or vim.tbl_contains(config.filetypes, ft))
    if ft_ok then
      local cfg = vim.deepcopy(config)
      -- Every client started here is bridged (lsp/bridge.lua) before it sends
      -- anything about a notebook: its on_init installs the bridge, then runs the
      -- user's own on_init. The server keeps the sync kind it announces; the
      -- bridge sends it the code view in that kind.
      local user_on_init = cfg.on_init
      cfg.on_init = function(client, init_result)
        pcall(require("jupynvim.lsp.bridge").install, client)
        if type(user_on_init) == "function" then
          user_on_init(client, init_result)
        elseif type(user_on_init) == "table" then
          for _, f in ipairs(user_on_init) do f(client, init_result) end
        end
      end
      -- A client started here is not told Neovim can pull diagnostics (for a
      -- document or the workspace): every server then pushes them
      -- (publishDiagnostics is base protocol, a notebook cell's push is what
      -- the bridge maps onto the buffer's rows; some servers answer a pull for
      -- a cell with no items at all). The
      -- user's own before_init runs first, so a fault in it cannot keep this
      -- from happening.
      local user_before_init = cfg.before_init
      cfg.before_init = function(params, config)
        local ok, err = true, nil
        if type(user_before_init) == "function" then
          ok, err = pcall(user_before_init, params, config)
        end
        local caps = params and params.capabilities
        if type(caps) == "table" then
          if type(caps.textDocument) == "table" then caps.textDocument.diagnostic = nil end
          -- and not asked to be told when to pull the workspace's either
          if type(caps.workspace) == "table" then caps.workspace.diagnostics = nil end
        end
        if not ok then error(err, 0) end
      end
      -- The kernel's environment for the server (lsp/env.lua): a Python server
      -- gets the interpreter AND its real site-packages dirs in the keys it
      -- reads; Julia and R servers get the project or the libraries once the
      -- kernel's probe has answered (below, right before the start).
      local EV = require("jupynvim.lsp.env")
      local kind = EV.python_kind(name, config and config.filetypes)
      -- (again at the launch, when the interpreter is another by then)
      local function give_python(py, extra)
        if not (ft == "python" and kind and type(py) == "string" and py ~= "") then return end
        local sig = EV.python_signature(py, extra)
        if cfg._jnv_py == sig then return end
        local ps = EV.python_settings(name, py, extra)
        if ps then
          cfg.settings = vim.tbl_deep_extend("force", cfg.settings or {}, ps.settings)
          if ps.init_options then
            cfg.init_options = vim.tbl_deep_extend("force", cfg.init_options or {}, ps.init_options)
          end
          cfg._jnv_py = sig
        end
      end
      give_python(py_path, extra_paths)
      local env_lang = EV.env_language(name, ft, config and config.filetypes)
      local python_server = name == "basedpyright" or name == "pyright" or name == "pylsp" or name == "ruff"
        or name == "ty"
      local opts = {
        bufnr = buf,
        -- Don't reuse a client started for a different interpreter, or its
        -- settings.python.pythonPath would not apply. One started for this
        -- interpreter and root is fine to reuse. Refusing every client made
        -- each reopen of a notebook start another pyright and leave the old
        -- one running with no buffer.
        reuse_client = (py_path or python_server) and function(client, conf)
          if client:is_stopped() or client.name ~= conf.name
             or client.config.root_dir ~= conf.root_dir then
            return false
          end
          if not python_server then return true end
          -- It must be bridged (started here, or attached to a notebook before):
          -- the code view only reaches a server through the bridge. One
          -- vim.lsp.enable started for a .py file is not, and taking it over
          -- sent the notebook's raw markdown and output lines to the server.
          if client._jnv == nil then return false end
          -- A Python server is pointed at ONE notebook's kernel for every
          -- buffer it serves (_sync_lsp_python_path), so one another notebook
          -- is using is not shared: switching that notebook's kernel would
          -- move this one's imports too. One no buffer uses, left behind by
          -- :bdelete, is reused whatever its interpreter; LspAttach points
          -- it at this notebook's. Refusing those made every reopen start
          -- another server and leave the old one running.
          for b in pairs(client.attached_buffers or {}) do
            if b ~= buf then return false end
          end
          return true
        end or (env_lang and function(client, conf)
          if client:is_stopped() or client.name ~= conf.name
             or client.config.root_dir ~= conf.root_dir then
            return false
          end
          -- A Julia or R server is started for one environment: a notebook whose
          -- kernel runs another project or other libraries gets a server of its
          -- own (one started by another plugin names none, and is shared as before).
          local mine = client.config._jnv_env
          if mine ~= nil and mine ~= conf._jnv_env then return false end
          if type(cfg.reuse_client) == "function" then return cfg.reuse_client(client, conf) end
          return true
        end) or cfg.reuse_client,
        _root_markers = cfg.root_markers,
      }
      -- The start of this call is on its way from here (the record other attaches
      -- find, above); `done` says it is not any more.
      local entry = { py = py_path, extra = extra_paths }
      inflight[buf] = inflight[buf] or {}
      inflight[buf][name] = entry
      local function done() release(buf, name, entry) end
      -- The interpreter the notebook has now: the one its kernel named (nb._lsp_py,
      -- which init.lua records before every attach that carries one and with every
      -- change of it), else the latest attach that was told one.
      local function interpreter_now()
        local nbn = require("jupynvim.notebook").get(buf)
        if nbn and type(nbn._lsp_py) == "string" and nbn._lsp_py ~= "" then return nbn._lsp_py, nbn._lsp_extra or {} end
        return entry.py, entry.extra
      end
      local function start_with_log()
        -- Neovim is leaving (v:exiting is set from VimLeavePre on): its own exit handler has stopped, or is
        -- stopping, the clients it had, and a server started now would be one it never stops. The server's
        -- process outlives Neovim (vim.lsp starts it detached), and one that never got its initialize, with no
        -- process id of a client to watch, runs on for good. A start the root search or the kernel's probe let
        -- through during the exit (another plugin's VimLeavePre that waits, as conform's and the tmux hooks'
        -- do, runs the loop) starts nothing.
        if vim.v.exiting ~= vim.NIL then
          done()
          return
        end
        -- A client of this name is on the notebook already (another attach started it, or the user's own
        -- vim.lsp.start or the legacy framework's manager did while this start waited): it is the one, and
        -- it learns the interpreter. lsp.start would not reuse a client that is still starting.
        if has_client(buf, name) then
          done()
          if ft == "python" and kind then
            local py, extra = interpreter_now()
            if type(py) == "string" and py ~= "" then pcall(EV.python_change, buf, py, extra) end
          end
          return
        end
        -- the interpreter the notebook has now, not the one the attach that decided on this start had
        if ft == "python" and kind then give_python(interpreter_now()) end
        local ok, res = pcall(lsp.start, cfg, opts)
        done()
        if ok then track(res) end
        if ok and res and env_lang then
          local nb0 = require("jupynvim.notebook").get(buf)
          if nb0 then EV.started(nb0, res) end
        end
        if not ok then
          vim.schedule(function()
            vim.notify(("jupynvim LSP %s: %s"):format(name, tostring(res)),
              vim.log.levels.WARN)
          end)
        end
      end
      -- Once the root is known: the kernel's environment, then the start.
      -- `extra` is an R server's own R (EV.apply).
      local env_probe
      local function launch(result, extra)
        if env_lang then
          local ok, err = pcall(EV.apply, cfg, name, ft, result, cfg.root_dir, extra)
          if not ok then require("jupynvim.log").error("lsp env: " .. name .. ": " .. tostring(err)) end
        end
        start_with_log()
      end
      -- The root comes from the notebook (lsp/root.lua): searched upward from its
      -- own folder (a remote notebook's: its remote path, asked of the remote), the
      -- folder itself when no marker is found, and the server runs there. A server
      -- that falls back to its working directory (nvim-lspconfig's julials looks for
      -- the project of `pwd()`) then follows the notebook, not the folder Neovim
      -- happens to be started in.
      local nb = require("jupynvim.notebook").get(buf)
      -- `go` runs once the root is known (default: the start)
      local function find_and_go(go)
        local sync = true
        go = go or function() launch(env_probe) end
        -- a root_dir function that raises answers nothing, ever (lsp/root.lua reports it): that start is over
        local raised = false
        local searched = cfg
        if type(cfg.root_dir) == "function" then
          local fn = cfg.root_dir
          searched = setmetatable({ root_dir = function(b, on_dir)
            local ok, err = pcall(fn, b, on_dir)
            if not ok then raised = true; error(err, 0) end
          end }, { __index = cfg })
        end
        require("jupynvim.lsp.root").find(buf, name, searched, function(root)
          cfg.root_dir = root
          if root and not (nb and nb.alias) and cfg.cmd_cwd == nil and vim.fn.isdirectory(root) == 1 then
            cfg.cmd_cwd = root
          end
          if sync then
            go()
          else
            -- from the remote walk (or a root_dir that answers later): off the
            -- callback, and only when the notebook is still there
            vim.schedule(function()
              if vim.api.nvim_buf_is_valid(buf) and require("jupynvim.notebook").get(buf) == nb then
                local ok, err = pcall(go)
                if not ok then done(); error(err, 0) end
              else
                done()
              end
            end)
          end
        end)
        sync = false
        if raised then done() end
      end
      -- (a start that raises is not on its way any more)
      local function start(go)
        local ok, err = pcall(find_and_go, go)
        if not ok then
          done()
          error(err, 0)
        end
      end
      -- A Julia or R server of a local notebook waits for the kernel's probe
      -- (asynchronous, never on the open path); a remote notebook's has none
      local function dispatch()
        if env_lang == "r" and nb and not nb.alias then
          -- An R server also waits for its own R: its libraries are what the
          -- kernel's follow (lsp/env.lua). It runs in the server's root, so the
          -- root comes first (synchronous for a local notebook), and the two probes
          -- run at once.
          start(function()
            local kres, sres, waiting = nil, nil, 2
            EV.pending(nb, 1)
            local function answered()
              waiting = waiting - 1
              if waiting > 0 then return end
              EV.pending(nb, -1)
              if not vim.api.nvim_buf_is_valid(buf) or require("jupynvim.notebook").get(buf) ~= nb then return done() end
              launch(kres, { server = sres, nb = nb })
            end
            EV.probe(nb, "r", function(result) kres = result; answered() end)
            EV.server_r(cfg, cfg.root_dir, function(result) sres = result; answered() end)
          end)
        elseif env_lang and nb and not nb.alias then
          EV.pending(nb, 1)
          EV.probe(nb, env_lang, function(result)
            EV.pending(nb, -1)
            if not vim.api.nvim_buf_is_valid(buf) or require("jupynvim.notebook").get(buf) ~= nb then return done() end
            env_probe = result
            start()
          end)
        else
          start()
        end
      end
      -- a start that fails before its client does is not on its way any more
      local ok, err = pcall(dispatch)
      if not ok then
        done()
        error(err, 0)
      end
    end
    ::continue::
  end
  -- A Python server already on the buffer learns the kernel's interpreter now:
  -- one the legacy framework started at the open (before the kernel's start
  -- named it), or one an earlier attach started for another interpreter. A
  -- client given these settings already is not told again (EV.python_change
  -- compares them), so a server this call started sends nothing more.
  if ft == "python" and type(py_path) == "string" and py_path ~= "" then
    pcall(require("jupynvim.lsp.env").python_change, buf, py_path, extra_paths)
  end
end

return M
