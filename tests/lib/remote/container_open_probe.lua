-- Opens notebooks of a remote over ssh and times each open, for
-- tests/container/remote/open_ssh_container.sh. It runs in a headless Neovim
-- of its own and appends one line per open to CT_OUT:
--
--   open <mode> <path> placeholder=<ms> filled=<ms> kernel=<ms|none>
--
-- placeholder is the time from the :edit of the notebook's jupynvim:// URI to
-- the notebook's own buffer holding the line that says what is opened, filled
-- the time to the notebook's cells in that same buffer. kernel is the time to
-- the kernel the open started being ready.
--
-- Environment: CT_ROOT (the tree), CT_PORT, CT_KEY, CT_KNOWN (the ssh options of the profile),
-- CT_BIN (the linux backend to deploy), CT_MODE (a label, "warm" or "cold"),
-- CT_PATHS (remote notebook paths, one per line), CT_OUT, CT_WARMUP (paths
-- of the list to open first, untimed: the first open of a process meets the
-- client's start). The control socket of the profile is made by the caller.
local function env(name) return assert(vim.env[name], name .. " is not set") end
local root = env("CT_ROOT")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local port, key, known = env("CT_PORT"), env("CT_KEY"), env("CT_KNOWN")
local bin, mode, out = env("CT_BIN"), env("CT_MODE"), env("CT_OUT")
local warmup = tonumber(vim.env.CT_WARMUP or "0")
local paths = {}
for p in env("CT_PATHS"):gmatch("[^\n]+") do paths[#paths + 1] = p end

vim.env.TERM = "xterm-kitty"
local J = require("jupynvim")
local NB = require("jupynvim.notebook")
J.setup({
  core_path = root .. "/core/target/release/jupynvim-core", auto_install = false, auto_venv = false,
  log_level = "warn", image_renderer = "placeholder",
  remote = {
    ct = {
      host = "root@127.0.0.1",
      -- the ssh options of the spawn; the control socket the checks use is
      -- the one the caller made (the profile's own ControlPath)
      ssh_args = { "-p", port, "-i", key, "-o", "IdentitiesOnly=yes", "-o", "UserKnownHostsFile=" .. known,
                   "-o", "StrictHostKeyChecking=yes" },
      local_core = bin,
    },
  },
})
vim.notify = function(msg) io.stderr:write("notify: " .. tostring(msg) .. "\n") end

local function ms(a, b) return (b - a) / 1e6 end
local f = assert(io.open(out, "a"))
local function open_one(path, timed)
  local t0 = vim.uv.hrtime()
  vim.cmd("enew!")
  vim.cmd("edit " .. vim.fn.fnameescape("jupynvim://ct" .. path))
  local buf, tp, tf, tk
  vim.wait(120000, function()
    if not buf and vim.fn.bufexists(path) == 1 then
      local b = vim.fn.bufadd(path)
      if vim.b[b].jupynvim_opening and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"):find("Opening ct:", 1, true) then
        buf, tp = b, vim.uv.hrtime()
      end
    end
    if buf and not tf and NB.get(buf) then tf = vim.uv.hrtime() end
    if tf and not tk then
      local nb = NB.get(buf)
      if nb and nb.kernel_started then tk = vim.uv.hrtime() end
    end
    return tk ~= nil
  end, 1)
  if timed then
    f:write(("open %s %s placeholder=%s filled=%s kernel=%s\n"):format(mode, path,
      tp and ("%.1f"):format(ms(t0, tp)) or "none", tf and ("%.1f"):format(ms(t0, tf)) or "none",
      tk and ("%.1f"):format(ms(t0, tk)) or "none"))
    f:flush()
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then pcall(vim.cmd, "bwipeout! " .. buf) end
  -- the closed session's backend work settles before the next open is timed
  vim.wait(300, function() return false end, 20)
end

for i, p in ipairs(paths) do open_one(p, i > warmup) end
f:close()
-- stop the backend the way a user leaving does, then leave
local cl = J.clients.ct
if cl then pcall(function() cl:stop() end) end
vim.cmd("qa!")
