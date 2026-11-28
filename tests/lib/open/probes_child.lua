-- One probe-cache question in a Neovim of its own, so that a second session
-- (a Neovim started later with the same cache directory) can be asked
-- tests/spec/open/probes_spec.lua P4:
--
--   nvim --headless -u NONE -l tests/lib/open/probes_child.lua site <repo> <interpreter>
--   nvim --headless -u NONE -l tests/lib/open/probes_child.lua core <repo> <binary>
--
-- Prints one JSON line { procs, hit, paths, version, stats }: procs is the
-- number of processes the question started (vim.system is counted), hit what
-- the callback of site_paths was told, paths its answer, version what
-- core_version returned. The cache file is written before it quits.
-- JNV_PROBES_SPEC_HOST, when set, is the machine this Neovim stands for
-- (P14: one home shared by two machines), and JNV_PROBES_SPEC_LIBC its C
-- library.
local mode, repo, target = arg[1], arg[2], arg[3]
vim.opt.runtimepath:prepend(repo)
package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path

local started = 0
local real_system = vim.system
vim.system = function(...)
  started = started + 1
  return real_system(...)
end

local Probes = require("jupynvim.backend.probes")
if vim.env.JNV_PROBES_SPEC_HOST then
  local machine = vim.env.JNV_PROBES_SPEC_HOST
  Probes._host = function() return machine end
end
if vim.env.JNV_PROBES_SPEC_LIBC then
  local libc = vim.env.JNV_PROBES_SPEC_LIBC
  Probes._libc = function() return libc end
end
local out = {}
if mode == "site" then
  local done
  Probes.site_paths(target, function(paths, hit)
    out.paths, out.hit = paths, hit
    done = true
  end)
  vim.wait(30000, function() return done end, 5)
elseif mode == "core" then
  out.version = Probes.core_version(target)
end
vim.wait(10000, Probes._idle, 5)
out.procs = started
out.stats = Probes.stats
io.stdout:write(vim.json.encode(out), "\n")
vim.cmd("qa!")
