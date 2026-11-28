-- :checkhealth jupynvim
local M = {}

local WITHOUT = "; everything works without it"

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
  M._jit(h)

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
    h.warn("neither shasum nor sha256sum found: the remote deploy cannot compare or upload the backend")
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
