-- Installing the backend binary without lazy.nvim (#33).
--
-- Only lazy's build hook ever installed jupynvim-core. With vim.pack nothing
-- did, and opening a notebook died with "spawn failed: ENOENT". The one
-- manual route broke in v0.4.3 as well: install.lua became a shim that
-- require()d the real module, and vim.pack runs its install hook before the
-- plugin is on 'runtimepath', so the hook failed with "module not found".
--
-- Nothing here touches the network: the download is stubbed, and the
-- "binaries" are shell scripts that answer --version. Every asset served
-- has a signature made with a throwaway release key that the plugin copy
-- lists, and the real ssh-keygen checks it.

local fails = 0
-- A FAIL line starts on a line of its own: a notice Neovim prints here
-- (headless, the real vim.notify) ends without a newline, and run_all.sh's
-- spec_out shows the lines that start with FAIL.
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("\nFAIL " .. name .. (detail and ("  -- " .. detail) or "") .. "\n"); fails = fails + 1 end
end

local REPO = vim.fn.getcwd()
local tmp = vim.fn.tempname()
-- where vim.pack puts a plugin: stdpath("data")/site/pack/core/opt/<name>
local PACK = tmp .. "/site/pack/core/opt/jupynvim"
vim.fn.mkdir(PACK .. "/core", "p")
vim.fn.system({ "cp", "-R", REPO .. "/lua", PACK .. "/lua" })
vim.fn.system({ "cp", REPO .. "/core/Cargo.toml", PACK .. "/core/Cargo.toml" })

local function manifest_version(dir)
  for line in io.lines(dir .. "/core/Cargo.toml") do
    local v = line:match('^version%s*=%s*"([^"]+)"')
    if v then return v end
  end
end
local VERSION = manifest_version(REPO)

-- No jupynvim-core from the host's PATH, and a state dir of our own, so the
-- checks below see only what they set up.
local BIN = tmp .. "/bin"
vim.fn.mkdir(BIN, "p")
vim.env.PATH = BIN .. ":/usr/bin:/bin:/usr/sbin:/sbin"
local real_stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  if what == "state" then return tmp .. "/state" end
  return real_stdpath(what)
end

-- Every download a case does not stub goes to a release of our own that
-- does not exist, so no case can reach the network, even by mistake.
local NO_RELEASE = "file://" .. tmp .. "/no-release"
vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE

-- The in-process library (libjupynvim): the prebuilt each machine gets, as
-- the release workflow publishes them, and the files cargo built here.
local LIB_EXPECT = {
  { "Darwin", "arm64",   "aarch64-apple-darwin",      "dylib" },
  { "Darwin", "x86_64",  "x86_64-apple-darwin",       "dylib" },
  { "Linux",  "x86_64",  "x86_64-unknown-linux-gnu",  "so" },
  { "Linux",  "aarch64", "aarch64-unknown-linux-gnu", "so" },
  { "Linux",  "arm64",   "aarch64-unknown-linux-gnu", "so" },
}
local LIB_ALL = {}   -- the four published assets
for i = 1, 4 do LIB_ALL[i] = { target = LIB_EXPECT[i][3], ext = LIB_EXPECT[i][4] } end
local HOST_LT
do
  local u = vim.uv.os_uname()
  for _, e in ipairs(LIB_EXPECT) do
    if e[1] == u.sysname and e[2] == u.machine then HOST_LT = { target = e[3], ext = e[4] } end
  end
end
local HOST_EXT = vim.uv.os_uname().sysname == "Darwin" and "dylib" or "so"
local REAL_LIB = REPO .. "/core/target/release/libjupynvim." .. HOST_EXT
local FAKE_LIB = REPO .. "/core/target/release/examples/libjnv_fake." .. HOST_EXT
local LIBF = PACK .. "/core/target/release/libjupynvim." .. HOST_EXT
local LSTAMP = PACK .. "/core/target/release/.libjupynvim-installed"
-- The web engine's helper and the installer's stamp for it.
local WEBF = PACK .. "/core/target/release/jupynvim-web"
local WSTAMP = PACK .. "/core/target/release/.jupynvim-web-installed"
local FAILED_JSON = tmp .. "/state/jupynvim/prebuilt_failed.json"
local TAG = "v" .. VERSION

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("*a"); f:close()
  return s
end
local function write_file(p, s)
  vim.fn.mkdir(vim.fn.fnamemodify(p, ":h"), "p")
  local f = assert(io.open(p, "wb")); f:write(s); f:close()
end
local function exists(p) return vim.uv.fs_stat(p) ~= nil end
local function same_file(a, b)
  local x, y = read_file(a), read_file(b)
  return x ~= nil and x == y
end
local function sha256(p) return vim.fn.system({ "shasum", "-a", "256", p }):match("^(%x+)") end
-- The installer's stamp for the library: its version, then the file's
-- size:mtime.sec:mtime.nsec, so a file put there later no longer matches.
local function write_lib_stamp(version)
  local st = vim.uv.fs_stat(LIBF)
  write_file(LSTAMP, version .. "\n" .. ("%d:%d:%d"):format(st.size, st.mtime.sec, st.mtime.nsec) .. "\n")
end
-- A case whose code throws (a function the installer does not have) is a
-- failure, and the cases after it still run.
local function case(name, fn)
  local ok, err = pcall(fn)
  if not ok then chk(name, false, tostring(err)) end
end
-- The notices fn gives, as { text, level }, then what it returned.
local function capture(fn)
  local notes, real = {}, vim.notify
  vim.notify = function(m, lvl) notes[#notes + 1] = { tostring(m), lvl } end
  local ok, a, b = pcall(fn)
  vim.notify = real
  return notes, ok, a, b
end
local function noted(notes, lvl, needle)
  for _, n in ipairs(notes) do
    if n[2] == lvl and n[1]:find(needle, 1, true) then return true end
  end
  return false
end
local function at_level(notes, lvl)
  local out = {}
  for _, n in ipairs(notes) do if n[2] == lvl then out[#out + 1] = n[1] end end
  return out
end
local function starts(s, head) return type(s) == "string" and s:sub(1, #head) == head end

-- ── release signatures ──────────────────────────────────────────────────
-- The installer uses an asset only when <asset>.sig, made with ssh-keygen
-- -Y sign for the namespace jupynvim-release-<tag>, verifies against a key
-- in the plugin's keys/allowed_signers. The plugin copy lists a throwaway
-- release key made here; the other key is one it does not list. Signing
-- uses the key files only, never an agent, and absolute tool paths, so it
-- works under the PATHs the cases below take tools away with.
vim.env.SSH_AUTH_SOCK = nil
local REAL_SYSTEM = vim.system
-- Neovim's own vim.notify, before any case stands in for it: a notice is
-- held on the screen only when it went through this one.
local NVIM_NOTIFY = vim.notify
local KEYGEN = vim.fn.exepath("ssh-keygen")
local SHASUM = vim.fn.exepath("shasum")
if KEYGEN == "" or SHASUM == "" then
  io.write("\nFAIL ssh-keygen and shasum must be on PATH: this spec signs with the real ones\n")
  vim.cmd("cquit 1")
end
local KEYS = tmp .. "/keys"
vim.fn.mkdir(KEYS, "p")
local function new_key(name)
  local f = KEYS .. "/" .. name
  local r = REAL_SYSTEM({ KEYGEN, "-q", "-t", "ed25519", "-N", "", "-C", "jnv-test", "-f", f }, { text = true }):wait(30000)
  assert(r.code == 0, "ssh-keygen could not make a key: " .. tostring(r.stderr))
  return f, assert((read_file(f .. ".pub") or ""):match("^(ssh%-ed25519 %S+)"))
end
local RELEASE, RELEASE_PUB = new_key("release")
local OTHER, OTHER_PUB = new_key("other")
-- The plugin copy's keys/allowed_signers: the comment lines the plugin
-- ships with, then the test's release key.
local ALLOWED = PACK .. "/keys/allowed_signers"
local ALLOWED_HEADER = ""
for line in ((read_file(REPO .. "/keys/allowed_signers") or "# Release signing keys for jupynvim.\n") .. "\n"):gmatch("([^\n]*)\n") do
  if line:find("^%s*#") then ALLOWED_HEADER = ALLOWED_HEADER .. line .. "\n" end
end
local ALLOWED_TEXT = ALLOWED_HEADER .. "jupynvim-release " .. RELEASE_PUB .. " jnv-test\n"
write_file(ALLOWED, ALLOWED_TEXT)
-- The armored signature of the file at `path` by opts.key (the release
-- key unless given) for opts.ns (jupynvim-release-<TAG> unless given).
-- One file is signed once per key and namespace in a run.
local SIGNED = {}
local function sign(path, opts)
  opts = opts or {}
  local key, ns = opts.key or RELEASE, opts.ns or ("jupynvim-release-" .. TAG)
  local h = REAL_SYSTEM({ SHASUM, "-a", "256", path }, { text = true }):wait(30000)
  local id = assert((h.stdout or ""):match("^(%x+)"), "cannot hash " .. path) .. " " .. key .. " " .. ns
  if not SIGNED[id] then
    local r = REAL_SYSTEM({ "/bin/sh", "-c", 'exec "$1" -q -Y sign -f "$2" -n "$3" < "$4"', "sh", KEYGEN, key, ns, path },
      { text = true }):wait(30000)
    assert(r.code == 0 and starts(r.stdout, "-----BEGIN SSH SIGNATURE-----"), "ssh-keygen could not sign: " .. tostring(r.stderr))
    SIGNED[id] = r.stdout
  end
  return SIGNED[id]
end

-- macOS stops, with a crash report, a process that runs or loads a Mach-O
-- whose code signature does not match its bytes. So every Mach-O a case
-- here changes (a tampered library, one that no longer matches its stamp)
-- still has to pass codesign --verify: a check that let it through would
-- then load a valid library. Other systems have no code signature.
local DARWIN = vim.uv.os_uname().sysname == "Darwin"
local function is_macho(path)
  local f = io.open(path, "rb")
  local magic = f and f:read(4)
  if f then f:close() end
  return magic == "\207\250\237\254"   -- thin 64-bit, as cargo builds one
end
local function codesign_ok(path)
  local r = REAL_SYSTEM({ "/usr/bin/codesign", "--verify", path }, { text = true }):wait(30000)
  return r ~= nil and r.code == 0
end
-- every Mach-O a case changed, in order: its path and whether it then passed
local changed = {}
local function note_changed(path)
  if DARWIN and is_macho(path) then changed[#changed + 1] = { path, codesign_ok(path) } end
end
-- Where the 16 bytes of a Mach-O's LC_UUID start in the file at `path`, or
-- nil. It is the build's id: nothing reads it when the file runs or loads.
local function macho_uuid_at(path)
  if not is_macho(path) then return nil end
  local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return a + b * 256 + c * 65536 + d * 16777216
  end
  local f = assert(io.open(path, "rb"))
  local head = f:read(32) or ""
  local at, off = nil, 32
  for _ = 1, #head == 32 and u32(head, 17) or 0 do   -- ncmds load commands follow the header
    f:seek("set", off)
    local lc = f:read(8) or ""
    if #lc < 8 then break end
    local cmd, size = u32(lc, 1), u32(lc, 5)
    if cmd == 0x1b then at = off + 8; break end   -- LC_UUID: cmd, cmdsize, uuid[16]
    if size < 8 then break end
    off = off + size
  end
  f:close()
  return at
end
-- Change the file at `path`, which was signed or stamped as it was. A
-- Mach-O on macOS gets one byte of its LC_UUID changed and is then signed
-- again ad hoc, so it loads as the file it was copied from: bytes added
-- past its end cannot be signed, and a changed Mach-O that is not signed
-- again fails codesign --verify. Anything else gets one byte more.
local function change(path)
  local at = DARWIN and macho_uuid_at(path)
  if at then
    local f = assert(io.open(path, "r+b"))
    f:seek("set", at)
    local b = assert(f:read(1), "no byte at " .. at):byte()
    f:seek("set", at)
    f:write(string.char((b + 1) % 256))
    f:close()
    local r = REAL_SYSTEM({ "/usr/bin/codesign", "-f", "-s", "-", path }, { text = true }):wait(30000)
    assert(r and r.code == 0, "codesign could not sign " .. path .. " again: " .. tostring(r and r.stderr))
  else
    local f = assert(io.open(path, "ab")); f:write("#"); f:close()
  end
  note_changed(path)
end
-- The row of a case that changed Mach-Os: each one changed since the count
-- `from` passed codesign --verify.
local function changed_pass(label, from)
  if not DARWIN then
    io.write("   " .. label .. ": " .. vim.uv.os_uname().sysname .. " has no code signature to check\n")
    return
  end
  local bad = {}
  for i = from + 1, #changed do
    if not changed[i][2] then bad[#bad + 1] = vim.fn.fnamemodify(changed[i][1], ":t") end
  end
  chk(label .. " passes codesign --verify", #changed > from and #bad == 0,
      ("%d changed, failing: %s"):format(#changed - from, table.concat(bad, ", ")))
end

-- A binary that downloads and verifies but cannot run here, the way a build
-- against a newer glibc fails on an older distro.
local function broken_binary(path)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = io.open(path, "w")
  f:write("#!/bin/sh\necho \"version 'GLIBC_2.39' not found\" >&2\nexit 1\n")
  f:close()
  vim.fn.setfperm(path, "rwxr-xr-x")
end

-- A dir of links to the named tools (those found), for a PATH that has
-- them and nothing else.
local function links_dir(name, tools)
  local dir = tmp .. "/" .. name
  vim.fn.mkdir(dir, "p")
  for _, tool in ipairs(tools) do
    local at = vim.fn.exepath(tool)
    if at ~= "" then vim.uv.fs_symlink(at, dir .. "/" .. tool) end
  end
  return dir
end
-- A PATH with the tools the stub and the installer run here (cp, chmod,
-- sh and, on macOS, xattr; the fake binaries are #!/bin/sh scripts that
-- use only builtins), and no ssh-keygen (nor shasum or sha256sum).
local NOKEYGEN = links_dir("nokeygen", { "cp", "chmod", "sh", "xattr" })
local function without_keygen(fn)
  local prev = vim.env.PATH
  vim.env.PATH = NOKEYGEN
  local ok, a, b, c = pcall(fn)
  vim.env.PATH = prev
  if not ok then error(a, 0) end
  return a, b, c
end

local function fake_binary(path, version)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = io.open(path, "w")
  f:write("#!/bin/sh\necho 'jupynvim-core " .. version .. "'\n")
  f:close()
  vim.fn.setfperm(path, "rwxr-xr-x")
end

-- A web engine helper that answers --version (and, with mark, notes each
-- run there), served without its execute bit: the installer sets it.
local function fake_web(path, version, mark)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = io.open(path, "w")
  f:write("#!/bin/sh\n" .. (mark and ("echo \"$*\" >> '" .. mark .. "'\n") or "")
    .. "echo 'jupynvim-web " .. version .. "'\n")
  f:close()
  vim.fn.setfperm(path, "rw-r--r--")
end

-- ── the hook vim.pack runs, before the plugin is on 'runtimepath' ────────
local ok, Install = pcall(dofile, PACK .. "/lua/jupynvim/install.lua")
chk("install.lua loads by path with the plugin not on 'runtimepath'",
    ok and type(Install) == "table" and type(Install.run) == "function", tostring(Install))
if not ok then Install = dofile(REPO .. "/lua/jupynvim/backend/install.lua") end
-- The real download, before any case stubs it: only the case that serves a
-- release from disk with the real curl uses it.
local REAL_CURL = Install._curl

-- ── where it installs ────────────────────────────────────────────────────
if Install._resolve_dir then
  chk("run() takes lazy's plugin spec", Install._resolve_dir({ dir = "/x" }) == "/x")
  chk("run() takes vim.pack and mini.deps data", Install._resolve_dir({ path = "/y" }) == "/y")
  chk("run() takes a plain path", Install._resolve_dir("/z") == "/z")
  chk("run() with nothing installs next to itself, not into lazy's directory",
      vim.fn.resolve(Install._resolve_dir() or "") == vim.fn.resolve(PACK),
      tostring(Install._resolve_dir()))
else
  chk("run() accepts vim.pack's { path }", false, "no _resolve_dir")
end

-- A copy inside some other git repository must not borrow that repo's tag.
vim.fn.system({ "git", "-C", tmp, "init", "-q" })
vim.fn.system({ "git", "-C", tmp, "-c", "user.email=t@t", "-c", "user.name=t",
                "commit", "-q", "--allow-empty", "-m", "dotfiles" })
vim.fn.system({ "git", "-C", tmp, "tag", "v9.9" })
chk("the release tag comes from the plugin's own version",
    Install._detect_tag(PACK) == "v" .. VERSION, tostring(Install._detect_tag(PACK)))

-- ── run(): the download, stubbed ─────────────────────────────────────────
local target = Install._detect_target()
local final = PACK .. "/core/target/release/jupynvim-core"
local downloads, last_out, fetched = 0, nil, {}
-- The library's downloads are counted apart, so every count above keeps its
-- meaning; all_urls is every URL a run asked for, in order. The signatures'
-- downloads are counted apart too (sig_downloads), and every URL any run
-- asked for is kept in ever_urls, which no case resets.
local lib_downloads, last_lib_out, lib_fetched, all_urls = 0, nil, {}, {}
local sig_downloads, ever_urls = 0, {}
-- The web engine's helper (jupynvim-web) is counted apart too.
local web_downloads, last_web_out, web_fetched = 0, nil, {}
-- every argv the stub was handed, for the check that each one limits curl
-- to https and file
local all_argv = {}
-- The installer modules the stub stands in for. The locate_core section
-- adds the one connect.lua requires.
local STUBS = { Install }
local NOT_FOUND = "curl: (22) The requested URL returned error: 404"
-- A release that serves opts.served for every core asset, or
-- opts.served[target] per asset. opts.fail, or opts.fail[target], is what
-- curl prints when the download fails. opts.vanish reports a download that
-- left no file behind.
-- The library: opts.lib (a path, or a path per target) is served as
-- libjupynvim-<target>.<ext>; opts.lib_fail is what curl prints instead
-- (true: a 404). A release without opts.lib does not publish the library
-- (404), so a case that predates it keeps its result.
-- The web engine's helper: opts.web (a path, or a path per target) is
-- served as jupynvim-web-<target>, opts.web_fail is what curl prints
-- instead (true: a 404), and opts.web_sig says which signature it has, as
-- opts.lib_sig does. A release without opts.web does not publish it (404).
-- Signatures: every asset it serves has <asset>.sig, as the release
-- workflow publishes it. opts.sig (the core's, a value or one per target)
-- and opts.lib_sig (the library's) say which: nil or "good" (the release
-- key, for jupynvim-release-<TAG>), "missing" (a 404), "other" (a key the
-- plugin does not list), "replay" (the release key, for the namespace of
-- another release), "garbage" (text that is no signature), "tampered" (a
-- good signature, but the download is not the bytes that were signed: one
-- byte more, or, for a Mach-O on macOS, one byte changed and the file
-- signed again ad hoc, see change) or
-- a text starting "curl:" (fetching the .sig fails with it). The release
-- publishes no SHA256SUMS: nothing may ask for it. opts.sums = "tampered"
-- is the proposal's first proof case: the release then also answers
-- SHA256SUMS, one line listing the SHA-256 of the bytes the core download
-- gets (tampered ones too) for the last core asset asked for, and
-- SHA256SUMS.sig, a real signature by the release key for <TAG> over the
-- line of the untampered bytes, so it looks valid but is not for this file.
local function stub_release(opts)
  local function pick(v, t) if type(v) == "table" then return v[t] end return v end
  local function out_of(args)
    for i, a in ipairs(args) do if a == "-o" then return args[i + 1] end end
  end
  local function tamper(path, how)
    if how == "tampered" then change(path) end
  end
  local last_core_t = target
  -- the SHA256SUMS line of the core asset for `t`, over the bytes the
  -- download gets (tampered) or the bytes that were signed
  local function sums_line(t, tampered)
    local p = tmp .. "/sums-bytes"
    write_file(p, (read_file(pick(opts.served, t)) or "") .. ((tampered and pick(opts.sig, t) == "tampered") and "#" or ""))
    local h = REAL_SYSTEM({ SHASUM, "-a", "256", p }, { text = true }):wait(30000)
    return assert((h.stdout or ""):match("^(%x+)")) .. "  jupynvim-core-" .. t .. "\n"
  end
  local function curl(args)
    local url = args[#args]
    all_urls[#all_urls + 1] = url
    ever_urls[#ever_urls + 1] = url
    all_argv[#all_argv + 1] = args
    if opts.sums == "tampered" and url:find("/SHA256SUMS%.sig$") then
      local p = tmp .. "/sums-signed"
      write_file(p, sums_line(last_core_t, false))
      write_file(out_of(args), sign(p))
      return "", true
    end
    if opts.sums == "tampered" and url:find("/SHA256SUMS$") then
      local text, out = sums_line(last_core_t, true), out_of(args)
      if not out then return text, true end
      write_file(out, text)
      return "", true
    end
    local name = url:match("([^/]*)%.sig$")
    if name then
      sig_downloads = sig_downloads + 1
      local served, how
      local slt = name:match("^libjupynvim%-([%w_%-]+)%.%a+$")
      local swt = name:match("^jupynvim%-web%-([%w_%-]+)$")
      if slt then
        served, how = pick(opts.lib, slt), pick(opts.lib_sig, slt)
      elseif swt then
        served, how = pick(opts.web, swt), pick(opts.web_sig, swt)
      else
        local t = name:match("^jupynvim%-core%-([%w_%-]+)$")
        served, how = t and pick(opts.served, t), pick(opts.sig, t)
      end
      if not served or how == "missing" then return NOT_FOUND, false end
      if type(how) == "string" and how:find("^curl:") then return how, false end
      local text
      if how == "garbage" then text = "not a signature\n"
      elseif how == "other" then text = sign(served, { key = OTHER })
      elseif how == "replay" then text = sign(served, { ns = "jupynvim-release-v0.0.1" })
      else text = sign(served) end
      write_file(out_of(args), text)
      return "", true
    end
    local lt = url:match("libjupynvim%-([%w_%-]+)%.(%a+)$")
    if lt then
      lib_downloads = lib_downloads + 1
      lib_fetched[#lib_fetched + 1] = lt
      local served, fail = pick(opts.lib, lt), pick(opts.lib_fail, lt)
      if fail or not served then
        return type(fail) == "string" and fail or NOT_FOUND, false
      end
      local out = out_of(args)
      last_lib_out = out
      vim.fn.system({ "cp", served, out })
      tamper(out, pick(opts.lib_sig, lt))
      return "", true
    end
    local wt = url:match("/jupynvim%-web%-([%w_%-]+)$")
    if wt then
      web_downloads = web_downloads + 1
      web_fetched[#web_fetched + 1] = wt
      local served, fail = pick(opts.web, wt), pick(opts.web_fail, wt)
      if fail or not served then
        return type(fail) == "string" and fail or NOT_FOUND, false
      end
      local out = out_of(args)
      last_web_out = out
      vim.fn.system({ "cp", served, out })
      tamper(out, pick(opts.web_sig, wt))
      return "", true
    end
    local t = url:match("jupynvim%-core%-([%w_%-]+)$")
    -- anything else (SHA256SUMS among them) is not published
    if not t then return NOT_FOUND, false end
    last_core_t = t
    downloads = downloads + 1
    fetched[#fetched + 1] = t
    local fail = pick(opts.fail, t)
    if fail then return fail == true and NOT_FOUND or fail, false end
    local out = out_of(args)
    last_out = out
    if not opts.vanish then
      vim.fn.system({ "cp", pick(opts.served, t), out })
      tamper(out, pick(opts.sig, t))
    end
    return "", true
  end
  for _, m in ipairs(STUBS) do m._curl = curl end
end

if target then
  local served = tmp .. "/served-binary"
  fake_binary(served, VERSION)

  stub_release({ served = served })
  local asset = "jupynvim-core-" .. target
  downloads, sig_downloads, all_urls = 0, 0, {}
  local vnotes, rok, rerr = capture(function() return Install.run({ path = PACK }) end)
  chk("a verified download is installed", rok and vim.fn.executable(final) == 1, tostring(rerr))
  chk("its signature is fetched beside it, one request each",
      downloads == 1 and sig_downloads == 1 and all_urls[1] == NO_RELEASE .. "/" .. TAG .. "/" .. asset
      and all_urls[2] == NO_RELEASE .. "/" .. TAG .. "/" .. asset .. ".sig", table.concat(all_urls, " "))
  chk("and the install says the signature was verified",
      noted(vnotes, vim.log.levels.INFO, "jupynvim: signature verified"), vim.inspect(vnotes))
  chk("no partial download is left behind", #vim.fn.glob(final .. ".download*", false, true) == 0)
  chk("each download gets a name of its own, so two installs cannot clobber it",
      last_out ~= nil and last_out:find(".download." .. vim.fn.getpid(), 1, true) ~= nil, tostring(last_out))

  -- A release whose signature does not hold must leave the working binary
  -- alone: refused before it is renamed in, nothing left beside it, one
  -- ERROR notice that names the asset and the release, and not remembered
  -- (a mirror that is fixed works on the next try).
  local before = read_file(final)
  local function bad(why) return "signature: " .. asset .. " from " .. TAG .. " failed its signature check (" .. why end
  local CURL6 = "curl: (6) Could not resolve host: mirror.example"
  for _, c in ipairs({
    { "tampered", bad(""), nil, "a download with a byte more than was signed" },
    { "missing", "signature: " .. TAG .. " publishes no signature for " .. asset, nil, "a missing signature" },
    { "other", bad(""), nil, "a signature by a key the plugin does not list" },
    { "replay", bad(""), nil, "a signature for another release" },
    { "garbage", bad(""), nil, "a signature that is not one" },
    { CURL6 .. "\n" .. CURL6, "signature: " .. asset .. ".sig from " .. TAG .. " could not be downloaded (" .. CURL6 .. ")",
      "jupynvim: the signature of " .. asset .. " from " .. TAG .. " could not be downloaded (" .. CURL6 .. "). Refusing it.",
      "a signature that could not be downloaded" },
  }) do
    local how, why, notice, label = c[1], c[2], c[3], c[4]
    stub_release({ served = served, sig = how })
    downloads, sig_downloads = 0, 0
    local notes, nok, nerr = capture(function() return Install.run({ path = PACK }, { no_cargo = true }) end)
    local errors = at_level(notes, vim.log.levels.ERROR)
    local head = "jupynvim: could not install the prebuilt jupynvim-core of " .. TAG .. " (" .. target .. ": " .. why
    chk(label .. " is refused and leaves the installed binary untouched",
        nok == false and read_file(final) == before and #vim.fn.glob(final .. ".download*", false, true) == 0
        and downloads == 1 and sig_downloads == 1, ("%s / %d + %d downloads"):format(tostring(nerr), downloads, sig_downloads))
    chk(label .. ": one ERROR notice, naming " .. asset .. (notice and "" or (" and " .. TAG)),
        #errors == 1 and errors[1]:find(asset, 1, true) ~= nil and (notice ~= nil or errors[1]:find(TAG, 1, true) ~= nil)
        and (notice == nil or errors[1] == notice) and errors[1]:find("Refusing it.", 1, true) ~= nil, vim.inspect(notes))
    chk(label .. ": the error of a run without cargo says why", starts(tostring(nerr), head), tostring(nerr))
    chk(label .. ": not remembered", Install.known_bad(TAG, target) == nil, tostring(Install.known_bad(TAG, target)))
  end

  -- a Ctrl-C during the signature's download (what vim.fn.system leaves in
  -- v:shell_error) is not a release that failed anything
  stub_release({ served = served })
  local curl_stub = Install._curl
  ---@diagnostic disable-next-line: duplicate-set-field
  Install._curl = function(args)
    if args[#args]:find("%.sig$") then return "", false, -2, true end
    return curl_stub(args)
  end
  local inotes, iok, ierr = capture(function() return Install.run({ path = PACK }, { no_cargo = true }) end)
  Install._curl = curl_stub
  chk("a Ctrl-C during the signature's download leaves the installed binary untouched", iok == false
      and read_file(final) == before and #vim.fn.glob(final .. ".download*", false, true) == 0, tostring(ierr))
  chk("and the notice says it was interrupted, and no more", noted(inotes, vim.log.levels.ERROR,
      "jupynvim: the download of " .. asset .. ".sig from " .. TAG .. " was interrupted. Refusing " .. asset .. "."),
      vim.inspect(inotes))
  chk("and it is not remembered", Install.known_bad(TAG, target) == nil, tostring(Install.known_bad(TAG, target)))

  -- verifies, but does not run here: never renamed in, and remembered
  os.remove(final)
  local glibc = tmp .. "/served-glibc"
  broken_binary(glibc)
  stub_release({ served = glibc })
  downloads = 0
  local gok, gerr = pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("a prebuilt that does not run here is not installed", not gok and vim.fn.filereadable(final) == 0,
      tostring(gerr))
  chk("and the error says why", tostring(gerr):find("does not run here", 1, true) ~= nil
      and tostring(gerr):find("GLIBC", 1, true) ~= nil, tostring(gerr))
  local first = downloads
  pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("the next first-use install does not fetch it again", downloads == first,
      (downloads - first) .. " more downloads")
  pcall(Install.run, { path = PACK }, { no_cargo = true, force = true })
  chk(":JupynvimInstall tries it again", downloads > first)
  downloads = 0
  pcall(Install.run, { dir = PACK })
  chk("so does a build hook", downloads > 0, downloads .. " downloads")

  -- one that runs clears the entry, so a later first-use install fetches it
  stub_release({ served = served })
  local cok, cerr = pcall(Install.run, { path = PACK }, { force = true })
  chk("a prebuilt that runs clears its entry", cok and Install.known_bad("v" .. VERSION, target) == nil,
      tostring(cerr) .. " / " .. tostring(Install.known_bad("v" .. VERSION, target)))
  os.remove(final)
  downloads = 0
  pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("and the install on first use fetches it again", downloads == 1 and vim.fn.executable(final) == 1,
      downloads .. " downloads")

  -- slow to answer, the way a first exec behind a virus scanner can be: not
  -- installed this time, but not remembered as a prebuilt that does not run
  os.remove(final)
  local slow = tmp .. "/served-slow"
  local sf = io.open(slow, "w")
  sf:write("#!/bin/sh\nexec sleep 30\n")
  sf:close()
  vim.fn.setfperm(slow, "rwxr-xr-x")
  stub_release({ served = slow })
  local sok, serr = pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("a prebuilt that does not answer in time is not installed",
      not sok and vim.fn.filereadable(final) == 0, tostring(serr))
  chk("and is not remembered as one that does not run here",
      Install.known_bad("v" .. VERSION, target) == nil, tostring(Install.known_bad("v" .. VERSION, target)))
  stub_release({ served = served })
  downloads = 0
  pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("so the next first-use install fetches it", downloads == 1 and vim.fn.executable(final) == 1,
      downloads .. " downloads")

  -- curl said it downloaded, but there is no file to check
  os.remove(final)
  stub_release({ served = served, vanish = true })
  local vok, verr = pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("a download that left no file fails its signature check", not vok and vim.fn.filereadable(final) == 0
      and tostring(verr):find(asset .. " from " .. TAG .. " failed its signature check (the download is gone)", 1, true) ~= nil
      and #vim.fn.glob(final .. ".download*", false, true) == 0, tostring(verr))

  os.remove(tmp .. "/state/jupynvim/prebuilt_failed.json")   -- a real download failure, not a skip
  stub_release({ served = served, fail = true })
  local fok, ferr = pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("a failed download with no_cargo says how to fix it, without building",
      not fok and tostring(ferr):find(":JupynvimInstall", 1, true) ~= nil, tostring(ferr))
  os.remove(final)
else
  io.write("  skip run(): no prebuilt target for this machine\n")
end

-- ── Linux: the glibc asset only when the musl one is not published ──────
-- Linux tries the static musl asset, then the glibc name that releases
-- before it have. Only a 404 says the second one might be there. Offline,
-- or behind a firewall that drops packets, every asset fails the same way,
-- and trying the second one doubled the freeze on the first open, 46s to
-- 92s. A musl asset that is published but will not run has the same bytes
-- under the glibc name, so that one fails too. The host here may be a Mac,
-- so pretend to be Linux; the fake binaries are shell scripts and run on
-- either.
do
  local real_uname = vim.uv.os_uname
  local machine = "x86_64"
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.uv.os_uname = function()
    local u = real_uname(); u.sysname, u.machine = "Linux", machine; return u
  end
  local MUSL, GNU = "x86_64-unknown-linux-musl", "x86_64-unknown-linux-gnu"
  local FAILED = tmp .. "/state/jupynvim/prebuilt_failed.json"
  local good, bad = tmp .. "/served-linux", tmp .. "/served-linux-broken"
  fake_binary(good, VERSION)
  broken_binary(bad)
  local function attempt(opts)
    os.remove(final)
    os.remove(FAILED)
    downloads, fetched = 0, {}
    stub_release(opts)
    return pcall(Install.run, { path = PACK }, { no_cargo = true })
  end
  local function times(str, pat) local n = 0; for _ in str:gmatch(pat) do n = n + 1 end; return n end

  chk("Linux tries musl, then the glibc name", vim.deep_equal(Install._detect_targets(), { MUSL, GNU }))

  local rok, rerr = attempt({ served = good })
  chk("a musl build that runs is installed, and the glibc one never fetched",
      rok and vim.fn.executable(final) == 1 and vim.deep_equal(fetched, { MUSL }), table.concat(fetched, ","))

  -- curl --retry 3 prints the same error once per attempt
  local timeout = string.rep("curl: (28) Failed to connect to github.com port 443 after 10002 ms: " ..
    "Timeout was reached\n", 4)
  rok, rerr = attempt({ served = good, fail = timeout })
  chk("a blackholed GitHub is not tried again for the glibc asset",
      not rok and vim.deep_equal(fetched, { MUSL }), table.concat(fetched, ", "))
  chk("and the error quotes curl once, not once per retry",
      times(tostring(rerr), "curl: %(28%)") == 1, tostring(rerr))

  attempt({ served = good, fail = string.rep("curl: (6) Could not resolve host: github.com\n", 4) })
  chk("offline, the glibc asset is not tried either", vim.deep_equal(fetched, { MUSL }),
      table.concat(fetched, ", "))

  -- a release from before the musl build. curl 8 over HTTP/2 exits 56 on a
  -- 404, not 22, so the message is what tells it apart.
  for _, gone in ipairs({ "curl: (56) The requested URL returned error: 404",
                          "curl: (22) The requested URL returned error: 404 Not Found" }) do
    rok, rerr = attempt({ served = good, fail = { [MUSL] = gone } })
    chk("a release without the musl asset installs the glibc one " .. gone:match("%(%d+%)"),
        rok and vim.deep_equal(fetched, { MUSL, GNU }) and vim.fn.executable(final) == 1,
        tostring(rerr) .. " / " .. table.concat(fetched, ", "))
  end
  chk("and a missing asset is not remembered as one that does not run",
      not Install.known_bad("v" .. VERSION, MUSL))

  attempt({ served = bad })
  chk("a musl asset that does not run is not fetched again as the glibc copy",
      vim.deep_equal(fetched, { MUSL }), table.concat(fetched, ", "))
  downloads, fetched = 0, {}
  pcall(Install.run, { path = PACK }, { no_cargo = true })
  chk("nor on the next first open", #fetched == 0, table.concat(fetched, ", "))

  -- A refused signature is about the asset the release does publish: the
  -- glibc copy is not tried (only a 404 on the asset itself moves on), and
  -- the one ERROR names the musl asset.
  for _, how in ipairs({ "missing", "other" }) do
    local notes, _, sok, serr = capture(function() return attempt({ served = good, sig = { [MUSL] = how } }) end)
    local errors = at_level(notes, vim.log.levels.ERROR)
    chk("a musl asset whose signature is " .. how .. " is refused, and the glibc copy is not tried",
        sok == false and vim.deep_equal(fetched, { MUSL }) and vim.fn.filereadable(final) == 0,
        tostring(serr) .. " / " .. table.concat(fetched, ", "))
    chk("a musl asset whose signature is " .. how .. ": one ERROR, naming jupynvim-core-" .. MUSL,
        #errors == 1 and errors[1]:find("jupynvim-core-" .. MUSL, 1, true) ~= nil, vim.inspect(notes))
  end

  -- Linux on arm64 (uname says aarch64, or arm64 on some kernels) gets
  -- the static musl build for arm64, signed like every other asset
  local ARM = "aarch64-unknown-linux-musl"
  for _, m in ipairs({ "aarch64", "arm64" }) do
    machine = m
    local targets = Install._detect_targets()
    all_urls = {}
    rok, rerr = attempt({ served = good })
    chk("Linux " .. m .. " gets the " .. ARM .. " core prebuilt", vim.deep_equal(targets, { ARM }), vim.inspect(targets))
    chk("Linux " .. m .. ": a signed one that runs is installed", rok and vim.deep_equal(fetched, { ARM })
        and vim.fn.executable(final) == 1 and all_urls[1] == NO_RELEASE .. "/" .. TAG .. "/jupynvim-core-" .. ARM
        and all_urls[2] == all_urls[1] .. ".sig", tostring(rerr) .. " / " .. table.concat(all_urls, " "))
  end
  machine = "x86_64"

  os.remove(final)
  os.remove(FAILED)
  vim.uv.os_uname = real_uname
end

-- ── a cargo build the installer made is not one of your own ─────────────
-- :JupynvimInstall builds with cargo where no prebuilt runs. That left the
-- same metadata as a build of your own, so later updates never fetched the
-- release that did run, and warned on every start instead.
do
  local rel = PACK .. "/core/target/release"
  local cargo = BIN .. "/cargo"
  local f = io.open(cargo, "w")
  f:write("#!/bin/sh\nmkdir -p '" .. rel .. "/.fingerprint'\n" ..
          "printf '#!/bin/sh\\necho jupynvim-core " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-core'\n" ..
          "chmod +x '" .. rel .. "/jupynvim-core'\n")
  f:close()
  vim.fn.setfperm(cargo, "rwxr-xr-x")
  local real_uname = vim.uv.os_uname
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.uv.os_uname = function() local u = real_uname(); u.sysname, u.machine = "Plan9", "mips"; return u end
  local bok, berr = pcall(Install.run, { path = PACK }, { force = true })
  vim.uv.os_uname = real_uname
  chk("with no prebuilt the installer builds with cargo (precondition)", bok ~= nil
      and vim.fn.isdirectory(rel .. "/.fingerprint") == 1, tostring(berr))
  chk("and that build is not taken for one of your own", not Install.is_dev_build(PACK))
  vim.wait(1100)   -- a rebuild of your own has a new mtime
  fake_binary(final, VERSION)
  chk("a build of your own after it is", Install.is_dev_build(PACK))
  os.remove(cargo)
  vim.fn.delete(rel, "rf")
end

-- ── the in-process library (libjupynvim) ────────────────────────────────
-- The installer fetches libjupynvim with the core: the same release, its
-- signature checked the same way, then a check in a Neovim of its own that
-- it loads here and is this plugin's version, and only then the rename into
-- place. The library served here is the real one cargo built, and the probe
-- really loads it; the fake library answers a wrong ABI or version
-- (JNV_FAKE, which the probe inherits).
local BUILD_HINT = "build them first: cd core && cargo build --release && cargo build --release --examples"
chk("the real library is built (" .. REAL_LIB .. ")", exists(REAL_LIB), BUILD_HINT)
chk("the fake library is built (" .. FAKE_LIB .. ")", exists(FAKE_LIB), BUILD_HINT)
chk("the installer has the library functions",
    type(Install._lib_target) == "function" and type(Install.run_lib) == "function"
    and type(Install.run_lib_background) == "function", "no Install._lib_target, run_lib or run_lib_background")

local real_uname0 = vim.uv.os_uname
local function as_uname(sys, mach, fn)
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.uv.os_uname = function() local u = real_uname0(); u.sysname, u.machine = sys, mach; return u end
  local ok, a, b = pcall(fn)
  vim.uv.os_uname = real_uname0
  if not ok then error(a, 0) end
  return a, b
end

case("the library prebuilt each platform gets", function()
  for _, e in ipairs(LIB_EXPECT) do
    local t, name = as_uname(e[1], e[2], function() return Install._lib_target(), Install.lib_name() end)
    chk(("%s %s gets the %s library prebuilt"):format(e[1], e[2], e[3]),
        type(t) == "table" and t.target == e[3] and t.ext == e[4], vim.inspect(t))
    chk(("and names it libjupynvim.%s (%s %s)"):format(e[4], e[1], e[2]), name == "libjupynvim." .. e[4], tostring(name))
  end
  local none = as_uname("Plan9", "mips", function() return Install._lib_target() end)
  chk("Plan9 mips gets no library prebuilt", none == nil, vim.inspect(none))
  local all = {}
  for _, t in ipairs(Install._lib_targets_all()) do all[#all + 1] = t.target .. "." .. t.ext end
  chk("the release publishes four library prebuilts", vim.deep_equal(all, {
    "aarch64-apple-darwin.dylib", "x86_64-apple-darwin.dylib",
    "x86_64-unknown-linux-gnu.so", "aarch64-unknown-linux-gnu.so" }), table.concat(all, ", "))
  chk("each as libjupynvim-<target>.<ext>",
      Install._lib_asset({ target = "x86_64-unknown-linux-gnu", ext = "so" }) == "libjupynvim-x86_64-unknown-linux-gnu.so")
  chk("the library is installed next to jupynvim-core", Install.lib_path(PACK) == LIBF, tostring(Install.lib_path(PACK)))
end)

-- ── the release workflow publishes what the installer fetches ──────────
-- The installer asks the release for jupynvim-core-<target> and
-- libjupynvim-<target>.<ext>, each with its signature. A workflow that
-- names one differently, builds a core for no row the installer fetches,
-- publishes a binary its checks never ran, or publishes without signing,
-- ships a release every install of that platform refuses or cannot find.
case("the release workflow publishes every library the installer fetches", function()
  local path = REPO .. "/.github/workflows/release.yml"
  local text = read_file(path)
  chk("the release workflow is there (" .. path .. ")", text ~= nil)
  if not text then return end
  local lines = vim.split(text, "\n", { plain = true })
  -- One job: from its "  <name>:" line to the next job's.
  local function job(name)
    local out, inside = {}, false
    for _, l in ipairs(lines) do
      if l:match("^  [%w_%-]+:%s*$") then inside = (l == "  " .. name .. ":") end
      if inside then out[#out + 1] = l end
    end
    return out
  end
  local function value(s)
    s = s:gsub("%s+#.*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
    return (s:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1"))
  end
  -- The rows of a job's matrix include list, each a table of its keys.
  local function matrix_rows(jl)
    local rows, row, at, seen = {}, nil, nil, false
    for _, l in ipairs(jl) do
      if l:match("^%s*include:%s*$") then seen = true
      elseif seen then
        local ind, k, v = l:match("^(%s*)%- ([%w_]+):(.*)$")
        if ind then
          row = { [k] = value(v) }; rows[#rows + 1] = row; at = #ind + 2
        elseif l:match("^%s*steps:%s*$") then break
        elseif row then
          local ind2, k2, v2 = l:match("^(%s*)([%w_]+):(.*)$")
          if ind2 and #ind2 == at then row[k2] = value(v2) end
        end
      end
    end
    return rows
  end
  -- A line that is a comment (YAML or shell) does not count: a check that
  -- is commented out is a check that no longer runs.
  local function has(jl, needle)
    for _, l in ipairs(jl) do
      if not l:match("^%s*#") and l:find(needle, 1, true) then return l end
    end
    return nil
  end
  local function count(jl, pat)
    local n = 0
    for _, l in ipairs(jl) do if not l:match("^%s*#") and l:match(pat) then n = n + 1 end end
    return n
  end

  local lib = job("build-lib")
  chk("release.yml has a build-lib job", #lib > 0)
  local rows = matrix_rows(lib)
  local want, got = {}, {}
  for _, t in ipairs(Install._lib_targets_all()) do want[#want + 1] = t.target .. "." .. t.ext end
  for _, r in ipairs(rows) do got[#got + 1] = tostring(r.target) .. "." .. tostring(r.ext) end
  table.sort(want); table.sort(got)
  for _, w in ipairs(want) do
    chk("build-lib has a matrix row for " .. w, vim.tbl_contains(got, w), table.concat(got, ", "))
  end
  chk("and builds no library the installer never fetches", vim.deep_equal(want, got),
      "workflow " .. table.concat(got, ", ") .. "; installer " .. table.concat(want, ", "))
  local stage = 'out="dist/libjupynvim-${{ matrix.target }}.${{ matrix.ext }}"'
  chk("build-lib stages each library as libjupynvim-<target>.<ext>", has(lib, stage) ~= nil, stage)
  chk("and checks that file with native_artifact.py",
      has(lib, 'native_artifact.py "$out" --target ${{ matrix.target }}') ~= nil)
  chk("and loads that file with abi_check, against the plugin's version",
      has(lib, '"$RUNNER_TEMP/abi_check" "$out" "$version"') ~= nil)
  -- The installer wants the library to report the first version line of
  -- core/Cargo.toml (detect_tag is "v" .. that), so the check must too.
  chk("the version abi_check gets is read from core/Cargo.toml",
      has(lib, "version=$(sed -n 's/^version *= *\"\\([^\"]*\\)\".*/\\1/p' core/Cargo.toml | head -n 1)") ~= nil)
  chk("and never from the tag", not has(lib, "GITHUB_REF") and not has(lib, "github.ref"))
  chk("and set only there", count(lib, "^%s*version=") == 1, tostring(count(lib, "^%s*version=")))
  chk("build-lib uploads the staged libraries", has(lib, "path: dist/libjupynvim-*") ~= nil)
  local glibc_rows = 0
  for _, r in ipairs(rows) do
    if r.ext == "so" then
      glibc_rows = glibc_rows + 1
      chk("the " .. tostring(r.target) .. " library needs at most glibc 2.17", r.glibc == "2.17", tostring(r.glibc))
    end
  end
  chk("and native_artifact.py checks that limit",
      glibc_rows > 0 and has(lib, "${glibc:+--max-glibc $glibc}") ~= nil
      and has(lib, [[glibc="${{ matrix.glibc }}"]]) ~= nil)

  local build = job("build")
  chk("the core build builds the jupynvim-core package only",
      has(build, "cargo build --release -p jupynvim-core --target ${{ matrix.target }}") ~= nil,
      tostring(has(build, "run: cargo")))
  -- The core prebuilts: one row per asset the installer fetches, but the
  -- -gnu one, which is the x86_64 musl binary under the name installers
  -- before it looked for.
  local core_rows = matrix_rows(build)
  local want_core, got_core = {}, {}
  for t in pairs(Install._published or {}) do
    if t ~= "x86_64-unknown-linux-gnu" then want_core[#want_core + 1] = t end
  end
  for _, r in ipairs(core_rows) do got_core[#got_core + 1] = tostring(r.target) end
  table.sort(want_core); table.sort(got_core)
  chk("the core build has exactly the rows aarch64-apple-darwin, x86_64-unknown-linux-musl, aarch64-unknown-linux-musl",
      vim.deep_equal(got_core, { "aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl" }),
      table.concat(got_core, ", "))
  chk("which are the installer's core assets but the -gnu copy", vim.deep_equal(got_core, want_core),
      "workflow " .. table.concat(got_core, ", ") .. "; installer " .. table.concat(want_core, ", "))
  chk("the x86_64 musl core is published under the -gnu name too",
      has(build, "cp dist/jupynvim-core-x86_64-unknown-linux-musl dist/jupynvim-core-x86_64-unknown-linux-gnu") ~= nil)
  local arm
  for _, r in ipairs(core_rows) do if r.target == "aarch64-unknown-linux-musl" then arm = r end end
  chk("the Linux arm64 core is built on an arm64 runner with zig",
      arm ~= nil and arm.os == "ubuntu-24.04-arm" and (arm.zig or "") ~= "", vim.inspect(arm))
  local zig_rows = {}
  for _, r in ipairs(core_rows) do if (r.zig or "") ~= "" then zig_rows[#zig_rows + 1] = r.target end end
  chk("and it is the only core row that uses zig", #zig_rows == 1, table.concat(zig_rows, ", "))
  -- Each pip line that installs zig and cargo-zigbuild in a job, as
  -- { ziglang, cargo-zigbuild } version pairs; a commented-out line runs
  -- nothing, so it pins nothing.
  local function zig_pins(jl)
    local out = {}
    for _, l in ipairs(jl) do
      if not l:match("^%s*#") then
        for z, c in l:gmatch("install ziglang==(%S+) cargo%-zigbuild==(%S+)") do out[#out + 1] = { z, c } end
      end
    end
    return out
  end
  -- v is "<major>.<minor>.<patch>" and at least want, compared as numbers
  local function at_least(v, want)
    local a, b, c = tostring(v):match("^(%d+)%.(%d+)%.(%d+)$")
    if not a then return false end
    a, b, c = tonumber(a), tonumber(b), tonumber(c)
    return a > want[1] or (a == want[1] and (b > want[2] or (b == want[2] and c >= want[3])))
  end
  local bp, lp = zig_pins(build), zig_pins(lib)
  local pins_seen = vim.inspect({ build = bp, lib = lp }, { newline = " ", indent = "" })
  chk("the core build installs zig and cargo-zigbuild with build-lib's pins",
      #bp == 1 and #lp == 1 and bp[1][1] == lp[1][1] and bp[1][2] == lp[1][2]
      and has(build, "if: matrix.zig") ~= nil, pins_seen)
  chk("cargo-zigbuild is pinned at 0.23.0 or newer: rustc passes the linker --fix-cortex-a53-843419 on aarch64, "
      .. "zig rejects it, and cargo-zigbuild drops it from 0.23.0",
      #bp == 1 and #lp == 1 and at_least(bp[1][2], { 0, 23, 0 }) and at_least(lp[1][2], { 0, 23, 0 }), pins_seen)
  chk("the musl linker is installed for the x86_64 musl row only",
      has(build, "if: matrix.target == 'x86_64-unknown-linux-musl'") ~= nil and not has(build, "contains(matrix.target, 'musl')"))
  chk("the zig row builds with cargo zigbuild, the others with cargo build",
      has(build, 'if [ -n "${{ matrix.zig }}" ]; then') ~= nil
      and has(build, "cargo zigbuild --release -p jupynvim-core --target ${{ matrix.target }}") ~= nil
      and has(build, "cargo build --release -p jupynvim-core --target ${{ matrix.target }}") ~= nil,
      tostring(has(build, "cargo zigbuild")))
  -- Every core prebuilt runs here once, as the very file that is uploaded,
  -- and must say the plugin's version, the first version line of
  -- core/Cargo.toml (the installer checks the same).
  chk("each core row reads the version from core/Cargo.toml",
      has(build, "version=$(sed -n 's/^version *= *\"\\([^\"]*\\)\".*/\\1/p' core/Cargo.toml | head -n 1)") ~= nil)
  chk("and runs the staged binary's --version",
      has(build, 'out=$("dist/jupynvim-core-${{ matrix.target }}" --version)') ~= nil)
  chk("which must print jupynvim-core <that version>", has(build, 'test "$out" = "jupynvim-core $version"') ~= nil)

  -- The release job: in the release environment, the only place the
  -- signing key is, signs every asset with the repo's script, attests the
  -- assets, then publishes. The key reaches the signing step alone.
  local rel = job("release")
  local needs = has(rel, "needs:") or ""
  chk("the release waits for the library builds", needs:find("build-lib", 1, true) ~= nil, needs)
  chk("and for the core builds", needs:match("[%[%s,]build[%],%s]") ~= nil or needs:match("needs:%s*build%s*$") ~= nil, needs)
  local function line_of(jl, needle)
    for i, l in ipairs(jl) do
      if not l:match("^%s*#") and l:find(needle, 1, true) then return i end
    end
  end
  chk("the release job runs in the release environment", line_of(rel, "    environment: release") ~= nil
      and rel[line_of(rel, "    environment: release")] == "    environment: release")
  chk("with contents: write, id-token: write and attestations: write",
      has(rel, "contents: write") ~= nil and has(rel, "id-token: write") ~= nil and has(rel, "attestations: write") ~= nil)
  -- the other jobs run third-party build steps: they get read access only
  local top = {}
  for _, l in ipairs(lines) do
    if l == "jobs:" then break end
    top[#top + 1] = l
  end
  chk("the other jobs can only read the repo", has(top, "contents: read") ~= nil and not has(top, "write"),
      table.concat(top, " | "))
  for _, j in ipairs({ "build", "build-lib" }) do
    chk("the " .. j .. " job asks for no write permission", not has(job(j), ": write"), tostring(has(job(j), ": write")))
  end
  -- The steps of the release job, each from its "      - " line on.
  local steps, cur = {}, nil
  for i, l in ipairs(rel) do
    if l:match("^      %- ") then cur = { first = i }; steps[#steps + 1] = cur end
    if cur then cur[#cur + 1] = l end
  end
  local SECRET = "RELEASE_SIGNING_KEY: ${{ secrets.RELEASE_SIGNING_KEY }}"
  local RUN = 'run: sh .github/scripts/release_sign.sh artifacts "$GITHUB_REF_NAME" keys/allowed_signers core/Cargo.toml'
  local sign_step
  for _, s in ipairs(steps) do if has(s, SECRET) then sign_step = s end end
  chk("a release step gets the signing key: " .. SECRET, sign_step ~= nil)
  chk("that step runs the signing script on the downloaded assets: " .. RUN,
      sign_step ~= nil and has(sign_step, RUN) ~= nil, sign_step and table.concat(sign_step, " | ") or "")
  local env_at = sign_step and line_of(sign_step, "env:")
  chk("and the key is in that step's env, not the job's",
      env_at ~= nil and sign_step[env_at] == "        env:" and sign_step[env_at + 1] == "          " .. SECRET,
      sign_step and table.concat(sign_step, " | ") or "")
  local secret_lines = 0
  for _, l in ipairs(lines) do if l:find("secrets.", 1, true) then secret_lines = secret_lines + 1 end end
  chk("and no other line of the workflow names a secret", secret_lines == 1, tostring(secret_lines))
  -- no job runs someone else's action by a name that can move: all but
  -- GitHub's are pinned to a commit, the jobs that build what the key then
  -- signs and the publish step, whose job can write attestations
  local loose, pinned = {}, 0
  for _, l in ipairs(lines) do
    local who, ref = l:match("uses:%s*([^@%s]+)@(%S+)")
    if who and not who:find("^actions/") then
      if ref:find("^%x+$") and #ref == 40 then pinned = pinned + 1 else loose[#loose + 1] = who .. "@" .. ref end
    end
  end
  chk("every third-party action is pinned to a commit", #loose == 0 and pinned == 7,
      pinned .. " pinned; not pinned: " .. table.concat(loose, " "))
  local at_checkout = line_of(rel, "uses: actions/checkout@")
  local at_download = line_of(rel, "uses: actions/download-artifact@")
  local at_sign = line_of(rel, RUN)
  local at_attest = line_of(rel, "uses: actions/attest-build-provenance@v4")
  local at_subject = line_of(rel, "subject-checksums: artifacts/SHA256SUMS")
  local at_publish = line_of(rel, "files: artifacts/*")
  local order = { at_checkout or -1, at_download or -1, at_sign or -1, at_attest or -1, at_subject or -1, at_publish or -1 }
  -- checkout cleans the workspace, so it comes before the download
  chk("the release job checks out the repo, downloads the assets, signs them, attests SHA256SUMS, then publishes, in that order",
      at_checkout and at_download and at_sign and at_attest and at_subject and at_publish
      and at_checkout < at_download and at_download < at_sign and at_sign < at_attest
      and at_attest < at_subject and at_subject < at_publish, table.concat(order, " < "))
  local attest_step
  for _, s in ipairs(steps) do if has(s, "uses: actions/attest-build-provenance@v4") then attest_step = s end end
  chk("the attestation covers the assets SHA256SUMS lists",
      attest_step ~= nil and has(attest_step, "subject-checksums: artifacts/SHA256SUMS") ~= nil)
  chk("the release job no longer sums the assets itself (the signing script does)",
      not has(rel, "> SHA256SUMS") and not has(rel, "sha256sum"), tostring(has(rel, "SHA256SUMS")))
  chk("the release publishes every file in artifacts/: assets, signatures and SHA256SUMS",
      has(rel, "files: artifacts/*") ~= nil and has(rel, "fail_on_unmatched_files: true") ~= nil,
      tostring(has(rel, "files:")))
  -- The job needs its checkout only for the script, keys/allowed_signers
  -- and core/Cargo.toml: its write token stays out of .git/config, where
  -- every later step could read it.
  local checkout_step
  for _, s in ipairs(steps) do if has(s, "uses: actions/checkout@") then checkout_step = s end end
  local with_at = checkout_step and line_of(checkout_step, "with:")
  chk("the release job's checkout does not keep its token: with: persist-credentials: false",
      with_at ~= nil and checkout_step[with_at] == "        with:"
        and checkout_step[with_at + 1] == "          persist-credentials: false",
      checkout_step and table.concat(checkout_step, " | ") or "no checkout step")
end)

case("JUPYNVIM_RELEASE_BASE", function()
  local gh = "https://github.com/sheng-tse/jupynvim/releases/download"
  vim.env.JUPYNVIM_RELEASE_BASE = nil
  local base0, url0 = Install._release_base(), Install._url_for("v1.2.3", "x86_64-unknown-linux-musl")
  vim.env.JUPYNVIM_RELEASE_BASE = "https://mirror.example/jnv//"
  local base1 = Install._release_base()
  vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
  chk("downloads come from the GitHub release by default", base0 == gh, tostring(base0))
  chk("and an asset's URL is under it", url0 == gh .. "/v1.2.3/jupynvim-core-x86_64-unknown-linux-musl", tostring(url0))
  chk("JUPYNVIM_RELEASE_BASE replaces it, trailing slashes dropped", base1 == "https://mirror.example/jnv", tostring(base1))
end)

-- Over plain http (or any other scheme curl knows) anyone on the path can
-- read and replace every download: only https:// and file:// bases are
-- used, and nothing is downloaded otherwise.
case("a release base that is not https:// or file://", function()
  local function scheme_ok(base)
    vim.env.JUPYNVIM_RELEASE_BASE = base
    local b, why = Install._release_base_ok()
    vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
    return b, why
  end
  local why = "JUPYNVIM_RELEASE_BASE must start with https:// or file://"
  chk("https:// and file:// bases are taken, also in capitals", scheme_ok("https://mirror.example/jnv") ~= nil
      and scheme_ok("file:///srv/jnv") ~= nil and scheme_ok("HTTPS://mirror.example") ~= nil)
  for _, base in ipairs({ "http://127.0.0.1:9", "ftp://mirror.example/jnv", "mirror.example/jnv" }) do
    local b, w = scheme_ok(base)
    chk(base .. " is refused, and says why", b == nil and w == why, tostring(w))
  end
end)

if target and HOST_LT then
  local served_lc = tmp .. "/served-core-for-lib"
  fake_binary(served_lc, VERSION)
  local garbage = tmp .. "/garbage-lib"
  write_file(garbage, "this is not a library\n")
  local function lib_reset()
    os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
    os.remove(WEBF); os.remove(WSTAMP)
    vim.fn.delete(PACK .. "/core/target/release/.fingerprint", "rf")
    os.remove(PACK .. "/core/target/release/.jupynvim-installed")
    downloads, lib_downloads, lib_fetched, last_lib_out, all_urls = 0, 0, {}, nil, {}
    sig_downloads = 0
    web_downloads, web_fetched, last_web_out = 0, {}, nil
  end
  local lib_asset = Install._lib_asset(HOST_LT)
  -- no download and no half-written stamp left beside the library
  local function no_partial()
    return #vim.fn.glob(LIBF .. ".download*", false, true) == 0 and #vim.fn.glob(LSTAMP .. ".*", false, true) == 0
  end
  local function lib_bad() return Install.known_bad(TAG, "lib-" .. HOST_LT.target) end
  -- A probe that could not run never checked the library: run_lib's reason
  -- and its notice say it could not be checked here (want, the start of the
  -- reason after that), and nothing says it does not load here.
  local function unchecked(notes, why, want)
    local all = { tostring(why) }
    for _, n in ipairs(notes) do all[#all + 1] = n[1] end
    local head = "could not be checked here: " .. want
    return tostring(why):sub(1, #head) == head
      and noted(notes, vim.log.levels.WARN, "libjupynvim not installed (" .. head)
      and not table.concat(all, "\n"):find("does not load here", 1, true)
  end

  case("a release with the library", function()
    lib_reset(); os.remove(final)
    local served_web = tmp .. "/served-web-for-lib"
    fake_web(served_web, VERSION)
    vim.env.JUPYNVIM_RELEASE_BASE = "https://mirror.example/jnv/"
    stub_release({ served = served_lc, lib = REAL_LIB, web = served_web })
    local ok, res = pcall(Install.run, { path = PACK })
    vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
    chk("a release with the library installs the core and the library",
        ok and res == true and vim.fn.executable(final) == 1 and same_file(LIBF, REAL_LIB) and lib_downloads == 1,
        ("ok=%s res=%s lib downloads=%d"):format(tostring(ok), tostring(res), lib_downloads))
    local st = read_file(LSTAMP) or ""
    local s = vim.uv.fs_stat(LIBF) or { size = -1, mtime = { sec = -1, nsec = -1 } }
    chk("its stamp holds the version and the file's size and mtime",
        st == VERSION .. "\n" .. ("%d:%d:%d"):format(s.size, s.mtime.sec, s.mtime.nsec) .. "\n", st)
    chk("lib_installed_version reads it", Install.lib_installed_version(PACK) == VERSION,
        tostring(Install.lib_installed_version(PACK)))
    chk("no partial library download is left behind", no_partial())
    chk("the library download gets a name of its own",
        last_lib_out == LIBF .. ".download." .. vim.fn.getpid(), tostring(last_lib_out))
    -- each asset, then its signature, and nothing else
    local at = "https://mirror.example/jnv/" .. TAG .. "/"
    local web_asset = Install._web_asset(Install._web_target())
    local want_urls = { at .. "jupynvim-core-" .. target, at .. "jupynvim-core-" .. target .. ".sig",
                        at .. lib_asset, at .. lib_asset .. ".sig", at .. web_asset, at .. web_asset .. ".sig" }
    chk("every download goes to JUPYNVIM_RELEASE_BASE: the core, the library and the web helper, each then its .sig",
        vim.deep_equal(all_urls, want_urls) and lib_downloads == 1 and web_downloads == 1 and sig_downloads == 3,
        table.concat(all_urls, " "))
    -- a signature is small: curl stops at 64 KiB and 30 s
    local sig_argv = {}
    for _, a in ipairs(all_argv) do
      if a[#a]:find("%.sig$") then sig_argv[#sig_argv + 1] = " " .. table.concat(a, " ") .. " " end
    end
    local capped = #sig_argv >= 2
    for _, a in ipairs(sig_argv) do
      capped = capped and a:find(" --max-filesize 65536 ", 1, true) ~= nil and a:find(" --max-time 30 ", 1, true) ~= nil
    end
    chk("each .sig download is capped at 64 KiB and 30 s", capped, table.concat(sig_argv, "\n"))
    chk("a library of this release needs nothing", Install.lib_needs_install(PACK, VERSION) == false)
    lib_downloads = 0
    pcall(Install.run, { path = PACK })
    chk("so the next install does not fetch it again", lib_downloads == 0, lib_downloads .. " library downloads")
  end)

  -- macOS x86_64 has a library prebuilt but no core prebuilt: the
  -- library's install does not wait for the core's, which builds with
  -- cargo there or fails without it
  case("the library on the platforms without a core prebuilt", function()
    local real_exec = vim.fn.executable
    local function no_cargo(x) if x == "cargo" then return 0 end return real_exec(x) end
    for _, e in ipairs({ { "Darwin", "x86_64", "x86_64-apple-darwin" } }) do
      local tgt = e[3]
      local r = {}
      local okc, errc = pcall(as_uname, e[1], e[2], function()
        lib_reset()
        stub_release({ served = served_lc, lib = REAL_LIB })
        vim.fn.executable = no_cargo
        r.notes, r.ok, r.err = capture(function() return Install.run({ path = PACK }, { force = true }) end)
        r.lp = Install.lib_path(PACK)
        r.downloads, r.fetched = lib_downloads, lib_fetched[1]
        r.same, r.version = same_file(r.lp, REAL_LIB), Install.lib_installed_version(PACK)
        lib_downloads = 0
        pcall(Install.run, { path = PACK }, { no_cargo = true })
        r.again = lib_downloads
      end)
      vim.fn.executable = real_exec
      chk(tgt .. ": :JupynvimInstall without cargo installs the library", okc and r.downloads == 1 and r.fetched == tgt
          and r.same and r.version == VERSION and noted(r.notes or {}, vim.log.levels.INFO, "libjupynvim " .. tgt .. " installed"),
          tostring(errc) .. " / " .. vim.inspect({ r.downloads, r.fetched, r.same, r.version }))
      chk(tgt .. ": and still reports the core's error", okc and r.ok == false
          and tostring(r.err):find("cargo is not on PATH", 1, true) ~= nil, tostring(r.err))
      chk(tgt .. ": the next first-use install fetches nothing more", okc and r.again == 0, tostring(r.again))
      if r.lp then os.remove(r.lp) end
      lib_reset()
    end
    -- on this machine: a core prebuilt that does not run here, and no cargo
    lib_reset(); os.remove(final)
    local glibc = tmp .. "/served-core-broken-for-lib"
    broken_binary(glibc)
    stub_release({ served = glibc, lib = REAL_LIB })
    vim.fn.executable = no_cargo
    local _, hok, herr = capture(function() return Install.run({ path = PACK }, { force = true }) end)
    vim.fn.executable = real_exec
    chk("host: a core that fails still gets the library", hok == false and tostring(herr):find("cargo is not on PATH", 1, true)
        and lib_downloads == 1 and same_file(LIBF, REAL_LIB) and Install.lib_installed_version(PACK) == VERSION,
        tostring(herr) .. " / " .. lib_downloads .. " library downloads")
    lib_reset(); os.remove(final)
  end)

  -- Where cargo builds the core it builds the library too, and stamps it:
  -- :JupynvimInstall (force) must not download the release's library over
  -- it, nor warn that it is missing when the release has none
  case("a library cargo built for :JupynvimInstall", function()
    local cargo = BIN .. "/cargo"
    local r = {}
    local okc, errc = pcall(as_uname, "Darwin", "x86_64", function()
      local lp = Install.lib_path(PACK)
      local rel = PACK .. "/core/target/release"
      write_file(cargo, "#!/bin/sh\nmkdir -p '" .. rel .. "/.fingerprint'\n" ..
        "printf '#!/bin/sh\\necho jupynvim-core " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-core'\n" ..
        "chmod +x '" .. rel .. "/jupynvim-core'\ncp '" .. FAKE_LIB .. "' '" .. lp .. "'\n")
      vim.fn.setfperm(cargo, "rwxr-xr-x")
      r.lp = lp
      for i, lib in ipairs({ false, REAL_LIB }) do   -- a release without the library, then one with it
        lib_reset(); os.remove(lp); os.remove(final)
        stub_release({ served = served_lc, lib = lib or nil })
        local notes, ok = capture(function() return Install.run({ path = PACK }, { force = true }) end)
        r[i] = { ok = ok, downloads = lib_downloads, built = same_file(lp, FAKE_LIB),
                 warned = noted(notes, vim.log.levels.WARN, "libjupynvim not installed") }
      end
    end)
    os.remove(cargo)
    for i, what in ipairs({ "a release without the library", "a release with it" }) do
      local x = r[i] or {}
      chk(("after cargo built the library, :JupynvimInstall downloads none and keeps it (%s)"):format(what),
          okc and x.ok and x.downloads == 0 and x.built and not x.warned, tostring(errc) .. " / " .. vim.inspect(x))
    end
    if r.lp then os.remove(r.lp) end
    lib_reset(); os.remove(final)
  end)

  case("the probe", function()
    local t0 = vim.uv.hrtime()
    local p = Install._probe_lib(REAL_LIB, PACK)
    local ms = (vim.uv.hrtime() - t0) / 1e6
    chk(("the probe loads the real library in a Neovim of its own, in under 2 s (%.0f ms)"):format(ms),
        p.version == VERSION and p.abi == "1.5" and not p.err and ms < 2000, vim.inspect(p))
    local g = Install._probe_lib(garbage, PACK)
    chk("and says why a file does not load", g.version == nil and type(g.err) == "string" and g.err ~= ""
        and not g.transient, vim.inspect(g))
    local okp, rp = pcall(loadfile(PACK .. "/lua/jupynvim/backend/native_probe.lua"), "jupynvim.backend.native_probe")
    local okj, rj = pcall(loadfile(PACK .. "/lua/jupynvim/backend/install_lib_job.lua"), "jupynvim.backend.install_lib_job")
    local okn, rn = pcall(loadfile(PACK .. "/lua/jupynvim/backend/install_lib_job.lua"))
    chk("the probe and the job scripts do nothing when required",
        okp and vim.deep_equal(rp, {}) and okj and vim.deep_equal(rj, {}) and okn and vim.deep_equal(rn, {}),
        table.concat({ tostring(rp), tostring(rj), tostring(rn) }, " | "))
    -- nor when another nvim -l script, with arguments that look like
    -- theirs, requires them
    local req = tmp .. "/require-scripts.lua"
    write_file(req, ("package.path = %q .. '/lua/?.lua;' .. package.path\n"):format(PACK) ..
      "local a = require('jupynvim.backend.native_probe')\n" ..
      "local b = require('jupynvim.backend.install_lib_job')\n" ..
      "io.stdout:write('required ', vim.inspect(a), ' ', vim.inspect(b), '\\n')\n")
    local r = vim.system({ vim.v.progpath, "--clean", "--headless", "-l", req, PACK, PACK }, { text = true }):wait(10000)
    chk("nor when another nvim -l script requires them", r.code == 0 and vim.trim(r.stdout or "") == "required {} {}",
        vim.inspect(r))
  end)

  case("a tampered library", function()
    lib_reset()
    vim.fn.system({ "cp", FAKE_LIB, LIBF })
    write_lib_stamp("0.0.1")   -- the library of an older release, so this run wants a new one
    local before, stamp0 = read_file(LIBF), read_file(LSTAMP)
    os.remove(final)
    stub_release({ served = served_lc, lib = REAL_LIB, lib_sig = "tampered" })
    local c0 = #changed
    local notes, ok, res = capture(function() return Install.run({ path = PACK }) end)
    changed_pass("the tampered library the release served", c0)
    chk("a tampered library leaves the installed one and its stamp untouched",
        lib_downloads == 1 and read_file(LIBF) == before and read_file(LSTAMP) == stamp0 and no_partial(),
        lib_downloads .. " library downloads")
    chk("and the core is installed all the same", ok and res == true and vim.fn.executable(final) == 1, tostring(res))
    chk("and it says so as an error naming the library and the release",
        noted(notes, vim.log.levels.ERROR, "jupynvim: " .. lib_asset .. " from " .. TAG .. " failed its signature check ("),
        vim.inspect(notes))
    chk("and says what ssh-keygen said in one pair of brackets, not `bad signature` again",
        not noted(notes, vim.log.levels.ERROR, "(bad signature") and not noted(notes, vim.log.levels.ERROR, "))"),
        vim.inspect(notes))
    chk("and says the editor works without it", noted(notes, vim.log.levels.WARN, "the editor works without it, with PNG images only"),
        vim.inspect(notes))
    chk("and it is not remembered", lib_bad() == nil, tostring(lib_bad()))
  end)

  case("a library without a signature", function()
    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB, lib_sig = "missing" })
    local notes, ok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
    chk("a library the release publishes no signature for is refused",
        ok and done == false and lib_downloads == 1 and sig_downloads == 1 and not exists(LIBF) and no_partial()
        and why == "signature: " .. TAG .. " publishes no signature for " .. lib_asset, tostring(why))
    chk("and it says so as an error", noted(notes, vim.log.levels.ERROR,
        "jupynvim: " .. TAG .. " publishes no signature for " .. lib_asset .. ". Refusing it."), vim.inspect(notes))
    chk("and it is not remembered", lib_bad() == nil, tostring(lib_bad()))
  end)

  -- The library loads into Neovim's own process: one whose signature
  -- cannot be checked here is refused like a bad one, never installed with
  -- a warning. Nothing is downloaded when signatures cannot be checked at
  -- all, and that verdict is kept with the ssh-keygen and the release keys
  -- it was found with (here: no ssh-keygen): it holds while they are what
  -- this machine has and not a moment longer, so a machine that gains
  -- ssh-keygen works next time. A signature the network did not deliver is
  -- never remembered: a network that comes back works next time.
  case("a library whose signature cannot be checked", function()
    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB })
    local notes, ok, done, why = capture(function()
      return without_keygen(function() return Install.run_lib(PACK, { force = true }) end)
    end)
    chk("a library on a machine without ssh-keygen is refused before it is downloaded", ok and done == false
        and why == "signature: cannot be checked here, ssh-keygen not found; it comes with OpenSSH 8.1 or newer"
        and lib_downloads == 0 and sig_downloads == 0 and not exists(LIBF) and no_partial(),
        ("%s / %d + %d downloads"):format(tostring(why), lib_downloads, sig_downloads))
    chk("and it says so as an error", noted(notes, vim.log.levels.ERROR,
        "jupynvim: release downloads cannot be checked here (ssh-keygen not found; it comes with OpenSSH 8.1 or newer). "
        .. "Refusing " .. lib_asset .. " from " .. TAG .. "."), vim.inspect(notes))
    local function kept() return Install.known_bad(TAG, "lib-" .. HOST_LT.target, PACK) end
    local held = without_keygen(kept)
    chk("and it is remembered for as long as this machine has no ssh-keygen",
        held == "signature: cannot be checked here, ssh-keygen not found; it comes with OpenSSH 8.1 or newer", tostring(held))
    chk("with ssh-keygen back nothing is remembered: the machine that gains it is checked again at once",
        kept() == nil and lib_bad() == nil, tostring(kept()))
    lib_downloads = 0
    local n2, ok2, done2, why2 = capture(function() return Install.run_lib(PACK) end)
    chk("and the next install, not forced, installs the library", ok2 and done2 == true and lib_downloads == 1
        and same_file(LIBF, REAL_LIB), ("%s / %d downloads / %s"):format(tostring(why2), lib_downloads, vim.inspect(n2)))
    -- a .sig the network did not deliver is not one the release lacks
    lib_reset()
    local c6 = "curl: (6) Could not resolve host: mirror.example"
    stub_release({ served = served_lc, lib = REAL_LIB, lib_sig = c6 .. "\n" .. c6 })
    local n3, ok3, done3, why3 = capture(function() return Install.run_lib(PACK, { force = true }) end)
    chk("a .sig that could not be downloaded says so, with curl's line, and the library is refused", ok3
        and done3 == false and why3 == "signature: " .. lib_asset .. ".sig from " .. TAG .. " could not be downloaded (" .. c6 .. ")"
        and not exists(LIBF) and no_partial() and lib_bad() == nil, tostring(why3))
    chk("and it says so as an error", noted(n3, vim.log.levels.ERROR,
        "jupynvim: the signature of " .. lib_asset .. " from " .. TAG .. " could not be downloaded (" .. c6 .. "). Refusing it."), vim.inspect(n3))
    lib_reset()
  end)

  -- A core whose signature cannot be checked is refused too: it used to be
  -- installed with a warning when no tool could check its SHA-256.
  case("a core whose signature cannot be checked", function()
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc })
    local notes, ok, res, why = capture(function()
      return without_keygen(function() return Install._fetch(TAG, target, final, VERSION) end)
    end)
    chk("a core on a machine without ssh-keygen is refused before it is downloaded", ok and res == false
        and why == "signature: cannot be checked here, ssh-keygen not found; it comes with OpenSSH 8.1 or newer"
        and downloads == 0 and sig_downloads == 0 and vim.fn.filereadable(final) == 0
        and #vim.fn.glob(final .. ".download*", false, true) == 0,
        ("%s / %d + %d downloads"):format(tostring(why), downloads, sig_downloads))
    chk("and it says so as an error", noted(notes, vim.log.levels.ERROR, "release downloads cannot be checked here"),
        vim.inspect(notes))
    local cerrors = at_level(notes, vim.log.levels.ERROR)
    local ctail = "Refusing jupynvim-core-" .. target .. " from " .. TAG .. "."
    chk("and that error names the core asset and the release: " .. ctail,
        #cerrors == 1 and cerrors[1] == "jupynvim: release downloads cannot be checked here (ssh-keygen not found; "
          .. "it comes with OpenSSH 8.1 or newer). " .. ctail, vim.inspect(notes))
    os.remove(final)
  end)

  -- :JupynvimInstall on a machine that cannot check signatures (and has no
  -- cargo): the core and the library both stop at the same check, and the
  -- user is told once, naming the asset and the release; the error that
  -- follows names the release too.
  case("a machine that cannot check signatures says so once", function()
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local notes, ok, rok, rerr = capture(function()
      return without_keygen(function() return pcall(Install.run, PACK, { force = true }) end)
    end)
    local gate = {}
    for _, e in ipairs(at_level(notes, vim.log.levels.ERROR)) do
      if e:find("release downloads cannot be checked here", 1, true) then gate[#gate + 1] = e end
    end
    local tail = "Refusing jupynvim-core-" .. target .. " from " .. TAG .. "."
    chk("cannot check here: exactly one ERROR says release downloads cannot be checked here", #gate == 1,
        vim.inspect(notes))
    chk("cannot check here: it ends " .. tail, gate[1] ~= nil and gate[1]:sub(-#tail) == tail, tostring(gate[1]))
    chk("cannot check here: nothing is downloaded (core, library, signatures)",
        downloads == 0 and lib_downloads == 0 and sig_downloads == 0,
        ("%d + %d + %d downloads"):format(downloads, lib_downloads, sig_downloads))
    local head = "jupynvim: no prebuilt jupynvim-core of " .. TAG .. " could be installed ("
    chk("cannot check here: the error names the release: " .. head, ok and rok == false and starts(tostring(rerr), head),
        tostring(rerr))
    chk("cannot check here: nothing is installed", vim.fn.filereadable(final) == 0 and not exists(LIBF))
    lib_reset(); os.remove(final)
  end)

  -- The proposal's proof list: a tampered sums file with a valid-looking
  -- signature, a missing signature, a signature from another key, and a
  -- good release; only the last installs. The first is served literally:
  -- the asset changed, SHA256SUMS changed to list the changed bytes, a
  -- real SHA256SUMS.sig over the sums of the original, and the asset's
  -- original .sig. The installer goes by the asset's own signature, so it
  -- never asks for SHA256SUMS (the spec's last check holds that).
  case("the proposal's four cases: only the good release installs", function()
    lib_reset()
    local asset = "jupynvim-core-" .. target
    for i, c in ipairs({
      { "a tampered SHA256SUMS with a valid-looking signature", { served = served_lc, sig = "tampered", sums = "tampered" },
        nil, "failed its signature check" },
      { "a missing signature", { served = served_lc, sig = "missing" }, nil, "publishes no signature for" },
      { "a signature from another key", { served = served_lc, sig = "other" }, nil, "failed its signature check" },
      { "a good release", { served = served_lc, sig = "good" }, true },
    }) do
      os.remove(final)
      stub_release(c[2])
      local notes, ok, res, why = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
      local errors = at_level(notes, vim.log.levels.ERROR)
      if c[3] then
        local out = vim.fn.filereadable(final) == 1 and vim.trim(vim.fn.system({ final, "--version" })) or ""
        chk(("the proposal's case (%d) %s installs, and runs"):format(i, c[1]),
            ok and res == true and out == "jupynvim-core " .. VERSION and #errors == 0,
            ("%s / %s / %s"):format(tostring(why), out, vim.inspect(notes)))
      else
        chk(("the proposal's case (%d) %s is refused: nothing installed, an ERROR naming %s and %s"):format(i, c[1], asset, TAG),
            ok and res == false and vim.fn.filereadable(final) == 0 and #errors == 1
              and errors[1]:find(asset, 1, true) ~= nil and errors[1]:find(TAG, 1, true) ~= nil,
            ("%s / %s / %s"):format(tostring(res), tostring(why), vim.inspect(notes)))
        chk(("the proposal's case (%d) %s: the ERROR names the failed check: %s"):format(i, c[1], c[4]),
            #errors == 1 and errors[1]:find(c[4], 1, true) ~= nil, vim.inspect(errors))
      end
    end
    os.remove(final)

    -- What :JupynvimInstall does with case (3)'s release: with no cargo it
    -- stops with an error that names the release, the asset and the failed
    -- check; with cargo it builds from source, and the notice that says so
    -- names them too.
    local real_exec = vim.fn.executable
    local function no_cargo(x) if x == "cargo" then return 0 end return real_exec(x) end
    local head = ("jupynvim: no prebuilt jupynvim-core of %s could be installed (%s: signature: %s from %s failed its signature check (")
      :format(TAG, target, asset, TAG)
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, sig = "other" })
    vim.fn.executable = no_cargo
    local nnotes, nok, rok, rerr = capture(function() return pcall(Install.run, PACK, { force = true }) end)
    vim.fn.executable = real_exec
    chk("the proposal's case (3) through :JupynvimInstall with no cargo: an error starting " .. head,
        nok and rok == false and starts(tostring(rerr), head) and vim.fn.filereadable(final) == 0,
        tostring(rerr) .. " / " .. vim.inspect(nnotes))
    -- the stand-in cargo of the fallback cases: it writes a core that runs
    local rel = PACK .. "/core/target/release"
    local cargo = BIN .. "/cargo"
    write_file(cargo, "#!/bin/sh\nmkdir -p '" .. rel .. "/.fingerprint'\n" ..
      "printf '#!/bin/sh\\necho jupynvim-core " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-core'\n" ..
      "chmod +x '" .. rel .. "/jupynvim-core'\n")
    vim.fn.setfperm(cargo, "rwxr-xr-x")
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, sig = "other" })
    local cnotes, cok, crok, cerr = capture(function() return pcall(Install.run, PACK, { force = true }) end)
    os.remove(cargo)
    local build
    for _, n in ipairs(cnotes) do
      if n[2] == vim.log.levels.INFO and starts(n[1], "jupynvim: building from source via cargo (") then build = n[1] end
    end
    local named = ("%s from %s failed its signature check ("):format(asset, TAG)
    chk("the proposal's case (3) through :JupynvimInstall with cargo builds from source, and the INFO names "
        .. asset .. " and " .. TAG .. ": " .. named,
        cok and crok == true and cerr == false and build ~= nil and build:find(named, 1, true) ~= nil
          and vim.fn.executable(final) == 1,
        tostring(cerr) .. " / " .. vim.inspect(cnotes))
    lib_reset(); os.remove(final)
  end)

  -- A download is run (its --version) or loaded (the library's probe) only
  -- after its signature verified. Every refusal that leaves the download on
  -- disk, for the core and for the library: _run_version and _probe_lib are
  -- stand-ins that note their call and start nothing, so nothing here runs
  -- or loads a refused file whatever the installer does. The good release
  -- shows they are the ones the installer calls, after the check. (On a
  -- machine with no ssh-keygen nothing is downloaded at all: the cases
  -- above. Here ssh-keygen goes away while the asset downloads.)
  case("a download its signature refused is never run or loaded", function()
    local casset = "jupynvim-core-" .. target
    local cdest = ("%s.download.%d"):format(final, vim.fn.getpid())
    local ldest = ("%s.download.%d"):format(LIBF, vim.fn.getpid())
    local real_run, real_probe, real_verify = Install._run_version, Install._probe_lib, Install._verify_download
    local path0 = vim.env.PATH
    local used = {}
    local CURL6 = "curl: (6) Could not resolve host: mirror.example"
    local function failed(asset) return "signature: " .. asset .. " from " .. TAG .. " failed its signature check (" end
    local refusals = {
      { "a bad signature", "tampered", failed },
      { "a signature from another key", "other", failed },
      { "a signature for another release", "replay", failed },
      { "a signature that is not one", "garbage", failed },
      { "no signature", "missing", function(asset) return "signature: " .. TAG .. " publishes no signature for " .. asset end },
      { "a signature that could not be downloaded", CURL6 .. "\n" .. CURL6,
        function(asset) return "signature: " .. asset .. ".sig from " .. TAG .. " could not be downloaded (" .. CURL6 .. ")" end },
      { "a signature that could not be stored", "curl: (23) Failure writing output to destination",
        function(asset) return "could not store " .. asset .. ".sig from " .. TAG .. " in " end },
      { "a Ctrl-C during the signature's download", "interrupt",
        function(asset) return "the download of " .. asset .. ".sig was interrupted" end },
      { "a signature that cannot be checked here", "nokeygen",
        function() return "signature: cannot be checked here, ssh-keygen not found" end },
    }
    -- one fetch of the core or of the library from a release whose
    -- signature is `how` (nil: good); what it returned, and `used`
    local function fetch(what, how)
      lib_reset(); os.remove(final)
      local served_how = how ~= "interrupt" and how ~= "nokeygen" and how or nil
      stub_release({ served = served_lc, sig = served_how, lib = REAL_LIB, lib_sig = served_how })
      local stub = Install._curl
      Install._curl = function(args)
        local for_sig = args[#args]:find("%.sig$") ~= nil
        if how == "interrupt" and for_sig then return "", false, -2, true end
        local out, got = stub(args)
        if how == "nokeygen" and not for_sig then vim.env.PATH = NOKEYGEN end
        return out, got
      end
      used = {}
      local _, ok, res, why = capture(function()
        if what == "core" then return Install._fetch(TAG, target, final, VERSION) end
        return Install._fetch_lib(TAG, HOST_LT, LIBF, VERSION, PACK)
      end)
      vim.env.PATH = path0
      Install._curl = stub
      return ok, res, why
    end
    local c0 = #changed
    local okc, errc = pcall(function()
      Install._run_version = function(bin)
        used[#used + 1] = "run " .. tostring(bin)
        return { version = VERSION, err = "" }
      end
      Install._probe_lib = function(path)
        used[#used + 1] = "load " .. tostring(path)
        return { version = VERSION, abi = "0" }
      end
      Install._verify_download = function(dest, ...)
        local vok, vwhy, vkind = real_verify(dest, ...)
        used[#used + 1] = "verify " .. tostring(dest) .. " " .. tostring(vok)
        return vok, vwhy, vkind
      end
      for _, r in ipairs(refusals) do
        local ok, res, why = fetch("core", r[2])
        chk(r[1] .. ": the core is refused and its download is never run",
            ok and res == false and starts(why, r[3](casset)) and downloads == 1
              and #used == 1 and used[1] == "verify " .. cdest .. " false"
              and not exists(final) and #vim.fn.glob(final .. ".download*", false, true) == 0,
            ("%s / %d downloads / %s"):format(tostring(why), downloads, table.concat(used, " | ")))
        ok, res, why = fetch("library", r[2])
        chk(r[1] .. ": the library is refused and its download is never loaded",
            ok and res == false and starts(why, r[3](lib_asset)) and lib_downloads == 1
              and #used == 1 and used[1] == "verify " .. ldest .. " false"
              and not exists(LIBF) and no_partial(),
            ("%s / %d downloads / %s"):format(tostring(why), lib_downloads, table.concat(used, " | ")))
      end
      local ok, res, why = fetch("core", nil)
      chk("a good release: the core is run once, after its signature verified",
          ok and res == true and #used == 2 and used[1] == "verify " .. cdest .. " true" and used[2] == "run " .. cdest
            and same_file(final, served_lc), ("%s / %s"):format(tostring(why), table.concat(used, " | ")))
      ok, res, why = fetch("library", nil)
      chk("a good release: the library is loaded once, after its signature verified",
          ok and res == true and #used == 2 and used[1] == "verify " .. ldest .. " true" and used[2] == "load " .. ldest
            and same_file(LIBF, REAL_LIB), ("%s / %s"):format(tostring(why), table.concat(used, " | ")))
    end)
    vim.env.PATH = path0
    Install._run_version, Install._probe_lib, Install._verify_download = real_run, real_probe, real_verify
    changed_pass("each tampered library of these fetches", c0)
    lib_reset(); os.remove(final)
    assert(okc, errc)
  end)

  -- SG-04: the order a good install takes. The asset is downloaded, then
  -- its .sig, and ssh-keygen -Y verify checks the signature against the
  -- plugin's keys/allowed_signers for this release before the file is made
  -- executable, run or renamed into place. The signature is over the
  -- SHA-512 of exactly the bytes downloaded, so that is the hash check: no
  -- SHA256SUMS is asked for. A stand-in ssh-keygen first on PATH adds each
  -- call to the event list the Lua side writes to, then runs the real one;
  -- the self-test's call (its own namespace) is not about the asset.
  case("SG-04 the signature is checked before the asset is used", function()
    lib_reset(); os.remove(final)
    local EV, SDIR = tmp .. "/sg04/events", tmp .. "/sg04/bin"
    write_file(EV, "")
    write_file(SDIR .. "/ssh-keygen", "#!/bin/sh\nprintf 'keygen %s\\n' \"$*\" >> '" .. EV .. "'\nexec '" .. KEYGEN .. "' \"$@\"\n")
    vim.fn.setfperm(SDIR .. "/ssh-keygen", "rwxr-xr-x")
    local function event(s)
      local f = assert(io.open(EV, "ab")); f:write(s .. "\n"); f:close()
    end
    stub_release({ served = served_lc })
    local stub_curl, real_run, real_fsystem, real_rename = Install._curl, Install._run_version, vim.fn.system, os.rename
    local prev_path = vim.env.PATH
    Install._curl = function(args) event("curl " .. args[#args]); return stub_curl(args) end
    Install._run_version = function(bin) event("run " .. bin); return real_run(bin) end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.system = function(cmd, ...)
      if type(cmd) == "table" and cmd[1] == "chmod" then event("chmod " .. tostring(cmd[#cmd])) end
      return real_fsystem(cmd, ...)
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    os.rename = function(a, b) event("rename " .. tostring(a) .. " " .. tostring(b)); return real_rename(a, b) end
    vim.env.PATH = SDIR .. ":" .. prev_path
    if Install._sig_reset then Install._sig_reset() end
    -- capture runs it under pcall, so everything is put back below whatever it does
    local notes, ok, res, why = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
    vim.env.PATH = prev_path
    Install._curl, Install._run_version, vim.fn.system, os.rename = stub_curl, real_run, real_fsystem, real_rename
    if Install._sig_reset then Install._sig_reset() end
    local events, selftest, first_curl = {}, nil, nil
    for line in (read_file(EV) or ""):gmatch("[^\n]+") do
      if line:find(" -n jupynvim-selftest ", 1, true) then
        selftest = selftest or (#events + 1)
      else
        events[#events + 1] = line
        if not first_curl and starts(line, "curl ") then first_curl = #events end
      end
    end
    local dest = ("%s.download.%d"):format(final, vim.fn.getpid())
    local url = NO_RELEASE .. "/" .. TAG .. "/jupynvim-core-" .. target
    local want = {
      "curl " .. url,
      "curl " .. url .. ".sig",
      ("keygen -Y verify -f %s/keys/allowed_signers -I jupynvim-release -n jupynvim-release-%s -s %s.sig")
        :format(PACK, TAG, dest),
      "chmod " .. dest,
      "run " .. dest,
      "rename " .. dest .. " " .. final,
    }
    chk("SG-04 a good release installs", ok and res == true and vim.fn.executable(final) == 1,
        ("%s / %s / %s"):format(tostring(res), tostring(why), vim.inspect(notes)))
    chk("SG-04 the asset's events, in order: the download, its .sig, ssh-keygen -Y verify against "
        .. "keys/allowed_signers for jupynvim-release-" .. TAG .. ", chmod, the --version run, the rename",
        vim.deep_equal(events, want), "got:\n    " .. table.concat(events, "\n    ") .. "\n  want:\n    " .. table.concat(want, "\n    "))
    chk("SG-04 the self-test ran before anything was downloaded", selftest ~= nil and first_curl ~= nil
        and selftest <= first_curl, ("self-test at %s, first download at %s"):format(tostring(selftest), tostring(first_curl)))
    local sums = {}
    for _, e in ipairs(events) do
      if e:find("SHA256SUMS$") or e:find("SHA256SUMS%.sig$") then sums[#sums + 1] = e end
    end
    chk("SG-04 no SHA256SUMS or SHA256SUMS.sig is asked for", #sums == 0, table.concat(sums, " / "))
    os.remove(final)
  end)

  -- SG-05: when everything is in order an install says what the installer
  -- before signed releases said (captured against a release of the real
  -- core and library with their SHA256SUMS), with "checksum verified" now
  -- "signature verified", since that is the check: the same levels, texts
  -- and order, and no warning or error.
  case("SG-05 a good install says what v0.4.6 said", function()
    lib_reset(); os.remove(final)
    -- the web engine's helper, which v0.4.6 did not have, comes last and
    -- says its two lines the same way
    local served_web = tmp .. "/served-web-for-sg05"
    fake_web(served_web, VERSION)
    local web_target = Install._web_target().target
    stub_release({ served = served_lc, lib = REAL_LIB, web = served_web })
    local notes, ok, res = capture(function() return Install.run(PACK, { force = true }) end)
    local I_ = vim.log.levels.INFO
    local want = {
      { "jupynvim: downloading prebuilt binary " .. TAG .. " (" .. target .. ")...", I_ },
      { "jupynvim: signature verified", I_ },
      { "jupynvim: prebuilt " .. target .. " installed", I_ },
      { "jupynvim: downloading libjupynvim " .. TAG .. " (" .. HOST_LT.target .. ")...", I_ },
      { "jupynvim: libjupynvim " .. HOST_LT.target .. " installed", I_ },
      { "jupynvim: downloading jupynvim-web " .. TAG .. " (" .. web_target .. ")...", I_ },
      { "jupynvim: jupynvim-web " .. web_target .. " installed", I_ },
    }
    local function lines(t)
      local out = {}
      for i, n in ipairs(t) do out[i] = ("[%s] %s"):format(tostring(n[2]), n[1]) end
      return table.concat(out, "\n    ")
    end
    chk("SG-05 a good install's notes are v0.4.6's (level, text, order), checksum verified now signature verified",
        ok and res == true and vim.deep_equal(notes, want),
        "got:\n    " .. lines(notes) .. "\n  want:\n    " .. lines(want))
    chk("SG-05 and no WARN or ERROR", #at_level(notes, vim.log.levels.WARN) == 0
        and #at_level(notes, vim.log.levels.ERROR) == 0, vim.inspect(notes))
    chk("SG-05 the core and the library are in place", vim.fn.executable(final) == 1 and same_file(LIBF, REAL_LIB))
    chk("SG-05 and the web helper", same_file(WEBF, served_web) and Install.web_installed_version(PACK) == VERSION)
    lib_reset(); os.remove(final)
  end)

  -- SG-09: key rotation. The release key retired with valid-before
  -- yesterday, a new key on a line with no option: a release signed by the
  -- retired key is refused, one signed by the new key installs and runs.
  case("SG-09 key rotation", function()
    lib_reset(); os.remove(final)
    local asset = "jupynvim-core-" .. target
    local yesterday = os.date("!%Y%m%d", os.time() - 86400)
    write_file(ALLOWED, ALLOWED_HEADER .. 'jupynvim-release valid-before="' .. yesterday .. '" ' .. RELEASE_PUB .. "\n"
      .. "jupynvim-release " .. OTHER_PUB .. "\n")
    local okr, errr = pcall(function()
      stub_release({ served = served_lc, sig = "good" })
      local notes, ok, res, why = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
      local errors = at_level(notes, vim.log.levels.ERROR)
      chk(("SG-09 a release signed by the retired key (valid-before %s) is refused: nothing installed, "
          .. "one ERROR naming %s, %s and the failed check"):format(yesterday, asset, TAG),
          ok and res == false and vim.fn.filereadable(final) == 0 and #errors == 1
            and errors[1]:find(asset, 1, true) ~= nil and errors[1]:find(TAG, 1, true) ~= nil
            and errors[1]:find("failed its signature check", 1, true) ~= nil,
          ("%s / %s / %s"):format(tostring(res), tostring(why), vim.inspect(notes)))
      os.remove(final)
      stub_release({ served = served_lc, sig = "other" })
      notes, ok, res, why = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
      local out = vim.fn.filereadable(final) == 1 and vim.trim(vim.fn.system({ final, "--version" })) or ""
      chk("SG-09 a release signed by the new key (no expiry) installs, and runs",
          ok and res == true and out == "jupynvim-core " .. VERSION
            and #at_level(notes, vim.log.levels.ERROR) == 0 and #at_level(notes, vim.log.levels.WARN) == 0,
          ("%s / %s / %s / %s"):format(tostring(res), tostring(why), out, vim.inspect(notes)))
    end)
    write_file(ALLOWED, ALLOWED_TEXT)
    lib_reset(); os.remove(final)
    if not okr then error(errr, 0) end
  end)

  -- SG-10: a release that publishes no signature (and no SHA256SUMS) is
  -- refused, the core and the library alike. The installer before signed
  -- releases installed such a core with a warning.
  case("SG-10 a release with no signature does not install", function()
    lib_reset(); os.remove(final)
    local asset = "jupynvim-core-" .. target
    stub_release({ served = served_lc, sig = "missing", lib = REAL_LIB, lib_sig = "missing" })
    local notes, ok, res, why = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
    local errors = at_level(notes, vim.log.levels.ERROR)
    local want = ("jupynvim: %s publishes no signature for %s. Refusing it."):format(TAG, asset)
    chk("SG-10 the core of a release with no .sig and no SHA256SUMS is refused: nothing installed",
        ok and res == false and vim.fn.filereadable(final) == 0 and #vim.fn.glob(final .. ".download*", false, true) == 0,
        ("%s / %s"):format(tostring(res), tostring(why)))
    chk("SG-10 no WARN: it is not installed with a warning", #at_level(notes, vim.log.levels.WARN) == 0, vim.inspect(notes))
    chk("SG-10 one ERROR: " .. want, #errors == 1 and errors[1] == want, vim.inspect(notes))
    local lnotes, lok, lres, lwhy = capture(function() return Install._fetch_lib(TAG, HOST_LT, LIBF, VERSION, PACK) end)
    local lerrors = at_level(lnotes, vim.log.levels.ERROR)
    local lwant = ("jupynvim: %s publishes no signature for %s. Refusing it."):format(TAG, lib_asset)
    chk("SG-10 the library of that release is refused too: nothing installed, one ERROR: " .. lwant,
        lok and lres == false and not exists(LIBF) and no_partial() and #lerrors == 1 and lerrors[1] == lwant
          and #at_level(lnotes, vim.log.levels.WARN) == 0,
        ("%s / %s / %s"):format(tostring(lres), tostring(lwhy), vim.inspect(lnotes)))
    local sums = {}
    for _, u in ipairs(all_urls) do
      if u:find("SHA256SUMS$") or u:find("SHA256SUMS%.sig$") then sums[#sums + 1] = u end
    end
    chk("SG-10 no SHA256SUMS is asked for", #sums == 0, table.concat(sums, " / "))
    lib_reset(); os.remove(final)
  end)

  -- A download curl cannot write here (a full disk, an exceeded quota, a
  -- read-only plugin dir) is this machine's disk, not the network: the
  -- reason names the dir and curl's line, a .sig that could not be stored
  -- is never called a bad signature, and nothing is remembered. curl 8.14
  -- exits 23 printing nothing for a small file on a full disk; curl 7.74
  -- exits 0 there, prints "(23) Failed writing body" and leaves an empty
  -- file. The last part runs the real curl against a release on disk, with
  -- a directory where it writes (that holds for root too).
  case("a download that cannot be stored here says so", function()
    local rdir = PACK .. "/core/target/release"
    local W = "curl: (23) Failure writing output to destination"
    local casset = "jupynvim-core-" .. target
    local function no_core_partial() return #vim.fn.glob(final .. ".download*", false, true) == 0 end
    -- no notice calls a download that could not be stored a bad signature
    local function none_bad(notes)
      for _, n in ipairs(notes) do
        if n[1]:find("signature check", 1, true) or n[1]:find("could not be downloaded", 1, true) then return false end
      end
      return true
    end
    local function out_of(args)
      for i, a in ipairs(args) do if a == "-o" then return args[i + 1] end end
    end
    -- the stub, but `fake` answers the URLs `pat` matches
    local function stub_with(opts, pat, fake)
      stub_release(opts)
      local stub = Install._curl
      Install._curl = function(args)
        if args[#args]:find(pat) then
          all_urls[#all_urls + 1] = args[#args]
          return fake(args)
        end
        return stub(args)
      end
    end
    local function fetch_core()
      local notes, ok, got = capture(function() return { Install._fetch(TAG, target, final, VERSION) } end)
      local t = type(got) == "table" and got or {}
      return notes, ok, t[1], t[2], t[3]
    end
    local sig_err = function(line)
      return ("jupynvim: could not store %s.sig from %s in %s: %s. Refusing %s."):format(casset, TAG, rdir, line, casset)
    end

    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, fail = W })
    local notes, ok, res, why, nxt = fetch_core()
    chk("store: a core curl cannot write says so, naming the dir and curl's line", ok and res == false
        and why == ("could not store %s in %s: %s"):format(casset, rdir, W) and not nxt
        and sig_downloads == 0 and vim.fn.filereadable(final) == 0 and no_core_partial(),
        ("%s / %s / %d .sig downloads"):format(tostring(why), tostring(nxt), sig_downloads))

    lib_reset(); os.remove(final)
    stub_with({ served = served_lc }, "/jupynvim%-core%-[^/]*$", function() return "", false, 23 end)
    notes, ok, res, why = fetch_core()
    chk("store: a curl that exits 23 printing nothing: the reason names its exit", ok and res == false
        and why == ("could not store %s in %s: curl exit 23"):format(casset, rdir) and no_core_partial(), tostring(why))

    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, sig = W })
    notes, ok, res, why = fetch_core()
    local errors = at_level(notes, vim.log.levels.ERROR)
    chk("store: a core whose .sig curl cannot write is refused, saying the .sig could not be stored",
        ok and res == false and why == ("could not store %s.sig from %s in %s: %s"):format(casset, TAG, rdir, W)
          and #errors == 1 and errors[1] == sig_err(W) and none_bad(notes)
          and vim.fn.filereadable(final) == 0 and no_core_partial(), ("%s / %s"):format(tostring(why), vim.inspect(notes)))

    lib_reset(); os.remove(final)
    stub_with({ served = served_lc }, "%.sig$", function(args)
      write_file(out_of(args), "")
      return "(23) Failed writing body\n", true, 0
    end)
    notes, ok, res, why = fetch_core()
    errors = at_level(notes, vim.log.levels.ERROR)
    chk("store: a curl that exits 0 but could not write the .sig: not a bad signature",
        ok and res == false and why == ("could not store %s.sig from %s in %s: (23) Failed writing body"):format(casset, TAG, rdir)
          and #errors == 1 and errors[1] == sig_err("(23) Failed writing body") and none_bad(notes)
          and vim.fn.filereadable(final) == 0 and no_core_partial(), ("%s / %s"):format(tostring(why), vim.inspect(notes)))

    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB, lib_fail = W })
    local ln, lok, done, lwhy = capture(function() return Install.run_lib(PACK, { force = true }) end)
    local lwant = ("could not store %s in %s: %s"):format(lib_asset, rdir, W)
    chk("store: a library curl cannot write says so, and is not remembered", lok and done == false and lwhy == lwant
        and noted(ln, vim.log.levels.WARN, "jupynvim: libjupynvim not installed (" .. lwant .. "); the editor works without it, with PNG images only")
        and lib_bad() == nil and not exists(LIBF) and no_partial(), ("%s / %s"):format(tostring(lwhy), vim.inspect(ln)))

    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB, lib_sig = W })
    ln, lok, done, lwhy = capture(function() return Install.run_lib(PACK, { force = true }) end)
    lwant = ("could not store %s.sig from %s in %s: %s"):format(lib_asset, TAG, rdir, W)
    chk("store: a library whose .sig curl cannot write is refused, saying so, and not remembered",
        lok and done == false and lwhy == lwant
          and noted(ln, vim.log.levels.ERROR, ("jupynvim: %s. Refusing %s."):format(lwant, lib_asset)) and none_bad(ln)
          and lib_bad() == nil and not exists(LIBF) and no_partial(), ("%s / %s"):format(tostring(lwhy), vim.inspect(ln)))

    -- :JupynvimInstall with no cargo here: the error that ends it gives the
    -- reason in one pair of parentheses, curl's line after a colon
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, fail = W })
    local real_exec = vim.fn.executable
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.executable = function(x) if x == "cargo" then return 0 end return real_exec(x) end
    local _, rok, rerr = capture(function() return Install.run(PACK, { force = true }) end)
    vim.fn.executable = real_exec
    local werr = ("jupynvim: no prebuilt jupynvim-core of %s could be installed (%s: could not store %s in %s: %s)"
      .. " and cargo is not on PATH. Install a Rust toolchain and run :JupynvimInstall, or set core_path."):format(
      TAG, target, casset, rdir, W)
    chk("store: with no cargo, the core's error names the dir and curl's line inside one pair of parentheses",
        rok == false and rerr == werr and vim.fn.filereadable(final) == 0 and no_core_partial(),
        ("%s\n  want %s"):format(tostring(rerr), werr))
    lib_reset()

    -- the real curl, a release on disk, a directory where it writes
    local rel = tmp .. "/rel-store"
    vim.fn.mkdir(rel .. "/" .. TAG, "p")
    fake_binary(rel .. "/" .. TAG .. "/" .. casset, VERSION)
    write_file(rel .. "/" .. TAG .. "/" .. casset .. ".sig", sign(rel .. "/" .. TAG .. "/" .. casset))
    local prev_base, prev_curl = vim.env.JUPYNVIM_RELEASE_BASE, Install._curl
    local part = ("%s.download.%d"):format(final, vim.fn.getpid())
    local okc, errc = pcall(function()
      vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. rel
      Install._curl = REAL_CURL
      lib_reset(); os.remove(final)
      write_file(part .. "/inside", "a dir where curl writes the core\n")
      notes, ok, res, why = fetch_core()
      chk("store: the real curl, a directory where the core goes: could not store, curl's line",
          ok and res == false and starts(why, ("could not store %s in %s: curl: (23) "):format(casset, rdir))
            and exists(part .. "/inside") and vim.fn.filereadable(final) == 0, tostring(why))
      vim.fn.delete(part, "rf")
      write_file(part .. ".sig/inside", "a dir where curl writes the signature\n")
      notes, ok, res, why = fetch_core()
      errors = at_level(notes, vim.log.levels.ERROR)
      chk("store: the real curl, a directory where its .sig goes: could not store the .sig, no bad signature",
          ok and res == false and starts(why, ("could not store %s.sig from %s in %s: curl: (23) "):format(casset, TAG, rdir))
            and #errors == 1 and starts(errors[1], ("jupynvim: could not store %s.sig from %s in %s: curl: (23) "):format(casset, TAG, rdir))
            and errors[1]:sub(-#(". Refusing " .. casset .. ".")) == ". Refusing " .. casset .. "."
            and none_bad(notes) and vim.fn.filereadable(final) == 0 and vim.fn.filereadable(part) == 0,
          ("%s / %s"):format(tostring(why), vim.inspect(notes)))
      vim.fn.delete(part .. ".sig", "rf")
      notes, ok, res, why = fetch_core()
      chk("store: once it can be written, the same release installs", ok and res == true
          and vim.trim(vim.fn.system({ final, "--version" })) == "jupynvim-core " .. VERSION, tostring(why))
    end)
    vim.fn.delete(part, "rf")
    vim.fn.delete(part .. ".sig", "rf")
    Install._curl = prev_curl
    vim.env.JUPYNVIM_RELEASE_BASE = prev_base
    lib_reset(); os.remove(final)
    assert(okc, errc)
  end)

  -- No curl here (a fresh desktop install can lack it): the real _curl
  -- says so and raises nothing (vim.fn.system raises E475 for a program
  -- that is not there), so the core's and the library's downloads fail
  -- with that reason, nothing is installed, and the remote deploy's
  -- fetch_signed refuses before any download.
  case("no curl here: every download says so and nothing raises", function()
    local rel = tmp .. "/rel-nocurl"
    local casset = "jupynvim-core-" .. target
    vim.fn.mkdir(rel .. "/" .. TAG, "p")
    fake_binary(rel .. "/" .. TAG .. "/" .. casset, VERSION)
    write_file(rel .. "/" .. TAG .. "/" .. casset .. ".sig", sign(rel .. "/" .. TAG .. "/" .. casset))
    local nocurl = links_dir("nocurl", { "cp", "chmod", "sh", "xattr", "ssh-keygen" })
    local prev_base, prev_curl, prev_path = vim.env.JUPYNVIM_RELEASE_BASE, Install._curl, vim.env.PATH
    local okc, errc = pcall(function()
      vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. rel
      Install._curl = REAL_CURL
      vim.env.PATH = nocurl
      Install._sig_reset()
      chk("no curl: setup, curl is not on PATH", vim.fn.executable("curl") == 0)
      local okr, out, got, code, started = pcall(Install._curl, { "curl", "--version" })
      chk("no curl: _curl raises nothing, gives false and says curl is not on PATH",
          okr and got == false and code == nil and started == false and out == Install.CURL_MISSING,
          ("%s / %s / %s"):format(tostring(okr), tostring(out), tostring(started)))
      lib_reset(); os.remove(final)
      local notes, okf, res = capture(function() return { Install._fetch(TAG, target, final, VERSION) } end)
      res = type(res) == "table" and res or {}
      chk("no curl: the core's download fails with that reason and installs nothing",
          okf and res[1] == false and res[2] == "download failed (" .. Install.CURL_MISSING .. ")"
            and vim.fn.filereadable(final) == 0, ("%s / %s / %s"):format(tostring(okf), tostring(res[2]), vim.inspect(notes)))
      local ln, lok, done, lwhy = capture(function() return Install.run_lib(PACK, { force = true }) end)
      chk("no curl: the library is not installed, with that reason",
          lok and done == false and tostring(lwhy):find(Install.CURL_MISSING, 1, true) ~= nil and not exists(LIBF),
          ("%s / %s"):format(tostring(lwhy), vim.inspect(ln)))
      local dest = tmp .. "/nocurl-cache/release/" .. TAG .. "/" .. casset
      local called = false
      local okd, ok, why, kind = pcall(Install.fetch_signed, TAG, casset, dest, PACK, function() called = true end)
      chk("no curl: fetch_signed refuses with kind nocurl, before any download and its notice",
          okd and ok == false and why == Install.CURL_MISSING and kind == "nocurl" and not called
            and not exists(dest), ("%s / %s / %s"):format(tostring(ok), tostring(why), tostring(kind)))
    end)
    vim.env.PATH = prev_path
    Install._curl = prev_curl
    vim.env.JUPYNVIM_RELEASE_BASE = prev_base
    Install._sig_reset()
    lib_reset(); os.remove(final)
    assert(okc, errc)
  end)

  -- An ssh-keygen that gives the self-test no answer (a loaded machine):
  -- one :JupynvimInstall waits for it once, not at the core's gate and
  -- again at the library's; after the run it is asked again.
  case("a self-test with no answer runs once per :JupynvimInstall", function()
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local sk = tmp .. "/slowkg-run"
    write_file(sk .. "/flag", "")
    write_file(sk .. "/ssh-keygen", ("#!/bin/sh\necho run >> '%s/runs'\nif [ -e '%s/flag' ]; then exec /bin/sleep 5; fi\n"
      .. "exec '%s' \"$@\"\n"):format(sk, sk, KEYGEN))
    vim.fn.setfperm(sk .. "/ssh-keygen", "rwxr-xr-x")
    local function runs() return select(2, (read_file(sk .. "/runs") or ""):gsub("\n", "")) end
    local timeout0, path0 = Install.SIG_TIMEOUT_MS, vim.env.PATH
    local okc, errc = pcall(function()
      Install.SIG_TIMEOUT_MS = 300
      Install._sig_reset()
      -- no cargo, as on a machine where :JupynvimInstall cannot build
      vim.env.PATH = sk .. ":" .. NOKEYGEN
      local notes, ok, rok, rerr = capture(function() return pcall(Install.run, PACK, { force = true }) end)
      local n1 = runs()
      local gate = {}
      for _, e in ipairs(at_level(notes, vim.log.levels.ERROR)) do
        if e:find("release downloads cannot be checked here", 1, true) then gate[#gate + 1] = e end
      end
      chk("no answer: one :JupynvimInstall runs the self-test once", n1 == 1, n1 .. " runs")
      chk("no answer: one ERROR says ssh-keygen gave no answer within 300 ms", #gate == 1
          and gate[1]:find("(ssh-keygen gave no answer within 300 ms)", 1, true) ~= nil, vim.inspect(notes))
      chk("no answer: nothing is downloaded and the run fails naming the release",
          downloads == 0 and lib_downloads == 0 and sig_downloads == 0 and ok and rok == false
            and starts(tostring(rerr), "jupynvim: no prebuilt jupynvim-core of " .. TAG .. " could be installed ("),
          tostring(rerr))
      local r2, w2 = Install.sig_ready(PACK)
      chk("no answer: after the run it is not remembered, the next check asks again",
          r2 == nil and w2 == "ssh-keygen gave no answer within 300 ms" and runs() == 2, ("%s / %d runs"):format(tostring(w2), runs()))
      os.remove(sk .. "/flag")
      -- 300 ms is for the rows that wait for no answer: a real answer can
      -- take longer on a loaded machine
      Install.SIG_TIMEOUT_MS = timeout0
      local r3 = Install.sig_ready(PACK)
      chk("no answer: once it answers, signatures can be checked", r3 ~= nil and runs() == 3, runs() .. " runs")
    end)
    vim.env.PATH = path0
    Install.SIG_TIMEOUT_MS = timeout0
    Install._sig_reset()
    lib_reset(); os.remove(final)
    assert(okc, errc)
  end)

  -- The plugin copy's own keys/allowed_signers is the trust root: one that
  -- lists no release key, or none at all, refuses every download before it
  -- starts.
  case("an allowed_signers with no release key", function()
    local results = {}
    local okc, errc = pcall(function()
      for _, c in ipairs({ { "lists no release key", ALLOWED_HEADER, "keys/allowed_signers lists no release key" },
                           { "is missing", nil, "the plugin has no keys/allowed_signers" } }) do
        if c[2] then write_file(ALLOWED, c[2]) else os.remove(ALLOWED) end
        lib_reset(); os.remove(final)
        stub_release({ served = served_lc, lib = REAL_LIB })
        local _, okf, res, why = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
        local _, okl, done, lwhy = capture(function() return Install.run_lib(PACK, { force = true }) end)
        results[#results + 1] = { c[1], c[3], okf and res == false and why, okl and done == false and lwhy,
                                  downloads + lib_downloads + sig_downloads }
      end
    end)
    write_file(ALLOWED, ALLOWED_TEXT)
    chk("the plugin's allowed_signers is put back", read_file(ALLOWED) == ALLOWED_TEXT, tostring(errc))
    for _, r in ipairs(results) do
      local want = "signature: cannot be checked here, " .. r[2]
      chk("an allowed_signers that " .. r[1] .. ": the core and the library are refused before any download",
          okc and r[3] == want and r[4] == want and r[5] == 0 and vim.fn.filereadable(final) == 0 and not exists(LIBF),
          vim.inspect(r))
    end
    lib_reset(); os.remove(final)
  end)

  case("an http release base downloads nothing", function()
    local why = "JUPYNVIM_RELEASE_BASE must start with https:// or file://"
    local function errors(notes)
      local n = 0
      for _, x in ipairs(notes) do if x[2] == vim.log.levels.ERROR and x[1]:find(why, 1, true) then n = n + 1 end end
      return n
    end
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc, lib = REAL_LIB })
    vim.env.JUPYNVIM_RELEASE_BASE = "http://127.0.0.1:9"
    local n1, ok1, done1, why1 = capture(function() return Install.run_lib(PACK, { force = true }) end)
    local urls1 = #all_urls
    local n2, ok2, res2, why2 = capture(function() return Install._fetch(TAG, target, final, VERSION) end)
    local urls2 = #all_urls - urls1
    vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
    chk("an http base: the library is not fetched, with one ERROR notice", ok1 and done1 == false and why1 == why
        and urls1 == 0 and errors(n1) == 1 and not exists(LIBF), tostring(why1) .. " / " .. urls1 .. " requests")
    chk("an http base: nor is the core", ok2 and res2 == false and why2 == why and urls2 == 0 and errors(n2) == 1
        and vim.fn.filereadable(final) == 0, tostring(why2) .. " / " .. urls2 .. " requests")
    lib_reset()
  end)

  case("a release without the library", function()
    lib_reset(); os.remove(final)
    stub_release({ served = served_lc })
    local ok, res = pcall(Install.run, { path = PACK })
    chk("a release without the library still installs the core",
        ok and res == true and vim.fn.executable(final) == 1 and lib_downloads == 1 and not exists(LIBF),
        ("%s / %d library downloads"):format(tostring(res), lib_downloads))
    chk("and remembers the library is not published", tostring(lib_bad()):find("not published in " .. TAG, 1, true) ~= nil,
        tostring(lib_bad()))
    lib_downloads = 0; os.remove(final)
    pcall(Install.run, { path = PACK }, { no_cargo = true })
    chk("so the next first-use install does not ask for it", lib_downloads == 0 and vim.fn.executable(final) == 1,
        lib_downloads .. " library downloads")
    -- not published is a verdict about this moment (a mirror that synced
    -- the core first, a release still uploading): a day later first opens
    -- ask again
    local rec = vim.json.decode(read_file(FAILED_JSON) or "{}")[TAG .. "|lib-" .. HOST_LT.target]
    chk("the not-published verdict is kept with the time it was found", type(rec) == "table"
        and tostring(rec.reason):find("^not published in") ~= nil and type(rec.at) == "number" and rec.ttl == 86400,
        vim.inspect(rec))
    local real_now = Install._now
    local okd, gone, again = pcall(function()
      Install._now = function() return real_now() + Install.LIB_RECHECK_S + 1 end
      local g = lib_bad() == nil
      lib_downloads = 0
      pcall(Install.run, { path = PACK }, { no_cargo = true })
      return g, lib_downloads
    end)
    Install._now = real_now
    chk("a day later it is no longer remembered", okd and gone == true, tostring(gone))
    chk("and the next first-use install asks for the library once", okd and again == 1, tostring(again))
    -- a verdict found while the clock was ahead (set wrong at boot, then
    -- corrected) is from the future: it is no verdict, or it would hold
    -- until the clock caught up, a year for a clock a year ahead
    local okf, fgone, fagain, fat = pcall(function()
      lib_reset()
      stub_release({ served = served_lc })
      Install._now = function() return real_now() + 3600 end
      pcall(Install.run, { path = PACK }, { no_cargo = true })
      local r = vim.json.decode(read_file(FAILED_JSON) or "{}")[TAG .. "|lib-" .. HOST_LT.target]
      local at = type(r) == "table" and r.at
      Install._now = real_now
      local g = lib_bad() == nil
      lib_downloads = 0
      pcall(Install.run, { path = PACK }, { no_cargo = true })
      return g, lib_downloads, at
    end)
    Install._now = real_now
    chk("a not-published verdict found with the clock an hour ahead is no longer remembered once it is right",
        okf and type(fat) == "number" and fat > os.time() + 3000 and fgone == true, vim.inspect({ okf, fgone, fat }))
    chk("and the next first-use install asks for the library once", okf and fagain == 1, tostring(fagain))
    -- offline is not "not published": the next try asks again
    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB, lib_fail = "curl: (6) Could not resolve host: github.com" })
    local _, rok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
    chk("a library download that fails is not remembered", rok and done == false and lib_bad() == nil
        and tostring(why):find("Could not resolve host", 1, true) ~= nil, tostring(why) .. " / " .. tostring(lib_bad()))
  end)

  -- A release laid out as a directory (a file:// mirror) answers an asset
  -- it lacks with curl's exit 37 (it cannot read the file), not a 404. That
  -- is "not published" too, or every first open would ask again. The real
  -- curl, against a release on disk.
  case("a file:// release without the library", function()
    lib_reset()
    local rel = tmp .. "/rel-without-lib"
    vim.fn.mkdir(rel .. "/" .. TAG, "p")
    local prev_base, prev_curl = vim.env.JUPYNVIM_RELEASE_BASE, Install._curl
    vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. rel
    Install._curl = REAL_CURL
    local _, okf, got = capture(function() return { Install._fetch_lib(TAG, HOST_LT, LIBF, VERSION, PACK) } end)
    local fok, freason, fnp = unpack(type(got) == "table" and got or {})
    local _, rok, rdone, rwhy = capture(function() return Install.run_lib(PACK, {}) end)
    Install._curl = prev_curl
    vim.env.JUPYNVIM_RELEASE_BASE = prev_base
    chk("a file:// release without the library asset: not published (curl's exit 37 is its 404)",
        okf and fok == false and freason == "not published in " .. TAG and fnp == true,
        vim.inspect({ okf, fok, freason, fnp }))
    chk("and run_lib remembers that, so first opens stop asking", rok and rdone == false
        and rwhy == "not published in " .. TAG and lib_bad() == "not published in " .. TAG
        and not exists(LIBF) and no_partial(), tostring(rwhy) .. " / " .. tostring(lib_bad()))
    -- only a release on disk: from any other base that exit is a download
    -- that failed, which the next try asks for again
    lib_reset()
    stub_release({ served = served_lc, lib_fail = "curl: (37) Couldn't open file /x" })
    vim.env.JUPYNVIM_RELEASE_BASE = "https://mirror.example/jnv"
    local _, hok, hdone, hwhy = capture(function() return Install.run_lib(PACK, {}) end)
    vim.env.JUPYNVIM_RELEASE_BASE = prev_base
    chk("the same exit from an https:// release is a failed download, not remembered", hok and hdone == false
        and tostring(hwhy):find("download failed", 1, true) ~= nil and lib_bad() == nil,
        tostring(hwhy) .. " / " .. tostring(lib_bad()))
    lib_reset()
  end)

  -- The release job's own signing script, run here for real with the
  -- test's key, makes a release this installer takes: the same principal,
  -- namespace and file names on both sides. From a release on disk with
  -- the real curl. The control: the very same release signed with a key the
  -- plugin does not list (one the script's own allowed_signers lists, so
  -- the script signs it) installs nothing.
  case("a release signed by the release job's script installs", function()
    local script = REPO .. "/.github/scripts/release_sign.sh"
    chk("the release job's signing script is there (" .. script .. ")", vim.fn.filereadable(script) == 1)
    local core_asset = "jupynvim-core-" .. target
    local web_asset = Install._web_asset(Install._web_target())
    local function signed_release(label, key, allowed)
      local rel = tmp .. "/rel-signed-" .. label
      local dir = rel .. "/" .. TAG
      vim.fn.mkdir(dir, "p")
      vim.fn.mkdir(tmp .. "/sign-tmp-" .. label, "p")
      fake_binary(dir .. "/" .. core_asset, VERSION)
      vim.fn.system({ "cp", REAL_LIB, dir .. "/" .. lib_asset })
      fake_web(dir .. "/" .. web_asset, VERSION)
      -- the key text as a secret set from the key file has it: with its
      -- trailing newline
      local r = REAL_SYSTEM({ "/bin/sh", script, dir, TAG, allowed, PACK .. "/core/Cargo.toml" }, { text = true,
        env = { RELEASE_SIGNING_KEY = read_file(key), TMPDIR = tmp .. "/sign-tmp-" .. label } }):wait(60000)
      return rel, dir, r
    end
    local saved_final = tmp .. "/final-before-signed-release"
    local had_final = exists(final)
    if had_final then vim.fn.system({ "cp", "-p", final, saved_final }) end
    local prev_base, prev_curl = vim.env.JUPYNVIM_RELEASE_BASE, Install._curl
    local function install_from(rel, opts)
      lib_reset(); os.remove(final)
      vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. rel
      Install._curl = REAL_CURL
      local notes, rok, res = capture(function() return Install.run({ path = PACK }, opts) end)
      Install._curl = prev_curl
      vim.env.JUPYNVIM_RELEASE_BASE = prev_base
      return notes, rok, res
    end

    local rel, dir, r = signed_release("good", RELEASE, ALLOWED)
    chk("the release job's script signs a core, a library and a web helper for " .. TAG .. " with the release key",
        r.code == 0 and exists(dir .. "/" .. core_asset .. ".sig") and exists(dir .. "/" .. lib_asset .. ".sig")
        and exists(dir .. "/" .. web_asset .. ".sig")
        and exists(dir .. "/SHA256SUMS.sig"), ("exit %s: %s"):format(tostring(r.code), tostring(r.stderr)))
    local notes, rok, res = install_from(rel, { force = true })
    local verified = 0
    for _, n in ipairs(notes) do
      if n[2] == vim.log.levels.INFO and n[1] == "jupynvim: signature verified" then verified = verified + 1 end
    end
    chk("a release signed by the release job's script installs the core, the library and the web helper",
        rok and res == true and same_file(final, dir .. "/" .. core_asset) and same_file(LIBF, REAL_LIB)
        and Install.lib_installed_version(PACK) == VERSION and no_partial()
        and same_file(WEBF, dir .. "/" .. web_asset) and Install.web_installed_version(PACK) == VERSION,
        ("ok=%s res=%s %s"):format(tostring(rok), tostring(res), vim.inspect(at_level(notes, vim.log.levels.ERROR))))
    -- the core says so; the library is installed only once its signature
    -- verified
    chk("the core's signature verified, and nothing was refused", verified == 1
        and #at_level(notes, vim.log.levels.ERROR) == 0 and #at_level(notes, vim.log.levels.WARN) == 0,
        vim.inspect(notes))

    local other_allowed = tmp .. "/allowed-other-key"
    write_file(other_allowed, ALLOWED_HEADER .. "jupynvim-release " .. OTHER_PUB .. " other\n")
    local orel, odir, orr = signed_release("other", OTHER, other_allowed)
    chk("control: the script signs the same release with the other key for its own allowed_signers",
        orr.code == 0 and exists(odir .. "/" .. core_asset .. ".sig"), ("exit %s: %s"):format(tostring(orr.code), tostring(orr.stderr)))
    local onotes, ook, oerr = install_from(orel, { force = true, no_cargo = true })
    local refused = "signature: " .. core_asset .. " from " .. TAG .. " failed its signature check ("
    chk("control: signed with a key the plugin does not list, it is refused and nothing is installed",
        not ook and tostring(oerr):find(refused, 1, true) ~= nil and not exists(final) and not exists(LIBF)
        and not exists(LSTAMP) and no_partial(), tostring(oerr))
    chk("control: the library is refused on its signature too",
        noted(onotes, vim.log.levels.WARN, "libjupynvim not installed (signature: " .. lib_asset .. " from " .. TAG
          .. " failed its signature check ("), vim.inspect(at_level(onotes, vim.log.levels.WARN)))
    chk("control: and so is the web helper",
        noted(onotes, vim.log.levels.WARN, "jupynvim-web not installed (signature: " .. web_asset .. " from " .. TAG
          .. " failed its signature check (") and not exists(WEBF) and not exists(WSTAMP),
        vim.inspect(at_level(onotes, vim.log.levels.WARN)))

    lib_reset()
    if had_final then vim.fn.system({ "cp", "-p", saved_final, final }) end
  end)

  case("the library each platform asks for", function()
    for _, e in ipairs(LIB_EXPECT) do
      lib_reset()
      stub_release({ served = served_lc })   -- nothing published: only the request matters
      capture(function() return as_uname(e[1], e[2], function() return Install.run_lib(PACK, {}) end) end)
      local want = "/" .. TAG .. "/libjupynvim-" .. e[3] .. "." .. e[4]
      chk(("%s %s asks the release for libjupynvim-%s.%s"):format(e[1], e[2], e[3], e[4]),
          vim.deep_equal(lib_fetched, { e[3] }) and #all_urls == 1 and all_urls[1]:sub(-#want) == want,
          table.concat(all_urls, " "))
    end
    lib_reset()
  end)

  case("libraries that do not load here", function()
    for _, c in ipairs({
      { "a file that is not a library", garbage, nil, "does not load here" },
      { "a library of another ABI major", FAKE_LIB, "abi_major", "does not load here: has ABI 2.0" },
      { "a library of another version", FAKE_LIB, "version", "it is v0.0.0-fake, not v" .. VERSION },
    }) do
      lib_reset()
      vim.env.JNV_FAKE = c[3]
      stub_release({ served = served_lc, lib = c[2] })
      local _, ok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
      vim.env.JNV_FAKE = nil
      chk(c[1] .. " is refused and never renamed in",
          ok and done == false and lib_downloads == 1 and not exists(LIBF) and not exists(LSTAMP) and no_partial(),
          tostring(why))
      chk(c[1] .. " is remembered: " .. c[4], tostring(lib_bad()):find(c[4], 1, true) ~= nil, tostring(lib_bad()))
      if c[2] == garbage then
        -- a library that does not load here does not start loading tomorrow
        local real_now = Install._now
        Install._now = function() return real_now() + Install.LIB_RECHECK_S + 1 end
        local okb, bad = pcall(lib_bad)
        Install._now = real_now
        chk("a library that does not load here stays remembered after a day", okb
            and tostring(bad):find("^does not load here") ~= nil, tostring(bad))
      end
      -- over the library of an older release, which stays as it was
      lib_reset()
      vim.fn.system({ "cp", REAL_LIB, LIBF })
      write_lib_stamp("0.0.1")
      local before, stamp0 = read_file(LIBF), read_file(LSTAMP)
      vim.env.JNV_FAKE = c[3]
      local _, ok2, done2, why2 = capture(function() return Install.run_lib(PACK, {}) end)
      vim.env.JNV_FAKE = nil
      chk(c[1] .. " leaves the installed library and its stamp as they were",
          ok2 and done2 == false and lib_downloads == 1 and read_file(LIBF) == before
          and read_file(LSTAMP) == stamp0 and no_partial(), tostring(why2))
    end
    os.remove(LIBF); os.remove(LSTAMP)
    lib_downloads = 0
    capture(function() return Install.run_lib(PACK, {}) end)
    chk("a refused library is not fetched again on first use", lib_downloads == 0, lib_downloads .. " downloads")
    stub_release({ served = served_lc, lib = REAL_LIB })
    local _, ok, done = capture(function() return Install.run_lib(PACK, { force = true }) end)
    chk(":JupynvimInstall (force) tries again, and one that loads clears the entry",
        ok and done == true and lib_downloads == 1 and same_file(LIBF, REAL_LIB) and lib_bad() == nil,
        tostring(lib_bad()))
  end)

  case("a probe that does not answer", function()
    lib_reset()
    local real_probe = Install._probe_lib
    Install._probe_lib = function() return { err = "no answer within 10s", transient = true } end
    stub_release({ served = served_lc, lib = REAL_LIB })
    local notes, ok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
    Install._probe_lib = real_probe
    chk("a library whose probe does not answer is not installed", ok and done == false and not exists(LIBF) and no_partial())
    chk("and is not remembered as one that does not load", lib_bad() == nil, tostring(lib_bad()))
    chk("a probe that does not answer: its reason and notice say it could not be checked here, never that it does not load",
        unchecked(notes, why, "no answer within 10s"), tostring(why) .. " / " .. vim.inspect(notes))
  end)

  case("when the library needs installing", function()
    lib_reset()
    local n, why = Install.lib_needs_install(PACK, VERSION)
    chk("a missing library needs installing", n == true and why == "missing", tostring(why))
    vim.fn.system({ "cp", REAL_LIB, LIBF })
    write_lib_stamp("0.0.1")
    n, why = Install.lib_needs_install(PACK, VERSION)
    chk("so does the library of another release", n == true and tostring(why):find("v0.0.1", 1, true) ~= nil
        and tostring(why):find("v" .. VERSION, 1, true) ~= nil, tostring(why))
    chk("whose stamp names its version", Install.lib_installed_version(PACK) == "0.0.1")
    write_lib_stamp(VERSION)
    chk("the library of this release does not", Install.lib_needs_install(PACK, VERSION) == false)
    -- the stamp is written for the file about to be renamed in, so an
    -- install cut short between the two leaves a stamp the file does not match
    local c0 = #changed
    change(LIBF)
    changed_pass("the library changed after its stamp", c0)
    chk("a stamp the file does not match names no version", Install.lib_installed_version(PACK) == nil)
    n, why = Install.lib_needs_install(PACK, VERSION)
    chk("and the library is installed again, as after an install that did not finish", n == true, tostring(why))
    chk("nothing is installed where no library prebuilt is made",
        as_uname("Plan9", "mips", function() return Install.lib_needs_install(PACK, VERSION) end) == false)
  end)

  case("an install that cannot rename", function()
    lib_reset()
    vim.fn.system({ "cp", FAKE_LIB, LIBF })
    write_lib_stamp("0.0.1")
    local before, stamp0 = read_file(LIBF), read_file(LSTAMP)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local real_rename = os.rename
    ---@diagnostic disable-next-line: duplicate-set-field
    os.rename = function(a, b)
      if b == LIBF then return nil, "Permission denied" end
      return real_rename(a, b)
    end
    local _, ok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
    os.rename = real_rename
    chk("a library that cannot be renamed in leaves the old one and its stamp as they were",
        ok and done == false and read_file(LIBF) == before and read_file(LSTAMP) == stamp0 and no_partial()
        and tostring(why):find("could not replace", 1, true) ~= nil, tostring(why))
  end)

  -- An install cut short, the way a dead laptop or a kill stops it between
  -- two system calls: os.rename stands in for the last call that happened.
  -- The stamp is written for the incoming file before it is renamed in, so
  -- whichever side of the rename the install stopped on, the next look is
  -- right: the old library does not match it (install again), the new one
  -- does (installed). Without it, a new library with no stamp would count as
  -- one you put there and never be updated again.
  case("an install cut short", function()
    local real_rename = os.rename
    local function cut(after_rename, opts)
      ---@diagnostic disable-next-line: duplicate-set-field
      os.rename = function(a, b)
        if b == LIBF then
          if after_rename then real_rename(a, b) end
          error("cut short", 0)
        end
        return real_rename(a, b)
      end
      local notes, ok, done = capture(function() return Install.run_lib(PACK, opts or {}) end)
      os.rename = real_rename
      -- a killed install leaves its download beside the library; the next one uses its own name
      local left = vim.fn.glob(LIBF .. ".download.*", false, true)
      for _, p in ipairs(left) do os.remove(p) end
      return ok and done == false and noted(notes, vim.log.levels.WARN, "cut short"), #left
    end
    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB })
    local stopped = cut(true)
    chk("an install cut short right after the library's rename leaves it stamped as installed",
        stopped and same_file(LIBF, REAL_LIB) and Install.lib_installed_version(PACK) == VERSION and no_partial(),
        tostring(read_file(LSTAMP)))
    chk("so a later release still replaces it", Install.lib_needs_install(PACK, "9.9.9") == true,
        tostring(select(2, Install.lib_needs_install(PACK, "9.9.9"))))
    lib_reset()
    vim.fn.system({ "cp", FAKE_LIB, LIBF })
    write_lib_stamp(VERSION)   -- this version's library, repaired by :JupynvimInstall (force), cut short
    local before = read_file(LIBF)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local stopped2, left2 = cut(false, { force = true })
    local need, why = Install.lib_needs_install(PACK, VERSION)
    chk("an install cut short right before the rename leaves the old library and a stamp it does not match",
        stopped2 and left2 == 1 and read_file(LIBF) == before and Install.lib_installed_version(PACK) == nil,
        ("%d download left; the stamp says v%s"):format(left2, tostring(Install.lib_installed_version(PACK))))
    chk("so the next first use installs it again", need == true, tostring(why))
    lib_downloads = 0
    capture(function() return Install.run_lib(PACK, {}) end)
    chk("and that install puts this release's library in place",
        lib_downloads == 1 and same_file(LIBF, REAL_LIB) and Install.lib_installed_version(PACK) == VERSION and no_partial(),
        lib_downloads .. " library downloads")
    lib_reset()
  end)

  -- Two Neovims finishing an install at the same moment: the other one's
  -- library lands between this one's look at the file and its stamp's
  -- rename. The stamp is checked against the file after it is written, so
  -- it ends up describing the library that won.
  case("two installs finishing at once", function()
    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB })
    local other = tmp .. "/other-install"
    local real_rename = os.rename
    local lib_in, raced = false, false
    ---@diagnostic disable-next-line: duplicate-set-field
    os.rename = function(a, b)
      if b == LIBF then
        lib_in = true
      elseif b == LSTAMP and lib_in and not raced then
        raced = true
        vim.fn.system({ "cp", REAL_LIB, other })
        vim.uv.fs_utime(other, 1000000000, 1000000000)   -- a file of its own: another mtime
        real_rename(other, LIBF)
      end
      return real_rename(a, b)
    end
    local _, ok, done = capture(function() return Install.run_lib(PACK, {}) end)
    os.rename = real_rename
    local st = vim.uv.fs_stat(LIBF)
    chk("two installs finishing at once leave a stamp that describes the library in place",
        ok and done == true and raced and st and st.mtime.sec == 1000000000
        and Install.lib_installed_version(PACK) == VERSION and no_partial(), tostring(read_file(LSTAMP)))
    lib_reset()
  end)

  -- The probe's own Neovim that never answers (a library whose loading
  -- hangs) is killed when the 10 s wait runs out. That says nothing about
  -- the library, so it is not remembered as one that does not load. The
  -- probe's process is a real one that hangs; only the wait is shortened.
  case("a probe that does not answer in time", function()
    lib_reset()
    local real_system = vim.system
    local waited
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv, opts, cb)
      if type(argv) == "table" and tostring(argv[5]):find("native_probe.lua", 1, true) then
        local obj = real_system({ "sleep", "30" }, opts)
        return { wait = function(_, ms) waited = ms; return obj:wait(300) end }
      end
      return real_system(argv, opts, cb)
    end
    local t0 = vim.uv.hrtime()
    local okp, p = pcall(Install._probe_lib, REAL_LIB, PACK)
    local ms = (vim.uv.hrtime() - t0) / 1e6
    stub_release({ served = served_lc, lib = REAL_LIB })
    local notes, ok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
    vim.system = real_system
    chk("the probe waits 10 s for an answer", waited == 10000, tostring(waited))
    chk(("a probe that does not answer is stopped and says so (%.0f ms)"):format(ms),
        okp and type(p) == "table" and p.err == "no answer within 10s" and p.transient == true and p.version == nil,
        vim.inspect(p))
    chk("so the library is not installed, and not remembered as one that does not load",
        ok and done == false and not exists(LIBF) and no_partial() and lib_bad() == nil,
        tostring(why) .. " / " .. tostring(lib_bad()))
    chk("a probe stopped after 10 s: its reason and notice say it could not be checked here, never that it does not load",
        unchecked(notes, why, "no answer within 10s"), tostring(why) .. " / " .. vim.inspect(notes))
    lib_reset()
  end)

  -- A probe whose Neovim cannot start (vim.v.progpath gone because Neovim
  -- was upgraded under a running session, or no process slot free) says
  -- nothing about the library either: not remembered, so the next try (a
  -- first open, a new session) installs it.
  case("a probe that cannot start", function()
    lib_reset()
    local real_system = vim.system
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv, opts, cb)
      if type(argv) == "table" and tostring(argv[5]):find("native_probe.lua", 1, true) then
        error("ENOENT: no such file or directory (cmd): '" .. tostring(argv[1]) .. "'")
      end
      return real_system(argv, opts, cb)
    end
    local okp, p = pcall(Install._probe_lib, REAL_LIB, PACK)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local notes, ok, done, why = capture(function() return Install.run_lib(PACK, {}) end)
    vim.system = real_system
    chk("a probe that cannot start says so, as a failure that says nothing about the library",
        okp and type(p) == "table" and p.version == nil and p.transient == true
        and tostring(p.err):find("^the probe could not start: ") ~= nil, vim.inspect(p))
    chk("then the library is not installed, and is not remembered: the next try installs it",
        ok and done == false and not exists(LIBF) and no_partial() and lib_bad() == nil
        and Install.lib_needs_install(PACK, VERSION) == true, tostring(why) .. " / " .. tostring(lib_bad()))
    chk("a probe that cannot start: its reason and notice say it could not be checked here, never that it does not load",
        unchecked(notes, why, "the probe could not start: ") and tostring(why):find("ENOENT", 1, true) ~= nil,
        tostring(why) .. " / " .. vim.inspect(notes))
    lib_reset()
  end)

  -- The background install's own Neovim that cannot start: it says so, so
  -- the caller does not wait for a result that never comes.
  case("a background install that cannot start", function()
    local real_system = vim.system
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function() error("EAGAIN: resource temporarily unavailable") end
    local called = false
    local okb, started, why = pcall(Install.run_lib_background, PACK, function() called = true end)
    vim.system = real_system
    vim.wait(50)
    chk("a background install whose Neovim cannot start says it did not start, and why",
        okb and started == false and tostring(why):find("EAGAIN", 1, true) ~= nil and not called,
        vim.inspect({ okb, started, why, called }))
  end)

  -- A loader that already looked for the library in this session and found
  -- it missing (a :checkhealth, a first use) looks again once an install in
  -- this Neovim puts it in place: its advice is :JupynvimInstall, no restart.
  case("a loader that found the library missing", function()
    local prev_native, forgot = package.loaded["jupynvim.native"], 0
    package.loaded["jupynvim.native"] = { _forget_missing = function() forgot = forgot + 1 end }
    lib_reset()
    stub_release({ served = served_lc, lib = REAL_LIB })
    local _, ok1, done1 = capture(function() return Install.run_lib(PACK, {}) end)
    local after_install = forgot
    lib_reset()
    stub_release({ served = served_lc, lib = garbage })
    capture(function() return Install.run_lib(PACK, {}) end)
    local after_refused = forgot - after_install
    -- a cargo build the installer made builds the library too
    lib_reset(); os.remove(final)
    local rel = PACK .. "/core/target/release"
    local cargo = BIN .. "/cargo"
    write_file(cargo, "#!/bin/sh\nmkdir -p '" .. rel .. "/.fingerprint'\n" ..
      "printf '#!/bin/sh\\necho jupynvim-core " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-core'\n" ..
      "chmod +x '" .. rel .. "/jupynvim-core'\ncp '" .. REAL_LIB .. "' '" .. LIBF .. "'\n")
    vim.fn.setfperm(cargo, "rwxr-xr-x")
    stub_release({ served = served_lc, lib = REAL_LIB, fail = true })
    forgot = 0
    local _, cok, cres = capture(function() return Install.run({ path = PACK }) end)
    os.remove(cargo)
    package.loaded["jupynvim.native"] = prev_native
    chk("a library the installer puts in place makes a loader that found it missing look again",
        ok1 and done1 == true and after_install == 1, after_install .. " forget calls")
    chk("one it refuses does not", after_refused == 0, after_refused .. " forget calls")
    chk("and so does a library a cargo build of the installer's made",
        cok and cres == false and same_file(LIBF, REAL_LIB) and forgot == 1, forgot .. " forget calls")
    lib_reset(); os.remove(final)
  end)

  -- A plugin directory nobody may write to (a system package, a Nix store):
  -- the install would fail at the rename in every session, which is never
  -- remembered, so nothing is downloaded or probed there at all.
  case("a plugin directory the installer cannot write", function()
    local ro = tmp .. "/ro-plugin"
    vim.fn.mkdir(ro .. "/core", "p")
    local changed = {}
    local function ro_dir(d) vim.uv.fs_chmod(d, 365); changed[#changed + 1] = d end -- 0555
    local need1, why1, need2, why2
    local okc, errc = pcall(function()
      ro_dir(ro .. "/core")
      need1, why1 = Install.lib_needs_install(ro, VERSION)
      vim.uv.fs_chmod(ro .. "/core", 493) -- 0755
      vim.fn.mkdir(ro .. "/core/target/release", "p")
      ro_dir(ro .. "/core/target/release")
      need2, why2 = Install.lib_needs_install(ro, VERSION)
    end)
    for _, d in ipairs(changed) do vim.uv.fs_chmod(d, 493) end
    chk("a read-only plugin directory gets no library download (no target dir yet)",
        okc and need1 == false and why1 == "the plugin's directory is not writable", tostring(errc) .. " / " .. tostring(why1))
    chk("nor with a read-only core/target/release",
        okc and need2 == false and why2 == "the plugin's directory is not writable", tostring(errc) .. " / " .. tostring(why2))
  end)

  case("a cargo build of your own", function()
    lib_reset()
    vim.fn.mkdir(PACK .. "/core/target/release/.fingerprint", "p")
    fake_binary(final, VERSION)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local need, why = Install.lib_needs_install(PACK, VERSION)
    local _, ok, done = capture(function() return Install.run_lib(PACK, {}) end)
    chk("a cargo build of your own never gets a library download",
        need == false and ok and done == true and lib_downloads == 0 and not exists(LIBF), tostring(why))
    vim.fn.delete(PACK .. "/core/target/release/.fingerprint", "rf")
  end)

  case("a library you put there", function()
    lib_reset()
    vim.fn.system({ "cp", FAKE_LIB, LIBF })
    local before = read_file(LIBF)
    os.remove(final)
    stub_release({ served = served_lc, lib = REAL_LIB })
    local need = Install.lib_needs_install(PACK, VERSION)
    local ok, res = pcall(Install.run, { path = PACK })
    chk("a library with no stamp and no cargo build is left alone",
        need == false and ok and res == true and lib_downloads == 0 and read_file(LIBF) == before,
        ("%s / %d library downloads"):format(tostring(res), lib_downloads))
  end)

  case("a cargo build the installer made", function()
    lib_reset(); os.remove(final)
    local rel = PACK .. "/core/target/release"
    local cargo = BIN .. "/cargo"
    write_file(cargo, "#!/bin/sh\nmkdir -p '" .. rel .. "/.fingerprint'\n" ..
      "printf '#!/bin/sh\\necho jupynvim-core " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-core'\n" ..
      "chmod +x '" .. rel .. "/jupynvim-core'\ncp '" .. REAL_LIB .. "' '" .. LIBF .. "'\n")
    vim.fn.setfperm(cargo, "rwxr-xr-x")
    stub_release({ served = served_lc, lib = REAL_LIB, fail = true })   -- no core prebuilt: cargo builds both
    local ok, res = pcall(Install.run, { path = PACK })
    os.remove(cargo)
    chk("a cargo build the installer made stamps the library it built",
        ok and res == false and same_file(LIBF, REAL_LIB) and Install.lib_installed_version(PACK) == VERSION
        and not Install.is_dev_build(PACK) and Install.lib_needs_install(PACK, VERSION) == false and lib_downloads == 0,
        ("%s / %s"):format(tostring(res), tostring(Install.lib_installed_version(PACK))))
    lib_reset()
  end)

  lib_reset(); os.remove(final)
else
  io.write("  skip the library installs: no core and library prebuilt for this machine\n")
end

-- every download the installer made above limited curl to https and file,
-- and a redirect to https
do
  local bad = {}
  for _, a in ipairs(all_argv) do
    local s = " " .. table.concat(a, " ") .. " "
    if not s:find(" --proto =https,file ", 1, true) or not s:find(" --proto-redir =https ", 1, true) then
      bad[#bad + 1] = s
    end
  end
  chk(("every curl the installer ran limits it to https and file (%d runs)"):format(#all_argv),
      #all_argv > 0 and #bad == 0, table.concat(bad, "\n"))
end

-- ── first use: locate_core ──────────────────────────────────────────────
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local J = require("jupynvim")
vim.notify = function() end
J.setup({ log_level = "warn" })
local RepoInstall = require("jupynvim.backend.install")
local real_root, real_run = J._plugin_root, RepoInstall.run
J._plugin_root = function() return PACK end
STUBS[#STUBS + 1] = RepoInstall
-- The background library install, counted and not started, unless a case
-- puts the real one back.
local real_bg, bg_starts = RepoInstall.run_lib_background, 0
local function bg_stub() bg_starts = bg_starts + 1; return true end
RepoInstall.run_lib_background = bg_stub
local runs = 0
local function install_stub(version)
  RepoInstall.run = function()
    runs = runs + 1
    if version then fake_binary(final, version) end
    return true
  end
end
local function fresh(auto)
  runs = 0
  J.config.auto_install = auto
  if J._reset_install_tried then J._reset_install_tried() end
end

os.remove(final)
fresh(true); install_stub(VERSION)
local lok, bin = pcall(J._locate_core)
chk("a missing binary is installed on first use", lok and runs == 1 and bin == final,
    ("ok=%s runs=%d bin=%s"):format(tostring(lok), runs, tostring(bin)))

fake_binary(final, "0.0.1")
fresh(true); install_stub(VERSION)
pcall(J._locate_core)
chk("a binary older than the plugin is replaced", runs == 1)
fake_binary(final, "0.0.1")
install_stub(nil)
pcall(J._locate_core)
chk("and tried once per session, not on every spawn", runs == 1, runs .. " installs")

fake_binary(final, "0.0.1")
vim.fn.mkdir(PACK .. "/core/target/release/.fingerprint", "p")
fresh(true); install_stub(VERSION)
local dok, dbin = pcall(J._locate_core)
chk("a cargo build of your own is never downloaded over", runs == 0 and dok and dbin == final)
vim.fn.delete(PACK .. "/core/target/release/.fingerprint", "rf")

-- a binary on PATH must match too; a stale one is only the fallback
os.remove(final)
fake_binary(BIN .. "/jupynvim-core", "0.0.1")
fresh(true); install_stub(VERSION)
local pok, pbin = pcall(J._locate_core)
chk("a stale jupynvim-core on PATH does not shadow the install", runs == 1 and pbin == final,
    ("runs=%d bin=%s"):format(runs, tostring(pbin)))
os.remove(final)
fresh(false); install_stub(VERSION)
pok, pbin = pcall(J._locate_core)
chk("with auto_install off it is still used, as the fallback", pok and pbin == "jupynvim-core" and runs == 0,
    tostring(pbin))
fake_binary(BIN .. "/jupynvim-core", VERSION)
fresh(true); install_stub(VERSION)
pok, pbin = pcall(J._locate_core)
chk("a matching one on PATH is used as it is", pok and pbin == "jupynvim-core" and runs == 0)
os.remove(BIN .. "/jupynvim-core")

-- a local binary that is there but does not run is not "not installed", and
-- is not spawned either: it only traded the message for a backend that died
broken_binary(final)
fresh(false); install_stub(VERSION)
local bok, berr = pcall(J._locate_core)
chk("a binary that does not run is reported as such", not bok
    and tostring(berr):find("does not run here", 1, true) ~= nil, tostring(berr))
-- a matching one on PATH is used instead
fake_binary(BIN .. "/jupynvim-core", VERSION)
fresh(false); install_stub(VERSION)
bok, berr = pcall(J._locate_core)
chk("a matching one on PATH wins over a local one that does not run",
    bok and berr == "jupynvim-core", tostring(berr))
os.remove(BIN .. "/jupynvim-core")
-- a build of your own that does not run gets the rebuild hint
vim.fn.mkdir(PACK .. "/core/target/release/.fingerprint", "p")
local notes = {}
local real_notify = vim.notify
vim.notify = function(m) notes[#notes + 1] = tostring(m) end
local Log = require("jupynvim.log")
local log0 = #(read_file(Log.path()) or "")
fresh(true); install_stub(VERSION)
bok, berr = pcall(J._locate_core)
vim.notify = real_notify
-- one line that fits says so (a first open's notice), and the whole line,
-- with the way to rebuild it, is in the log
local blog = (read_file(Log.path()) or ""):sub(log0 + 1)
chk("a build of your own that does not run says so, and is not downloaded over",
    bok and berr == final and runs == 0 and #notes == 1 and notes[1]:find("does not run", 1, true) ~= nil
    and notes[1]:find("rebuild", 1, true) ~= nil and vim.fn.strdisplaywidth(notes[1]) <= vim.v.echospace
    and blog:find(final .. " does not run here (", 1, true) ~= nil and blog:find("cargo build --release", 1, true) ~= nil,
    table.concat(notes, " | ") .. " log: " .. blog:sub(-300))
vim.fn.delete(PACK .. "/core/target/release/.fingerprint", "rf")

os.remove(final)
fresh(false); install_stub(VERSION)
local nok, nerr = pcall(J._locate_core)
chk("auto_install = false downloads nothing", runs == 0)
chk("and the error says what to run", not nok and tostring(nerr):find(":JupynvimInstall", 1, true) ~= nil,
    tostring(nerr))

-- opening a notebook with no backend reports it instead of throwing
notes = {}
vim.notify = function(m, lvl) notes[#notes + 1] = { tostring(m), lvl } end
local nb = tmp .. "/x.ipynb"
io.open(nb, "w"):write('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}')
local ook = pcall(J.open, nb)
local said = false
for _, n in ipairs(notes) do
  if n[1]:find(":JupynvimInstall", 1, true) and n[2] == vim.log.levels.ERROR then said = true end
end
chk("opening a notebook without a backend is a readable error, not a stack trace", ook and said)

chk(":JupynvimInstall exists", vim.fn.exists(":JupynvimInstall") == 2)

-- ── :JupynvimInstall stopped by a Ctrl-C ────────────────────────────────
-- A Ctrl-C while :JupynvimInstall downloads (curl's exit -2, what the
-- download's wait leaves for it) is the user stopping the install, not a
-- download that failed: no cargo build starts (minutes of a frozen editor,
-- the very wait the user stopped), the library is not fetched after the
-- core, and the command says the download was interrupted. A Ctrl-C during
-- the library's download, once the core is in, leaves the core and says
-- the library's download was interrupted. Through the command itself, with
-- the real installer behind it, an old core in place and a stand-in cargo
-- first on PATH that notes any call.
if target and HOST_LT then
  case(":JupynvimInstall stopped by a Ctrl-C", function()
    local CA, LA = "jupynvim-core-" .. target, RepoInstall._lib_asset(HOST_LT)
    local served = tmp .. "/served-ctrlc"
    fake_binary(served, VERSION)
    local CARGO, CARGO_LOG = BIN .. "/cargo", tmp .. "/ctrlc-cargo.log"
    write_file(CARGO, "#!/bin/sh\necho \"cargo $*\" >> '" .. CARGO_LOG .. "'\nexit 101\n")
    vim.fn.setfperm(CARGO, "rwxr-xr-x")
    local OLD = tmp .. "/ctrlc-old-core"
    fake_binary(OLD, "0.0.1")
    local saved_run = RepoInstall.run
    RepoInstall.run = real_run
    -- one :JupynvimInstall with the old core in place and a Ctrl-C at the
    -- download of `at` (an asset or a .sig): its notices
    local function install(at)
      os.remove(CARGO_LOG); os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
      vim.fn.system({ "cp", OLD, final })
      stub_release({ served = served, lib = REAL_LIB })
      local stub = RepoInstall._curl
      RepoInstall._curl = function(args)
        if args[#args]:sub(-#at - 1) == "/" .. at then
          -- what curl got of the file before the key, left as curl leaves it
          for i, a in ipairs(args) do if a == "-o" then write_file(args[i + 1], "partial") end end
          return "", false, -2, true
        end
        return stub(args)
      end
      downloads, lib_downloads, sig_downloads, all_urls = 0, 0, 0, {}
      local notes = capture(function() vim.cmd("JupynvimInstall") end)
      RepoInstall._curl = stub
      return notes
    end
    local function stopped(what)
      return ("jupynvim: the prebuilt jupynvim-core of %s was not installed (the download of %s was interrupted);"
        .. " the install stopped there."):format(TAG, what)
    end
    local function said(notes, needle)
      for _, n in ipairs(notes) do if n[1]:find(needle, 1, true) then return n[1] end end
    end
    local okc, errc = pcall(function()
      for _, c in ipairs({ { CA, "the core's download", {} },
          { CA .. ".sig", "the core's signature's download", { ("jupynvim: the download of %s.sig from %s was interrupted."
            .. " Refusing %s."):format(CA, TAG, CA) } } }) do
        local at, label = c[1], ":JupynvimInstall, a Ctrl-C during " .. c[2]
        local notes = install(at)
        local errors = at_level(notes, vim.log.levels.ERROR)
        local want = vim.list_extend(vim.deepcopy(c[3]), { stopped(at) })
        chk(label .. ": no cargo build starts", read_file(CARGO_LOG) == nil
            and not said(notes, "building from source"), tostring(read_file(CARGO_LOG)) .. " / " .. vim.inspect(notes))
        chk(label .. ": the command says the download was interrupted and the install stopped: "
            .. want[#want], vim.deep_equal(errors, want), vim.inspect(notes))
        chk(label .. ": no notice says the download failed or names curl's exit",
            not said(notes, "download failed") and not said(notes, "curl exit"), vim.inspect(notes))
        chk(label .. ": the library is not fetched after it", lib_downloads == 0 and not exists(LIBF)
            and not vim.tbl_contains(all_urls, NO_RELEASE .. "/" .. TAG .. "/" .. LA),
            ("%d library downloads / %s"):format(lib_downloads, table.concat(all_urls, " ")))
        chk(label .. ": the old core stays, nothing is left beside it, and nothing is remembered",
            same_file(final, OLD) and #vim.fn.glob(final .. ".download*", false, true) == 0
              and RepoInstall.known_bad(TAG, target) == nil,
            tostring(RepoInstall.known_bad(TAG, target)))
      end
      local label = ":JupynvimInstall, a Ctrl-C during the library's download"
      local notes = install(LA)
      local warn = ("jupynvim: libjupynvim not installed (the download of %s was interrupted); the editor works"
        .. " without it, with PNG images only"):format(LA)
      chk(label .. ": the core is installed, with no cargo build", same_file(final, served) and read_file(CARGO_LOG) == nil,
          tostring(read_file(CARGO_LOG)))
      chk(label .. ": the WARN says the library's download was interrupted: " .. warn,
          noted(notes, vim.log.levels.WARN, warn) and #at_level(notes, vim.log.levels.ERROR) == 0, vim.inspect(notes))
      chk(label .. ": no notice says the download failed or names curl's exit",
          not said(notes, "download failed") and not said(notes, "curl exit"), vim.inspect(notes))
      chk(label .. ": no library, nothing left beside it, and nothing remembered",
          not exists(LIBF) and #vim.fn.glob(LIBF .. ".download*", false, true) == 0
            and RepoInstall.known_bad(TAG, "lib-" .. HOST_LT.target, PACK) == nil,
          tostring(RepoInstall.known_bad(TAG, "lib-" .. HOST_LT.target, PACK)))
    end)
    RepoInstall.run = saved_run
    os.remove(CARGO); os.remove(final); os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
    os.remove(PACK .. "/core/target/release/.jupynvim-installed")
    assert(okc, errc)
  end)
end

-- ── a first open says one line ──────────────────────────────────────────
-- What locate_core says at a notebook's first open (often the first after
-- an install or an update), and what the open says of what it raised: each
-- line one that fits the message line, the cause first, with no hit-enter
-- prompt, and the whole line in :messages (right before it) and in lua.log.
-- A path makes every one of these lines longer than any message line, and
-- before, each stopped the open at a hit-enter prompt. A headless Neovim
-- has no such prompt, so the open runs in a Neovim of its own with a UI
-- attached (nvim --embed, spoken to here in msgpack-rpc) at 80 and 50
-- columns, its mode read every few ms while it opens. The plugin root is a
-- dir of the case's own, Install.run a stand-in that fails as a download
-- that could not be checked does, the kernel start a stand-in; a stale
-- core is a script that says 0.0.1 and runs the real backend.
--
-- The install that open runs says its own notes the same way (the real
-- Install.run, no stand-in): a release on disk (file://) of a copy of the
-- real backend signed by the test's release key, then that release
-- tampered with, with no signature, with nothing published, a plugin whose
-- keys list no key, and a base that is not https or file. Each note is one
-- line that fits, the whole line in :messages right before it and in
-- lua.log; only the good release installs, byte for byte, and the open
-- then reaches the kernel start. What a refusal says on the message line
-- is the first of Install._refused_forms that fits.
do
  local REALCORE = REPO .. "/core/target/release/jupynvim-core"
  chk("a first open: the real backend is built, for the cases that open with a stale core",
      vim.fn.executable(REALCORE) == 1, REALCORE)
  local RUNERR = ("jupynvim: could not install the prebuilt jupynvim-core of v%s (signature: cannot be checked"
    .. " here, keys/allowed_signers lists no release key). Run :JupynvimInstall to build it with cargo,"
    .. " or set core_path."):format(VERSION)
  local FO = tmp .. "/first-open"
  vim.fn.mkdir(FO, "p")
  local NB = FO .. "/n.ipynb"
  write_file(NB, '{"cells":[{"cell_type":"code","execution_count":null,"id":"a","metadata":{},"outputs":[],'
    .. '"source":["1+1"]}],"metadata":{"language_info":{"name":"python"}},"nbformat":4,"nbformat_minor":5}')
  -- open(name, cols, auto, core, real): the first open in a Neovim of its
  -- own; core is nil (none), "stale", "broken", "dev-stale" or "dev-broken".
  -- With real ({ base, keys, ch, kernel }) the open runs the real
  -- Install.run against real.base, the plugin's keys/allowed_signers is
  -- real.keys, 'cmdheight' is real.ch (1 unless given), and with
  -- real.kernel the open ends when the kernel start (a stand-in) is reached.
  -- With real.ctrlc, curl is a stand-in that writes a part of the file it
  -- is asked for (-o), then its pid, and waits, and a Ctrl-C is typed once
  -- it runs: the user stopping the download (r.curl is its pid,
  -- r.curl_alive whether it still ran after the open)
  local function open(name, cols, auto, core, real)
    local root = ("%s/%s-%d"):format(FO, name, cols)
    vim.fn.mkdir(root .. "/core/target/release", "p")
    vim.fn.system({ "cp", REPO .. "/core/Cargo.toml", root .. "/core/Cargo.toml" })
    if real then write_file(root .. "/keys/allowed_signers", real.keys) end
    local bin = root .. "/core/target/release/jupynvim-core"
    if core == "stale" or core == "dev-stale" then
      write_file(bin, ('#!/bin/sh\n[ "$1" = "--version" ] && { echo "jupynvim-core 0.0.1"; exit 0; }\nexec %s "$@"\n')
        :format(vim.fn.shellescape(REALCORE)))
      vim.fn.setfperm(bin, "rwxr-xr-x")
    elseif core == "dev-broken" or core == "broken" then
      broken_binary(bin)
    end
    if core and core:find("^dev") then vim.fn.mkdir(root .. "/core/target/release/.fingerprint", "p") end
    local logdir = root .. "-log"
    vim.fn.mkdir(logdir, "p")
    local init = root .. "-init.lua"
    write_file(init, table.concat({
      ("vim.opt.runtimepath:prepend(%q)"):format(REPO),
      "vim.o.swapfile = false",
      ("vim.o.cmdheight = %d"):format(real and real.ch or 1),
      "local J = require('jupynvim')",
      ("J.setup({ auto_install = %s, auto_venv = false, log_level = 'info' })"):format(tostring(auto)),
      ("J._plugin_root = function() return %q end"):format(root),
      "J.start_kernel = function() _G.__kernel = true end",
      "local I = require('jupynvim.backend.install')",
      "_G.__runs = 0",
      real and "" or ("I.run = function() _G.__runs = _G.__runs + 1; error(%q, 0) end"):format(RUNERR),
      "I.run_lib_background = function() return true end",
      ("_G.__open = function() pcall(vim.cmd.edit, %q); _G.__done = true end"):format(NB),
    }, "\n") .. "\n")
    local results, msgid, unpacker = {}, 0, vim.mpack.Unpacker()
    -- its own lua.log (stdpath("cache")), state and data, under this case
    local env = { JUPYNVIM_LOG_DIR = logdir, XDG_CACHE_HOME = logdir .. "/cache", XDG_STATE_HOME = logdir .. "/state",
                  XDG_DATA_HOME = logdir .. "/data", PATH = "/usr/bin:/bin" }
    if real then env.JUPYNVIM_RELEASE_BASE = real.base end
    local curl_pid
    if real and real.ctrlc then
      local sb = root .. "-bin"
      curl_pid = root .. "-curl.pid"
      os.remove(curl_pid)
      write_file(sb .. "/curl", ("#!/bin/sh\nwhile [ $# -gt 1 ]; do [ \"$1\" = -o ] && printf partial > \"$2\"; shift; done\n"
        .. "echo $$ > %s.tmp && /bin/mv %s.tmp %s\nexec /bin/sleep 20\n"):format(
        vim.fn.shellescape(curl_pid), vim.fn.shellescape(curl_pid), vim.fn.shellescape(curl_pid)))
      vim.fn.setfperm(sb .. "/curl", "rwxr-xr-x")
      env.PATH = sb .. ":" .. env.PATH
    end
    local ended =("return _G.__done == true%s"):format(real and real.kernel and " and _G.__kernel == true" or "")
    local job = vim.system({ vim.v.progpath, "--embed", "-n", "-i", "NONE", "-u", init }, {
      stdin = true,
      env = env,
      stdout = function(_, data)
        local pos = 1
        while data and pos <= #data do
          local obj, np = unpacker(data, pos)
          pos = np
          if obj == nil then break end
          if type(obj) == "table" and obj[1] == 1 then results[obj[2]] = { err = obj[3], res = obj[4] } end
        end
      end,
    })
    local function send(kind, method, params)
      msgid = msgid + 1
      job:write(vim.mpack.encode(kind == 0 and { 0, msgid, method, params } or { 2, method, params }))
      return msgid
    end
    local function req(method, ...)
      local id = send(0, method, { ... })
      vim.wait(10000, function() return results[id] ~= nil end, 2)
      local r = results[id]
      results[id] = nil
      return r and r.res, r and (r.err ~= vim.NIL and r.err or nil) or "no answer"
    end
    local r = { modes = {}, prompts = 0, passing = 0 }
    -- prompt(): the mode read (a fast request, answered at a prompt too);
    -- a hit-enter prompt waits for a key: the mode is still r 300 ms
    -- later. 'messagesopt' wait:0 passes through that mode for no time
    -- at all (the whole line's echo), which a read can meet under load.
    -- A prompt is counted and answered with <CR>. True and the mode when
    -- there was one, else false and the last mode read.
    local function prompt()
      local m = req("nvim_get_mode") or {}
      if m.mode then r.modes[m.mode] = true end
      if not (m.mode and m.mode:sub(1, 1) == "r") then return false, m end
      vim.wait(300, function() return false end, 300)
      local m2 = req("nvim_get_mode") or {}
      if not (m2.mode and m2.mode:sub(1, 1) == "r") then
        r.passing = r.passing + 1
        return false, m2
      end
      r.prompts = r.prompts + 1
      req("nvim_input", "<CR>")
      return true, m2
    end
    -- read(method, ...): the answer of a request a prompt holds back (any
    -- but a fast one). A prompt that comes while it waits, from a notice
    -- said after the open returned (a backend's exit), is counted and
    -- answered, so the read still gets its answer.
    local function read(method, ...)
      local id = send(0, method, { ... })
      local t1 = vim.uv.hrtime()
      while results[id] == nil and (vim.uv.hrtime() - t1) / 1e6 < 10000 do
        if not vim.wait(250, function() return results[id] ~= nil end, 2) then prompt() end
      end
      local a = results[id]
      results[id] = nil
      return a and a.res
    end
    req("nvim_ui_attach", cols, 24, { ext_linegrid = true })
    vim.wait(10000, function() return req("nvim_exec_lua", "return _G.__open ~= nil", {}) == true end, 20)
    send(2, "nvim_exec_lua", { "_G.__open()", {} })
    if curl_pid then
      vim.wait(20000, function() return exists(curl_pid) end, 20)
      r.curl = tonumber(vim.trim(read_file(curl_pid) or ""))
      -- nvim_input is a fast request: it lands while the download waits
      if r.curl then send(2, "nvim_input", { "<C-c>" }) end
    end
    local t0 = vim.uv.hrtime()
    while (vim.uv.hrtime() - t0) / 1e9 < 30 do
      local was, m = prompt()
      if not was and m.blocking == false and read("nvim_exec_lua", ended, {}) == true then break end
      vim.wait(5, function() return false end, 5)
    end
    r.done = read("nvim_exec_lua", "return _G.__done == true", {}) == true
    r.kernel = read("nvim_exec_lua", "return _G.__kernel == true", {}) == true
    r.messages = (read("nvim_exec2", "messages", { output = true }) or {}).output or ""
    r.room = read("nvim_eval", "v:echospace")
    r.runs = read("nvim_exec_lua", "return _G.__runs", {})
    r.log = read_file(read("nvim_exec_lua", "return require('jupynvim.log').path()", {}) or "") or ""
    r.root, r.bin = root, bin
    if r.curl then
      r.curl_alive = vim.uv.kill(r.curl, 0) == 0
      if r.curl_alive then vim.uv.kill(r.curl, 9) end
    end
    send(2, "nvim_command", { "qa!" })
    local exited = pcall(function() return job:wait(5000) end)
    if not exited then pcall(function() job:kill(9) end) end
    return r
  end
  -- the line of :messages right after the whole line, or nil
  local function after(r, line)
    local ls = vim.split(r.messages, "\n")
    for i, l in ipairs(ls) do
      if l == line then return ls[i + 1] end
    end
  end
  local function first_fits(forms, room)
    for _, f in ipairs(forms) do
      if vim.fn.strdisplaywidth(f) <= room then return f end
    end
    return forms[#forms]
  end
  -- said(r, tag, line, forms): the whole line in :messages, then the first
  -- form that fits, which fits; the line in lua.log
  local function said(r, tag, line, forms)
    local shown = after(r, line)
    local want = first_fits(forms, tonumber(r.room) or 0)
    chk(("%s: :messages has the whole line, then the first form that fits (%s cells): %s"):format(tag,
        tostring(r.room), want), shown == want and vim.fn.strdisplaywidth(want) <= (tonumber(r.room) or 0),
        ("shown=%s messages=%s"):format(tostring(shown), r.messages:sub(-600)))
    chk(tag .. ": lua.log has the whole line", r.log:find(line, 1, true) ~= nil, r.log:sub(-400))
  end
  local function no_prompt(r, tag)
    if r.passing > 0 then io.write(("  note %s: the mode read r %d time(s) that did not stay\n"):format(tag, r.passing)) end
    chk(tag .. ": the open ends with no hit-enter prompt (the mode is never r)", r.done and r.prompts == 0,
        ("done=%s prompts=%d (and %d reads of r that did not stay) modes=%s messages=%s"):format(tostring(r.done),
          r.prompts, r.passing, vim.inspect(vim.tbl_keys(r.modes)), r.messages:gsub("\n", " | "):sub(-700)))
  end
  -- The stand-in's error starts with "jupynvim: " and ends a sentence: the
  -- install-failed WARN says it as it is, then " Using <path> as it is."
  local INSTALL_FAILED = RUNERR
  for _, cols in ipairs({ 80, 50 }) do
    local at = (" at %d columns"):format(cols)
    -- no core, auto_install on: the fetching INFO, then what the open
    -- raised (the install failed and there is no core to fall back on)
    local r = open("none", cols, true, nil)
    local tag = "a first open with no core" .. at
    no_prompt(r, tag)
    chk(tag .. ": the install was tried once", r.runs == 1, tostring(r.runs))
    said(r, tag .. ", the fetching INFO", ("jupynvim: jupynvim-core is not installed at %s, fetching the matching"
      .. " release..."):format(r.bin), { ("jupynvim: fetching jupynvim-core v%s ..."):format(VERSION),
      "jupynvim: fetching jupynvim-core ..." })
    said(r, tag .. ", the install's error as the open says it", RUNERR,
      { "jupynvim: jupynvim-core install failed; :JupynvimInstall", "jupynvim: install failed; :JupynvimInstall",
        "jupynvim: core install failed" })
    -- a stale core, auto_install on: the fetching INFO, then the WARN that
    -- the install failed and the stale core is used
    r = open("stale", cols, true, "stale")
    tag = "a first open with a stale core" .. at
    no_prompt(r, tag)
    said(r, tag .. ", the fetching INFO", ("jupynvim: jupynvim-core is v0.0.1 but the plugin is v%s, fetching the"
      .. " matching release..."):format(VERSION), { ("jupynvim: fetching jupynvim-core v%s ..."):format(VERSION),
      "jupynvim: fetching jupynvim-core ..." })
    said(r, tag .. ", the install-failed WARN", INSTALL_FAILED .. " Using " .. r.bin .. " as it is.",
      { "jupynvim: install failed; old jupynvim-core in use", "jupynvim: install failed; old core" })
    -- auto_install off: no core is what the open raised; a stale core is
    -- the fallback WARN
    r = open("off-none", cols, false, nil)
    tag = "a first open with auto_install off and no core" .. at
    no_prompt(r, tag)
    chk(tag .. ": nothing was installed", r.runs == 0, tostring(r.runs))
    said(r, tag .. ", the error as the open says it", ("jupynvim: jupynvim-core is not installed at %s. Run"
      .. " :JupynvimInstall or set core_path, and see :checkhealth jupynvim."):format(r.bin),
      { "jupynvim: no jupynvim-core; run :JupynvimInstall", "jupynvim: no jupynvim-core; :JupynvimInstall",
        "jupynvim: no core; :JupynvimInstall" })
    r = open("off-broken", cols, false, "broken")
    tag = "a first open with auto_install off and a core that does not run" .. at
    no_prompt(r, tag)
    said(r, tag .. ", the error as the open says it", ("jupynvim: jupynvim-core at %s does not run here (version"
      .. " 'GLIBC_2.39' not found). Run :JupynvimInstall or set core_path, and see :checkhealth jupynvim."):format(r.bin),
      { "jupynvim: jupynvim-core does not run; :JupynvimInstall", "jupynvim: core does not run; :JupynvimInstall",
        "jupynvim: bad core; :JupynvimInstall" })
    r = open("off-stale", cols, false, "stale")
    tag = "a first open with auto_install off and a stale core" .. at
    no_prompt(r, tag)
    said(r, tag .. ", the fallback WARN", ("jupynvim: jupynvim-core is v0.0.1 but the plugin is v%s. Run"
      .. " :JupynvimInstall."):format(VERSION),
      { "jupynvim: old jupynvim-core; :JupynvimInstall", "jupynvim: old core; :JupynvimInstall" })
    -- a cargo build of your own: never downloaded over, only the hint
    r = open("dev-stale", cols, true, "dev-stale")
    tag = "a first open with a stale build of your own" .. at
    no_prompt(r, tag)
    chk(tag .. ": nothing was installed", r.runs == 0, tostring(r.runs))
    said(r, tag .. ", the rebuild WARN", ("jupynvim: jupynvim-core is v0.0.1 but the plugin is v%s. Rebuild it with"
      .. " cargo build --release."):format(VERSION),
      { "jupynvim: jupynvim-core v0.0.1; rebuild it", "jupynvim: core v0.0.1; rebuild it",
        "jupynvim: rebuild jupynvim-core" })
    r = open("dev-broken", cols, true, "dev-broken")
    tag = "a first open with a build of your own that does not run" .. at
    chk(tag .. ": nothing was installed", r.runs == 0, tostring(r.runs))
    said(r, tag .. ", the rebuild WARN", ("jupynvim: jupynvim-core at %s does not run here (version 'GLIBC_2.39'"
      .. " not found). Rebuild it with cargo build --release."):format(r.bin),
      { "jupynvim: jupynvim-core does not run; rebuild it", "jupynvim: core does not run; rebuild it",
        "jupynvim: broken core; rebuild it" })
    -- (the open then fails, as a backend that cannot start makes it, and
    -- says so in lines of its own: not locate_core's)
  end

  -- What a refused download says on the message line, by its kind: the
  -- first form that fits is whole (never cut), names the asset (or the
  -- core), and has what was wrong whenever a form with it fits.
  local RF = RepoInstall._refused_forms
  chk("a refused download's forms: Install._refused_forms is there", type(RF) == "function", type(RF))
  if type(RF) == "function" then
    local fit = J._first_fit or function(forms) return first_fits(forms, vim.v.echospace) end
    local WHAT = { bad = "bad signature", missing = "no signature", network = "could not be checked",
      ["local"] = "could not store it", interrupted = "interrupted", unchecked = "not checked here",
      ["some other kind"] = "bad signature" }
    local LIBA = RepoInstall._lib_asset(HOST_LT or LIB_ALL[1])
    local cols0 = vim.o.columns
    for _, cols in ipairs({ 80, 50 }) do
      vim.o.columns = cols
      for _, asset in ipairs({ "jupynvim-core-" .. (target or "x86_64-unknown-linux-musl"), LIBA }) do
        local lib = asset:find("^libjupynvim") ~= nil
        for _, kind in ipairs({ "bad", "missing", "network", "local", "interrupted", "unchecked", "some other kind" }) do
          local what = WHAT[kind]
          local want = lib and { "jupynvim: libjupynvim download refused: " .. what, "jupynvim: libjupynvim download refused" }
            or { "jupynvim: jupynvim-core download refused: " .. what, "jupynvim: core download refused: " .. what,
                 "jupynvim: core refused: " .. what, "jupynvim: core download refused" }
          local forms = RF(asset, kind)
          local pick = type(forms) == "table" and fit(forms) or nil
          local room, with = vim.v.echospace, false
          local seen, twice = {}, false
          for _, f in ipairs(type(forms) == "table" and forms or {}) do
            if seen[f] then twice = true end
            seen[f] = true
            if f:find(what, 1, true) and vim.fn.strdisplaywidth(f) <= room then with = true end
          end
          chk(("a refused download's forms: %s, kind %s, at %d columns (%d cells): %s"):format(lib and "the library" or "the core",
              kind, cols, room, tostring(pick)),
              vim.deep_equal(forms, want) and not twice and type(pick) == "string" and vim.tbl_contains(forms, pick)
                and vim.fn.strdisplaywidth(pick) <= room and (not with or pick:find(what, 1, true) ~= nil)
                and pick:find(lib and "libjupynvim" or "core", 1, true) ~= nil,
              vim.inspect(forms))
        end
      end
    end
    vim.o.columns = cols0
  end

  -- The install a first open runs, for real: what each note says (see the
  -- head of this section), at 80 and 50 columns and, for the good and the
  -- tampered release, at 80 with 'cmdheight' 0.
  if not target then
    io.write("   a first open's install: no core prebuilt is made for " .. vim.uv.os_uname().sysname .. "\n")
  else
    local CA = "jupynvim-core-" .. target
    -- rel(name): the base of the release FO/rel-NAME and where its core goes
    local function rel(name)
      vim.fn.mkdir(("%s/rel-%s/%s"):format(FO, name, TAG), "p")
      return "file://" .. FO .. "/rel-" .. name, ("%s/rel-%s/%s/%s"):format(FO, name, TAG, CA)
    end
    local GOOD_BASE, GOOD_CORE = rel("good")
    vim.fn.system({ "cp", REALCORE, GOOD_CORE })
    write_file(GOOD_CORE .. ".sig", sign(GOOD_CORE))
    local BAD_BASE, BAD_CORE = rel("tampered")
    vim.fn.system({ "cp", REALCORE, BAD_CORE })
    write_file(BAD_CORE .. ".sig", sign(BAD_CORE))
    local from = #changed
    change(BAD_CORE)
    changed_pass("a first open's install: the tampered core it serves", from)
    local NOSIG_BASE, NOSIG_CORE = rel("nosig")
    vim.fn.system({ "cp", REALCORE, NOSIG_CORE })
    local OFF_BASE = rel("offline")   -- the tag's dir with nothing in it
    local DOWNLOADING = ("jupynvim: downloading prebuilt binary %s (%s)..."):format(TAG, target)
    local D_FORMS = { ("jupynvim: downloading jupynvim-core %s ..."):format(TAG), "jupynvim: downloading jupynvim-core ...",
      "jupynvim: downloading core ..." }
    local function refused(what)
      return { "jupynvim: jupynvim-core download refused: " .. what, "jupynvim: core download refused: " .. what,
        "jupynvim: core refused: " .. what, "jupynvim: core download refused" }
    end
    local RAISE = { prefix = ("jupynvim: could not install the prebuilt jupynvim-core of %s (%s: "):format(TAG, target),
      suffix = "). Run :JupynvimInstall to build it with cargo, or set core_path.",
      forms = { "jupynvim: jupynvim-core install failed; :JupynvimInstall", "jupynvim: install failed; :JupynvimInstall",
        "jupynvim: core install failed" } }
    local WHY = { tampered = CA .. " from " .. TAG .. " failed its signature check (",
      nosig = TAG .. " publishes no signature for " .. CA, nokey = "cannot be checked here, keys/allowed_signers lists no release key",
      badbase = "JUPYNVIM_RELEASE_BASE must start with https:// or file://", offline = "download failed (curl: " }
    -- the notes of the open of release NAME, in order: { what, line or
    -- prefix, suffix and has, forms (longest first) }
    local function notes_for(name, r)
      local n = { { what = "the fetching INFO", forms = { ("jupynvim: fetching jupynvim-core v%s ..."):format(VERSION),
        "jupynvim: fetching jupynvim-core ..." },
        line = ("jupynvim: jupynvim-core is not installed at %s, fetching the matching release..."):format(r.bin) } }
      local function add(t) n[#n + 1] = t end
      if name ~= "nokey" and name ~= "badbase" then add({ what = "the downloading INFO", line = DOWNLOADING, forms = D_FORMS }) end
      if name == "good" then
        add({ what = "the verified INFO", line = "jupynvim: signature verified", forms = {} })
        add({ what = "the installed INFO", line = ("jupynvim: prebuilt %s installed"):format(target),
          forms = { "jupynvim: jupynvim-core installed" } })
        return n
      elseif name == "tampered" then
        add({ what = "the refusal", prefix = ("jupynvim: %s from %s failed its signature check ("):format(CA, TAG),
          suffix = "). Refusing it.", forms = refused("bad signature") })
      elseif name == "nosig" then
        add({ what = "the refusal", line = ("jupynvim: %s publishes no signature for %s. Refusing it."):format(TAG, CA),
          forms = refused("no signature") })
      elseif name == "nokey" then
        add({ what = "the refusal", line = ("jupynvim: release downloads cannot be checked here (keys/allowed_signers lists"
          .. " no release key). Refusing %s from %s."):format(CA, TAG), forms = refused("not checked here") })
      elseif name == "badbase" then
        add({ what = "the refused base", line = "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file:// (it is"
          .. " http://example.invalid); nothing was downloaded", forms = { "jupynvim: JUPYNVIM_RELEASE_BASE must start with"
          .. " https:// or file://", "jupynvim: bad JUPYNVIM_RELEASE_BASE" } })
      end
      add({ what = "the install's error as the open says it", prefix = RAISE.prefix, suffix = RAISE.suffix, has = WHY[name],
        forms = RAISE.forms })
      return n
    end
    -- says(r, tag, notes): each note's whole line once in :messages, in
    -- order, followed by the first of its forms that fits where the line
    -- itself does not (each once), nothing of ours after the last; each
    -- whole line in lua.log
    local function says(r, tag, notes)
      local ls = vim.split(r.messages, "\n", { trimempty = true })
      local room = tonumber(r.room) or 0
      local ours = 0
      for i, l in ipairs(ls) do if starts(l, "jupynvim: ") then ours = i end end
      local at = 0
      for _, n in ipairs(notes) do
        local function is(l)
          if n.line then return l == n.line end
          return starts(l, n.prefix) and l:sub(-#n.suffix) == n.suffix and (not n.has or l:find(n.has, 1, true) ~= nil)
        end
        local idx, count = nil, 0
        for i, l in ipairs(ls) do
          if is(l) then
            count = count + 1
            if not idx and i > at then idx = i end
          end
        end
        local whole = idx and ls[idx] or n.line or n.prefix
        local want = vim.fn.strdisplaywidth(whole) <= room and whole or first_fits(#n.forms > 0 and n.forms or { whole }, room)
        local forms_seen = 0
        for _, l in ipairs(ls) do if l == want then forms_seen = forms_seen + 1 end end
        local ok = idx ~= nil and count == 1 and vim.fn.strdisplaywidth(want) <= room
          and (want == whole or (ls[idx + 1] == want and forms_seen == 1))
        chk(("%s, %s: :messages has its whole line once, in order, then the first form that fits (%s cells): %s"):format(tag,
            n.what, tostring(r.room), want), ok,
            ("at=%s count=%d next=%s messages=%s"):format(tostring(idx), count, tostring(idx and ls[idx + 1]),
              table.concat(ls, " | "):sub(-900)))
        chk(("%s, %s: lua.log has the whole line"):format(tag, n.what), idx ~= nil and r.log:find(whole, 1, true) ~= nil,
            r.log:sub(-500))
        if idx then at = (want ~= whole and ls[idx + 1] == want) and idx + 1 or idx end
      end
      chk(tag .. ": nothing of ours is said after the last note", at > 0 and at == ours,
          ("last note at %d, last line of ours at %d: %s"):format(at, ours, tostring(ls[ours])))
    end
    local RUNS = {
      { "good", GOOD_BASE, ALLOWED_TEXT }, { "tampered", BAD_BASE, ALLOWED_TEXT }, { "nosig", NOSIG_BASE, ALLOWED_TEXT },
      { "nokey", GOOD_BASE, ALLOWED_HEADER }, { "badbase", "http://example.invalid", ALLOWED_TEXT },
      { "offline", OFF_BASE, ALLOWED_TEXT },
    }
    local WORDS = { good = "a good release", tampered = "a tampered release", nosig = "a release with no signature",
      nokey = "a plugin whose keys list no key", badbase = "a base that is not https or file",
      offline = "a release that publishes nothing" }
    local plan = {}
    for _, cols in ipairs({ 80, 50 }) do
      for _, run in ipairs(RUNS) do plan[#plan + 1] = { run, cols, 1 } end
    end
    plan[#plan + 1] = { RUNS[1], 80, 0 }
    plan[#plan + 1] = { RUNS[2], 80, 0 }
    for _, p in ipairs(plan) do
      local name, cols, ch = p[1][1], p[2], p[3]
      local r = open("i" .. name .. (ch == 0 and "-ch0" or ""), cols, true, nil,
        { base = p[1][2], keys = p[1][3], ch = ch, kernel = name == "good" })
      local tag = ("a first open's install, %s, at %d columns%s"):format(WORDS[name], cols, ch == 0 and ", cmdheight 0" or "")
      no_prompt(r, tag)
      says(r, tag, notes_for(name, r))
      if name == "good" then
        chk(tag .. ": the core is the served file byte for byte, and the open reached the kernel start",
            same_file(r.bin, GOOD_CORE) and r.kernel, ("same=%s kernel=%s"):format(tostring(same_file(r.bin, GOOD_CORE)),
              tostring(r.kernel)))
        -- guard: the whole lines are the notes the installer says when
        -- nothing goes through a first open (SG-05), in order
        local ls, want, i = vim.split(r.messages, "\n", { trimempty = true }), { DOWNLOADING, "jupynvim: signature verified",
          ("jupynvim: prebuilt %s installed"):format(target) }, 1
        for _, l in ipairs(ls) do if l == want[i] then i = i + 1 end end
        chk(tag .. ": guard: its whole lines in :messages are the installer's three notes of the core, in order", i == 4,
            r.messages:gsub("\n", " | "):sub(-900))
      else
        local left = vim.fn.readdir(vim.fs.dirname(r.bin))
        chk(tag .. ": nothing is installed", #left == 0, table.concat(left, ", "))
      end
    end
    -- An old core (a plugin update that left the earlier core in place)
    -- and an install that fails, each way it can fail (at 80 columns, and
    -- a release that publishes nothing at 50 too): the fetching INFO, the
    -- install's notes, then in place of its error the WARN that says that
    -- error with the one period it ends with and the old core the open
    -- goes on with. The old core stays in place.
    local stale_plan = {}
    for i = 2, #RUNS do stale_plan[#stale_plan + 1] = { RUNS[i], 80 } end
    stale_plan[#stale_plan + 1] = { RUNS[#RUNS], 50 }
    for _, p in ipairs(stale_plan) do
      local name, cols = p[1][1], p[2]
      local r = open("istale-" .. name, cols, true, "stale", { base = p[1][2], keys = p[1][3], kernel = true })
      local tag = ("a first open's install with an old core, %s, at %d columns"):format(WORDS[name], cols)
      no_prompt(r, tag)
      local notes = notes_for(name, r)
      notes[1].line = ("jupynvim: jupynvim-core is v0.0.1 but the plugin is v%s, fetching the matching release...")
        :format(VERSION)
      notes[#notes] = { what = "the install-failed WARN", prefix = RAISE.prefix,
        suffix = RAISE.suffix .. " Using " .. r.bin .. " as it is.", has = WHY[name],
        forms = { "jupynvim: install failed; old jupynvim-core in use", "jupynvim: install failed; old core" } }
      says(r, tag, notes)
      chk(tag .. ": no line of :messages or lua.log ends the install's error with two periods",
          not r.messages:find("%.%. Using ") and not r.log:find("%.%. Using "),
          tostring(r.messages:match("[^\n]*%.%. Using [^\n]*") or r.log:match("[^\n]*%.%. Using [^\n]*")))
      local first = vim.fn.filereadable(r.bin) == 1 and vim.fn.readfile(r.bin)[1] or nil
      chk(tag .. ": the old core stays in place and the open goes on with it to the kernel start",
          first == "#!/bin/sh" and r.kernel == true, ("first line=%s kernel=%s"):format(tostring(first), tostring(r.kernel)))
    end
    -- A Ctrl-C while the install downloads the core (the user stopping a
    -- slow first open) is no download that failed: what the open raises,
    -- or with an old core the WARN in its place, says the download was
    -- interrupted and how to install the core later, never curl's exit
    -- code or a cargo build. Nothing is installed; an old core stays.
    local STOPPED = ("jupynvim: the prebuilt jupynvim-core of %s was not installed (the download of %s was interrupted)."
      .. " Run :JupynvimInstall to install it, or set core_path."):format(TAG, CA)
    for _, c in ipairs({ { nil, 80 }, { "stale", 50 } }) do
      local core, cols = c[1], c[2]
      local r = open("ictrlc-" .. (core or "none"), cols, true, core,
        { base = GOOD_BASE, keys = ALLOWED_TEXT, kernel = core ~= nil, ctrlc = true })
      local tag = ("a first open's install stopped by a Ctrl-C during the download, %s, at %d columns"):format(
        core and "with an old core" or "with no core", cols)
      chk(tag .. ": the download ran, and the Ctrl-C was typed while it did", r.curl ~= nil, tostring(r.curl))
      no_prompt(r, tag)
      local notes = { { what = "the fetching INFO", forms = { ("jupynvim: fetching jupynvim-core v%s ..."):format(VERSION),
          "jupynvim: fetching jupynvim-core ..." }, line = core
          and ("jupynvim: jupynvim-core is v0.0.1 but the plugin is v%s, fetching the matching release..."):format(VERSION)
          or ("jupynvim: jupynvim-core is not installed at %s, fetching the matching release..."):format(r.bin) },
        { what = "the downloading INFO", line = DOWNLOADING, forms = D_FORMS } }
      if core then
        notes[3] = { what = "the install-failed WARN", line = STOPPED .. " Using " .. r.bin .. " as it is.",
          forms = { "jupynvim: install failed; old jupynvim-core in use", "jupynvim: install failed; old core" } }
      else
        notes[3] = { what = "the install's error as the open says it", line = STOPPED, forms = RAISE.forms }
      end
      says(r, tag, notes)
      local said_all = r.messages .. "\n" .. r.log
      chk(tag .. ": no line says the download failed, names curl's exit or a cargo build",
          not said_all:find("download failed", 1, true) and not said_all:find("curl exit", 1, true)
            and not said_all:find("build it with cargo", 1, true),
          tostring(said_all:match("[^\n]*download failed[^\n]*") or said_all:match("[^\n]*curl exit[^\n]*")
            or said_all:match("[^\n]*build it with cargo[^\n]*")))
      chk(tag .. ": guard: the stand-in curl was stopped", r.curl ~= nil and r.curl_alive == false, tostring(r.curl_alive))
      local left = vim.fn.readdir(vim.fs.dirname(r.bin))
      if core then
        local first = vim.fn.filereadable(r.bin) == 1 and vim.fn.readfile(r.bin)[1] or nil
        chk(tag .. ": the old core stays in place, nothing beside it, and the open goes on with it to the kernel start",
            first == "#!/bin/sh" and #left == 1 and r.kernel == true,
            ("first line=%s left=%s kernel=%s"):format(tostring(first), table.concat(left, ", "), tostring(r.kernel)))
      else
        chk(tag .. ": nothing is installed", #left == 0, table.concat(left, ", "))
      end
    end
  end
end

-- ── first use: the library behind a current core ────────────────────────
-- A current core with no library (a plugin manager that never ran a build
-- hook, or an update from before the library) gets it in the background,
-- once per session, and opening the notebook never waits for it.
if target and HOST_LT then
  local function prep(auto)
    fake_binary(final, VERSION)
    os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
    vim.fn.delete(PACK .. "/core/target/release/.fingerprint", "rf")
    os.remove(PACK .. "/core/target/release/.jupynvim-installed")
    fresh(auto); install_stub(VERSION)
    bg_starts = 0
    if J._reset_lib_tried then J._reset_lib_tried() end
  end

  case("locate_core and the library", function()
    prep(true)
    local a1, b1 = pcall(J._locate_core)
    local a2, b2 = pcall(J._locate_core)
    chk("a current core with no library starts the library install in the background",
        a1 and b1 == final and a2 and b2 == final and bg_starts >= 1 and runs == 0,
        ("%s %s / %d starts"):format(tostring(b1), tostring(b2), bg_starts))
    chk("once per session, not on every spawn", bg_starts == 1, bg_starts .. " starts")
    prep(false)
    pcall(J._locate_core)
    chk("never with auto_install = false", bg_starts == 0, bg_starts .. " starts")
    prep(true)
    J.config.core_path = final
    pcall(J._locate_core)
    J.config.core_path = nil
    chk("with core_path set, a missing library still comes in the background", bg_starts == 1, bg_starts .. " starts")
    prep(true)
    os.remove(final)
    fake_binary(BIN .. "/jupynvim-core", VERSION)
    local pok, pbin = pcall(J._locate_core)
    os.remove(BIN .. "/jupynvim-core")
    chk("and for a jupynvim-core on PATH", pok and pbin == "jupynvim-core" and bg_starts == 1, bg_starts .. " starts")
    prep(true)
    vim.fn.system({ "cp", REAL_LIB, LIBF })
    write_lib_stamp(VERSION)
    local cur_native = package.loaded["jupynvim.native"]
    package.loaded["jupynvim.native"] = nil
    pcall(J._locate_core)
    chk("nor when the library is current", bg_starts == 0, bg_starts .. " starts")
    chk("and an open with nothing to fetch never requires jupynvim.native", package.loaded["jupynvim.native"] == nil)
    package.loaded["jupynvim.native"] = cur_native
    prep(true)
    write_file(FAILED_JSON, vim.json.encode({ [TAG .. "|lib-" .. HOST_LT.target] = "not published in " .. TAG }))
    pcall(J._locate_core)
    chk("nor when this release's library was refused or is not published", bg_starts == 0, bg_starts .. " starts")
    prep(true)
    vim.fn.mkdir(PACK .. "/core/target/release/.fingerprint", "p")
    pcall(J._locate_core)
    chk("nor for a cargo build of your own", bg_starts == 0, bg_starts .. " starts")
    prep(true)
  end)

  -- Opening a notebook with a current core and library downloads nothing,
  -- so it checks no signature: no ssh-keygen runs, not even the self-test
  -- (its cache is emptied first, so a call could not hide behind it).
  case("no signature work when nothing is downloaded", function()
    prep(true)
    vim.fn.system({ "cp", REAL_LIB, LIBF })
    write_lib_stamp(VERSION)
    if Install._sig_reset then Install._sig_reset() end
    if RepoInstall._sig_reset then RepoInstall._sig_reset() end
    local seen, real_system, real_fsystem = {}, vim.system, vim.fn.system
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv, ...) seen[#seen + 1] = argv; return real_system(argv, ...) end
    vim.fn.system = function(argv, ...) seen[#seen + 1] = argv; return real_fsystem(argv, ...) end
    local t0 = vim.uv.hrtime()
    local ok, bin = pcall(J._locate_core)
    local ms = (vim.uv.hrtime() - t0) / 1e6
    vim.system, vim.fn.system = real_system, real_fsystem
    local keygen = {}
    for _, a in ipairs(seen) do
      local words = type(a) == "table" and a or { a }
      for _, w in ipairs(words) do
        if tostring(w):find("ssh-keygen", 1, true) then keygen[#keygen + 1] = table.concat(words, " "); break end
      end
    end
    chk(("opening a notebook with a current core and library runs no ssh-keygen (%d processes, %.1f ms)"):format(#seen, ms),
        ok and bin == final and #seen >= 1 and #keygen == 0 and bg_starts == 0,
        ("%s / %s / %d starts"):format(tostring(bin), table.concat(keygen, " | "), bg_starts))
    prep(true)
  end)

  -- A first open with no core installs the core in the foreground, as it
  -- did before the library existed, and nothing more: the library then
  -- comes in the background, as for a current core with no library.
  case("a first open that installs the core fetches the library in the background", function()
    prep(true)
    os.remove(final)
    RepoInstall.run = real_run
    stub_release({ served = tmp .. "/served-core-for-lib", lib = REAL_LIB })
    downloads, lib_downloads = 0, 0
    local ok, bin = pcall(J._locate_core)
    local fg_core, fg_lib, lib_there = downloads, lib_downloads, exists(LIBF)
    install_stub(VERSION)
    chk("a first open with no core installs the core and returns it", ok and bin == final and fg_core == 1
        and J._binary_version(final) == VERSION, ("%s %s / %d core downloads"):format(tostring(ok), tostring(bin), fg_core))
    chk("with no library download before it returns", fg_lib == 0 and not lib_there,
        ("%d library downloads, library there: %s"):format(fg_lib, tostring(lib_there)))
    chk("and the library's install starts in the background", bg_starts == 1, bg_starts .. " starts")
    prep(true)
  end)

  -- The background install fetches only the library this Neovim would
  -- load: never one turned off, one the user replaced with a file of their
  -- own, nor one a Neovim without LuaJIT cannot load. Each setting is put
  -- back at once, also when the open throws.
  case("the background install leaves a library turned off or replaced alone", function()
    local saved_cfg, saved_env = vim.deepcopy(J.config.native), vim.env.JUPYNVIM_NATIVE
    local saved_jit, saved_native = _G.jit, package.loaded["jupynvim.native"]
    local function restore()
      J.config.native = vim.deepcopy(saved_cfg)
      vim.env.JUPYNVIM_NATIVE = saved_env
      _G.jit = saved_jit
    end
    local function first_open(apply)
      prep(true)
      local okp, ok, bin = pcall(function()
        apply()
        return pcall(J._locate_core)
      end)
      restore()
      return okp and ok and bin == final, ("%s / %d starts"):format(tostring(bin), bg_starts)
    end
    local came, detail = first_open(function() J.config.native = false end)
    chk("a library turned off in setup() (native = false) is not fetched in the background",
        came and bg_starts == 0, detail)
    came, detail = first_open(function() J.config.native = { enabled = false, workers = 0 } end)
    chk("a library turned off in setup() (native.enabled = false) is not fetched in the background",
        came and bg_starts == 0, detail)
    came, detail = first_open(function() J.config.native = { enabled = true, workers = 0, path = REAL_LIB } end)
    chk("a library named by native.path is not fetched in the background", came and bg_starts == 0, detail)
    came, detail = first_open(function() vim.env.JUPYNVIM_NATIVE = "off" end)
    chk("nor with JUPYNVIM_NATIVE=off", came and bg_starts == 0, detail)
    came, detail = first_open(function() vim.env.JUPYNVIM_NATIVE = REAL_LIB end)
    chk("nor with JUPYNVIM_NATIVE naming a file", came and bg_starts == 0, detail)
    came, detail = first_open(function() _G.jit = nil end)
    chk("nor in a Neovim without LuaJIT", came and bg_starts == 0, detail)
    -- a plugin_lib_wanted that throws: no background install, and the open
    -- still gets its core
    local stand_in = { plugin_lib_wanted = function() error("test: boom") end }
    package.loaded["jupynvim.native"] = stand_in
    prep(true)
    local okt, bint = pcall(J._locate_core)
    package.loaded["jupynvim.native"] = saved_native
    chk("a plugin_lib_wanted that throws starts no background install, and the core comes back",
        okt and bint == final and bg_starts == 0, ("%s %s / %d starts"):format(tostring(okt), tostring(bint), bg_starts))
    -- everything put back: the same open starts it (the stub still counts)
    came, detail = first_open(function() end)
    chk("control: with none of these the background install starts", came and bg_starts == 1, detail)
    package.loaded["jupynvim.native"] = saved_native
    prep(true)
  end)

  -- The real background install: a child Neovim fetches from a release on
  -- disk (file://, real curl, a real signature checked by the real
  -- ssh-keygen, real probe), so no network.
  local REL = tmp .. "/rel"
  local asset = "libjupynvim-" .. HOST_LT.target .. "." .. HOST_LT.ext
  vim.fn.mkdir(REL .. "/" .. TAG, "p")
  vim.fn.system({ "cp", REAL_LIB, REL .. "/" .. TAG .. "/" .. asset })
  write_file(REL .. "/" .. TAG .. "/" .. asset .. ".sig", sign(REAL_LIB))
  local prev_state = vim.env.XDG_STATE_HOME
  local function on_disk(fn)
    vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. REL
    -- the child keeps what it remembers in a state dir of the test's own
    vim.env.XDG_STATE_HOME = tmp .. "/child-state"
    RepoInstall.run_lib_background = real_bg
    local ok, err = pcall(fn)
    RepoInstall.run_lib_background = bg_stub
    vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
    vim.env.XDG_STATE_HOME = prev_state
    if not ok then error(err, 0) end
  end

  case("the background install", function()
    on_disk(function()
      prep(true)
      local done, dres, dmsg
      local max_gap, last = 0, vim.uv.hrtime()
      local timer = vim.uv.new_timer()
      timer:start(5, 5, function()
        local now = vim.uv.hrtime()
        if now - last > max_gap then max_gap = now - last end
        last = now
      end)
      local t0 = vim.uv.hrtime()
      local in_fast
      local started = real_bg(PACK, function(ok, msg)
        done, dres, dmsg, in_fast = true, ok, msg, vim.in_fast_event()
      end)
      local call_ms = (vim.uv.hrtime() - t0) / 1e6
      vim.wait(20000, function() return done end, 5)
      local total_s = (vim.uv.hrtime() - t0) / 1e9
      timer:stop(); timer:close()
      chk(("the background install returns at once (%.2f ms)"):format(call_ms), started == true and call_ms < 20)
      chk(("and the UI keeps running: a 5 ms timer never gapped more than 50 ms (%.1f ms)"):format(max_gap / 1e6),
          max_gap / 1e6 < 50)
      chk(("it reports success within 20 s (%.2f s)"):format(total_s), done and dres == true, tostring(dmsg))
      chk("and the library and its stamp are in place",
          same_file(LIBF, REAL_LIB) and RepoInstall.lib_installed_version(PACK) == VERSION, tostring(read_file(LSTAMP)))
      -- the child's exit is seen in a fast event, where most of the API may
      -- not be called; the caller's callback runs on the main loop
      chk("its callback runs on the main loop, not in the child's exit event", done and in_fast == false,
          "in a fast event: " .. tostring(in_fast))
    end)
  end)

  case("the background install from a first open", function()
    on_disk(function()
      prep(true)
      local prev_native, forgot = package.loaded["jupynvim.native"], 0
      -- the first open asks the real module whether to fetch (settings only,
      -- never a load); the stand-in counts the loader's second look
      local wanted = require("jupynvim.native").plugin_lib_wanted
      package.loaded["jupynvim.native"] = {
        _forget_missing = function() forgot = forgot + 1 end, plugin_lib_wanted = wanted }
      local t0 = vim.uv.hrtime()
      local ok, bin = pcall(J._locate_core)
      local ms = (vim.uv.hrtime() - t0) / 1e6
      local absent = not exists(LIBF)
      vim.wait(20000, function() return forgot > 0 end, 5)
      package.loaded["jupynvim.native"] = prev_native
      chk(("opening a notebook returns the core without waiting for the library (%.1f ms)"):format(ms),
          ok and bin == final and absent, ("%s / library already there: %s"):format(tostring(bin), tostring(not absent)))
      chk("when the install finishes the library is in place and the loader looks for it again",
          forgot == 1 and same_file(LIBF, REAL_LIB) and RepoInstall.lib_installed_version(PACK) == VERSION,
          forgot .. " forget calls")
    end)
    prep(true)
  end)

  -- The real background install when it fails: a release whose library
  -- does not load here, and one without the library. Its Neovim exits 0
  -- either way; its last line says how it went, and so must on_done.
  case("a background install that fails", function()
    local function bg(base, label)
      prep(true)
      vim.env.JUPYNVIM_RELEASE_BASE = base
      vim.env.XDG_STATE_HOME = tmp .. "/child-state-" .. label
      local done, dres, dmsg
      local started = real_bg(PACK, function(okd, msg) done, dres, dmsg = true, okd, msg end)
      vim.wait(20000, function() return done end, 5)
      vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
      vim.env.XDG_STATE_HOME = prev_state
      return started, done, dres, dmsg
    end
    local bad = tmp .. "/rel-bad-lib"
    vim.fn.mkdir(bad .. "/" .. TAG, "p")
    write_file(bad .. "/" .. TAG .. "/" .. asset, "this is not a library\n")
    write_file(bad .. "/" .. TAG .. "/" .. asset .. ".sig", sign(bad .. "/" .. TAG .. "/" .. asset))
    local s1, d1, r1, m1 = bg("file://" .. bad, "bad")
    chk("a background install of a library that does not load here reports failure, with the child's reason",
        s1 == true and d1 == true and r1 == false and tostring(m1):find("jnv-lib fail does not load here", 1, true) ~= nil
        and not exists(LIBF), tostring(m1))
    local none = tmp .. "/rel-no-lib"
    vim.fn.mkdir(none .. "/" .. TAG, "p")
    local s2, d2, r2, m2 = bg("file://" .. none, "none")
    chk("and one from a release without the library",
        s2 == true and d2 == true and r2 == false
        and tostring(m2):find("jnv-lib fail not published in " .. TAG, 1, true) ~= nil and not exists(LIBF), tostring(m2))
    prep(true)
  end)

  -- A background install refused on the download's signature, or for a
  -- release base it must not download from, says so in one line (which
  -- never stops at a hit-enter prompt); any other failure stays in the log.
  -- A machine that cannot check signatures at all downloaded nothing: its
  -- line says so and names the way to a library.
  -- Through the first open, with the real child, from releases on disk:
  -- one without the library's signature, one whose signature is over other
  -- bytes, a good one met by a child with no ssh-keygen on its PATH, one
  -- without the library, and a base that is not https:// or file://.
  -- With Neovim's defaults (showcmd, ruler, laststatus 2, cmdheight 1) a
  -- message fits the last line of an 80-column screen without that prompt
  -- only up to 68 cells (v:echospace, columns - 12); a narrower screen
  -- gets a shorter line.
  case("a background install refused on its signature", function()
    local function rel(label, files)
      local d = tmp .. "/rel-" .. label
      vim.fn.mkdir(d .. "/" .. TAG, "p")
      for name, text in pairs(files) do write_file(d .. "/" .. TAG .. "/" .. name, text) end
      return "file://" .. d
    end
    local libtext = read_file(REAL_LIB)
    local other_bytes = tmp .. "/not-the-library"
    write_file(other_bytes, "other bytes\n")
    local nosig = rel("nosig", { [asset] = libtext })
    local http = "http://127.0.0.1:9"
    -- the child's PATH with what it may run, and no ssh-keygen (never
    -- /usr/bin itself, which has it); the child starts from vim.v.progpath
    local keyless = links_dir("child-nokeygen", { "curl", "sh", "cp", "chmod", "shasum", "perl", "xattr" })
    -- a release publishes SHA256SUMS too (for people and the attestation);
    -- the installer goes by the signature alone, so an asset SHA256SUMS
    -- lists is refused all the same when its signature does not hold
    local sums = (sha256(REAL_LIB) or "") .. "  " .. asset .. "\n"
    local cases = {
      { "nosig", nosig, "jupynvim: libjupynvim download refused: no signature" },
      { "badsig", rel("badsig", { [asset] = libtext, [asset .. ".sig"] = sign(other_bytes), SHA256SUMS = sums }),
        "jupynvim: libjupynvim download refused: bad signature" },
      { "nokeygen", rel("nokeygen", { [asset] = libtext, [asset .. ".sig"] = sign(REAL_LIB), SHA256SUMS = sums }),
        "jupynvim: libjupynvim not checked here; build it, or native = false", nil, keyless },
      { "nokeygen at 50 columns", "file://" .. tmp .. "/rel-nokeygen", "jupynvim: libjupynvim not checked here", 50, keyless },
      { "nolib", rel("nolib", {}), nil },
      { "http", http, "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file://" },
      { "nosig at 50 columns", nosig, "jupynvim: libjupynvim download refused", 50 },
      { "http at 50 columns", http, "jupynvim: bad JUPYNVIM_RELEASE_BASE", 50 },
    }
    RepoInstall.run_lib_background = real_bg
    local columns0 = vim.o.columns
    for _, c in ipairs(cases) do
      local label, base, want, cols, path = c[1], c[2], c[3], c[4] or 80, c[5]
      prep(true)
      J._lib_bg_state = nil
      local notes, real_notify = {}, vim.notify
      vim.notify = function(m, lvl) notes[#notes + 1] = { tostring(m), lvl } end
      vim.env.JUPYNVIM_RELEASE_BASE = base
      vim.env.XDG_STATE_HOME = tmp .. "/child-state-" .. label:gsub(" ", "-")
      vim.o.columns = cols
      local room = vim.v.echospace
      local path0 = vim.env.PATH
      if path then vim.env.PATH = path end
      local okl, bin = pcall(J._locate_core)
      vim.env.PATH = path0
      vim.wait(20000, function() return J._lib_bg_state == "failed" or J._lib_bg_state == "done" end, 5)
      vim.o.columns = columns0
      vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
      vim.env.XDG_STATE_HOME = prev_state
      vim.notify = real_notify
      local warns = {}
      for _, n in ipairs(notes) do if n[2] == vim.log.levels.WARN then warns[#warns + 1] = n[1] end end
      if want then
        chk(("rel-%s: the background install fails and says so in one WARN line that fits the %d cells of room"
          .. " at %d columns (68 at 80)"):format(label, room, cols),
            okl and bin == final and J._lib_bg_state == "failed" and not exists(LIBF) and #warns == 1
            and warns[1] == want and #want <= room and (cols ~= 80 or (room == 68 and #want <= 68)),
            ("%s / %s / %d characters, room %d"):format(tostring(J._lib_bg_state), vim.inspect(notes), #(warns[1] or ""), room))
      else
        chk(("rel-%s: a background install that fails for another reason says nothing"):format(label),
            okl and bin == final and J._lib_bg_state == "failed" and not exists(LIBF) and #warns == 0,
            ("%s / %s"):format(tostring(J._lib_bg_state), vim.inspect(notes)))
      end
    end
    RepoInstall.run_lib_background = bg_stub
    J._lib_bg_state = nil
    prep(true)
  end)

  -- The background notice goes by the reason the child gives (install.lua
  -- _verify_download and its gate), each kind to its line: a machine that
  -- cannot check a signature downloaded nothing, "not checked here", with
  -- the way to a library; a signature that could not be fetched, "could
  -- not be checked"; a release without one, "no signature"; anything else,
  -- "bad signature", also when ssh-keygen's own words in it read like
  -- another kind. The child is stood in for by its last line.
  case("the background notice by the refusal's reason", function()
    local A = asset
    local REFUSED, UNCHECKED = "jupynvim: libjupynvim download refused: ",
      "jupynvim: libjupynvim not checked here; build it, or native = false"
    local cases = {
      { "cannot be checked here, this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, "
        .. "and it said: unknown option -- Y", UNCHECKED },
      { "cannot be checked here, ssh-keygen gave no answer within 30000 ms", UNCHECKED },
      { "cannot be checked here, ssh-keygen not found; it comes with OpenSSH 8.1 or newer", UNCHECKED },
      { A .. ".sig from " .. TAG .. " could not be downloaded (curl: (6) Could not resolve host: mirror.example)",
        REFUSED .. "could not be checked" },
      { TAG .. " publishes no signature for " .. A, REFUSED .. "no signature" },
      { A .. " from " .. TAG .. " failed its signature check (Signature verification failed)", REFUSED .. "bad signature" },
      { A .. " from " .. TAG .. " failed its signature check (x publishes no signature for y)", REFUSED .. "bad signature" },
      { A .. " from " .. TAG .. " failed its signature check (x.sig could not be downloaded (z))", REFUSED .. "bad signature" },
      { A .. " from " .. TAG .. " failed its signature check (the download is gone)", REFUSED .. "bad signature" },
      { A .. " from " .. TAG .. " failed its signature check (cannot be checked here, says the key)", REFUSED .. "bad signature" },
    }
    for _, c in ipairs(cases) do
      prep(true)
      local notes, real_notify = {}, vim.notify
      vim.notify = function(m, lvl) notes[#notes + 1] = { tostring(m), lvl } end
      RepoInstall.run_lib_background = function(_, on_done)
        vim.schedule(function()
          on_done(false, "jupynvim: refusing it\njnv-lib fail signature: " .. c[1])
        end)
        return true
      end
      local okl = pcall(J._locate_core)
      vim.wait(2000, function() return #at_level(notes, vim.log.levels.WARN) > 0 end, 5)
      RepoInstall.run_lib_background = bg_stub
      vim.notify = real_notify
      local warns = at_level(notes, vim.log.levels.WARN)
      local want = c[2]
      chk(("a background refusal \"%s\" says: %s"):format(c[1]:sub(1, 60), (c[2]:gsub("^jupynvim: libjupynvim ", ""))),
          okl and #warns == 1 and warns[1] == want, vim.inspect(notes))
    end
    J._lib_bg_state = nil
    prep(true)
  end)

  -- A machine whose ssh-keygen cannot check signatures (OpenSSH before 8.1)
  -- and whose core comes from core_path or PATH: the library is refused
  -- before anything is downloaded, and the verdict is kept with the
  -- identity of the ssh-keygen and the release keys it was found with (each
  -- by path, size and mtime). While they are the ones here no first open
  -- asks again, says anything or runs ssh-keygen; the moment either changes
  -- (an OpenSSH upgraded in place, another one first on PATH, a new keys
  -- file) it is checked again. A self-test that gave no answer says nothing
  -- of this ssh-keygen and is not remembered, and :JupynvimInstall (force)
  -- asks whatever is remembered.
  case("an unchecked library is told once per ssh-keygen", function()
    local OLD, NOANS, COUNT = tmp .. "/openssh80", tmp .. "/openssh-noanswer", tmp .. "/keygen.runs"
    local function stand_in(dir, body)
      write_file(dir .. "/ssh-keygen", "#!/bin/sh\necho run >> '" .. COUNT .. "'\n" .. body)
      vim.fn.setfperm(dir .. "/ssh-keygen", "rwxr-xr-x")
    end
    -- what OpenSSH 8.0 answers to -Y
    stand_in(OLD, "echo 'unknown option -- Y' >&2\nexit 1\n")
    stand_in(NOANS, "exec /bin/sleep 20\n")
    local function keygen_runs() return select(2, (read_file(COUNT) or ""):gsub("run\n", "")) end
    local KEY = TAG .. "|lib-" .. HOST_LT.target
    local function entry()
      local okj, t = pcall(vim.json.decode, read_file(FAILED_JSON) or "")
      return okj and type(t) == "table" and t[KEY] or nil
    end
    local function bad() return RepoInstall.known_bad(TAG, "lib-" .. HOST_LT.target, PACK) end
    local function ident() return RepoInstall._sig_identity and (RepoInstall._sig_identity(PACK)) or nil end
    local WHY = "signature: cannot be checked here, this ssh-keygen cannot check signatures; "
      .. "OpenSSH 8.1 or newer is needed, and it said: unknown option -- Y"
    local path0, timeout0 = vim.env.PATH, RepoInstall.SIG_TIMEOUT_MS
    local function on_path(dir, fn)
      vim.env.PATH = dir .. ":" .. path0
      local ok, a, b = pcall(fn)
      vim.env.PATH = path0
      if not ok then error(a, 0) end
      return a, b
    end
    -- an install not forced, as the background install and a build hook run it
    local function install(opts)
      lib_downloads, sig_downloads = 0, 0
      local notes, ok, done, why = capture(function() return RepoInstall.run_lib(PACK, opts or { no_cargo = true }) end)
      return ok and done, why, notes
    end
    -- a new session's first open: how many background installs it started,
    -- and what it said
    local function first_open()
      J._reset_lib_tried()
      bg_starts = 0
      local notes = capture(function() J._maybe_fetch_lib(PACK, VERSION) end)
      return bg_starts, notes
    end
    local ok, err = pcall(function()
      prep(true)
      stub_release({ served = tmp .. "/served-core-for-lib", lib = REAL_LIB })
      RepoInstall._sig_reset()
      os.remove(COUNT)

      local done, why = on_path(OLD, install)
      chk("an ssh-keygen that cannot check signatures: the library is refused before anything is downloaded",
          done == false and why == WHY and lib_downloads == 0 and sig_downloads == 0 and keygen_runs() == 1
          and not exists(LIBF), ("%s / %d + %d downloads / %d ssh-keygen runs"):format(tostring(why), lib_downloads,
            sig_downloads, keygen_runs()))
      local e, id1 = entry(), on_path(OLD, ident)
      chk("the verdict is kept with the identity of that ssh-keygen and the release keys",
          type(e) == "table" and e.reason == WHY and type(e.ident) == "string" and e.ident == id1
          and e.ident:find(OLD .. "/ssh-keygen", 1, true) ~= nil and e.ident:find(ALLOWED, 1, true) ~= nil,
          vim.inspect(e))
      chk("and known_bad gives it while they are the ones here", on_path(OLD, bad) == WHY, tostring(on_path(OLD, bad)))
      -- the next sessions: nothing forgets what this process found, so
      -- whatever runs ssh-keygen again shows as a run
      RepoInstall._sig_reset()
      local starts, notes = on_path(OLD, first_open)
      chk("a first open then starts no install, says nothing and runs no ssh-keygen",
          starts == 0 and #notes == 0 and keygen_runs() == 1,
          ("%d starts / %d ssh-keygen runs / %s"):format(starts, keygen_runs(), vim.inspect(notes)))
      done, why = on_path(OLD, install)
      chk("and an install not forced is refused from what is kept, with no ssh-keygen run and no download",
          done == false and why == WHY and keygen_runs() == 1 and lib_downloads == 0,
          ("%s / %d ssh-keygen runs"):format(tostring(why), keygen_runs()))

      -- an OpenSSH upgraded in place: the same path, another mtime
      local st = assert(vim.uv.fs_stat(OLD .. "/ssh-keygen"))
      assert(vim.uv.fs_utime(OLD .. "/ssh-keygen", st.atime.sec, st.mtime.sec + 2))
      chk("its mtime moved 2 s: nothing is known of this ssh-keygen", on_path(OLD, bad) == nil, tostring(on_path(OLD, bad)))
      starts = on_path(OLD, first_open)
      chk("and a first open asks again", starts == 1, starts .. " starts")
      done, why = on_path(OLD, install)
      local id2 = on_path(OLD, ident)
      e = entry()
      chk("the install checks it again: one more ssh-keygen run, and the new verdict has the new identity",
          done == false and why == WHY and keygen_runs() == 2 and type(e) == "table" and e.ident == id2 and id2 ~= id1,
          ("%d ssh-keygen runs / %s"):format(keygen_runs(), vim.inspect(e)))

      -- another ssh-keygen first on PATH: the real one
      chk("the real ssh-keygen first on PATH: nothing is known of it", bad() == nil, tostring(bad()))
      starts = first_open()
      chk("so a first open asks at once", starts == 1, starts .. " starts")
      done, why = install()
      chk("and the install checks, downloads and installs the library, and forgets the old verdict",
          done == true and lib_downloads == 1 and same_file(LIBF, REAL_LIB) and entry() == nil,
          ("%s / %d downloads / %s"):format(tostring(why), lib_downloads, vim.inspect(entry())))

      -- a changed keys file, under the ssh-keygen that cannot check
      os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
      done = on_path(OLD, install)
      local id3 = on_path(OLD, ident)
      local runs3 = keygen_runs()
      chk("refused again under the old ssh-keygen, and kept", done == false and on_path(OLD, bad) == WHY
          and type(entry()) == "table" and entry().ident == id3, vim.inspect(entry()))
      write_file(ALLOWED, ALLOWED_TEXT .. "# a key file that changed\n")
      chk("a changed keys file: nothing is known under it", on_path(OLD, bad) == nil, tostring(on_path(OLD, bad)))
      done, why = on_path(OLD, install)
      e = entry()
      chk("and the install checks again: one more ssh-keygen run, the verdict kept with the new keys file",
          done == false and why == WHY and keygen_runs() == runs3 + 1 and type(e) == "table" and e.ident ~= id3
          and e.ident == on_path(OLD, ident), ("%d ssh-keygen runs, %d before / %s"):format(keygen_runs(), runs3, vim.inspect(e)))
      write_file(ALLOWED, ALLOWED_TEXT)

      -- a self-test with no answer says nothing of this ssh-keygen
      os.remove(FAILED_JSON)
      RepoInstall._sig_reset()
      RepoInstall.SIG_TIMEOUT_MS = 500
      done, why = on_path(NOANS, install)
      RepoInstall.SIG_TIMEOUT_MS = timeout0
      chk("an ssh-keygen that gives no answer: refused, saying so", done == false
          and why == "signature: cannot be checked here, ssh-keygen gave no answer within 500 ms", tostring(why))
      chk("and that is not remembered: nothing is kept, and a first open asks again",
          entry() == nil and on_path(NOANS, bad) == nil and on_path(NOANS, first_open) == 1, vim.inspect(entry()))

      -- :JupynvimInstall asks whatever is remembered
      RepoInstall._sig_reset()
      write_file(FAILED_JSON, vim.json.encode({ [KEY] = { reason = "a verdict kept for this ssh-keygen", ident = ident() } }))
      done, why = install()
      chk("a verdict kept for the ssh-keygen and keys here holds an install that is not forced",
          done == false and why == "a verdict kept for this ssh-keygen" and lib_downloads == 0,
          ("%s / %d downloads"):format(tostring(why), lib_downloads))
      done, why = install({ force = true })
      chk("force ignores it: the library is checked, downloaded and installed, and the verdict is gone",
          done == true and lib_downloads == 1 and same_file(LIBF, REAL_LIB) and entry() == nil,
          ("%s / %d downloads / %s"):format(tostring(why), lib_downloads, vim.inspect(entry())))
    end)
    vim.env.PATH, RepoInstall.SIG_TIMEOUT_MS = path0, timeout0
    write_file(ALLOWED, ALLOWED_TEXT)
    RepoInstall._sig_reset()
    if Install._sig_reset then Install._sig_reset() end
    prep(true)
    if not ok then error(err, 0) end
  end)

  -- The same as a user's sessions meet it, through the real child: the
  -- first open's background install is refused under the ssh-keygen that
  -- cannot check signatures, the open says so once, and the child keeps the
  -- verdict in the state dir it shares with this Neovim. The next session's
  -- first open starts no install and says nothing; once that ssh-keygen has
  -- changed in place, the first open asks again.
  case("the background install of an unchecked library runs once per ssh-keygen", function()
    local OLD = tmp .. "/openssh80"   -- the ssh-keygen that cannot check signatures, from the case above
    local LINE = "jupynvim: libjupynvim not checked here; build it, or native = false"
    local KEY = TAG .. "|lib-" .. HOST_LT.target
    -- the child's state dir is this spec's own: $XDG_STATE_HOME/nvim links to it
    local shared = tmp .. "/shared-state"
    vim.fn.mkdir(shared, "p")
    vim.fn.mkdir(tmp .. "/state", "p")
    vim.uv.fs_symlink(tmp .. "/state", shared .. "/nvim")
    local path0, starts = vim.env.PATH, 0
    local function counted(...)
      starts = starts + 1
      return real_bg(...)
    end
    -- one session's first open: the installs it started, the WARNs it gave
    -- and how the install ended
    local function session()
      J._reset_lib_tried()
      J._lib_bg_state = nil
      starts = 0
      local notes, real_notify = {}, vim.notify
      vim.notify = function(m, lvl) notes[#notes + 1] = { tostring(m), lvl } end
      local okl = pcall(J._locate_core)
      if starts > 0 then
        vim.wait(20000, function() return J._lib_bg_state == "failed" or J._lib_bg_state == "done" end, 5)
      else
        vim.wait(300, function() return false end, 5)
      end
      vim.notify = real_notify
      return okl, starts, at_level(notes, vim.log.levels.WARN), J._lib_bg_state
    end
    local ok, err = pcall(function()
      prep(true)
      RepoInstall._sig_reset()
      vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. REL
      vim.env.XDG_STATE_HOME = shared
      vim.env.PATH = OLD .. ":" .. path0
      RepoInstall.run_lib_background = counted
      local okl, n, warns, state = session()
      chk("the first session's open starts the install, which is refused, and says so in one WARN: " .. LINE,
          okl and n == 1 and state == "failed" and #warns == 1 and warns[1] == LINE and not exists(LIBF),
          ("%d starts / %s / %s"):format(n, tostring(state), vim.inspect(warns)))
      local okj, t = pcall(vim.json.decode, read_file(FAILED_JSON) or "")
      local e = okj and type(t) == "table" and t[KEY] or nil
      chk("the child kept the verdict where this Neovim reads it, with the identity this Neovim finds",
          type(e) == "table" and RepoInstall._sig_identity ~= nil and e.ident == (RepoInstall._sig_identity(PACK)),
          vim.inspect(e))
      okl, n, warns = session()
      chk("the next session's first open starts no install and says nothing", okl and n == 0 and #warns == 0,
          ("%d starts / %s"):format(n, vim.inspect(warns)))
      local st = assert(vim.uv.fs_stat(OLD .. "/ssh-keygen"))
      assert(vim.uv.fs_utime(OLD .. "/ssh-keygen", st.atime.sec, st.mtime.sec + 2))
      okl, n, warns, state = session()
      chk("once its ssh-keygen has changed in place, the first open asks again and says so once more",
          okl and n == 1 and state == "failed" and #warns == 1 and warns[1] == LINE,
          ("%d starts / %s / %s"):format(n, tostring(state), vim.inspect(warns)))
    end)
    vim.env.PATH, vim.env.XDG_STATE_HOME, vim.env.JUPYNVIM_RELEASE_BASE = path0, prev_state, NO_RELEASE
    RepoInstall.run_lib_background = bg_stub
    J._lib_bg_state = nil
    os.remove(shared .. "/nvim")
    RepoInstall._sig_reset()
    prep(true)
    if not ok then error(err, 0) end
  end)

  -- What the first open says of a library this machine cannot check: one
  -- line that fits the message line of an 80-column screen whole (67 cells
  -- of the 68 there are) and names the two ways on, its short form on a
  -- narrow screen, held as the connect notices are, and the whole reason in
  -- the log with where to run cargo and what to set.
  case("the unchecked notice names the way", function()
    local LINE = "jupynvim: libjupynvim not checked here; build it, or native = false"
    local SHORT = "jupynvim: libjupynvim not checked here"
    local REASON = "this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: unknown option -- Y"
    local Log = require("jupynvim.log")
    local columns0, grace0, spec_notify = vim.o.columns, J._notice_grace_ms, vim.notify
    local function held_now() return J._notice_held and J._notice_held() or {} end
    -- a first open whose background install was refused that way, on a
    -- screen of `cols` columns, through Neovim's own vim.notify
    local function refused_open(cols)
      prep(true)
      vim.o.columns = cols
      local room = vim.v.echospace
      vim.cmd("messages clear")
      RepoInstall.run_lib_background = function(_, on_done)
        vim.schedule(function()
          on_done(false, "jupynvim: release downloads cannot be checked here\njnv-lib fail signature: cannot be checked here, "
            .. REASON)
        end)
        return true
      end
      local log0 = #(read_file(Log.path()) or "")
      vim.notify = NVIM_NOTIFY
      local okl = pcall(J._locate_core)
      vim.wait(2000, function() return #held_now() > 0 end, 5)
      vim.notify = spec_notify
      RepoInstall.run_lib_background = bg_stub
      local held = held_now()
      local last = vim.trim(vim.api.nvim_exec2("1messages", { output = true }).output or "")
      -- a key ends the hold, so the next case starts with none
      J._notice_grace_ms = 0
      vim.api.nvim_feedkeys(" ", "tx", false)
      J._notice_grace_ms = grace0
      vim.o.columns = columns0
      return okl, last, held, room, (read_file(Log.path()) or ""):sub(log0 + 1)
    end
    local ok, err = pcall(function()
      local okl, last, held, room, logged = refused_open(80)
      chk(("at 80 columns the line is shown whole: %d cells of the %d there are"):format(#LINE, room),
          okl and last == LINE and #LINE == 67 and room == 68, ("%q, room %d"):format(last, room))
      chk("and it is held, so the open's next line does not take it away", held[#held] == LINE, vim.inspect(held))
      local missing = {}
      for _, want in ipairs({ REASON, "cargo build --release in " .. PACK .. "/core", "native = false in setup()",
                              "A changed ssh-keygen or keys/allowed_signers is checked again at once" }) do
        if not logged:find(want, 1, true) then missing[#missing + 1] = want end
      end
      chk("the log has the whole reason, where to run cargo build --release and native = false", #missing == 0,
          "missing: " .. table.concat(missing, " | ") .. " in: " .. logged)
      okl, last, held, room = refused_open(50)
      chk(("at 50 columns its short form is shown, whole: %d cells of the %d there are"):format(#SHORT, room),
          okl and last == SHORT and #SHORT <= room, ("%q, room %d"):format(last, room))
      chk("and that is held", held[#held] == SHORT, vim.inspect(held))
    end)
    vim.notify, RepoInstall.run_lib_background = spec_notify, bg_stub
    vim.o.columns, J._notice_grace_ms = columns0, grace0
    J._lib_bg_state = nil
    prep(true)
    if not ok then error(err, 0) end
  end)

  -- The cases below run the installer in a Neovim of its own under an
  -- alarm: a call that would hang (a download with no end, a FIFO where a
  -- file is kept) then fails its row instead of stopping the spec. The
  -- child loads the plugin copy's installer by path, runs the calls it is
  -- given and writes what each returned, how long it took, which stand-in
  -- curl processes still run and what is left in the download dir.
  local CHILD = tmp .. "/install-child.lua"
  write_file(CHILD, [==[
local a = vim.json.decode(assert(io.open(vim.env.JNV_CHILD_ARGS, "rb")):read("*a"))
local uv = vim.uv
local I = dofile(a.pack .. "/lua/jupynvim/backend/install.lua")
vim.notify = function() end
local function read(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function alive()
  local n = 0
  for pid in (a.pids and read(a.pids) or ""):gmatch("%d+") do
    if uv.kill(tonumber(pid), 0) == 0 then n = n + 1 end
  end
  return n
end
local function left()
  local t = {}
  for _, f in ipairs(a.dir and vim.fn.glob(a.dir .. "/*", true, true) or {}) do
    local st = uv.fs_stat(f)
    t[#t + 1] = { name = vim.fs.basename(f), size = st and st.size or -1, type = st and st.type or "?" }
  end
  return t
end
-- <dl> in an argument is the child's download dir
local function placed(v)
  if type(v) == "string" then return (v:gsub("<dl>", function() return a.dir end)) end
  if type(v) == "table" then
    local t = {}
    for k, x in pairs(v) do t[k] = placed(x) end
    return t
  end
  return v
end
local out = { state = vim.fn.stdpath("state"), pid = uv.os_getpid(), calls = {} }
for _, c in ipairs(a.calls) do
  if c.mkfifo then vim.fn.system({ "mkfifo", (c.mkfifo:gsub("<pid>", tostring(uv.os_getpid()))) }) end
  local args = placed(c.args or {})
  local t0 = uv.hrtime()
  local r = { pcall(I[c.fn], unpack(args, 1, c.n or #args)) }
  local ms = (uv.hrtime() - t0) / 1e6
  local ret = {}
  for i = 1, 6 do ret[i] = type(r[i]) == "table" and r[i] or tostring(r[i]) end
  out.calls[#out.calls + 1] = { fn = c.fn, ms = ms, ret = ret, alive = alive(), left = left() }
end
local f = assert(io.open(a.out, "wb"))
f:write(vim.json.encode(out))
f:close()
vim.cmd("qa!")
]==])
  local child_n = 0
  -- Run `calls` ({ fn, args } each; <dl> in an argument is the child's
  -- download dir) in a child with `env` added to this one's, stopped by an
  -- alarm after `alarm` seconds. Returns what it wrote (nil when it did not
  -- get there), how it ended and its dir (the stand-ins' pids in <dir>/pids).
  local function install_child(name, calls, env, alarm)
    child_n = child_n + 1
    local dir = ("%s/child/%02d-%s"):format(tmp, child_n, name)
    vim.fn.mkdir(dir .. "/dl", "p")
    write_file(dir .. "/args.json", vim.json.encode({ pack = PACK, calls = calls, out = dir .. "/out.json",
      dir = dir .. "/dl", pids = dir .. "/pids" }))
    local t0 = vim.uv.hrtime()
    local res = REAL_SYSTEM({ "perl", "-e", ("alarm %d; exec @ARGV"):format(alarm), vim.v.progpath, "--headless", "-u", "NONE",
      "-n", "-c", "luafile " .. CHILD, "-c", "cquit 3" }, { text = true, env = vim.tbl_extend("force", {
        JNV_CHILD_ARGS = dir .. "/args.json", JNV_STANDIN_PIDS = dir .. "/pids" }, env or {}) }):wait((alarm + 30) * 1000)
    local s = (vim.uv.hrtime() - t0) / 1e9
    local okj, got = pcall(vim.json.decode, read_file(dir .. "/out.json") or "")
    local how = res.signal == 14 and ("stopped by its %d s alarm"):format(alarm)
      or ("exit %s, signal %s, %.1f s: %s"):format(tostring(res.code), tostring(res.signal), s,
        vim.trim((res.stderr or "") .. (res.stdout or "")):sub(-300))
    return okj and type(got) == "table" and got or nil, how, dir
  end
  -- the low-load limit when the 1-minute load is at most 8, five times it otherwise
  local function limit(ms)
    local l = (vim.uv.loadavg())
    if l <= 8 then return ms, ("low-load limit %g ms"):format(ms) end
    return ms * 5, ("limit %g ms, five times %g ms at load %.2f"):format(ms * 5, ms, l)
  end

  -- curl before 8.4 does not stop a reply of unknown length at
  -- --max-filesize, so a host that streams with no Content-Length would fill
  -- the disk until --max-time, every retry anew. The installer watches the
  -- file itself. The stand-in is a curl that knows no cap at all: it writes
  -- 1 MiB every 10 ms to its -o file without end (256 MiB or 25 s at most),
  -- or in mode "once" a given number of bytes at once and exits 0. Each of the
  -- four downloads stops at its cap, says so, leaves no file and no curl.
  -- The control is the host's own curl against a server that sends chunks
  -- with no length and no end (tests/lib/install/chunked_server.py).
  case("every capped download stops at its cap", function()
    local SBIN = tmp .. "/standin-curl"
    write_file(SBIN .. "/curl", table.concat({
      "#!/usr/bin/env perl",
      "# a stand-in for a curl with no size cap: it writes to its -o file without end",
      "use strict;",
      "my $out;",
      'for (my $i = 0; $i < @ARGV; $i++) { $out = $ARGV[$i + 1] if $ARGV[$i] eq "-o"; }',
      'if (open(my $p, ">>", $ENV{JNV_STANDIN_PIDS})) { print $p "$$\\n"; close $p; }',
      'open(my $f, ">", $out) or exit 23;',
      "binmode $f;",
      'if (($ENV{JNV_STANDIN_MODE} || "") eq "once") { syswrite($f, "x" x $ENV{JNV_STANDIN_BYTES}); close $f; exit 0; }',
      'my $size = $ENV{JNV_STANDIN_CHUNK} || 1048576;',
      'my $pause = $ENV{JNV_STANDIN_PAUSE} || 0.01;',
      'my $chunk = "x" x $size;',
      "my $t0 = time;",
      "for (my $n = 0; $n < 268435456 && time - $t0 < 25; $n += $size) { syswrite($f, $chunk); select(undef, undef, undef, $pause); }",
      "close $f;",
      "exit 0;", "" }, "\n"))
    vim.fn.setfperm(SBIN .. "/curl", "rwxr-xr-x")
    local SPATH = SBIN .. ":" .. vim.env.PATH
    local BASE = "https://mirror.example/jnv"
    local SIG_CAP, ASSET_CAP = 65536, 67108864
    local core_asset = "jupynvim-core-" .. target
    local lim, lim_said = limit(5000)
    -- the reason a call gave: the first string among what it returned
    -- after its verdict
    local function reason(c)
      for i = 3, 6 do
        if type(c.ret[i]) == "string" and c.ret[i]:find("curl: (63)", 1, true) then return c.ret[i] end
      end
      return tostring(c.ret[3])
    end
    local function names(c)
      local t = {}
      for _, f in ipairs(c.left or {}) do t[#t + 1] = ("%s (%s, %d bytes)"):format(f.name, f.type, f.size) end
      return table.concat(t, ", ")
    end
    local rows = {
      { "_fetch_sig", SIG_CAP, { TAG, core_asset, "<dl>/core.sig" } },
      { "fetch_signed", ASSET_CAP, { TAG, core_asset, "<dl>/cached-core", PACK } },
      { "_fetch", ASSET_CAP, { TAG, target, "<dl>/jupynvim-core", VERSION, PACK } },
      { "_fetch_lib", ASSET_CAP, { TAG, HOST_LT, "<dl>/" .. Install.lib_name(), VERSION, PACK } },
    }
    for _, row in ipairs(rows) do
      local fn, cap = row[1], row[2]
      local got, how, dir = install_child("cap-" .. fn, { { fn = fn, args = row[3] } },
        { PATH = SPATH, JUPYNVIM_RELEASE_BASE = BASE }, 30)
      local c = got and got.calls[1]
      local why = c and reason(c) or how
      chk(("%s with a curl that knows no cap: it fails within 5000 ms (%s; %s)"):format(fn,
          c and ("%.0f ms"):format(c.ms) or "no answer", lim_said),
          c ~= nil and c.ret[1] == "true" and c.ret[2] == "false" and c.ms <= lim, c and vim.inspect(c.ret) or how)
      chk(("%s: the reason names the cap of %d bytes"):format(fn, cap),
          c ~= nil and why:find(("curl: (63) stopped by the size watch at "), 1, true) ~= nil
          and why:find((", over its %d-byte cap"):format(cap), 1, true) ~= nil, why)
      chk(("%s: the file is gone, and nothing else is left"):format(fn), c ~= nil and #c.left == 0, c and names(c) or how)
      chk(("%s: the stand-in ran and none is left running"):format(fn),
          c ~= nil and c.alive == 0 and (read_file(dir .. "/pids") or ""):find("%d") ~= nil, c and (c.alive .. " alive") or how)
    end

    -- a reply that ended a byte past its cap before the watch looked
    do
      local got, how = install_child("cap-once", {
        { fn = "_curl", args = { { "curl", "--max-filesize", tostring(SIG_CAP), "-o", "<dl>/once", "https://mirror.example/x.sig" } } },
      }, { PATH = SPATH, JNV_STANDIN_MODE = "once", JNV_STANDIN_BYTES = tostring(SIG_CAP + 1) }, 30)
      local c = got and got.calls[1]
      chk("a reply that ended one byte past its cap between two looks is refused all the same, naming the cap",
          c ~= nil and c.ret[1] == "true" and c.ret[3] == "false" and c.ret[4] == "63"
          and c.ret[2] == ("curl: (63) stopped by the size watch at %d bytes, over its %d-byte cap"):format(SIG_CAP + 1, SIG_CAP),
          c and vim.inspect(c.ret) or how)
      got, how = install_child("cap-exact", {
        { fn = "_curl", args = { { "curl", "--max-filesize", tostring(SIG_CAP), "-o", "<dl>/exact", "https://mirror.example/x.sig" } } },
      }, { PATH = SPATH, JNV_STANDIN_MODE = "once", JNV_STANDIN_BYTES = tostring(SIG_CAP) }, 30)
      c = got and got.calls[1]
      chk("and one of exactly the cap is taken", c ~= nil and c.ret[1] == "true" and c.ret[3] == "true" and c.ret[4] == "0"
          and #c.left == 1 and c.left[1].size == SIG_CAP, c and vim.inspect(c.ret) or how)
      -- a writer of 2 MiB a second is stopped within 1 MiB of its cap
      local over_lim = limit(1048576)
      got, how = install_child("cap-paced", {
        { fn = "_curl", args = { { "curl", "--max-filesize", tostring(SIG_CAP), "-o", "<dl>/paced", "https://mirror.example/x.sig" } } },
      }, { PATH = SPATH, JNV_STANDIN_CHUNK = "65536", JNV_STANDIN_PAUSE = "0.03125" }, 30)
      c = got and got.calls[1]
      local size = c and c.left[1] and c.left[1].size or -1
      chk(("a writer of 2 MiB a second is stopped within 1 MiB past its cap (%d bytes past, at most %d at load %.2f)"):format(
          size - SIG_CAP, over_lim, (vim.uv.loadavg())),
          c ~= nil and c.ret[4] == "63" and size > SIG_CAP and size - SIG_CAP <= over_lim and c.alive == 0,
          c and vim.inspect(c.ret) or how)
    end

    -- the control: the host's curl and a server whose reply has no length
    -- and no end
    do
      local py = vim.env.JNV_KERNEL_PYTHON
      if not py or py == "" or vim.fn.executable(py) ~= 1 then py = vim.fn.exepath("python3") end
      local port, proc
      if py ~= "" then
        proc = REAL_SYSTEM({ "perl", "-e", "alarm 90; exec @ARGV", py, "-I", REPO .. "/tests/lib/install/chunked_server.py",
          "2097152" }, { text = true, stdout = function(_, d)
            if d and not port then port = tonumber(d:match("%d+")) end
          end })
        vim.wait(10000, function() return port ~= nil end, 10)
      end
      chk("control: the endless chunked server answers on a port of 127.0.0.1", port ~= nil,
          py == "" and "no python3 here" or "no port within 10 s")
      if port then
        local url = ("http://127.0.0.1:%d/jnv/%s/%s.sig"):format(port, TAG, core_asset)
        local got, how = install_child("cap-control", {
          { fn = "_curl", args = { { "curl", "-fsS", "--max-time", "20", "--max-filesize", tostring(SIG_CAP), "-o", "<dl>/control", url } } },
        }, nil, 30)
        local c = got and got.calls[1]
        local size = c and c.left[1] and c.left[1].size or -1
        local over_lim = limit(1048576)
        chk(("control: the host's curl against a reply with no length and no end stops at the cap within 5000 ms (%s; %s)")
            :format(c and ("%.0f ms"):format(c.ms) or "no answer", lim_said),
            c ~= nil and c.ret[1] == "true" and c.ret[3] == "false" and c.ret[4] == "63" and c.ms <= lim,
            c and vim.inspect(c.ret) or how)
        chk(("control: its file is at most 1 MiB past the cap (%d bytes, the cap %d, at most %d past it at load %.2f)"):format(
            size, SIG_CAP, over_lim, (vim.uv.loadavg())),
            c ~= nil and size >= 0 and size - SIG_CAP <= over_lim, c and names(c) or how)
      end
      if proc then pcall(proc.kill, proc, 15) end
    end
  end)

  -- The file the installer keeps what it found in (prebuilt_failed.json, in
  -- Neovim's state dir) is read only when it is a regular file, and written
  -- under a name of its own and renamed in. A FIFO at its path would stop
  -- the open that reads it, with Neovim on it, for good: it reads as
  -- nothing kept, and the next verdict replaces it. The same for a FIFO at
  -- the name the write goes through.
  case("a FIFO in the state dir never blocks", function()
    local OLD = tmp .. "/openssh80"   -- the ssh-keygen that cannot check signatures, from the case above
    local function state_of(name)
      local xdg = tmp .. "/fifo-state-" .. name
      vim.fn.mkdir(xdg .. "/nvim/jupynvim", "p")
      return xdg, xdg .. "/nvim/jupynvim/prebuilt_failed.json"
    end
    local lim, lim_said = limit(1000)
    local lt = "lib-" .. HOST_LT.target
    -- read: what known_bad is asked at every first open
    local xdg, kept = state_of("read")
    vim.fn.system({ "mkfifo", kept })
    chk("a FIFO is at prebuilt_failed.json in the case's own state dir", vim.v.shell_error == 0
        and vim.uv.fs_stat(kept).type == "fifo")
    local got, how = install_child("fifo-read", { { fn = "known_bad", args = { TAG, lt, PACK } }, { fn = "_failed_load" } },
      { XDG_STATE_HOME = xdg }, 20)
    local c1, c2 = got and got.calls[1], got and got.calls[2]
    chk("the child's state dir is that one", got ~= nil and got.state == xdg .. "/nvim", got and got.state or how)
    chk(("known_bad with a FIFO there: nothing is known, within 1000 ms (%s; %s)"):format(
        c1 and ("%.0f ms"):format(c1.ms) or "no answer", lim_said),
        c1 ~= nil and c1.ret[1] == "true" and c1.ret[2] == "nil" and c1.ms <= lim, c1 and vim.inspect(c1.ret) or how)
    chk("and what is kept reads as nothing, within 1000 ms", c2 ~= nil and c2.ret[1] == "true"
        and type(c2.ret[2]) == "table" and next(c2.ret[2]) == nil and c2.ms <= lim, c2 and vim.inspect(c2.ret) or how)
    chk("the FIFO is still there: reading replaces nothing", vim.uv.fs_stat(kept).type == "fifo")

    -- write: a verdict found while the FIFO is there (the library refused
    -- under an ssh-keygen that cannot check signatures)
    xdg, kept = state_of("write")
    vim.fn.system({ "mkfifo", kept })
    prep(true)
    got, how = install_child("fifo-write", { { fn = "run_lib", args = { PACK, { no_cargo = true } } },
      { fn = "known_bad", args = { TAG, lt, PACK } } },
      { XDG_STATE_HOME = xdg, PATH = OLD .. ":" .. vim.env.PATH, JUPYNVIM_RELEASE_BASE = NO_RELEASE }, 20)
    c1, c2 = got and got.calls[1], got and got.calls[2]
    local WHY = "signature: cannot be checked here, this ssh-keygen cannot check signatures; "
      .. "OpenSSH 8.1 or newer is needed, and it said: unknown option -- Y"
    chk("a verdict found with a FIFO there: the install answers, refused", c1 ~= nil and c1.ret[1] == "true"
        and c1.ret[2] == "false" and c1.ret[3] == WHY, c1 and vim.inspect(c1.ret) or how)
    local st = vim.uv.fs_stat(kept)
    local okj, t = pcall(vim.json.decode, st and st.type == "file" and read_file(kept) or "")
    local e = okj and type(t) == "table" and t[TAG .. "|" .. lt] or nil
    chk("and a regular file is there now, holding the verdict", st ~= nil and st.type == "file" and type(e) == "table"
        and e.reason == WHY, st and (st.type .. " / " .. vim.inspect(e)) or "nothing there")
    chk("which the next look reads back", c2 ~= nil and c2.ret[2] == WHY, c2 and vim.inspect(c2.ret) or how)
    chk("no temp file is left beside it", #vim.fn.glob(kept .. ".*", false, true) == 0,
        table.concat(vim.fn.glob(kept .. ".*", false, true), " "))

    -- a FIFO at the name the write goes through
    xdg, kept = state_of("temp")
    got, how = install_child("fifo-temp", {
      { fn = "_failed_save", args = { { first = "kept" } } },
      { fn = "_failed_save", args = { { second = "kept" } }, mkfifo = kept .. ".<pid>.tmp" },
      { fn = "_failed_load" } }, { XDG_STATE_HOME = xdg }, 20)
    c1, c2 = got and got.calls[2], got and got.calls[3]
    st = vim.uv.fs_stat(kept)
    chk("a FIFO at the write's own temp name: the write answers, and a regular file holds what was written",
        c1 ~= nil and c1.ret[1] == "true" and st ~= nil and st.type == "file" and c2 ~= nil and type(c2.ret[2]) == "table"
        and c2.ret[2].second == "kept" and c2.ret[2].first == nil, c2 and vim.inspect(c2.ret) or how)
    chk("and nothing is left at the temp name", #vim.fn.glob(kept .. ".*", false, true) == 0,
        table.concat(vim.fn.glob(kept .. ".*", false, true), " "))
    prep(true)
  end)

  case(":JupynvimInstall and the library", function()
    RepoInstall.run = real_run
    fake_binary(final, "0.0.1")
    os.remove(FAILED_JSON); os.remove(LSTAMP)
    vim.fn.system({ "cp", FAKE_LIB, LIBF })   -- one you put there: only force replaces it
    stub_release({ served = tmp .. "/served-core-for-lib", lib = REAL_LIB })
    downloads, lib_downloads = 0, 0
    vim.cmd("JupynvimInstall")
    chk(":JupynvimInstall replaces both the core and the library",
        J._binary_version(final) == VERSION and same_file(LIBF, REAL_LIB)
        and RepoInstall.lib_installed_version(PACK) == VERSION and downloads == 1 and lib_downloads == 1,
        ("core %s, %d + %d downloads"):format(tostring(J._binary_version(final)), downloads, lib_downloads))
    install_stub(VERSION)
    os.remove(final); os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
  end)

  -- The same with the real loader: it looked before the install and found
  -- no library (a :checkhealth, a first use), and its advice is
  -- :JupynvimInstall with no restart. JUPYNVIM_NATIVE points it at the
  -- plugin copy's library place.
  case("a session that found the library missing", function()
    -- An earlier first open may have required the Lua module to ask
    -- plugin_lib_wanted(), which never loads the library; what this case
    -- needs is a loader that has not looked yet.
    local S0 = debug.getregistry().jupynvim_native
    local state0 = S0 and S0.state
    RepoInstall.run = real_run
    fake_binary(final, VERSION)
    os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
    stub_release({ served = tmp .. "/served-core-for-lib", lib = REAL_LIB })
    local prev_env = vim.env.JUPYNVIM_NATIVE
    vim.env.JUPYNVIM_NATIVE = LIBF
    local N = require("jupynvim.native")
    local before, st0 = N.available(), N.status()
    vim.cmd("JupynvimInstall")
    local after, st1 = N.available(), N.status()
    vim.env.JUPYNVIM_NATIVE = prev_env
    install_stub(VERSION)
    chk("the loader found no library before the install (precondition)",
        (state0 == nil or state0 == "unloaded") and before == false and st0.state == "missing",
        vim.inspect({ state0 = state0, st0 = st0 }))
    chk("after :JupynvimInstall this session uses the library, without a restart",
        after == true and st1.state == "ok" and st1.path == LIBF and same_file(LIBF, REAL_LIB),
        ("%s: %s"):format(tostring(st1.state), tostring(st1.reason)))
    os.remove(final); os.remove(LIBF); os.remove(LSTAMP); os.remove(FAILED_JSON)
  end)
end

-- ── cross builds name the backend package ───────────────────────────────
-- core/ is a workspace with the library in it. A cross build of it all
-- would also try the library for musl, a crate type that target drops.
case("cross builds", function()
  local want = { "cargo", "zigbuild", "--release", "--target", "x86_64-unknown-linux-musl",
                 "--package", "jupynvim-core", "--manifest-path", PACK .. "/core/Cargo.toml" }
  local cmd = J._cross_build_cmd("x86_64-unknown-linux-musl")
  chk("a cross build builds the jupynvim-core package only", vim.deep_equal(cmd, want), vim.inspect(cmd))
  local seen = {}
  local real_system, real_systemlist = vim.system, vim.fn.systemlist
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.system = function(argv, _, cb)
    seen[#seen + 1] = argv
    local res = { code = 0, stdout = "", stderr = "" }
    if cb then cb(res) end
    return { wait = function() return res end }
  end
  vim.fn.systemlist = function() return { "aarch64-apple-darwin", "x86_64-unknown-linux-musl" } end
  local ok1, e1 = pcall(J._cross_build_if_stale, "x86_64-unknown-linux-musl")
  local ok2, e2 = pcall(vim.cmd, "JupynvimCrossBuild")
  vim.system, vim.fn.systemlist = real_system, real_systemlist
  chk("the cross build before an upload runs it", ok1 and vim.deep_equal(seen[1], want), tostring(e1) .. " " .. vim.inspect(seen[1]))
  chk(":JupynvimCrossBuild runs it", ok2 and vim.deep_equal(seen[2], want), tostring(e2) .. " " .. vim.inspect(seen[2]))
end)

-- ── :checkhealth jupynvim ────────────────────────────────────────────────
do
  -- :checkhealth finds lua/jupynvim/health.lua through 'runtimepath'
  vim.opt.runtimepath:prepend(REPO)
  local function health()
    vim.cmd("checkhealth jupynvim")
    -- :checkhealth writes its progress to stdout with no newline: end that
    -- line, so a FAIL line after it starts at column 0 (run_all.sh's
    -- spec_out shows the lines that start with FAIL)
    io.write("\n")
    vim.wait(2000, function() return #vim.api.nvim_buf_get_lines(0, 0, -1, false) > 3 end, 20)
    local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    vim.cmd("bwipeout!")
    return text
  end
  J.config.core_path = tmp .. "/nowhere/jupynvim-core"
  local h = health()
  chk("health says when core_path points at nothing",
      h:find("core_path points at no executable", 1, true) ~= nil, h)
  J.config.core_path = nil
  local target0 = Install._detect_targets()[1]
  if target0 then
    vim.fn.mkdir(tmp .. "/state/jupynvim", "p")
    local f = io.open(tmp .. "/state/jupynvim/prebuilt_failed.json", "w")
    f:write(vim.json.encode({ ["v" .. VERSION .. "|" .. target0] = "it does not run here: GLIBC" }))
    f:close()
    h = health()
    chk("health names a prebuilt that was refused, once",
        h:find("prebuilt was refused: it does not run here: GLIBC", 1, true) ~= nil
        and select(2, h:gsub("does not run here", "")) == 1, h)
    os.remove(tmp .. "/state/jupynvim/prebuilt_failed.json")
  end
  if HOST_LT then
    write_file(FAILED_JSON, vim.json.encode({
      [TAG .. "|lib-" .. HOST_LT.target] = "does not load here: needs GLIBC_2.99" }))
    h = health()
    chk("health names this platform's library prebuilt",
        h:find("library prebuilt for this platform: " .. HOST_LT.target, 1, true) ~= nil, h)
    chk("and a library prebuilt that was refused, once",
        h:find(TAG .. " library prebuilt was refused: does not load here: needs GLIBC_2.99", 1, true) ~= nil
        and select(2, h:gsub("does not load here", "")) == 1, h)
    os.remove(FAILED_JSON)
  end
  -- the signature check: whether this machine can check one, against how
  -- many keys, and what to do when it cannot
  h = health()
  chk("health says release downloads are checked, against the plugin's one key",
      h:find("release downloads are checked with ssh-keygen against keys/allowed_signers (1 key)", 1, true) ~= nil, h)
  chk("and that shasum is there for the remote deploy's compare",
      h:find("shasum found, used to compare the backend on remotes", 1, true) ~= nil, h)
  chk("and no longer speaks of SHA256-checked downloads", not h:find("SHA256", 1, true), h)
  write_file(ALLOWED, ALLOWED_TEXT .. "jupynvim-release " .. OTHER_PUB .. " jnv-other\n")
  h = health()
  chk("with two keys it says 2 keys",
      h:find("release downloads are checked with ssh-keygen against keys/allowed_signers (2 keys)", 1, true) ~= nil, h)
  write_file(ALLOWED, ALLOWED_HEADER)
  h = health()
  chk("health says when the plugin lists no release key, and what to do",
      h:find("prebuilt downloads are refused: keys/allowed_signers lists no release key", 1, true) ~= nil
      and h:find("This copy of the plugin ships no release key; build with cargo", 1, true) ~= nil, h)
  write_file(ALLOWED, ALLOWED_HEADER .. "jupynvim-* " .. RELEASE_PUB .. "\n")
  h = health()
  chk("health says which line of keys/allowed_signers it refuses",
      h:find("prebuilt downloads are refused: keys/allowed_signers line %d+: ") ~= nil, h)
  write_file(ALLOWED, ALLOWED_TEXT)
  h = without_keygen(health)
  chk("health says that without ssh-keygen prebuilt downloads are refused, and what to do",
      h:find("prebuilt downloads are refused: ssh-keygen not found; it comes with OpenSSH 8.1 or newer", 1, true) ~= nil
      and h:find("Install OpenSSH 8.1 or newer, or build with cargo: cargo build --release in core/", 1, true) ~= nil, h)
  chk("and that without shasum or sha256sum the remote deploy cannot compare the backend",
      h:find("neither shasum nor sha256sum found: the remote deploy cannot compare or upload the backend", 1, true) ~= nil, h)
  -- an ssh-keygen older than OpenSSH 8.1: the verdict first, then what it
  -- said, so its own words never read as the end of the line
  local OLDKG = tmp .. "/oldkg"
  write_file(OLDKG .. "/ssh-keygen", "#!/bin/sh\necho 'ssh-keygen: unknown option -- Y' >&2\nexit 255\n")
  vim.fn.setfperm(OLDKG .. "/ssh-keygen", "rwxr-xr-x")
  local path0 = vim.env.PATH
  vim.env.PATH = OLDKG .. ":" .. path0
  RepoInstall._sig_reset()
  local okh, hk = pcall(health)
  vim.env.PATH = path0
  RepoInstall._sig_reset()
  chk("health puts the verdict first for an ssh-keygen too old, then what it said, and what to do",
      okh and hk:find("prebuilt downloads are refused: this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer"
        .. " is needed, and it said: ssh-keygen: unknown option -- Y", 1, true) ~= nil
        and hk:find("Install OpenSSH 8.1 or newer, or build with cargo: cargo build --release in core/", 1, true) ~= nil,
      tostring(hk))
  -- a temp dir that cannot be written (a full disk): the self-test could
  -- not run, and the advice is about this machine's temp dir
  local TMPF = tmp .. "/health-tmp-file"
  write_file(TMPF, "a file where the self-test's dir would go\n")
  local real_tempname, tn = vim.fn.tempname, 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.tempname = function()
    tn = tn + 1
    return TMPF .. "/x" .. tn
  end
  RepoInstall._sig_reset()
  local okt, ht = pcall(health)
  vim.fn.tempname = real_tempname
  RepoInstall._sig_reset()
  chk("health says the self-test could not write its files, verdict first, and what to do about the temp dir",
      okt and ht:find("prebuilt downloads are refused: the signature self-test could not write its files in "
        .. TMPF .. "/x", 1, true) ~= nil
        and ht:find("This machine's temp dir cannot be written: free space there, or set TMPDIR to a writable dir", 1, true) ~= nil
        and not ht:find("Install OpenSSH 8.1 or newer", 1, true),
      tostring(ht))
  chk("and the next :checkhealth, with the temp dir writable, says downloads are checked again",
      health():find("release downloads are checked with ssh-keygen against keys/allowed_signers (1 key)", 1, true) ~= nil)
  -- a full tmpfs: the self-test's files are made and stay empty, their
  -- bytes failing only at the flush inside close (ENOSPC). The same verdict
  -- and advice, and nothing remembered: the next :checkhealth, with no
  -- reset in between, says downloads are checked
  local TMPROOT = tmp .. "/health-full"
  vim.fn.mkdir(TMPROOT, "p")
  local real_open, opened = io.open, 0
  tn = 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.tempname = function()
    tn = tn + 1
    return TMPROOT .. "/x" .. tn
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  io.open = function(path, mode)
    if type(path) ~= "string" or path:sub(1, #TMPROOT + 1) ~= TMPROOT .. "/" then return real_open(path, mode) end
    local f, e1, e2 = real_open(path, mode)
    if not f then return f, e1, e2 end
    opened = opened + 1
    local hd = {}
    function hd.write(self) return self end
    function hd.close()
      f:close()
      return nil, path .. ": No space left on device", 28
    end
    return hd
  end
  RepoInstall._sig_reset()
  local okf, hf = pcall(health)
  io.open, vim.fn.tempname = real_open, real_tempname
  chk("health says the self-test could not write its files when they fail at close, and what to do about the temp dir",
      okf and opened > 0 and hf:find("prebuilt downloads are refused: the signature self-test could not write its files in "
        .. TMPROOT .. "/x", 1, true) ~= nil
        and hf:find("This machine's temp dir cannot be written: free space there, or set TMPDIR to a writable dir", 1, true) ~= nil
        and not hf:find("Install OpenSSH 8.1 or newer", 1, true) and not hf:find("cannot check signatures", 1, true),
      tostring(opened) .. " " .. tostring(hf))
  chk("and the next :checkhealth, with no reset, says downloads are checked: nothing was remembered",
      health():find("release downloads are checked with ssh-keygen against keys/allowed_signers (1 key)", 1, true) ~= nil)
  -- a self-test with no answer in time, and one that could not start a
  -- process: neither says anything about the OpenSSH version, so the
  -- advice is to run :checkhealth again
  local SLOWKG = tmp .. "/slowkg"
  write_file(SLOWKG .. "/ssh-keygen", "#!/bin/sh\nexec sleep 5\n")
  vim.fn.setfperm(SLOWKG .. "/ssh-keygen", "rwxr-xr-x")
  local timeout0 = RepoInstall.SIG_TIMEOUT_MS
  vim.env.PATH = SLOWKG .. ":" .. path0
  RepoInstall.SIG_TIMEOUT_MS = 300
  RepoInstall._sig_reset()
  local okn, hn = pcall(health)
  RepoInstall.SIG_TIMEOUT_MS = timeout0
  vim.env.PATH = path0
  RepoInstall._sig_reset()
  chk("health says a self-test with no answer in time is that, and to run :checkhealth again",
      okn and hn:find("prebuilt downloads are refused: ssh-keygen gave no answer within 300 ms", 1, true) ~= nil
        and hn:find("This machine was too busy or its disk too slow for the check: run :checkhealth again", 1, true) ~= nil
        and not hn:find("Install OpenSSH 8.1 or newer", 1, true),
      tostring(hn))
  local real_system = vim.system
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.system = function(cmd, ...)
    -- the self-test's ssh-keygen run: no process can be started for it
    if type(cmd) == "table" and cmd[1] == "/bin/sh" and cmd[2] == "-c"
      and tostring(cmd[3]):find('exec "$0" -Y verify', 1, true) then
      error("EAGAIN: resource temporarily unavailable", 0)
    end
    return real_system(cmd, ...)
  end
  RepoInstall._sig_reset()
  local okp, hp = pcall(health)
  vim.system = real_system
  RepoInstall._sig_reset()
  chk("health says a self-test that could not start a process is that, and to run :checkhealth again",
      okp and hp:find("prebuilt downloads are refused: the signature self-test could not run (ssh-keygen could not start: "
        .. "EAGAIN: resource temporarily unavailable)", 1, true) ~= nil
        and hp:find("This machine could not start a process for the check: run :checkhealth again once it can", 1, true) ~= nil
        and not hp:find("Install OpenSSH 8.1 or newer", 1, true),
      tostring(hp))
  chk("the plugin's allowed_signers is put back", read_file(ALLOWED) == ALLOWED_TEXT)
end

-- ── docs/installation.md's mini.deps example pins the release this copy is ─
do
  local page = table.concat(vim.fn.readfile(REPO .. "/docs/installation.md"), "\n")
  local pin = page:match('checkout%s*=%s*"(v[^"]+)"')
  if VERSION:find("-", 1, true) then
    -- a pre-release: the page keeps pointing at the last stable release
    chk("docs/installation.md's mini.deps checkout is a stable release during a pre-release",
        pin ~= nil and not pin:find("-", 1, true), tostring(pin))
  else
    chk("docs/installation.md's mini.deps checkout is v" .. VERSION, pin == "v" .. VERSION, tostring(pin))
  end
end

-- ── the docs on signed releases and the signed remote deploy ─────────────
-- What docs/installation.md, docs/downloads.md, docs/remote.md and
-- docs/remote-details.md tell a user about the prebuilts, their signatures and
-- the remote deploy, checked against the code where the code decides it:
-- the platforms that get a jupynvim-core prebuilt, the repository the
-- installer downloads from, the manual check (run here, as written, with
-- the real ssh-keygen and this run's release key), the release cache's
-- keep time, the characters core_path takes (asked of the deploy's own
-- check), and every notice those pages quote (its text is in the code
-- that shows it). Text is compared with its line breaks and indents taken
-- as one space, the way Markdown renders them.
do
  local function page(rel) return table.concat(vim.fn.readfile(REPO .. "/" .. rel), "\n") end
  local readme = page("README.md")
  local req, sec = page("docs/installation.md"), page("docs/downloads.md")
  local rem = page("docs/remote.md") .. "\n\n" .. page("docs/remote-details.md")
  local raw = table.concat({ readme, req, sec, rem }, "\n\n")
  local function flat(s) return (tostring(s or ""):gsub("%s+", " ")) end
  local function has(text, phrase) return flat(text):find(phrase, 1, true) ~= nil end
  local function missing(text, phrases)
    local out = {}
    for _, p in ipairs(phrases) do if not has(text, p) then out[#out + 1] = p end end
    return out
  end
  local function present(text, phrases)
    local out = {}
    for _, p in ipairs(phrases) do if has(text, p) then out[#out + 1] = p end end
    return out
  end
  -- the inline code spans of a text, its fenced blocks left out (their
  -- fences would pair up with the spans' backticks)
  local function spans(text)
    local out = {}
    for span in (flat(text):gsub("```.-```", " ")):gmatch("`([^`]+)`") do out[#out + 1] = span end
    return out
  end
  chk("README links docs/installation.md, docs/downloads.md and docs/remote.md, which links docs/remote-details.md",
      readme:find("(docs/installation.md)", 1, true) ~= nil and readme:find("(docs/downloads.md)", 1, true) ~= nil
        and readme:find("(docs/remote.md)", 1, true) ~= nil and rem:find("(remote-details.md)", 1, true) ~= nil)

  -- Requirements: the platforms with a core prebuilt are exactly those the
  -- installer has one for.
  local PLATFORMS = { { "macOS arm64", "Darwin", "arm64" }, { "macOS x86_64", "Darwin", "x86_64" },
                      { "Linux x86_64", "Linux", "x86_64" }, { "Linux arm64", "Linux", "aarch64" } }
  local list = flat(req):match("Prebuilt `jupynvim%-core` binaries are made for ([^;.]+)")
  local wrong = {}
  for _, p in ipairs(PLATFORMS) do
    local made = #as_uname(p[2], p[3], Install._detect_targets) > 0
    local said = list ~= nil and list:find(p[1], 1, true) ~= nil
    if made ~= said then
      wrong[#wrong + 1] = p[1] .. (made and " has a prebuilt the page does not list" or " is listed but has no prebuilt")
    end
  end
  chk("installation.md names exactly the platforms with a jupynvim-core prebuilt (" .. tostring(list) .. ")",
      list ~= nil and #wrong == 0, table.concat(wrong, "; "))
  local m = missing(req, { "OpenSSH 8.1 or newer", "`ssh-keygen`", "no prebuilt is used and cargo builds the backend instead" })
  chk("installation.md: OpenSSH 8.1 or newer checks the signatures, else cargo builds", #m == 0,
      "missing: " .. table.concat(m, " | "))
  local p = present(raw, { "Mac arm64 and Linux x86_64 download a prebuilt", "macOS x86_64 and Linux arm64",
                           "Linux arm64, where `jupynvim-core`" })
  chk("docs no longer says Linux arm64 has no jupynvim-core prebuilt", #p == 0, "still: " .. table.concat(p, " | "))
  local mirror
  for para in (raw .. "\n\n"):gmatch("(.-)\n\n") do
    if para:find("`JUPYNVIM_RELEASE_BASE` points", 1, true) then mirror = flat(para) end
  end
  chk("docs: a JUPYNVIM_RELEASE_BASE mirror must carry each asset's .sig, and SHA256SUMS is not its check",
      mirror ~= nil and mirror:find("`<asset>.sig`", 1, true) ~= nil and mirror:find("SHA256SUMS", 1, true) == nil,
      tostring(mirror))
  chk("docs: dev_core's cross build needs cargo-zigbuild 0.23 or newer", has(rem, "it needs zig and cargo-zigbuild 0.23 or newer"), flat(rem):match("it needs zig[^)]*") or "no such phrase")

  -- Security of the prebuilt binary
  m = missing(sec, { "Ed25519", "protected GitHub environment", "`<asset>.sig`", "`ssh-keygen -Y verify`",
                     "`keys/allowed_signers`", "the release tag", "A missing or bad signature is refused",
                     "older than OpenSSH 8.1", "built from source with cargo", "names the release and what failed",
                     "`SHA256SUMS`", "`SHA256SUMS.sig`", "The installer does not use them",
                     "gh attestation verify <file> --repo sheng-tse/jupynvim", "`valid-before`",
                     "plain line with no option" })
  chk("downloads.md: signatures from a protected environment, ssh-keygen -Y verify against keys/allowed_signers, "
      .. "refusal then cargo or a message, SHA256SUMS for people, attestation, rotation", #m == 0,
      "missing: " .. table.concat(m, " | "))
  -- a library this machine cannot check: said once, with the two ways on
  local unchecked = {
    "On a machine that cannot check signatures at all (an `ssh-keygen` older than OpenSSH 8.1, or none), the library is"
      .. " not downloaded, and the first notebook says so once:"
      .. " `jupynvim: libjupynvim not checked here; build it, or native = false`.",
    "build the library yourself with `cargo build --release` in `core/`, or turn it off with `native = false` in `setup()`",
    "The verdict is kept with the `ssh-keygen` and the `keys/allowed_signers` it was found with, so later sessions say"
      .. " nothing, and the first notebook after either of them changes (an OpenSSH upgrade, for example) checks again.",
    "`:JupynvimInstall` asks again whatever is kept.",
  }
  m = missing(sec, unchecked)
  chk("downloads.md: a library that cannot be checked here is said once, with its line, and the way on is named:"
      .. " cargo build --release in core/, or native = false", #m == 0, "missing: " .. table.concat(m, " | "))
  p = present(raw, { "on the roadmap", "warns and proceeds", "listed in `SHA256SUMS`",
                     "against the release's published `SHA256SUMS`", "`sha256sum` on the machine",
                     "`SHA256SUMS` check applies" })
  chk("docs no longer describes the SHA256SUMS check", #p == 0, "still: " .. table.concat(p, " | "))
  local wf = read_file(REPO .. "/.github/workflows/release.yml") or ""
  local saved_base = vim.env.JUPYNVIM_RELEASE_BASE
  vim.env.JUPYNVIM_RELEASE_BASE = nil
  local default_base = Install._release_base()
  vim.env.JUPYNVIM_RELEASE_BASE = saved_base
  chk("docs' attestation repo is the one the installer downloads from and the workflow attests",
      default_base == "https://github.com/sheng-tse/jupynvim/releases/download"
        and wf:find("actions/attest-build-provenance", 1, true) ~= nil
        and wf:find("gh attestation verify <asset> --repo sheng-tse/jupynvim", 1, true) ~= nil,
      tostring(default_base))

  -- The manual check, run as docs/downloads.md writes it in a directory laid out
  -- like the plugin's, for an asset this run signed: good as it is, refused
  -- once the asset changes or for another release's tag.
  local WANT = "ssh-keygen -Y verify -f keys/allowed_signers -I jupynvim-release -n jupynvim-release-v<version>"
    .. " -s <asset>.sig < <asset>"
  local manual = (sec or ""):match("\n(ssh%-keygen %-Y verify [^\n]*)\n")
  chk("docs give the manual check as one command line: " .. WANT, manual == WANT, tostring(manual))
  if manual then
    local vdir = tmp .. "/readme-verify"
    write_file(vdir .. "/keys/allowed_signers", ALLOWED_TEXT)
    local asset = "jupynvim-core-" .. (target or "x86_64-unknown-linux-musl")
    local apath = vdir .. "/" .. asset
    write_file(apath, "#!/bin/sh\necho jupynvim-core " .. VERSION .. "\n")
    write_file(apath .. ".sig", sign(apath))
    local function run_manual(version)
      local line = manual:gsub("<version>", version):gsub("<asset>", asset)
      return REAL_SYSTEM({ "/bin/sh", "-c", line }, { cwd = vdir, text = true,
        env = { PATH = vim.fs.dirname(KEYGEN) .. ":/usr/bin:/bin" } }):wait(30000)
    end
    local good = ('Good "jupynvim-release-v%s" signature for jupynvim-release with ED25519 key'):format(VERSION)
    local r = run_manual(VERSION)
    chk("docs' manual check verifies a good asset and prints the line the page shows",
        r.code == 0 and starts(r.stdout, good)
          and has(sec, 'Good "jupynvim-release-v<version>" signature for jupynvim-release with ED25519 key'),
        ("exit %s: %s %s"):format(tostring(r.code), tostring(r.stdout), tostring(r.stderr)))
    local rt = run_manual("0.0.1")
    write_file(apath, "#!/bin/sh\necho jupynvim-core " .. VERSION .. " \n")
    local rc = run_manual(VERSION)
    chk("docs' manual check refuses a changed asset and another release's tag",
        rc.code ~= 0 and rt.code ~= 0, ("changed: exit %s, other tag: exit %s"):format(tostring(rc.code), tostring(rt.code)))
  end

  -- Remote workspace: the signed release by default, checked here and on
  -- the remote, own builds by opt-in, core_path as one path, the retry.
  m = missing(rem, { "signed Linux release binary", "checked here", "SHA-256", "OpenSSH 8.1 or newer",
                     "`dev_core = true`", "`local_core", "`:JupynvimCrossBuild`", "never a command line",
                     "`setup_cmd`", "`slurm`",
                     "`:JupynvimConnect` restarts the backend for the alias and tries the download at once, with no restart"
                       .. " of Neovim",
                     "unused for a day",
                     '`stdpath("cache")/jupynvim/release/<tag>/`', "non-ASCII", "quote", "backslash", "backtick",
                     "tab", "newline", "-- TERMINAL --",
                     "dev_core = true, -- upload your own build, not the signed release" })
  chk("remote pages: the signed release checked here and on the remote, dev_core and local_core, core_path one path, "
      .. "the retry by :JupynvimConnect, the cache, the auth split", #m == 0, "missing: " .. table.concat(m, " | "))
  p = present(raw, { "is cross-built (`:JupynvimCrossBuild`) and uploaded to `core_path` automatically",
                     "The Linux backend is cross-built and uploaded on connect" })
  chk("docs no longer says the remote gets a cross build by default", #p == 0, "still: " .. table.concat(p, " | "))
  chk("the release cache keeps another tag's folder for a day, as the page says",
      Install.RELEASE_KEEP_S == 86400, tostring(Install.RELEASE_KEEP_S))

  -- core_path: the characters the page lists are the ones the deploy's
  -- check (_core_path_arg) takes. Its two lists are the backticked runs of single
  -- punctuation characters: the one with + is taken, the one with & refused.
  -- (connect.lua puts its functions on the jupynvim module.)
  local C = require("jupynvim")
  local function arg_of(s)
    if type(C._core_path_arg) ~= "function" then return nil, "no _core_path_arg" end
    return C._core_path_arg(s)
  end
  local function char_list(span)   -- "p p p": single punctuation characters, one space apart
    if #span < 3 or #span % 2 == 0 then return false end
    for i = 1, #span do
      local c = span:sub(i, i)
      if (i % 2 == 1 and not c:find("^%p$")) or (i % 2 == 0 and c ~= " ") then return false end
    end
    return true
  end
  local taken_list, refused_list
  for _, span in ipairs(spans(rem)) do
    if char_list(span) then
      if span:find("+", 1, true) then taken_list = span elseif span:find("&", 1, true) then refused_list = span end
    end
  end
  local function set_of(s)
    local out = {}
    for c in tostring(s or ""):gmatch("%p") do out[c] = true end
    return out
  end
  local said_taken, said_refused = set_of(taken_list), set_of(refused_list)
  local bad = {}
  for b = 33, 126 do
    local c = string.char(b)
    if c:find("%p") then
      local taken = arg_of("~/a" .. c .. "b/jupynvim-core") ~= nil
      if c == "$" then
        if not taken then bad[#bad + 1] = "$NAME refused" end
      elseif taken and not said_taken[c] then bad[#bad + 1] = c .. " is taken but not listed"
      elseif not taken and said_taken[c] then bad[#bad + 1] = c .. " is listed but refused"
      elseif not taken and not said_refused[c] and not ('"\'\\`'):find(c, 1, true) then
        bad[#bad + 1] = c .. " is refused but not named"
      elseif taken and said_refused[c] then bad[#bad + 1] = c .. " is named as refused but taken" end
    end
  end
  for _, s in ipairs({ "~/a\tb/jupynvim-core", "~/a\nb/jupynvim-core" }) do
    if arg_of(s) ~= nil then bad[#bad + 1] = vim.inspect(s) .. " is taken" end
  end
  for _, s in ipairs({ "~/données/jupynvim-core", "~/作業/jupynvim-core" }) do
    if arg_of(s) == nil then bad[#bad + 1] = s .. " is refused" end
  end
  chk(("docs' core_path characters are the deploy's (taken: %s; refused: %s)"):format(tostring(taken_list),
      tostring(refused_list)), taken_list ~= nil and refused_list ~= nil and #bad == 0, table.concat(bad, "; "))
  local _, char_why = arg_of("~/a;b/jupynvim-core")
  local dollar_ok, dollar_bad = {}, {}
  for _, s in ipairs({ "$WORK", "${SCRATCH}", "$WORK[1]", "$WORK:h", "$WORKé", "${SCRATCH:-$HOME}" }) do
    if not has(rem, "`" .. s .. "`") or arg_of(s .. "/jupynvim-core") == nil then dollar_ok[#dollar_ok + 1] = s end
  end
  local dollar_why
  for _, s in ipairs({ "$1", "$$", "$_", "${1}" }) do
    local w, why = arg_of(s .. "/jupynvim-core")
    dollar_why = dollar_why or why
    if not has(rem, "`" .. s .. "`") or w ~= nil or why ~= dollar_why then dollar_bad[#dollar_bad + 1] = s end
  end
  chk("docs' core_path $ forms are the deploy's: taken as it says, refused as it says, with its two notices",
      #dollar_ok == 0 and #dollar_bad == 0 and char_why ~= nil and dollar_why ~= nil
        and has(rem, "`jupynvim: <alias>: " .. tostring(char_why) .. "`")
        and has(rem, "`jupynvim: <alias>: " .. tostring(dollar_why) .. "`"),
      ("not as said: %s | %s; notices %s, %s"):format(table.concat(dollar_ok, " "), table.concat(dollar_bad, " "),
        tostring(char_why), tostring(dollar_why)))
  chk("docs say the remote's sh expands core_path once, and the deploy and the backend's start use that path",
      has(rem, "`/bin/sh` expands it once") and has(rem, "The path it finds is what the deploy writes and the backend's start runs"))
  -- only what the remote's environment has: a shell variable that is not
  -- exported is empty for its /bin/sh
  chk("docs say core_path expands environment variables, and that one not exported is empty there",
      has(rem, "environment variables such as `$HOME`, `$WORK` or `${SCRATCH}`")
        and has(rem, "a shell variable set without `export` is empty there"))
  chk("docs give the forms of a ~ an expansion leaves: ${SCRATCH:-~}, ${SCRATCH:-~/s} and a ~user",
      has(rem, "A `~` that an expansion leaves at the start is expanded as a login shell would")
        and has(rem, "`${SCRATCH:-~}/bin` with no `SCRATCH` is `$HOME/bin`") and has(rem, "`${SCRATCH:-~/s}` is `$HOME/s`")
        and has(rem, "a `~user` from an expansion is that user's home when the remote has such a user"))
  local _, home_why = arg_of("~bob")
  chk("docs' ~user with no / is the deploy's: refused, with its notice",
      home_why ~= nil and home_why ~= char_why and has(rem, "a `~user` with no `/`")
        and has(rem, "`jupynvim: <alias>: " .. tostring(home_why) .. "`"), tostring(home_why))

  -- Every notice the two sections quote is in the code that shows it.
  local function src(name)
    return ((read_file(REPO .. "/lua/jupynvim/" .. name) or ""):gsub('"%s*%.%.%s*"', ""))
  end
  local INSTALL, CONNECT, HEALTH = src("backend/install.lua"), src("backend/connect.lua"), src("health.lua")
  local RECOVER = src("backend/recover.lua")
  local PREFIX = '"jupynvim: %s: %s"'
  local NOTICES = {
    { "jupynvim: libjupynvim not checked here; build it, or native = false", CONNECT,
      { '"jupynvim: libjupynvim not checked here; build it, or native = false"' } },
    { "jupynvim: jupynvim-web not checked here; build it or disable web", src("web/init.lua"),
      { '"jupynvim: jupynvim-web not checked here; build it or disable web"' } },
    { "jupynvim: release downloads cannot be checked here (<why>). Refusing <asset> from <tag>.", INSTALL,
      { "jupynvim: release downloads cannot be checked here (%s). Refusing %s from %s." } },
    { "ssh-keygen not found; it comes with OpenSSH 8.1 or newer", INSTALL,
      { '"ssh-keygen not found; it comes with OpenSSH 8.1 or newer"' } },
    { "this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: <its first line>", INSTALL,
      { '"this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: %s"' } },
    { "ssh-keygen gave no answer within <N> ms", INSTALL, { '"ssh-keygen gave no answer within %d ms"' } },
    { "the signature self-test could not write its files in <dir>", INSTALL,
      { '"the signature self-test could not write its files in " .. dir' } },
    { "jupynvim: <tag> publishes no signature for <asset>. Refusing it.", INSTALL,
      { '"jupynvim: %s publishes no signature for %s. Refusing it."' } },
    { "jupynvim: <asset> from <tag> failed its signature check (<why>). Refusing it.", INSTALL,
      { '"jupynvim: %s from %s failed its signature check (%s). Refusing it."' } },
    { "jupynvim: the signature of <asset> from <tag> could not be downloaded (<why>). Refusing it.", INSTALL,
      { '"jupynvim: the signature of %s from %s could not be downloaded (%s). Refusing it."' } },
    { "could not store <asset> in <dir>: <curl's line>", INSTALL, { '"could not store %s in %s: %s"' } },
    { "jupynvim: could not store <asset>.sig from <tag> in <dir>: <curl's line>. Refusing <asset>.", INSTALL,
      { '"could not store %s.sig from %s in %s: %s"', '"jupynvim: %s. Refusing %s."' } },
    { "jupynvim: could not install the prebuilt jupynvim-core of <tag> (<why>). Run :JupynvimInstall to build it "
        .. "with cargo, or set core_path.", INSTALL,
      { '"jupynvim: could not install the prebuilt jupynvim-core%s (%s). Run :JupynvimInstall to build it with '
          .. 'cargo, or set core_path."', '(" of " .. tag)' } },
    { "jupynvim: no prebuilt jupynvim-core of <tag> could be installed (<why>) and cargo is not on PATH. Install a "
        .. "Rust toolchain and run :JupynvimInstall, or set core_path.", INSTALL,
      { '"jupynvim: no prebuilt jupynvim-core%s could be installed (%s) and cargo is not on PATH. Install a Rust '
          .. 'toolchain and run :JupynvimInstall, or set core_path."', '(" of " .. tag)' } },
    -- a Ctrl-C during the core's download or its signature's stops the install (interrupted_msg)
    { "jupynvim: the download of <asset>.sig from <tag> was interrupted. Refusing <asset>.", INSTALL,
      { '"jupynvim: the download of %s.sig from %s was interrupted. Refusing %s."' } },
    { "jupynvim: the prebuilt jupynvim-core of <tag> was not installed (<why>). Run :JupynvimInstall to install it, "
        .. "or set core_path.", INSTALL,
      { '"jupynvim: the prebuilt jupynvim-core of %s was not installed (%s)"',
        'if opts.no_cargo then return head .. ". Run :JupynvimInstall to install it, or set core_path." end' } },
    { "jupynvim: the prebuilt jupynvim-core of <tag> was not installed (<why>); the install stopped there.", INSTALL,
      { '"jupynvim: the prebuilt jupynvim-core of %s was not installed (%s)"',
        'return head .. "; the install stopped there."' } },
    { "the download of <asset> was interrupted", INSTALL,
      { 'return false, "the download of " .. asset .. " was interrupted", nil, "interrupted"' } },
    { "the download of <asset>.sig was interrupted", INSTALL,
      { 'return false, "the download of " .. asset .. ".sig was interrupted", "interrupted"' } },
    { "jupynvim: signature verified", INSTALL, { '"jupynvim: signature verified"' } },
    { "prebuilt downloads are refused: <why>", HEALTH, { '"prebuilt downloads are refused: " .. why' } },
    { "jupynvim: backend v<version> updated on <alias> (signature checked)", CONNECT,
      { '"jupynvim: backend v%s updated on %s (signature checked)"' } },
    { "jupynvim: backend v<version> updated on <alias> (checksum checked there)", CONNECT,
      { '"jupynvim: backend v%s updated on %s (checksum checked there)"' } },
    { "jupynvim: <alias>: v<version> backend refused: bad signature", CONNECT,
      { PREFIX, '"v%s backend refused: %s"', 'or "bad signature"' } },
    { "jupynvim: <alias>: backend refused", CONNECT, { PREFIX, 'prefix("backend refused")' } },
    { "jupynvim: <alias> refused the backend: <why>", CONNECT, { '"jupynvim: %s refused the backend: %s"' } },
    { "jupynvim: <alias>: backend not checked: ssh-keygen too old", CONNECT,
      { PREFIX, 'prefix("backend not checked: " .. what)', 'and "ssh-keygen too old"' } },
    { "jupynvim: <alias>: backend not checked: could not write temp files", CONNECT,
      { PREFIX, 'prefix("backend not checked: could not write temp files")' } },
    { "jupynvim: <alias>: could not store the backend download; see the log", CONNECT,
      { PREFIX, 'prefix("could not store the backend download; see the log")' } },
    { "jupynvim: <alias>: backend download failed; set dev_core or local_core", CONNECT,
      { PREFIX, '"backend download failed; set dev_core or local_core"' } },
    { "jupynvim: <alias>: backend download failed; :JupynvimConnect retries", CONNECT,
      { PREFIX, 'prefix(earlier and "backend download failed; :JupynvimConnect retries"' } },
    { "jupynvim: <alias>: no signed v<version> backend for <arch>; dev_core uploads yours", CONNECT,
      { PREFIX, 'prefix(("no signed v%s backend for %s; dev_core uploads yours")' } },
    { "jupynvim: downloading the signed v<version> backend for <alias> ...", CONNECT,
      { '"jupynvim: downloading the signed v%s backend for %s ..."' } },
    { "jupynvim: <alias>: <os>: nothing uploaded; local_core uploads yours", CONNECT,
      { PREFIX, 'prefix(("%s: nothing uploaded; local_core uploads yours")' } },
    { "jupynvim: <alias>: <os>: no backend started; local_core uploads yours", CONNECT,
      { PREFIX, 'prefix(("%s: no backend started; local_core uploads yours")' } },
    { "jupynvim: <alias>: no OS or arch from the remote; backend not uploaded", CONNECT,
      { PREFIX, 'prefix("no OS or arch from the remote; backend not uploaded")' } },
    { "jupynvim: <alias>: could not write to core_path; it keeps its backend", CONNECT,
      { PREFIX, 'prefix("could not write to core_path; it keeps its backend")' } },
    { "jupynvim: <alias>: core_path is a bare name; backend not uploaded", CONNECT,
      { PREFIX, 'prefix("core_path is a bare name; backend not uploaded")' } },
    { "jupynvim: <alias>: auto_install is off; no backend started", CONNECT,
      { PREFIX, 'prefix("auto_install is off; no backend started")' } },
    { "jupynvim: <alias>: auto_install is off", CONNECT, { PREFIX, 'prefix("auto_install is off")' } },
    { "jupynvim: auto_install off", CONNECT, { '"jupynvim: auto_install off"' } },
    { "jupynvim-core (<alias>) exited (code=N); auto_install is off", CONNECT,
      { '"jupynvim-core (%s) exited (%s); %s"', 'unsaid = "auto_install is off"' } },
    { "jupynvim: <alias>: signature check interrupted; the next connect retries", CONNECT,
      { PREFIX, 'prefix("signature check interrupted; " .. retry_words())', 'return "the next connect retries"' } },
    { "jupynvim: <alias>: remote check interrupted; the next connect retries", CONNECT,
      { PREFIX, 'prefix("remote check interrupted; " .. retry_words())', 'return "the next connect retries"' } },
    { "jupynvim: <alias>: download interrupted; the next connect retries", CONNECT,
      { PREFIX, 'prefix("download interrupted; " .. retry_words())', 'return "the next connect retries"' } },
    { "jupynvim: <alias>: upload interrupted; the next connect retries", CONNECT,
      { PREFIX, 'prefix("upload interrupted; the next connect retries")' } },
    -- what such a line ends with while a failed download is held back
    { "; :JupynvimConnect retries", CONNECT, { 'return ":JupynvimConnect retries"' } },
    { "jupynvim: <alias>: curl not found; install it or set dev_core", CONNECT,
      { PREFIX, 'prefix("curl not found; install it or set dev_core")' } },
    { "jupynvim: <alias>: the backend deploy failed; see the log", CONNECT,
      { '"jupynvim: %s: the backend deploy failed; see the log"' } },
    { "jupynvim: <alias>: " .. tostring(char_why), CONNECT, { PREFIX } },
    { "jupynvim: <alias>: " .. tostring(dollar_why), CONNECT, { PREFIX } },
    { "jupynvim: <alias>: core_path names a home directory, not a file", CONNECT,
      { PREFIX, 'local UNSAFE_CORE_HOME = "core_path names a home directory, not a file"' } },
    { "jupynvim: <alias>: core_path does not resolve there; backend not uploaded", CONNECT,
      { PREFIX, 'prefix("core_path does not resolve there; backend not uploaded")' } },
    { "jupynvim: <alias>: core_path resolves to a path the remote shell cannot take", CONNECT,
      { PREFIX, 'local UNSAFE_RESOLVED = "core_path resolves to a path the remote shell cannot take"',
        "prefix(UNSAFE_RESOLVED)" } },
    { "jupynvim: authenticate <alias> here; press i if you clicked away", CONNECT,
      { '"jupynvim: authenticate %s here; press i if you clicked away"' } },
    { "authenticate <alias> here; press i to type", CONNECT, { '("authenticate %s here; press i to type")' } },
    { "jupynvim: <alias> connect failed (code=N); :q closes this split", CONNECT,
      { '"jupynvim: %s connect failed (code=%s); :q closes this split"' } },
    -- the forms with no alias, where the alias does not fit (M._notice_forms)
    { "jupynvim: unsupported arch ppc64le", CONNECT,
      { 'prefix("unsupported arch " .. arch)', 'add("jupynvim: " .. short:sub(#p + 1))' } },
    { "jupynvim: backend refused", CONNECT,
      { 'prefix("backend refused")', 'add("jupynvim: " .. short:sub(#p + 1))' } },
    { "jupynvim: now on job 34567890", CONNECT,
      { '("jupynvim: now on %s"):format(brief)', '"job " .. jobid' } },
    -- a backend that exits before it answers, with no notebook open on it (recover.lua, held like any notice)
    { "jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is gone",
      RECOVER, { 'start_failed_remote = "jupynvim: the %s backend could not be started (%s). :JupynvimConnect %s if the'
        .. ' connection is gone"' } },
    { "jupynvim: <alias> did not start; :JupynvimConnect <alias>", RECOVER,
      { '"jupynvim: " .. a .. " did not start; :JupynvimConnect " .. a' } },
    -- the same for an alias in a Slurm job (a slurm string or a :JupynvimUseJob job: recover.lua slurm_alias)
    { "jupynvim: the <alias> backend could not be started (code=N). :JupynvimUseJob <alias> <new jobid> if its job"
        .. " ended, :JupynvimConnect <alias> if the connection is gone", RECOVER,
      { 'start_failed_slurm = "jupynvim: the %s backend could not be started (%s). :JupynvimUseJob %s <new jobid> if'
        .. ' its job ended, :JupynvimConnect %s if the connection is gone"',
        'if slurm_alias(alias) then\n    return with_forms("start_failed_slurm"' } },
    { "jupynvim: <alias> did not start; :JupynvimUseJob <alias> <new jobid>", RECOVER,
      { '"jupynvim: " .. a .. " did not start; :JupynvimUseJob " .. a .. " <new jobid>"' } },
  }
  local quoted, known = {}, {}
  for _, n in ipairs(NOTICES) do known[n[1]] = true end
  for _, text in ipairs({ sec or "", rem or "" }) do
    for _, span in ipairs(spans(text)) do
      if span:find("^jupynvim: ") and not known[span] then quoted[#quoted + 1] = span end
    end
  end
  local nbad = {}
  for _, n in ipairs(NOTICES) do
    if not has((sec or "") .. "\n" .. (rem or ""), "`" .. n[1] .. "`") then
      nbad[#nbad + 1] = "not in the docs: " .. n[1]
    end
    for _, s in ipairs(n[3]) do
      if not n[2]:find(s, 1, true) then nbad[#nbad + 1] = "not in the code: " .. s end
    end
  end
  chk(("docs quote %d notices, each as the code writes it"):format(#NOTICES), #nbad == 0, table.concat(nbad, "\n    "))
  chk("every notice downloads.md and the remote pages quote is one of those", #quoted == 0,
      table.concat(quoted, "\n    "))
  chk("docs: with auto_install = false a connect neither downloads nor uploads the release, and says nothing of it",
      has(rem, "With `auto_install = false` a connect neither downloads nor uploads the release")
        and has(rem, "and says nothing of it (the log has a line)"))
  chk("docs: a backend kept where this user cannot write is said once; once it can be written, the next"
      .. " :JupynvimConnect tries the upload again at once, with the explorer open or not",
      has(rem, "That is said once in a Neovim for each alias, host and `core_path`")
        and has(rem, "Each connect looks again: once the directory can be written, the next `:JupynvimConnect` tries"
          .. " the upload again at once, with the explorer open or not.")
        and not has(raw, "the first use of the backend after it"))
  chk("docs: after it is said, a later connect logs it, with only the check for a directory that cannot be written"
      .. " and the upload's try for one that is full",
      has(rem, "That is said once in a Neovim for each alias, host and `core_path`, and a later connect puts the line in"
          .. " the log: for a directory that cannot be written it spends only the check, and for one that is full (a"
          .. " home over its quota, a full disk) it tries the upload again."))
  chk("docs: with auto_install = false and nothing at core_path, a narrow message line keeps the reason, and the"
      .. " exit of a backend behind a setup_cmd or slurm names it",
      has(rem, "the backend's start says `jupynvim: <alias>: auto_install is off; no backend started`, which on a narrow"
          .. " message line keeps the reason first, for example `jupynvim: <alias>: auto_install is off` or, narrower"
          .. " still, `jupynvim: auto_install off`.")
        and has(rem, "With a `setup_cmd` or `slurm`, which can be what exits, the backend's exit is said with the reason"
          .. " while no backend has answered from that `core_path` since Neovim started or the last"
          .. " `:JupynvimDisconnect`:"
          .. " `jupynvim-core (<alias>) exited (code=N); auto_install is off`."))
  chk("docs: with auto_install = false, once a backend there has answered, a wrapper's exit is said alone, and a"
      .. " start that exits before it answers names :JupynvimUseJob first for an alias in a Slurm job",
      has(rem, "Once one has, such an exit of a backend that was running (a job that has ended) is said alone, as"
          .. " `jupynvim-core (<alias>) exited (code=N)`, and a start that exits before it answers is said alone as a"
          .. " backend that did not start,"
          .. " `jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is"
          .. " gone`, or `jupynvim: <alias> did not start; :JupynvimConnect <alias>` where that does not fit the message"
          .. " line. For an alias whose backend runs in a Slurm job, through `slurm` or `:JupynvimUseJob` (a login node"
          .. " with no `srun`, say), that line names a new job first: `jupynvim: the <alias> backend could not be started"
          .. " (code=N). :JupynvimUseJob <alias> <new jobid> if its job ended, :JupynvimConnect <alias> if the connection"
          .. " is gone`, or a shorter form down to `jupynvim: <alias> did not start; :JupynvimUseJob <alias> <new jobid>`."))
  chk("docs: behind a setup_cmd or slurm the exit is said, and with auto_install = false, which says nothing before,"
      .. " the exit's line names it",
      has(rem, "with one, the exit is said and `:messages` keeps the notice; `auto_install = false` says no notice before"
          .. " it, so there the exit's line names it."))
  -- Each of these sentences is quoted whole: what a remote with no backend
  -- says, and when a failed download is tried again.
  chk("docs: the auto_install paragraph, whole",
      has(rem, "With `auto_install = false` a connect neither downloads nor uploads the release, not even one cached"
          .. " here, and says nothing of it (the log has a line). A backend already at `core_path` goes on running; with"
          .. " none there, the backend's start says `jupynvim: <alias>: auto_install is off; no backend started`, which"
          .. " on a narrow message line keeps the reason first, for example `jupynvim: <alias>: auto_install is off` or,"
          .. " narrower still, `jupynvim: auto_install off`. With a `setup_cmd` or `slurm`, which can be what exits, the"
          .. " backend's exit is said with the reason while no backend has answered from that `core_path` since Neovim"
          .. " started or the last `:JupynvimDisconnect`: `jupynvim-core (<alias>) exited (code=N); auto_install is"
          .. " off`. Once one has, such an exit of a backend that was running (a job that has ended) is said alone, as"
          .. " `jupynvim-core (<alias>) exited (code=N)`, and a start that exits before it answers is said alone as a"
          .. " backend that did not start,"
          .. " `jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is"
          .. " gone`, or `jupynvim: <alias> did not start; :JupynvimConnect <alias>` where that does not fit the message"
          .. " line. For an alias whose backend runs in a Slurm job, through `slurm` or `:JupynvimUseJob` (a login node"
          .. " with no `srun`, say), that line names a new job first: `jupynvim: the <alias> backend could not be started"
          .. " (code=N). :JupynvimUseJob <alias> <new jobid> if its job ended, :JupynvimConnect <alias> if the connection"
          .. " is gone`, or a shorter form down to `jupynvim: <alias> did not start; :JupynvimUseJob <alias> <new jobid>`."
          .. " `dev_core` and `local_core` are a build you asked for, so they still go up."))
  chk("docs: with auto_install = false, the exit of a backend behind a setup_cmd or slurm names the reason while"
      .. " none has answered from that core_path: the sentence, whole",
      has(rem, "With a `setup_cmd` or `slurm`, which can be what exits, the backend's exit is said with the reason"
          .. " while no backend has answered from that `core_path` since Neovim started or the last"
          .. " `:JupynvimDisconnect`: `jupynvim-core (<alias>) exited (code=N); auto_install is off`."))
  chk("docs: with no ssh master no deploy runs, so a remote with no backend says only that its backend could not be"
      .. " started, auto_install on or off: the sentence, whole",
      has(rem, "With no ssh master (a key login before any `:JupynvimConnect <alias>`, or after the master has gone) no"
          .. " deploy runs: a remote with no backend says only that its backend could not be started"
          .. " (`jupynvim: the <alias> backend could not be started (code=N). :JupynvimConnect <alias> if the connection is"
          .. " gone`), with `auto_install` on or off, and nothing is downloaded, uploaded or tried again until"
          .. " `:JupynvimConnect <alias>`."))
  chk("docs: a failed release download is not tried again for 60 s by a connect not asked for, and is tried again"
      .. " 60 s after it over a live ssh master: the sentences, whole",
      has(rem, "A release download that fails,"
          .. " `jupynvim: <alias>: backend download failed; set dev_core or local_core`, is not tried again for 60 s by"
          .. " a connect you did not ask for, the one that opening a remote file, a search or the explorer's first use"
          .. " makes while no backend is running for the alias, since a host that drops packets would hold the editor"
          .. " for about 46 s each time: such a connect says"
          .. " `jupynvim: <alias>: backend download failed; :JupynvimConnect retries` at once. Such a connect 60 s after"
          .. " the failure, over a live ssh master, tries the download again. While a backend is running for the alias,"
          .. " those actions use it and try nothing."))
  chk("docs: :JupynvimConnect restarts the backend for the alias and tries the download at once, and the kernels"
      .. " that backend runs end, also after a login again: the sentence, whole",
      has(rem, "`:JupynvimConnect` restarts the backend for the alias and tries the download at once, with no restart of"
          .. " Neovim; the kernels that backend runs end, also when the command has to log in again while that backend"
          .. " still runs on a connection of its own."))
  chk("docs: a Ctrl-C during the deploy is not remembered, and while a failed download is held back its line"
      .. " names :JupynvimConnect as what retries: the sentences, whole",
      has(rem, "A Ctrl-C during the deploy is not remembered:"
          .. " `jupynvim: <alias>: remote check interrupted; the next connect retries`,"
          .. " `jupynvim: <alias>: download interrupted; the next connect retries`,"
          .. " `jupynvim: <alias>: signature check interrupted; the next connect retries` or"
          .. " `jupynvim: <alias>: upload interrupted; the next connect retries`. While a failed download is held"
          .. " back for its 60 s, such a line ends `; :JupynvimConnect retries` instead: a connect you did not ask"
          .. " for would skip the download until then."))

  -- The requirements and the setup examples
  m = missing(readme, { "`curl` and `ssh-keygen`" })
  chk("README requirements name the two tools the installer needs", #m == 0, "missing: " .. table.concat(m, " | "))
  local init = read_file(REPO .. "/lua/jupynvim/init.lua") or ""
  chk("init.lua's remote example shows dev_core",
      init:find("--       -- dev_core = true,  -- upload your own build, not the signed release\n", 1, true) ~= nil)
end

-- No run asked the release for SHA256SUMS: the signature of each asset is
-- what proves its bytes.
do
  local sums = {}
  for _, u in ipairs(ever_urls) do if u:find("SHA256SUMS", 1, true) then sums[#sums + 1] = u end end
  chk(("nothing asks for SHA256SUMS (%d requests)"):format(#ever_urls), #ever_urls > 0 and #sums == 0,
      table.concat(sums, " "))
end

-- ── the web engine's helper (jupynvim-web): the helpers of I1 to I12 ─────
-- The installer fetches jupynvim-web with the core and the library: the
-- same release and the same signature check (a helper whose signature does
-- not verify, or that this machine cannot check, is refused like the
-- library), then a run of its --version before the rename. The helpers
-- served here are shell scripts that answer --version, and the stub
-- release serves each with its signature (opts.web, opts.web_sig). I13
-- holds the installer's sources to it.
local function web_reset()
  os.remove(WEBF); os.remove(WSTAMP); os.remove(FAILED_JSON)
  vim.fn.delete(PACK .. "/core/target/release/.fingerprint", "rf")
  os.remove(PACK .. "/core/target/release/.jupynvim-installed")
  downloads, lib_downloads, lib_fetched, last_lib_out, all_urls = 0, 0, {}, nil, {}
  sig_downloads = 0
  web_downloads, web_fetched, last_web_out = 0, {}, nil
end
-- no download, no signature and no half-written stamp left beside the helper
local function no_web_partial()
  return #vim.fn.glob(WEBF .. ".download*", false, true) == 0 and #vim.fn.glob(WSTAMP .. ".*", false, true) == 0
end
local function fp_of(p)
  local st = vim.uv.fs_stat(p)
  return st and ("%d:%d:%d"):format(st.size, st.mtime.sec, st.mtime.nsec) or "none"
end
local function write_web_stamp(version) write_file(WSTAMP, version .. "\n" .. fp_of(WEBF) .. "\n") end
local function host_wt() return type(Install._web_target) == "function" and Install._web_target() or nil end
local function web_bad()
  local t = host_wt()
  return t and Install.known_bad(TAG, "web-" .. t.target, PACK) or nil
end
-- What is kept of the helper in prebuilt_failed.json, as it is written.
local function web_kept()
  local t = host_wt()
  local okd, all = pcall(vim.json.decode, read_file(FAILED_JSON) or "{}")
  return t and okd and type(all) == "table" and all[TAG .. "|web-" .. t.target] or nil
end
-- A PATH with the tools the headless Chrome fetch runs here (curl, which is
-- never stubbed there, cp, chmod, sh and, on macOS, xattr), and neither
-- shasum nor sha256sum.
local NOHASH = links_dir("nohash", { "cp", "chmod", "sh", "xattr", "curl" })
local function without_hash_tools(fn)
  local prev = vim.env.PATH
  vim.env.PATH = NOHASH
  local ok, a, b, c = pcall(fn)
  vim.env.PATH = prev
  if not ok then error(a, 0) end
  return a, b, c
end
local served_wc = tmp .. "/served-core-for-web"
fake_binary(served_wc, VERSION)
local WEB_MARK = tmp .. "/web-ran"
local served_web = tmp .. "/served-web"
fake_web(served_web, VERSION, WEB_MARK)

case("I1 web_needs_install", function()
  for _, e in ipairs(LIB_EXPECT) do
    local t = as_uname(e[1], e[2], function() return Install._web_target() end)
    chk(("I1 %s %s gets the jupynvim-web-%s prebuilt"):format(e[1], e[2], e[3]),
        type(t) == "table" and t.target == e[3] and Install._web_asset(t) == "jupynvim-web-" .. e[3], vim.inspect(t))
  end
  chk("I1 Plan9 mips gets no web prebuilt", as_uname("Plan9", "mips", function() return Install._web_target() end) == nil)
  local all = {}
  for _, t in ipairs(Install._web_targets_all()) do all[#all + 1] = t.target end
  chk("I1 the release publishes four web prebuilts, the library's targets", vim.deep_equal(all, {
    "aarch64-apple-darwin", "x86_64-apple-darwin", "x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu" }),
    table.concat(all, ", "))
  chk("I1 the helper is installed next to jupynvim-core", Install.web_path(PACK) == WEBF, tostring(Install.web_path(PACK)))
  web_reset()
  local need, why = Install.web_needs_install(PACK, VERSION)
  chk("I1 missing: it needs an install", need == true and why == "missing", tostring(why))
  fake_web(WEBF, VERSION)
  need, why = Install.web_needs_install(PACK, VERSION)
  chk("I1 user-owned: a helper with no stamp is one you put there, left alone", need == false
      and why == "a helper you put there", tostring(why))
  write_web_stamp(VERSION)
  need, why = Install.web_needs_install(PACK, VERSION)
  chk("I1 current: the installer's helper of this version needs nothing", need == false
      and why == "v" .. VERSION .. " is installed" and Install.web_installed_version(PACK) == VERSION, tostring(why))
  write_web_stamp("0.0.1")
  need, why = Install.web_needs_install(PACK, VERSION)
  chk("I1 stale: an older release's helper needs an install", need == true
      and why == "is v0.0.1, the plugin is v" .. VERSION, tostring(why))
  write_web_stamp(VERSION)
  local f = assert(io.open(WEBF, "a")); f:write("# changed\n"); f:close()
  need, why = Install.web_needs_install(PACK, VERSION)
  chk("I1 a helper changed after its install (the stamp does not match) needs one", need == true
      and Install.web_installed_version(PACK) == nil, tostring(why))
  web_reset()
  vim.fn.mkdir(PACK .. "/core/target/release/.fingerprint", "p")
  need, why = Install.web_needs_install(PACK, VERSION)
  chk("I1 cargo-built: a tree cargo builds is never downloaded over", need == false
      and why == "a cargo build of yours builds it", tostring(why))
  web_reset()
  need, why = as_uname("Plan9", "mips", function() return Install.web_needs_install(PACK, VERSION) end)
  chk("I1 a platform with no web prebuilt needs none", need == false and tostring(why):find("no web engine prebuilt", 1, true),
      tostring(why))
end)

case("I2 a signed helper", function()
  local wt = host_wt()
  local asset = "jupynvim-web-" .. wt.target
  web_reset(); os.remove(WEB_MARK)
  stub_release({ served = served_wc, web = served_web })
  -- the gate: whether signatures can be checked here is asked before
  -- anything is downloaded
  local real_ready, asked = Install.sig_ready, {}
  ---@diagnostic disable-next-line: duplicate-set-field
  Install.sig_ready = function(...)
    asked[#asked + 1] = #all_urls
    return real_ready(...)
  end
  local notes, ok, res = capture(function() return Install._fetch_web(TAG, wt, WEBF, VERSION, PACK) end)
  Install.sig_ready = real_ready
  chk("I2 it is installed", ok and res == true and same_file(WEBF, served_web) and web_downloads == 1,
      ("%s %s / %d downloads / %s"):format(tostring(ok), tostring(res), web_downloads, vim.inspect(notes)))
  chk("I2 the gate comes before the download: signatures were asked about with nothing requested yet",
      asked[1] == 0, vim.inspect(asked))
  chk("I2 one download and its signature beside it, one request each", web_downloads == 1 and sig_downloads == 1
      and vim.deep_equal(all_urls, { NO_RELEASE .. "/" .. TAG .. "/" .. asset, NO_RELEASE .. "/" .. TAG .. "/" .. asset .. ".sig" }),
      table.concat(all_urls, " "))
  chk("I2 with mode 755 (it was served without the execute bit)", vim.fn.getfperm(WEBF) == "rwxr-xr-x",
      vim.fn.getfperm(WEBF))
  chk("I2 stamped with the version and the file's size and mtime", read_file(WSTAMP) == VERSION .. "\n" .. fp_of(WEBF) .. "\n",
      tostring(read_file(WSTAMP)))
  chk("I2 probed: the download was run with --version once", read_file(WEB_MARK) == "--version\n", tostring(read_file(WEB_MARK)))
  chk("I2 under a name of its own, none left behind", last_web_out == WEBF .. ".download." .. vim.fn.getpid()
      and no_web_partial(), tostring(last_web_out))
  chk("I2 the asset is jupynvim-web-<target> of the plugin's tag", vim.deep_equal(web_fetched, { wt.target })
      and all_urls[1]:sub(-#("/" .. TAG .. "/" .. asset)) == "/" .. TAG .. "/" .. asset, table.concat(all_urls, " "))
  chk("I2 with no WARN or ERROR", #at_level(notes, vim.log.levels.WARN) == 0 and #at_level(notes, vim.log.levels.ERROR) == 0,
      vim.inspect(notes))
  web_reset(); os.remove(WEB_MARK)
  stub_release({ served = served_wc, web = served_web })
  local n2, ok2, done2, why2 = capture(function() return Install.run_web(PACK, {}) end)
  chk("I2 run_web installs it and says so", ok2 and done2 == true and same_file(WEBF, served_web)
      and noted(n2, vim.log.levels.INFO, "jupynvim: jupynvim-web " .. wt.target .. " installed")
      and #at_level(n2, vim.log.levels.WARN) == 0 and #at_level(n2, vim.log.levels.ERROR) == 0,
      tostring(why2) .. vim.inspect(n2))
  chk("I2 then the helper needs nothing", Install.web_needs_install(PACK, VERSION) == false)
  web_downloads, sig_downloads = 0, 0
  capture(function() return Install.run_web(PACK, {}) end)
  chk("I2 so the next run_web fetches nothing", web_downloads == 0 and sig_downloads == 0,
      web_downloads .. " downloads, " .. sig_downloads .. " signatures")
end)

case("I3 a helper whose signature does not verify", function()
  local wt = host_wt()
  local asset = "jupynvim-web-" .. wt.target
  local refused = "signature: " .. asset .. " from " .. TAG .. " failed its signature check ("
  for _, c in ipairs({ { "other", "signed by a key the plugin does not list" },
                       { "tampered", "changed after it was signed" },
                       { "replay", "signed for another release" } }) do
    local how, label = c[1], "I3 " .. c[2] .. ": "
    web_reset(); os.remove(WEB_MARK)
    stub_release({ served = served_wc, web = served_web, web_sig = how })
    local notes, ok, done, why = capture(function() return Install.run_web(PACK, { force = true }) end)
    local errors = at_level(notes, vim.log.levels.ERROR)
    chk(label .. "it is refused and deleted", ok and done == false and starts(why, refused)
        and web_downloads == 1 and sig_downloads == 1 and not exists(WEBF) and not exists(WSTAMP) and no_web_partial(),
        tostring(why))
    chk(label .. "one ERROR notice, in the library's words", #errors == 1
        and starts(errors[1], "jupynvim: " .. asset .. " from " .. TAG .. " failed its signature check (")
        and errors[1]:sub(-#"). Refusing it.") == "). Refusing it.", vim.inspect(notes))
    chk(label .. "and run_web says only the web engine needs it", noted(notes, vim.log.levels.WARN,
        "jupynvim: jupynvim-web not installed (" .. refused) and noted(notes, vim.log.levels.WARN,
        "); only the web engine needs it"), vim.inspect(at_level(notes, vim.log.levels.WARN)))
    chk(label .. "never run", not exists(WEB_MARK), tostring(read_file(WEB_MARK)))
    chk(label .. "and not remembered", web_bad() == nil and web_kept() == nil, vim.inspect(web_kept()))
  end
  -- an installed helper stays as it was
  web_reset(); os.remove(WEB_MARK)
  fake_web(WEBF, "0.0.1"); write_web_stamp("0.0.1")
  local before, stamp0 = read_file(WEBF), read_file(WSTAMP)
  stub_release({ served = served_wc, web = served_web, web_sig = "other" })
  local _, ok, done = capture(function() return Install.run_web(PACK, {}) end)
  chk("I3 a refused update leaves the installed helper and its stamp untouched", ok and done == false
      and web_downloads == 1 and read_file(WEBF) == before and read_file(WSTAMP) == stamp0 and no_web_partial()
      and not exists(WEB_MARK))
  -- the refusal's shorter forms, for a narrow message line
  chk("I3 the refusal's forms name jupynvim-web, each whole",
      vim.deep_equal(Install._refused_forms(asset, "bad"), { "jupynvim: jupynvim-web download refused: bad signature",
        "jupynvim: jupynvim-web download refused", "jupynvim: jupynvim-web refused" })
      and vim.deep_equal(Install._refused_forms(asset, "missing"), { "jupynvim: jupynvim-web download refused: no signature",
        "jupynvim: jupynvim-web download refused", "jupynvim: jupynvim-web refused" })
      and vim.deep_equal(Install._refused_forms(asset, "network"), { "jupynvim: jupynvim-web download refused: could not be checked",
        "jupynvim: jupynvim-web download refused", "jupynvim: jupynvim-web refused" })
      and Install._refused_forms(asset, "unchecked")[1] == "jupynvim: jupynvim-web download refused: not checked here",
      vim.inspect(Install._refused_forms(asset, "bad")))
  web_reset()
end)

case("I4 a helper that cannot be checked", function()
  local wt = host_wt()
  local asset = "jupynvim-web-" .. wt.target
  -- the release publishes no signature for it
  web_reset(); os.remove(WEB_MARK)
  stub_release({ served = served_wc, web = served_web, web_sig = "missing" })
  local notes, ok, done, why = capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I4 no .sig published: refused (no signature)", ok and done == false
      and why == "signature: " .. TAG .. " publishes no signature for " .. asset
      and web_downloads == 1 and sig_downloads == 1 and not exists(WEBF) and no_web_partial() and not exists(WEB_MARK),
      tostring(why))
  chk("I4 with the ERROR notice", noted(notes, vim.log.levels.ERROR,
      "jupynvim: " .. TAG .. " publishes no signature for " .. asset .. ". Refusing it.")
      and #at_level(notes, vim.log.levels.ERROR) == 1, vim.inspect(notes))
  chk("I4 and not remembered", web_bad() == nil and web_kept() == nil, vim.inspect(web_kept()))
  -- its signature's download fails
  local CURL6 = "curl: (6) Could not resolve host: mirror.example"
  web_reset()
  stub_release({ served = served_wc, web = served_web, web_sig = CURL6 })
  local n2, ok2, done2, why2 = capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I4 the .sig download failing: refused (could not be checked)", ok2 and done2 == false
      and why2 == "signature: " .. asset .. ".sig from " .. TAG .. " could not be downloaded (" .. CURL6 .. ")"
      and not exists(WEBF) and no_web_partial() and not exists(WEB_MARK), tostring(why2))
  chk("I4 with the ERROR notice", noted(n2, vim.log.levels.ERROR, "jupynvim: the signature of " .. asset .. " from " .. TAG
      .. " could not be downloaded (" .. CURL6 .. "). Refusing it."), vim.inspect(n2))
  chk("I4 and not remembered", web_bad() == nil and web_kept() == nil, vim.inspect(web_kept()))
  -- no ssh-keygen: nothing is downloaded, and the verdict is kept with the
  -- ssh-keygen and release keys it was found with
  local NOKEY = "signature: cannot be checked here, ssh-keygen not found; it comes with OpenSSH 8.1 or newer"
  web_reset()
  stub_release({ served = served_wc, web = served_web })
  local n3, ok3, done3, why3 = capture(function()
    return without_keygen(function() return Install.run_web(PACK, { force = true }) end)
  end)
  chk("I4 no ssh-keygen: refused before any download", ok3 and done3 == false and why3 == NOKEY
      and web_downloads == 0 and sig_downloads == 0 and #all_urls == 0 and not exists(WEBF) and no_web_partial(),
      tostring(why3) .. " / " .. table.concat(all_urls, " "))
  chk("I4 with the ERROR notice that downloads cannot be checked here", noted(n3, vim.log.levels.ERROR,
      "jupynvim: release downloads cannot be checked here (ssh-keygen not found; it comes with OpenSSH 8.1 or newer). Refusing "
      .. asset .. " from " .. TAG .. "."), vim.inspect(n3))
  local kept = web_kept()
  chk("I4 remembered with the ssh-keygen and release keys it was found with", type(kept) == "table"
      and kept.reason == NOKEY and type(kept.ident) == "string" and starts(kept.ident, "none\n"), vim.inspect(kept))
  local n4, ok4, done4, why4 = capture(function()
    return without_keygen(function() return Install.run_web(PACK, {}) end)
  end)
  chk("I4 while they stay, run_web does not ask again", ok4 and done4 == false and why4 == NOKEY and #all_urls == 0
      and #at_level(n4, vim.log.levels.ERROR) == 0, tostring(why4) .. vim.inspect(n4))
  local _, ok5, done5, why5 = capture(function() return Install.run_web(PACK, {}) end)
  chk("I4 once the identity changes (an ssh-keygen is there) it is asked again at once, and installed",
      ok5 and done5 == true and web_downloads == 1 and same_file(WEBF, served_web) and web_kept() == nil,
      tostring(why5) .. " / " .. vim.inspect(web_kept()))
  -- a Ctrl-C during the download (what vim.fn.system leaves in
  -- v:shell_error) is not a release that failed anything: nothing is kept
  for _, c in ipairs({
    { "the download", "/" .. asset, "the download of " .. asset .. " was interrupted", false },
    { "the signature's download", "/" .. asset .. ".sig", "the download of " .. asset .. ".sig was interrupted", true },
  }) do
    web_reset(); os.remove(WEB_MARK)
    stub_release({ served = served_wc, web = served_web })
    local curl_stub = Install._curl
    ---@diagnostic disable-next-line: duplicate-set-field
    Install._curl = function(args)
      if args[#args]:sub(-#c[2]) == c[2] then return "", false, -2, true end
      return curl_stub(args)
    end
    local ni, oki, donei, whyi = capture(function() return Install.run_web(PACK, { force = true }) end)
    Install._curl = curl_stub
    chk("I4 a Ctrl-C during " .. c[1] .. ": interrupted, nothing kept", oki and donei == false and whyi == c[3]
        and not exists(WEBF) and not exists(WSTAMP) and no_web_partial() and not exists(WEB_MARK)
        and web_bad() == nil and web_kept() == nil, tostring(whyi))
    local errs = at_level(ni, vim.log.levels.ERROR)
    chk("I4 and " .. (c[4] and "the notice says the signature's download was interrupted" or "no ERROR notice: no release failed anything"),
        (c[4] and #errs == 1 and errs[1] == "jupynvim: the download of " .. asset .. ".sig from " .. TAG
          .. " was interrupted. Refusing " .. asset .. ".") or (not c[4] and #errs == 0), vim.inspect(ni))
  end
  -- a download that fails, and one curl could not store here: said with
  -- curl's own line, and neither is remembered
  web_reset()
  stub_release({ served = served_wc, web = served_web, web_fail = CURL6 .. "\n" .. CURL6 })
  local _, ok6, done6, why6 = capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I4 a download that fails says curl's last line, and is not remembered", ok6 and done6 == false
      and why6 == "download failed (" .. CURL6 .. ")" and web_bad() == nil and no_web_partial(), tostring(why6))
  web_reset()
  local CURL23 = "curl: (23) Failure writing output to destination"
  stub_release({ served = served_wc, web = served_web, web_fail = CURL23 })
  local _, ok7, done7, why7 = capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I4 a download curl could not store here says where, and is not remembered", ok7 and done7 == false
      and why7 == "could not store " .. asset .. " in " .. vim.fs.dirname(WEBF) .. ": " .. CURL23
      and web_bad() == nil and no_web_partial(), tostring(why7))
  web_reset()
  stub_release({ served = served_wc, web = served_web })
  local quiet_stub = Install._curl
  ---@diagnostic disable-next-line: duplicate-set-field
  Install._curl = function(args)
    if args[#args]:sub(-#asset - 1) == "/" .. asset then return "", false, 7 end
    return quiet_stub(args)
  end
  local _, ok8, done8, why8 = capture(function() return Install.run_web(PACK, { force = true }) end)
  Install._curl = quiet_stub
  chk("I4 a download that fails with nothing printed says curl's exit code", ok8 and done8 == false
      and why8 == "download failed (curl exit 7)" and web_bad() == nil and no_web_partial(), tostring(why8))
  -- A verdict kept with an identity belongs to the plugin copy whose keys
  -- it was found with: run_web for another copy reads it with that copy's
  -- keys, not with those of the copy this installer file sits in.
  web_reset()
  local PACK2 = tmp .. "/pack-other-keys"
  vim.fn.mkdir(PACK2 .. "/core/target/release", "p")
  vim.fn.mkdir(PACK2 .. "/keys", "p")
  write_file(PACK2 .. "/core/Cargo.toml", read_file(PACK .. "/core/Cargo.toml"))
  write_file(PACK2 .. "/keys/allowed_signers", ALLOWED_HEADER .. "jupynvim-release " .. OTHER_PUB .. " other\n")
  local ident2 = (Install._sig_identity(PACK2))
  write_file(FAILED_JSON, vim.json.encode({ [TAG .. "|web-" .. wt.target] = { reason = NOKEY, ident = ident2 } }))
  stub_release({ served = served_wc, web = served_web })
  local _, ok9, done9, why9 = capture(function() return Install.run_web(PACK2, {}) end)
  chk("I4 a verdict kept with another plugin copy's keys holds for that copy: run_web there asks for nothing",
      ident2 ~= (Install._sig_identity(PACK)) and ok9 and done9 == false and why9 == NOKEY and web_downloads == 0
      and #all_urls == 0, tostring(why9) .. " / " .. table.concat(all_urls, " "))
  vim.fn.delete(PACK2, "rf")
  web_reset()
end)

case("I5 a helper of another version, or one that does not run", function()
  local wt = host_wt()
  web_reset()
  local other = tmp .. "/served-web-old"
  fake_web(other, "0.0.1")
  stub_release({ served = served_wc, web = other })
  local _, ok, done, why = capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I5 another version is refused", ok and done == false and why == "it is v0.0.1, not v" .. VERSION
      and not exists(WEBF) and no_web_partial(), tostring(why))
  chk("I5 and remembered for this tag", web_bad() == "it is v0.0.1, not v" .. VERSION, tostring(web_bad()))
  web_downloads = 0
  capture(function() return Install.run_web(PACK, {}) end)
  chk("I5 so run_web does not fetch it again", web_downloads == 0, web_downloads .. " downloads")
  capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I5 :JupynvimInstall (force) tries again", web_downloads == 1, web_downloads .. " downloads")
  web_reset()
  local broken = tmp .. "/served-web-broken"
  broken_binary(broken)
  stub_release({ served = served_wc, web = broken })
  local _, okb, doneb, whyb = capture(function() return Install.run_web(PACK, { force = true }) end)
  chk("I5 one that does not run here is refused, naming why", okb and doneb == false
      and tostring(whyb):find("does not run here", 1, true) ~= nil and tostring(whyb):find("GLIBC", 1, true) ~= nil
      and not exists(WEBF), tostring(whyb))
  chk("I5 and remembered", tostring(web_bad()):find("does not run here", 1, true) ~= nil, tostring(web_bad()))
  -- the release that does not publish it: remembered for a day
  web_reset()
  stub_release({ served = served_wc })
  local nn, okn, donen, whyn = capture(function() return Install.run_web(PACK, {}) end)
  chk("I5 a release without the helper: not published, remembered for a day", okn and donen == false
      and whyn == "not published in " .. TAG and web_bad() == "not published in " .. TAG
      and type(web_kept()) == "table" and web_kept().ttl == 86400 and sig_downloads == 0, tostring(whyn))
  chk("I5 and that is a WARN, never an ERROR", #at_level(nn, vim.log.levels.ERROR) == 0 and noted(nn, vim.log.levels.WARN,
      "jupynvim: jupynvim-web not installed (not published in " .. TAG .. "); only the web engine needs it"), vim.inspect(nn))
  web_reset()
end)

case("I6 M.run installs the helper with the core and the library", function()
  local wt = host_wt()
  local asset = "jupynvim-web-" .. wt.target
  web_reset(); os.remove(final); os.remove(LIBF); os.remove(LSTAMP)
  stub_release({ served = served_wc, lib = HOST_LT and REAL_LIB or nil, web = served_web })
  local _, ok, res = capture(function() return Install.run({ path = PACK }) end)
  chk("I6 M.run installs the core and the web helper", ok and res == true and vim.fn.executable(final) == 1
      and same_file(WEBF, served_web) and Install.web_installed_version(PACK) == VERSION, tostring(res))
  -- the first-use core install (lib_later) leaves the library and the helper to their own first use
  web_reset(); os.remove(final)
  stub_release({ served = served_wc, web = served_web })
  capture(function() return Install.run({ path = PACK }, { no_cargo = true, lib_later = true }) end)
  chk("I6 the first-use core install (lib_later) fetches no helper", web_downloads == 0 and not exists(WEBF),
      web_downloads .. " downloads")
  -- a helper whose install fails, or a run_web that throws, never fails the core's install
  web_reset(); os.remove(final)
  stub_release({ served = served_wc, web = served_web, web_sig = "other" })
  local n2, ok2, res2 = capture(function() return Install.run({ path = PACK }) end)
  chk("I6 a refused helper leaves the core installed", ok2 and res2 == true and vim.fn.executable(final) == 1
      and not exists(WEBF) and noted(n2, vim.log.levels.WARN, "jupynvim-web not installed"), tostring(res2) .. vim.inspect(n2))
  web_reset(); os.remove(final)
  stub_release({ served = served_wc, web = served_web })
  local real_run_web, called = Install.run_web, 0
  Install.run_web = function() called = called + 1; error("a run_web that throws") end
  local _, ok3, res3 = capture(function() return Install.run({ path = PACK }) end)
  Install.run_web = real_run_web
  chk("I6 M.run calls run_web, and survives it throwing", called == 1 and ok3 and res3 == true
      and vim.fn.executable(final) == 1, ("%d calls, %s"):format(called, tostring(res3)))
  -- the helper's gate is the run's: a machine that cannot check signatures
  -- is told so once, for the core, and downloads nothing of the helper
  web_reset(); os.remove(final)
  stub_release({ served = served_wc, lib = HOST_LT and REAL_LIB or nil, web = served_web })
  local n4 = capture(function()
    return without_keygen(function() return Install.run({ path = PACK }, { no_cargo = true }) end)
  end)
  local unchecked = 0
  for _, e in ipairs(at_level(n4, vim.log.levels.ERROR)) do
    if e:find("release downloads cannot be checked here", 1, true) then unchecked = unchecked + 1 end
  end
  chk("I6 with no ssh-keygen M.run says once that downloads cannot be checked, and asks for no helper",
      unchecked == 1 and web_downloads == 0 and #all_urls == 0 and not exists(WEBF)
      and noted(n4, vim.log.levels.WARN, "jupynvim: jupynvim-web not installed (signature: cannot be checked here, "),
      ("%d notices, %d downloads, %s"):format(unchecked, web_downloads, vim.inspect(n4)))
  -- a Ctrl-C during the core's download stops the whole install: no helper after it
  web_reset(); os.remove(final)
  stub_release({ served = served_wc, lib = HOST_LT and REAL_LIB or nil, web = served_web })
  local curl_stub = Install._curl
  ---@diagnostic disable-next-line: duplicate-set-field
  Install._curl = function(args)
    if args[#args]:find("/jupynvim%-core%-[%w_%-]+$") then return "", false, -2, true end
    return curl_stub(args)
  end
  local _, ok5, err5 = capture(function() return Install.run({ path = PACK }, { no_cargo = true }) end)
  Install._curl = curl_stub
  chk("I6 a Ctrl-C during the core's download: no helper is asked for after it", ok5 == false
      and tostring(err5):find("interrupted", 1, true) ~= nil and web_downloads == 0 and not exists(WEBF)
      and not table.concat(all_urls, " "):find(asset, 1, true), tostring(err5) .. " / " .. table.concat(all_urls, " "))
  -- after a cargo build (no core prebuilt here) the helper cargo built is
  -- stamped as the installer's, so a later release replaces it
  local cargo = BIN .. "/cargo"
  local r = {}
  local okc, errc = pcall(as_uname, "Darwin", "x86_64", function()
    web_reset(); os.remove(final); os.remove(LIBF)
    local rel = PACK .. "/core/target/release"
    write_file(cargo, "#!/bin/sh\nmkdir -p '" .. rel .. "/.fingerprint'\n" ..
      "printf '#!/bin/sh\\necho jupynvim-core " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-core'\n" ..
      "printf '#!/bin/sh\\necho jupynvim-web " .. VERSION .. "\\n' > '" .. rel .. "/jupynvim-web'\n" ..
      "chmod +x '" .. rel .. "/jupynvim-core' '" .. rel .. "/jupynvim-web'\n")
    vim.fn.setfperm(cargo, "rwxr-xr-x")
    stub_release({ served = served_wc, web = served_web })
    local notes, ok4 = capture(function() return Install.run({ path = PACK }, { force = true }) end)
    r = { ok = ok4, downloads = web_downloads, version = Install.web_installed_version(PACK),
          need = Install.web_needs_install(PACK, VERSION), warned = noted(notes, vim.log.levels.WARN, "jupynvim-web") }
  end)
  os.remove(cargo)
  chk("I6 after a cargo build the helper it built is stamped and kept, nothing downloaded", okc and r.ok
      and r.downloads == 0 and r.version == VERSION and r.need == false and not r.warned, tostring(errc) .. vim.inspect(r))
  web_reset(); os.remove(final)
end)

case("I7 the background install", function()
  local wt = host_wt()
  web_reset()
  local REL = tmp .. "/webrel"
  vim.fn.mkdir(REL .. "/" .. TAG, "p")
  local asset = "jupynvim-web-" .. wt.target
  local served = REL .. "/" .. TAG .. "/" .. asset
  fake_web(served, VERSION)
  write_file(served .. ".sig", sign(served))
  local prev_state = vim.env.XDG_STATE_HOME
  -- the job, from the release on disk with the real curl and ssh-keygen:
  -- what it reported and what its last line was
  local function job()
    vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. REL
    vim.env.XDG_STATE_HOME = tmp .. "/child-state-web"
    local done, dres, dmsg, in_fast
    local t0 = vim.uv.hrtime()
    local started, swhy = Install.run_web_background(PACK, function(okd, msg)
      done, dres, dmsg, in_fast = true, okd, msg, vim.in_fast_event()
    end)
    local call_ms = (vim.uv.hrtime() - t0) / 1e6
    vim.wait(20000, function() return done end, 5)
    vim.env.JUPYNVIM_RELEASE_BASE = NO_RELEASE
    vim.env.XDG_STATE_HOME = prev_state
    return { done = done, ok = dres, msg = tostring(dmsg), in_fast = in_fast, started = started, why = swhy, ms = call_ms }
  end
  local j = job()
  chk(("I7 run_web_background returns at once (%.2f ms)"):format(j.ms), j.started == true and j.ms < 20, tostring(j.why))
  chk("I7 the job prints jnv-web ok and reports success", j.done and j.ok == true
      and j.msg:find("jnv-web ok", 1, true) ~= nil, j.msg)
  chk("I7 the helper and its stamp are in place, no download or signature left", same_file(WEBF, served)
      and Install.web_installed_version(PACK) == VERSION and no_web_partial(), tostring(read_file(WSTAMP)))
  chk("I7 its callback runs on the main loop", j.done and j.in_fast == false)
  local okj, rj = pcall(loadfile(PACK .. "/lua/jupynvim/backend/install_web_job.lua"), "jupynvim.backend.install_web_job")
  chk("I7 the job script does nothing when required", okj and vim.deep_equal(rj, {}), tostring(rj))
  -- a release whose helper fails its check: jnv-web fail, the installer's reason
  web_reset()
  write_file(served .. ".sig", sign(served, { key = OTHER }))
  j = job()
  chk("I7 a helper signed by a key the plugin does not list: jnv-web fail signature: ... failed its signature check",
      j.done and j.ok == false and j.msg:find("jnv-web fail signature: " .. asset .. " from " .. TAG
        .. " failed its signature check (", 1, true) ~= nil and not exists(WEBF) and no_web_partial(), j.msg)
  web_reset()
  os.remove(served .. ".sig")
  j = job()
  chk("I7 a release with no signature for it: jnv-web fail signature: ... publishes no signature",
      j.done and j.ok == false and j.msg:find("jnv-web fail signature: " .. TAG .. " publishes no signature for " .. asset,
        1, true) ~= nil and not exists(WEBF) and no_web_partial(), j.msg)
  -- a release on disk that lacks the helper answers with curl's exit 37, which is not published too
  web_reset()
  os.remove(served)
  j = job()
  chk("I7 a release on disk without the helper: jnv-web fail not published in " .. TAG, j.done and j.ok == false
      and j.msg:find("jnv-web fail not published in " .. TAG, 1, true) ~= nil and not exists(WEBF) and no_web_partial(), j.msg)
  web_reset()
end)

-- ── headless Chrome: the pinned fetch (lua/jupynvim/web/chrome.lua) ──────
-- From a file:// base serving zips in the layouts Google publishes, each
-- holding a script that prints the pinned version. The digest is checked
-- before anything else touches the file; a logging unzip in front of the
-- real one and a mark the script writes when run show what ran, and a
-- shared log (ORDER) the hash tools, the unzip and the script all append
-- to shows in which order.
local okC, Chrome = pcall(dofile, PACK .. "/lua/jupynvim/web/chrome.lua")
chk("I8 web/chrome.lua loads by path", okC and type(Chrome) == "table", tostring(Chrome))
local function make_zip(zip, entries)
  vim.fn.mkdir(vim.fn.fnamemodify(zip, ":h"), "p")
  local r = vim.system({ "python3", "-I", "-c", [[
import json, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    for name, text, mode in json.loads(sys.argv[2]):
        info = zipfile.ZipInfo(name, (2026, 10, 28, 19, 2, 0))
        info.external_attr = (0o100000 | int(mode, 8)) << 16
        info.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(info, text)
]], zip, vim.json.encode(entries) }, { text = true }):wait(20000)
  if r.code ~= 0 then error("make_zip: " .. tostring(r.stderr), 0) end
end
local CBASE = tmp .. "/cft"
local CMARK = tmp .. "/chrome-ran"
local UNZIP_LOG = tmp .. "/unzip-calls"
local ORDER = tmp .. "/chrome-order"
local HOMEMARK = tmp .. "/chrome-home"
local SHIM = tmp .. "/unzip-shim"
do
  local real_unzip = vim.fn.exepath("unzip")
  write_file(SHIM .. "/unzip", "#!/bin/sh\necho \"$*\" >> '" .. UNZIP_LOG .. "'\necho extract >> '" .. ORDER .. "'\n"
    .. (real_unzip ~= "" and ("exec '" .. real_unzip .. "' \"$@\"\n") or "exec python3 -I -m zipfile -e \"$2\" \"$4\"\n"))
  vim.fn.setfperm(SHIM .. "/unzip", "rwxr-xr-x")
  -- the hash tools, logged; one that is not here stays missing
  for _, tool in ipairs({ "shasum", "sha256sum" }) do
    local real = vim.fn.exepath(tool)
    write_file(SHIM .. "/" .. tool, "#!/bin/sh\necho digest >> '" .. ORDER .. "'\n"
      .. (real ~= "" and ("exec '" .. real .. "' \"$@\"\n") or "exit 127\n"))
    vim.fn.setfperm(SHIM .. "/" .. tool, "rwxr-xr-x")
  end
end
-- ORDER as steps: digest, extract, version (the build's --version), start
-- (the build started as the helper starts it), with repeats of one step
-- folded (shasum missing, then sha256sum); an unknown line as itself
local function order_steps()
  local steps = {}
  for l in tostring(read_file(ORDER) or ""):gmatch("[^\n]+") do
    local s = l
    if l == "run --version" then s = "version"
    elseif l:find("^run ") and l:find("--dump-dom about:blank", 1, true) then s = "start" end
    if steps[#steps] ~= s then steps[#steps + 1] = s end
  end
  return steps
end
-- the start's arguments (the last start in ORDER), or nil
local function start_args()
  local last
  for l in tostring(read_file(ORDER) or ""):gmatch("[^\n]+") do
    if l:find("^run ") and l:find("--dump-dom about:blank", 1, true) then last = l:sub(5) end
  end
  return last
end
local function chrome_zip(platform, script, version)
  local zip = ("%s/%s/%s/chrome-headless-shell-%s.zip"):format(CBASE, version, platform, platform)
  make_zip(zip, {
    { "chrome-headless-shell-" .. platform .. "/chrome-headless-shell", script, "644" },
    { "chrome-headless-shell-" .. platform .. "/headless_lib_data.pak", "pak", "644" },
    { "chrome-headless-shell-" .. platform .. "/ABOUT", "about", "644" },
  })
  return zip, sha256(zip)
end
-- A build that prints `version` for --version and, run otherwise, does
-- what `body` says (shell; by default it starts: about:blank's DOM on
-- stdout). Each run is noted in CMARK and ORDER, and the home it saw in
-- HOMEMARK.
local DOM = "echo '<html><head></head><body></body></html>'; exit 0"
local function chrome_script(version, body)
  return "#!/bin/sh\necho \"$*\" >> '" .. CMARK .. "'\necho \"run $*\" >> '" .. ORDER .. "'\n"
    .. "case \" $* \" in *' --version '*) echo 'Google Chrome for Testing " .. version .. "'; exit 0;; esac\n"
    .. "echo \"HOME=$HOME CFFIXED_USER_HOME=$CFFIXED_USER_HOME\" > '" .. HOMEMARK .. "'\n"
    .. (body or DOM) .. "\n"
end
-- with Chrome's hooks set as given, the base and PATH (the logging unzip)
-- set for the case; restored after
local function with_chrome(uname, pins, fn)
  local prev_u, prev_p, prev_path, prev_base = Chrome._uname, Chrome._pins_override, vim.env.PATH, vim.env.JUPYNVIM_CHROME_BASE
  Chrome._uname = function() return { sysname = uname[1], machine = uname[2] } end
  Chrome._pins_override = pins
  vim.env.PATH = SHIM .. ":" .. prev_path
  vim.env.JUPYNVIM_CHROME_BASE = "file://" .. CBASE
  local ok, a, b, c = pcall(fn)
  Chrome._uname, Chrome._pins_override, vim.env.PATH, vim.env.JUPYNVIM_CHROME_BASE = prev_u, prev_p, prev_path, prev_base
  if not ok then error(a, 0) end
  return a, b, c
end
local function listing(dir)
  local ok, l = pcall(vim.fn.readdir, dir)
  return ok and l or {}
end

case("I8 web.chrome.install", function()
  local V = "156.0.8078.80"
  for _, lay in ipairs({ { "Linux", "x86_64", "linux64" }, { "Darwin", "arm64", "mac-arm64" } }) do
    local root = tmp .. "/chrome-root-" .. lay[3]
    os.remove(CMARK); os.remove(UNZIP_LOG); os.remove(ORDER); os.remove(HOMEMARK)
    local _, digest = chrome_zip(lay[3], chrome_script(V), V)
    local pins = { version = V, [lay[3]] = { url = "https://unused.example/x.zip", sha256 = digest, bytes = 1000 } }
    local ok, path, plat, start = with_chrome({ lay[1], lay[2] }, pins, function()
      local o, p, s = Chrome._install_now(root)
      return o, p, Chrome.platform(), s
    end)
    local where = with_chrome({ lay[1], lay[2] }, pins, function() return Chrome.path(root) end)
    chk(("I8 %s layout: installed, path() names the binary"):format(lay[3]), ok == true and plat == lay[3]
        and type(where) == "string" and where == path and vim.fs.basename(where) == "chrome-headless-shell"
        and vim.fn.executable(where) == 1 and read_file(where) == chrome_script(V), tostring(path) .. " / " .. tostring(where))
    -- the order, from the shared log the hash tool, the unzip and the
    -- build append to
    local steps = order_steps()
    chk(("I8 %s layout: in this order: the digest, the extract, --version, then one start"):format(lay[3]),
        exists(UNZIP_LOG) and vim.deep_equal(steps, { "digest", "extract", "version", "start" }),
        table.concat(steps, ", ") .. " / " .. tostring(read_file(ORDER)))
    local sa = start_args() or ""
    chk(("I8 %s layout: the start is the helper's, headless, about:blank's DOM, its sandbox on by default"):format(lay[3]),
        sa:find("^%-%-headless ") ~= nil and sa:find(" %-%-user%-data%-dir=") ~= nil and not sa:find("--no-sandbox", 1, true)
        and not sa:find("--remote-debugging", 1, true), sa)
    -- its own home (macOS: CFFIXED_USER_HOME, where Chrome keeps its crash
    -- database; Linux: HOME), gone after, as its profile is
    local hm = tostring(read_file(HOMEMARK))
    -- (each platform's own variable: no fallback from one to the other)
    local home
    if lay[1] == "Darwin" then home = hm:match("CFFIXED_USER_HOME=(%S+)") else home = hm:match("^HOME=(%S+)") end
    local prof = sa:match("%-%-user%-data%-dir=(%S+)")
    chk(("I8 %s layout: it started with a home and a profile of its own, removed after"):format(lay[3]),
        home ~= nil and home ~= vim.env.HOME and not exists(home) and prof ~= nil and not exists(prof), hm .. " / " .. tostring(prof))
    chk(("I8 %s layout: it started here, so the install has nothing to say about it"):format(lay[3]), ok == true and start == nil,
        vim.inspect(start))
    local left = {}
    for _, n in ipairs(listing(root)) do if n:sub(1, 1) == "." then left[#left + 1] = n end end
    chk(("I8 %s layout: no download or extract folder left"):format(lay[3]), #left == 0, table.concat(left, " "))
  end
  -- the wrong digest: refused before unzip or the script ever ran
  local root = tmp .. "/chrome-root-bad"
  os.remove(CMARK); os.remove(UNZIP_LOG)
  chrome_zip("linux64", chrome_script(V), V)
  local okb, whyb = with_chrome({ "Linux", "x86_64" }, { version = V, linux64 = { url = "x", sha256 = string.rep("0", 64), bytes = 1 } },
    function() return Chrome._install_now(root) end)
  chk("I8 a wrong digest is refused, naming the SHA-256", okb == false and tostring(whyb):find("SHA-256", 1, true) ~= nil,
      tostring(whyb))
  chk("I8 and nothing is left in the data folder", #listing(root) == 0, table.concat(listing(root), " "))
  chk("I8 and neither the extract nor --version ran", not exists(UNZIP_LOG) and not exists(CMARK),
      tostring(read_file(UNZIP_LOG)) .. tostring(read_file(CMARK)))
  -- no hash tool: refused
  local okn, whyn = with_chrome({ "Linux", "x86_64" }, { version = V, linux64 = { url = "x", sha256 = string.rep("0", 64), bytes = 1 } },
    function() return without_hash_tools(function() return Chrome._install_now(root) end) end)
  chk("I8 with no shasum or sha256sum it is refused", okn == false and tostring(whyn):find("shasum", 1, true) ~= nil
      and #listing(root) == 0, tostring(whyn))
  -- no curl (a minimal Debian server): said in so many words, nothing made
  local nocurl = tmp .. "/nocurl"
  vim.fn.mkdir(nocurl, "p")
  local okc, whyc = with_chrome({ "Linux", "x86_64" }, { version = V, linux64 = { url = "x", sha256 = string.rep("0", 64), bytes = 1 } },
    function()
      local prev = vim.env.PATH
      vim.env.PATH = nocurl
      local o, w = Chrome._install_now(root)
      vim.env.PATH = prev
      return o, w
    end)
  chk("I8 with no curl it says curl is not installed, and makes nothing", okc == false
      and tostring(whyc) == "curl is not installed here; nothing was downloaded" and #listing(root) == 0, tostring(whyc))
  -- a build that cannot run here: the loader's own words name it
  os.remove(CMARK)
  local loader = "#!/bin/sh\necho \"$*\" >> '" .. CMARK .. "'\necho 'chrome-headless-shell: error while loading shared libraries: "
    .. "libnss3.so: cannot open shared object file: No such file or directory' >&2\nexit 127\n"
  local _, d127 = chrome_zip("linux64", loader, V)
  local ok127, why127 = with_chrome({ "Linux", "x86_64" }, { version = V, linux64 = { url = "x", sha256 = d127, bytes = 1 } },
    function() return Chrome._install_now(root) end)
  chk("I8 a build exiting 127 with a loader message: the outcome names it", ok127 == false
      and tostring(why127):find("error while loading shared libraries: libnss3.so", 1, true) ~= nil, tostring(why127))
  chk("I8 and nothing is left", #listing(root) == 0 and exists(CMARK), table.concat(listing(root), " "))
  -- another version
  local _, dold = chrome_zip("linux64", chrome_script("1.0.0.0"), V)
  local okv, whyv = with_chrome({ "Linux", "x86_64" }, { version = V, linux64 = { url = "x", sha256 = dold, bytes = 1 } },
    function() return Chrome._install_now(root) end)
  chk("I8 a build that names another version is refused", okv == false and tostring(whyv):find(V, 1, true) ~= nil
      and #listing(root) == 0, tostring(whyv))
  -- Linux riscv64: Google makes no build
  local plat, okr, whyr = with_chrome({ "Linux", "riscv64" }, nil, function()
    local o, w = Chrome._install_now(root)
    return Chrome.platform(), o, w
  end)
  chk("I8 Linux riscv64: platform() is nil and the install says there is no build", plat == nil and okr == false
      and tostring(whyr):find("riscv64", 1, true) ~= nil, tostring(whyr))
  -- an http base: refused, nothing fetched
  local prev = Chrome._uname
  vim.env.JUPYNVIM_CHROME_BASE = "http://127.0.0.1:9"
  local okh, whyh = Chrome._install_now(root)
  vim.env.JUPYNVIM_CHROME_BASE = nil
  Chrome._uname = prev
  chk("I8 a JUPYNVIM_CHROME_BASE that is not https:// or file:// is refused", okh == false
      and tostring(whyh):find("https:// or file://", 1, true) ~= nil and #listing(root) == 0, tostring(whyh))
  -- the background job (the command's path): this machine's real pin and
  -- a zip that is not Google's, so the digest refuses it in the job
  local real = Chrome.platform()
  if real then
    local jroot = tmp .. "/chrome-root-job"
    os.remove(CMARK)
    chrome_zip(real, chrome_script(Chrome.PINS.version), Chrome.PINS.version)
    vim.env.JUPYNVIM_CHROME_BASE = "file://" .. CBASE
    local done, jok, jmsg
    local t0 = vim.uv.hrtime()
    local started = Chrome.install({ root = jroot, plugin_dir = PACK }, function(o, m) done, jok, jmsg = true, o, m end)
    local call_ms = (vim.uv.hrtime() - t0) / 1e6
    vim.wait(30000, function() return done end, 5)
    vim.env.JUPYNVIM_CHROME_BASE = nil
    chk(("I8 install() starts a background job and returns at once (%.2f ms)"):format(call_ms), started == true and call_ms < 20)
    chk("I8 the job refuses a zip whose digest is not the pin's, and says so", done and jok == false
        and tostring(jmsg):find("SHA-256", 1, true) ~= nil and #listing(jroot) == 0 and not exists(CMARK), tostring(jmsg))
  end
end)

-- The one start after an install: on a host whose browser sandbox cannot
-- start (Ubuntu 23.10 on, where unprivileged user namespaces need an
-- AppArmor profile, which the data folder's build has not), Chrome's zygote
-- ends at once with its "No usable sandbox!" line. The install is kept (a
-- web.sandbox = false setup renders with it) and says so; with
-- web.sandbox = false it is started without its sandbox.
local ZYGOTE = "[1102/105829.274955:FATAL:zygote_host_impl_linux.cc(128)] No usable sandbox! If you are running on Ubuntu "
  .. "23.10+ or another Linux distro that has disabled unprivileged user namespaces with AppArmor, see "
  .. "https://chromium.googlesource.com/chromium/src/+/main/docs/security/apparmor-userns-restrictions.md. Otherwise see "
  .. "https://chromium.googlesource.com/chromium/src/+/main/docs/linux/suid_sandbox_development.md for more information "
  .. "on developing with the (older) SUID sandbox. If you want to live dangerously and need an immediate workaround, you "
  .. "can try using --no-sandbox."
-- what such a build does when run without --version: with --no-sandbox it
-- starts; else the zygote's line, a stack frame, exit 1
local NO_SANDBOX = "case \" $* \" in *' --no-sandbox '*) " .. DOM .. ";; esac\necho '" .. ZYGOTE .. "' >&2\n"
  .. "echo '#0 0x55d5c2a0b2c2 base::debug::CollectStackTrace()' >&2\nexit 1"
case("I8 the start after the install", function()
  local V = "156.0.8078.80"
  local n = 0
  -- the install of a build running `body` into a root of its own: ok,
  -- path, start, path() after, the elapsed ms
  local function install(body, opts, uname)
    n = n + 1
    local root = ("%s/chrome-root-start-%d"):format(tmp, n)
    os.remove(ORDER); os.remove(HOMEMARK)
    local _, d = chrome_zip("linux64", chrome_script(V, body), V)
    local pins = { version = V, linux64 = { url = "x", sha256 = d, bytes = 1 } }
    local t0 = vim.uv.hrtime()
    local ok, path, start = with_chrome(uname or { "Linux", "x86_64" }, pins, function()
      return Chrome._install_now(root, nil, opts)
    end)
    local ms = (vim.uv.hrtime() - t0) / 1e6
    local after = with_chrome(uname or { "Linux", "x86_64" }, pins, function() return Chrome.path(root) end)
    return ok, path, start, after, ms
  end
  -- its sandbox cannot start here, and web.sandbox is true (the default)
  local ok, path, start, after = install(NO_SANDBOX, { sandbox = true })
  chk("I8 a build whose sandbox cannot start here (the zygote's No usable sandbox!, exit 1) is installed and kept",
      ok == true and type(path) == "string" and after == path, tostring(path) .. " / " .. tostring(after))
  chk("I8 and the install says its sandbox stopped it", type(start) == "table" and start.sandbox == true, vim.inspect(start))
  chk("I8 in Chrome's own words, with the hint the helper gives",
      type(start) == "table" and tostring(start.why):find("No usable sandbox!", 1, true) ~= nil
      and tostring(start.why):find("web.sandbox = false renders without it", 1, true) ~= nil
      and tostring(start.why):find("CollectStackTrace", 1, true) == nil, vim.inspect(start))
  chk("I8 it was started once, after --version, with its sandbox", vim.deep_equal(order_steps(), { "digest", "extract", "version", "start" })
      and not tostring(start_args()):find("--no-sandbox", 1, true), tostring(read_file(ORDER)))
  -- the same build with web.sandbox = false: started without its sandbox
  ok, path, start, after = install(NO_SANDBOX, { sandbox = false })
  chk("I8 with web.sandbox = false it is started with --no-sandbox, and it starts",
      ok == true and after == path and start == nil and tostring(start_args()):find(" %-%-no%-sandbox ") ~= nil,
      vim.inspect(start) .. " / " .. tostring(start_args()))
  -- the zygote's words, then ended by a signal, as Chrome's FATAL ends
  -- it (SIGKILL here: a trap signal would leave a crash report)
  ok, path, start = install("echo '" .. ZYGOTE .. "' >&2\nkill -KILL $$", { sandbox = true })
  chk("I8 a build the zygote's FATAL ends by a signal: the sandbox too", ok == true and type(start) == "table"
      and start.sandbox == true and tostring(start.why):find("No usable sandbox!", 1, true) ~= nil, vim.inspect(start))
  -- another reason: kept, and the reason is not the sandbox's
  ok, path, start, after = install("echo 'early line' >&2\necho '[1:1:FATAL:gpu_init.cc(9)] Check failed: out of memory.' >&2\n"
    .. "echo 'late line' >&2\nexit 1", { sandbox = true })
  chk("I8 a build that ends for another reason is kept, and the install names the reason (its FATAL line)",
      ok == true and after == path and type(start) == "table" and start.sandbox == false
      and tostring(start.why):find("Check failed: out of memory.", 1, true) ~= nil
      and tostring(start.why):find("web.sandbox", 1, true) == nil, vim.inspect(start))
  -- printing nothing of a page and exiting 0 is no start either
  ok, path, start = install("exit 0", { sandbox = true })
  chk("I8 a build that exits 0 without about:blank's DOM did not start", ok == true and type(start) == "table"
      and start.sandbox == false, vim.inspect(start))
  -- one that never answers: ended at the cap, its whole process group too
  local pids = tmp .. "/chrome-start-pids"
  os.remove(pids)
  local prev_ms = Chrome._start_ms
  Chrome._start_ms = 1500
  local okh, hpath, hstart, hafter, hms = install("sleep 30 &\necho $! >> '" .. pids .. "'\necho $$ >> '" .. pids .. "'\nwait",
    { sandbox = true })
  Chrome._start_ms = prev_ms
  chk(("I8 a build that never answers is stopped at the cap (%.0f ms) and kept"):format(hms),
      okh == true and hafter == hpath and hms < 6000 and type(hstart) == "table" and hstart.sandbox == false
      and tostring(hstart.why):find("no answer within", 1, true) ~= nil, vim.inspect(hstart))
  local alive = {}
  local gone = vim.wait(3000, function()
    alive = {}
    for p in tostring(read_file(pids) or ""):gmatch("%d+") do
      if vim.uv.kill(tonumber(p), 0) == 0 then alive[#alive + 1] = p end
    end
    return #alive == 0
  end, 20)
  chk("I8 and none of its processes is left (the build and its child)", gone and #(read_file(pids) or "") > 0,
      table.concat(alive, " ") .. " / " .. tostring(read_file(pids)))
end)

-- The install's folders. mkdir(dir, "p") stops with an error when another
-- process makes a parent first (two installs started together on a cold
-- data folder), and a folder that cannot be made (a file in the way, no
-- permission) raises too. A lost race still ends with the folder made; a
-- refusal is that step's own failure, and nothing of the step is left.
case("I8 the install's folders", function()
  local V = "156.0.8078.80"
  local real_mkdir = vim.fn.mkdir
  local lost = 0
  -- every mkdir under prefix loses the race one level further: another
  -- Neovim makes the highest level not there yet, then this one stops
  local function race_under(prefix)
    lost = 0
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.mkdir = function(dir, ...)
      if dir:sub(1, #prefix) ~= prefix or vim.fn.isdirectory(dir) == 1 then return real_mkdir(dir, ...) end
      local level = dir
      while vim.fn.isdirectory(vim.fs.dirname(level)) ~= 1 do level = vim.fs.dirname(level) end
      real_mkdir(level)
      lost = lost + 1
      error("Vim:E739: Cannot create directory " .. level .. ": File exists", 0)
    end
  end
  -- mkdir refused for every folder whose path holds part, as mkdir(dir,
  -- "p") is refused at its last level: the levels above it are made first
  local function refuse(part)
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.mkdir = function(dir, ...)
      if tostring(dir):find(part, 1, true) then
        real_mkdir(vim.fs.dirname(dir), "p")
        error("Vim:E739: Cannot create directory " .. dir .. ": Permission denied", 0)
      end
      return real_mkdir(dir, ...)
    end
  end
  local function starts(s, p) return type(s) == "string" and s:sub(1, #p) == p end
  local function ends(s, p) return type(s) == "string" and s:sub(-#p) == p end
  local _, d = chrome_zip("linux64", chrome_script(V), V)
  local pins = { version = V, linux64 = { url = "x", sha256 = d, bytes = 1 } }
  -- each call in a pcall of its own: a raise is a failed check
  local function install(root)
    return pcall(with_chrome, { "Linux", "x86_64" }, pins, function() return Chrome._install_now(root) end)
  end
  -- (each root is a chrome-root-* folder, as the other I8 cases name
  -- theirs, so I11 tells them from a browser the plugin's install made)
  local okall, errall = pcall(function()
    -- (1) the root's four levels, then the unpack folder, each lost once
    local root = tmp .. "/chrome-root-i8f-race/a/b/root"
    race_under(tmp .. "/chrome-root-i8f-race")
    local okc, ok, path = install(root)
    vim.fn.mkdir = real_mkdir
    chk("I8 folders: another Neovim makes each folder first, one level per try, and it installs",
        okc and ok == true and starts(path, root .. "/") and vim.fn.executable(path) == 1 and lost == 5,
        ("lost %d; %s %s"):format(lost, tostring(ok), tostring(path)))

    -- (2) a file where the root's parent should be
    write_file(tmp .. "/chrome-root-i8f-file", "")
    root = tmp .. "/chrome-root-i8f-file/root"
    os.remove(CMARK); os.remove(UNZIP_LOG)
    local why
    okc, ok, why = install(root)
    vim.fn.mkdir = real_mkdir
    chk("I8 folders: a root that cannot be made is refused and said, nothing downloaded",
        okc and ok == false and starts(why, "could not make " .. root .. " (") and tostring(why):find("E739", 1, true) ~= nil
        and ends(why, "; nothing was downloaded") and not exists(CMARK) and not exists(UNZIP_LOG),
        ("%s %s %s"):format(tostring(okc), tostring(ok), tostring(why)))

    -- (3) the unpack folder refused, after the download and its digest
    root = tmp .. "/chrome-root-i8f-unpack"
    os.remove(CMARK); os.remove(UNZIP_LOG)
    refuse("/.extract.")
    okc, ok, why = install(root)
    vim.fn.mkdir = real_mkdir
    local left = {}
    for _, n in ipairs(listing(root)) do
      if n:find("^%.download%.") or n:find("^%.extract%.") or n == V .. "-linux64" then left[#left + 1] = n end
    end
    chk("I8 folders: the unpack folder refused, said, and nothing of the install left",
        okc and ok == false and starts(why, "could not make " .. root .. "/.extract.")
        and tostring(why):find("to unpack it (", 1, true) ~= nil and tostring(why):find("E739", 1, true) ~= nil
        and ends(why, "; nothing was installed") and #left == 0 and not exists(CMARK) and not exists(UNZIP_LOG),
        ("%s %s %s / left: %s"):format(tostring(okc), tostring(ok), tostring(why), table.concat(left, " ")))

    -- (4) start_check's own temp folder refused: its verdict, nothing left
    refuse("-chrome-start/home")
    local okc4, st = pcall(with_chrome, { "Linux", "x86_64" }, pins, function()
      return Chrome.start_check(tmp .. "/chrome-root-i8f-no-chrome", true, 1000)
    end)
    vim.fn.mkdir = real_mkdir
    local w = type(st) == "table" and st.why or nil
    local stale = vim.fn.glob(vim.fs.dirname(vim.fn.tempname()) .. "/*-chrome-start", true, true)
    chk("I8 folders: start_check's temp folder refused, said as its verdict",
        okc4 and type(st) == "table" and st.sandbox == false and w == st.words
        and starts(w, "it could not be started: its temp folder ") and tostring(w):find("E739", 1, true) ~= nil
        and #stale == 0, ("%s %s / left: %s"):format(tostring(okc4), vim.inspect(st), table.concat(stale, " ")))
  end)
  vim.fn.mkdir = real_mkdir
  assert(okall, errall)
end)

case("I11 (NV-07) the install fetches no browser", function()
  web_reset(); os.remove(final)
  local data = tmp .. "/i11-data"
  local prev_sp, prev_base = vim.fn.stdpath, vim.env.JUPYNVIM_CHROME_BASE
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.stdpath = function(what) if what == "data" then return data end return prev_sp(what) end
  vim.env.JUPYNVIM_CHROME_BASE = "file://" .. tmp .. "/no-chrome-base"
  local argvs, real_system = {}, vim.system
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.system = function(argv, o, cb)
    argvs[#argvs + 1] = table.concat(argv, " ")
    return real_system(argv, o, cb)
  end
  stub_release({ served = served_wc, lib = HOST_LT and REAL_LIB or nil, web = served_web })
  local _, ok, res = capture(function() return Install.run({ path = PACK }, { force = true }) end)
  vim.wait(500)
  vim.system = real_system
  vim.fn.stdpath, vim.env.JUPYNVIM_CHROME_BASE = prev_sp, prev_base
  local bad = {}
  for _, u in ipairs(all_urls) do
    for _, w in ipairs({ "chrome-headless-shell", "chrome-for-testing", "googlechromelabs", "storage.googleapis.com" }) do
      if u:find(w, 1, true) then bad[#bad + 1] = u end
    end
  end
  for _, a in ipairs(argvs) do
    if a:find("chrome-headless-shell", 1, true) or a:find("install_web_job.lua", 1, true) and a:find(" chrome", 1, true) then
      bad[#bad + 1] = a
    end
  end
  chk("I11 M.run installs the core, the library and the helper", ok and res == true and same_file(WEBF, served_web), tostring(res))
  chk("I11 and requests nothing of Google's or Chrome for Testing, starts no Chrome fetch", #bad == 0, table.concat(bad, "\n"))
  local folders = vim.fn.globpath(tmp, "**/chrome-headless-shell*", true, true)
  local mine = {}
  for _, f in ipairs(folders) do
    if not f:find(CBASE, 1, true) and not f:find("/chrome-root-", 1, true) then mine[#mine + 1] = f end
  end
  chk("I11 and makes no chrome-headless-shell folder", #mine == 0 and not exists(data .. "/jupynvim/chrome-headless-shell"),
      table.concat(mine, " "))
  web_reset(); os.remove(final)
end)

case("I12 (NV-07) the release publishes no browser engine", function()
  local text = read_file(REPO .. "/.github/workflows/release.yml") or ""
  local lines = vim.split(text, "\n", { plain = true })
  local allowed = { "dist/jupynvim-core-*", "dist/libjupynvim-*", "dist/jupynvim-web-*" }
  local uploads, bad, after_upload = 0, {}, false
  for _, l in ipairs(lines) do
    if l:find("actions/upload-artifact", 1, true) then after_upload = true end
    local p = after_upload and l:match("^%s*path:%s*(%S+)%s*$")
    if p then
      uploads = uploads + 1
      after_upload = false
      if not vim.tbl_contains(allowed, p) then bad[#bad + 1] = "upload " .. p end
    end
    local low = l:lower()
    for _, w in ipairs({ "chrome-headless-shell", "chromium", "webkit2gtk", "wpewebkit" }) do
      if low:find(w, 1, true) then bad[#bad + 1] = "names " .. w .. ": " .. l end
    end
  end
  chk("I12 release.yml uploads three kinds of file", uploads == 3, uploads .. " uploads")
  chk("I12 every upload is jupynvim-core-*, libjupynvim-* or jupynvim-web-*, and no line names a browser engine",
      #bad == 0, table.concat(bad, "\n"))
  local function job(name)
    local out, inside = {}, false
    for _, l in ipairs(lines) do
      if l:match("^  [%w_%-]+:%s*$") then inside = (l == "  " .. name .. ":") end
      if inside and not l:match("^%s*#") then out[#out + 1] = l end
    end
    return out
  end
  local function has(jl, needle)
    for _, l in ipairs(jl) do if l:find(needle, 1, true) then return l end end
  end
  -- The helper is signed with every other asset: the publish job waits for
  -- its build, takes every artifact into one folder, the one signing step
  -- signs each file there, and everything there is uploaded, so each
  -- jupynvim-web-<target> goes out with its .sig. No step of the workflow
  -- sums anything itself: SHA256SUMS is the signing script's.
  local rel = job("release")
  local needs = has(rel, "needs:") or ""
  chk("I12 the release waits for build, build-lib and build-web", needs:find("build-web", 1, true) ~= nil
      and needs:find("build-lib", 1, true) ~= nil, needs)
  local signs = {}
  for _, l in ipairs(rel) do
    if l:find("release_sign.sh", 1, true) then signs[#signs + 1] = vim.trim(l) end
  end
  chk("I12 one signing step signs every asset of the artifacts folder, the helper's with the others",
      #signs == 1 and signs[1] == 'run: sh .github/scripts/release_sign.sh artifacts "$GITHUB_REF_NAME" keys/allowed_signers core/Cargo.toml'
      and has(rel, "path: artifacts") ~= nil and has(rel, "merge-multiple: true") ~= nil, vim.inspect(signs))
  chk("I12 and every file there is published, each asset with its .sig", has(rel, "files: artifacts/*") ~= nil
      and has(rel, "fail_on_unmatched_files: true") ~= nil)
  local sums = {}
  for _, l in ipairs(lines) do
    if not l:match("^%s*#") and (l:find("> SHA256SUMS", 1, true) or l:find("shasum", 1, true) or l:find("sha256sum", 1, true)) then
      sums[#sums + 1] = vim.trim(l)
    end
  end
  chk("I12 no step of the workflow sums assets itself (SHA256SUMS is the signing script's)", #sums == 0,
      table.concat(sums, " | "))
  -- The signing step's script, run here for real over a core, a library
  -- and a helper: the helper gets its signature like the others, the
  -- installer takes it from that release, and takes none without it.
  local wt = host_wt()
  local asset = "jupynvim-web-" .. wt.target
  local srel = tmp .. "/rel-signed-web"
  local dir = srel .. "/" .. TAG
  vim.fn.mkdir(dir, "p")
  vim.fn.mkdir(tmp .. "/sign-tmp-web", "p")
  fake_binary(dir .. "/jupynvim-core-" .. (target or "x86_64-unknown-linux-musl"), VERSION)
  if HOST_LT then vim.fn.system({ "cp", REAL_LIB, dir .. "/" .. Install._lib_asset(HOST_LT) }) end
  fake_web(dir .. "/" .. asset, VERSION)
  local sr = REAL_SYSTEM({ "/bin/sh", REPO .. "/.github/scripts/release_sign.sh", dir, TAG, ALLOWED, PACK .. "/core/Cargo.toml" },
    { text = true, env = { RELEASE_SIGNING_KEY = read_file(RELEASE), TMPDIR = tmp .. "/sign-tmp-web" } }):wait(60000)
  local vok, vwhy = false, "not signed"
  if exists(dir .. "/" .. asset .. ".sig") then vok, vwhy = Install.verify_sig(dir .. "/" .. asset, dir .. "/" .. asset .. ".sig", TAG, PACK) end
  chk("I12 the signing step's script signs jupynvim-web-<target> with the others, for " .. TAG .. " and the release key",
      sr.code == 0 and vok == true, ("exit %s: %s / %s"):format(tostring(sr.code), tostring(sr.stderr), tostring(vwhy)))
  local prev_base, prev_curl = vim.env.JUPYNVIM_RELEASE_BASE, Install._curl
  local function fetch_from_disk()
    web_reset()
    vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. srel
    Install._curl = REAL_CURL
    local notes, ok, done, why = capture(function() return Install._fetch_web(TAG, wt, WEBF, VERSION, PACK) end)
    Install._curl = prev_curl
    vim.env.JUPYNVIM_RELEASE_BASE = prev_base
    return notes, ok, done, why
  end
  local n1, ok1, done1, why1 = fetch_from_disk()
  chk("I12 the installer takes the helper from the release that script signed", ok1 and done1 == true
      and same_file(WEBF, dir .. "/" .. asset) and Install.web_installed_version(PACK) == VERSION and no_web_partial()
      and #at_level(n1, vim.log.levels.ERROR) == 0, tostring(why1) .. vim.inspect(n1))
  os.remove(dir .. "/" .. asset .. ".sig")
  local _, ok2, done2, why2 = fetch_from_disk()
  chk("I12 and takes none from the same release once its .sig is gone", ok2 and done2 == false
      and why2 == "signature: " .. TAG .. " publishes no signature for " .. asset and not exists(WEBF) and no_web_partial(),
      tostring(why2))
  web_reset()
  -- the build-web job: the helper the installer fetches, checked
  local web = job("build-web")
  chk("I12 release.yml has a build-web job, after the tag check", #web > 0 and has(web, "needs: version") ~= nil)
  local function third_party(jl)
    local out = {}
    for _, l in ipairs(jl) do
      local who, ref = l:match("uses:%s*([^@%s]+)@(%S+)")
      if who and not who:find("^actions/") then out[#out + 1] = who .. "@" .. ref end
    end
    table.sort(out)
    return out
  end
  local web_pins, lib_pins = third_party(web), third_party(job("build-lib"))
  local by_commit = #web_pins > 0
  for _, p in ipairs(web_pins) do by_commit = by_commit and p:match("@(%x+)$") ~= nil and #p:match("@(%x+)$") == 40 end
  chk("I12 build-web runs the actions build-lib runs, each pinned to the same commit", by_commit
      and vim.deep_equal(web_pins, lib_pins), table.concat(web_pins, " ") .. " / " .. table.concat(lib_pins, " "))
  local targets = {}
  for _, l in ipairs(web) do
    local t = l:match("^%s*target:%s*(%S+)%s*$")
    if t then targets[#targets + 1] = t end
  end
  local want = {}
  for _, t in ipairs(type(Install._web_targets_all) == "function" and Install._web_targets_all() or {}) do want[#want + 1] = t.target end
  table.sort(targets); table.sort(want)
  chk("I12 build-web builds each helper the installer fetches, and no other", #want == 4 and vim.deep_equal(targets, want),
      table.concat(targets, ", "))
  chk("I12 it builds the jupynvim-web package at glibc 2.17 on Linux",
      has(web, "cargo zigbuild --release -p jupynvim-web --target ${{ matrix.target }}.${{ matrix.glibc }}") ~= nil
      and has(web, "cargo build --release -p jupynvim-web --target ${{ matrix.target }}") ~= nil)
  chk("I12 stages it as jupynvim-web-<target>", has(web, 'out="dist/jupynvim-web-${{ matrix.target }}"') ~= nil)
  chk("I12 checks it with native_artifact.py --exe --max-size 8 and the glibc limit",
      has(web, 'native_artifact.py "$out" --exe --target ${{ matrix.target }} --max-size 8 ${glibc:+--max-glibc $glibc}') ~= nil)
  chk("I12 runs its --version, which must name the plugin's version", has(web, '$run "$out" --version') ~= nil
      and has(web, 'grep -qx "jupynvim-web $version"') ~= nil)
  chk("I12 uploads it", has(web, "path: dist/jupynvim-web-*") ~= nil)
  -- A build job left on an older pin fails the release on arm64 Linux alone,
  -- so one pin for every job, at the version that links there.
  local pins = {}
  for _, l in ipairs(lines) do
    local major, minor = l:match("cargo%-zigbuild==(%d+)%.(%d+)")
    if major then pins[#pins + 1] = { tonumber(major), tonumber(minor), l:match("cargo%-zigbuild==(%S+)") } end
  end
  local one_pin = #pins >= 2
  for _, p in ipairs(pins) do
    one_pin = one_pin and p[3] == pins[1][3] and (p[1] > 0 or p[2] >= 23)
  end
  chk("I12 every job installs the one cargo-zigbuild pin, 0.23 or newer", one_pin, vim.inspect(pins))
end)

-- The helper's install has one check of what it downloads, the signature:
-- the installer and its background job name no checksum function and ask
-- the release for no SHA256SUMS, in their sources or in any run above.
case("I13 the helper's install knows no checksum path", function()
  for _, name in ipairs({ "install.lua", "install_web_job.lua" }) do
    local src = read_file(REPO .. "/lua/jupynvim/backend/" .. name) or ""
    local found = {}
    for _, w in ipairs({ "verify_checksum", "SHA256SUMS" }) do
      if src:find(w, 1, true) then found[#found + 1] = w end
    end
    chk("I13 " .. name .. " names no verify_checksum and no SHA256SUMS", src ~= "" and #found == 0, table.concat(found, ", "))
  end
  local sums, webs = {}, 0
  for _, u in ipairs(ever_urls) do
    if u:find("SHA256SUMS", 1, true) then sums[#sums + 1] = u end
    if u:find("/jupynvim-web-", 1, true) then webs = webs + 1 end
  end
  chk(("I13 no helper install asked the release for SHA256SUMS (%d helper requests)"):format(webs), webs > 0 and #sums == 0,
      table.concat(sums, " "))
end)

-- ── I9: a Chrome the browser sandbox stops, in the note ─────────────────
-- The helper's no_engine reply names why each engine could not start; when
-- Chrome ended at start for the sandbox's reason (it carries the
-- web.sandbox = false hint), web.note() is one short line that says so and
-- names the setting; the full reason stays in the state (and the log and
-- :checkhealth).
case("I9 a no_engine reply with the sandbox hint", function()
  local Web = require("jupynvim.web")
  local N = require("jupynvim.native")
  local why = "Chrome ended at start: [1102/101010.000000:FATAL:zygote_host_impl_linux.cc(132)] No usable sandbox!; "
    .. "the browser sandbox cannot start here (unprivileged user namespaces are off or restricted); "
    .. "web.sandbox = false renders without it"
  local hello = { error = 'no web engine is available for "auto"', code = "no_engine", reasons = {
    { engine = "webkitgtk", why = "no display here (DISPLAY and WAYLAND_DISPLAY are not set); WPE renders without one" },
    { engine = "wpe", why = "the WPE WebKit library is not installed" },
    { engine = "chrome", why = why } } }
  local ls, ws = N.load_state, N.web_state
  N.load_state = function() return "ok" end
  N.web_state = function()
    return vim.json.encode({ state = "unavailable", reason = "no web engine is available", hello = hello })
  end
  local okn, note, st = pcall(function() Web._reset(); return Web.note(), Web.state() end)
  N.load_state, N.web_state = ls, ws
  Web._reset()
  local SB = "no web engine; the browser sandbox cannot start; web.sandbox = false skips it"
  chk("I9 web.note() is the one-line sandbox note", okn and note == SB, tostring(note))
  chk("I9 and it fits 80 columns on one line", type(note) == "string" and vim.fn.strdisplaywidth(note) <= 80
    and not note:find("\n", 1, true), tostring(note))
  local full
  for _, r in ipairs(okn and type(st) == "table" and type(st.hello) == "table" and st.hello.reasons or {}) do
    if r.engine == "chrome" then full = r.why end
  end
  chk("I9 and the state keeps the helper's full reason", full == why, vim.inspect(st))
end)
-- ── end of the web engine's helper cases ─────────────────────────────────

J._plugin_root, RepoInstall.run, RepoInstall.run_lib_background = real_root, real_run, real_bg
vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL INSTALL CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nINSTALL: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
