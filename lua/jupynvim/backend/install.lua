-- Download prebuilt jupynvim-core binary from GitHub releases.
--
-- Used by the lazy.nvim `build` hook, a vim.pack or mini.deps install hook,
-- :JupynvimInstall, and the install on first use when the binary is missing,
-- so users don't need a Rust toolchain. Falls back to cargo build when the
-- platform is unsupported, the binary isn't published for the current tag,
-- or the download fails.
--
-- Every asset is used only when its signature (<asset>.sig, from the same
-- release) verifies with ssh-keygen against a key in the plugin's own
-- keys/allowed_signers; a missing or bad signature, or a machine that
-- cannot check one, refuses it before it is used.
--
-- The in-process library (libjupynvim) comes with the same install: the
-- same release and the same signature check, then a check in a Neovim of
-- its own that it loads here before it is renamed into place. It is
-- optional, so nothing about it ever fails the install of the core. So does
-- the web engine's helper (jupynvim-web): the same signature check, then a
-- run of its --version, which must report the plugin's version. No install
-- fetches a browser: headless Chrome comes only from :JupynvimWeb install
-- (web/chrome.lua).

local M = {}

local REPO = "sheng-tse/jupynvim"

-- Where every release asset is downloaded from: the GitHub release, or
-- JUPYNVIM_RELEASE_BASE (a mirror, a cluster without access to GitHub, or a
-- file:// release on disk), under which each tag is a directory.
function M._release_base()
  local base = os.getenv("JUPYNVIM_RELEASE_BASE")
  base = base and base:gsub("/+$", "") or ""
  if base ~= "" then return base end
  return ("https://github.com/%s/releases/download"):format(REPO)
end

-- The base when the installer may download from it, else nil and why. Over
-- plain http, or any other scheme curl knows, anyone on the path could read
-- and replace every download, so only https and file are used.
local BASE_SCHEMES = "JUPYNVIM_RELEASE_BASE must start with https:// or file://"
function M._release_base_ok()
  local base = M._release_base()
  local lower = base:lower()
  if lower:find("^https://") or lower:find("^file://") then return base end
  return nil, BASE_SCHEMES
end
-- Every installer curl: https or file only, and a redirect (GitHub's
-- release links redirect) to https only.
local PROTO = { "--proto", "=https,file", "--proto-redir", "=https" }
local function curl_argv(...)
  local argv = { "curl" }
  vim.list_extend(argv, PROTO)
  vim.list_extend(argv, { ... })
  return argv
end
-- What one M.run says goes through opts.say when the caller gives one (nil
-- outside such a run). The install a notebook's first open runs gives it:
-- each note is then said as a notice of that open, one line that fits the
-- message line with no hit-enter prompt, the whole line in :messages and
-- the log. FORMS are the note's shorter forms, longest first. A function
-- passed in, not a require of the module that says notices: a build hook
-- loads this file by path, before the plugin is on 'runtimepath'. With
-- none (:JupynvimInstall, a build hook) each note is said as it is.
local run_say
local function say(level, line, forms)
  if not (run_say and pcall(run_say, level, line, forms or { line })) then vim.notify(line, level) end
end

-- A base the installer refuses: one ERROR notice, nothing downloaded.
local function refuse_base(why)
  say(vim.log.levels.ERROR, ("jupynvim: %s (it is %s); nothing was downloaded"):format(why,
    tostring(os.getenv("JUPYNVIM_RELEASE_BASE"))), { "jupynvim: " .. why, "jupynvim: bad JUPYNVIM_RELEASE_BASE" })
end

-- The plugin directory this file sits in, found by walking up to the
-- plugin's own entry point. It is right for every layout: lazy.nvim,
-- vim.pack's site/pack/core/opt, packer, mini.deps, a manual clone.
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

-- What run() may be handed: lazy's plugin spec ({ dir }), vim.pack's
-- PackChanged data or mini.deps' hook params ({ path }), a path, or nothing.
-- Nothing used to mean ~/.local/share/nvim/lazy/jupynvim, which is wrong for
-- every other manager and even for lazy under NVIM_APPNAME.
local function resolve_dir(plugin)
  if type(plugin) == "string" and plugin ~= "" then return plugin end
  if type(plugin) == "table" and (plugin.dir or plugin.path) then
    return plugin.dir or plugin.path
  end
  return own_root()
end
M._resolve_dir = resolve_dir

-- The backend version this copy of the plugin was released with.
function M.source_version(plugin_dir)
  local f = io.open(plugin_dir .. "/core/Cargo.toml", "r")
  if not f then return nil end
  for line in f:lines() do
    local v = line:match('^version%s*=%s*"([^"]+)"')
    if v then f:close(); return v end
  end
  f:close()
  return nil
end

-- Release assets this machine can use, best first. Linux gets the static musl
-- build first: the glibc one is built on a current Ubuntu and needs a glibc
-- as new as that, which rules out most servers and HPC login nodes. Releases
-- before the musl build only have the glibc name, so it stays second. Linux
-- on arm64 (aarch64, or arm64 on some kernels) has only the static musl
-- build.
local PUBLISHED = {
  ["aarch64-apple-darwin"] = true,
  ["x86_64-unknown-linux-musl"] = true,
  ["x86_64-unknown-linux-gnu"] = true,
  ["aarch64-unknown-linux-musl"] = true,
}
local function detect_targets()
  local u = vim.uv.os_uname()
  local sys, mach = u.sysname, u.machine
  local want = {}
  if sys == "Darwin" and mach == "arm64" then
    want = { "aarch64-apple-darwin" }
  elseif sys == "Linux" and mach == "x86_64" then
    want = { "x86_64-unknown-linux-musl", "x86_64-unknown-linux-gnu" }
  elseif sys == "Linux" and (mach == "aarch64" or mach == "arm64") then
    want = { "aarch64-unknown-linux-musl" }
  end
  return vim.tbl_filter(function(t) return PUBLISHED[t] end, want)
end
local function detect_target() return detect_targets()[1] end

-- mkdir(dir, "p") for a directory another Neovim may be making at this
-- moment: mkdir stops with an error when another process makes a parent
-- first, so it tries once per level, each try getting at least one level
-- further. Returns true when the directory is there, else false and why.
function M._make_dir(dir)
  local why
  for _ = 0, select(2, dir:gsub("/", "")) do
    local ok, err = pcall(vim.fn.mkdir, dir, "p")
    if vim.fn.isdirectory(dir) == 1 then return true end
    why = ok and ("could not make " .. dir) or err
  end
  return false, why
end

-- A prebuilt that downloaded and verified but would not run here, remembered
-- per tag and target so the install on first use does not fetch it again in
-- every session. Build hooks and :JupynvimInstall try again regardless, and
-- one that then runs clears its entry.
local function failed_file() return vim.fn.stdpath("state") .. "/jupynvim/prebuilt_failed.json" end

-- The files the installer and the remote deploy keep in Neovim's state and
-- cache dirs (this one, and the deploy's record) are read and written by
-- these two. Only a regular file is read: opening a FIFO there would wait
-- for a writer that never comes, with Neovim on it, and a directory is no
-- file, so anything else reads as absent and the log names what it is, once
-- per path in a Neovim. The plugin may not be on 'runtimepath' yet (an
-- install hook loads this file by path); then there is no log to write.
local not_file_logged = {}
local function log_warn(msg)
  local ok, Log = pcall(require, "jupynvim.log")
  if ok and type(Log) == "table" and type(Log.warn) == "function" then pcall(Log.warn, msg) end
end
function M._kept_read(path)
  local st = vim.uv.fs_stat(path)
  if not st then return nil end
  if st.type ~= "file" then
    local what = path .. "\n" .. tostring(st.type)
    if not not_file_logged[what] then
      not_file_logged[what] = true
      log_warn(("%s is a %s, not a file: read as absent, and the next write replaces it"):format(path, tostring(st.type)))
    end
    return nil
  end
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end
-- Written whole under a name of its own in the same dir, then renamed over
-- `path`: a reader never sees half a file, and what is at `path` is
-- replaced, never opened, whatever it is. True, or false and why, with the
-- old file as it was and nothing left beside it.
function M._kept_write(path, text)
  local part = path .. "." .. vim.uv.os_getpid() .. ".tmp"
  -- what a killed Neovim of this pid left there, whatever it is
  if vim.uv.fs_lstat(part) then os.remove(part) end
  local f, oerr = io.open(part, "wb")
  if not f then return false, tostring(oerr) end
  -- a write can land in stdio's buffer only and fail at the flush inside
  -- close (a full disk), so both answers count
  local wrote, werr = f:write(text)
  local closed, cerr = f:close()
  if not (wrote and closed) then
    os.remove(part)
    return false, tostring(werr or cerr)
  end
  local moved, merr = os.rename(part, path)
  if not moved then
    os.remove(part)
    return false, tostring(merr)
  end
  return true
end

local function failed_load()
  local text = M._kept_read(failed_file())
  if not text then return {} end
  local ok, t = pcall(vim.json.decode, text)
  return (ok and type(t) == "table") and t or {}
end
local function failed_save(t)
  M._make_dir(vim.fn.stdpath("state") .. "/jupynvim")
  local ok, why = M._kept_write(failed_file(), vim.json.encode(t))
  if not ok then log_warn(("could not write %s: %s"):format(failed_file(), tostring(why))) end
end
M._failed_load, M._failed_save = failed_load, failed_save   -- for the tests
-- A verdict is a string, kept for the tag, or { reason, at, ttl } for one
-- that may change (a library the release does not publish yet), forgotten
-- ttl seconds after it was found. One from the future was found while the
-- clock was ahead (set wrong at boot, corrected since) and is forgotten
-- too: kept, it would hold until the clock caught up. Or { reason, ident }
-- for a library this machine could not check: it holds while the ssh-keygen
-- and the release keys it was found with are the ones here (_sig_identity
-- of `plugin_dir`, this plugin's unless given), so a machine whose
-- ssh-keygen or keys file changes is checked again at once.
M._now = os.time
M.LIB_RECHECK_S = 86400
function M.known_bad(tag, target, plugin_dir)
  local v = failed_load()[tag .. "|" .. target]
  if type(v) == "table" and v.ident ~= nil then
    local dir = plugin_dir or own_root()
    if type(v.ident) ~= "string" or type(v.reason) ~= "string" or not dir then return nil end
    return M._sig_identity(dir) == v.ident and v.reason or nil
  end
  if type(v) == "table" then
    local at, ttl = tonumber(v.at), tonumber(v.ttl)
    if not at or not ttl then return nil end
    local age = M._now() - at
    if age < 0 or age >= ttl then return nil end
    return v.reason
  end
  return v
end
local function remember_bad(key, reason, ttl, ident)
  local t = failed_load()
  t[key] = ident and { reason = reason, ident = ident }
    or ttl and { reason = reason, at = M._now(), ttl = ttl } or reason
  failed_save(t)
end
local function forget_bad(key)
  local t = failed_load()
  if t[key] then
    t[key] = nil
    failed_save(t)
  end
end

-- The release tag whose binary matches this copy. core/Cargo.toml names it
-- directly, and it works for copies that are not a git checkout. git describe
-- is the fallback: it walks up to ANY enclosing repository, so a copy vendored
-- into a dotfiles repo got that repo's tag and a 404.
local function detect_tag(plugin_dir)
  local v = M.source_version(plugin_dir)
  if v then return "v" .. v end
  local out = vim.fn.system({ "git", "-C", plugin_dir, "describe", "--tags", "--exact-match" })
  if vim.v.shell_error == 0 then return vim.trim(out) end
  out = vim.fn.system({ "git", "-C", plugin_dir, "describe", "--tags", "--abbrev=0" })
  if vim.v.shell_error == 0 then return vim.trim(out) end
  return nil
end

-- A cargo build leaves its metadata beside the binary, and one of the user's
-- own is never downloaded over. The build below, made because no prebuilt
-- ran here, is not theirs: it carries a stamp of the binary it installed,
-- which a later build of their own no longer matches. Without it, the
-- installer's own fallback turned the plugin into a build nothing updated.
local function stamp_of(bin)
  local st = vim.uv.fs_stat(bin)
  return st and ("%d:%d:%d"):format(st.size, st.mtime.sec, st.mtime.nsec) or nil
end
local function stamp_path(plugin_dir) return plugin_dir .. "/core/target/release/.jupynvim-installed" end
local function stamp_install(plugin_dir)
  local rel = plugin_dir .. "/core/target/release"
  if vim.fn.isdirectory(rel .. "/.fingerprint") ~= 1 then return end
  local f = io.open(stamp_path(plugin_dir), "w")
  if f then f:write(stamp_of(rel .. "/jupynvim-core") or "", "\n"); f:close() end
end
function M.is_dev_build(plugin_dir)
  local rel = plugin_dir .. "/core/target/release"
  if vim.fn.isdirectory(rel .. "/.fingerprint") ~= 1 then return false end
  local f = io.open(stamp_path(plugin_dir), "r")
  if not f then return true end
  local s = f:read("*l"); f:close()
  return s ~= stamp_of(rel .. "/jupynvim-core")
end

-- ── the in-process library (libjupynvim) ────────────────────────────────
-- Neovim loads it into its own process through LuaJIT's FFI, so there is
-- one per OS and CPU, linked against the C library Neovim uses: glibc on
-- Linux (2.17 symbols, so any glibc Linux from 2014 on), the system one on
-- macOS. Keyed by uname's sysname and machine.
local LIB_TARGETS = {
  ["Darwin arm64"]  = { target = "aarch64-apple-darwin",      ext = "dylib" },
  ["Darwin x86_64"] = { target = "x86_64-apple-darwin",       ext = "dylib" },
  ["Linux x86_64"]  = { target = "x86_64-unknown-linux-gnu",  ext = "so" },
  ["Linux aarch64"] = { target = "aarch64-unknown-linux-gnu", ext = "so" },
  ["Linux arm64"]   = { target = "aarch64-unknown-linux-gnu", ext = "so" },
}
local LIB_PUBLISHED = { "Darwin arm64", "Darwin x86_64", "Linux x86_64", "Linux aarch64" }
local function lib_copy(t) return t and { target = t.target, ext = t.ext } or nil end

-- This machine's library prebuilt, { target, ext }, or nil when none is made.
function M._lib_target()
  local u = vim.uv.os_uname()
  return lib_copy(LIB_TARGETS[u.sysname .. " " .. u.machine])
end
-- Every library prebuilt a release publishes.
function M._lib_targets_all()
  local all = {}
  for i, key in ipairs(LIB_PUBLISHED) do all[i] = lib_copy(LIB_TARGETS[key]) end
  return all
end
function M.lib_name()
  return vim.uv.os_uname().sysname == "Darwin" and "libjupynvim.dylib" or "libjupynvim.so"
end
-- Where cargo builds it and the installer puts it, next to jupynvim-core.
function M.lib_path(plugin_dir) return plugin_dir .. "/core/target/release/" .. M.lib_name() end
function M._lib_asset(t) return ("libjupynvim-%s.%s"):format(t.target, t.ext) end

-- The library's stamp: the version it was installed as, then the file's
-- size:mtime it was written for. Without a stamp the file is one you put
-- there, and it is left alone. A stamp the file does not match is an
-- install that did not finish, and the library is installed again.
local function lib_stamp_path(plugin_dir) return plugin_dir .. "/core/target/release/.libjupynvim-installed" end
local function lib_stamp_read(plugin_dir)
  local f = io.open(lib_stamp_path(plugin_dir), "r")
  if not f then return nil end
  local text = f:read("*a"); f:close()
  return text
end
-- Written whole under a name of its own and renamed in, so a reader never
-- sees half a stamp.
local function lib_stamp_write(plugin_dir, text)
  local path = lib_stamp_path(plugin_dir)
  local part = ("%s.%d"):format(path, vim.fn.getpid())
  local f = io.open(part, "w")
  if not f then return false end
  f:write(text); f:close()
  if not os.rename(part, path) then
    os.remove(part)
    return false
  end
  return true
end
local function lib_stamp_text(version, fp) return tostring(version) .. "\n" .. fp .. "\n" end
-- Stamp the library now at its place. Checked against the file after
-- writing: two Neovims finishing an install at the same moment both end up
-- describing the file that won.
local function stamp_lib(plugin_dir, version)
  local lib = M.lib_path(plugin_dir)
  for _ = 1, 5 do
    local fp = stamp_of(lib)
    if not fp or not lib_stamp_write(plugin_dir, lib_stamp_text(version, fp)) then return false end
    if stamp_of(lib) == fp then return true end
  end
  return false
end

-- The version the installer put there, or nil (no stamp, or a stamp the
-- file does not match).
function M.lib_installed_version(plugin_dir)
  local text = lib_stamp_read(plugin_dir)
  local version, fp = (text or ""):match("^([^\n]+)\n([^\n]+)")
  if not version then return nil end
  return stamp_of(M.lib_path(plugin_dir)) == fp and version or nil
end

-- Whether the installer can write the library's place: the nearest of its
-- directories that exists (the install makes the rest).
local function writable_dir(plugin_dir)
  for _, d in ipairs({ "/core/target/release", "/core/target", "/core" }) do
    local p = plugin_dir .. d
    if vim.uv.fs_stat(p) then return vim.uv.fs_access(p, "W") == true end
  end
  return false
end

-- Whether the installer should fetch the library, and why.
function M.lib_needs_install(plugin_dir, want)
  if not M._lib_target() then return false, "no library prebuilt is made for this platform" end
  if M.is_dev_build(plugin_dir) then return false, "a cargo build of yours builds it" end
  -- a system package or a store: the rename would fail in every session
  if not writable_dir(plugin_dir) then return false, "the plugin's directory is not writable" end
  local present = vim.uv.fs_stat(M.lib_path(plugin_dir)) ~= nil
  if present and not lib_stamp_read(plugin_dir) then return false, "a library you put there" end
  if not present then return true, "missing" end
  local have = M.lib_installed_version(plugin_dir)
  if not have then return true, "it changed after it was installed, or its install did not finish" end
  if want and have ~= want then return true, ("is v%s, the plugin is v%s"):format(have, want) end
  return false, "v" .. have .. " is installed"
end

-- After an install in this Neovim put the library in place: a loader that
-- already looked and found it missing (a :checkhealth, a first use) looks
-- again on its next use, so the install needs no restart. Only a loader
-- that is loaded already; the installer never loads it.
local function loader_look_again()
  local N = package.loaded["jupynvim.native"]
  if type(N) == "table" and type(N._forget_missing) == "function" then pcall(N._forget_missing) end
end

-- A cargo build, or the error that says why there is no core. `tag` names
-- the release the prebuilt was refused from (nil when there was none to
-- try: no prebuilt for this platform, no release tag).
local function build_from_source(plugin_dir, opts, why, tag)
  local of = tag and (" of " .. tag) or ""
  if opts.no_cargo then
    error(("jupynvim: could not install the prebuilt jupynvim-core%s (%s). " ..
      "Run :JupynvimInstall to build it with cargo, or set core_path."):format(of, why), 0)
  end
  if vim.fn.executable("cargo") ~= 1 then
    error(("jupynvim: no prebuilt jupynvim-core%s could be installed (%s) and cargo is " ..
      "not on PATH. Install a Rust toolchain and run :JupynvimInstall, or set core_path.")
      :format(of, why), 0)
  end
  local manifest = plugin_dir .. "/core/Cargo.toml"
  vim.notify("jupynvim: building from source via cargo (" .. why .. ")",
    vim.log.levels.INFO)
  local out = vim.fn.system({ "cargo", "build", "--release", "--manifest-path", manifest })
  if vim.v.shell_error ~= 0 then
    error(("jupynvim: cargo build failed: %s"):format(out))
  end
  stamp_install(plugin_dir)
  -- the workspace builds the library too; this build is the installer's,
  -- so a later release replaces it like any library the installer put there
  if vim.uv.fs_stat(M.lib_path(plugin_dir)) then
    stamp_lib(plugin_dir, M.source_version(plugin_dir))
    loader_look_again()
  end
end

-- The coroutine machinery of backend/async.lua when this code runs inside a
-- coroutine of it (the remote verify of a remote open, which waits for no
-- process), else nil. Read from package.loaded, never required: this file is
-- loaded by path (a build hook) where the plugin's other modules may not be
-- on the path, and no code runs in such a coroutine unless the module is
-- loaded.
local function async_verify()
  local A = package.loaded["jupynvim.backend.async"]
  if type(A) == "table" and type(A.in_async) == "function" and A.in_async() then return A end
  return nil
end

-- A process as vim.system(cmd, opts):wait(timeout) runs it, inside pcall:
-- ok and the result, or false and why it could not start. Inside the remote
-- verify it waits for nothing (async_verify).
local function run_process(cmd, opts, timeout)
  local A = async_verify()
  if A then return A.guarded(function() return A.system(cmd, opts, timeout) end) end
  return pcall(function() return vim.system(cmd, opts):wait(timeout) end)
end

-- sha256 of a file via shasum (macOS + most Linux) or sha256sum. nil if
-- neither answers: through vim.system, which a missing tool makes fail
-- (vim.fn.system raises E475 for it instead). Inside the remote verify that
-- runs with no wait (backend/async.lua) it waits for nothing either.
local function sha256_of(path)
  for _, cmd in ipairs({ { "shasum", "-a", "256", path }, { "sha256sum", path } }) do
    local ok, r = run_process(cmd, { text = true }, 30000)
    local hex = ok and r and r.code == 0 and (r.stdout or ""):match("^(%x+)")
    if hex then return hex:lower() end
  end
  return nil
end
M.sha256_of = sha256_of

-- ── release signatures ──────────────────────────────────────────────────
--
-- Every release asset is published with <asset>.sig, made by the release
-- job with ssh-keygen -Y sign -n jupynvim-release-<tag>. An asset is used
-- only when that signature verifies with ssh-keygen -Y verify against a key
-- in the plugin's own keys/allowed_signers. The tag is part of the
-- namespace, so a signed asset of another release does not pass as this
-- one's.

M.SIG_PRINCIPAL = "jupynvim-release"
M.SIG_NS_PREFIX = "jupynvim-release-"
M.ALLOWED_SIGNERS = "keys/allowed_signers"   -- relative to the plugin dir
M.SIG_TIMEOUT_MS = 30000
M.SIG_MAX_BYTES = 65536
-- A signature made once with a throwaway key whose private half was deleted.
-- It proves this ssh-keygen can check signatures at all (OpenSSH 8.1 or newer).
M.SIG_SELFTEST = {
  message   = "jupynvim signature self-test\n",
  principal = "jupynvim-selftest",
  namespace = "jupynvim-selftest",
  allowed   = "jupynvim-selftest ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDpAoRLe+nW+B5vTEHWxL8JzGQiQm9MrnFKP3YZGEZn+",
  body      = "U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgOkChEt76db4Hm9MQdbEvwnMZCJCb0yucUo/dhkYRmf4AAAARanVweW52aW0tc2VsZnRlc3QAAAAAAAAABnNoYTUxMgAAAFMAAAALc3NoLWVkMjU1MTkAAABAlpI7hqzznL6hWjc4X7Sz6yFT/sJ7LdinlfKHKVdm6fDqb9bN2rrb+s7JQXSd8PqgRS9NW6P/X1zShXxGrI2tAg==",
}

local ARMOR_BEGIN = "-----BEGIN SSH SIGNATURE-----"
local ARMOR_END = "-----END SSH SIGNATURE-----"

function M.sig_namespace(tag) return M.SIG_NS_PREFIX .. tag end

-- A signature body (base64, one line) in the armor ssh-keygen reads.
function M.armor(body) return ARMOR_BEGIN .. "\n" .. body .. "\n" .. ARMOR_END .. "\n" end

-- The base64 body of the armored signature at `path`, joined into one line,
-- or nil and why: no file, one over SIG_MAX_BYTES, one that is not exactly
-- the armor ssh-keygen writes, or a body that is not base64.
function M.sig_body(path)
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= "file" then return nil, "no signature" end
  local big = ("the signature is larger than %d bytes"):format(M.SIG_MAX_BYTES)
  if st.size > M.SIG_MAX_BYTES then return nil, big end
  local f = io.open(path, "rb")
  if not f then return nil, "the signature cannot be read" end
  local text = f:read(M.SIG_MAX_BYTES + 1) or ""
  f:close()
  if #text > M.SIG_MAX_BYTES then return nil, big end
  local head = ARMOR_BEGIN .. "\n"
  local s, e = text:find("\n" .. ARMOR_END, #head, true)
  if text:sub(1, #head) ~= head or not s then return nil, "the signature lacks its armor" end
  local rest = text:sub(e + 1)
  if rest ~= "" and rest ~= "\n" then return nil, "the signature has text after its armor" end
  local body = text:sub(#head + 1, s - 1):gsub("\n", "")
  if not body:match("^[%w%+/]+=*$") then return nil, "the signature's body is not base64" end
  return body
end

-- One line of keys/allowed_signers: true, or false and why. Only an
-- ssh-ed25519 key for the principal jupynvim-release, with no option but
-- valid-before and valid-after, and a comment of plain words: a line that
-- could widen trust (a wildcard or a list of principals, cert-authority)
-- or that a shell would read as more than words is refused.
function M._signer_line_ok(line)
  if type(line) ~= "string" or line == "" then return false, "an empty line" end
  if line:find("[^\32-\126]") then return false, "a tab or a character other than printable ASCII" end
  if line:find("  ", 1, true) or line:find("^ ") or line:find(" $") then
    return false, "the fields are not separated by single spaces"
  end
  local f = vim.split(line, " ", { plain = true })
  if f[1] ~= M.SIG_PRINCIPAL then
    return false, ("the principal is %s, not %s"):format(f[1], M.SIG_PRINCIPAL)
  end
  local i = 2
  if f[2] and f[2] ~= "ssh-ed25519" and not f[2]:find("^ssh%-") and not f[2]:find("^ecdsa%-")
      and not f[2]:find("^sk%-") then
    for item in (f[2] .. ","):gmatch("([^,]*),") do
      if not (item:find('^valid%-before="[%dZ]+"$') or item:find('^valid%-after="[%dZ]+"$')) then
        return false, ("the option %s is not allowed (only valid-before and valid-after are)"):format(item)
      end
    end
    i = 3
  end
  if f[i] == nil then return false, "no key" end
  if f[i] ~= "ssh-ed25519" then return false, ("only ssh-ed25519 keys are allowed, not %s"):format(f[i]) end
  local key = f[i + 1]
  if key == nil then return false, "no key" end
  if #key ~= 68 or key:sub(1, 20) ~= "AAAAC3NzaC1lZDI1NTE5" or not key:find("^[%w%+/]+=*$") then
    return false, "the key is not an ssh-ed25519 public key"
  end
  for j = i + 2, #f do
    if not f[j]:find("^[%w%._@:%-]+$") then
      return false, ("the comment word %s has a character other than letters, digits and . _ @ : -"):format(f[j])
    end
  end
  return true
end

local function allowed_path(plugin_dir)
  return vim.fn.fnamemodify(plugin_dir:gsub("/+$", "") .. "/" .. M.ALLOWED_SIGNERS, ":p")
end

-- The release keys of the plugin at `plugin_dir`: { path = <absolute path>,
-- lines = { <key lines, in file order> } }, or nil and why. Blank lines
-- and comments are skipped; any other line must pass _signer_line_ok, or
-- the whole file is refused.
function M.allowed_signers(plugin_dir)
  local path = allowed_path(plugin_dir)
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= "file" then return nil, "the plugin has no keys/allowed_signers" end
  local f = io.open(path, "rb")
  if not f then return nil, "keys/allowed_signers cannot be read" end
  local text = f:read("*a") or ""
  f:close()
  local lines, n = {}, 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if not line:find("^[ \t]*$") and not line:find("^[ \t]*#") then
      local ok, why = M._signer_line_ok(line)
      if not ok then return nil, ("keys/allowed_signers line %d: %s"):format(n, why) end
      lines[#lines + 1] = line
    end
  end
  if #lines == 0 then return nil, "keys/allowed_signers lists no release key" end
  return { path = path, lines = lines }
end

-- The first line with text in `s`, trimmed and cut to 200 bytes, or nil.
local function first_line(s)
  for line in (s or ""):gmatch("[^\r\n]+") do
    local t = vim.trim(line)
    if t ~= "" then return t:sub(1, 200) end
  end
  return nil
end

-- ssh-keygen -Y verify of `file` with the signature `sig`, as `principal`
-- in `namespace`. ssh-keygen reads the file itself, through the redirect;
-- none of it passes through Lua. Good only when it exits 0 and its stdout
-- starts with its Good line for exactly this namespace and principal: a
-- tool that exits 0 without verifying is refused. Returns true, or false,
-- what it said (the first line of stderr, else of stdout), whether it gave
-- no answer, within SIG_TIMEOUT_MS or before a Ctrl-C, and, false only then,
-- whether it started.
local function keygen_verify(keygen, allowed, principal, namespace, sig, file)
  local want = ('Good "%s" signature for %s with '):format(namespace, principal)
  local t0 = vim.uv.hrtime()
  -- inside the remote verify that runs with no wait (backend/async.lua) the
  -- process is waited for by its exit callback
  local ok, res = run_process({ "/bin/sh", "-c", 'exec "$0" -Y verify -f "$1" -I "$2" -n "$3" -s "$4" < "$5"',
    keygen, allowed, principal, namespace, sig, file }, { text = true }, M.SIG_TIMEOUT_MS)
  if not ok then return false, "ssh-keygen could not start: " .. tostring(res), false, false end
  if not res or res.signal == 9 then
    -- the wait kills it on a Ctrl-C as it does at the limit
    if (vim.uv.hrtime() - t0) / 1e6 < M.SIG_TIMEOUT_MS then return false, "ssh-keygen was interrupted", true end
    return false, ("ssh-keygen gave no answer within %d ms"):format(M.SIG_TIMEOUT_MS), true
  end
  local out = res.stdout or ""
  if res.code == 0 and out:sub(1, #want) == want then return true end
  local said = first_line(res.stderr) or first_line(out)
    or (res.signal and res.signal ~= 0 and ("it stopped on signal " .. res.signal))
    or ("no output, exit " .. tostring(res.code))
  return false, said, false
end

-- The self-test: the fixed signature of SIG_SELFTEST must verify with
-- `keygen` (over `message` when given, for tests). True, or false, why,
-- whether the test could not run at all (its files could not be written, or
-- the process not started) or got no answer, in time or before a Ctrl-C,
-- which says nothing about this ssh-keygen, and "local" when its files
-- could not be written: this machine's disk (a full or unwritable temp
-- dir), not ssh-keygen, which never ran.
function M._selftest(keygen, message)
  local T = M.SIG_SELFTEST
  local dir = vim.fn.tempname()
  local made = pcall(vim.fn.mkdir, dir, "p", 448)
  local files = { m = message or T.message, a = T.allowed .. "\n", s = M.armor(T.body) }
  for name, text in pairs(files) do
    local f = made and io.open(dir .. "/" .. name, "wb")
    -- a write can land in stdio's buffer only: on a full tmpfs the dir and
    -- the empty file are made and the write returns, and the bytes fail at
    -- the flush inside close, so the file is written only when close says so
    local wrote = f and f:write(text)
    local closed = f and f:close()
    if not (wrote and closed) then
      vim.fn.delete(dir, "rf")
      return false, "the signature self-test could not write its files in " .. dir, true, "local"
    end
  end
  local ok, said, timeout, started = keygen_verify(keygen, dir .. "/a", T.principal, T.namespace, dir .. "/s", dir .. "/m")
  vim.fn.delete(dir, "rf")
  if ok then return true end
  -- no answer says nothing about its version (a loaded machine, a slow
  -- disk, a Ctrl-C): said as such, and the next call tries again
  if timeout then return false, said, true end
  if started == false then return false, "the signature self-test could not run (" .. said .. ")", true end
  return false, ("this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: %s"):format(said)
end

-- What sig_ready found, by ssh-keygen path, size and mtime (an OpenSSH
-- upgraded in place is another ssh-keygen), allowed_signers path and that
-- file's size and mtime: the ready table, or { why = ..., kind = ... }. An
-- ssh-keygen that fails the self-test is remembered too; a self-test that
-- could not run at all (its files not written among them) or got no answer
-- in time is not. One self-test per ssh-keygen and file per process.
local sig_cache = {}
-- During one M.run (nil outside it), the answers sig_cache does not keep:
-- the core's gate and the library's then wait out one self-test with no
-- answer, not two, and the next run tries again.
local run_sig
function M._sig_reset()
  sig_cache = {}
  run_sig = run_sig and {}
end

-- What decides whether signatures can be checked here: the ssh-keygen on
-- PATH and the keys/allowed_signers of the plugin at `plugin_dir`, each by
-- path, size and mtime ("none" with no ssh-keygen, "absent" with no keys
-- file). It is sig_ready's cache key, and what a library that could not be
-- checked is remembered with (known_bad). Also returns the ssh-keygen's
-- path ("" when there is none) and whether both files are there.
function M._sig_identity(plugin_dir)
  local keygen = vim.fn.exepath("ssh-keygen")
  local path = allowed_path(plugin_dir)
  local kst, st = keygen ~= "" and vim.uv.fs_stat(keygen) or nil, vim.uv.fs_stat(path)
  local function part(p, s) return ("%s\n%d:%d:%d"):format(p, s.size, s.mtime.sec, s.mtime.nsec) end
  return (kst and part(keygen, kst) or "none") .. "\n" .. (st and part(path, st) or "absent"), keygen,
    kst ~= nil and st ~= nil
end

-- Whether release signatures can be checked here, before anything is
-- downloaded: { keygen = <path>, allowed = <path>, lines = {...} }, or nil,
-- why, the kind, "local" when the self-test could not write its files
-- here (this machine's disk), else nil, and whether the answer is
-- transient: the self-test could not run, wrote nothing or gave no answer,
-- which says nothing of this ssh-keygen, so nothing remembers it. A cached
-- answer starts no process.
function M.sig_ready(plugin_dir)
  local ident, keygen, both = M._sig_identity(plugin_dir)
  if keygen == "" then return nil, "ssh-keygen not found; it comes with OpenSSH 8.1 or newer", nil, false end
  local key = both and ident
  local hit = key and (sig_cache[key] or (run_sig and run_sig[key]))
  if not hit then
    local a, why = M.allowed_signers(plugin_dir)
    local transient = false
    if not a then
      hit = { why = why }
    else
      local ok, swhy, tr, skind = M._selftest(keygen)
      hit = ok and { keygen = keygen, allowed = a.path, lines = a.lines } or { why = swhy, kind = skind }
      transient = tr == true
    end
    hit.transient = transient
    if key and not transient then
      sig_cache[key] = hit
    elseif key and run_sig then
      run_sig[key] = hit
    end
  end
  if hit.why then return nil, hit.why, hit.kind, hit.transient end
  return { keygen = hit.keygen, allowed = hit.allowed, lines = vim.list_slice(hit.lines) }
end

-- Verify `file` with the signature `sig` for release `tag`. true, or false,
-- why and the kind: "unchecked" (it cannot be checked here: no usable
-- ssh-keygen or release key, or no answer, in time or before a Ctrl-C),
-- "local" (the self-test could not write its files here; why is
-- sig_ready's), "missing" (no `sig`) or "bad" (the file is gone, or the
-- signature does not verify).
function M.verify_sig(file, sig, tag, plugin_dir)
  local ready, rwhy, rkind = M.sig_ready(plugin_dir)
  if not ready then
    if rkind == "local" then return false, rwhy, "local" end
    return false, "cannot be checked here, " .. rwhy, "unchecked"
  end
  local sst = vim.uv.fs_stat(sig)
  if not sst then return false, "no signature", "missing" end
  local fst = vim.uv.fs_stat(file)
  if not fst then return false, "the download is gone", "bad" end
  if fst.type ~= "file" then return false, "bad signature (the download is not a file)", "bad" end
  if sst.type ~= "file" then return false, "bad signature (the signature is not a file)", "bad" end
  if sst.size > M.SIG_MAX_BYTES then return false, "bad signature (larger than 64 KiB)", "bad" end
  local ok, said, timeout, started = keygen_verify(ready.keygen, ready.allowed, M.SIG_PRINCIPAL, M.sig_namespace(tag), sig, file)
  if ok then return true end
  if timeout or started == false then return false, "cannot be checked here, " .. said, "unchecked" end
  return false, "bad signature (" .. said .. ")", "bad"
end

-- curl's answer for a file the release does not have: a 404, or, from a
-- release on disk (file://), its exit 37 (it cannot read the file).
local function curl_absent(out)
  return out:find("returned error: 404%f[%D]") ~= nil
    or (M._release_base():find("^file://") ~= nil and out:find("(37)", 1, true) ~= nil)
end

-- Whether curl could not write its download here (a full disk, an exceeded
-- quota, a read-only dir, a directory in the way): its exit 23, a write
-- error, which is this machine and never the network. curl 8 can exit 23
-- printing nothing, and curl 7.74 exits 0 after a write that failed on
-- close and prints "(23) Failed writing body"; a stand-in for curl gives
-- only its output. (A release on disk that cannot be read is exit 37.)
local function curl_write_failed(out, code)
  if code == 23 then return true end
  local s = "\n" .. tostring(out or "")
  return s:find("\ncurl: %(23%)") ~= nil or s:find("\n%(23%) Failed writing body") ~= nil
end

-- What vim.fn.system leaves in v:shell_error when a Ctrl-C stopped it.
local CURL_INTERRUPTED = -2

-- curl's last line, or its exit code when it printed nothing.
local function curl_line(out, code)
  local line = vim.trim(tostring(out or "")):match("[^\n]*$") or ""
  if line == "" and code then line = ("curl exit %d"):format(code) end
  return line
end

-- Download `<base>/<tag>/<asset>.sig` to `dest`. true, or false, curl's last
-- line, whether the release just does not publish it, whether curl could
-- not write it here (curl_write_failed) and curl's exit code. A failed
-- download leaves no file (curl keeps what it got of one that was too
-- large).
function M._fetch_sig(tag, asset, dest)
  local url = M._release_base() .. "/" .. tag .. "/" .. asset .. ".sig"
  local out, got, code = M._curl(curl_argv("-fsSL", "--connect-timeout", "10", "--max-time", "30",
    "--max-filesize", "65536", "--retry", "2", "--retry-delay", "1", "-o", dest, url))
  local wrote = curl_write_failed(out, code)
  if got and not wrote then return true end
  vim.fn.delete(dest)
  out = vim.trim(out or "")
  return false, curl_line(out, code), not wrote and curl_absent(out), wrote, code
end

-- Fetch the signature of the downloaded `dest` (release `tag`, asset
-- `asset`) to `dest .. ".sig"` and verify `dest` with it. The .sig is
-- deleted after unless `keep_sig`. true, or false, the reason and the kind:
-- missing, network, bad or unchecked (the reason starts "signature: "),
-- local (this machine's disk: the .sig could not be stored beside `dest`,
-- or verify_sig's self-test could not write its files, its reason as is),
-- or interrupted (a Ctrl-C stopped the .sig's download).
function M._verify_download(dest, tag, asset, plugin_dir, keep_sig)
  local sig = dest .. ".sig"
  local got, cwhy, absent, wrote, code = M._fetch_sig(tag, asset, sig)
  if not got then
    if code == CURL_INTERRUPTED then return false, "the download of " .. asset .. ".sig was interrupted", "interrupted" end
    if absent then return false, "signature: " .. tag .. " publishes no signature for " .. asset, "missing" end
    if wrote then
      return false, ("could not store %s.sig from %s in %s: %s"):format(asset, tag, vim.fs.dirname(sig), cwhy), "local"
    end
    return false, "signature: " .. asset .. ".sig from " .. tag .. " could not be downloaded (" .. cwhy .. ")", "network"
  end
  local ok, why, kind = M.verify_sig(dest, sig, tag, plugin_dir)
  if not keep_sig then vim.fn.delete(sig) end
  if ok then return true end
  if kind == "local" then return false, why, kind end
  if kind == "unchecked" then return false, "signature: " .. why, kind end
  if kind == "missing" then return false, "signature: " .. tag .. " publishes no signature for " .. asset, kind end
  -- this line says it was refused: only what ssh-keygen said goes in the brackets
  local said = tostring(why):match("^bad signature %((.*)%)$") or why
  return false, "signature: " .. asset .. " from " .. tag .. " failed its signature check (" .. said .. ")", "bad"
end

-- How long the release cache keeps the folder of another tag nobody used.
M.RELEASE_KEEP_S = 86400

-- After a new download into <cache>/release/<tag>/, the folders of other
-- tags under release/ go once unused for RELEASE_KEEP_S: a Neovim of
-- another plugin version may be downloading into one or about to upload
-- from it, and every use touches its folder (fetch_signed). Only there: a
-- `dest` anywhere else prunes nothing.
local function prune_other_tags(dir, tag)
  local parent = vim.fs.dirname(dir)
  if vim.fs.basename(dir) ~= tag or vim.fs.basename(parent) ~= "release" then return end
  local h = vim.uv.fs_scandir(parent)
  if not h then return end
  local old, now = {}, M._now()
  while true do
    local name, typ = vim.uv.fs_scandir_next(h)
    if not name then break end
    local p = parent .. "/" .. name
    typ = typ or (vim.uv.fs_lstat(p) or {}).type
    if typ == "directory" and name ~= tag then
      local st = vim.uv.fs_stat(p)
      if st and now - st.mtime.sec > M.RELEASE_KEEP_S then old[#old + 1] = p end
    end
  end
  for _, p in ipairs(old) do vim.fn.delete(p, "rf") end
end

-- The partial downloads in a release folder `dir` that a Neovim killed
-- mid-download left (<asset>.download.<pid>, and its .sig between the two
-- renames): removed when the Neovim that named it is gone from this
-- machine, or once untouched for RELEASE_KEEP_S (a cache shared over NFS
-- can hold another machine's, whose pid means nothing here; the worst a
-- wrong guess does is fail that download, closed). Run after a good
-- download, the one moment a retry passes through: later uses are cached
-- ones, which do not scan, and the folder of a tag in use is never pruned.
local function sweep_partials(dir)
  local h = vim.uv.fs_scandir(dir)
  if not h then return end
  local now = M._now()
  while true do
    local name = vim.uv.fs_scandir_next(h)
    if not name then break end
    local pid = name:match("%.download%.(%d+)$") or name:match("%.download%.(%d+)%.sig$")
    if pid then
      local p = dir .. "/" .. name
      local st = vim.uv.fs_lstat(p)
      -- signal 0 only asks: ESRCH is no such process, EPERM someone else's
      local _, _, gone = vim.uv.kill(tonumber(pid), 0)
      if st and st.type == "file" and (gone == "ESRCH" or now - st.mtime.sec > M.RELEASE_KEEP_S) then os.remove(p) end
    end
  end
end

-- Whether the release at `dest` is cached here: it and its signature, each a
-- regular file. A FIFO at either path would stop the read that follows it,
-- with Neovim on it, and a directory is no release; a download replaces them.
function M.release_cached(dest)
  local function file(p)
    local st = vim.uv.fs_stat(p)
    return st ~= nil and st.type == "file"
  end
  return file(dest) and file(dest .. ".sig")
end

-- The signed release asset `asset` of `tag` at `dest`, with its signature
-- at `dest .. ".sig"` (the remote deploy uploads both). true, or false, the
-- reason and the kind: those of _verify_download, "absent" (the release
-- does not publish `asset`), "network" (the asset could not be downloaded),
-- "local" (this machine's disk, not the network: the signature self-test
-- could not write its temp files, its dir cannot be made, curl could not
-- write it or its .sig, or the download cannot be moved into place),
-- "base" (JUPYNVIM_RELEASE_BASE is refused; no notice here), "nocurl"
-- (curl is not on PATH, or could not start) or "interrupted" (a Ctrl-C
-- stopped the download, which says nothing of the host). Both files
-- already there: true at once, since they verified when fetched (the
-- caller verifies again before use), and their dir is touched, so another
-- Neovim's prune sees it in use. Nothing is downloaded when signatures
-- cannot be checked here, there is no curl or the dir cannot be made, and a
-- failure leaves nothing behind. `on_download`, when given, is called right
-- before the download starts and only then (the remote deploy's notice:
-- the download runs on the UI thread).
function M.fetch_signed(tag, asset, dest, plugin_dir, on_download)
  local dir = vim.fs.dirname(dest)
  if M.release_cached(dest) then
    local now = M._now()
    pcall(vim.uv.fs_utime, dir, now, now)
    return true
  end
  local base, bwhy = M._release_base_ok()
  if not base then return false, bwhy, "base" end
  local ready, rwhy, rkind = M.sig_ready(plugin_dir)
  if not ready then
    if rkind == "local" then return false, rwhy, "local" end
    return false, "signature: cannot be checked here, " .. rwhy, "unchecked"
  end
  local nocurl = M._curl_missing()
  if nocurl then return false, nocurl, "nocurl" end
  if not M._make_dir(dir) then return false, "could not make " .. dir, "local" end
  local part = ("%s.download.%d"):format(dest, vim.fn.getpid())
  if on_download then on_download() end
  local out, fetched, code, started = M._curl(curl_argv(
    "-fsSL", "--connect-timeout", "10", "--max-time", "300", "--max-filesize", "67108864",
    "--retry", "3", "--retry-delay", "2", "-o", part, base .. "/" .. tag .. "/" .. asset))
  if started == false then
    vim.fn.delete(part)
    return false, vim.trim(tostring(out)), "nocurl"
  end
  if code == CURL_INTERRUPTED then
    vim.fn.delete(part)
    return false, "the download of " .. asset .. " was interrupted", "interrupted"
  end
  local wrote = curl_write_failed(out, code)
  if not fetched or wrote then
    vim.fn.delete(part)
    out = vim.trim(out or "")
    if wrote then return false, ("could not store %s in %s: %s"):format(asset, dir, curl_line(out, code)), "local" end
    if curl_absent(out) then return false, tag .. " publishes no " .. asset, "absent" end
    return false, asset .. " could not be downloaded (" .. curl_line(out, code) .. ")", "network"
  end
  local ok, reason, kind = M._verify_download(part, tag, asset, plugin_dir, true)
  if ok then
    -- the old .sig goes first, so the pair is never a new file and an old
    -- signature, or the other way round
    vim.fn.delete(dest .. ".sig")
    local moved, merr = os.rename(part, dest)
    if moved then moved, merr = os.rename(part .. ".sig", dest .. ".sig") end
    if moved then
      if vim.fs.basename(dir) == tag and vim.fs.basename(vim.fs.dirname(dir)) == "release" then sweep_partials(dir) end
      prune_other_tags(dir, tag)
      return true
    end
    reason, kind = "could not move the download into " .. dir .. ": " .. tostring(merr), "local"
  end
  vim.fn.delete(part)
  vim.fn.delete(part .. ".sig")
  return false, reason, kind
end

-- The reasons the gate gave its notice for during one M.run (nil outside
-- it): the core and the library stop at the same check, and the user is
-- told once.
local gate_noted

-- What was wrong with a refused asset, by the kind _verify_download gives
-- (sig_gate's is "unchecked"); any other kind reads as a bad signature.
local REFUSED_WHAT = { bad = "bad signature", missing = "no signature", network = "could not be checked",
  ["local"] = "could not store it", interrupted = "interrupted", unchecked = "not checked here" }
-- The shorter forms of the refusal of ASSET of KIND, longest first, each
-- whole: what was wrong while a form with it fits, then the bare refusal.
local function refused_forms(asset, kind)
  local what = REFUSED_WHAT[kind] or REFUSED_WHAT.bad
  if asset:find("^libjupynvim") then
    return { "jupynvim: libjupynvim download refused: " .. what, "jupynvim: libjupynvim download refused" }
  end
  -- the helper's name is one cell longer than the library's, so its bare
  -- refusal is one cell too long for a 50-column message line: one form more
  if asset:find("^jupynvim%-web") then
    return { "jupynvim: jupynvim-web download refused: " .. what, "jupynvim: jupynvim-web download refused",
      "jupynvim: jupynvim-web refused" }
  end
  return { "jupynvim: jupynvim-core download refused: " .. what, "jupynvim: core download refused: " .. what,
    "jupynvim: core refused: " .. what, "jupynvim: core download refused" }
end
M._refused_forms = refused_forms

local function unchecked_msg(why, asset, tag)
  return ("jupynvim: release downloads cannot be checked here (%s). Refusing %s from %s."):format(why, asset, tag)
end

-- Whether signatures can be checked here, before `asset` of `tag` is
-- downloaded: the ready table, or nil, why and whether that answer is
-- transient (sig_ready's), after the ERROR notice that says so (once per
-- reason in one M.run).
local function sig_gate(plugin_dir, tag, asset)
  local ready, why, _, transient = M.sig_ready(plugin_dir)
  if ready then return ready end
  if not (gate_noted and gate_noted[why]) then
    say(vim.log.levels.ERROR, unchecked_msg(why, asset, tag), refused_forms(asset, "unchecked"))
  end
  if gate_noted then gate_noted[why] = true end
  return nil, why, transient
end

-- The ERROR notice for a downloaded asset its signature refused, by the
-- kind and reason _verify_download gave.
local function notify_sig_refused(reason, kind, tag, asset)
  local msg
  if kind == "unchecked" then
    msg = unchecked_msg(reason:match("^signature: cannot be checked here, (.*)$") or reason, asset, tag)
  elseif kind == "missing" then
    msg = ("jupynvim: %s publishes no signature for %s. Refusing it."):format(tag, asset)
  elseif kind == "network" then
    msg = ("jupynvim: the signature of %s from %s could not be downloaded (%s). Refusing it."):format(asset, tag,
      reason:match("could not be downloaded %((.*)%)$") or reason)
  elseif kind == "local" then
    -- this machine's disk: the reason names the dir (and curl's line)
    msg = ("jupynvim: %s. Refusing %s."):format(reason, asset)
  elseif kind == "interrupted" then
    msg = ("jupynvim: the download of %s.sig from %s was interrupted. Refusing %s."):format(asset, tag, asset)
  else
    msg = ("jupynvim: %s from %s failed its signature check (%s). Refusing it."):format(asset, tag,
      reason:match("failed its signature check %((.*)%)$") or reason)
  end
  say(vim.log.levels.ERROR, msg, refused_forms(asset, kind))
end

-- What the install says when a Ctrl-C stopped the download of the core of
-- `tag` or of its signature (`why`, _fetch's reason). The user stopped it,
-- so nothing runs after it: no other asset and no cargo build. A first use
-- says how to install it later; :JupynvimInstall and a build hook, that
-- the install stopped there.
local function interrupted_msg(tag, why, opts)
  local head = ("jupynvim: the prebuilt jupynvim-core of %s was not installed (%s)"):format(tag, why)
  if opts.no_cargo then return head .. ". Run :JupynvimInstall to install it, or set core_path." end
  return head .. "; the install stopped there."
end

-- The core: a prebuilt, else a cargo build, else the core's error. True on
-- a prebuilt, false after a cargo build; nil and the error when a Ctrl-C
-- stopped a download (the whole install stops there); throws when neither
-- worked.
local function run_core(plugin_dir, opts)
  local tag = detect_tag(plugin_dir)
  local targets = detect_targets()
  if #targets == 0 then
    local u = vim.uv.os_uname()
    build_from_source(plugin_dir, opts, "no prebuilt for " .. u.sysname .. " " .. u.machine)
    return false
  end
  if not tag then
    build_from_source(plugin_dir, opts, "no release tag found")
    return false
  end

  local dest_dir = plugin_dir .. "/core/target/release"
  M._make_dir(dest_dir)
  local final = dest_dir .. "/jupynvim-core"
  local want = M.source_version(plugin_dir)
  local why = {}
  for _, target in ipairs(targets) do
    -- only the install on first use skips one that did not run before
    local reason = opts.no_cargo and not opts.force and M.known_bad(tag, target)
    local next_one
    if not reason then
      local ok, kind
      ok, reason, next_one, kind = M._fetch(tag, target, final, want, plugin_dir)
      if ok then
        stamp_install(plugin_dir)
        say(vim.log.levels.INFO, ("jupynvim: prebuilt %s installed"):format(target), { "jupynvim: jupynvim-core installed" })
        return true
      end
      if kind == "interrupted" then return nil, interrupted_msg(tag, reason, opts) end
    end
    why[#why + 1] = target .. ": " .. reason
    -- Only a release that does not publish this asset moves on to the next
    -- one. After a network error the next download would wait out the same
    -- timeouts, and the glibc asset is a copy of the musl one from the
    -- release that publishes both, so one that did not run will not either.
    if not next_one then break end
  end
  build_from_source(plugin_dir, opts, table.concat(why, "; "), tag)
  return false
end

-- Main entry. `plugin` is anything resolve_dir accepts. opts.no_cargo: fail
-- instead of starting a cargo build, for the install on first use, which must
-- not block opening a notebook for minutes. opts.lib_later: install the core
-- only; the install on first use fetches the library in the background
-- after it, so nothing is added to the wait before the notebook opens.
-- Returns true on prebuilt-download success, false if it fell back to cargo.
--
-- The library's install does not depend on the core's: macOS x86_64 gets
-- a library prebuilt but no core prebuilt, and a core that could not be
-- installed leaves the library just as useful. So the library
-- comes after the core whatever happened to it (it never throws), and then
-- the core's error, if any, is raised. After a cargo build it is not forced:
-- cargo built and stamped the library, which a forced download would
-- replace (and, with no library in the release, warn about). A Ctrl-C
-- during the core's download stops the whole install: the library is not
-- fetched after it, and the error says the download was interrupted.
function M.run(plugin, opts)
  opts = opts or {}
  local plugin_dir = resolve_dir(plugin)
  if not plugin_dir or vim.fn.filereadable(plugin_dir .. "/core/Cargo.toml") ~= 1 then
    error("jupynvim: install: not a jupynvim checkout: " .. tostring(plugin_dir), 0)
  end
  gate_noted, run_sig, run_say = {}, {}, opts.say
  local ok, res, stopped = pcall(run_core, plugin_dir, opts)
  if ok and res == nil then ok, res = false, stopped end
  if not opts.lib_later and not stopped then
    local built = ok and res == false
    M.run_lib(plugin_dir, { force = opts.force and not built, no_cargo = opts.no_cargo })
    pcall(M.run_web, plugin_dir, { force = opts.force and not built, no_cargo = opts.no_cargo, built = built })
  end
  gate_noted, run_sig, run_say = nil, nil, nil
  if not ok then error(res, 0) end
  return res
end

-- Download one release asset, check it, and rename it into place. Returns
-- true, or false, why, whether the release just does not publish it and,
-- when a Ctrl-C stopped its download or its signature's, the kind
-- "interrupted" (which says nothing of the release: the user stopped it).
-- `plugin_dir` (whose keys/allowed_signers the signature is checked
-- against) is the plugin `final` belongs to unless given. The file lands
-- beside the binary under a name of its own and is renamed in only once
-- its signature has verified AND it has run here. Writing the final path
-- directly left a partial binary behind when a download failed, truncated
-- the one a running backend was executing, and two nvims installing at
-- once clobbered each other's download.
function M._fetch(tag, target, final, want, plugin_dir)
  plugin_dir = plugin_dir or final:match("^(.*)/core/target/release/[^/]*$") or own_root()
  local okb, bwhy = M._release_base_ok()
  if not okb then
    refuse_base(bwhy)
    return false, bwhy
  end
  local asset = "jupynvim-core-" .. target
  -- a machine that cannot check a signature never downloads the asset
  local ready, rwhy = sig_gate(plugin_dir, tag, asset)
  if not ready then return false, "signature: cannot be checked here, " .. rwhy end
  local url = M._url_for(tag, target)
  local dest = ("%s.download.%d"):format(final, vim.fn.getpid())
  say(vim.log.levels.INFO, ("jupynvim: downloading prebuilt binary %s (%s)..."):format(tag, target),
    { ("jupynvim: downloading jupynvim-core %s ..."):format(tag), "jupynvim: downloading jupynvim-core ...",
      "jupynvim: downloading core ..." })
  local out, fetched, code = M._curl(curl_argv(
    "-fsSL", "--connect-timeout", "10", "--max-time", "300", "--max-filesize", "67108864",
    "--retry", "3", "--retry-delay", "2", "-o", dest, url))
  if code == CURL_INTERRUPTED then
    vim.fn.delete(dest)
    return false, "the download of " .. asset .. " was interrupted", nil, "interrupted"
  end
  local wrote = curl_write_failed(out, code)
  if not fetched or wrote then
    vim.fn.delete(dest)
    -- curl 8 over HTTP/2 exits 56 on a 404, not 22, so go by what it says.
    -- Its retries repeat the same line; the last one is enough.
    out = vim.trim(out or "")
    if wrote then
      return false, ("could not store %s in %s: %s"):format(asset, vim.fs.dirname(dest), curl_line(out, code))
    end
    return false, "download failed (" .. curl_line(out, code) .. ")",
      out:find("returned error: 404%f[%D]") ~= nil
  end

  -- The download came over TLS, but TLS only protects transit, not whether
  -- the asset on the release is the real one: its signature must verify
  -- against the plugin's release key. A missing or bad signature, or one
  -- that could not be fetched, refuses it, and is not remembered (a mirror
  -- that is fixed works on the next try). Only an asset the release does
  -- not publish moves on to the next target.
  local vok, vreason, vkind = M._verify_download(dest, tag, asset, plugin_dir)
  if not vok then
    vim.fn.delete(dest)
    notify_sig_refused(vreason, vkind, tag, asset)
    return false, vreason, nil, vkind == "interrupted" and vkind or nil
  end
  say(vim.log.levels.INFO, "jupynvim: signature verified")

  vim.fn.system({ "chmod", "+x", dest })
  -- macOS gatekeeper rejects unsigned downloaded binaries by default. Clear
  -- the quarantine attribute so the binary runs without "developer cannot
  -- be verified" prompts.
  if vim.uv.os_uname().sysname == "Darwin" then
    vim.fn.system({ "xattr", "-cr", dest })
  end
  -- It has to run here. A verified binary can still need a newer glibc than
  -- the host has, and renaming that in only turned "missing" into "broken".
  local ran = M._run_version(dest)
  if not ran.version or (want and ran.version ~= want) then
    vim.fn.delete(dest)
    local reason = ran.version and ("it is v" .. ran.version .. ", not v" .. tostring(want))
      or ("it does not run here: " .. (ran.err ~= "" and ran.err or "no output"))
    -- a first run that was slow, or killed, says nothing about the binary
    if not ran.transient then
      local t = failed_load()
      t[tag .. "|" .. target] = reason
      failed_save(t)
    end
    return false, reason
  end
  local rok, rerr = os.rename(dest, final)
  if not rok then
    vim.fn.delete(dest)
    return false, "could not replace " .. final .. ": " .. tostring(rerr)
  end
  local t = failed_load()
  if t[tag .. "|" .. target] then
    t[tag .. "|" .. target] = nil
    failed_save(t)
  end
  return true
end

-- `bin --version`, as { version = "0.4.5" } or { err = first line of stderr }.
-- `transient` is set when the process was killed, by the wait giving up after
-- 5s or by something else, which says nothing about the binary. Antivirus
-- scanning a new file or a loaded network filesystem can make a first run
-- that slow.
function M._run_version(bin)
  local ok, res = pcall(function()
    return vim.system({ bin, "--version" }, { text = true }):wait(5000)
  end)
  if not ok then return { err = tostring(res) } end
  if not res or res.signal == 9 then return { err = "no answer within 5s", transient = true } end
  local v = res.code == 0 and (res.stdout or ""):match("jupynvim%-core%s+(%S+)") or nil
  return { version = v, err = vim.trim(((res.stderr or ""):match("[^\n]+")) or "") }
end

-- Why no release can be downloaded here: curl is not on PATH (a fresh
-- desktop install can lack it). Every download is curl's.
M.CURL_MISSING = "curl is not on PATH; release downloads need it"
function M._curl_missing()
  if vim.fn.executable("curl") ~= 1 then return M.CURL_MISSING end
  return nil
end

-- What follows `flag` in a curl argv, or nil.
local function curl_arg(args, flag)
  for i = 2, #args - 1 do
    if args[i] == flag then return args[i + 1] end
  end
  return nil
end

-- A download with a size cap, watched. curl before 8.4 stops at
-- --max-filesize only when the reply names its length: one sent in chunks
-- with no length would fill the disk until --max-time, every retry anew.
-- So while curl runs, the size of the file it writes is looked at every
-- 50 ms, and a file past the cap stops curl (SIGTERM, then SIGKILL 1 s
-- later) with the answer curl 8.4 gives for one too large: exit 63, as
-- does a file found past the cap once curl is done. A
-- Ctrl-C ends the wait (vim.wait says so itself, and takes that key), and
-- curl is stopped the same way; the answer is the one a Ctrl-C gave
-- vim.fn.system. Only uv callbacks run during the wait, as during
-- vim.fn.system, and curl's stdout and stderr come joined as there.
local function curl_watched(args, cap, dest)
  local chunks, res = {}, nil
  local function take(_, data)
    if data then chunks[#chunks + 1] = data end
  end
  -- the file's size when it is past the cap, else nil
  local function past()
    local st = vim.uv.fs_stat(dest)
    return st and st.size > cap and st.size or nil
  end
  if async_verify() then return M._curl_watched_async(args, past, take, chunks, cap) end
  local ok, proc = pcall(vim.system, args, { stdout = take, stderr = take }, function(r) res = r end)
  if not ok then return "curl could not start: " .. tostring(proc), false, nil, false end
  local over
  vim.wait(2147483647, function()
    if res then return true end
    over = past()
    return over ~= nil
  end, 50, true)
  if res then
    local code = (res.signal or 0) ~= 0 and (128 + res.signal) or res.code
    -- a reply that ended past the cap between two looks is too large all
    -- the same; a curl that failed keeps its own words
    over = code == 0 and past() or nil
    if not over then return table.concat(chunks), code == 0, code, true end
  else
    -- gone once it has exited: its answer can come later, when a child it
    -- left behind still holds its output open
    local function gone() return res ~= nil or proc:is_closing() end
    pcall(proc.kill, proc, 15)
    if not vim.wait(1000, gone, 10, true) then
      pcall(proc.kill, proc, 9)
      vim.wait(1000, gone, 10, true)
    end
  end
  if over then
    return ("curl: (63) stopped by the size watch at %d bytes, over its %d-byte cap"):format(over, cap), false, 63, true
  end
  return table.concat(chunks), false, CURL_INTERRUPTED, true
end

-- curl_watched inside the remote verify that runs with no wait
-- (backend/async.lua): the same watch with no vim.wait. A timer looks at the
-- file every 50 ms; one past the cap stops curl (SIGTERM, then SIGKILL 1 s
-- later) and the coroutine goes on 1 s after that whatever curl's pipes do,
-- or at its exit when that comes first. There is no Ctrl-C to take: the
-- editor runs on meanwhile.
function M._curl_watched_async(args, past, take, chunks, cap)
  local Async = async_verify()
  local over
  local ok, res = Async.guarded(function()
    return Async.system(args, { stdout = take, stderr = take }, nil, {
      started = function(proc, resume)
        local timer = vim.uv.new_timer()
        if not timer then return end
        local termed, killed
        timer:start(50, 50, function()
          local now = vim.uv.hrtime() / 1e6
          if not over then
            if proc:is_closing() then
              timer:stop(); timer:close()
              return
            end
            over = past()
            if over then
              termed = now
              pcall(proc.kill, proc, 15)
            end
          elseif not killed then
            if now - termed >= 1000 then
              killed = now
              pcall(proc.kill, proc, 9)
            end
          elseif now - killed >= 1000 then
            timer:stop(); timer:close()
            resume({ cut = true })
          end
        end)
      end,
    })
  end)
  if not ok then return "curl could not start: " .. tostring(res), false, nil, false end
  if not over and not res.cut then
    local code = (res.signal or 0) ~= 0 and (128 + res.signal) or res.code
    -- a reply that ended past the cap between two looks is too large all
    -- the same; a curl that failed keeps its own words
    over = code == 0 and past() or nil
    if not over then return table.concat(chunks), code == 0, code, true end
  end
  return ("curl: (63) stopped by the size watch at %d bytes, over its %d-byte cap"):format(over, cap), false, 63, true
end

-- The download itself, separate so tests can stand in for the network.
-- Returns the output, whether curl succeeded, its exit code and whether
-- curl started: false, with the output saying why, when it could not
-- (vim.fn.system raises E475 for a program that is not there; that never
-- reaches the caller, which reports it like any failed download). A
-- download with a size cap and a file to write (--max-filesize, -o: every
-- download of the installer) is watched, so it stops at its cap whatever
-- curl this is (curl_watched). Any other runs through vim.fn.system: a
-- Ctrl-C stops that and stays in the typeahead, where Normal mode would
-- answer it with "Type :qa and press <Enter> to exit Nvim" over the notice
-- the caller is about to give, so it is taken here. Only that key: Neovim
-- dropped what came before it, and what was typed after it stays.
function M._curl(args)
  if vim.fn.executable(args[1]) ~= 1 then
    return args[1] == "curl" and M.CURL_MISSING or (tostring(args[1]) .. " is not on PATH"), false, nil, false
  end
  local cap, dest = tonumber(curl_arg(args, "--max-filesize")), curl_arg(args, "-o")
  if cap and dest then return curl_watched(args, cap, dest) end
  local ok, out = pcall(vim.fn.system, args)
  if not ok then return "curl could not start: " .. tostring(out), false, nil, false end
  local code = vim.v.shell_error
  if code == CURL_INTERRUPTED and vim.fn.getchar(1) == 3 then vim.fn.getchar(0) end
  return out, code == 0, code, true
end

-- The URL run() downloads the core from (exposed for tests).
function M._url_for(tag, target)
  return M._release_base() .. "/" .. tag .. "/jupynvim-core-" .. target
end

-- ── installing the library ──────────────────────────────────────────────

-- Check a library in a Neovim of its own: it must load, pass the ABI and
-- struct layout checks and tell its version. A library that does not load
-- can take the process that tries down with it, and that must never be the
-- user's editor. { version, abi } or { err }; `transient` when the probe
-- could not start (vim.v.progpath gone after Neovim was upgraded under a
-- running session, no process slot free) or gave no answer in time
-- (killed), neither of which says anything about the library.
function M._probe_lib(path, plugin_dir)
  local ok, res = pcall(function()
    return vim.system({ vim.v.progpath, "--clean", "--headless", "-l",
      plugin_dir .. "/lua/jupynvim/backend/native_probe.lua", path, plugin_dir }, { text = true }):wait(10000)
  end)
  if not ok then return { err = "the probe could not start: " .. tostring(res), transient = true } end
  if not res or res.signal == 9 then return { err = "no answer within 10s", transient = true } end
  local out = res.stdout or ""
  local version, abi = out:match("jnv%-probe ok (%S+) (%S+)")
  if version then return { version = version, abi = abi } end
  local why = out:match("jnv%-probe err ([^\n]+)")
    or vim.trim(((res.stderr or ""):match("[^\n]+")) or "")
  if why == "" then
    why = (res.signal and res.signal ~= 0) and ("the probe stopped on signal " .. res.signal)
      or ("the probe said nothing (exit " .. tostring(res.code) .. ")")
  end
  return { err = why }
end

-- Download the library of `tag` for target `t`, check it and rename it into
-- `final`. Returns true, or false, why, and whether the release just does
-- not publish it; why says so when a Ctrl-C stopped its download. Like the
-- core it lands beside its place under a name of its own and is renamed in
-- only once it has verified and loaded. Renaming also keeps a running
-- Neovim safe: it has the old file mapped, and that file stays as it was.
function M._fetch_lib(tag, t, final, want, plugin_dir)
  local okb, bwhy = M._release_base_ok()
  if not okb then
    refuse_base(bwhy)
    return false, bwhy
  end
  local asset = M._lib_asset(t)
  local ready, rwhy, transient = sig_gate(plugin_dir, tag, asset)
  if not ready then
    local reason = "signature: cannot be checked here, " .. rwhy
    -- What this ssh-keygen and these release keys cannot check stays so
    -- until one of them changes: remembered with their identity, so first
    -- opens stop asking, and a changed ssh-keygen or keys file is checked
    -- again at once. A self-test that could not run or gave no answer says
    -- nothing of them and is not remembered.
    if not transient then
      remember_bad(tag .. "|lib-" .. t.target, reason, nil, (M._sig_identity(plugin_dir)))
    end
    return false, reason
  end
  local dest = ("%s.download.%d"):format(final, vim.fn.getpid())
  vim.notify(("jupynvim: downloading libjupynvim %s (%s)..."):format(tag, t.target), vim.log.levels.INFO)
  local out, fetched, code = M._curl(curl_argv(
    "-fsSL", "--connect-timeout", "10", "--max-time", "300", "--max-filesize", "67108864",
    "--retry", "3", "--retry-delay", "2", "-o", dest, M._release_base() .. "/" .. tag .. "/" .. asset))
  if code == CURL_INTERRUPTED then
    vim.fn.delete(dest)
    return false, "the download of " .. asset .. " was interrupted"
  end
  local wrote = curl_write_failed(out, code)
  if not fetched or wrote then
    vim.fn.delete(dest)
    out = vim.trim(out or "")
    if wrote then
      return false, ("could not store %s in %s: %s"):format(asset, vim.fs.dirname(dest), curl_line(out, code))
    end
    -- A release on disk (a file:// mirror) answers an asset it lacks with
    -- curl's exit 37 (it cannot read the file), not a 404.
    local absent = out:find("returned error: 404%f[%D]")
      or (M._release_base():find("^file://") and out:find("(37)", 1, true))
    if absent then return false, "not published in " .. tag, true end
    return false, "download failed (" .. curl_line(out, code) .. ")"
  end

  -- The library loads into Neovim's own process: its signature must
  -- verify like the core's. One that does not, or whose signature did not
  -- come, is refused, never installed with a warning, and never
  -- remembered, so a mirror that is fixed works the next time.
  local vok, vreason, vkind = M._verify_download(dest, tag, asset, plugin_dir)
  if not vok then
    vim.fn.delete(dest)
    notify_sig_refused(vreason, vkind, tag, asset)
    return false, vreason
  end
  if vim.uv.os_uname().sysname == "Darwin" then
    pcall(function() vim.system({ "xattr", "-cr", dest }):wait(10000) end)
  end

  local key = tag .. "|lib-" .. t.target
  local p = M._probe_lib(dest, plugin_dir)
  if not p.version or (want and p.version ~= want) then
    vim.fn.delete(dest)
    local reason
    if p.version then
      reason = "it is v" .. p.version .. ", not v" .. tostring(want)
    else
      -- the download's own name means nothing once it is gone
      local err = tostring(p.err):gsub("^at " .. vim.pesc(dest) .. " ", ""):gsub(vim.pesc(dest), asset)
      -- a probe that could not start or gave no answer never checked it
      reason = (p.transient and "could not be checked here: " or "does not load here: ") .. err
    end
    if not p.transient then remember_bad(key, reason) end
    return false, reason
  end

  -- Stamped before the rename, for the file about to land (a rename keeps
  -- its size and mtime): an install cut short between the two leaves a
  -- stamp the file does not match, and the next one installs it again.
  local old_stamp = lib_stamp_read(plugin_dir)
  local fp = stamp_of(dest)
  if fp then lib_stamp_write(plugin_dir, lib_stamp_text(p.version, fp)) end
  local rok, rerr = os.rename(dest, final)
  if not rok then
    vim.fn.delete(dest)
    if old_stamp then lib_stamp_write(plugin_dir, old_stamp) else os.remove(lib_stamp_path(plugin_dir)) end
    return false, "could not replace " .. final .. ": " .. tostring(rerr)
  end
  stamp_lib(plugin_dir, p.version)
  forget_bad(key)
  return true
end

-- Install the library from the release this copy matches. Never throws: it
-- is optional, and nothing may fail the core's install over it. Returns
-- true when it is in place or there is nothing to install, else false and
-- why. Without opts.force it skips a library that needs nothing and one this
-- release does not publish, that did not load here before, or that this
-- machine's ssh-keygen and release keys could not check; opts.force
-- (:JupynvimInstall) fetches it regardless. opts.no_cargo is accepted for
-- symmetry with run(): the library is never built here.
function M.run_lib(plugin, opts)
  opts = opts or {}
  local ok, res, why = pcall(function()
    local plugin_dir = resolve_dir(plugin)
    if not plugin_dir or vim.fn.filereadable(plugin_dir .. "/core/Cargo.toml") ~= 1 then
      return false, "not a jupynvim checkout: " .. tostring(plugin_dir)
    end
    local t = M._lib_target()
    if not t then return true, "no library prebuilt is made for this platform" end
    local want = M.source_version(plugin_dir)
    if not opts.force then
      local need, nwhy = M.lib_needs_install(plugin_dir, want)
      if not need then return true, nwhy end
    end
    local tag = detect_tag(plugin_dir)
    if not tag then return false, "no release tag found" end
    local key = tag .. "|lib-" .. t.target
    if not opts.force then
      local bad = M.known_bad(tag, "lib-" .. t.target, plugin_dir)
      if bad then return false, bad end
    end
    local final = M.lib_path(plugin_dir)
    M._make_dir(vim.fs.dirname(final))
    local fok, reason, not_published = M._fetch_lib(tag, t, final, want, plugin_dir)
    if fok then
      loader_look_again()
      vim.notify(("jupynvim: libjupynvim %s installed"):format(t.target), vim.log.levels.INFO)
      return true
    end
    -- a release without it: first opens stop asking, for a day (a mirror
    -- that synced the core first, a release still uploading its assets)
    if not_published then remember_bad(key, reason, M.LIB_RECHECK_S) end
    return false, reason
  end)
  if not ok then res, why = false, tostring(res) end
  if not res then
    vim.notify(("jupynvim: libjupynvim not installed (%s); the editor works without it, with PNG images only"):format(tostring(why)),
      vim.log.levels.WARN)
  end
  return res, why
end

-- The library's install in a Neovim of its own, for a first notebook opened
-- with a current core and no library: the download and the probe never
-- block the editor. on_done(ok, output) runs on the main loop. Returns
-- whether the install started.
function M.run_lib_background(plugin_dir, on_done)
  local ok, err = pcall(vim.system, {
    vim.v.progpath, "--clean", "--headless", "-l",
    plugin_dir .. "/lua/jupynvim/backend/install_lib_job.lua", plugin_dir,
  }, { text = true }, function(res)
    vim.schedule(function()
      local out, errs = vim.trim(res.stdout or ""), vim.trim(res.stderr or "")
      local msg = (out ~= "" and errs ~= "") and (out .. "\n" .. errs) or (out .. errs)
      if on_done then on_done(res.code == 0 and out:find("jnv-lib ok", 1, true) ~= nil, msg) end
    end)
  end)
  if not ok then return false, tostring(err) end
  return true
end

-- ── the web engine's helper (jupynvim-web) ──────────────────────────────
-- The offscreen web engine runs in a helper process next to jupynvim-core,
-- one executable per OS and CPU, made for the library's four targets and
-- linked against the C library only (glibc 2.17 symbols on Linux): the
-- browser engines it drives are the system's, loaded when it runs, and it
-- bundles none. It is installed like the library: the same release and the
-- same signature check (one that cannot be checked is refused), a run of
-- its --version before it is renamed into place, a stamp of its own, and
-- nothing about it ever fails the install of the core.
local WEB_TARGETS = {
  ["Darwin arm64"]  = "aarch64-apple-darwin",
  ["Darwin x86_64"] = "x86_64-apple-darwin",
  ["Linux x86_64"]  = "x86_64-unknown-linux-gnu",
  ["Linux aarch64"] = "aarch64-unknown-linux-gnu",
  ["Linux arm64"]   = "aarch64-unknown-linux-gnu",
}
local WEB_PUBLISHED = { "Darwin arm64", "Darwin x86_64", "Linux x86_64", "Linux aarch64" }

-- This machine's helper prebuilt, { target }, or nil when none is made.
function M._web_target()
  local u = vim.uv.os_uname()
  local t = WEB_TARGETS[u.sysname .. " " .. u.machine]
  return t and { target = t } or nil
end
-- Every helper prebuilt a release publishes.
function M._web_targets_all()
  local all = {}
  for i, key in ipairs(WEB_PUBLISHED) do all[i] = { target = WEB_TARGETS[key] } end
  return all
end
-- Where cargo builds it and the installer puts it, next to jupynvim-core.
function M.web_path(plugin_dir) return plugin_dir .. "/core/target/release/jupynvim-web" end
function M._web_asset(t) return "jupynvim-web-" .. t.target end

-- The helper's stamp, with the library's rules: the version it was
-- installed as, then the file's size:mtime it was written for. No stamp:
-- a helper you put there, left alone. A stamp the file does not match: an
-- install that did not finish, done again.
local function web_stamp_path(plugin_dir) return plugin_dir .. "/core/target/release/.jupynvim-web-installed" end
local function web_stamp_read(plugin_dir)
  local f = io.open(web_stamp_path(plugin_dir), "r")
  if not f then return nil end
  local text = f:read("*a"); f:close()
  return text
end
local function web_stamp_write(plugin_dir, text)
  local path = web_stamp_path(plugin_dir)
  local part = ("%s.%d"):format(path, vim.fn.getpid())
  local f = io.open(part, "w")
  if not f then return false end
  f:write(text); f:close()
  if not os.rename(part, path) then
    os.remove(part)
    return false
  end
  return true
end
local function stamp_web(plugin_dir, version)
  local bin = M.web_path(plugin_dir)
  for _ = 1, 5 do
    local fp = stamp_of(bin)
    if not fp or not web_stamp_write(plugin_dir, lib_stamp_text(version, fp)) then return false end
    if stamp_of(bin) == fp then return true end
  end
  return false
end

-- The version the installer put there, or nil (no stamp, or a stamp the
-- file does not match).
function M.web_installed_version(plugin_dir)
  local version, fp = (web_stamp_read(plugin_dir) or ""):match("^([^\n]+)\n([^\n]+)")
  if not version then return nil end
  return stamp_of(M.web_path(plugin_dir)) == fp and version or nil
end

-- Whether the installer should fetch the helper, and why.
function M.web_needs_install(plugin_dir, want)
  if not M._web_target() then return false, "no web engine prebuilt is made for this platform" end
  if M.is_dev_build(plugin_dir) then return false, "a cargo build of yours builds it" end
  if not writable_dir(plugin_dir) then return false, "the plugin's directory is not writable" end
  local present = vim.uv.fs_stat(M.web_path(plugin_dir)) ~= nil
  if present and not web_stamp_read(plugin_dir) then return false, "a helper you put there" end
  if not present then return true, "missing" end
  local have = M.web_installed_version(plugin_dir)
  if not have then return true, "it changed after it was installed, or its install did not finish" end
  if want and have ~= want then return true, ("is v%s, the plugin is v%s"):format(have, want) end
  return false, "v" .. have .. " is installed"
end

-- `path --version`, which must print `jupynvim-web <version>`: { version }
-- or { err }; `transient` when it gave no answer in time (killed), which
-- says nothing about the helper.
function M._probe_web(path)
  local ok, res = pcall(function()
    return vim.system({ path, "--version" }, { text = true }):wait(10000)
  end)
  if not ok then return { err = tostring(res) } end
  if not res or res.signal == 9 then return { err = "no answer within 10s", transient = true } end
  local v = res.code == 0 and (res.stdout or ""):match("^jupynvim%-web (%S+)") or nil
  if v then return { version = v } end
  local why = vim.trim(((res.stderr or ""):match("[^\n]+")) or "")
  if why == "" then why = ("exit %s, no version"):format(tostring(res.code)) end
  return { err = why }
end

-- A session that already loaded the web engine finds the new helper at its
-- next request: the engine is configured again, which clears a verdict of
-- unavailable. Only a module that is loaded already.
local function web_look_again()
  local W = package.loaded["jupynvim.web"]
  if type(W) == "table" and type(W._helper_installed) == "function" then pcall(W._helper_installed) end
end

-- Download the helper of `tag` for target `t`, check it and rename it into
-- `final`. Returns true, or false, why, and whether the release just does
-- not publish it; why says so when a Ctrl-C stopped its download. It lands
-- beside its place under a name of its own and is renamed in only once its
-- signature has verified and it has run: a running helper keeps the file
-- it was started from.
function M._fetch_web(tag, t, final, want, plugin_dir)
  local okb, bwhy = M._release_base_ok()
  if not okb then
    refuse_base(bwhy)
    return false, bwhy
  end
  local asset = M._web_asset(t)
  local ready, rwhy, transient = sig_gate(plugin_dir, tag, asset)
  if not ready then
    local reason = "signature: cannot be checked here, " .. rwhy
    -- The library's rule: what this ssh-keygen and these release keys
    -- cannot check stays so until one of them changes, so it is remembered
    -- with their identity and first uses stop asking, and a changed
    -- ssh-keygen or keys file is checked again at once. A self-test that
    -- could not run or gave no answer says nothing of them and is not
    -- remembered.
    if not transient then
      remember_bad(tag .. "|web-" .. t.target, reason, nil, (M._sig_identity(plugin_dir)))
    end
    return false, reason
  end
  local dest = ("%s.download.%d"):format(final, vim.fn.getpid())
  vim.notify(("jupynvim: downloading jupynvim-web %s (%s)..."):format(tag, t.target), vim.log.levels.INFO)
  local out, fetched, code = M._curl(curl_argv(
    "-fsSL", "--connect-timeout", "10", "--max-time", "300", "--max-filesize", "67108864",
    "--retry", "3", "--retry-delay", "2", "-o", dest, M._release_base() .. "/" .. tag .. "/" .. asset))
  if code == CURL_INTERRUPTED then
    vim.fn.delete(dest)
    return false, "the download of " .. asset .. " was interrupted"
  end
  local wrote = curl_write_failed(out, code)
  if not fetched or wrote then
    vim.fn.delete(dest)
    out = vim.trim(out or "")
    if wrote then
      return false, ("could not store %s in %s: %s"):format(asset, vim.fs.dirname(dest), curl_line(out, code))
    end
    if curl_absent(out) then return false, "not published in " .. tag, true end
    return false, "download failed (" .. curl_line(out, code) .. ")"
  end

  -- The helper runs here with the user's rights: its signature must verify
  -- like the core's and the library's. One that does not, or whose
  -- signature did not come, is refused, never installed with a warning,
  -- and never remembered, so a mirror that is fixed works the next time.
  local vok, vreason, vkind = M._verify_download(dest, tag, asset, plugin_dir)
  if not vok then
    vim.fn.delete(dest)
    notify_sig_refused(vreason, vkind, tag, asset)
    return false, vreason
  end
  vim.uv.fs_chmod(dest, 493) -- 0755
  if vim.uv.os_uname().sysname == "Darwin" then
    pcall(function() vim.system({ "xattr", "-cr", dest }):wait(10000) end)
  end

  local key = tag .. "|web-" .. t.target
  local p = M._probe_web(dest)
  if not p.version or (want and p.version ~= want) then
    vim.fn.delete(dest)
    local reason = p.version and ("it is v" .. p.version .. ", not v" .. tostring(want))
      or ("does not run here: " .. tostring(p.err):gsub(vim.pesc(dest), asset))
    if not p.transient then remember_bad(key, reason) end
    return false, reason
  end

  -- stamped before the rename, for the file about to land (see _fetch_lib)
  local old_stamp = web_stamp_read(plugin_dir)
  local fp = stamp_of(dest)
  if fp then web_stamp_write(plugin_dir, lib_stamp_text(p.version, fp)) end
  local rok, rerr = os.rename(dest, final)
  if not rok then
    vim.fn.delete(dest)
    if old_stamp then web_stamp_write(plugin_dir, old_stamp) else os.remove(web_stamp_path(plugin_dir)) end
    return false, "could not replace " .. final .. ": " .. tostring(rerr)
  end
  stamp_web(plugin_dir, p.version)
  forget_bad(key)
  return true
end

-- Install the helper from the release this copy matches. Never throws.
-- Returns true when it is in place or there is nothing to install, else
-- false and why. Without opts.force it skips a helper that needs nothing,
-- and one this release does not publish, that did not run here before, or
-- that this machine's ssh-keygen and release keys could not check;
-- opts.force (:JupynvimInstall) fetches it regardless. opts.built: a cargo
-- build of the installer's own just built it (the core had no prebuilt
-- that ran), so it is stamped as the installer's and kept, and a later
-- release replaces it like any helper the installer put there.
function M.run_web(plugin, opts)
  opts = opts or {}
  local ok, res, why = pcall(function()
    local plugin_dir = resolve_dir(plugin)
    if not plugin_dir or vim.fn.filereadable(plugin_dir .. "/core/Cargo.toml") ~= 1 then
      return false, "not a jupynvim checkout: " .. tostring(plugin_dir)
    end
    local t = M._web_target()
    if not t then return true, "no web engine prebuilt is made for this platform" end
    local want = M.source_version(plugin_dir)
    if opts.built and vim.uv.fs_stat(M.web_path(plugin_dir)) then
      stamp_web(plugin_dir, want)
      return true, "cargo built it"
    end
    if not opts.force then
      local need, nwhy = M.web_needs_install(plugin_dir, want)
      if not need then return true, nwhy end
    end
    local tag = detect_tag(plugin_dir)
    if not tag then return false, "no release tag found" end
    local key = tag .. "|web-" .. t.target
    if not opts.force then
      local bad = M.known_bad(tag, "web-" .. t.target, plugin_dir)
      if bad then return false, bad end
    end
    local final = M.web_path(plugin_dir)
    M._make_dir(vim.fs.dirname(final))
    local fok, reason, not_published = M._fetch_web(tag, t, final, want, plugin_dir)
    if fok then
      web_look_again()
      vim.notify(("jupynvim: jupynvim-web %s installed"):format(t.target), vim.log.levels.INFO)
      return true
    end
    if not_published then remember_bad(key, reason, M.LIB_RECHECK_S) end
    return false, reason
  end)
  if not ok then res, why = false, tostring(res) end
  if not res then
    vim.notify(("jupynvim: jupynvim-web not installed (%s); only the web engine needs it"):format(tostring(why)),
      vim.log.levels.WARN)
  end
  return res, why
end

-- The helper's install in a Neovim of its own, for the web engine's first
-- request with no helper in the plugin's place: the download and the check
-- never block the editor. on_done(ok, output) runs on the main loop.
-- Returns whether the install started.
function M.run_web_background(plugin_dir, on_done)
  local ok, err = pcall(vim.system, {
    vim.v.progpath, "--clean", "--headless", "-l",
    plugin_dir .. "/lua/jupynvim/backend/install_web_job.lua", plugin_dir,
  }, { text = true }, function(res)
    vim.schedule(function()
      local out, errs = vim.trim(res.stdout or ""), vim.trim(res.stderr or "")
      local msg = (out ~= "" and errs ~= "") and (out .. "\n" .. errs) or (out .. errs)
      if on_done then on_done(res.code == 0 and out:find("jnv-web ok", 1, true) ~= nil, msg) end
    end)
  end)
  if not ok then return false, tostring(err) end
  return true
end

M._detect_target = detect_target
M._detect_targets = detect_targets
M._published = PUBLISHED
M._detect_tag = detect_tag
M._own_root = own_root

return M
