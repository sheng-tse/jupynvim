-- The offscreen web engine: HTML in, pixels out, for the outputs and
-- widgets that need a browser.
--
-- A helper process, jupynvim-web (built next to jupynvim-core), renders
-- pages with the system WebKit or headless Chrome. The in-process library
-- (jupynvim.native) starts it on the first request, talks to it on threads
-- of its own and hands every answer to the main loop through its pump, so
-- nothing here ever blocks: every function is for the main loop only, and
-- a request costs the UI thread one copy of the document into the library.
-- Nothing starts and nothing is created at require or setup(): the first
-- request loads the library (away from the UI thread), creates
-- stdpath("cache")/jupynvim for the helper's log and configures the
-- engine, and the helper starts on the first request the frame cache
-- cannot answer.
--
-- Frames are RGBA, 8 bits a channel, straight alpha, sRGB, width x 4 bytes
-- a row (the Kitty graphics protocol's f=32), read in place: info.buf is a
-- jnv_buf* (ptr, len) over the pixels, lent to the callback or handler
-- that gets it and valid only until that returns: then it is freed and
-- info.buf is nil. A frame is a shared memory mapping of megabytes, so
-- none is left to the garbage collector, which cannot weigh it. To use the
-- pixels later (an image sent in pieces, a paint on a later tick), call
-- keep(info) inside the callback; or fetch the frame again later with
-- frame(info.frame) while the frame cache still has it. Either gives a
-- buffer of the caller's own, to free with release(buf) once done; it
-- stays valid until then, also after the frame left the library's cache.
-- A live view's frame leaves the library as soon as the view's newer frame
-- replaced it and its callback or handler returned (so an animating view
-- never pushes cached renders out): frame(id) finds it no more, so keep
-- it from its callback when it is needed later.
--
--   render(html, opts, cb)  a static render. opts: width (CSS pixels,
--       required) and height (CSS pixels): any positive numbers, whole or
--       not. The frame is round(width x scale) pixels wide (and
--       round(height x scale) high under clip "viewport"), and the page is
--       laid out at the whole CSS pixel at or above each (a width of 123.4
--       gives a viewport of 124 and, at scale 2, a frame 247 wide). scale
--       (1), background ("#rrggbb"; default
--       transparent), base_url, network (the config's), javascript (true),
--       measure ("document" or a CSS selector), clip ("content" or
--       "viewport"), timeout (ms, 10000), priority ("visible", "normal" or
--       "background"), cache (true: the same request again is answered from
--       the cache, without the helper), content ("html", or "svg": html is
--       an SVG document, drawn as a browser draws an image, its scripts
--       never run, filling width x height, which it needs; measure and
--       clip stay unset and javascript on), format ("rgba", or "png": the
--       frame is a PNG of those pixels, info.buf its bytes and
--       info.format "png"; static renders only). cb(ok, info, err): info
--       is the reply (frame, width, height in pixels, css_width,
--       css_height, content_width, content_height, cached, truncated,
--       timed_out, engine) with buf; err has code and error (code "svg":
--       the SVG could not be drawn). Returns the request's id (for
--       cancel) or nil and why ("disabled", "unavailable: ...").
--   render_svg(svg, width_px, height_px, cb)  an SVG drawn as an image into
--       width_px x height_px pixels (whole numbers, 1 or more) and encoded
--       as a PNG: cb(png_bytes, nil, meta) with the PNG as a Lua string,
--       or cb(nil, why, meta); meta is the reply without its buffer (nil
--       when refused before a reply). Through the frame cache, without the
--       network, at visible priority. Returns the request's id, or nil and
--       why (cb then gets nil and why on a later tick).
--   frame(id)  a frame by id later on (the caller's: release it), or nil
--       once the cache dropped it (a live frame: once replaced).
--   keep(info)  inside a callback or handler: its info.buf, now the
--       caller's (release it); nil outside one. release(buf) frees a
--       buffer from keep or frame.
--   open(html, opts, handlers)  a live view: opts as render's, plus max_fps
--       and visible (true). handlers: on_open(ok, info, err),
--       on_frame(info) (each change: info.buf, lent as above, the changed
--       rectangle in info.dirty), on_message(data), on_lost(reason). The view:
--       view:load(html, opts, cb), view:resize(w, h, scale, cb),
--       view:input(ev[, cb]), view:post(value[, cb]), view:eval(js, cb)
--       (cb(ok, value, err)), view:capture({ x, y, w, h }, cb),
--       view:visible(bool[, cb]), view:close(), view.id; each returns the
--       request's id, true while it waits for the open, or nil and why.
--       view:resize's w and h are CSS pixels as opts.width and height
--       (any positive numbers; the reply's frame is round(w x scale) by
--       round(h x scale) pixels). view:capture's clip is in CSS pixels
--       inside the view, any numbers: its frame is round(w x scale) by
--       round(h x scale) pixels, taken from the device pixel nearest to
--       x, y (one pixel earlier where it would end past the view).
--       Calls made before the open completes are
--       queued in order; a view that was lost (its helper stopped or died)
--       or closed refuses calls with nil and "lost" or "closed".
--   cancel(id), stop(), state(), available(), note() (nil, or one line a
--   consumer shows instead of its output), status_line(), install_chrome()
--   (:JupynvimWeb install: the pinned headless Chrome, web/chrome.lua).
--
-- The helper of the plugin's own place (not one JUPYNVIM_WEB or web.path
-- names), when it is missing at the first request of a session and
-- auto_install is on, is installed in the background (install.lua
-- run_web_background) once a session; meanwhile requests fail `failing`
-- with "the web engine is being installed" (the note says so), and the
-- first request after the install starts it.
--
-- In the page: jupynvim.post(data) sends any JSON value to the editor
-- (on_message(data)); jupynvim.onmessage = fn receives view:post's values;
-- jupynvim.ready(promise) makes a static render wait for it (up to its
-- timeout); jupynvim.dirty() reports a change the engine cannot see. A
-- message is at most 4 MiB of JSON either way: a larger one from the page
-- is dropped (the helper logs a warning), so send large binary data in
-- chunks below that.
--
-- Engine events (started, stopped, crashed, failing, unavailable, with
-- pid, engine and reason) go to the functions in M._on_engine and to a
-- User JupynvimWebEngine autocmd (data = the event). The first request or
-- event of a session that finds the engine failing or unavailable gives
-- one notice naming :checkhealth jupynvim.
--
-- Config: setup({ web = { enabled, engine, path, chrome, idle_exit,
-- cache_mb, max_fps, network, render_views, sandbox } }) (see init.lua),
-- read at the first use and again after each setup(). JUPYNVIM_WEB=off (0,
-- false, no) turns it off and JUPYNVIM_WEB=<file> runs that helper,
-- JUPYNVIM_WEB_ENGINE overrides engine, JUPYNVIM_CHROME names the first
-- Chrome to try, and JUPYNVIM_WEB_LOG=debug logs more to
-- stdpath("cache")/jupynvim/web.log. A headless Chrome fetched with
-- :JupynvimWeb install is the last Chrome the helper is offered.

local native = require("jupynvim.native")

local M = {}

-- State lives in the Lua registry, so a reload keeps the open views.
local REG = debug.getregistry()
REG.jupynvim_web = REG.jupynvim_web or {
  views = {}, next_view = 0, next_lid = 0, waiting = {}, lid_job = {}, gen = 0, notified = false, on_engine = {},
}
local W = REG.jupynvim_web

-- Listeners of engine events: fn(event), under pcall.
M._on_engine = W.on_engine

local DEFAULTS = {
  enabled = true, engine = "auto", path = nil, chrome = nil, idle_exit = 600,
  cache_mb = 96, max_fps = 30, network = false, render_views = 2, sandbox = true,
}
local ENGINES = { auto = true, webkit = true, chrome = true, fake = true }
local OFF = { off = true, ["0"] = true, ["false"] = true, no = true }
local DEC = { luanil = { object = true } }
local MIB = 1048576

local function noop() end

-- Through jupynvim.log, required on first use (never at require: it makes
-- the cache folder).
local function log(level, msg)
  local ok, L = pcall(require, "jupynvim.log")
  if ok and type(L) == "table" and type(L[level]) == "function" then pcall(L[level], msg) end
end

local function decode(text)
  if type(text) ~= "string" then return nil end
  local ok, v = pcall(vim.json.decode, text, DEC)
  if ok and type(v) == "table" then return v end
  return nil
end

local function call(fn, ...)
  if type(fn) ~= "function" then return end
  local ok, err = xpcall(fn, debug.traceback, ...)
  if not ok then log("error", "jupynvim.web handler: " .. tostring(err)) end
end

local function count(n, one) return ("%d %s%s"):format(n, one, n == 1 and "" or (one == "crash" and "es" or "s")) end

-- The infos whose frame keep() took while their callback ran: their buf
-- stays set when it returns.
local KEPT = setmetatable({}, { __mode = "k" })

-- Run fn(...) while info.buf is lent: once fn returns (or fails) the pump
-- frees the frame, so info.buf is cleared then unless keep() took it.
local function lend(fn, info, ...)
  call(fn, ...)
  if KEPT[info] then
    KEPT[info] = nil
  else
    info.buf = nil
  end
end

-- ── the config ───────────────────────────────────────────────────────────

local function user_cfg()
  local J = package.loaded["jupynvim"]
  if type(J) ~= "table" or type(J.config) ~= "table" then return nil end
  return J.config.web
end

local function env(name)
  local v = os.getenv(name)
  if v == "" then return nil end
  return v
end

local function whole(v, lo, hi, dflt)
  v = tonumber(v)
  if not v or v ~= v or v < lo then return dflt end
  if hi and v > hi then return hi end
  return math.floor(v)
end

-- The config as it is now: resolved once, and again when setup() gave
-- jupynvim a new web table (or after _reset). Fields: disabled (why) or
-- invalid (why), engine, path, source ("env", "setup" or "plugin"),
-- chrome, idle_exit, cache_mb, max_fps, network, render_views, sandbox,
-- log_dir, log, text (jnv_web_config's), gen.
local function resolve()
  local raw = user_cfg()
  if W.memo and W.memo_raw == raw then return W.memo end
  W.gen = W.gen + 1
  local c = { gen = W.gen }
  local t = type(raw) == "table" and raw or {}
  local function get(k)
    local v = t[k]
    if v == nil then return DEFAULTS[k] end
    return v
  end
  local e = env("JUPYNVIM_WEB")
  if e and OFF[e:lower()] then
    c.disabled = "turned off by JUPYNVIM_WEB=" .. e
  elseif not e and raw == false then
    c.disabled = "turned off in setup() (web = false)"
  elseif not e and t.enabled == false then
    c.disabled = "turned off in setup() (web.enabled = false)"
  end
  c.engine = env("JUPYNVIM_WEB_ENGINE") or tostring(get("engine"))
  if not ENGINES[c.engine] then c.invalid = ("engine %q is not auto, webkit or chrome"):format(c.engine) end
  local path = get("path")
  if e and not c.disabled then
    c.path, c.source = native._absolute(e), "env"
  elseif type(path) == "string" and path ~= "" then
    c.path, c.source = native._absolute(path), "setup"
  else
    local root = native._root()
    if root then
      c.path, c.source = root .. "/core/target/release/jupynvim-web", "plugin"
    else
      c.invalid = c.invalid or "the plugin's directory could not be located"
    end
  end
  if c.path and c.path:find("[%z\n]") then c.invalid = "the helper's path has a line break or a NUL in it" end
  local chrome = {}
  local ec = env("JUPYNVIM_CHROME")
  if ec then chrome[#chrome + 1] = native._absolute(ec) end
  local cc = get("chrome")
  if type(cc) == "string" and cc ~= "" then cc = { cc } end
  if type(cc) == "table" then
    for _, p in ipairs(cc) do
      if type(p) == "string" and p ~= "" then chrome[#chrome + 1] = native._absolute(p) end
    end
  end
  -- the headless Chrome :JupynvimWeb install fetched, after the user's own
  local okc, C = pcall(require, "jupynvim.web.chrome")
  local fetched = okc and type(C) == "table" and C.path() or nil
  if fetched then chrome[#chrome + 1] = fetched end
  c.chrome = chrome
  c.idle_exit = whole(get("idle_exit"), 0, nil, DEFAULTS.idle_exit)
  c.cache_mb = tonumber(get("cache_mb")) or DEFAULTS.cache_mb
  if c.cache_mb ~= c.cache_mb or c.cache_mb < 0 then c.cache_mb = DEFAULTS.cache_mb end
  c.max_fps = whole(get("max_fps"), 1, 240, DEFAULTS.max_fps)
  c.network = get("network") == true
  c.render_views = whole(get("render_views"), 1, 8, DEFAULTS.render_views)
  c.sandbox = get("sandbox") ~= false
  c.log_dir = vim.fn.stdpath("cache") .. "/jupynvim"
  c.log = c.log_dir .. "/web.log"
  local hello = {
    want = native._version() or "", engine = c.engine, max_fps = c.max_fps, render_views = c.render_views,
    sandbox = c.sandbox,
  }
  if #chrome > 0 then hello.chrome = chrome end
  if env("JUPYNVIM_WEB_LOG") == "debug" then hello.log = "debug" end
  if c.path and not c.invalid then
    c.text = table.concat({
      "helper=" .. c.path,
      "log=" .. c.log,
      ("cache_bytes=%d"):format(math.floor(c.cache_mb * MIB)),
      ("idle_exit_ms=%d"):format(c.idle_exit * 1000),
      "hello=" .. vim.json.encode(hello),
    }, "\n")
  end
  W.memo, W.memo_raw = c, raw
  return c
end

-- Specs only: read the config and the environment again at the next use,
-- and configure the library again.
function M._reset()
  W.memo, W.memo_raw, W.configured = nil, nil, nil
end

-- The library is configured with c (once per config): the helper's log
-- folder first, since the helper's start opens its log there and a missing
-- folder would make it unavailable.
local function configure(c)
  if W.configured == c.gen then return true end
  if c.invalid then return nil, c.invalid end
  pcall(vim.fn.mkdir, c.log_dir, "p")
  local st, why = native.web_config(c.text)
  if st ~= 0 then
    return nil, "the library refused the web engine's config: " .. tostring(why or st)
  end
  W.configured = c.gen
  return true
end

-- ── the one notice ───────────────────────────────────────────────────────

local NOTICE = {
  unavailable = "jupynvim: the web engine is unavailable; see :checkhealth jupynvim",
  failing = "jupynvim: the web engine keeps crashing; see :checkhealth jupynvim",
}

-- No engine at all (the helper's no_engine reply): where Google builds
-- headless Chrome, the offer to fetch it; elsewhere the packages. Each a
-- line of at most 80 columns, each notice one text that fits the message
-- line from 80 columns on (68 there, with showcmd and ruler); narrower, a
-- notice gives the pointer to :checkhealth (native._one_line).
local OFFER = {
  note = "no web engine; :JupynvimWeb install fetches headless Chrome (checksum verified)",
  notice = "jupynvim: no web engine; :JupynvimWeb install gets headless Chrome",
}
local PACKAGES = {
  note = "no web engine; install chromium or WPE WebKit (see :checkhealth jupynvim)",
  notice = "jupynvim: no web engine; install chromium or WPE WebKit",
}
-- A Chrome the browser sandbox stops (decision 46): the one-line note;
-- the helper's full reason stays in the state, its log and :checkhealth.
local SANDBOX = {
  note = "no web engine; the browser sandbox cannot start; web.sandbox = false skips it",
}
local INSTALLING = "the web engine is being installed"

local function chrome_mod()
  local ok, C = pcall(require, "jupynvim.web.chrome")
  return ok and type(C) == "table" and C or nil
end

-- For a state whose hello is the helper's no_engine reply: the note and
-- the notice, or nil. A Chrome that ended at start for the browser
-- sandbox's reason (the helper's reason carries the web.sandbox = false
-- hint) gives the one-line sandbox note: Chrome's own words run to some
-- hundred characters, and the full reason is in the helper's log, the
-- state and :checkhealth. A headless Chrome fetched already is not
-- offered again (the generic texts point at :checkhealth).
local function no_engine_texts(t)
  if type(t) ~= "table" or type(t.hello) ~= "table" or t.hello.code ~= "no_engine" then return nil end
  for _, r in ipairs(type(t.hello.reasons) == "table" and t.hello.reasons or {}) do
    if type(r) == "table" and r.engine == "chrome" and type(r.why) == "string"
        and r.why:find("web.sandbox = false", 1, true) then
      return SANDBOX.note, NOTICE.unavailable
    end
  end
  local C = chrome_mod()
  if C and C.platform() then
    if C.path() then return nil end
    return OFFER.note, OFFER.notice
  end
  return PACKAGES.note, PACKAGES.notice
end

-- Once per session, the first time a request fails with failing or
-- unavailable or such an engine event comes: one line that fits 80
-- columns; the reason goes to the log, :checkhealth gives it in full. A
-- request's code failing also stands for an engine that is unavailable
-- (the library fails it the same way), so the state tells which; an
-- event's state is exact.
local function notice(code, why, exact)
  if code ~= "failing" and code ~= "unavailable" then return end
  if W.notified then return end
  W.notified = true
  local what = code
  if code == "failing" and not exact and native.load_state() == "ok" then
    local t = decode(native.web_state())
    if t and t.state == "unavailable" then what = "unavailable" end
  end
  log("warn", ("jupynvim: the web engine is %s: %s"):format(what, tostring(why)))
  local msg, short = NOTICE[what], "jupynvim: see :checkhealth jupynvim"
  if what == "unavailable" and native.load_state() == "ok" then
    local _, n = no_engine_texts(decode(native.web_state()))
    if n then msg = n end
  end
  vim.schedule(function()
    vim.notify(native._one_line(msg, short), vim.log.levels.WARN)
  end)
end

-- ── requests ─────────────────────────────────────────────────────────────

-- native's callback around on_done(ok, info, err): the reply decoded, with
-- the frame the pump fetched as info.buf (lent); an error decoded.
local function wrap(on_done)
  return function(ok, text, third)
    if ok then
      local info = decode(text) or {}
      info.buf = third
      lend(on_done, info, true, info, nil)
    else
      local err = decode(text) or { code = "error", error = tostring(text) }
      notice(err.code, err.error)
      call(on_done, false, nil, err)
    end
  end
end

local function send_now(c, op, view, flags, head, body, on_done)
  local ok, why = configure(c)
  if not ok then return nil, why end
  return native.web_send(op, view, flags, head, body, wrap(on_done))
end

local function lib_reason()
  local st = native.status()
  return "libjupynvim " .. tostring(st.reason or st.state)
end

-- ── the helper's install on first use ────────────────────────────────────

-- One notice of the helper's install, as the library's install says its
-- own: one line that fits the message line (`forms`: its shorter forms,
-- widest first, each whole), so it never stops at a hit-enter prompt, the
-- whole line in :messages and `full` in the log. Through the notice of the
-- plugin's main module when it is loaded; without it the first form that
-- fits is said and `full` logged here.
local function tell(line, forms, full)
  local J = package.loaded["jupynvim"]
  if type(J) == "table" and type(J._notice) == "function"
      and pcall(J._notice, vim.log.levels.WARN, line, forms, full) then
    return
  end
  log("warn", full)
  local short = forms[#forms]
  for i = #forms, 1, -1 do
    if vim.fn.strdisplaywidth(forms[i]) <= vim.v.echospace then short = forms[i] end
  end
  vim.notify(native._one_line(line, short), vim.log.levels.WARN)
end

-- The background install ended. A download refused on its signature, or a
-- release base the installer must not download from, is a security matter
-- the user has to see: one notice, in the words the library's install uses
-- for its own. A machine that cannot check signatures at all downloaded
-- nothing: its line names the two ways on, and the installer keeps the
-- verdict with the ssh-keygen and release keys it was found with, so it is
-- said once and not at every first use. Any other failure (not published,
-- offline, does not run here) stays in the log. The next request
-- configures the library again, so it starts the helper now there.
local function install_done(ok, msg)
  W.web_install = ok and "done" or "failed"
  local text = tostring(msg)
  log(ok and "info" or "warn", "jupynvim-web background install: " .. text)
  if not ok then
    local sig = text:match("jnv%-web fail signature: ([^\n]*)")
    local base = text:find("jnv%-web fail JUPYNVIM_RELEASE_BASE must start with ")
    if sig or base then
      local line, forms
      local full = "jupynvim-web background install refused the download: " .. text
      if base then
        line, forms = "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file://",
          { "jupynvim: bad JUPYNVIM_RELEASE_BASE" }
      elseif sig:find("^cannot be checked here, ") then
        line, forms = "jupynvim: jupynvim-web not checked here; build it or disable web",
          { "jupynvim: jupynvim-web not checked here", "jupynvim: jupynvim-web not checked" }
        full = ("jupynvim-web was not downloaded: its signature cannot be checked on this machine (%s). "
          .. "Build it with cargo build --release -p jupynvim-web in %s/core, or turn the web engine off with "
          .. "web = { enabled = false } in setup(). A changed ssh-keygen or keys/allowed_signers is checked again "
          .. "at once. The install said: %s"):format(sig:gsub("^cannot be checked here, ", ""), tostring(native._root()), text)
      else
        -- by the reasons install.lua _verify_download gives
        if sig:find("^%S+%.sig from %S+ could not be downloaded %(") then
          line = "jupynvim: jupynvim-web download refused: could not be checked"
        elseif sig:find("^%S+ publishes no signature for %S+$") then
          line = "jupynvim: jupynvim-web download refused: no signature"
        else
          line = "jupynvim: jupynvim-web download refused: bad signature"
        end
        forms = { "jupynvim: jupynvim-web download refused", "jupynvim: jupynvim-web refused" }
      end
      tell(line, forms, full)
    end
  end
  W.memo, W.configured = nil, nil
end

-- Whether requests wait for the helper's install: true while it runs.
-- Once per config, and only for the plugin's own place, a missing helper
-- starts it (once a session, unless auto_install is off): the library
-- never tries to start a file that is not there meanwhile. A tree cargo
-- builds, one the installer cannot write, a release that did not publish
-- the helper or whose helper did not run here, or a machine that could not
-- check its signature (while its ssh-keygen and release keys stay the ones
-- that could not) is left alone (the library then says the helper is
-- missing, and :checkhealth how to fix it).
local function installing(c)
  if W.web_install == "running" then return true end
  if W.install_gen == c.gen then return false end
  W.install_gen = c.gen
  if W.web_install_tried or c.source ~= "plugin" or c.invalid or not c.path then return false end
  local J = package.loaded["jupynvim"]
  if type(J) == "table" and type(J.config) == "table" and J.config.auto_install == false then return false end
  if vim.uv.fs_stat(c.path) then return false end
  W.web_install_tried = true
  local ok, started = pcall(function()
    local Install = require("jupynvim.backend.install")
    local root = native._root()
    local t = root and Install._web_target()
    if not t then return false end
    local need, why = Install.web_needs_install(root, native._version())
    if not need then
      log("debug", "jupynvim-web background install skipped: " .. tostring(why))
      return false
    end
    local tag = Install._detect_tag(root)
    local bad = tag and Install.known_bad(tag, "web-" .. t.target, root)
    if bad then
      log("debug", "jupynvim-web background install skipped: " .. tostring(bad))
      return false
    end
    return Install.run_web_background(root, install_done)
  end)
  if ok and started then
    W.web_install = "running"
    log("info", "jupynvim-web is missing at " .. c.path .. "; installing it in the background")
    return true
  end
  if not ok then log("warn", "jupynvim-web background install: " .. tostring(started)) end
  return false
end

-- A request made while the helper is being installed: its id (a negative
-- one of this module's), and its callback fails `failing` on a later tick.
local function fail_installing(on_done)
  W.doomed = W.doomed or {}
  W.next_lid = W.next_lid - 1
  local lid = W.next_lid
  W.doomed[lid] = on_done
  vim.schedule(function()
    local cb = W.doomed[lid]
    W.doomed[lid] = nil
    if cb then call(cb, false, nil, { code = "failing", error = INSTALLING }) end
  end)
  return lid
end

-- The library finished its first open: send what waited, in order.
local function flush_waiting(ok)
  local list = W.waiting
  W.waiting, W.hooked = {}, false
  for _, r in ipairs(list) do
    if not r.cancelled then
      local id, why
      if ok then
        local c = resolve()
        if c.disabled then
          why = "disabled"
        else
          id, why = send_now(c, r.op, r.view, r.flags, r.head, r.body, r.on_done)
        end
      else
        -- the loader gives its own notice (none when it was turned off)
        why = lib_reason()
      end
      if id then
        W.lid_job[r.lid] = id
      else
        local okc, err = pcall(r.on_done, false, nil, { code = ok and "error" or "unavailable", error = tostring(why) })
        if not okc then log("error", "jupynvim.web callback: " .. tostring(err)) end
      end
    end
  end
end

-- Send a request, or keep it until the library's first open is done (then
-- the id is a negative one of this module's). on_done(ok, info, err).
local function send(op, view, flags, head, body, on_done)
  local c = resolve()
  if c.disabled then return nil, "disabled" end
  if installing(c) then return fail_installing(on_done) end
  local ls = native.load_state()
  if ls == "ok" then return send_now(c, op, view, flags, head, body, on_done) end
  if ls ~= "unloaded" then
    -- the loader gives its own notice (none when it was turned off)
    return nil, "unavailable: " .. lib_reason()
  end
  W.next_lid = W.next_lid - 1
  local lid = W.next_lid
  W.waiting[#W.waiting + 1] = {
    lid = lid, op = op, view = view, flags = flags, head = head, body = body,
    on_done = function(...)
      W.lid_job[lid] = nil
      return on_done(...)
    end,
  }
  if not W.hooked then
    W.hooked = true
    native.when_ready(flush_waiting)
  end
  return lid
end

-- A JSON number; a JSON string.
local function jnum(v, what)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    error(("jupynvim.web: %s must be a finite number, not %s"):format(what, tostring(v)), 0)
  end
  if v == math.floor(v) and v > -2 ^ 53 and v < 2 ^ 53 then return ("%d"):format(v) end
  return ("%.17g"):format(v)
end
local function jstr(v) return vim.json.encode(tostring(v)) end

-- A render or view head, keys in one order and defaults left out, so the
-- same request is the same bytes (the cache key) and the head stays short.
local function head_of(opts, live, c)
  if type(opts) ~= "table" then error("jupynvim.web: opts must be a table", 0) end
  if opts.width == nil then error("jupynvim.web: opts.width (CSS pixels) is required", 0) end
  local p = { '{"width":', jnum(opts.width, "width") }
  local n = 2
  if opts.scale ~= nil and opts.scale ~= 1 then n = n + 1; p[n] = ',"scale":' .. jnum(opts.scale, "scale") end
  if opts.height ~= nil then n = n + 1; p[n] = ',"height":' .. jnum(opts.height, "height") end
  if opts.background ~= nil then n = n + 1; p[n] = ',"background":' .. jstr(opts.background) end
  if opts.base_url ~= nil then n = n + 1; p[n] = ',"base_url":' .. jstr(opts.base_url) end
  local net = opts.network
  if live then
    -- a live view may use the network unless told not to
    if net == false then n = n + 1; p[n] = ',"network":false' end
  else
    if net == nil then net = c.network end
    if net then n = n + 1; p[n] = ',"network":true' end
  end
  if opts.javascript == false then n = n + 1; p[n] = ',"javascript":false' end
  if opts.measure ~= nil and opts.measure ~= "document" then n = n + 1; p[n] = ',"measure":' .. jstr(opts.measure) end
  if opts.clip ~= nil and opts.clip ~= "content" then n = n + 1; p[n] = ',"clip":' .. jstr(opts.clip) end
  if opts.timeout ~= nil and opts.timeout ~= 10000 then n = n + 1; p[n] = ',"timeout_ms":' .. jnum(opts.timeout, "timeout") end
  if opts.priority ~= nil and opts.priority ~= "normal" then n = n + 1; p[n] = ',"priority":' .. jstr(opts.priority) end
  if live and opts.max_fps ~= nil then n = n + 1; p[n] = ',"max_fps":' .. jnum(opts.max_fps, "max_fps") end
  if opts.content ~= nil and opts.content ~= "html" then n = n + 1; p[n] = ',"content":' .. jstr(opts.content) end
  if opts.format ~= nil and opts.format ~= "rgba" then n = n + 1; p[n] = ',"format":' .. jstr(opts.format) end
  n = n + 1
  p[n] = "}"
  return table.concat(p)
end

function M.render(html, opts, cb)
  if type(html) ~= "string" then error("jupynvim.web.render: html must be a string", 2) end
  local c = resolve()
  if c.disabled then return nil, "disabled" end
  local head = head_of(opts, false, c)
  local flags = opts.cache == false and 0 or native.WEB.CACHE
  return send(native.WEB.RENDER, 0, flags, head, html, cb or noop)
end

-- A pixel size: a whole number, 1 or more.
local function px_side(v, what)
  if type(v) ~= "number" or v ~= v or v < 1 or v ~= math.floor(v) or v >= 2 ^ 31 then
    error(("jupynvim.web.render_svg: %s must be a whole number of pixels, 1 or more, not %s"):format(what, tostring(v)), 3)
  end
end

function M.render_svg(svg, width_px, height_px, cb)
  if type(svg) ~= "string" then error("jupynvim.web.render_svg: svg must be a string", 2) end
  px_side(width_px, "width_px")
  px_side(height_px, "height_px")
  if type(cb) ~= "function" then error("jupynvim.web.render_svg: cb must be a function", 2) end
  local opts = { width = width_px, height = height_px, content = "svg", format = "png", network = false, priority = "visible" }
  local id, why = M.render(svg, opts, function(ok, info, err)
    local meta
    if type(info) == "table" then
      meta = {}
      for k, v in pairs(info) do
        if k ~= "buf" then meta[k] = v end
      end
    end
    if ok and info.format == "png" and info.width == width_px and info.height == height_px and info.buf ~= nil then
      cb(require("ffi").string(info.buf.ptr, tonumber(info.buf.len)), nil, meta)
    elseif ok then
      cb(nil, ("the PNG is %s x %s, not %d x %d"):format(tostring(info.width), tostring(info.height), width_px, height_px), meta)
    else
      cb(nil, type(err) == "table" and err.error or tostring(err), meta or err)
    end
  end)
  if id == nil then
    vim.schedule(function() cb(nil, why) end)
    return nil, why
  end
  return id
end

function M.frame(id)
  if native.load_state() ~= "ok" or type(id) ~= "number" then return nil end
  return (native.web_frame(id))
end

-- Inside the callback or handler that got info: its frame, kept past the
-- return (info.buf stays set), the caller's to release. nil when info has
-- no frame or its callback already returned.
function M.keep(info)
  if type(info) ~= "table" or info.buf == nil then return nil end
  local b = native.keep(info.buf)
  if b ~= nil then KEPT[info] = true end
  return b
end

-- Free a buffer of keep() or frame(); nil is ignored.
function M.release(buf)
  if buf == nil then return end
  native.free(buf)
end

function M.cancel(id)
  if type(id) ~= "number" then return false end
  if id < 0 then
    local job = W.lid_job[id]
    if job then return native.cancel(job) == true end
    local doomed = W.doomed and W.doomed[id]
    if doomed then
      W.doomed[id] = nil
      call(doomed, false, nil, { code = "cancelled", error = "cancelled" })
      return true
    end
    for _, r in ipairs(W.waiting) do
      if r.lid == id and not r.cancelled then
        r.cancelled = true
        local ok, err = pcall(r.on_done, false, nil, { code = "cancelled", error = "cancelled" })
        if not ok then log("error", "jupynvim.web callback: " .. tostring(err)) end
        return true
      end
    end
    return false
  end
  if native.load_state() ~= "ok" then return false end
  return native.cancel(id) == true
end

-- ── live views ───────────────────────────────────────────────────────────

local View = {}
View.__index = View

-- What was queued for the open fails: code lost.
function View:_fail_queue(reason)
  local q = self._queue
  self._queue = {}
  for _, it in ipairs(q) do
    call(it.on_done, false, nil, { code = "lost", error = "the view was lost: " .. tostring(reason) })
  end
end

-- Lost: its helper stopped or died, or its open failed. It refuses calls
-- from now on, and what was queued fails.
function View:_lose(reason, quiet)
  if self._st == "lost" then return end
  self._st = "lost"
  self.lost_reason = reason
  if W.views[self.id] == self then W.views[self.id] = nil end
  self:_fail_queue(reason)
  if not quiet then call(self.handlers.on_lost, reason) end
end

function View:_flush()
  local q = self._queue
  self._queue = {}
  for _, it in ipairs(q) do
    local id, why = send(it.op, self.id, 0, it.head, it.body, it.on_done)
    if not id then call(it.on_done, false, nil, { code = "error", error = tostring(why) }) end
  end
end

-- The callback of a request whose caller gave none: a failure is logged.
local function logged(what)
  return function(ok, _, err)
    if not ok then log("debug", ("jupynvim.web view %s: %s"):format(what, vim.inspect(err))) end
  end
end

-- A request on this view: its id; true when it waits for the open; nil
-- and why ("lost", "closed", ...) when refused.
function View:_call(op, head, body, on_done)
  if self._st == "lost" then return nil, "lost" end
  if self._st == "closed" then return nil, "closed" end
  on_done = on_done or noop
  if self._st == "opening" then
    self._queue[#self._queue + 1] = { op = op, head = head, body = body, on_done = on_done }
    return true
  end
  return send(op, self.id, 0, head, body, on_done)
end

function View:load(html, opts, cb)
  if type(html) ~= "string" then error("jupynvim.web view:load: html must be a string", 2) end
  return self:_call(native.WEB.VIEW_LOAD, head_of(opts, true, resolve()), html, cb)
end

-- w, h: CSS pixels, any positive numbers, whole or not: the reply's frame
-- is round(w x scale) by round(h x scale) pixels and the page is laid out
-- at the whole CSS pixel at or above each.
function View:resize(w, h, scale, cb)
  local head = '{"width":' .. jnum(w, "width") .. ',"height":' .. jnum(h, "height")
    .. (scale ~= nil and (',"scale":' .. jnum(scale, "scale")) or "") .. "}"
  return self:_call(native.WEB.VIEW_RESIZE, head, "", cb)
end

-- ev: { type = "click"|"mousedown"|"mouseup"|"mousemove"|"wheel"|
-- "keydown"|"keyup"|"text"|"focus"|"blur", x, y (CSS pixels from the
-- view's top left), button, buttons, clicks, mods = { "shift", "ctrl",
-- "alt", "meta" }, dx, dy, key, code, text }. A mousemove with no button
-- held is the pointer moving over the page (its hover follows it); one
-- outside the view is the pointer leaving it (mouseout, the hover ends), as
-- when the pointer leaves a browser's window. cb(ok, info, err) is optional
-- (a refused event is logged otherwise), as for post and visible.
--
-- The focus: at most one live view of the helper has it, and a new view
-- has not. "focus", or a "mousedown", "click", "keydown", "keyup" or
-- "text", gives it to this view first (its page sees its window's focus
-- before the event) and takes it from the view that had it; "blur" takes it
-- away (send it when the user goes elsewhere: the page's window and its
-- focused element are blurred, document.hasFocus() is false and a list the
-- page drew closes). A move, a wheel, a "mouseup", a load, a resize or a
-- visibility change moves no focus. "focus" and "blur" take no other field.
function View:input(ev, cb)
  if type(ev) ~= "table" then error("jupynvim.web view:input: ev must be a table", 2) end
  return self:_call(native.WEB.VIEW_INPUT, '{"event":' .. vim.json.encode(ev) .. "}", "", cb or logged("input"))
end

-- value: any JSON value, at most 4 MiB of it; the page's
-- jupynvim.onmessage gets it.
function View:post(value, cb)
  return self:_call(native.WEB.VIEW_POST, "{}", vim.json.encode(value), cb or logged("post"))
end

-- cb(ok, value, err): what the script evaluated to (a promise is awaited).
function View:eval(js, cb)
  if type(js) ~= "string" then error("jupynvim.web view:eval: js must be a string", 2) end
  cb = cb or noop
  return self:_call(native.WEB.VIEW_EVAL, "{}", js, function(ok, info, err)
    cb(ok, ok and info.value or nil, err)
  end)
end

-- clip: { x, y, w, h } in CSS pixels, inside the view, any numbers: the
-- frame is round(w x scale) by round(h x scale) pixels. cb(ok, info, err).
function View:capture(clip, cb)
  if type(clip) ~= "table" then error("jupynvim.web view:capture: clip must be { x, y, w, h }", 2) end
  local head = '{"clip":[' .. jnum(clip[1], "x") .. "," .. jnum(clip[2], "y") .. "," .. jnum(clip[3], "w") .. ","
    .. jnum(clip[4], "h") .. "]}"
  return self:_call(native.WEB.VIEW_CAPTURE, head, "", cb)
end

-- A hidden view sends no frames (its changes wait until it shows again).
function View:visible(on, cb)
  return self:_call(native.WEB.VIEW_VISIBLE, on and '{"visible":true}' or '{"visible":false}', "", cb or logged("visible"))
end

function View:close()
  if self._st == "lost" or self._st == "closed" then return nil, self._st end
  local r, why = self:_call(native.WEB.VIEW_CLOSE, "{}", "", noop)
  self._st = "closed"
  if W.views[self.id] == self then W.views[self.id] = nil end
  return r, why
end

function M.open(html, opts, handlers)
  if type(html) ~= "string" then error("jupynvim.web.open: html must be a string", 2) end
  local c = resolve()
  if c.disabled then return nil, "disabled" end
  local head = head_of(opts, true, c)
  handlers = handlers or {}
  W.next_view = W.next_view + 1
  local v = setmetatable({ id = W.next_view, handlers = handlers, _queue = {}, _st = "opening" }, View)
  W.views[v.id] = v
  if opts.visible == false then
    v._queue[1] = { op = native.WEB.VIEW_VISIBLE, head = '{"visible":false}', body = "", on_done = noop }
  end
  local id, why = send(native.WEB.VIEW_OPEN, v.id, 0, head, html, function(ok, info, err)
    if ok then
      if v._st == "opening" then v._st = "open" end
      call(handlers.on_open, true, info)
      v:_flush()
    else
      local why = err and err.error or "the view did not open"
      if v._st == "closed" then
        -- closed while it opened: what was queued still gets its answer
        v:_fail_queue(why)
      else
        v:_lose(why, true)
      end
      call(handlers.on_open, false, nil, err)
    end
  end)
  if not id then
    W.views[v.id] = nil
    return nil, why
  end
  v.open_id = id
  return v
end

-- ── events ───────────────────────────────────────────────────────────────

local function on_event(_, text, frame)
  local ev = decode(text)
  if not ev then return end
  local kind = ev.event
  if kind == "engine" then
    W.last_engine = ev
    if ev.state == "failing" or ev.state == "unavailable" then notice(ev.state, ev.reason, true) end
    for _, fn in ipairs(W.on_engine) do call(fn, ev) end
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "JupynvimWebEngine", data = ev, modeline = false })
    return
  end
  local v = ev.view and W.views[ev.view]
  if not v then return end
  if kind == "frame" then
    -- nil: a newer frame of the view replaced it; that frame's event follows.
    -- With no on_frame the pump frees the frame as soon as this returns.
    local fn = v.handlers.on_frame
    if frame == nil or type(fn) ~= "function" then return end
    ev.buf = frame
    lend(fn, ev, ev)
  elseif kind == "message" then
    call(v.handlers.on_message, ev.data)
  elseif kind == "view_lost" then
    v:_lose(ev.reason)
  end
end
native.on_event(native.KIND.WEB_EVENT, on_event)

-- ── state ────────────────────────────────────────────────────────────────

local function config_summary(c)
  return {
    enabled = not c.disabled, disabled = c.disabled, invalid = c.invalid, engine = c.engine, path = c.path,
    source = c.source, chrome = c.chrome, idle_exit = c.idle_exit, cache_mb = c.cache_mb, max_fps = c.max_fps,
    network = c.network, render_views = c.render_views, sandbox = c.sandbox, log = c.log,
  }
end

-- The library's web state (state, reason, pid, hello, starts, crashes,
-- inflight, queued, views, cache_bytes, cache_budget, cache_entries,
-- frames, dropped_events, late_reads, deferred, kept, held, log) with config, the
-- config's summary. Loads
-- nothing and starts nothing: before the library's first open the state is
-- "unloaded", and "disabled" while turned off with no helper running.
function M.state()
  local c = resolve()
  local ls = native.load_state()
  local t = ls == "ok" and decode(native.web_state()) or nil
  if not t then
    t = { state = ls == "unloaded" and "unloaded" or "unavailable", starts = 0, crashes = 0, views = 0 }
    if ls ~= "unloaded" then t.reason = lib_reason() end
  end
  if c.disabled and t.state ~= "running" and t.state ~= "starting" then t.state = "disabled" end
  t.config = config_summary(c)
  return t
end

-- False when turned off, misconfigured, the library is unavailable or the
-- engine is. Loads the library (as native.available does), never the
-- helper.
function M.available()
  local c = resolve()
  if c.disabled or c.invalid then return false end
  if not native.available() then return false end
  local t = decode(native.web_state())
  return not (t and t.state == "unavailable")
end

-- nil, or one line a consumer shows in place of its output.
function M.note()
  local c = resolve()
  if c.disabled then return "web engine turned off" end
  if c.invalid then return "web engine misconfigured; see :checkhealth jupynvim" end
  if W.web_install == "running" then return INSTALLING end
  local ls = native.load_state()
  if ls == "unloaded" then return nil end
  if ls ~= "ok" then return "web engine needs libjupynvim; see :checkhealth jupynvim" end
  local t = decode(native.web_state())
  if not t then return nil end
  if t.state == "unavailable" then
    return (no_engine_texts(t)) or "web engine unavailable; see :checkhealth jupynvim"
  end
  if t.state == "failing" then return "web engine keeps crashing; see :checkhealth jupynvim" end
  return nil
end

-- The state in one line that fits the message line (:JupynvimWeb status).
function M.status_line()
  local t = M.state()
  local c = t.config
  local head, more = "jupynvim web: " .. tostring(t.state), {}
  if c.disabled then
    head = "jupynvim web: " .. c.disabled
  elseif W.web_install == "running" and t.state ~= "running" then
    head = "jupynvim web: its helper (jupynvim-web) is being installed"
  elseif t.state == "running" then
    local eng = type(t.hello) == "table" and t.hello.engine or "?"
    head = ("jupynvim web: running (%s, pid %s)"):format(tostring(eng), tostring(t.pid))
    more = {
      count(tonumber(t.views) or 0, "view"),
      ("cache %.1f/%g MiB"):format((tonumber(t.cache_bytes) or 0) / MIB, (tonumber(t.cache_budget) or 0) / MIB),
      count(tonumber(t.starts) or 0, "start"), count(tonumber(t.crashes) or 0, "crash"),
    }
  elseif t.state == "unavailable" or t.state == "failing" then
    -- the reason is long (a path, the helper's answer): :checkhealth has it
    local what = t.state
    if type(t.hello) == "table" and t.hello.code == "no_engine" then what = "no web engine here" end
    if t.state == "failing" then what = "crashing, restarts paused" end
    head = ("jupynvim web: %s; see :checkhealth jupynvim"):format(what)
  elseif t.state == "unloaded" or t.state == "unconfigured" or t.state == "stopped" then
    head = "jupynvim web: " .. (t.state == "stopped" and "stopped" or "not started") .. ", starts on the next render"
    more = { count(tonumber(t.starts) or 0, "start"), count(tonumber(t.crashes) or 0, "crash") }
  elseif t.reason then
    head = head .. ": " .. tostring(t.reason)
  end
  local ok, room = pcall(function() return vim.v.echospace end)
  room = ok and tonumber(room) or 80
  local line = head
  for _, m in ipairs(more) do
    if #line + 2 + #m > room then break end
    line = line .. ", " .. m
  end
  return native._one_line(line)
end

function M.stop()
  if native.load_state() ~= "ok" then return false end
  return native.web_stop() == 0
end

-- install.lua: a helper installed in this session (:JupynvimInstall, a
-- build hook) is used from the next request on.
function M._helper_installed()
  W.memo, W.configured = nil, nil
end

-- What the installs of this session are doing: helper (nil, "running",
-- "done" or "failed"), chrome (nil or "running") and chrome_error (why the
-- last :JupynvimWeb install failed).
function M.install_state()
  return { helper = W.web_install, chrome = W.chrome_install, chrome_error = W.chrome_error }
end

-- :JupynvimWeb install: the pinned headless Chrome (web/chrome.lua), in
-- the background, with a notice when it starts (its version and size, and
-- that its SHA-256 is checked first) and one with the outcome, which says
-- whether the build started here: the install starts it once with
-- web.sandbox's setting, and where the browser sandbox cannot start (Ubuntu
-- 23.10 on, with its default user namespace restriction) it is kept and the
-- outcome says so. Once it is installed the helper is offered it from its
-- next start. Returns whether a fetch started.
function M.install_chrome()
  local C = chrome_mod()
  local INFO, WARN = vim.log.levels.INFO, vim.log.levels.WARN
  if not C then
    vim.notify("jupynvim: the headless Chrome installer did not load; see :checkhealth jupynvim", WARN)
    return false
  end
  local plat = C.platform()
  if not plat then
    local u = C._uname() or {}
    vim.notify(native._one_line(("jupynvim: Google builds no headless Chrome for %s %s; install chromium or WPE WebKit")
      :format(tostring(u.sysname), tostring(u.machine)), PACKAGES.notice), WARN)
    return false
  end
  local v = C.version()
  if W.chrome_install == "running" then
    vim.notify(("jupynvim: headless Chrome %s is being fetched already"):format(v), INFO)
    return false
  end
  if C.path() then
    vim.notify(("jupynvim: headless Chrome %s is installed already"):format(v), INFO)
    return false
  end
  vim.notify(native._one_line(("jupynvim: fetching headless Chrome %s (%d MB); SHA-256 checked first")
    :format(v, C.size_mb(plat) or 0), "jupynvim: fetching headless Chrome " .. v), INFO)
  W.chrome_install = "running"
  local started, why = C.install({ sandbox = resolve().sandbox }, function(ok, what, output, start)
    W.chrome_install = nil
    log(ok and "info" or "warn", "headless Chrome install: " .. tostring(output))
    if ok then
      W.chrome_error = nil
      W.memo, W.configured = nil, nil
      log("info", "headless Chrome " .. v .. " installed at " .. tostring(what))
      if type(start) == "table" then
        log("warn", "headless Chrome " .. v .. " did not start here: " .. tostring(start.words))
      end
      if type(start) == "table" and start.sandbox then
        vim.notify(native._one_line(("jupynvim: headless Chrome %s installed; its sandbox cannot start here: "
          .. "web.sandbox = false renders without it"):format(v),
          "jupynvim: headless Chrome installed; its sandbox cannot start here"), WARN)
      elseif type(start) == "table" then
        vim.notify(native._one_line(("jupynvim: headless Chrome %s installed; it did not start here: %s")
          :format(v, tostring(start.words)),
          "jupynvim: headless Chrome installed; it did not start here"), WARN)
      else
        vim.notify(native._one_line(("jupynvim: headless Chrome %s installed; the web engine can use it"):format(v),
          ("jupynvim: headless Chrome %s installed"):format(v)), INFO)
      end
    else
      W.chrome_error = tostring(what)
      log("warn", "headless Chrome not installed: " .. tostring(what))
      vim.notify(native._one_line("jupynvim: headless Chrome not installed: " .. tostring(what),
        "jupynvim: headless Chrome not installed; see :checkhealth jupynvim"), WARN)
    end
  end)
  if not started then
    W.chrome_install = nil
    W.chrome_error = "the fetch could not start: " .. tostring(why)
    vim.notify(native._one_line("jupynvim: headless Chrome not installed: " .. W.chrome_error,
      "jupynvim: headless Chrome not installed; see :checkhealth jupynvim"), WARN)
    return false
  end
  return true
end

return M
