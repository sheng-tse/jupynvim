-- The Lua side of tests/container/outputs/image_linux.sh, run inside Neovim on Linux (arm64): an SVG with text goes
-- through the image library as it does in a notebook (image_job.prepare on a worker), which makes the library ask
-- fontconfig about the font families the drawing names. Prints what the run showed, one line each:
--   status ...        the library's loader state
--   took N ms ok B    the answer came, B true when it is a drawing
--   children: [...]   the child processes the editor has when the answer is in (none is left: the questions' children
--                     are waited for)
-- Expects IM_ROOT (the tree: its lua/ folder) in the environment.
local root = assert(os.getenv("IM_ROOT"), "IM_ROOT")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local N = require("jupynvim.native")
local J = require("jupynvim.notebook.image_job")
N.load()
io.write("status " .. vim.inspect(N.status()):gsub("%s+", " ") .. "\n")
local svg = [[<svg xmlns="http://www.w3.org/2000/svg" width="240" height="60"><text x="5" y="40" font-size="26" font-family="monospace">Hello World</text></svg>]]
local req = {
  enc = "raw", mime = "image/svg+xml", mode = "static", medium = "direct", flags = J.FLAG_VIRTUAL,
  cols = 20, rows = 2, cell_w = 12, cell_h = 30, disp_w = 240, disp_h = 60, bg_rgb = 0x101010, swap_cap_mb = 0,
  ids = { 77 },
}
local res, err
local t0 = vim.uv.hrtime()
local id, why = J.prepare(svg, req, function(r, e) res, err = r, e end)
if not id then
  io.write("error " .. tostring(why) .. "\n")
  vim.cmd("cquit 4")
end
vim.wait(8000, function() return res ~= nil or err ~= nil end, 1)
io.write(("took %.1f ms ok %s\n"):format((vim.uv.hrtime() - t0) / 1e6, tostring(res ~= nil and res.frames ~= nil and #res.frames > 0)))
if err then io.write("error " .. tostring(err) .. "\n") end
-- the children the editor has now, from /proc (the image has no ps): a pid, its state and its name each
local me = vim.uv.os_getpid()
local kids = {}
local dir = vim.uv.fs_scandir("/proc")
while dir do
  local name, kind = vim.uv.fs_scandir_next(dir)
  if not name then break end
  if tonumber(name) and kind == "directory" then
    local f = io.open("/proc/" .. name .. "/stat", "r")
    local line = f and f:read("*l")
    if f then f:close() end
    local comm, state, ppid = (line or ""):match("^%d+ %((.*)%) (%a) (%d+)")
    if ppid and tonumber(ppid) == me then kids[#kids + 1] = ("%s %s %s"):format(name, state, comm) end
  end
end
io.write("children: [" .. table.concat(kids, ";") .. "]\n")
vim.cmd("qa!")
