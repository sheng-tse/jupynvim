-- Run by tests/spec/restart/restore_model_spec.lua (case M21) in a Neovim of its own, under
-- a hard time cap: the notebook's path is a named pipe (mkfifo) in a folder
-- that cannot be written to, and the editor's writer (Ipynb.write_file) runs.
-- A file in such a folder is written in place; a pipe must not be, since
-- opening a pipe for writing waits for a reader for ever. This script is the
-- one that would wait, so the spec that started it can fail instead of
-- hanging.
--
-- Prints one line:
--   FIFO_RO_CHILD ok=<bool> err=<bool> ms=<n>
-- FIFO_RO_CHILD_DIR is the folder to work in.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;" .. package.path

local Ipynb = require("jupynvim.notebook.ipynb")

local dir = assert(vim.env.FIFO_RO_CHILD_DIR, "FIFO_RO_CHILD_DIR")
local sub = dir .. "/ro"
vim.fn.mkdir(sub, "p")
local path = sub .. "/pipe.ipynb"
local mk = vim.system({ "mkfifo", path }):wait()
assert(mk.code == 0, "mkfifo: " .. tostring(mk.stderr))
assert(vim.uv.fs_chmod(sub, tonumber("555", 8)), "chmod")

local t0 = vim.uv.hrtime()
local ok, err = Ipynb.write_file(path, "text\n")
local ms = (vim.uv.hrtime() - t0) / 1e6

vim.uv.fs_chmod(sub, tonumber("755", 8))
io.write(("FIFO_RO_CHILD ok=%s err=%s ms=%.1f\n"):format(tostring(ok == true), tostring(err ~= nil), ms))
vim.cmd("qa!")
