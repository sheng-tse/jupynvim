-- Child of tests/spec/restart/restart_spec.lua case N, run in a Neovim of its own with
-- JUPYNVIM_NATIVE=off (no libjupynvim, so no palette): the first notice asks the
-- palette for its tokens, gets none, and the notice's group stays on WarningMsg.
-- Prints "NOTICE_NOLIB link=<group the notice links to>".
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path
-- the notice redraws the notebook it belongs to; this child has none
package.loaded["jupynvim.notebook.render"] = { refresh = function() end }
local Notice = require("jupynvim.notebook.notice")
Notice.setup_highlights()
Notice.set({ buf = vim.api.nvim_get_current_buf() }, "restored", "no library")
-- the palette's answer comes on a later turn of the loop
vim.wait(1500)
local hl = vim.api.nvim_get_hl(0, { name = Notice.HL })
io.write("NOTICE_NOLIB link=" .. tostring(hl.link) .. "\n")
