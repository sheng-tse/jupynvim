-- lazy.nvim with LazyVim, the extras a notebook user has (surround, yanky, dial,
-- JSON and Python) and the plugins of lua/plugins. The lockfile pins every
-- plugin; lazy.nvim installs what is missing only in the bootstrap
-- (JNV_LAZYVIM_BOOTSTRAP=1), never when a test starts Neovim.
require("lazy").setup({
  spec = {
    { "LazyVim/LazyVim", import = "lazyvim.plugins" },
    { import = "lazyvim.plugins.extras.coding.mini-surround" },
    { import = "lazyvim.plugins.extras.coding.yanky" },
    { import = "lazyvim.plugins.extras.editor.dial" },
    { import = "lazyvim.plugins.extras.lang.json" },
    { import = "lazyvim.plugins.extras.lang.python" },
    { import = "plugins" },
  },
  defaults = { lazy = false, version = false },
  install = { missing = vim.env.JNV_LAZYVIM_BOOTSTRAP == "1", colorscheme = { "tokyonight" } },
  lockfile = vim.fn.stdpath("config") .. "/lazy-lock.json",
  checker = { enabled = false },
  change_detection = { enabled = false },
  rocks = { enabled = false },
  performance = {
    -- vim.loader names a file of its cache after the whole path of the file it
    -- caches, and a home in a deep checkout makes some of those names longer
    -- than a file name may be (ENAMETOOLONG, which stops mason's install); the
    -- bootstrap, which runs in a longer path still, needs no cache
    cache = { enabled = vim.env.JNV_LAZYVIM_BOOTSTRAP ~= "1" },
    rtp = { disabled_plugins = { "gzip", "tarPlugin", "tohtml", "tutor", "zipPlugin" } },
  },
})
