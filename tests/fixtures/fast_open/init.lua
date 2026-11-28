-- The minimal init of the fast-open timing harness (tests/screen/open/fast_open_screen.sh,
-- set min-edit): the plugin as a user of any plugin manager has it, with no
-- other plugin and no option. setup() takes its defaults, so the backend is
-- located and its version read through the cache the way a user's first open
-- does it. The measurement hooks come first (their marks and the BufReadCmd
-- that starts the window are made before the plugin's own), the wraps that
-- record the open path after setup.
--
--   JNV_REPO            the checkout under test (the runtimepath)
--   JNV_FASTOPEN_HOOKS  tests/lib/open/fast_open_hooks.lua
--   JNV_FASTOPEN_MARKS, JNV_FASTOPEN_TRACE, JNV_FASTOPEN_INJECT: see the hooks
vim.opt.runtimepath:prepend(vim.env.JNV_REPO)
vim.o.swapfile = false

local hooks = vim.env.JNV_FASTOPEN_HOOKS
local H = (hooks and hooks ~= "") and dofile(hooks) or nil
if H then H.on_lazyload("jupynvim") end
require("jupynvim").setup({})
if H then H.after_setup() end
