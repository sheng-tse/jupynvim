-- :checkhealth jupynvim
local M = {}

local WITHOUT = "; the editor works without it, with PNG images only"

-- The in-process library. Checking it loads it, as its first use would,
-- with the first open away from this Neovim first (macOS): this is what the
-- loader's notice says to run, often in a fresh session, so a library that
-- kills the process that loads it, or whose load never returns, is
-- reported here and never loaded into the editor. It never asks for an
-- install. The advice is the loader's own (status().fix), the same text its
-- one notice gives: for a file JUPYNVIM_NATIVE or native.path named, the
-- setting; for the plugin's own place, the install or the rebuild.
function M._library(h, J, Install)
  h.start("jupynvim: in-process library (libjupynvim)")
  local okn, N = pcall(require, "jupynvim.native")
  if not okn then
    h.warn("libjupynvim: the loader failed: " .. tostring(N) .. WITHOUT)
    return
  end
  N._load_waiting()
  local st = N.status()
  if st.state == "ok" then
    local n = tonumber(st.workers) or 0
    h.ok(("libjupynvim v%s (ABI %s) at %s, %d worker thread%s"):format(
      tostring(st.version), tostring(st.abi), tostring(st.path), n, n == 1 and "" or "s"))
  elseif st.state == "missing" and not st.path then
    h.warn("libjupynvim " .. tostring(st.reason) .. WITHOUT)
  elseif st.state == "missing" then
    local msg = "libjupynvim is not installed at " .. st.path .. WITHOUT
    if st.source ~= "plugin" or Install._lib_target() then
      h.warn(msg, { st.fix })
    else
      h.info("no libjupynvim prebuilt is made for this platform; cargo build --release in core/ builds it" .. WITHOUT)
    end
  elseif st.state == "disabled" then
    h.info("libjupynvim is " .. tostring(st.reason))
  elseif st.state == "unsupported" then
    h.info("libjupynvim " .. tostring(st.reason) .. WITHOUT)
  elseif st.state == "mismatch" or st.state == "error" then
    h.warn("libjupynvim " .. tostring(st.reason), { st.fix })
  elseif st.state == "unloaded" then
    h.info("libjupynvim is still being opened for the first time; run :checkhealth jupynvim again")
  else
    h.info(("libjupynvim is %s%s"):format(tostring(st.state), st.reason and (": " .. st.reason) or ""))
  end
end

-- The palette (lua/jupynvim/palette.lua): the tokens derived from the
-- colorscheme in use, with what is known right now, and the canvas the terminal
-- must tell. Its own section, after the library's. It derives synchronously
-- from the highlight groups and the terminal's last answer, makes no
-- notice, loads nothing that is not loaded, and changes nothing the editor
-- draws.
function M._palette(h)
  h.start("jupynvim: palette")
  local WITHOUT = "palette: needs libjupynvim; without it everything keeps today's colors"
  -- only a library that is up: the loader's own open of it was reported above
  local okn, N = pcall(require, "jupynvim.native")
  local state = okn and N.status().state or nil
  if state ~= "ok" then
    if state == "unloaded" then
      -- the library section above says the same: it is not an absent library
      h.info("palette: libjupynvim is still being opened for the first time; run :checkhealth jupynvim again")
    else
      h.info(WITHOUT)
    end
    return
  end
  local okp, P = pcall(require, "jupynvim.palette")
  if not okp then
    h.warn("palette: the module failed to load: " .. tostring(P))
    return
  end
  local r, err = P._derive_now_for_health()
  if not r then
    -- the library is up: it is the derivation that failed
    h.info("palette: could not be derived (" .. tostring(err) .. "); everything keeps today's colors")
    return
  end
  local info, tokens = r.info, r.tokens
  local name = info.colors_name or "no colorscheme"
  h.ok(("palette: %d tokens from %s (background %s), theme %s"):format(#P.TOKENS, name, tostring(info.kind),
    tostring(info.theme_id)))
  local canvas = tokens.canvas
  if info.canvas_source == "Normal.bg" then
    h.ok(("canvas %s from Normal.bg"):format(canvas))
  elseif info.canvas_source == "terminal" then
    h.ok(("canvas %s from the terminal (OSC 11)"):format(canvas))
  elseif info.canvas_source == "override" then
    h.info(("canvas %s set in setup()"):format(canvas))
  else
    h.warn(("canvas %s is a guess: %s"):format(canvas, tostring(r.guess)),
      { "Set palette = { canvas = \"#rrggbb\" } in setup() to your terminal's background" })
  end
  if info.port then
    h.info(("known VS Code port: %s (%s)"):format(info.port_label, info.port_source))
  else
    h.info(("no known VS Code port for %s: Neovim groups and VS Code's formulas"):format(
      info.colors_name or "an unnamed colorscheme"))
  end
  if #r.overrides > 0 then h.info("overrides: " .. table.concat(r.overrides, ", ")) end
  for _, what in ipairs(r.ignored) do h.warn("palette: ignored " .. what) end
end

-- The colors of ANSI escape codes in outputs (lua/jupynvim/notebook/ansi.lua):
-- where each of the 16 terminal colors comes from right now. Its own section,
-- after the palette's. It reads what is known and asks the terminal nothing.
function M._ansi(h)
  h.start("jupynvim: output colors")
  local oka, A = pcall(require, "jupynvim.notebook.ansi")
  if not oka then
    h.warn("output colors: the module failed to load: " .. tostring(A))
    return
  end
  local count = { terminal = 0, terminal_color = 0, default = 0, user = 0 }
  local sources = A.info().sources
  for n = 0, 15 do
    local src = sources[n]
    count[src] = (count[src] or 0) + 1
  end
  h.info(("ANSI colors in outputs: %d from the terminal, %d from the colorscheme's terminal colors, %d from VS Code's defaults, %d set by you")
    :format(count.terminal, count.terminal_color, count.default, count.user))
  -- the colors need the library's output builder; the report above says why it is not up
  local okn, N = pcall(require, "jupynvim.native")
  local state = okn and N.status().state or nil
  if state == "unloaded" then
    h.info("ANSI colors in outputs: libjupynvim is still being opened for the first time; run :checkhealth jupynvim again")
  elseif state ~= "ok" then
    h.info("ANSI colors in outputs need libjupynvim; without it escape codes are removed and the text is plain")
  end
end

-- LuaJIT's machine code (lua/jupynvim/startup/jitguard.lua): whether the
-- guard is watching and whether it turned the JIT off. One line, from what the
-- guard knows now; it asks LuaJIT nothing.
function M._jit(h)
  h.start("jupynvim: LuaJIT")
  local okg, G = pcall(require, "jupynvim.startup.jitguard")
  if not okg then
    h.warn("LuaJIT machine code: the guard failed to load: " .. tostring(G))
    return
  end
  local st = G.state()
  if st.tripped then
    h.warn("LuaJIT machine code: could not be allocated, JIT off since " .. os.date("%Y-%m-%d %H:%M:%S", st.tripped),
      { "Restart Neovim: the limit belongs to the process; Neovim 0.12 and later do not have it" })
  elseif st.installed then
    h.ok("LuaJIT machine code: ok")
  else
    h.info("LuaJIT machine code: not watched (this Neovim has no LuaJIT trace events, or jupynvim.setup() has not run)")
  end
end

-- A command's result within ms: the vim.system result, or nil and why.
local function run(cmd, ms)
  local ok, obj = pcall(vim.system, cmd, { text = true })
  if not ok then return nil, tostring(obj) end
  local okw, r = pcall(obj.wait, obj, ms)
  if not okw then return nil, tostring(r) end
  return r
end

-- The offscreen web engine: the config, the helper (its version), what its
-- probe finds on this machine, the running state and the log. It never
-- starts the helper's engine: the probe starts none (on Linux each WebKit
-- engine starts once in a child of the probe, which ends with it), and the
-- state is the library's own (nothing is configured or loaded for it).
function M._web(h, J)
  h.start("jupynvim: web engine")
  local okw, W = pcall(require, "jupynvim.web")
  if not okw then
    h.warn("the web engine's module failed: " .. tostring(W))
    return
  end
  local st = W.state()
  local c = st.config
  if c.disabled then
    h.info("the web engine is " .. c.disabled)
    return
  end
  h.info(("enabled; engine preference %s%s"):format(c.engine, c.engine == "fake" and " (the test engine)" or ""))
  if c.invalid then h.warn("the web engine is misconfigured: " .. c.invalid) end
  local path = c.path
  local fix
  if c.source == "env" then
    fix = "JUPYNVIM_WEB names this file; unset it, or point it at a helper you built"
  elseif c.source == "setup" then
    fix = "web.path in setup() names this file; remove it, or point it at a helper you built"
  else
    local root = J._plugin_root()
    fix = (root and vim.uv.fs_stat(root .. "/core/target/release/.fingerprint"))
      and "Build it: cargo build --release in core/" or "Run :JupynvimInstall"
  end
  local want = require("jupynvim.native")._version()
  if not path or vim.fn.executable(path) ~= 1 then
    h.warn("jupynvim-web is not found at " .. tostring(path), { fix })
  else
    local r, why = run({ path, "--version" }, 8000)
    local have = r and r.code == 0 and (r.stdout or ""):match("^jupynvim%-web (%S+)")
    if not have then
      h.warn(("%s does not run here: %s"):format(path, tostring(why or (r and (r.stderr ~= "" and r.stderr or ("exit " .. tostring(r.code)))))),
        { fix })
    elseif want and have ~= want then
      h.warn(("jupynvim-web is v%s but the plugin is v%s"):format(have, want), { fix })
    else
      h.ok(("jupynvim-web v%s at %s"):format(have, path))
    end
    -- Which engines the helper could start here (it starts none to tell).
    -- The probe lists only the engines its --engine allows, so the lines
    -- come from auto's probe, every engine whatever the preference (one
    -- that is ruled out may be the one that works), and the pick from the
    -- preference's own probe.
    -- On Linux the probe also starts each WebKit engine once in a child
    -- (--start): WebKit cannot start where its sandbox cannot, and only a
    -- start tells. Each child has 10 s at most.
    local linux = vim.uv.os_uname().sysname == "Linux"
    local function probe(pref)
      local cmd = { path, "--probe", "--engine", pref }
      for _, p in ipairs(c.chrome or {}) do
        cmd[#cmd + 1] = "--chrome"
        cmd[#cmd + 1] = p
      end
      if linux then
        vim.list_extend(cmd, { "--start", "--sandbox", c.sandbox == false and "false" or "true" })
      end
      local pr, pwhy = run(cmd, linux and 30000 or 8000)
      local okj, v = pcall(vim.json.decode, pr and pr.code == 0 and pr.stdout or "")
      if okj and type(v) == "table" then return v end
      return nil, "the engine probe could not run: " .. tostring(pwhy or (pr and ("exit " .. tostring(pr.code))) or v)
    end
    local all, awhy = probe("auto")
    -- headless Chrome: Google's build for this machine (nil where it makes
    -- none) and the one :JupynvimWeb install fetched
    local okc, C = pcall(require, "jupynvim.web.chrome")
    if not okc or type(C) ~= "table" then C = nil end
    local cplat = C and C.platform()
    local fetched = C and C.path()
    -- the fetched build started once, as the helper starts it, with the
    -- configured sandbox: only a start tells whether its sandbox can start
    -- here (Ubuntu 23.10 on lets only programs with an AppArmor profile
    -- make user namespaces)
    local fstart = all and fetched and type(C.start_check) == "function" and C.start_check(fetched, c.sandbox ~= false)
      or nil
    -- WebKitGTK draws in a desktop session: through X11 (an X server or
    -- XWayland of this host), or on displays of the helper's own on a
    -- Wayland session without XWayland or with an X display forwarded over
    -- ssh (the helper's reason says so); the note is for a session with
    -- no display at all
    local function gtk_note(e, why)
      local function set(k) return vim.env[k] ~= nil and vim.env[k] ~= "" end
      if e.engine == "webkitgtk" and not set("DISPLAY") and not set("WAYLAND_DISPLAY") then
        return why .. "; WebKitGTK needs a desktop session (X11 or Wayland)"
      end
      return why
    end
    if not all then
      h.info(awhy)
    else
      local chrome_ok, any_ok = false, false
      -- the probe never starts Chrome, so it lists (and may pick) the
      -- fetched build even where that does not start (fstart): such a line
      -- is info that points at the headless Chrome warning, not OK
      local function fetched_fails(p)
        if not (fetched and fstart) then return false end
        for _, e in ipairs(type(p) == "table" and type(p.engines) == "table" and p.engines or {}) do
          if type(e) == "table" and e.engine == "chrome" and e.ok == true then return e.path == fetched end
        end
        return false
      end
      local function pick_line(p, pick)
        if pick == "chrome" and fetched_fails(p) then
          h.info("the helper picks chrome, but the fetched headless Chrome does not start here; see the headless Chrome line")
        else
          h.ok("the helper picks " .. pick)
        end
      end
      for _, e in ipairs(type(all.engines) == "table" and all.engines or {}) do
        if type(e) == "table" and e.ok == true then
          chrome_ok = chrome_ok or e.engine == "chrome"
          any_ok = true
          local avail = gtk_note(e, ("%s: available%s%s"):format(tostring(e.engine), type(e.version) == "string" and (" (" .. e.version .. ")") or "",
            type(e.path) == "string" and (" at " .. e.path) or ""))
          if e.engine == "chrome" and fetched and fstart and e.path == fetched then
            h.info(avail .. ", but it does not start here; see the headless Chrome line")
          else
            h.ok(avail)
          end
        elseif type(e) == "table" then
          local why = tostring(e.why)
          if why:find("web.sandbox = false", 1, true) then
            h.info(("%s: %s"):format(tostring(e.engine), gtk_note(e, why)), {
              "To render here without the browser's sandbox, set web.sandbox = false in setup() (see its comment in jupynvim's defaults for what that risks)",
            })
          else
            h.info(("%s: %s"):format(tostring(e.engine), gtk_note(e, why)))
          end
        end
      end
      if fetched and fstart and fstart.sandbox then
        h.warn(("headless Chrome %s, fetched by :JupynvimWeb install, at %s: installed; its sandbox cannot start here: "
          .. "web.sandbox = false renders without it (Chrome ended at start: %s)"):format(C.version(), fetched,
          tostring(fstart.words)), {
          "To render here without the browser's sandbox, set web.sandbox = false in setup() (see its comment in jupynvim's defaults for what that risks)",
        })
      elseif fetched and fstart then
        h.warn(("headless Chrome %s, fetched by :JupynvimWeb install, at %s: installed; it did not start here: %s")
          :format(C.version(), fetched, tostring(fstart.words)))
      elseif fetched then
        h.ok(("headless Chrome %s, fetched by :JupynvimWeb install, at %s"):format(C.version(), fetched))
      elseif not any_ok and cplat then
        h.info(("headless Chrome: not fetched; :JupynvimWeb install fetches %s (about %d MB)"):format(C.version(),
          C.size_mb(cplat) or 0))
      elseif not any_ok and C then
        local u = C._uname() or {}
        h.info(("Google builds no headless Chrome for %s %s; install your distribution's chromium, or WPE WebKit: "
          .. "libwpewebkit-2.0-1 or libwpewebkit-1.1-0, with libwpebackend-fdo-1.0-1"):format(tostring(u.sysname),
          tostring(u.machine)))
      end
      local alt = type(all.pick) == "string" and all.pick or nil
      if c.engine == "fake" then
        -- auto never picks it, so its probe does not list it
        h.ok("fake: the test engine, built into every helper")
      elseif c.invalid then
        -- the misconfiguration warning above says why nothing is picked
      elseif c.engine == "auto" and alt then
        pick_line(all, alt)
      else
        local mine, mwhy = all, nil
        if c.engine ~= "auto" then mine, mwhy = probe(c.engine) end
        if not mine then
          h.info(mwhy)
        elseif type(mine.pick) == "string" then
          pick_line(mine, mine.pick)
        else
          local knob = vim.env.JUPYNVIM_WEB_ENGINE and vim.env.JUPYNVIM_WEB_ENGINE ~= "" and "JUPYNVIM_WEB_ENGINE"
            or "web.engine"
          local install = { "Install Google Chrome or Chromium, or run :JupynvimWeb install",
            "Or name a Chrome with web.chrome in setup()" }
          if not cplat then
            install[1] = "Install chromium, or WPE WebKit (Debian: libwpewebkit-2.0-1 or libwpewebkit-1.1-0, with libwpebackend-fdo-1.0-1)"
          elseif fetched then
            install[1] = "Install Google Chrome or Chromium (the fetched headless Chrome did not start; see the chrome line)"
          end
          local msg, adv = "no web engine is available here", {}
          if c.engine ~= "auto" then
            msg = ("the engine preference is %s, and %s is not available here"):format(c.engine,
              c.engine == "chrome" and "Chrome" or "the system WebKit")
          end
          if alt == "chrome" then
            adv[1] = ('Set %s to "auto" or "chrome": Chrome works here'):format(knob)
          elseif alt then
            adv[1] = ('Set %s to "auto": %s works here'):format(knob, alt)
          end
          if not chrome_ok and c.engine == "webkit" and not alt then
            adv[#adv + 1] = ('Install Google Chrome or Chromium (or run :JupynvimWeb install) and set %s to "auto" or "chrome"')
              :format(knob)
            adv[#adv + 1] = install[2]
          elseif not chrome_ok and c.engine ~= "webkit" then
            table.insert(adv, 1, install[2])
            table.insert(adv, 1, install[1])
          end
          h.warn(msg, adv)
        end
      end
    end
  end
  local is = type(W.install_state) == "function" and W.install_state() or {}
  if is.helper == "running" then h.info("jupynvim-web is being installed in the background") end
  if is.chrome == "running" then h.info("headless Chrome is being fetched (:JupynvimWeb install)") end
  if is.chrome_error then h.warn("the last :JupynvimWeb install failed: " .. tostring(is.chrome_error)) end
  local s = st.state
  if s == "running" then
    local eng = type(st.hello) == "table" and st.hello.engine or "?"
    h.ok(("running: engine %s, pid %s, %d start%s, %d crash%s, %d open view%s"):format(tostring(eng), tostring(st.pid),
      st.starts or 0, st.starts == 1 and "" or "s", st.crashes or 0, st.crashes == 1 and "" or "es",
      st.views or 0, st.views == 1 and "" or "s"))
  elseif s == "failing" or s == "unavailable" then
    h.warn(("%s: %s"):format(s, tostring(st.reason)))
  else
    h.info(("not running (%s); it starts on the first render"):format(tostring(s)))
  end
  h.info("log: " .. tostring(c.log))
end

-- The image pipeline (lua/jupynvim/notebook/image.lua): which kinds the
-- library runs for it, and what the editor knows of the terminal it draws on
-- (cell size, display scale, colour scheme, medium and storage), from the
-- image module when a notebook has loaded it. Makes no notice and loads
-- nothing that is not loaded.
local IMAGE_KINDS = { "IMAGE_PROBE", "IMAGE_PREPARE", "IMAGE_UNLINK", "IMAGE_QUERY", "TMUX_WRAP", "TTY_SIZE", "B64_ENCODE",
                      "IMAGE_SHM_STAT", "DISPLAY_SCALE", "FONT_DIR" }
-- The font packs for SVG text (image_fonts.lua): which are fetched, which failed and why, whether fetching is off.
-- Makes no notice and loads nothing that is not loaded.
function M._fonts(h)
  local F = package.loaded["jupynvim.notebook.image_fonts"]
  if type(F) ~= "table" then
    h.info("svg fonts: Noto Sans, Noto Sans Mono, Liberation Serif and the Noto Sans faces of Arabic and Hebrew ship with the library; the packs for other scripts are fetched when an SVG needs one (fetch_fonts)")
    return
  end
  local st = F.status()
  if #st.fetched > 0 then
    h.ok(("svg fonts fetched: %s (in %s)"):format(table.concat(st.fetched, ", "), st.dir))
  end
  for _, f in ipairs(st.failed) do
    h.warn(("svg font %s could not be fetched: %s"):format(f.name, f.why),
      { "The characters of its script show as boxes in an SVG image", "It is tried again in the next session" })
  end
  if #st.fetching > 0 then h.info(("svg fonts being fetched: %s"):format(table.concat(st.fetching, ", "))) end
  if not st.enabled then
    h.info("svg fonts: fetch_fonts = false, so no pack is downloaded: text in Chinese, Japanese, Korean, emoji and the Indic and other scripts the library does not ship shows as boxes in an SVG image")
  elseif #st.fetched == 0 and #st.failed == 0 and #st.fetching == 0 then
    h.info("svg fonts: no pack fetched yet; one is downloaded the first time an SVG needs a script the library does not ship")
  end
end

function M._images(h)
  h.start("jupynvim: images")
  local okn, N = pcall(require, "jupynvim.native")
  local state = okn and N.status().state or nil
  if state == "unloaded" then
    -- the library section above says the same: it is still opening, not absent
    h.info("images: libjupynvim is still being opened for the first time; run :checkhealth jupynvim again")
    return
  end
  if state ~= "ok" then
    h.info("images: PNG only without libjupynvim (other formats, SVG and text mode need it)")
    return
  end
  local lib = N.lib()
  local have, missing = {}, {}
  for _, name in ipairs(IMAGE_KINDS) do
    local kind = N.KIND[name]
    if kind and lib and lib.jnv_kind_supported(kind) == 1 then have[#have + 1] = name else missing[#missing + 1] = name end
  end
  if #missing == 0 then
    h.ok(("image kinds: all %d run (%s)"):format(#have, table.concat(have, ", ")))
  else
    h.warn(("image kinds: %s are missing from this libjupynvim"):format(table.concat(missing, ", ")),
      { "Update libjupynvim: :JupynvimInstall, or cargo build --release in core/" })
  end
  M._fonts(h)
  local Image = package.loaded["jupynvim.notebook.image"]
  if type(Image) ~= "table" or type(Image.stats) ~= "function" then
    h.info("terminal: no notebook has drawn an image in this session yet (cell, scale and medium are read then)")
    return
  end
  local st = Image.stats()
  h.info(("cell: %dx%d px (%s); scale: %s; scheme: %s; medium: %s"):format(st.cell_w, st.cell_h,
    st.cell_exact and "exact" or "estimated", tostring(st.scale), st.scheme, tostring(st.medium)))
  -- what draws the pictures (the medium is in the line above): pixels or text, the terminal's name and why
  local graphics = st.graphics
  h.info(("graphics: %s; terminal: %s; %s"):format(graphics == nil and "asking" or (graphics and "yes" or "no, text mode"),
    tostring(st.identity), tostring(st.why)))
  -- inside tmux: the option, the hooks that tell the editor of a change, and whether tmux shows the pane
  local tm = st.tmux
  if type(tm) == "table" then
    if not tm.started then
      h.info("tmux: not asked yet (it is asked when the first image is, and the hooks go in then)")
    elseif not tm.known then
      h.warn("tmux: no answer to the question about the pane" .. (tm.failed and " (the tmux program failed)" or " yet"),
        { "Images are written as if the pane were shown; check that tmux is the server this Neovim runs in" })
    else
      local pass = tm.passthrough == "" and "not an option in this tmux (before 3.3), taken as allowed" or tm.passthrough
      h.info(("tmux %s: allow-passthrough %s; %d client(s) attached; %s"):format(tostring(tm.version), pass, tm.clients,
        tm.hidden and ("the pane is hidden (" .. tostring(tm.why) .. "), so no image is written until it is shown")
          or ("the pane is shown (" .. tostring(tm.why) .. ")")))
      -- (the terminal's answers go to the pane that has the focus: it is asked nothing while another pane has it)
      h.info(tm.clients == 0 and "tmux: no client is attached, so no terminal answers"
        or tm.answers and "tmux: the editor's pane has the focus"
        or "tmux: another pane has the focus: the terminal is asked when this pane gets it")
      if tm.passthrough == "off" then
        h.warn("tmux: allow-passthrough is off, so images show as text",
          { 'Add "set -g allow-passthrough on" to your tmux.conf, or run: tmux set -g allow-passthrough on' })
      end
      if tm.hooks_state == "installed" then
        h.ok(("tmux hooks: %d entries tell this editor when a client attaches, a window changes, a pane changes mode or the focus moves to another pane; they are removed at exit"):format(tm.hooks))
      elseif tm.hooks_state == "failed" then
        h.warn("tmux hooks could not be set: " .. tostring(tm.hooks_err),
          { "The state of the pane is read again at a resize or when the editor gains focus; an attach from another terminal is not noticed until then" })
      else
        h.info("tmux hooks: " .. tostring(tm.hooks_state or "not set yet"))
      end
    end
  end
  h.info(("terminal storage: %d MB, budget %d MB, in use %d MB; %d images, %d evicted"):format(
    math.floor(st.storage_limit / 1048576), math.floor(st.budget / 1048576), math.floor(st.storage / 1048576),
    st.images, st.evictions))
end

-- The language servers' settings that can be wrong: the limit of the probe that asks a Julia or R notebook's
-- kernel for its project and libraries (lsp/env.lua).
function M._lsp(h)
  h.start("jupynvim: language servers")
  local EV = require("jupynvim.lsp.env")
  local why = EV.timeout_problem()
  if why then
    h.warn(why, { "Set lsp_env_timeout_ms in setup() to a whole number of milliseconds of at least 1" })
  else
    h.ok(("the kernel's Julia or R is given %d ms to name its project and libraries (lsp_env_timeout_ms)")
      :format(EV.timeout()))
  end
end

function M.check()
  local h = vim.health
  local J = require("jupynvim")
  local Install = require("jupynvim.backend.install")

  h.start("jupynvim: backend")
  if vim.fn.has("nvim-0.11") ~= 1 then h.error("Neovim 0.11 or newer is required") end
  local root = J._plugin_root()
  local want = Install.source_version(root)
  -- first, so a report names the version even when the backend is missing
  if want then
    h.info(("jupynvim v%s at %s"):format(want, root))
  else
    h.warn("no version found in " .. root .. "/core/Cargo.toml")
  end
  local cfg_path = J.config and J.config.core_path
  local local_bin = root .. "/core/target/release/jupynvim-core"
  local dev_build = Install.is_dev_build(root)
  -- the binary locate_core would use, in its order
  local bin = cfg_path
    or (vim.fn.executable(local_bin) == 1 and local_bin)
    or (vim.fn.executable("jupynvim-core") == 1 and vim.fn.exepath("jupynvim-core"))
    or local_bin
  local fix = dev_build and "Rebuild it: cargo build --release in core/" or "Run :JupynvimInstall"
  if vim.fn.executable(bin) ~= 1 then
    h.error("jupynvim-core not found at " .. bin, cfg_path and { "core_path points at no executable" } or {
      "Run :JupynvimInstall",
      "Or leave auto_install on and open a notebook: it fetches the matching release",
      "Or set core_path in setup() to a binary you built",
    })
  else
    local have, err = J._binary_version(bin, true)
    if not have then
      h.error(bin .. " does not run here" .. (err and err ~= "" and (": " .. err) or ""), { fix })
    elseif want and have ~= want then
      h.warn(("jupynvim-core is v%s but the plugin is v%s"):format(have, want), { fix })
    else
      h.ok(("jupynvim-core v%s at %s"):format(have, bin))
    end
  end
  h.info("auto_install: " .. tostring(not (J.config and J.config.auto_install == false)))

  M._library(h, J, Install)
  M._palette(h)
  M._ansi(h)
  M._images(h)
  M._jit(h)
  M._web(h, J)
  M._lsp(h)

  h.start("jupynvim: installing the prebuilt")
  local tag = want and ("v" .. want)
  local targets = Install._detect_targets()
  if #targets > 0 then
    h.ok("prebuilt targets for this platform, tried in order: " .. table.concat(targets, ", "))
    for _, t in ipairs(targets) do
      local bad = tag and Install.known_bad(tag, t)
      if bad then h.warn(("the %s %s prebuilt was refused: %s"):format(tag, t, bad)) end
    end
  else
    h.warn("no prebuilt is made for this platform",
      { "Install a Rust toolchain; :JupynvimInstall builds with cargo" })
  end
  local lt = Install._lib_target()
  if lt then
    h.ok("library prebuilt for this platform: " .. lt.target)
    local bad = tag and Install.known_bad(tag, "lib-" .. lt.target)
    if bad and tostring(bad):find("^not published") then
      h.info(("the %s release publishes no library prebuilt for %s; a notebook opened a day after that was found "
        .. "asks again, and :JupynvimInstall asks now"):format(tag, lt.target))
    elseif bad then
      h.warn(("the %s library prebuilt was refused: %s"):format(tag, bad))
    end
  end
  local wt = type(Install._web_target) == "function" and Install._web_target() or nil
  if wt then
    h.ok("web prebuilt for this platform: " .. wt.target)
    local bad = tag and Install.known_bad(tag, "web-" .. wt.target)
    if bad and tostring(bad):find("^not published") then
      h.info(("the %s release publishes no web prebuilt for %s; the web engine's first use a day after that was "
        .. "found asks again, and :JupynvimInstall asks now"):format(tag, wt.target))
    elseif bad then
      h.warn(("the %s web prebuilt was refused: %s"):format(tag, bad))
    end
  end
  if vim.fn.executable("curl") == 1 then h.ok("curl found") else h.error("curl not found") end
  -- every prebuilt is used only once its signature verifies here; when it
  -- cannot be, the verdict comes first and the reason after it, so a
  -- reason that ends in another tool's words reads as such
  local ready, why, kind = Install.sig_ready(root)
  -- a check that could not run (the temp dir, no answer in time, no
  -- process) says nothing lasting: the next one asks again
  local passing = false
  if ready then
    local n = #ready.lines
    h.ok(("release downloads are checked with ssh-keygen against keys/allowed_signers (%d key%s)"):format(
      n, n == 1 and "" or "s"))
  else
    why = tostring(why)
    local advice
    if kind == "local" then
      passing = true
      advice = "This machine's temp dir cannot be written: free space there, or set TMPDIR to a writable dir"
    elseif why:find("^ssh%-keygen gave no answer within") then
      -- no answer in time, or no process at all, says nothing about the
      -- OpenSSH version, and the next check asks again
      passing = true
      advice = "This machine was too busy or its disk too slow for the check: run :checkhealth again"
    elseif why == "ssh-keygen was interrupted" then
      -- a Ctrl-C during the check: nothing about ssh-keygen
      passing = true
      advice = "The check was interrupted: run :checkhealth again"
    elseif why:find("^the signature self%-test could not run") then
      passing = true
      advice = "This machine could not start a process for the check: run :checkhealth again once it can"
    elseif why:find("^keys/allowed_signers lists no release key") or why:find("^the plugin has no keys/allowed_signers") then
      advice = "This copy of the plugin ships no release key; build with cargo"
    elseif why:find("^keys/allowed_signers") then
      advice = "keys/allowed_signers is not as the plugin ships it: reinstall the plugin, or build with cargo"
    else
      advice = "Install OpenSSH 8.1 or newer, or build with cargo: cargo build --release in core/"
    end
    h.error("prebuilt downloads are refused: " .. why, { advice })
  end
  if vim.fn.executable("shasum") == 1 or vim.fn.executable("sha256sum") == 1 then
    h.info("shasum found, used to compare the backend on remotes")
  else
    h.warn("neither shasum nor sha256sum found: the remote deploy cannot compare or upload the backend, "
      .. "and :JupynvimWeb install refuses headless Chrome")
  end
  if vim.fn.executable("cargo") == 1 then
    h.ok("cargo found, a source build is possible")
  else
    h.info("cargo not found, only needed where no prebuilt runs")
  end

  -- What a connect uploads to each remote: the signed release (checked
  -- here with the ssh-keygen above, and again on the remote), or a build of
  -- your own by the profile's opt-in. The release goes up only from a
  -- machine that can check its signature, and download it unless it is
  -- cached here already, and never with auto_install off, when no release
  -- check matters. A check above that could not run holds only for now: its
  -- advice is above, and the next connect checks again.
  local auto_off = J.config and J.config.auto_install == false
  local nocurl = ready and Install._curl_missing()
  local function mine(lead, alias)
    return ("%s dev_core = true or local_core = <path> in remote.%s to upload a build of your own"):format(lead, alias)
  end
  h.start("jupynvim: remote deploy")
  local remotes = type(J.config and J.config.remote) == "table" and J.config.remote or {}
  local profiles = {}
  for alias, p in pairs(remotes) do
    if type(p) == "table" then profiles[#profiles + 1] = { alias = tostring(alias), p = p } end
  end
  table.sort(profiles, function(a, b) return a.alias < b.alias end)
  if #profiles == 0 then h.info("no remote profiles") end
  local linux_builds = false
  for _, e in ipairs(profiles) do
    local alias, p = e.alias, e.p
    local no_release = auto_off and p.dev_core ~= true
    linux_builds = linux_builds or not (p.transport_cmd or p.local_core or no_release)
    if p.transport_cmd then
      h.info(alias .. ": its transport_cmd starts the backend; nothing is uploaded")
    elseif p.local_core then
      h.info(("%s: uploads your own build (local_core %s)"):format(alias, vim.fn.expand(tostring(p.local_core))))
    elseif p.dev_core == true then
      h.info(alias .. ": uploads your own build (dev_core)")
    elseif no_release then
      h.info(alias .. ": uploads nothing: auto_install is off; dev_core or local_core uploads your own build")
    elseif not ready and passing then
      h.warn(("%s: uploads the signed release, which cannot go up right now (%s)"):format(alias, why),
        { "Do what the release check above advises; the next connect checks again" })
    elseif not ready then
      h.warn(("%s: uploads the signed release, which cannot go up from here (%s)"):format(alias, why),
        { mine("Set", alias) })
    elseif nocurl then
      -- a release cached here goes up with no download
      local cached = J._release_cached_for(alias, p)
      if cached then
        h.info(alias .. ": uploads the signed release, cached here")
      else
        h.warn(("%s: uploads the signed release, which %s (%s)"):format(alias,
          cached == false and "cannot go up from here" or "cannot be downloaded here", nocurl),
          { mine("Install curl, or set", alias) })
      end
    else
      h.info(alias .. ": uploads the signed release")
    end
  end
  if linux_builds then
    h.info("The signed release and dev_core are Linux builds: a remote other than Linux gets nothing uploaded "
      .. "unless its profile sets local_core")
  end
end

return M
