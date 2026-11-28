-- Headless Chrome for the web engine where no engine of the system's runs
-- (a Linux server with neither WPE WebKit nor a Chrome, a Mac with no
-- desktop session): Google's chrome-headless-shell, the Chrome for Testing
-- build, pinned here by version and SHA-256 and fetched only when asked
-- (:JupynvimWeb install) into stdpath("data")/jupynvim/chrome-headless-shell.
-- Nothing is fetched otherwise: no install, update or first use fetches a
-- browser, and the release bundles none.
--
-- The fetch runs in a Neovim of its own (install_web_job.lua chrome), so it
-- never blocks the editor: curl to a file beside the destination, then the
-- SHA-256 of what came, against the pin, before anything else touches it
-- (no tool to compute it: refused); then it is unpacked (unzip, else
-- Python's zipfile), the binary is made executable and run with --version,
-- which must name the pinned version (one that cannot run here, often for a
-- missing system library, says so in its own words), and only then is its
-- folder renamed into place, stamped with the version and the digest.
-- Last it is started once as the helper starts it, with the configured
-- sandbox: on a host whose browser sandbox cannot start (Ubuntu 23.10 on,
-- where only programs with an AppArmor profile may make user namespaces)
-- it ends at once, and the install is kept and says so (web.sandbox =
-- false renders with it).
--
--   platform()  Google's name for this machine's build, or nil where Google
--               makes none
--   path()      the fetched binary of the pinned version, or nil
--   install(opts, on_done)  the fetch in the background; on_done(ok, path
--               or why, output, start) on the main loop, start being
--               start_check's verdict; returns whether it started
--   start_check(bin, sandbox)  whether bin starts here: nil, or
--               { sandbox, why } (also for :checkhealth); a temp folder
--               it cannot make is such a verdict too
--
-- JUPYNVIM_CHROME_BASE replaces the download base (https:// or file://, a
-- mirror laid out as <base>/<version>/<platform>/chrome-headless-shell-
-- <platform>.zip); the pins and the digest check stay.

local M = {}

M.DEFAULT_BASE = "https://storage.googleapis.com/chrome-for-testing-public"

-- From Chrome for Testing's last-known-good-versions-with-downloads.json
-- (channel Stable, downloads.chrome-headless-shell); each SHA-256 and size
-- is of the zip as Google serves it. A new pin each release.
M.PINS = {
  version = "156.0.8078.80",
  linux64 = {
    url = M.DEFAULT_BASE .. "/156.0.8078.80/linux64/chrome-headless-shell-linux64.zip",
    sha256 = "547dcd374e02961bf998f6046a267644f8502225c36bb78ca307dab32a0b3eb4",
    bytes = 126922702,
  },
  ["linux-arm64"] = {
    url = M.DEFAULT_BASE .. "/156.0.8078.80/linux-arm64/chrome-headless-shell-linux-arm64.zip",
    sha256 = "5bb6a00a4285c13303d3f72c5afdb70f144ea7a93eed462365a52b69631c9607",
    bytes = 126679292,
  },
  ["mac-arm64"] = {
    url = M.DEFAULT_BASE .. "/156.0.8078.80/mac-arm64/chrome-headless-shell-mac-arm64.zip",
    sha256 = "ea615baa2e9caf0d02d1898a6562b5f8fa9c35239707dae0f592178df5b986ac",
    bytes = 103982159,
  },
  ["mac-x64"] = {
    url = M.DEFAULT_BASE .. "/156.0.8078.80/mac-x64/chrome-headless-shell-mac-x64.zip",
    sha256 = "535d417d9034cbd11e7dacd1a71aa3d6e1b525e6d5dcd2671eb2532f01481228",
    bytes = 109493298,
  },
}

-- Tests: the machine and the pins.
M._uname = function() return vim.uv.os_uname() end
M._pins_override = nil
local function pins() return M._pins_override or M.PINS end

local PLATFORM = {
  ["Linux x86_64"] = "linux64",
  ["Linux aarch64"] = "linux-arm64",
  ["Linux arm64"] = "linux-arm64",
  ["Darwin arm64"] = "mac-arm64",
  ["Darwin x86_64"] = "mac-x64",
}

local STAMP = ".jupynvim-installed"
local BIN = "chrome-headless-shell"

function M.platform()
  local u = M._uname() or {}
  local p = PLATFORM[tostring(u.sysname) .. " " .. tostring(u.machine)]
  if p and type(pins()[p]) == "table" then return p end
  return nil
end

function M.version() return pins().version end

-- The download's size in MB (10^6 bytes), rounded, or nil.
function M.size_mb(platform)
  local pin = pins()[platform or M.platform() or ""]
  return type(pin) == "table" and tonumber(pin.bytes) and math.floor(pin.bytes / 1e6 + 0.5) or nil
end

function M.root() return vim.fn.stdpath("data") .. "/jupynvim/chrome-headless-shell" end

local function folder(root, version, platform) return ("%s/%s-%s"):format(root, version, platform) end

-- The fetched binary of the pinned version, or nil. Reads a stamp and
-- checks one file; starts nothing.
function M.path(root)
  local plat = M.platform()
  if not plat then return nil end
  local v = pins().version
  local dir = folder(root or M.root(), v, plat)
  local f = io.open(dir .. "/" .. STAMP, "r")
  if not f then return nil end
  local first = f:read("*l")
  f:close()
  if first ~= v then return nil end
  local bin = dir .. "/" .. BIN
  if not vim.uv.fs_access(bin, "X") then return nil end
  return bin
end

-- The plugin directory this file sits in.
local function own_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  local dir = vim.fn.fnamemodify(src, ":p:h")
  for _ = 1, 8 do
    if vim.fn.filereadable(dir .. "/lua/jupynvim/init.lua") == 1 then return dir end
    local up = vim.fn.fnamemodify(dir, ":h")
    if up == dir then break end
    dir = up
  end
  return nil
end

-- A command's result within ms, or nil and why. Never throws.
local function run(argv, ms)
  local ok, obj = pcall(vim.system, argv, { text = true })
  if not ok then return nil, tostring(obj) end
  local okw, r = pcall(obj.wait, obj, ms)
  if not okw then return nil, tostring(r) end
  if not r or r.signal == 9 then return nil, "no answer within " .. math.floor(ms / 1000) .. " s" end
  return r
end

local function first_line(s)
  for l in tostring(s or ""):gmatch("[^\n]+") do
    l = vim.trim(l)
    if l ~= "" then return l end
  end
  return nil
end

-- SHA-256 of a file (shasum on macOS and most Linux, else sha256sum), or nil.
local function sha256_of(path)
  for _, cmd in ipairs({ { "shasum", "-a", "256", path }, { "sha256sum", path } }) do
    local r = run(cmd, 120000)
    local hex = r and r.code == 0 and (r.stdout or ""):match("^(%x+)")
    if hex and #hex == 64 then return hex:lower() end
  end
  return nil
end

-- Chrome's arguments for the start check: the helper's (core/web's
-- chrome.rs FLAGS) but its pipe, since this start only prints a page.
local START_FLAGS = {
  "--headless", "--no-first-run", "--no-default-browser-check", "--disable-extensions",
  "--disable-component-extensions-with-background-pages", "--disable-component-update", "--disable-updater-scheduler",
  "--disable-best-effort-tasks", "--disable-background-networking", "--disable-sync", "--disable-default-apps", "--mute-audio", "--hide-scrollbars",
  "--password-store=basic", "--use-mock-keychain", "--force-color-profile=srgb",
  "--disable-features=Translate,MediaRouter,OptimizationHints", "--disable-background-timer-throttling",
  "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows", "--enable-unsafe-swiftshader",
}

-- The browser sandbox's words (bubblewrap's or Chrome's own), and the hint
-- the helper adds to such a reason (core/web's linux_probe.rs
-- is_sandbox_reason and SANDBOX_HINT, the same words).
local SANDBOX_WORDS = { "bwrap", "namespace", "Operation not permitted", "No usable sandbox" }
M.SANDBOX_HINT = "the browser sandbox cannot start here (unprivileged user namespaces are off or restricted); "
  .. "web.sandbox = false renders without it"

function M.is_sandbox_reason(why)
  why = tostring(why or "")
  for _, w in ipairs(SANDBOX_WORDS) do
    if why:find(w, 1, true) then return true end
  end
  return false
end

-- What a Chrome that ended said that says something: its last line about
-- the sandbox when there is one, else its last FATAL line (Chrome's stack
-- frames come after it), else its last line that is not empty and not
-- GLib's note that no accessibility bus answers.
local function last_words(stderr)
  local lines = {}
  for l in tostring(stderr or ""):gmatch("[^\n]+") do
    l = vim.trim(l)
    if l ~= "" and not l:lower():find("accessibility bus", 1, true) then lines[#lines + 1] = l end
  end
  for i = #lines, 1, -1 do
    if M.is_sandbox_reason(lines[i]) then return lines[i] end
  end
  for i = #lines, 1, -1 do
    if lines[i]:find("FATAL", 1, true) then return lines[i] end
  end
  return lines[#lines]
end

-- How long the start check waits for Chrome (it prints about:blank in
-- under a second; the helper gives its first start 12 s).
M._start_ms = 20000

-- mkdir(dir, "p") without raising, for a folder another Neovim may be
-- making at this moment (two installs started together on a cold data
-- folder): mkdir stops with an error when another process makes a parent
-- first, so it tries once per level, each try getting at least one level
-- further. Returns true when the folder is there, else false and why (a
-- file in the way, no permission), which the caller says as its own
-- failure.
local function make_dir(dir)
  local why
  for _ = 0, select(2, dir:gsub("/", "")) do
    local ok, err = pcall(vim.fn.mkdir, dir, "p")
    if vim.fn.isdirectory(dir) == 1 then return true end
    why = ok and "mkdir left nothing there" or tostring(err)
  end
  return false, why
end

-- Whether bin starts here as the helper starts it: once, headless, with a
-- home and a profile of its own under a new temp folder (removed after:
-- nothing of it touches the user's own Chrome data), --no-sandbox when
-- sandbox is false, asked to print about:blank's DOM. Waits ms at most
-- (M._start_ms), then ends its whole process group. nil when it started;
-- else { sandbox = whether the browser sandbox stopped it (the helper's
-- rule), why = Chrome's words (with the helper's hint when they are the
-- sandbox's), words = Chrome's words alone }. A temp folder it cannot
-- make is such a verdict too (sandbox false, why and words saying so),
-- with nothing of it left.
function M.start_check(bin, sandbox, ms)
  ms = ms or M._start_ms
  local tmp = vim.fn.tempname() .. "-chrome-start"
  local home = tmp .. "/home"
  local made, mwhy = make_dir(home)
  if not made then
    vim.fn.delete(tmp, "rf")
    local w = ("it could not be started: its temp folder %s could not be made (%s)"):format(home, mwhy)
    return { sandbox = false, why = w, words = w }
  end
  vim.uv.fs_chmod(tmp, 448) -- 0700: only this user may look inside
  vim.uv.fs_chmod(home, 448)
  local env
  if (M._uname() or {}).sysname == "Darwin" then
    env = { CFFIXED_USER_HOME = home }
  else
    env = { HOME = home, XDG_CONFIG_HOME = home .. "/.config", XDG_CACHE_HOME = home .. "/.cache",
            XDG_DATA_HOME = home .. "/.local/share" }
  end
  local argv = { bin }
  vim.list_extend(argv, START_FLAGS)
  argv[#argv + 1] = "--user-data-dir=" .. tmp .. "/profile"
  if sandbox == false then argv[#argv + 1] = "--no-sandbox" end
  vim.list_extend(argv, { "--dump-dom", "about:blank" })
  local res
  -- its own process group, so the cap ends what it started too
  local okp, obj = pcall(vim.system, argv, { text = true, env = env, detach = true }, function(r) res = r end)
  if not okp then
    vim.fn.delete(tmp, "rf")
    local w = "it could not be started: " .. tostring(obj)
    return { sandbox = false, why = w, words = w }
  end
  vim.wait(ms, function() return res ~= nil end, 10)
  local timed_out = res == nil
  if timed_out then
    pcall(vim.uv.kill, -obj.pid, "sigkill")
    vim.wait(3000, function() return res ~= nil end, 10)
  end
  vim.fn.delete(tmp, "rf")
  if not timed_out and res.code == 0 and (res.signal or 0) == 0
      and tostring(res.stdout):lower():find("<html", 1, true) then
    return nil
  end
  local words
  if timed_out then
    words = ("it gave no answer within %d s"):format(math.floor(ms / 1000 + 0.5))
  else
    words = last_words(res.stderr) or ("it printed no page and ended with %s"):format(
      (res.signal or 0) ~= 0 and ("signal " .. res.signal) or ("exit " .. tostring(res.code)))
  end
  local why = "Chrome ended at start: " .. words
  if timed_out then why = "Chrome did not start: " .. words end
  local sb = not timed_out and M.is_sandbox_reason(words)
  if sb then why = why .. "; " .. M.SANDBOX_HINT end
  return { sandbox = sb, why = why, words = words }
end

-- Where the zip of `version` for `plat` is fetched from.
local function url_for(version, plat)
  local base = os.getenv("JUPYNVIM_CHROME_BASE")
  if base and base ~= "" then
    return ("%s/%s/%s/chrome-headless-shell-%s.zip"):format((base:gsub("/+$", "")), version, plat, plat)
  end
  return pins()[plat].url
end

-- Leftovers of an install whose Neovim is gone (a crash, the machine
-- sleeping for good): its download, its unpacked folder, a folder it was
-- replacing.
local function sweep(root)
  local ok, names = pcall(vim.fn.readdir, root)
  if not ok then return end
  local me = vim.fn.getpid()
  for _, n in ipairs(names) do
    local pid = n:match("^%.download%.(%d+)%.zip$") or n:match("^%.extract%.(%d+)$") or n:match("^%.old%.(%d+)$")
    pid = tonumber(pid)
    if pid and pid ~= me and vim.uv.kill(pid, 0) ~= 0 then vim.fn.delete(root .. "/" .. n, "rf") end
  end
end

-- The install itself, in this process (the background job runs it):
-- true, the binary's path and the verdict of its one start (nil when it
-- started), or false and why. Nothing of a refused or failed install is
-- left under root; a build that is in place but does not start here is
-- kept (with web.sandbox = false, or once the host lets it, it renders).
-- say(line), when given, hears each step (the job writes them to its
-- stderr, which the command logs). opts: sandbox (false: start it without
-- the browser sandbox, as web.sandbox = false makes the helper do).
function M._install_now(root, say, opts)
  say = say or function() end
  opts = opts or {}
  -- the one start, once the build is in place
  local function started(bin)
    local st = M.start_check(bin, opts.sandbox ~= false)
    say(st and ("it did not start here: " .. st.why) or ("it starts here (%s)"):format(
      opts.sandbox == false and "without the browser sandbox" or "with the browser sandbox"))
    return true, bin, st
  end
  local plat = M.platform()
  if not plat then
    local u = M._uname() or {}
    return false, ("Google makes no headless Chrome build for %s %s"):format(tostring(u.sysname), tostring(u.machine))
  end
  local p = pins()
  local v, pin = p.version, p[plat]
  local url = url_for(v, plat)
  local lower = url:lower()
  if not (lower:find("^https://") or lower:find("^file://")) then
    return false, ("JUPYNVIM_CHROME_BASE must start with https:// or file:// (it is %s); nothing was downloaded")
      :format(tostring(os.getenv("JUPYNVIM_CHROME_BASE")))
  end
  if vim.fn.executable("curl") ~= 1 then return false, "curl is not installed here; nothing was downloaded" end
  local made, mwhy = make_dir(root)
  if not made then return false, ("could not make %s (%s); nothing was downloaded"):format(root, mwhy) end
  sweep(root)
  local pid = vim.fn.getpid()
  local zip = ("%s/.download.%d.zip"):format(root, pid)
  local xdir = ("%s/.extract.%d"):format(root, pid)
  local function clean()
    vim.fn.delete(zip)
    vim.fn.delete(xdir, "rf")
  end
  clean()

  say(("fetching %s into %s"):format(url, root))
  local r, rwhy = run({ "curl", "--proto", "=https,file", "--proto-redir", "=https", "-fsSL", "--connect-timeout", "10",
    "--max-time", "900", "--max-filesize", "400M", "--retry", "3", "--retry-delay", "2", "-o", zip, url }, 960000)
  if not r or r.code ~= 0 then
    clean()
    local said = r and vim.trim(r.stderr or "") or tostring(rwhy)
    return false, ("download failed (%s)"):format(said:match("[^\n]*$") or said)
  end
  local st = vim.uv.fs_stat(zip)
  say(("downloaded %d bytes"):format(st and st.size or -1))

  -- The digest, before anything else touches the file.
  local got = sha256_of(zip)
  if not got then
    clean()
    return false, "neither shasum nor sha256sum is there to check its SHA-256; nothing was installed"
  end
  if got ~= tostring(pin.sha256):lower() then
    clean()
    return false, ("its SHA-256 is %s, the pinned build's is %s; refused, nothing was installed"):format(got, pin.sha256)
  end
  say(("SHA-256 %s matches the pin for %s %s"):format(got, v, plat))

  made, mwhy = make_dir(xdir)
  if not made then
    clean()
    return false, ("could not make %s to unpack it (%s); nothing was installed"):format(xdir, mwhy)
  end
  local ux, uwhy
  if vim.fn.executable("unzip") == 1 then
    ux, uwhy = run({ "unzip", "-q", zip, "-d", xdir }, 600000)
  elseif vim.fn.executable("python3") == 1 then
    ux, uwhy = run({ "python3", "-I", "-m", "zipfile", "-e", zip, xdir }, 600000)
  else
    clean()
    return false, "neither unzip nor python3 is there to unpack it"
  end
  vim.fn.delete(zip)
  if not ux or ux.code ~= 0 then
    clean()
    return false, "unpacking failed: " .. tostring(ux and (first_line(ux.stderr) or ("exit " .. ux.code)) or uwhy)
  end
  local inner = ("%s/chrome-headless-shell-%s"):format(xdir, plat)
  local bin = inner .. "/" .. BIN
  if not vim.uv.fs_stat(bin) then
    clean()
    return false, ("the archive holds no chrome-headless-shell-%s/%s"):format(plat, BIN)
  end
  vim.uv.fs_chmod(bin, 493) -- 0755
  if vim.uv.fs_stat(inner .. "/chrome_crashpad_handler") then vim.uv.fs_chmod(inner .. "/chrome_crashpad_handler", 493) end
  if (M._uname() or {}).sysname == "Darwin" then run({ "xattr", "-cr", inner }, 60000) end

  local vr, vwhy = run({ bin, "--version" }, 30000)
  if not vr or vr.code ~= 0 then
    clean()
    local why = vr and (first_line(vr.stderr) or first_line(vr.stdout) or ("exit " .. tostring(vr.code))) or vwhy
    return false, "it does not run here: " .. tostring(why)
  end
  if not tostring(vr.stdout):find(v, 1, true) then
    clean()
    return false, ("it is %s, not the pinned %s"):format(first_line(vr.stdout) or "a build that names no version", v)
  end
  say("--version: " .. tostring(first_line(vr.stdout)))

  -- Stamped inside the folder before it moves, so it lands whole.
  local f = io.open(inner .. "/" .. STAMP, "w")
  if not f then
    clean()
    return false, "cannot write its stamp under " .. root
  end
  f:write(v, "\n", got, "\n")
  f:close()
  local final = folder(root, v, plat)
  local done = M.path(root)
  if done then
    -- another Neovim finished the same install first
    clean()
    return started(done)
  end
  if vim.uv.fs_stat(final) then
    local old = ("%s/.old.%d"):format(root, pid)
    os.rename(final, old)
    vim.fn.delete(old, "rf")
  end
  local ok, err = os.rename(inner, final)
  vim.fn.delete(xdir, "rf")
  if not ok then return false, "could not move it into place: " .. tostring(err) end
  say("installed at " .. final)
  -- the folders of earlier pins for this platform
  local okl, names = pcall(vim.fn.readdir, root)
  for _, n in ipairs(okl and names or {}) do
    if n ~= v .. "-" .. plat and n:match("^%d+%.%d+%.%d+%.%d+%-" .. vim.pesc(plat) .. "$") then
      vim.fn.delete(root .. "/" .. n, "rf")
    end
  end
  return started(final .. "/" .. BIN)
end

-- The install in a Neovim of its own. opts: root (M.root()), plugin_dir
-- (this plugin's), sandbox (web.sandbox: false starts the build without
-- the browser sandbox). on_done(ok, path or why, output, start) runs on
-- the main loop; start is the verdict of the build's one start (nil when
-- it started; else { sandbox, words }, see start_check). Returns whether
-- it started, and why not.
function M.install(opts, on_done)
  opts = opts or {}
  local root = opts.root or M.root()
  local dir = opts.plugin_dir or own_root()
  if not dir then return false, "the plugin's directory could not be located" end
  local ok, err = pcall(vim.system, {
    vim.v.progpath, "--clean", "--headless", "-l", dir .. "/lua/jupynvim/backend/install_web_job.lua", dir, "chrome", root,
    opts.sandbox == false and "false" or "true",
  }, { text = true }, function(res)
    vim.schedule(function()
      local out, errs = vim.trim(res.stdout or ""), vim.trim(res.stderr or "")
      local last = out:match("[^\n]*$") or ""
      local path = last:match("^jnv%-chrome ok (.+)$")
      local why = last:match("^jnv%-chrome fail (.+)$") or first_line(errs)
        or ("the install ended with exit " .. tostring(res.code))
      -- the start's verdict, on the line before, in Chrome's words
      local start
      for l in out:gmatch("[^\n]+") do
        local kind, w = l:match("^jnv%-chrome start (%a+) (.+)$")
        if kind then start = { sandbox = kind == "sandbox", words = w } end
      end
      if on_done then
        local done = res.code == 0 and path ~= nil
        on_done(done, path or why, out .. (errs ~= "" and ("\n" .. errs) or ""), done and start or nil)
      end
    end)
  end)
  if not ok then return false, tostring(err) end
  return true
end

return M
