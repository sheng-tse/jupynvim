-- The editor api_spec.lua section X starts: it starts a kernel through the
-- API, writes the kernel's pid to the file JNV_API_CHILD_OUT, and quits
-- without shutting the kernel down. The spec then waits for that process to
-- be gone, as it must be once its editor has quit.
--
--   nvim --headless -u NONE -c "luafile tests/lib/api/exit_child.lua" -c "cquit 3"
--
-- It runs in the test environment of the spec that starts it (the XDG dirs,
-- the kernelspec and the python of tests/lib/suite/test_env.sh).

local REPO = vim.fn.getcwd()
vim.opt.runtimepath:prepend(REPO)
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path

local out = assert(vim.env.JNV_API_CHILD_OUT, "JNV_API_CHILD_OUT names the file the pid goes to")
local function write(text)
  local f = assert(io.open(out, "w"))
  f:write(text)
  f:close()
end

vim.env.TERM = "xterm-kitty"
vim.env.JUPYNVIM_TTY = out .. ".tty"
io.open(vim.env.JUPYNVIM_TTY, "w"):close()
local J = require("jupynvim")
J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, auto_venv = false, log_level = "warn" })
local api = require("jupynvim.api")

local pid, failure
api.kernel.start({ language = "python", cwd = vim.fn.getcwd() }, function(err, kernel)
  if err then
    failure = err
    return
  end
  kernel:execute("import os\nprint(os.getpid())", {
    on_output = function(output) pid = tonumber(vim.trim(api.output_text(output))) end,
    on_done = function(err2) if err2 then failure = err2 end end,
  })
end)
vim.wait(60000, function() return pid ~= nil or failure ~= nil end, 5)
write(pid and tostring(pid) or ("error " .. tostring(failure)))
vim.cmd("qa!")
