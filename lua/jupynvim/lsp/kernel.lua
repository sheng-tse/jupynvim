-- Kernel-backed LSP completion and hover via an in-process virtual server.
--
-- We register a `cmd`-as-function client with vim.lsp.start that pretends to
-- be a normal language server. It implements just textDocument/completion
-- and textDocument/hover, both of which proxy to the Rust backend's
-- `complete` / `inspect` RPC methods, which in turn talk to the live Jupyter
-- kernel via complete_request / inspect_request.
--
-- Why this shape: any LSP-aware client (built-in completion, nvim-cmp,
-- blink.cmp, etc.) picks up the kernel's completions through the standard
-- LSP source, no plugin-specific adapter required. And because Jupyter's
-- complete_request is language-agnostic, this works across any kernel the
-- user starts (python, julia, R, javascript, …).

local M = {}

local CompletionItemKind = {
  Text = 1, Method = 2, Function = 3, Constructor = 4, Field = 5,
  Variable = 6, Class = 7, Interface = 8, Module = 9, Property = 10,
  Keyword = 14, Snippet = 15, File = 17, Folder = 19,
}

-- Map IPython type strings (sometimes returned in metadata) to LSP kinds.
local TYPE_TO_KIND = {
  ["function"] = CompletionItemKind.Function,
  ["method"] = CompletionItemKind.Method,
  ["module"] = CompletionItemKind.Module,
  ["class"] = CompletionItemKind.Class,
  ["instance"] = CompletionItemKind.Variable,
  ["statement"] = CompletionItemKind.Variable,
  ["keyword"] = CompletionItemKind.Keyword,
  ["magic"] = CompletionItemKind.Keyword,
  ["path"] = CompletionItemKind.File,
  ["dir"] = CompletionItemKind.Folder,
  ["property"] = CompletionItemKind.Property,
}

-- Build the full code text for a buffer position. We send the entire current
-- cell's source up through the cursor so the kernel sees attribute chains
-- and dotted paths in context.
local function code_and_cursor_for(buf, pos, nb)
  if not nb then return nil end
  -- the source lines as the buffer lays them out, the way the cell was found
  local cell_id, r = nb:cell_at_line(pos.line + 1)
  if not (cell_id and r) then return nil end
  local cell = nb:get_cell(cell_id)
  if not cell or cell.cell_type ~= "code" then return nil end
  local lines = vim.api.nvim_buf_get_lines(buf, r.start, r.stop, false)
  -- Cursor is in `pos` (0-based). The kernel's cursor_pos counts code points (characters), not bytes.
  local cell_row = pos.line - r.start
  local code = table.concat(lines, "\n")
  if cell_row < 0 or cell_row >= #lines then return nil end
  local line = lines[cell_row + 1]
  local before = 0
  for i = 1, cell_row do before = before + #lines[i] + 1 end
  local char = math.max(0, math.min(pos.character, vim.str_utfindex(line, "utf-16")))
  local in_line = vim.str_byteindex(line, "utf-16", char, false)
  -- Count the characters before the cursor: gsub counts the first byte of
  -- each UTF-8 character (never in 128-191), which equals the code points.
  local _, cursor_pos = (code:sub(1, before + in_line)):gsub("[^\128-\191]", "")
  return code, cursor_pos
end

-- Whether a cell of the notebook runs or waits. ipykernel reads its shell
-- socket only between runs, so a complete_request or inspect_request made
-- now waits for the run (up to the backend's 2 s timeout) and piles up in the
-- kernel's queue, and Neovim waits for every client before it shows a hover
-- or a completion menu: the language server's answer would come with the
-- kernel's. The answer is nil at once while this is true, without asking the
-- backend. A run no cell shows (one the API started) is the backend's to
-- tell: it is asked with `if_idle` and answers {status = "busy"} at once
-- while its run gate holds a run, which is answered nil like any status but
-- "ok".
local function kernel_busy(nb)
  return nb:running()
end

-- The plugin's version, the one :checkhealth jupynvim shows, or nil.
local function plugin_version()
  local ok, v = pcall(function()
    return require("jupynvim.backend.install").source_version(require("jupynvim")._plugin_root())
  end)
  return ok and v or nil
end

-- Return the function used as `cmd` in vim.lsp.start. When called by Neovim,
-- it returns a "client" object with request / notify / is_closing / terminate.
local function make_cmd(buf, nb_getter, rpc_getter)
  return function(dispatchers)
    local closed = false
    local id_counter = 0
    local client = {}

    local function next_id()
      id_counter = id_counter + 1
      return id_counter
    end

    function client.request(method, params, callback, _notify_reply_callback)
      local id = next_id()
      if closed then
        callback({ code = -32000, message = "shutdown" }, nil)
        return id
      end

      if method == "initialize" then
        callback(nil, {
          capabilities = {
            textDocumentSync = { openClose = true, change = 0 },
            completionProvider = {
              triggerCharacters = { ".", "/", "_", "[", "(", '"', "'" },
              resolveProvider = false,
            },
            hoverProvider = true,
          },
          serverInfo = { name = "jupynvim_kernel", version = plugin_version() },
        })
        return id
      end

      if method == "shutdown" then
        callback(nil, vim.NIL)
        return id
      end

      if method == "textDocument/completion" then
        local nb = nb_getter()
        local rpc = rpc_getter()
        if not nb or not rpc or kernel_busy(nb) then
          callback(nil, nil)
          return id
        end
        local code, cursor = code_and_cursor_for(buf, params.position, nb)
        if not code then
          callback(nil, nil)
          return id
        end
        rpc:call("complete", {
          session_id = nb.session_id,
          code = code,
          cursor_pos = cursor,
          if_idle = true,
        }, function(err, res)
          if err or not res or res.status ~= "ok" then
            callback(nil, nil)
            return
          end
          local matches = res.matches or {}
          local meta = (res.metadata and res.metadata["_jupyter_types_experimental"]) or {}
          local items = {}
          for i, m in ipairs(matches) do
            local kind = CompletionItemKind.Variable
            local detail
            local entry = meta[i]
            if type(entry) == "table" then
              if entry.type then
                kind = TYPE_TO_KIND[entry.type] or kind
                detail = entry.type
              end
              if entry.signature and entry.signature ~= "" then
                detail = (detail and (detail .. " ") or "") .. entry.signature
              end
            end
            items[#items + 1] = { label = m, kind = kind, detail = detail }
          end
          callback(nil, { isIncomplete = false, items = items })
        end)
        return id
      end

      if method == "textDocument/hover" then
        local nb = nb_getter()
        local rpc = rpc_getter()
        if not nb or not rpc or kernel_busy(nb) then
          callback(nil, nil)
          return id
        end
        local code, cursor = code_and_cursor_for(buf, params.position, nb)
        if not code then
          callback(nil, nil)
          return id
        end
        rpc:call("inspect", {
          session_id = nb.session_id,
          code = code,
          cursor_pos = cursor,
          detail_level = 0,
          if_idle = true,
        }, function(err, res)
          if err or not res or res.status ~= "ok" or not res.found then
            callback(nil, nil)
            return
          end
          local data = res.data or {}
          -- Strip ANSI from text/plain. The kernel usually returns rich
          -- terminal-formatted help; we keep it readable in a hover popup.
          local text = data["text/plain"]
          if type(text) == "string" then
            text = text:gsub("\27%[[?]?[%d;]*[a-zA-Z]", "")
          else
            text = ""
          end
          if text == "" then
            callback(nil, nil)
            return
          end
          callback(nil, {
            contents = { kind = "markdown", value = "```\n" .. text .. "\n```" },
          })
        end)
        return id
      end

      -- Unknown method. Return empty result rather than erroring so the
      -- standard client doesn't disconnect us.
      callback(nil, nil)
      return id
    end

    function client.notify(method, _params)
      if method == "exit" then
        closed = true
        if dispatchers and dispatchers.on_exit then
          pcall(dispatchers.on_exit, 0, 0)
        end
      end
      return true
    end

    function client.is_closing() return closed end
    function client.terminate() closed = true end

    return client
  end
end

-- buf -> id of the client made for it
local by_buf = {}

-- Attach the virtual LSP to a notebook buffer. Safe to call multiple times:
-- a buffer keeps the one client made for it, through :e! and reopens.
function M.attach(buf, nb_getter, rpc_getter)
  if not (vim.lsp and vim.lsp.start) then return end
  local ok, id = pcall(vim.lsp.start, {
    name = "jupynvim_kernel",
    cmd = make_cmd(buf, nb_getter, rpc_getter),
    root_dir = vim.fn.getcwd(),
  }, {
    bufnr = buf,
    -- One client per notebook buffer, since the getters answer for this
    -- buffer's notebook alone. These options used to sit in the config,
    -- where vim.lsp.start never reads them, so the default reuse by name and
    -- root gave every notebook the first one's client: completion and hover
    -- in a second notebook asked the first notebook's kernel about the first
    -- notebook's cells.
    -- A client on its way out (stopped, its exit not yet handled) is never
    -- handed back: the buffer would be left with none once it is gone.
    reuse_client = function(client) return client.id == by_buf[buf] and not client:is_stopped() end,
  })
  if not (ok and id) then return end
  by_buf[buf] = id
  -- the buffer's number is never used again, so neither is its client
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = vim.api.nvim_create_augroup("JupynvimKernelLsp_" .. buf, { clear = true }),
    buffer = buf,
    once = true,
    callback = function()
      local client = vim.lsp.get_client_by_id(by_buf[buf])
      by_buf[buf] = nil
      if client then pcall(function() client:stop() end) end
      -- the group held this one autocommand, which has now run
      pcall(vim.api.nvim_del_augroup_by_name, "JupynvimKernelLsp_" .. buf)
    end,
  })
end

M._make_cmd = make_cmd   -- exposed for tests
M._code_and_cursor_for = code_and_cursor_for   -- exposed for tests

return M
