-- Run by tests/spec/restart/restore_model_spec.lua (case M17) in a Neovim of its own, under
-- a hard time cap: a notebook is opened, its file is replaced by a named pipe
-- (mkfifo) and :w from the editor's copy (_save_from_model) runs. That write
-- reads the file it replaces for the file's own form; a read that waits for a
-- writer on the pipe freezes Neovim. This script is the one that would freeze,
-- so the spec that started it can fail instead of hanging.
--
-- Prints one line:
--   FIFO_CHILD wrote=<bool> canonical=<bool> regular=<bool> ms=<n>
-- FIFO_CHILD_DIR is the folder to work in.
package.path = "./lua/?.lua;./lua/?/init.lua;./tests/?.lua;./tests/lib/outputs/?.lua;" .. package.path

local H = require("lib.restart.restart_helpers")
local J = require("jupynvim")
local NB = require("jupynvim.notebook")

local dir = assert(vim.env.FIFO_CHILD_DIR, "FIFO_CHILD_DIR")
H.setup_env(dir)
J.setup({ core_path = vim.env.JUPYNVIM_TEST_CORE, auto_install = false, log_level = "warn" })
local client = assert(J._ensure_client(), "backend client")

local path = dir .. "/pipe.ipynb"
H.fixture(path)
local err, res = client:call_sync("open", { path = path }, 5000)
assert(not err, "open: " .. tostring(err))
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
local nb = NB.create(buf, path, res.session_id, res.snapshot)
J._populate_buffer(nb)

-- the canonical layout is what the writer gives with no file to follow
local canonical = require("jupynvim.notebook.ipynb").encode(nb:to_model())

assert(vim.uv.fs_unlink(path), "unlink")
local mk = vim.system({ "mkfifo", path }):wait()
assert(mk.code == 0, "mkfifo: " .. tostring(mk.stderr))

local t0 = vim.uv.hrtime()
local wrote = J._save_from_model(nb)
local ms = (vim.uv.hrtime() - t0) / 1e6

local st = vim.uv.fs_stat(path)
io.write(("FIFO_CHILD wrote=%s canonical=%s regular=%s ms=%.1f\n"):format(
  tostring(wrote), tostring(H.read(path) == canonical), tostring(st ~= nil and st.type == "file"), ms))

pcall(function() client:call_sync("close", { session_id = res.session_id }, 5000) end)
client:stop()
vim.cmd("qa!")
