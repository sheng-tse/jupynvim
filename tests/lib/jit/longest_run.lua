-- Records, over a whole headless Neovim run of a spec, the longest run of the
-- "failed to allocate mcode memory" abort with no trace stopped between its
-- members, and how many traces stopped and aborted that way. It is how the
-- guard's K is measured on a real spec (lua/jupynvim/startup/jitguard.lua):
--
--   JNV_JIT_OUT=<file> nvim --headless -u NONE -c "luafile tests/lib/jit/longest_run.lua" \
--     -c "luafile tests/spec/cells/cellops_spec.lua" -c "qa!"
--
-- The line is appended to JNV_JIT_OUT when Neovim exits (a spec that
-- calls cquit too): `longest <r> stops <s> fails <f>`. The guard is replaced
-- by one that does nothing, since it holds the same callback and would turn
-- the JIT off in the very process that is being measured.
package.preload["jupynvim.startup.jitguard"] = function()
  return { install = function() return false end, state = function() return { installed = false } end }
end
local vmdef = require("jit.vmdef")
local fails, stops, run, longest = 0, 0, 0, 0
jit.attach(function(what, _, _, _, otr)
  if what == "stop" then
    stops = stops + 1
    run = 0
  elseif what == "abort" and vmdef.traceerr[otr] == "failed to allocate mcode memory" then
    fails = fails + 1
    run = run + 1
    if run > longest then longest = run end
  end
end, "trace")
vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    local out = vim.env.JNV_JIT_OUT
    if not out or out == "" then return end
    local f = io.open(out, "a")
    if f then
      f:write(("longest %d stops %d fails %d\n"):format(longest, stops, fails))
      f:close()
    end
  end,
})
