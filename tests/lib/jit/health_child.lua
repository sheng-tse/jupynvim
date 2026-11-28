-- The child of tests/spec/jit/jitguard_spec.lua J5: what `:checkhealth
-- jupynvim` says about LuaJIT's machine code, in a Neovim whose guard is in the
-- state JNV_HEALTH_CASE names:
--   unwatched  setup() never ran
--   ok         setup() ran, the guard watches and has not tripped
--   tripped    setup() ran and K aborts of that kind came in a row, so the guard tripped
--              (fed through its own callback, as LuaJIT would) and the JIT is off
-- It prints `JNV_JIT_HEALTH <json {status = jit.status(), lines = {...}}>`,
-- the lines being the health report's own. Run from the repo root.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local case = vim.env.JNV_HEALTH_CASE or "ok"
if case ~= "unwatched" then
  require("jupynvim").setup({ log_level = "warn" })
end
if case == "tripped" then
  local G = require("jupynvim.startup.jitguard")
  local code
  for i, text in pairs(require("jit.vmdef").traceerr) do
    if text == "failed to allocate mcode memory" then code = i end
  end
  -- the real events of this process would stop the run between the fed ones (the
  -- loop below is itself compiled): the real attachment is dropped, the fed
  -- events are the only ones
  jit.attach(G._on_trace)
  for _ = 1, G.K do G._on_trace("abort", 1, 1, 1, code) end
  vim.wait(300, function() return not jit.status() end, 2)
end

vim.cmd("checkhealth jupynvim")
local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
io.write("\nJNV_JIT_HEALTH " .. vim.json.encode({ status = jit.status() and true or false, lines = lines }) .. "\n")
