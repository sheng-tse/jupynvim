-- The pinned LazyVim fixture: a LazyVim config as a user has it (LazyVim, five
-- extras and the jupynvim plugin), for the fast-open measurements and the
-- first-frame screen. It is installed once by tests/lib/open/lazyvim.sh
-- (jnv_lazyvim_home) and then only read: no plugin, parser or tool is fetched
-- when a test starts Neovim on it.
--
--   JNV_LAZYVIM_BOOTSTRAP=1  the bootstrap only: clone lazy.nvim at its pin and
--                            let lazy.nvim install the missing plugins
--   JNV_TS_SITE_DIR          a site dir with treesitter parsers (the run's own),
--                            put first on the runtimepath
--   JNV_REPO                 the jupynvim checkout the plugin spec points at
--   JNV_FASTOPEN_HOOKS       a Lua file options.lua loads (measurement hooks)
local uv = vim.uv or vim.loop

local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not uv.fs_stat(lazypath) then
  if vim.env.JNV_LAZYVIM_BOOTSTRAP ~= "1" then
    error("LazyVim fixture not bootstrapped: run jnv_lazyvim_home from tests/lib/open/lazyvim.sh")
  end
  -- the commit lazy-lock.json pins for lazy.nvim itself
  local lock = vim.json.decode(table.concat(vim.fn.readfile(vim.fn.stdpath("config") .. "/lazy-lock.json"), "\n"))
  local pin = lock["lazy.nvim"] and lock["lazy.nvim"].commit
  if not pin then error("lazy-lock.json does not pin lazy.nvim") end
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "https://github.com/folke/lazy.nvim.git", lazypath })
  if vim.v.shell_error ~= 0 then error("cloning lazy.nvim failed: " .. out) end
  out = vim.fn.system({ "git", "-C", lazypath, "checkout", pin })
  if vim.v.shell_error ~= 0 then error("checking out lazy.nvim " .. pin .. " failed: " .. out) end
end
vim.opt.rtp:prepend(lazypath)

-- the run's parsers; the fixture's own data dir holds none
local site = vim.env.JNV_TS_SITE_DIR
if site and site ~= "" then
  vim.opt.rtp:prepend(site)
end

-- the fixture's plugins are loaded in the order the user's would be
vim.g.lazyvim_check_order = false

require("config.lazy")
