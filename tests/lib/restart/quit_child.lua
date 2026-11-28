-- Child of tests/spec/restart/restart_spec.lua case Q1 (c), run in a Neovim of
-- its own: the backend is started (and, with QUIT_CHILD_PATH, a notebook is
-- opened and its kernel started), then :qa quits the editor the way a user
-- does. The backend is stopped on purpose at VimLeavePre. Neovim may leave
-- before the backend's exit has reached the editor, which would hide a warning
-- about it, so the editor waits in VimLeave until the exit has been handled
-- (the quitting editor's own handler, the one that must stay quiet).
-- Prints one line from VimLeave:
--   QUIT_CHILD kernel=<bool> gone=<bool> spawns=<n> notice=<none or its text>
-- kernel: the notebook's kernel ran before :qa (true with no notebook);
-- gone: the backend had ended; spawns: backends started in all (1: none was
-- started to replace the one that ended); notice: the notebook's notice.
-- The parent reads this editor's stdout and stderr for a warning that a
-- backend exited.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local J = require("jupynvim")
local NB = require("jupynvim.notebook")
local RPC = require("jupynvim.rpc")

local spawns = 0
local spawn = RPC.spawn
RPC.spawn = function(opts)
  spawns = spawns + 1
  return spawn(opts)
end

J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })

local path = vim.env.QUIT_CHILD_PATH
local nb, client
local kernel = true
if path then
  local buf = J.open(path)
  nb = buf and NB.get(buf)
  assert(nb, "the notebook did not open")
  vim.wait(30000, function() return nb.kernel_started == true or nb.kernel_error ~= nil end, 10)
  kernel = nb.kernel_started == true
  client = nb.client or J.client
else
  client = assert(J._ensure_client(), "backend client")
  vim.wait(10000, function() return client.heard == true end, 10)
end

vim.api.nvim_create_autocmd("VimLeave", {
  once = true,
  callback = function()
    -- an older tree sets no `dead` flag, it only clears `job`
    local gone = vim.wait(10000, function() return client.dead == true or client.job == nil end, 10)
    -- a moment more for what the exit handler would start or say
    vim.wait(500)
    local notice = nb and nb.notice and nb.notice.text or "none"
    io.write(("QUIT_CHILD kernel=%s gone=%s spawns=%d notice=%s\n"):format(tostring(kernel), tostring(gone), spawns, notice))
    io.stdout:flush()
  end,
})
vim.cmd("qa")
