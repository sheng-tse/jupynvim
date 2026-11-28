-- tests/spec/web/web_spec.lua W8b runs this in a fresh Neovim whose libjupynvim is
-- turned off or missing (JUPYNVIM_NATIVE), since the loader decides once
-- per process:
--
--   nvim --headless -u NONE -l child_no_library.lua REPO
--
-- It renders twice (the first waits for the loader, the second finds it
-- decided) and prints one JSON line with what came back and every notice.

local REPO = arg[1]
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local notes = {}
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end
local web = require("jupynvim.web")
local html = '<!--jnv-fake {"w":80,"h":20,"color":"#7aa2f7"}-->'
local out = {}
local first
out.first_id, out.first_why = web.render(html, { width = 80 }, function(ok, info, err)
  first = { ok = ok, err = err, info = info ~= nil }
end)
vim.wait(15000, function() return first ~= nil end, 5)
vim.wait(100)
out.first = first
out.second_id, out.second_why = web.render(html, { width = 80 }, function() end)
out.available = web.available()
out.note = web.note()
out.state = web.state().state
out.reason = web.state().reason
out.status_line = web.status_line()
out.notes = notes
io.write(vim.json.encode(out), "\n")
vim.cmd("qa!")
