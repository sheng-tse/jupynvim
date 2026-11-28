-- A model of the legacy framework of nvim-lspconfig as it is today: the
-- configs table (`require("lspconfig.configs")`), each config's `setup()` and
-- the manager that starts its server. It is what `require("lspconfig").x.setup{}`
-- runs, still used by setups that do not call vim.lsp.config and vim.lsp.enable.
--
-- What the tests rely on is what the real framework does:
--   * a config is registered by assigning to the table (`configs.name = {
--     default_config = { cmd, filetypes, root_dir, ... } }`), which is how a
--     custom server is added; the table keeps it under its name (rawset);
--   * `setup(user_config)` registers ONE FileType autocmd (augroup "lspconfig")
--     that calls `manager:try_add(buf)`, makes the manager (`config.manager`)
--     and exposes `config.filetypes`; it attaches nothing that is open already,
--     except when setup runs again on a config that has a manager (the reload),
--     which tries every buffer;
--   * `manager:try_add_wrapper(buf)` starts (or reuses) the server for a
--     buffer whose 'filetype' the config names; a buffer of buftype "nofile"
--     is refused and any other buftype (a notebook's is "acwrite") is not;
--   * the server is started with vim.lsp.start, with a reuse_client that finds
--     the clients this manager made (one server per name, any root), and the
--     buffer's root comes from `root_dir(fname, bufnr)`, or, when it finds
--     none and `single_file_support` is set, the buffer's folder with no root.
--
-- A spec puts this folder's lua/ on package.path ahead of everything else.

local api, lsp = vim.api, vim.lsp

local Manager = {}
Manager.__index = Manager

local function new_manager(config, make_config)
  return setmetatable({ _clients = {}, config = config, make_config = make_config }, Manager)
end

function Manager:clients()
  local res = {}
  for _, by_name in pairs(self._clients) do
    for _, client in pairs(by_name) do res[#res + 1] = client end
  end
  return res
end

function Manager:_start_client(bufnr, new_config, root_dir, single_file)
  if new_config.enabled == false or not new_config.cmd then return end
  new_config.on_exit = (function(user)
    return function(...)
      for name in pairs(self._clients[root_dir] or {}) do
        if name == new_config.name then self._clients[root_dir][name] = nil end
      end
      if user then return user(...) end
    end
  end)(new_config.on_exit)
  if single_file then
    new_config.root_dir = nil
    new_config.workspace_folders = nil
  end
  local client_id = lsp.start(new_config, {
    bufnr = bufnr,
    reuse_client = function(existing)
      for _, by_name in pairs(self._clients) do
        if by_name[existing.name] then return true end
      end
      return false
    end,
  })
  if client_id then
    local client = assert(lsp.get_client_by_id(client_id))
    self._clients[root_dir] = self._clients[root_dir] or {}
    self._clients[root_dir][client.name] = self._clients[root_dir][client.name] or client
  end
end

function Manager:add(root_dir, single_file, bufnr)
  root_dir = vim.fs.normalize(root_dir)
  self:_start_client(bufnr, self.make_config(root_dir), root_dir, single_file)
end

function Manager:try_add(bufnr, project_root)
  bufnr = bufnr or api.nvim_get_current_buf()
  if vim.bo[bufnr].buftype == "nofile" then return end
  local bufname = api.nvim_buf_get_name(bufnr)
  if #bufname == 0 and not self.config.single_file_support then return end
  if #bufname ~= 0 and not bufname:match("^/") then return end
  if project_root then
    self:add(project_root, false, bufnr)
    return
  end
  local get_root_dir = self.config.root_dir
  local root_dir
  if type(get_root_dir) == "function" then
    root_dir = get_root_dir(vim.fs.normalize(bufname), bufnr)
    if not api.nvim_buf_is_valid(bufnr) then return end
  elseif type(get_root_dir) == "string" then
    root_dir = get_root_dir
  end
  if root_dir then
    self:add(root_dir, false, bufnr)
  elseif self.config.single_file_support then
    self:add(#bufname == 0 and vim.uv.cwd() or vim.fs.dirname(vim.fs.normalize(bufname)), true, bufnr)
  end
end

function Manager:try_add_wrapper(bufnr, project_root)
  local filetypes = self.config.filetypes
  if not filetypes or vim.tbl_contains(filetypes, vim.bo[bufnr].filetype) then
    self:try_add(bufnr, project_root)
  end
end

local configs = {}

function configs.__newindex(t, config_name, config_def)
  local M = { name = config_name, config_def = config_def }
  local default_config = vim.tbl_deep_extend("keep", config_def.default_config, { autostart = true })
  default_config.name = config_name

  function M.setup(user_config)
    local group = api.nvim_create_augroup("lspconfig", { clear = false })
    local config = vim.tbl_deep_extend("keep", user_config or {}, default_config)
    if config.autostart == true then
      api.nvim_create_autocmd("FileType", {
        pattern = config.filetypes,
        group = group,
        callback = function(opt) M.manager:try_add(opt.buf) end,
      })
    end
    M.filetypes = config.filetypes
    local reload = false
    if M.manager then
      for _, client in ipairs(M.manager:clients()) do client:stop(true) end
      reload = true
      M.manager = nil
    end
    local function make_config(root_dir)
      local new_config = vim.tbl_deep_extend("keep", vim.empty_dict(), config)
      new_config.root_dir = root_dir
      new_config.workspace_folders = { { uri = vim.uri_from_fname(root_dir), name = root_dir } }
      return new_config
    end
    M.manager = new_manager(config, make_config)
    if reload and config.autostart ~= false then
      for _, bufnr in ipairs(api.nvim_list_bufs()) do M.manager:try_add_wrapper(bufnr) end
    end
  end

  rawset(t, config_name, M)
end

return setmetatable({}, configs)
