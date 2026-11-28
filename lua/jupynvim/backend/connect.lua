-- Backend lifecycle: locating and spawning jupynvim-core, the SSH
-- ControlMaster helpers, cross-building and uploading the linux binary, and
-- the connect / use_job / disconnect entry points.
--
-- install(M) writes onto the main module table, so callers keep reaching these
-- as jupynvim.connect / jupynvim.client_for / jupynvim._ensure_client.

local RPC   = require("jupynvim.rpc")
local Image = require("jupynvim.notebook.image")
local Log   = require("jupynvim.log")

local Connect = {}

function Connect.install(M)
-- ---------- backend helpers ----------

-- `--version` of a jupynvim-core binary, e.g. "0.4.5", or nil and why.
local function binary_version(bin)
  local r = require("jupynvim.backend.install")._run_version(bin)
  return r.version, r.err
end
M._binary_version = binary_version

local install_tried = false
M._reset_install_tried = function() install_tried = false end

-- The in-process library comes with the core's install. A current core
-- with no library (a plugin manager that never ran a build hook, or an
-- update from before the library), or a core this first open just
-- installed, gets it here: in a Neovim of its own, so opening the notebook
-- never waits for it, and once per session. Every core gets it, the
-- plugin's own, core_path and one on PATH alike: the library's place is the
-- plugin's whatever core runs, and this checks the library's own need. A
-- build of your own is left to cargo, a directory the installer cannot
-- write is left alone, and a release that does not publish the library,
-- or one that did not load here, is not asked again. A library the user
-- turned off, or one they point at with JUPYNVIM_NATIVE or native.path, is
-- not fetched either.
local lib_tried = false
M._reset_lib_tried = function() lib_tried = false end
local function maybe_fetch_lib(root, want)
  if lib_tried or M.config.auto_install == false then return end
  lib_tried = true
  local ok, err = pcall(function()
    local Install = require("jupynvim.backend.install")
    local t = Install._lib_target()
    if not t or not Install.lib_needs_install(root, want) then return end
    local tag = Install._detect_tag(root)
    if tag and Install.known_bad(tag, "lib-" .. t.target) then return end
    -- only the library this Neovim would load: never one the user turned
    -- off or replaced with a file of their own, nor one this Neovim cannot
    -- load (native.lua decides, from the same settings its loader reads)
    local okw, wanted, why = pcall(function() return require("jupynvim.native").plugin_lib_wanted() end)
    if not (okw and wanted) then
      Log.debug("libjupynvim background install skipped: " .. tostring(okw and why or wanted))
      return
    end
    local started, start_why = Install.run_lib_background(root, function(done, msg)
      -- what the loader's advice (native.lua status().fix) goes by
      M._lib_bg_state = done and "done" or "failed"
      -- A download refused for its integrity, or a release base the
      -- installer must not download from, is a security matter the user
      -- has to see: one line that fits the message line (at most 68
      -- characters, native.lua _one_line), so it never stops at a hit-enter
      -- prompt that would swallow the next key. The whole text goes to the
      -- log. Any other failure (not published, offline, does not load
      -- here) stays in the log.
      local text = tostring(msg)
      local sum = not done and text:match("jnv%-lib fail checksum: ([^\n]*)")
      local base = not done and text:find("jnv%-lib fail JUPYNVIM_RELEASE_BASE must start with ")
      if sum or base then
        Log.warn("libjupynvim background install refused the download: " .. text)
        local line, short
        if base then
          line, short = "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file://",
            "jupynvim: bad JUPYNVIM_RELEASE_BASE"
        else
          line = sum:find("^not verified") and "jupynvim: libjupynvim download refused: could not be checked"
            or "jupynvim: libjupynvim download refused: failed its SHA256 check"
          short = "jupynvim: libjupynvim download refused"
        end
        local okf, fit = pcall(function() return require("jupynvim.native")._one_line(line, short) end)
        vim.notify(okf and type(fit) == "string" and fit or line, vim.log.levels.WARN)
      end
      Log.info("libjupynvim background install: " .. text)
      -- a missing library is looked for again on its next use
      local N = done and package.loaded["jupynvim.native"]
      if N then pcall(N._forget_missing) end
    end)
    if started then
      M._lib_bg_state = "running"
    else
      Log.warn("libjupynvim background install did not start: " .. tostring(start_why))
    end
  end)
  if not ok then Log.warn("libjupynvim background install: " .. tostring(err)) end
end
-- The loader asks for it too, at a first use outside a notebook open (a .md
-- file, a remote notebook): native.lua when_ready.
M._maybe_fetch_lib = maybe_fetch_lib

-- Only lazy.nvim's build hook ever installed the binary. Any other plugin
-- manager (vim.pack, packer or mini.deps without a hook, a manual clone) left
-- it missing, and an update that skipped the hook left an old one next to
-- newer Lua (#33). So the binary has to match the plugin's version, and when
-- it is missing or stale the matching release is fetched here, once per
-- session, unless auto_install is off.
local function locate_core()
  if M.config.core_path then
    local okr, root = pcall(M._plugin_root)
    if okr and root then maybe_fetch_lib(root, require("jupynvim.backend.install").source_version(root)) end
    return M.config.core_path
  end
  -- Ask the one helper that knows where the plugin lives; this used to repeat
  -- the :h:h:h path math and broke silently, falling back to a bare name that
  -- is not on PATH, when this file moved a directory deeper.
  local root = M._plugin_root()
  local candidate = root .. "/core/target/release/jupynvim-core"
  local Install = require("jupynvim.backend.install")
  local want = Install.source_version(root)
  local exists = vim.fn.executable(candidate) == 1
  local have, err
  if exists then have, err = binary_version(candidate) end
  if have and (not want or have == want) then
    maybe_fetch_lib(root, want)
    return candidate
  end
  -- A cargo build of your own is never downloaded over, whatever it reports;
  -- a stale one, or one that does not run here, only gets a hint.
  if exists and Install.is_dev_build(root) then
    vim.notify(have
      and ("jupynvim: jupynvim-core is v%s but the plugin is v%s. Rebuild it with " ..
           "cargo build --release."):format(have, tostring(want))
      or ("jupynvim: jupynvim-core at %s does not run here (%s). Rebuild it with " ..
          "cargo build --release."):format(candidate, err ~= "" and err or "no version"),
      vim.log.levels.WARN)
    return candidate
  end
  -- One on PATH, a system package or a manual install, will do when it
  -- matches. It has to match, or an update never reaches it and a leftover
  -- copy shadows the download for good. Failing that, a stale one that runs
  -- is the fallback, the local one first. One that does not run is none: it
  -- was the glibc build older installers renamed in, and spawning it only
  -- traded a clear message for a backend that died at once.
  local fallback = have and candidate or nil
  local why = have and ("is v%s but the plugin is v%s"):format(have, tostring(want))
    or exists and ("at " .. candidate .. " does not run here (" .. (err ~= "" and err or "no version") .. ")")
    or ("is not installed at " .. candidate)
  if vim.fn.executable("jupynvim-core") == 1 then
    local pv = binary_version("jupynvim-core")
    if pv and (not want or pv == want) then
      maybe_fetch_lib(root, want)
      return "jupynvim-core"
    end
    if pv and not fallback then
      fallback = "jupynvim-core"
      why = why .. (", and the one on PATH is v%s"):format(pv)
    end
  end
  if M.config.auto_install == false or install_tried then
    if fallback then
      vim.notify("jupynvim: jupynvim-core " .. why .. ". Run :JupynvimInstall.", vim.log.levels.WARN)
      return fallback
    end
    error("jupynvim: jupynvim-core " .. why .. ". Run :JupynvimInstall or set core_path, " ..
      "and see :checkhealth jupynvim.", 0)
  end
  install_tried = true
  vim.notify("jupynvim: jupynvim-core " .. why .. ", fetching the matching release...",
    vim.log.levels.INFO)
  pcall(vim.cmd, "redraw")
  -- The core only: the library follows in the background, so the install
  -- that opening this notebook waits for is no longer than before it.
  local ok, ierr = pcall(Install.run, root, { no_cargo = true, lib_later = true })
  if ok and vim.fn.executable(candidate) == 1 then
    maybe_fetch_lib(root, want)
    return candidate
  end
  if fallback then
    local msg = tostring(ierr):gsub("^jupynvim: ", ""):gsub("%.?%s*$", ".")
    vim.notify("jupynvim: " .. msg .. " Using " .. fallback .. " as it is.", vim.log.levels.WARN)
    return fallback
  end
  error(tostring(ierr), 0)
end
M._locate_core = locate_core

-- Path to this plugin's repo root (.../jupynvim).
function M._plugin_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  -- Walk up looking for the plugin's own entry point rather than counting
  -- directories. This function moved one level deeper when the backend split
  -- out, and a fixed :h:h:h silently returned lua/ instead of the repo root,
  -- so locate_core could not find the binary any more.
  local dir = vim.fn.fnamemodify(src, ":h")
  for _ = 1, 8 do
    if vim.fn.filereadable(dir .. "/lua/jupynvim/init.lua") == 1 then return dir end
    local up = vim.fn.fnamemodify(dir, ":h")
    if up == dir then break end
    dir = up
  end
  return vim.fn.fnamemodify(src, ":h:h:h:h")
end

-- Forward declarations: these helpers are defined further down but referenced
-- by ensure_remote_binary (just below). Without forward-declaring, the refs
-- would resolve to nil globals and the upload would silently no-op.
local control_path, master_alive, ssh_base

-- Map a remote `uname -m` to the musl target triple we cross-build. Covers
-- x86 (PSC, most cloud VMs) and arm64 (AWS Graviton, GCP Tau T2A, etc.).
local ARCH_TRIPLE = {
  x86_64 = "x86_64-unknown-linux-musl",
  amd64 = "x86_64-unknown-linux-musl",
  aarch64 = "aarch64-unknown-linux-musl",
  arm64 = "aarch64-unknown-linux-musl",
}

-- Path to the cross-compiled linux binary on THIS machine for the remote's
-- architecture, for auto-upload. Override per-profile with `local_core`.
-- Built by :JupynvimCrossBuild (cargo zigbuild, musl targets).
local function locate_local_linux_core(profile, triple)
  if profile and profile.local_core then return vim.fn.expand(profile.local_core) end
  triple = triple or "x86_64-unknown-linux-musl"
  return M._plugin_root() .. "/core/target/" .. triple .. "/release/jupynvim-core"
end

-- Newest mtime across the backend sources. Lets a connect tell whether the
-- cross-built linux binary predates the code it is meant to be carrying.
local function core_source_mtime()
  local root = M._plugin_root() .. "/core"
  local files = vim.fn.glob(root .. "/src/**/*.rs", false, true)
  table.insert(files, root .. "/Cargo.toml")
  table.insert(files, root .. "/Cargo.lock")
  local newest = 0
  for _, f in ipairs(files) do
    local t = vim.fn.getftime(f)
    if t > newest then newest = t end
  end
  return newest
end

-- Version declared in core/Cargo.toml (the [package] one, which comes first).
local function core_manifest_version()
  return require("jupynvim.backend.install").source_version(M._plugin_root())
end

-- Version baked into an already-built artifact. main.rs logs
-- "jupynvim-core starting (v<CARGO_PKG_VERSION>)", so the string is in there.
local function artifact_version(bin)
  local f = io.open(bin, "rb")
  if not f then return nil end
  local blob = f:read("*a"); f:close()
  return blob and blob:match("jupynvim%-core starting %(v([0-9][%w%.%-%+]*)%)") or nil
end

-- Is the linux artifact we would upload older than the source it came from?
local function linux_core_stale(triple)
  local bin = M._plugin_root() .. "/core/target/" .. triple .. "/release/jupynvim-core"
  local bin_t = vim.fn.getftime(bin)
  if bin_t < 0 then return true, "missing" end
  if bin_t < core_source_mtime() then return true, "older than core/" end
  -- mtime alone lies. A build that ran but did not relink, a copy, an rsync, a
  -- touch: each leaves a NEWER file still carrying OLDER code, and then this
  -- reports "fresh" forever and the remote never gets an update. Found on
  -- 2026-08-28: the musl artifact was newer than Cargo.toml by mtime but held
  -- v0.4.3 against a v0.4.5 manifest, so PSC had been running v0.4.3 for
  -- weeks. The artifact records the version it was built from, so ask it.
  local want, got = core_manifest_version(), artifact_version(bin)
  if want and got and want ~= got then
    return true, ("built from v%s but the manifest says v%s"):format(got, want)
  end
  return false
end
M._core_source_mtime = core_source_mtime   -- exposed for tests
M._artifact_version = artifact_version
M._linux_core_stale = linux_core_stale     -- exposed for tests

-- The cross build of the linux backend. core/ is a workspace that also
-- holds the in-process library, so it names the backend's package: a build
-- of the whole workspace would compile the library for musl too, only for
-- cargo to drop a crate type that target cannot make.
function M._cross_build_cmd(triple)
  return { "cargo", "zigbuild", "--release", "--target", triple, "--package", "jupynvim-core",
           "--manifest-path", M._plugin_root() .. "/core/Cargo.toml" }
end

-- Cross-build the linux binary HERE if it has fallen behind the source. We
-- never build on the remote: a login node is not a build box, and PSC would
-- not thank us for it. Nothing used to keep this artifact in step, so it went
-- weeks stale while every connect compared it, found no change, and uploaded
-- nothing. Synchronous, because the upload right after depends on it.
local function cross_build_if_stale(triple)
  local stale, why = linux_core_stale(triple)
  if not stale then return true end
  vim.notify("jupynvim: linux binary " .. why .. ", cross-building " .. triple .. " ...",
             vim.log.levels.INFO)
  local res = vim.system(M._cross_build_cmd(triple), { text = true }):wait()
  local bin = M._plugin_root() .. "/core/target/" .. triple .. "/release/jupynvim-core"
  if res.code ~= 0 then
    vim.notify("jupynvim: cross-build failed; the remote keeps whatever it has.\n" ..
               "  one-time setup: brew install zig; cargo install cargo-zigbuild; " ..
               "rustup target add " .. triple .. "\n" ..
               ((res.stderr or ""):sub(1, 300)), vim.log.levels.WARN)
    return vim.fn.filereadable(bin) == 1
  end
  vim.notify("jupynvim: cross-build done, uploading to the remote", vim.log.levels.INFO)
  return true
end
M._cross_build_if_stale = cross_build_if_stale   -- exposed for tests

-- Persistent record of "alias A already carries binary sha S, on arch X".
-- Written only once the remote copy is confirmed to hold that sha, and dropped
-- when a spawn exits 127 (the binary is gone). This is what lets a reconnect
-- that changes nothing skip the deploy probes altogether: on a loaded cluster
-- login node a single ssh channel costs tens of seconds, so the cheapest round
-- trip is the one we never make. Stored next to the ControlMaster sockets.
local function deploy_record_file()
  return vim.fn.stdpath("cache") .. "/jupynvim/deployed.json"
end

local function deploy_records()
  local f = io.open(deploy_record_file(), "r")
  if not f then return {} end
  local raw = f:read("*a"); f:close()
  local ok, t = pcall(vim.json.decode, raw)
  return (ok and type(t) == "table") and t or {}
end

local function deploy_records_write(all)
  vim.fn.mkdir(vim.fn.stdpath("cache") .. "/jupynvim", "p")
  local f = io.open(deploy_record_file(), "w")
  if not f then return end
  f:write(vim.json.encode(all)); f:close()
end

-- The record vouches for one file on one host. An alias pointed at a new
-- host, or a profile given a new core_path, is a different target, and the
-- record must not answer for it.
function M._deploy_record_get(alias, host, core_path)
  local r = deploy_records()[alias]
  if type(r) == "table" and r.arch and r.sha and r.host == host and r.core_path == core_path then
    return r
  end
  return nil
end

function M._deploy_record_set(alias, arch, sha, host, core_path)
  local all = deploy_records()
  all[alias] = { arch = arch, sha = sha, host = host, core_path = core_path }
  deploy_records_write(all)
end

function M._deploy_record_clear(alias)
  local all = deploy_records()
  if all[alias] == nil then return end
  all[alias] = nil
  deploy_records_write(all)
end

-- Ensure the remote alias has the current backend binary at profile.core_path,
-- uploading the locally cross-built linux binary over the SSH ControlMaster if
-- the remote copy is missing or stale (sha256 mismatch). PSC blocks scp/sftp,
-- so we stream the bytes via `ssh 'cat > path'`. Synchronous (must finish
-- before the backend spawns). Best-effort: on any problem we warn and let the
-- spawn use whatever's already on the remote.
local function ensure_remote_binary(alias, profile)
  if profile.transport_cmd then return end  -- custom transport: user owns deployment
  local cp = control_path(alias)
  if not cp or not master_alive(alias, profile) then return end
  -- Same default as ad-hoc connects: a fixed home path, NOT a bare name
  -- (non-interactive ssh exec doesn't source .profile, so ~/.local/bin is
  -- not on PATH and a bare name fails with exit 127).
  local core_path = profile.core_path or "~/.local/bin/jupynvim-core"
  -- Make a remote-shell-expandable, quoted path: "~/.x" -> "$HOME/.x", wrapped
  -- in double quotes so $HOME expands AND spaces survive. (shellescape uses
  -- single quotes, which would keep ~ literal, so the marker never persisted and
  -- the upload path could be wrong.)
  local function rp(p)
    if p:sub(1, 2) == "~/" then p = "$HOME/" .. p:sub(3) end
    return '"' .. p .. '"'
  end
  local core_q = rp(core_path)
  local marker_q = rp(core_path .. ".sha256")
  local dir_q = rp(core_path:match("^(.*)/[^/]+$") or ".")
  -- Use vim.system (not vim.fn.system): the latter throws E976 "Using a Blob
  -- as a String" when stdin contains NUL bytes, so piping the binary silently
  -- failed inside the caller's pcall and the upload never happened. vim.system
  -- writes raw binary stdin correctly. Returns (stdout, exit_code).
  local function ssh(args, input)
    local c = ssh_base(cp, profile.host)
    for _, a in ipairs(args) do table.insert(c, a) end
    local res = vim.system(c, input and { stdin = input } or {}):wait()
    return res.stdout or "", res.code or -1
  end

  -- Everything below is on the UI thread, and on a loaded cluster login node a
  -- single ssh channel costs 20-50s (measured on PSC: `hostname` over a live
  -- ControlMaster took 21s/45s/47s back to back). So spend as few round trips
  -- as possible. Two savings, in order:
  --
  --   1. If the artifact we would upload is byte-identical to what we last
  --      confirmed on this alias, there is nothing to deploy and no reason to
  --      ask the remote about it. Zero round trips. The record is persisted,
  --      so this holds across nvim restarts, which is exactly the deploy loop
  --      of restarting nvim and reconnecting.
  --   2. Otherwise fold the arch probe and the marker read into ONE channel
  --      instead of two.
  --
  -- Correctness rests on the record only ever being written after the remote
  -- copy is confirmed to hold that sha, naming the host and path it vouches
  -- for, and being dropped when a spawn dies before the backend answers.
  -- spawn_client's on_exit does that.
  local record = M._deploy_record_get(alias, profile.host, core_path) or {}

  -- Resolve the local artifact for a known arch, keeping it in step with the
  -- source first. Returns nil when we cannot produce one.
  local function local_artifact(triple)
    if not (profile and profile.local_core) then cross_build_if_stale(triple) end
    local bin = locate_local_linux_core(profile, triple)
    if vim.fn.filereadable(bin) ~= 1 then
      vim.notify("jupynvim: no local linux binary at " .. bin ..
                 "\n  run :JupynvimCrossBuild (one-time: brew install zig; " ..
                 "cargo install cargo-zigbuild; rustup target add " .. triple .. ")",
                 vim.log.levels.WARN)
      return nil
    end
    return bin, (vim.fn.system({ "shasum", "-a", "256", bin }) or ""):match("^(%x+)")
  end

  -- (1) Zero-round-trip path. If the host behind the alias changed arch, the
  -- remembered arch and sha still agree with each other, so that is caught
  -- only when the spawn dies before answering and on_exit drops the record.
  local arch, remote_sha
  local have  -- { triple, bin, sha } already resolved, so it is not built twice
  if record.arch and record.sha and ARCH_TRIPLE[record.arch] then
    local bin, sha = local_artifact(ARCH_TRIPLE[record.arch])
    if bin and sha and sha == record.sha then return true end  -- deployed, on the record's word
    arch = record.arch
    have = { triple = ARCH_TRIPLE[record.arch], bin = bin, sha = sha }
  end

  -- (2) One channel for both probes rather than two.
  -- The marker is read only while the binary it vouches for is there, so a
  -- binary removed on its own is uploaded again rather than trusted forever.
  local probe = ssh({ 'uname -m; test -x ' .. core_q .. ' && cat ' .. marker_q .. ' 2>/dev/null' })
  local lines = vim.split(probe or "", "\n", { plain = true })
  arch = (lines[1] or ""):match("(%S+)") or arch or "x86_64"
  remote_sha = (lines[2] or ""):match("(%x+)") or ""
  local triple = ARCH_TRIPLE[arch]
  if not triple then
    vim.notify("jupynvim: unsupported remote arch '" .. arch .. "' on " .. alias ..
               " - deploy jupynvim-core manually (profile.core_path)", vim.log.levels.WARN)
    return
  end
  local local_bin, local_sha
  if have and have.triple == triple then
    local_bin, local_sha = have.bin, have.sha
  else
    local_bin, local_sha = local_artifact(triple)
  end
  if not local_bin or not local_sha then return end
  if remote_sha == local_sha then                  -- already current
    M._deploy_record_set(alias, arch, local_sha, profile.host, core_path)
    return
  end

  vim.notify("jupynvim: uploading backend to " .. alias .. " ...", vim.log.levels.INFO)
  -- Stream the binary to a temp path, chmod, atomically move into place, then
  -- write the sha marker. Quoted-$HOME paths expand on the remote shell.
  local remote_cmd = string.format(
    "mkdir -p %s && cat > %s.up && chmod +x %s.up && mv -f %s.up %s",
    dir_q, core_q, core_q, core_q, core_q)
  local data = io.open(local_bin, "rb")
  if not data then return end
  local bytes = data:read("*a"); data:close()
  local _, code = ssh({ remote_cmd }, bytes)
  if code ~= 0 then
    vim.notify("jupynvim: binary upload to " .. alias .. " failed (exit " .. code .. ")", vim.log.levels.ERROR)
    return
  end
  ssh({ "printf %s " .. vim.fn.shellescape(local_sha) .. " > " .. marker_q })
  M._deploy_record_set(alias, arch, local_sha, profile.host, core_path)
  vim.notify("jupynvim: backend updated on " .. alias .. " (" .. local_sha:sub(1, 12) .. ")",
             vim.log.levels.INFO)
end

-- Multi-client storage. Keyed by alias ("local" for the default local backend,
-- or any user-defined remote alias from M.config.remote). Lets you have a
-- local notebook AND multiple remote notebooks open simultaneously, each
-- routed to the right backend by their buffer's stored alias.
M.clients = M.clients or {}

-- Internal: spawn a backend process with the given cmd vector and wire it up
-- with TTY attach + event handlers. Stores in M.clients[alias] for routing.
-- `trust` is set when the verify this spawn follows took the deploy record's
-- word with no probe. Spawns until the next verify share it.
local function spawn_client(cmd_vec, alias, trust)
  Log.info(string.format("spawning core (%s): %s", alias, table.concat(cmd_vec, " ")))
  local client
  client = RPC.spawn({
    cmd = cmd_vec,
    env = vim.tbl_extend("force", vim.fn.environ(), {
      JUPYNVIM_LOG = M.config.log_level,
    }),
    on_exit = function(code)
      -- :JupynvimUseJob and a reconnect stop the old backend and spawn the
      -- new one at once. The old one's exit arrives after, and must not
      -- take the new one out of routing.
      if M.clients[alias] == client then M.clients[alias] = nil end
      if alias == "local" and M.client == client then M.client = nil end
      -- Its executions died with it: the cells of the runs it took are
      -- released, whichever backend is registered now.
      local okr, rerr = pcall(M._release_client_cells, client)
      if not okr then Log.warn("releasing the cells of an exited backend: " .. tostring(rerr)) end
      -- The kernels the kernel API (jupynvim.api) started on it are gone too.
      local api = package.loaded["jupynvim.api.kernel"]
      if api then
        local oka, aerr = pcall(api._on_client_exit, client)
        if not oka then Log.warn("jupynvim.api: an exited backend: " .. tostring(aerr)) end
      end
      -- A remote backend that died before it ever answered did not start.
      -- That counts against the deploy record only when the spawn rested on
      -- the record alone: 127 for a binary gone, 126 for another arch. After
      -- a probe found the binary, or once any backend under the same verify
      -- answered, an early death is srun rejecting a job, a failing setup_cmd,
      -- which exits 127 too for a command the login shell lacks, or ssh's own
      -- 255, and dropping the record put the 20-50s probe back on every
      -- later connect. A backend that answered and later exits says nothing
      -- about the binary either.
      if alias ~= "local" and code ~= 0 and not (client and client.heard) then
        local trusted = trust ~= nil
        for _, c in ipairs(trust and trust.spawns or {}) do
          if c.heard then trusted = false; break end
        end
        if trusted and code ~= 255 then
          pcall(M._deploy_record_clear, alias)
        end
        if M._binary_verified then M._binary_verified[alias] = nil end
      end
      vim.schedule(function()
        vim.notify(string.format("jupynvim-core (%s) exited (code=%s)", alias, tostring(code)),
                   vim.log.levels.WARN)
      end)
    end,
  })
  if trust then table.insert(trust.spawns, client) end
  -- A second notebook may open while Image.attach waits for the backend.
  M.clients[alias] = client
  if alias == "local" then M.client = client end
  -- The handlers go on with the registration: a notebook opened during that
  -- wait starts its kernel through this client, and a notification that
  -- finds no handler is dropped ("installing ipykernel...", its first
  -- events). `client` goes along, so an event counts only for the notebooks
  -- it owns.
  client:on("cell_event", function(args)
    local p = args[1] or args
    M._handle_cell_event(p, client)
  end)
  client:on("widget_event", function(args)
    require("jupynvim.notebook.widgets").handle_event(args[1] or args)
  end)
  -- The kernel API hears the notes of its own kernels, when it is loaded:
  -- the outputs and the end of a run, and what happens to a kernel.
  client:on("code_event", function(args)
    local api = package.loaded["jupynvim.api.kernel"]
    if not api then return end
    local oka, aerr = pcall(api._on_code_event, args[1] or args, client)
    if not oka then Log.warn("jupynvim.api: a code_event: " .. tostring(aerr)) end
  end)
  client:on("kernel_event", function(args)
    local p = args[1] or args
    local api = package.loaded["jupynvim.api.kernel"]
    if api then
      local oka, aerr = pcall(api._on_kernel_event, p, client)
      if not oka then Log.warn("jupynvim.api: a kernel_event: " .. tostring(aerr)) end
    end
    -- The state notes belong to the API: the notebook layer only logged
    -- them, after a vim.inspect of each.
    local ev = type(p) == "table" and p.event or nil
    local kind = type(ev) == "table" and ev.kind or nil
    if kind == "status" or kind == "started" or kind == "stopped" then return end
    M._handle_kernel_event(p, client)
  end)
  -- Backend-initiated user-facing messages (e.g. "installing ipykernel into
  -- this env..." during a first-use kernel start).
  client:on("user_message", function(args)
    local p = args[1] or args
    local lvl = ({ info = vim.log.levels.INFO, warn = vim.log.levels.WARN,
                   error = vim.log.levels.ERROR })[p.level or "info"] or vim.log.levels.INFO
    vim.notify("jupynvim: " .. tostring(p.text or ""), lvl)
  end)
  -- Native Kitty graphics. Only the local backend can write to this terminal,
  -- so only it is attached. Once a terminal UI has been attached, Image.attach
  -- encodes every escape in Lua and writes it through the UI with
  -- nvim_ui_send (Neovim 0.12+) or on the editor's stderr (Neovim 0.11); the
  -- backend is only told not to write, and no tty is probed. In an editor
  -- that never had one (headless), or on Neovim 0.11 one whose stderr is not
  -- a terminal, the backend's local mode on tty_path is tried first; when it
  -- cannot open it (an editor with no controlling tty) the escapes are
  -- encoded in Lua as well and written on the fallback path. Either way
  -- nothing is written while no terminal shows the editor.
  local tty_path = vim.env.JUPYNVIM_TTY or "/dev/tty"
  -- A remote backend never becomes the image writer: every notebook's images
  -- would then go through it and stop with it. It is only told not to write,
  -- without waiting for the answer (two blocking round trips over SSH before).
  if alias == "local" then
    Image.attach(client, tty_path)
  else
    Image.attach_remote(client)
  end

  return client
end

-- M.client_for is defined below after the SSH helpers are declared (Lua
-- needs `resolve` and `build_ssh_cmd` to be in scope at definition time).

function M._ensure_client()
  if M.client and M.client.job then return M.client end
  M.client = spawn_client({ locate_core() }, "local")
  return M.client
end

-- The backend a notebook's operations go to, spawned when it is not running:
-- a remote notebook (nb.alias set) its own remote, a local one the local
-- backend. Every per-notebook request goes through this or _live_client,
-- never through M.client, which is the local backend only.
function M._nb_client(nb)
  if nb and nb.alias then return M.client_for(nb.alias) end
  return M._ensure_client()
end

-- The notebook's own backend only while it runs, else nil. Closing a session
-- as its buffer goes and asking the kernel for completions use this: neither
-- is worth spawning a backend for, least of all a remote one over SSH.
function M._live_client(nb)
  if not nb then return nil end
  local cl
  if nb.alias then cl = M.clients[nb.alias] else cl = M.client end
  if cl and cl.job then return cl end
  return nil
end

-- ControlMaster socket path for an alias. Multiplexed SSH: run
-- `:JupynvimConnect <alias>` once to authenticate interactively (password,
-- 2FA, etc); subsequent ssh commands reuse the socket and skip auth.
control_path = function(alias)
  if not alias or alias == "" then return nil end
  local dir = vim.fn.stdpath("cache") .. "/jupynvim"
  vim.fn.mkdir(dir, "p")
  return dir .. "/cm-" .. alias
end

-- Resolve a possibly-function spec field. Functions can read env, prompt
-- the user, etc. at spawn time: useful for dynamic slurm jobids, cloud
-- tokens, anything that varies between calls.
function M._resolve(field, spec)
  if type(field) == "function" then return field(spec) end
  return field
end

-- ssh options that make a hung/dead connection FAIL FAST instead of blocking
-- nvim forever. Without these, a timed-out compute node freezes the editor on
-- the blocking vim.fn.system ssh calls (master_alive, binary upload, etc).
-- ConnectTimeout caps the initial connect; ServerAlive* drops a silent-dead
-- session in ~15s. Inserted into every ssh invocation.
local SSH_TIMEOUT_OPTS = {
  "-o", "ConnectTimeout=10",
  "-o", "ServerAliveInterval=5",
  "-o", "ServerAliveCountMax=3",
}
ssh_base = function(cp, host)
  local c = { "ssh", "-T", "-o", "BatchMode=yes" }
  for _, o in ipairs(SSH_TIMEOUT_OPTS) do table.insert(c, o) end
  if cp then table.insert(c, "-o"); table.insert(c, "ControlPath=" .. cp) end
  if host then table.insert(c, host) end
  return c
end

-- Build an SSH command vector that spawns jupynvim-core on a remote host.
-- spec.host: "user@host" passed to ssh (or an alias from ~/.ssh/config).
-- spec.core_path: remote path to jupynvim-core
--   (default "~/.local/bin/jupynvim-core", where auto-upload deploys it).
-- spec.ssh_args: extra args appended after `ssh` (e.g. ProxyJump). Optional.
--   Can be a function returning the array.
-- spec.slurm: if set, prepended to the remote command. Typical:
--   slurm = "srun -p GPU-shared --gpus 1 -t 02:00:00"
-- Can be a function returning the string, useful for attaching to an
-- existing job whose ID isn't known until call time:
--   slurm = function()
--     local jid = vim.env.PSC_JOBID or vim.fn.input("Job ID: ")
--     return ("srun --jobid=%s --overlap --unbuffered"):format(jid)
--   end
function M._build_ssh_cmd(spec)
  -- -T raw stdio (msgpack), BatchMode no prompts, timeout opts fail fast,
  -- ControlPath reuses the :JupynvimConnect master (or makes a fresh conn).
  local cp = control_path(spec.label or spec.host)
  local cmd = ssh_base(cp, nil)  -- host appended after ssh_args
  local ssh_args = M._resolve(spec.ssh_args, spec) or {}
  for _, a in ipairs(ssh_args) do table.insert(cmd, a) end
  table.insert(cmd, spec.host)
  local remote_cmd = spec.core_path or "~/.local/bin/jupynvim-core"
  -- Environment setup before the backend starts (runs INSIDE the slurm step
  -- when one is active, i.e. on the compute node). A login bash sources the
  -- cluster's profile so `module` exists; the backend then inherits the
  -- prepared PATH/env, which kernels, LSP servers, and terminals all reuse.
  --   remote = { psc = { setup_cmd = "module load anaconda3" } }
  local setup = M._resolve(spec.setup_cmd, spec)
  if type(setup) == "string" and setup ~= "" then
    remote_cmd = "bash -lc " .. vim.fn.shellescape(setup .. " && exec " .. remote_cmd)
  end
  -- Slurm wrapping: only honor (a) the :JupynvimUseJob cache or (b) a
  -- static `slurm = "..."` string in the profile. Function-valued slurm
  -- fields are intentionally IGNORED here: calling them from inside the
  -- BufReadCmd that triggered the spawn would block on vim.fn.input with
  -- no visible prompt. For dynamic per-spawn slurm, use :JupynvimUseJob.
  local slurm
  if M._slurm_cache and spec.label and M._slurm_cache[spec.label] then
    slurm = M._slurm_cache[spec.label]
  elseif type(spec.slurm) == "string" and spec.slurm ~= "" then
    slurm = spec.slurm
  end
  if slurm then
    remote_cmd = slurm .. " " .. remote_cmd
  end
  -- `exec` keeps backend's stdio identical to ssh's stdio (no shell wrapper
  -- buffering in between). When slurm is involved the exec applies to srun
  -- which itself execs the job step.
  table.insert(cmd, "exec " .. remote_cmd)
  return cmd
end

-- Get or spawn the client for an alias.
--   nil / "" / "local"  → the default local backend (M.client)
--   <other>             → looks up M.config.remote[<alias>], spawns via SSH
--                         (or profile.transport_cmd), caches in M.clients
-- Multiple remote aliases coexist: each gets its own subprocess + msgpack
-- session, routed to whichever buffer's `b:jupynvim_alias` matches.
function M.client_for(alias)
  if alias == nil or alias == "" or alias == "local" then
    if M.client and M.client.job then return M.client end
    M.client = spawn_client({ locate_core() }, "local")
    return M.client
  end
  local existing = M.clients[alias]
  if existing and existing.job then return existing end
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    error("jupynvim: no remote profile '" .. alias .. "'")
  end
  -- Auto-upload the cross-built linux binary if the remote copy is stale.
  -- Once per session per alias (cleared on disconnect). Synchronous so the
  -- spawn below uses the fresh binary.
  M._binary_verified = M._binary_verified or {}
  if not M._binary_verified[alias] then
    local okp, trusted = pcall(ensure_remote_binary, alias, profile)
    -- set when this verify rests on the deploy record alone, with no probe
    M._record_trusted = M._record_trusted or {}
    M._record_trusted[alias] = (okp and trusted == true) and { spawns = {} } or nil
    M._binary_verified[alias] = true
  end
  -- Attach alias as `label` so build_ssh_cmd can find the cached slurm string.
  local spec = vim.tbl_extend("force", {}, profile, { label = alias })
  local cmd = M._resolve(spec.transport_cmd, spec) or M._build_ssh_cmd(spec)
  return spawn_client(cmd, alias, M._record_trusted and M._record_trusted[alias])
end

-- Make a remote alias the active session (the explorer, terminal and picker
-- keys follow it) and return its backend, reusing the one :JupynvimConnect
-- started. Accepts either an alias string or a spec table (the latter must
-- include `label` or `host` for lookup). M.client stays the local backend: a
-- notebook goes to the backend its own alias names, never to the one used
-- last, so a remote open no longer sends later local opens to the remote.
function M.use_remote(alias_or_spec)
  local alias, spec
  if type(alias_or_spec) == "string" then
    alias = alias_or_spec
    spec = M.config.remote and M.config.remote[alias]
  else
    spec = alias_or_spec
    alias = spec.label or spec.host
  end
  assert(spec and spec.host, "use_remote: profile not found or missing host")
  -- Only treat named-profile aliases as the "active" explorer target
  -- (one-off user@host specs aren't in M.config.remote).
  if M.config.remote and M.config.remote[alias] then M._set_active_alias(alias) end
  return M.client_for(alias)  -- reuse existing alive client
end

-- Is the ControlMaster for this alias alive?
master_alive = function(alias, profile)
  local cp = control_path(alias)
  if not cp then return false end
  -- `ssh -O check` is local (queries the control socket), fast, no network.
  vim.fn.system({ "ssh", "-O", "check", "-o", "ControlPath=" .. cp, profile.host })
  return vim.v.shell_error == 0
end

-- Hosts declared in ~/.ssh/config (incl. Include files): the natural home of
-- AWS/GCP boxes (`gcloud compute config-ssh`, ProxyCommand/IAP entries, EC2
-- aliases). Wildcard patterns are skipped. Best-effort parse.
-- Parse ~/.ssh/config (incl. Include files) into { {name, hostname}, ... }.
-- hostname is the block's HostName when present (used for deduping aliases
-- that point at the same machine).
local function ssh_config_hosts_full()
  local entries, seen = {}, {}
  local function parse(path, depth)
    if depth > 3 then return end
    local f = io.open(path, "r")
    if not f then return end
    local block = {}  -- entries from the current Host line, awaiting HostName
    for line in f:lines() do
      local inc = line:match("^%s*[Ii]nclude%s+(.+)$")
      local hs = not inc and line:match("^%s*[Hh]ost%s+(.+)$") or nil
      local hn = not inc and not hs and line:match("^%s*[Hh]ost[Nn]ame%s+(%S+)") or nil
      if inc then
        for _, pat in ipairs(vim.split(inc, "%s+", { trimempty = true })) do
          if not pat:match("^[/~]") then pat = "~/.ssh/" .. pat end
          for _, p in ipairs(vim.fn.glob(vim.fn.expand(pat), true, true)) do
            parse(p, depth + 1)
          end
        end
      elseif hs then
        block = {}
        for _, h in ipairs(vim.split(hs, "%s+", { trimempty = true })) do
          if not h:match("[%*%?!]") and not seen[h] then
            seen[h] = true
            local e = { name = h, hostname = h }
            table.insert(entries, e)
            table.insert(block, e)
          end
        end
      elseif hn then
        for _, e in ipairs(block) do e.hostname = hn end
      end
    end
    f:close()
  end
  parse(vim.fn.expand("~/.ssh/config"), 0)
  table.sort(entries, function(a, b)
    if #a.name ~= #b.name then return #a.name < #b.name end  -- shortest alias first
    return a.name < b.name
  end)
  return entries
end

local function ssh_config_hosts()
  local names = {}
  for _, e in ipairs(ssh_config_hosts_full()) do table.insert(names, e.name) end
  table.sort(names)
  return names
end
M._ssh_config_hosts = ssh_config_hosts  -- exposed for the :JupynvimConnect completion

-- Hosts nobody means as a jupynvim target (git hosting etc) are hidden from the
-- chooser, still accepted if typed explicitly.
local SSH_HOST_NOISE = {
  ["github.com"] = true, ["ssh.github.com"] = true, ["gitlab.com"] = true,
  ["bitbucket.org"] = true, ["codeberg.org"] = true, ["aur.archlinux.org"] = true,
}

-- Interactive connection chooser: configured jupynvim profiles, then hosts
-- from ~/.ssh/config, then "new connection". So AWS + GCP + PSC (and any mix
-- of accounts) coexist: each is one entry; pick or type one on the fly.
-- Build the chooser entries. Profiles first, then ssh-config hosts with the
-- noise removed: git-hosting hosts hidden, aliases pointing at a machine a
-- profile already covers hidden, and multiple aliases for the SAME machine
-- (e.g. `gcp` + gcloud's generated `instance-...` entry) collapsed to the
-- shortest one. Keeps the list to one entry per real target.
-- Filtered, deduped connect targets: { {kind="profile"|"ssh", name=, host=} }.
-- Shared by the chooser AND the :JupynvimConnect tab-completion so both show
-- one entry per real machine.
function M._connect_targets()
  local out = {}
  local profile_hostnames = {}
  local function strip_user(h) return (tostring(h):gsub("^[^@]+@", "")) end
  local names = {}
  for name, _ in pairs(M.config.remote or {}) do table.insert(names, name) end
  table.sort(names)
  for _, name in ipairs(names) do
    local prof = M.config.remote[name]
    profile_hostnames[strip_user(prof.host or "")] = true
    table.insert(out, { kind = "profile", name = name, host = prof.host })
  end
  local seen_machine = {}
  for _, e in ipairs(ssh_config_hosts_full()) do  -- shortest-alias-first order
    local machine = e.hostname or e.name
    if not SSH_HOST_NOISE[e.name]
       and not (M.config.remote or {})[e.name]
       and not profile_hostnames[e.name]
       and not profile_hostnames[machine]
       and not seen_machine[machine] then
      seen_machine[machine] = true
      table.insert(out, { kind = "ssh", name = e.name })
    end
  end
  return out
end

function M._connect_items()
  local items = {}
  for _, t in ipairs(M._connect_targets()) do
    if t.kind == "profile" then
      table.insert(items, {
        label = t.name .. "  (" .. (t.host or "?") .. ")",
        run = function() M.connect(t.name) end,
      })
    else
      table.insert(items, {
        label = "ssh: " .. t.name .. "  (~/.ssh/config)",
        run = function() M.connect_adhoc(t.name) end,
      })
    end
  end
  table.insert(items, {
    label = "new connection (user@host) ...",
    run = function()
      vim.ui.input({ prompt = "user@host: " }, function(host)
        if host and host ~= "" then M.connect_adhoc(vim.trim(host)) end
      end)
    end,
  })
  return items
end

function M.connect_choose()
  local items = M._connect_items()
  vim.ui.select(items, {
    prompt = "jupynvim: connect to",
    format_item = function(it) return it.label end,
  }, function(choice)
    if choice then choice.run() end
  end)
end

-- A session-scoped profile for an arbitrary user@host with no pre-declared
-- profile (alias = sanitized host string) with the default core_path;
-- everything (auto binary upload, explorer, LSP, terminal) works the same.
-- Add it under config.remote to make it permanent. Returns the alias.
function M._adhoc_profile(host)
  local alias = host:gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", "")
  if alias == "" then alias = "adhoc" end
  M.config.remote = M.config.remote or {}
  if not M.config.remote[alias] then
    M.config.remote[alias] = { host = host, core_path = "~/.local/bin/jupynvim-core" }
    vim.notify(("jupynvim: session profile '%s' -> %s\n  add to config.remote to persist"):format(alias, host),
      vim.log.levels.INFO)
  end
  return alias
end

-- Connect to an arbitrary user@host through a session profile.
function M.connect_adhoc(host)
  M.connect(M._adhoc_profile(host))
end

-- Open an interactive SSH ControlMaster session in a terminal split. After
-- you authenticate (password, 2FA, key passphrase), the connection persists
-- as a multiplexed socket. Subsequent :JupynvimOpenRemote calls reuse it
-- without prompting. Similar to VSCode's "Connect to Host" flow.
--
-- Idempotent: if master is already alive, returns early. If a stale socket
-- file exists (master died but file remained), cleans up before reconnecting.
function M.connect(alias)
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    vim.notify("jupynvim: no remote profile '" .. tostring(alias) .. "'", vim.log.levels.ERROR)
    return
  end
  -- Connect always spawns the backend on the login node (no slurm wrap).
  -- File ops, browsing, editing, search, terminal all happen on cheap CPU
  -- resources and don't need a compute allocation. Use :JupynvimUseJob
  -- separately when you want subsequent backend spawns to attach to a
  -- specific slurm job (for kernel execution on GPU/compute nodes).
  local cp = control_path(alias)
  if master_alive(alias, profile) then
    -- Already connected. Restart the backend so an explicit :JupynvimConnect
    -- always picks up a fresh binary: stop the (possibly stale) backend
    -- process and clear the per-session upload guard, so the next client_for
    -- re-verifies/uploads and respawns. The ControlMaster (auth) stays up, so
    -- no re-auth. Without this, a backend started before a rebuild keeps
    -- serving old code ("unknown method 'run'").
    local existing = M.clients[alias]
    if existing then pcall(function() existing:stop() end); M.clients[alias] = nil end
    if M._binary_verified then M._binary_verified[alias] = nil end
    -- and a home the old one could not say is asked of the new one
    M._remote_homes[alias] = nil
    M.remote_browse(alias)
    return
  end
  -- Clean up stale socket file if any (master died without cleanup)
  vim.fn.system({ "rm", "-f", cp })

  -- -N: no remote command, just hold the connection open for multiplexing.
  -- ControlMaster=yes: create the socket. ControlPersist=4h: keep it for 4
  -- hours after the foreground exits (ssh detaches to background after auth).
  local args = { "ssh", "-N",
                 "-o", "ControlMaster=yes",
                 "-o", "ControlPath=" .. cp,
                 "-o", "ControlPersist=4h" }
  local ssh_args = M._resolve(profile.ssh_args, profile) or {}
  for _, a in ipairs(ssh_args) do table.insert(args, a) end
  table.insert(args, profile.host)
  local term_buf
  vim.cmd("botright 15split")
  vim.cmd("enew")
  term_buf = vim.api.nvim_get_current_buf()
  vim.bo[term_buf].buflisted = false  -- keep the auth terminal out of the bufferline
  -- termopen() was deprecated in 0.11. term=true is the same call underneath:
  -- same pty, same on_exit signature, same exit code. The pty matters here,
  -- the password and Duo prompts only appear on a real tty.
  vim.fn.jobstart(args, {
    term = true,
    on_exit = function(_, code)
      vim.schedule(function()
        -- Always close the auth terminal on clean exit (code 0). With
        -- ControlPersist, the ssh foreground exits as soon as the master
        -- forks to background, and that's the success signal. If auth
        -- actually failed, code != 0 and we leave the terminal up.
        if code == 0 then
          if term_buf and vim.api.nvim_buf_is_valid(term_buf) then
            -- Close the auth split's WINDOW first: deleting only the buffer
            -- leaves the window open on a fresh [No Name] buffer (the stray
            -- bottom strip after login).
            for _, w in ipairs(vim.api.nvim_list_wins()) do
              if vim.api.nvim_win_get_buf(w) == term_buf
                 and #vim.api.nvim_list_wins() > 1 then
                pcall(vim.api.nvim_win_close, w, true)
              end
            end
            pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
          end
          -- Poll briefly for master to appear (FSEvent race after fork).
          local deadline = vim.uv.hrtime() + 3e9  -- 3 seconds
          local function check()
            if master_alive(alias, profile) then
              vim.notify("jupynvim: " .. alias .. " connected", vim.log.levels.INFO)
              M.remote_browse(alias)
            elseif vim.uv.hrtime() < deadline then
              vim.defer_fn(check, 200)
            else
              vim.notify("jupynvim: " .. alias .. " auth exited 0 but master not detected",
                         vim.log.levels.WARN)
            end
          end
          check()
        else
          vim.notify("jupynvim: " .. alias .. " connect failed (code=" .. code .. ")",
                     vim.log.levels.WARN)
        end
      end)
    end,
  })
  -- Drop straight into terminal-insert mode so the password prompt is
  -- immediately typeable. Without this the split is in NORMAL mode: keys do
  -- vim motions, nothing reaches ssh, and the prompt looks frozen.
  vim.cmd("startinsert")
  vim.notify("jupynvim: authenticate " .. alias .. " in the terminal split below"
             .. " (type password; press i if you clicked away)",
             vim.log.levels.INFO)
end

-- Explicitly route future backend spawns for an alias through an existing
-- slurm job (so kernels land on the compute node you've already allocated).
-- Without this, backends spawn on the login node.
--
--   :JupynvimUseJob psc 40962291  -- attach to running job
--   :JupynvimUseJob psc           -- clear; back to login node
--
-- Takes effect on the NEXT backend spawn for that alias. If a backend is
-- already running, run :JupynvimReconnect <alias> (TODO) or restart nvim.
function M.use_job(alias, jobid)
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    vim.notify("jupynvim: no remote profile '" .. tostring(alias) .. "'", vim.log.levels.ERROR)
    return
  end
  M._slurm_cache = M._slurm_cache or {}
  if not jobid or jobid == "" then
    M._slurm_cache[alias] = nil
  else
    -- --unbuffered is critical: without it srun block-buffers the task's
    -- stdout when it's a pipe (our case, no TTY), so the backend's
    -- length-prefixed msgpack response frames sit in srun's buffer and
    -- never reach the frontend → every RPC times out. --unbuffered
    -- forwards task output immediately.
    M._slurm_cache[alias] = string.format("srun --jobid=%s --overlap --unbuffered", jobid)
  end
  local desc = jobid and ("job " .. jobid) or "login node (no slurm)"

  -- Tear down any existing backend for this alias so the new slurm wrap takes effect.
  local existing = M.clients[alias]
  if existing and existing.job then
    pcall(function() existing:stop() end)
    M.clients[alias] = nil
  end
  -- the next backend is asked its home again
  M._remote_homes[alias] = nil

  -- If there's no live SSH master, do a full connect (auth terminal + spawn);
  -- otherwise just spawn the backend through the existing master.
  if not master_alive(alias, profile) then
    M.connect(alias)  -- async: prompts auth, opens browser when ready
    vim.notify(string.format("jupynvim: %s -> %s (connecting)", alias, desc),
               vim.log.levels.INFO)
    return
  end

  -- Master is alive: spawn backend and refresh browser
  local ok = pcall(function() M.client_for(alias) end)
  if not ok then
    vim.notify("jupynvim: " .. alias .. " respawn failed; try :JupynvimConnect " .. alias,
               vim.log.levels.WARN)
    return
  end
  -- New backend → the cached tree is stale; drop it and (re)open the explorer.
  require("jupynvim.remote.explorer").reset(alias)
  M._set_active_alias(alias)
  M.remote_browse(alias)
  vim.notify(string.format("jupynvim: %s -> %s", alias, desc), vim.log.levels.INFO)
end

-- Tear down the ControlMaster socket for an alias, forcing the next
-- :JupynvimOpenRemote to re-authenticate.
function M.disconnect(alias)
  local profile = M.config.remote and M.config.remote[alias]
  -- ssh-config aliases (ad-hoc connects) have no declared profile, and the
  -- control master survives nvim restarts (ControlPersist), so disconnect
  -- must work without having connected THIS session: the alias itself is a
  -- valid ssh destination.
  if not profile then
    profile = { host = alias }
  end
  local cp = control_path(alias)
  if not cp then return end
  vim.fn.system({ "ssh", "-O", "exit", "-o", "ControlPath=" .. cp, profile.host })
  vim.fn.system({ "rm", "-f", cp })  -- always clean up file even if -O exit failed
  -- Drop the backend client + cached explorer tree; revert explorer to local.
  local cl = M.clients[alias]
  if cl then pcall(function() cl:stop() end); M.clients[alias] = nil end
  pcall(function() require("jupynvim.remote.explorer").reset(alias) end)
  if M._active_alias == alias then M._set_active_alias(nil) end
  M._session_cwd[alias] = nil
  M._resolved_home[alias] = nil
  M._remote_homes[alias] = nil
  if M._binary_verified then M._binary_verified[alias] = nil end
  -- and the next connect checks the remote binary again
  pcall(M._deploy_record_clear, alias)
  vim.notify("jupynvim: " .. alias .. " control socket closed")
end

-- Open the tree-style remote file explorer (lua/jupynvim/remote_explorer.lua)
-- for `alias`, rooted at `subpath` (default remote $HOME). snacks/LazyVim-style
-- sidebar: icons + indented tree, <CR>/l expand-or-open, h collapse, a/d/r
-- create/delete/rename, R refresh, q close. Notebooks open via the notebook
-- flow; other files via the jupynvim:// URI scheme.
function M.remote_browse(alias, subpath, opts)
  local profile = M.config.remote and M.config.remote[alias]
  if not profile then
    vim.notify("jupynvim: no remote profile '" .. tostring(alias or "?") .. "'", vim.log.levels.ERROR)
    return
  end
  -- Custom transports (transport_cmd) don't use an SSH ControlMaster; the
  -- master check only applies to plain ssh profiles. A backend that runs for
  -- the alias is a working connection already (key login needs no master),
  -- so the check is only for when none runs.
  local live = M.clients[alias]
  if not profile.transport_cmd and not (live and live.job) and not master_alive(alias, profile) then
    vim.notify("jupynvim: " .. alias .. " not connected; run :JupynvimConnect " .. alias .. " first",
               vim.log.levels.WARN)
    return
  end
  M._set_active_alias(alias)
  -- Pass nil (not "~") when no subpath: the explorer then KEEPS its current root
  -- across a close/reopen toggle (only a first-ever open with no state falls
  -- back to "~"). Passing "~" here reset a :JupynvimRemoteCd'd root every toggle.
  local subroot = (subpath ~= nil and subpath ~= "") and subpath or nil
  require("jupynvim.remote.explorer").open(alias, subroot, opts)
end
end

return Connect
