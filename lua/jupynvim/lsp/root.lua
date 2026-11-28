-- The root of a language server's client on a notebook.
--
-- A notebook buffer's 'buftype' is "acwrite", and vim.fs.root(buf, markers)
-- takes the working directory for a buffer whose 'buftype' is not empty
-- (runtime/lua/vim/fs.lua), so a lookup made with the buffer found the root of
-- the project Neovim happened to be started in, not the notebook's: the server
-- read that project's configuration (pyrightconfig.json, Project.toml,
-- DESCRIPTION) and scanned its files. The root is searched upward from the
-- notebook's own folder, on the machine that holds the notebook (a remote
-- notebook: its remote path, on the remote), and is the notebook's folder when
-- no marker is found. Neovim's own file buffers get the same.
--
-- RT.find(buf, name, cfg, cb) calls cb(root) exactly once, or never when a
-- function root_dir never calls on_dir (the server is not started, as in
-- Neovim). It is synchronous for a local notebook and calls back from the
-- remote walk for a remote one. The order of Neovim's own configuration:
--   1. a string root_dir is kept;
--   2. a remote notebook asks its remote (remote/lsp.lua, one cached `run`
--      call): the config's string markers, or .git for a function root_dir or
--      none;
--   3. a function root_dir runs with vim.fs.root answering from the
--      notebook's path for the lookups that name the notebook's buffer, for
--      the part of the function that runs before it returns: nvim-lspconfig's
--      r_language_server asks vim.fs.root(bufnr, '.git') and falls back to the
--      home directory, which is no root for a notebook that found no marker, so
--      a lookup for the buffer that found nothing gives the folder;
--   4. root_markers are looked up from the notebook's path, with Neovim's own
--      semantics for plain and nested lists;
--   5. otherwise the folder.

local RT = {}

local warned = {}

-- a root_dir that raised is reported once per message
local function failed(name, err)
  local msg = ("jupynvim LSP %s: root_dir: %s"):format(tostring(name), tostring(err))
  if warned[msg] then return end
  warned[msg] = true
  pcall(function() require("jupynvim.log").warn(msg) end)
  vim.schedule(function() vim.notify(msg, vim.log.levels.WARN) end)
end

-- the strings of a marker list, nested lists flattened (a string is one marker)
local function flatten(markers, out)
  if type(markers) == "string" then
    out[#out + 1] = markers
  elseif type(markers) == "table" then
    for _, m in ipairs(markers) do flatten(m, out) end
  end
  return out
end

-- A function root_dir, run with vim.fs.root answering from the notebook's path
-- for its lookups about `buf` (the number, or 0 while `buf` is current, or the
-- notebook's own path). The
-- replacement is in force only while the function runs, and is always taken
-- back, also after an error.
local function from_function(buf, path, folder, name, fn, cb)
  local orig = vim.fs.root
  local own = path ~= ""
  local searched, found = false, false
  local sync, done, answer = true, false, nil
  local function deliver(r)
    -- every lookup for the buffer found nothing: the folder, whatever fallback
    -- the function then took (the home directory)
    if searched and not found then return cb(folder) end
    if type(r) == "string" and r ~= "" then return cb(r) end
    return cb(folder)
  end
  local function on_dir(r)
    if done then return end
    done = true
    if sync then answer = { r } else deliver(r) end
  end
  local shadow
  shadow = function(source, marker)
    if source == buf or source == path or (source == 0 and vim.api.nvim_get_current_buf() == buf) then
      searched = true
      local r = orig(path, marker)
      if r ~= nil then found = true end
      return r
    end
    return orig(source, marker)
  end
  if own then vim.fs.root = shadow end
  local ok, err = pcall(fn, buf, on_dir)
  if own and vim.fs.root == shadow then vim.fs.root = orig end
  sync = false
  if not ok then return failed(name, err) end
  if answer then deliver(answer[1]) end
end

function RT.find(buf, name, cfg, cb)
  local root_dir = cfg.root_dir
  if type(root_dir) == "string" then return cb(root_dir) end

  -- (the buffer's own name: a notebook of a remote goes by its address while its save events run)
  local J = package.loaded.jupynvim
  local path = J and J._file_name(buf) or vim.api.nvim_buf_get_name(buf)
  local folder = path ~= "" and vim.fs.dirname(path) or nil
  local nb = require("jupynvim.notebook").get(buf)

  if folder and nb and nb.alias then
    local markers = type(root_dir) == "function" and {} or flatten(cfg.root_markers, {})
    if #markers == 0 then markers = { ".git" } end
    local ok, RL = pcall(require, "jupynvim.remote.lsp")
    if ok and RL.find_root then return RL.find_root(nb.alias, folder, markers, cb) end
    return cb(folder)
  end

  if type(root_dir) == "function" then
    return from_function(buf, path, folder, name, root_dir, cb)
  end
  local markers = cfg.root_markers
  if folder and ((type(markers) == "table" and #markers > 0) or (type(markers) == "string" and markers ~= "")) then
    return cb(vim.fs.root(path, markers) or folder)
  end
  return cb(folder)
end

return RT
