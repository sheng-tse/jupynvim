-- The web engine from Lua on a Linux host with no display (RM-10), run in
-- a container by tests/container/web/run.sh:
--
--   nvim --headless --clean -l headless_note.lua <out.json> <expect>
--
-- with JUPYNVIM_NATIVE and JUPYNVIM_WEB naming the library and the helper
-- built for the container, XDG_* under the row's own folder and DISPLAY and
-- WAYLAND_DISPLAY unset. It sets the plugin up as a user does
-- (require("jupynvim").setup({})), renders tests/fixtures/web/solid.html at
-- width 64 and writes one JSON object to <out.json>: ok, code, engine,
-- error, ms (request to callback), note, notices (every vim.notify),
-- available, echospace and fails (each check that did not hold). <expect>:
--   wpe   a host with WPE WebKit: the render works, by WPE; no note, no
--         notice
--   none  no engine at all: the request fails `failing`, available() is
--         false, and web.note() and the session's one notice are the offer
--         to fetch headless Chrome (the notice one line in the message
--         line of a terminal 80 columns wide, as this one is)
-- Exits 0 when every check held, 1 when one did not.
local out_path, expect = arg[1], arg[2]
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local root = vim.fn.fnamemodify(here, ":h:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(root)

-- What the user sees: the offer on a host where Google builds headless
-- Chrome (Linux x86_64 and aarch64), in the note and in the notice (one
-- text from 80 columns on).
local OFFER_NOTE = "no web engine; :JupynvimWeb install fetches headless Chrome (checksum verified)"
local OFFER_NOTICE = "jupynvim: no web engine; :JupynvimWeb install gets headless Chrome"

local notices = {}
vim.notify = function(msg, level) notices[#notices + 1] = { msg = tostring(msg), level = level } end
local res = { expect = expect, fails = {}, notices = notices, echospace = vim.v.echospace }
local function check(name, cond)
  if not cond then res.fails[#res.fails + 1] = name end
end

local ok, err = pcall(function()
  require("jupynvim").setup({})
  local web = require("jupynvim.web")
  local f = assert(io.open(root .. "/tests/fixtures/web/solid.html", "rb"))
  local html = f:read("*a")
  f:close()
  local done
  local t0 = vim.uv.hrtime()
  local id, why = web.render(html, { width = 64 }, function(okr, info, e)
    done = { ok = okr, engine = info and info.engine, w = info and info.width, h = info and info.height,
             code = e and e.code, error = e and e.error, ms = (vim.uv.hrtime() - t0) / 1e6 }
  end)
  res.id, res.refused = id, why
  vim.wait(60000, function() return done ~= nil end, 10)
  done = done or {}
  -- the notice is scheduled: let it come
  vim.wait(2000, function() return #notices > 0 end, 10)
  vim.wait(200)
  res.ok, res.code, res.engine, res.error, res.ms = done.ok, done.code, done.engine, done.error, done.ms
  res.width, res.height = done.w, done.h
  res.note = web.note()
  res.available = web.available()
  res.state = web.state().state
  res.status_line = web.status_line()
  if expect == "wpe" then
    check("the render works", res.ok == true)
    check("by WPE", res.engine == "wpe")
    check("a frame 64 pixels wide", res.width == 64 and type(res.height) == "number" and res.height > 0)
    check("no note", res.note == nil)
    check("no notice", #notices == 0)
  elseif expect == "none" then
    check("the request fails", res.ok == false)
    check("with code failing", res.code == "failing")
    check("within 10 s", type(res.ms) == "number" and res.ms < 10000)
    check("available() is false", res.available == false)
    check("web.note() is the offer", res.note == OFFER_NOTE)
    res.want_notice = OFFER_NOTICE
    check("the offer fits the message line", #OFFER_NOTICE <= vim.v.echospace)
    check("one notice", #notices == 1)
    check("and it is the offer", notices[1] ~= nil and notices[1].msg == OFFER_NOTICE
      and notices[1].level == vim.log.levels.WARN)
  else
    check("expect is wpe or none", false)
  end
  pcall(require("jupynvim.native").shutdown)
end)
if not ok then res.fails[#res.fails + 1] = "the script failed: " .. tostring(err) end
local f = io.open(out_path, "w")
if f then
  f:write(vim.json.encode(res), "\n")
  f:close()
else
  io.stderr:write("cannot write " .. tostring(out_path) .. "\n")
  res.fails[#res.fails + 1] = "cannot write the result"
end
io.stdout:write(#res.fails == 0 and "headless_note: every check held\n"
  or ("headless_note: failed: " .. table.concat(res.fails, "; ") .. "\n"))
io.stdout:flush()
vim.cmd(#res.fails == 0 and "qa!" or "cquit 1")
