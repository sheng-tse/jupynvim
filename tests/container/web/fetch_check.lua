-- The headless Chrome fetch end to end, on the real network (the
-- web-engine workflow's `fetch` step, and by hand on a Mac):
--
--   nvim --headless --clean -l fetch_check.lua <out.json>
--
-- with this tree's plugin, its library and helper built in
-- core/target/release, XDG_* pointing at a scratch folder and
-- JUPYNVIM_CHROME unset. It runs :JupynvimWeb install (the pinned
-- chrome-headless-shell, its SHA-256 checked before it is unpacked or run),
-- waits for the outcome notice (the build started once with its sandbox,
-- so the plain one: the host's browser sandbox works, as the workflow sets
-- it), then renders tests/fixtures/web/solid.html
-- with engine = "chrome" at scale 2 and checks the render is ok, by chrome,
-- with its frame's pixels the page's color, and that the browser is the
-- fetched one (its version names HeadlessChrome or chrome-headless-shell).
-- Writes to <out.json> { notices, path, version, render, hello, fails } and
-- prints `chrome <path>` (the fetched binary, for the engine suite after
-- it) and a verdict line. Exits 0 when every check held, 1 when one did
-- not.
--
--   nvim --headless --clean -l fetch_check.lua --sandbox <chrome>
--
-- on a host whose browser sandbox cannot start (Ubuntu 24.04 as it ships:
-- unprivileged user namespaces only for programs with an AppArmor profile,
-- which the fetched build has not): the start the install and
-- :checkhealth make (web.chrome.start_check) ends for the sandbox, in
-- Chrome's words with the web.sandbox = false hint, and without the
-- sandbox the build starts. Exits 0 when both held.
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h")
local root = vim.fn.fnamemodify(here, ":h:h:h")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
vim.opt.runtimepath:prepend(root)
vim.o.columns = 200

if arg[1] == "--sandbox" then
  local C = require("jupynvim.web.chrome")
  local with = C.start_check(arg[2], true)
  local without = C.start_check(arg[2], false)
  io.stdout:write("with its sandbox: ", vim.inspect(with), "\nwithout: ", vim.inspect(without), "\n")
  local held = type(with) == "table" and with.sandbox == true
    and tostring(with.why):find("web.sandbox = false renders without it", 1, true) ~= nil and without == nil
  io.stdout:write(held and "fetch_check --sandbox: every check held\n" or "fetch_check --sandbox: failed\n")
  io.stdout:flush()
  vim.cmd(held and "qa!" or "cquit 1")
  return
end

local out_path = arg[1]

local notices = {}
vim.notify = function(msg, level)
  notices[#notices + 1] = { msg = tostring(msg), level = level }
  io.stdout:write("notice: ", tostring(msg), "\n")
  io.stdout:flush()
end
local res = { fails = {}, notices = notices }
local function check(name, cond)
  if not cond then res.fails[#res.fails + 1] = name end
end

local ok, err = pcall(function()
  check("JUPYNVIM_CHROME is unset", (os.getenv("JUPYNVIM_CHROME") or "") == "")
  require("jupynvim").setup({ web = { engine = "chrome" } })
  local C = require("jupynvim.web.chrome")
  local web = require("jupynvim.web")
  res.platform, res.pinned = C.platform(), C.PINS.version
  check("Google builds headless Chrome for this platform", res.platform ~= nil)
  local t0 = vim.uv.hrtime()
  vim.cmd("JupynvimWeb install")
  -- the outcome notice: installed, or not installed with why
  vim.wait(900000, function()
    for _, n in ipairs(notices) do
      if n.msg:find("headless Chrome", 1, true) and (n.msg:find("installed", 1, true) or n.msg:find("not installed", 1, true)) then
        return true
      end
    end
    return false
  end, 50)
  res.install_s = (vim.uv.hrtime() - t0) / 1e9
  res.path = C.path()
  check("the fetch said it was installed", (function()
    for _, n in ipairs(notices) do
      if n.msg:find("headless Chrome " .. res.pinned .. " installed", 1, true) then return true end
    end
    return false
  end)())
  -- the install started the build once, with its sandbox: it started
  check("the outcome says the web engine can use it (it started here, with its sandbox)", (function()
    for _, n in ipairs(notices) do
      if n.msg == ("jupynvim: headless Chrome %s installed; the web engine can use it"):format(res.pinned) then return true end
    end
    return false
  end)())
  check("path() names the fetched binary", type(res.path) == "string" and vim.fn.executable(res.path) == 1)
  -- the install's stamp: the version, and the SHA-256 it computed of the
  -- download, which must be the pin's
  local pin = res.platform and C.PINS[res.platform]
  local sf = type(res.path) == "string" and io.open(vim.fs.dirname(res.path) .. "/.jupynvim-installed", "r")
  if sf then
    res.stamp = sf:read("*a")
    sf:close()
  end
  res.pin_sha256 = pin and pin.sha256
  check("its stamp names the pinned version and the pin's SHA-256", type(res.stamp) == "string" and pin ~= nil
    and res.stamp == res.pinned .. "\n" .. pin.sha256 .. "\n")
  local lf = io.open(vim.fn.stdpath("cache") .. "/jupynvim/lua.log", "r")
  if lf then
    for l in lf:lines() do
      if l:find("headless Chrome install", 1, true) or l:find("jnv%-chrome") then
        res.install_log = (res.install_log or "") .. l .. "\n"
      end
    end
    lf:close()
  end
  check("the install's log says the SHA-256 matched before it ran the build",
    type(res.install_log) == "string" and res.install_log:find("SHA-256 " .. tostring(res.pin_sha256) .. " matches the pin", 1, true) ~= nil)
  local f = assert(io.open(root .. "/tests/fixtures/web/solid.html", "rb"))
  local html = f:read("*a")
  f:close()
  local done
  web.render(html, { width = 64, scale = 2, cache = false }, function(okr, info, e)
    local px
    if okr and info.buf ~= nil and info.width and info.height then
      local p = info.buf.ptr
      local o = (math.floor(info.height / 2) * info.width + 10) * 4
      px = { p[o], p[o + 1], p[o + 2], p[o + 3] }
    end
    done = { ok = okr, engine = info and info.engine, w = info and info.width, h = info and info.height, px = px,
             code = e and e.code, error = e and e.error }
  end)
  vim.wait(60000, function() return done ~= nil end, 10)
  res.render = done or { ok = false, error = "no answer in 60 s" }
  local st = web.state()
  res.hello = st.hello
  res.version = type(st.hello) == "table" and st.hello.engine_version or nil
  -- the Chrome the helper started is the fetched file (an installed Chrome
  -- of the same version would answer the same version)
  local ps = vim.system({ "ps", "-A", "-o", "ppid=,command=" }, { text = true }):wait(10000)
  res.chrome_procs = {}
  for l in tostring(ps.stdout):gmatch("[^\n]+") do
    local ppid, cmd = l:match("^%s*(%d+)%s+(.*)$")
    if ppid and tonumber(ppid) == st.pid and cmd:find("--remote-debugging-pipe", 1, true) then
      res.chrome_procs[#res.chrome_procs + 1] = cmd:sub(1, 300)
    end
  end
  check("the helper's Chrome is the fetched binary", type(res.path) == "string" and #res.chrome_procs > 0
    and res.chrome_procs[1]:sub(1, #res.path) == res.path)
  check("the render works", res.render.ok == true)
  check("by chrome", res.render.engine == "chrome")
  check("its frame is 128 pixels wide (width 64 at scale 2)", res.render.w == 128)
  check("its pixels are the page's color (#7aa2f7)", type(res.render.px) == "table" and res.render.px[1] == 122
    and res.render.px[2] == 162 and res.render.px[3] == 247 and res.render.px[4] == 255)
  check("the browser is the fetched headless shell", type(res.version) == "string"
    and (res.version:find("HeadlessChrome", 1, true) or res.version:find("chrome-headless-shell", 1, true)) ~= nil
    and res.version:find(res.pinned, 1, true) ~= nil)
  pcall(require("jupynvim.native").shutdown)
end)
if not ok then res.fails[#res.fails + 1] = "the script failed: " .. tostring(err) end
local f = io.open(out_path, "w")
if f then
  f:write(vim.json.encode(res), "\n")
  f:close()
end
if type(res.path) == "string" then io.stdout:write("chrome ", res.path, "\n") end
io.stdout:write(#res.fails == 0 and "fetch_check: every check held\n"
  or ("fetch_check: failed: " .. table.concat(res.fails, "; ") .. "\n"))
io.stdout:flush()
vim.cmd(#res.fails == 0 and "qa!" or "cquit 1")
