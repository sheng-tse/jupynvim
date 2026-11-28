-- The remote deploy: the signed release by default, checked here and again
-- on the remote before it replaces the backend there, and a build of your
-- own only by an explicit opt-in (dev_core = true, or local_core = <path>).
--
-- Every remote here is tests/lib/remote/fake_ssh.sh: an `ssh` first on PATH that
-- runs the command it is given the way sshd does, through a login shell
-- with -c in an emptied environment, with a home of its own per case
-- (pre-seeded with an old backend, OLD). The release is a file:// one on
-- disk, read with the real curl, and signed with a throwaway key by the
-- real ssh-keygen; the plugin is a copy whose keys/allowed_signers lists
-- that key. No backend runs (RPC.spawn is stubbed), no case starts cargo
-- (the cross build is `false` unless a case says otherwise), and nothing
-- leaves this machine (one case asks a closed port on 127.0.0.1) or
-- touches the user's own dirs.
--
-- Asserted: a cold deploy spends 2 ssh channels (the probe, then the
-- upload, which writes the marker too), a warm one and a new session 0; a
-- release whose signature does not verify here is never uploaded and leaves
-- nothing in the cache; a cached binary changed after its download is
-- fetched again; a cut upload, an upload with a byte changed in transit, a
-- tampered file sent with its own sha256 (refused by the remote's own
-- ssh-keygen), or a remote without a sha256 tool, keeps the old binary; a
-- signed release goes up from a machine with no cargo, zig or
-- cargo-zigbuild; a remote whose ssh-keygen cannot check signatures gets the
-- checksum path; the probe and the deploy work under six login shells, and
-- with core_paths that have a space, a variable of the remote ($HOME,
-- ${HOME}, $WORK), a POSIX parameter form (${SCRATCH:-$HOME}, expanded
-- once by the remote's sh in the probe), a non-ASCII letter (in the C and a
-- UTF-8 locale, also right after a variable), # % ^ * ? [ ] in a directory
-- name, or :h and [1] right after a variable, they land on the file the
-- spawn command runs, a slurm step with another environment included; one
-- that resolves to nothing there, or to a path with a quote, gets its WARN
-- after the one probe and nothing goes up; one with a quote, or a $ that
-- names no variable, is refused before any ssh (D15); your own build
-- goes up only by opt-in (dev_core through cargo zigbuild of the backend),
-- and a missing one says so in one line; a machine without ssh-keygen
-- downloads nothing, a temp dir the signature self-test cannot write here
-- is named as such, before any ssh, and keeps a cached release, and every
-- other refusal here (a refused release base,
-- a failed download, which a connect within 60 s that was not asked for
-- does not try again, spending no probe then and naming :JupynvimConnect,
-- which tries it at once, a signature
-- that cannot be downloaded, no release key, an ssh-keygen too old) gives
-- its notice and uploads nothing, with no probe when the remote's arch
-- could not change it; the remote takes ssh-keygen's Good line on stdout
-- even with a warning on stderr (OpenSSH 8.1 to 8.6 and a key line with an
-- option), refuses an exit 0 without it, and its reason is cut by
-- characters; the signature check here, the sha256 the remote checks and
-- the upload all read one private copy of the cached release, in a dir only
-- this user can enter, removed however the deploy ends. B5: during the
-- upload of a 12 MiB binary the Lua
-- heap grows by less than 2 MiB, and the remote replacement stays within
-- its time. A release download says so before it starts, and only then
-- (D30); a machine with no curl, or a cross build that cannot start (no
-- cargo), says so in one line, and a deploy that raises an error says it
-- failed (D16, D28, D29); a key file with a line it cannot use is named
-- apart from no key (D18); a core_path that is a directory there is
-- refused by the remote (D31); a plugin at a pre-release (0.5.0-beta.1)
-- uploads that pre-release, cached under its whole tag and checked here
-- and there for that tag's namespace, and an asset of it signed for the
-- final release is refused (D32). A remote other than Linux keeps what it
-- has unless the profile names a file for it (D33); a remote that names no
-- OS and arch gets nothing, whatever a record says (D34); what a remote
-- prints cannot outgrow its cap (D35); a bare core_path is found on the
-- remote's PATH and nothing goes up for it (D36); a backend that can run,
-- in a place this user cannot write, stays with one WARN in a Neovim, later
-- connects spend only the probe, and the first after the place can be
-- written goes up (D37); what a killed upload left goes once a day old (D38); a
-- Ctrl-C during a download or at the probe is not remembered (D39); a
-- directory another Neovim is making at the same moment is no failure
-- (D41); with auto_install = false a connect fetches and uploads no
-- release and says nothing of it, and a build of your own still goes up
-- (D42); only a regular file is a cached release, and one that cannot be
-- read says so (D43); a release host that fails and then comes back is
-- tried again 60 s after the failure, or at once by :JupynvimConnect (D44);
-- when a deploy runs, what it tries and what it says of a retry hold in
-- every state of an alias under every event (D48, a walk of the rules'
-- model on the real code); a ~name of any length the deploy takes is
-- answered at once, and a FIFO where the deploy keeps a file, or is pointed
-- at one, never stops Neovim (D50).
-- The auth split's bar fits its window (A1).
-- A refused deploy stays the last notice when the remote then has no
-- backend that can run (exit 127, 126, or 1 under csh), with the exit in the
-- log; other exits still say so (O2).
-- Every new remote backend is told to the remote explorer when it is
-- loaded, once, with the client now in routing; a spawn never loads it,
-- and the local backend is no remote's (D47).
--
-- Timings use the low-load limit when the 1-minute load is at most 8 and
-- five times it otherwise, and print which one applied.

local fails = 0
-- A FAIL line starts on a line of its own, so run_all.sh's spec_out finds it.
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("\nFAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
-- A case whose code throws (a function the plugin does not have) is a
-- failure, and the cases after it still run. Each case prints its time.
local function case(name, fn)
  local t0 = vim.uv.hrtime()
  local ok, err = pcall(fn)
  if not ok then chk(name, false, tostring(err)) end
  io.write(("  time %s: %.2f s\n"):format(name:match("^%u%d+%l?") or name, (vim.uv.hrtime() - t0) / 1e9))
end

local REPO = vim.fn.getcwd()
package.path = REPO .. "/lua/?.lua;" .. REPO .. "/lua/?/init.lua;" .. package.path
local uv = vim.uv
-- Signing here uses the key file it is given, never an agent.
vim.env.SSH_AUTH_SOCK = nil
-- The notices are checked whole here; N1 checks them at 80 columns.
vim.o.columns = 200

local INFO, WARN, ERROR = vim.log.levels.INFO, vim.log.levels.WARN, vim.log.levels.ERROR
local real_system = vim.system
local PATH0 = vim.env.PATH
local BASE0 = vim.env.JUPYNVIM_RELEASE_BASE

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("*a"); f:close()
  return s
end
local function write_file(p, s)
  vim.fn.mkdir(vim.fs.dirname(p), "p")
  local f = assert(io.open(p, "wb")); f:write(s); f:close()
end
local function exists(p) return uv.fs_stat(p) ~= nil end
local function show(...)
  local t = { ... }
  for i = 1, select("#", ...) do t[i] = tostring(t[i]) end
  return table.concat(t, " | ")
end
local function loadavg()
  local a, b, c = uv.loadavg()
  return ("%.2f %.2f %.2f"):format(a, b, c)
end
local function limit(ms)
  local l = (uv.loadavg())
  if l <= 8 then return ms, ("low-load limit %g ms"):format(ms) end
  return ms * 5, ("limit %g ms, five times %g ms at load %.2f"):format(ms * 5, ms, l)
end
-- The middle value of `t` (sorted in place).
local function median(t)
  table.sort(t)
  return t[math.floor((#t + 1) / 2)]
end

-- The tools the spec itself runs, by path: D17 gives Neovim a PATH
-- without most of them.
local function tool(name)
  local p = vim.fn.exepath(name)
  if p == "" then
    io.write("\nFAIL " .. name .. " is not on PATH; this spec runs the real one\n")
    vim.cmd("cquit 1")
  end
  return p
end
local KEYGEN, CMP, DD, UNAME, CP = tool("ssh-keygen"), tool("cmp"), tool("dd"), tool("uname"), tool("cp")
local SHA_TOOL = vim.fn.exepath("shasum") ~= "" and { vim.fn.exepath("shasum"), "-a", "256" }
  or { tool("sha256sum") }
local function run(argv) return real_system(argv, { text = true }):wait(120000) end
local function sh(script, ...) return run({ "/bin/sh", "-c", script, "sh", ... }) end
local function sha_of(p)
  local argv = vim.list_extend(vim.list_slice(SHA_TOOL), { p })
  return ((run(argv).stdout or ""):match("^(%x+)") or ""):lower()
end
-- Whether `s` is whole UTF-8: every lead byte has all its continuation bytes.
local function utf8_whole(s)
  local i, n = 1, #s
  while i <= n do
    local c = s:byte(i)
    local len = c < 0x80 and 1 or (c >= 0xC2 and c < 0xE0) and 2 or (c >= 0xE0 and c < 0xF0) and 3
      or (c >= 0xF0 and c < 0xF5) and 4 or nil
    if not len or i + len - 1 > n then return false end
    for j = i + 1, i + len - 1 do
      local d = s:byte(j)
      if d < 0x80 or d > 0xBF then return false end
    end
    i = i + len
  end
  return true
end
local function same_file(a, b) return exists(a) and exists(b) and run({ CMP, "-s", a, b }).code == 0 end
local function time_ago_days(n) return os.time() - n * 86400 end

-- ── the plugin, the release and the fake remote ─────────────────────────
local J = require("jupynvim")
local Install = require("jupynvim.backend.install")
local RPC = require("jupynvim.rpc")
local Log = require("jupynvim.log")

-- The deploy record, the release cache and the installer's state live in
-- this run's temp dir.
local CACHE, STATE = tmp .. "/cache", tmp .. "/state"
local orig_stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  if what == "cache" then return CACHE end
  if what == "state" then return STATE end
  return orig_stdpath(what)
end

-- Two throwaway keys: the release key the plugin copy lists, and another.
local KDIR = tmp .. "/k"
vim.fn.mkdir(KDIR, "p")
local function new_key(name)
  local f = KDIR .. "/" .. name
  local r = run({ KEYGEN, "-q", "-t", "ed25519", "-N", "", "-C", "jnv-test", "-f", f })
  assert(r.code == 0, "ssh-keygen could not make a key: " .. tostring(r.stderr))
  return f, assert((read_file(f .. ".pub") or ""):match("^ssh%-ed25519 (%S+)"))
end
local RELEASE, RELEASE_KEY = new_key("release")
local OTHER = new_key("other")

-- A copy of the plugin: its Lua, its core/Cargo.toml (the version) and a
-- keys/allowed_signers with the throwaway release key.
local PLUG = tmp .. "/plug"
vim.fn.mkdir(PLUG .. "/core", "p")
assert(run({ CP, "-R", REPO .. "/lua", PLUG .. "/lua" }).code == 0)
assert(run({ CP, REPO .. "/core/Cargo.toml", PLUG .. "/core/Cargo.toml" }).code == 0)
write_file(PLUG .. "/keys/allowed_signers", table.concat({
  "# Release signing keys for jupynvim (a throwaway key of this test).",
  "jupynvim-release ssh-ed25519 " .. RELEASE_KEY .. " jnv-test", "" }, "\n"))
local VERSION
for line in io.lines(PLUG .. "/core/Cargo.toml") do
  VERSION = VERSION or line:match('^version%s*=%s*"([^"]+)"')
end
assert(VERSION, "core/Cargo.toml names no version")
local TAG = "v" .. VERSION
local NS = "jupynvim-release-" .. TAG

local orig_root, orig_cross = J._plugin_root, J._cross_build_cmd
---@diagnostic disable-next-line: duplicate-set-field
J._plugin_root = function() return PLUG end
local cross_calls = 0
-- No case starts cargo: the cross build is a command that fails, unless a
-- case gives one of its own.
local function cross_fails()
  ---@diagnostic disable-next-line: duplicate-set-field
  J._cross_build_cmd = function()
    cross_calls = cross_calls + 1
    return { "false" }
  end
end
cross_fails()

-- The remote is this machine: its `uname -m` names the release asset.
local HERE_ARCH = vim.trim(run({ UNAME, "-m" }).stdout or "")
local TRIPLES = {
  x86_64 = "x86_64-unknown-linux-musl", amd64 = "x86_64-unknown-linux-musl",
  aarch64 = "aarch64-unknown-linux-musl", arm64 = "aarch64-unknown-linux-musl",
}
local TRIPLE = TRIPLES[HERE_ARCH]
if not TRIPLE then
  io.write("\nFAIL this machine's uname -m (" .. HERE_ARCH .. ") has no musl release triple\n")
  vim.cmd("cquit 1")
end
local OTHER_TRIPLE = TRIPLE == "x86_64-unknown-linux-musl" and "aarch64-unknown-linux-musl"
  or "x86_64-unknown-linux-musl"
local ASSET = "jupynvim-core-" .. TRIPLE

-- Sign `file` with `key` for namespace `ns` into `out` (ssh-keygen signs
-- its stdin to its stdout, so no old .sig can stand in for a new one).
local function sign(file, key, ns, out)
  local r = sh('exec "$1" -q -Y sign -f "$2" -n "$3" < "$4" > "$5"', KEYGEN, key, ns, file, out)
  assert(r.code == 0 and ((uv.fs_stat(out) or {}).size or 0) > 0, "ssh-keygen could not sign: " .. tostring(r.stderr))
end
local function random_file(path, mib, kib)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local bs = mib and 1048576 or 1024
  assert(run({ DD, "if=/dev/urandom", "of=" .. path, "bs=" .. bs, "count=" .. (mib or kib) }).code == 0)
end
-- A release on disk: <dir>/<tag>/<asset>.
local function release(name) return tmp .. "/rel-" .. name end
local function rel_asset(dir, asset) return dir .. "/" .. TAG .. "/" .. (asset or ASSET) end

-- The good release: a 1 MiB binary for this machine's triple and a small
-- one for the other, each with its signature. Every deploy reads and hashes
-- it a few times, so a real backend's size is kept for the one case about
-- size: BIG, a 12 MiB binary for this machine's triple (case B5).
local GOOD = release("good")
local GOOD_BIN = rel_asset(GOOD)
random_file(GOOD_BIN, 1)
sign(GOOD_BIN, RELEASE, NS, GOOD_BIN .. ".sig")
local BIG = release("big")
local BIG_BIN = rel_asset(BIG)
random_file(BIG_BIN, 12)
sign(BIG_BIN, RELEASE, NS, BIG_BIN .. ".sig")
random_file(rel_asset(GOOD, "jupynvim-core-" .. OTHER_TRIPLE), nil, 64)
sign(rel_asset(GOOD, "jupynvim-core-" .. OTHER_TRIPLE), RELEASE, NS, rel_asset(GOOD, "jupynvim-core-" .. OTHER_TRIPLE) .. ".sig")
local GOOD_SHA = sha_of(GOOD_BIN)
assert(#GOOD_SHA == 64, "no sha256 of the release binary")

-- Releases whose signature must be refused here, each with a 256 KiB asset.
local function bad_release(name, how)
  local dir = release(name)
  local bin = rel_asset(dir)
  random_file(bin, nil, 256)
  how(bin)
  return dir
end
-- Change the byte of `path` at `offset` to another value. Writing a fixed
-- byte left the file as it was whenever that byte was there already (one
-- run in 256), and the tampered release then verified.
local function flip_byte(path, offset)
  local f = assert(io.open(path, "r+b"))
  f:seek("set", offset)
  local b = assert(f:read(1), "no byte at " .. offset):byte()
  f:seek("set", offset)
  f:write(string.char((b + 1) % 256))
  f:close()
end
-- the bytes the tampered release's signature is over
local TAMPERED_SIGNED = tmp .. "/tampered-signed"
local TAMPERED = bad_release("tampered", function(bin)
  sign(bin, RELEASE, NS, bin .. ".sig")
  assert(uv.fs_copyfile(bin, TAMPERED_SIGNED))
  flip_byte(bin, 1000)
end)
local NOSIG = bad_release("nosig", function() end)
local OTHERKEY = bad_release("otherkey", function(bin) sign(bin, OTHER, NS, bin .. ".sig") end)
local REPLAY = bad_release("replay", function(bin) sign(bin, RELEASE, "jupynvim-release-v0.0.1", bin .. ".sig") end)
local GARBAGE = bad_release("garbage", function(bin) write_file(bin .. ".sig", "this is not a signature\n") end)
-- A release that publishes nothing for this machine's triple.
local NONE = release("none")
random_file(rel_asset(NONE, "jupynvim-core-" .. OTHER_TRIPLE), nil, 64)

local function set_base(dir) vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. dir end

-- The fake ssh first on PATH.
local FAKEBIN = tmp .. "/fakebin"
write_file(FAKEBIN .. "/ssh", "#!/bin/sh\nexec /bin/sh " .. vim.fn.shellescape(REPO .. "/tests/lib/remote/fake_ssh.sh") .. ' "$@"\n')
vim.fn.setfperm(FAKEBIN .. "/ssh", "rwxr-xr-x")
vim.env.PATH = FAKEBIN .. ":" .. PATH0
local SSHLOG = tmp .. "/ssh.log"
write_file(SSHLOG, "")
vim.env.JNV_FAKE_SSH_LOG = SSHLOG
vim.env.JNV_FAKE_PATH, vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_TRUNCATE = nil, nil, nil

-- A fresh remote home with the old backend in place.
local homes = 0
local function new_home(name)
  homes = homes + 1
  local h = ("%s/homes/%02d-%s"):format(tmp, homes, name)
  write_file(h .. "/.local/bin/jupynvim-core", "OLD\n")
  vim.env.JNV_FAKE_HOME = h
  return h
end
local function remote_bin(h, rel) return h .. "/" .. (rel or ".local/bin/jupynvim-core") end
-- The files of `dir` whose name has `.up.` in it (an upload left behind).
local function up_left(dir)
  local left = {}
  for name in vim.fs.dir(dir) do
    if name:find(".up.", 1, true) then left[#left + 1] = name end
  end
  return left
end

J.config = J.config or {}
J.config.remote = { fake = { host = "u@fake.invalid", core_path = "~/.local/bin/jupynvim-core" } }
local P = J.config.remote.fake
local CORE0 = P.core_path
local function record() return J._deploy_record_get("fake", P.host, P.core_path) end
local function clear_record() J._deploy_record_clear("fake") end
local RELDIR = CACHE .. "/jupynvim/release"
local CACHED = RELDIR .. "/" .. TAG .. "/" .. ASSET
local function clear_cache() vim.fn.delete(RELDIR, "rf") end
local function cache_files()
  local t = {}
  if exists(RELDIR) then
    for name, typ in vim.fs.dir(RELDIR, { depth = 4 }) do
      if typ ~= "directory" then t[#t + 1] = name end
    end
  end
  return t
end

-- ── the outside world: notices, processes, downloads, the spawn ─────────
local notes = {}
local real_notify = vim.notify
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end

-- Every process started through vim.system, and the answer and time of
-- every upload (argv { "/bin/sh", "-c", <script>, "jnv-upload", <file>, ssh ... }),
-- whose output goes to the deploy's own handler and through here on its way.
local spawned, answers = {}, {}
---@diagnostic disable-next-line: duplicate-set-field
vim.system = function(cmd, opts, on_exit)
  spawned[#spawned + 1] = cmd
  local t0 = uv.hrtime()
  if type(cmd) == "table" and cmd[4] == "jnv-upload" then
    local printed, on_out, done = {}, opts.stdout, on_exit
    opts = vim.tbl_extend("force", opts, { stdout = function(e, data)
      if data then printed[#printed + 1] = data end
      on_out(e, data)
    end })
    on_exit = function(r)
      answers[#answers + 1] = { out = table.concat(printed), code = r.code, ms = (uv.hrtime() - t0) / 1e6, file = cmd[5] }
      done(r)
    end
  end
  return real_system(cmd, opts, on_exit)
end
local function is_keygen(argv)
  if type(argv) ~= "table" then return false end
  if tostring(argv[1]):find("ssh%-keygen$") then return true end
  return argv[1] == "/bin/sh" and tostring(argv[4] or ""):find("ssh%-keygen$") ~= nil
end

local real_curl = Install._curl
local curls = {}
---@diagnostic disable-next-line: duplicate-set-field
Install._curl = function(args)
  curls[#curls + 1] = args[#args]
  return real_curl(args)
end

-- Every file the signature check here reads outside the release cache (the
-- private copy a release upload is made from), with the mode of its dir
-- while it is checked. A tree without the check has nothing to wrap.
local outside = {}
local wrapped_verify = Install.verify_sig
if type(wrapped_verify) == "function" then
  ---@diagnostic disable-next-line: duplicate-set-field
  Install.verify_sig = function(file, ...)
    if type(file) == "string" and file:sub(1, #RELDIR + 1) ~= RELDIR .. "/" then
      local dir = vim.fs.dirname(file)
      local st = uv.fs_stat(dir)
      outside[#outside + 1] = { file = file, dir = dir, mode = st and st.mode % 512 }
    end
    return wrapped_verify(file, ...)
  end
end

local orig_spawn = RPC.spawn
---@diagnostic disable-next-line: duplicate-set-field
RPC.spawn = function()
  return {
    job = 1,
    on = function() end,
    stop = function() end,
    request = function() end,
    notify = function() end,
    -- Image.attach probes kitty_attach; an error puts it in remote mode.
    call_sync = function() return "no tty in headless test" end,
  }
end

local function log_lines()
  local t = {}
  for l in (read_file(SSHLOG) or ""):gmatch("[^\n]+") do t[#t + 1] = l end
  return t
end
-- One verify of the backend on the remote, the way a connect runs it.
-- Returns the ssh commands it ran, its notices, the downloads, the uploads'
-- answers, the ssh-keygen runs and, with heap = true, how much the Lua heap
-- grew while it ran (the collector stopped, so nothing it allocated is
-- collected before the count).
local function deploy(opts)
  opts = opts or {}
  local n0 = #log_lines()
  notes, curls, answers, outside = {}, {}, {}, {}
  local s0 = #spawned
  J.clients.fake = nil
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = nil
  local kib0
  if opts.heap then
    collectgarbage("collect"); collectgarbage("collect")
    collectgarbage("stop")
    kib0 = collectgarbage("count")
  end
  local t0 = uv.hrtime()
  local ok, err = pcall(J.client_for, "fake")
  local ms = (uv.hrtime() - t0) / 1e6
  local heap_kib = kib0 and (collectgarbage("count") - kib0)
  if opts.heap then collectgarbage("restart") end
  local runs, all = {}, log_lines()
  for i = n0 + 1, #all do
    if all[i]:sub(1, 4) == "run " then runs[#runs + 1] = all[i] end
  end
  local keygens = 0
  for i = s0 + 1, #spawned do
    if is_keygen(spawned[i]) then keygens = keygens + 1 end
  end
  local last = answers[#answers]
  local answer = last and (last.out:match("([^\n]*)\n?$") or "") or nil
  local left = {}
  for _, o in ipairs(outside) do
    if exists(o.dir) then left[#left + 1] = o.dir end
  end
  return { ok = ok, err = err, runs = runs, notes = notes, curls = curls, answers = answers,
           answer = answer, keygens = keygens, heap_kib = heap_kib, ms = ms, privates = outside,
           private_left = left }
end
-- The same verify as the start :JupynvimConnect leads to makes it: the
-- command marks that start while it runs (J._connecting), and its deploy is
-- then the one that was asked for. ALIAS: the remote, "fake" unless named.
local function asked_deploy(opts, alias)
  J._connecting = { alias = alias or "fake" }
  local r = deploy(opts)
  J._connecting = nil
  return r
end
-- The login terminal that :JupynvimConnect opened (its job JOB, in buffer
-- B) stopped as a user can stop it: once it asks for the password. A
-- terminal job stopped in the moment it starts is still this Neovim's own
-- code on its way to becoming the login, and on Linux the hangup the stop
-- sends can then reach this Neovim, which ends on it.
local function stop_login(job, b)
  vim.wait(10000, function()
    return vim.api.nvim_buf_is_valid(b)
      and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n"):find("password:", 1, true) ~= nil
  end, 20)
  vim.fn.jobstop(job)
  vim.fn.jobwait({ job }, 5000)
end
-- The private copies of a release upload: exactly `n` were checked, each in
-- a dir only this user can enter (0700), and none is left after the deploy.
local function private_ok(r, n)
  if #r.privates ~= n or #r.private_left ~= 0 then return false end
  for _, o in ipairs(r.privates) do
    if o.mode ~= 448 then return false end
  end
  return true
end
local function privates(r)
  local t = {}
  for i, o in ipairs(r.privates) do t[i] = ("%s (dir %s)"):format(o.file, o.mode and ("%o"):format(o.mode) or "gone") end
  return ("%d checked outside the cache: %s; left: %s"):format(#r.privates, table.concat(t, ", "),
    vim.inspect(r.private_left))
end
local function note(r, level, text)
  for _, n in ipairs(r.notes) do
    if n.level == level and n.msg:find(text, 1, true) then return n.msg end
  end
  return nil
end
local function said(r)
  local t = {}
  for _, n in ipairs(r.notes) do t[#t + 1] = ("[%s] %s"):format(tostring(n.level), n.msg) end
  return table.concat(t, " / ")
end
local function runs_of(r)
  local t = {}
  for i, l in ipairs(r.runs) do t[i] = l:sub(1, 90) end
  return #r.runs .. ": " .. table.concat(t, " / ")
end
-- Forget what the installer found about ssh-keygen (a tree without the
-- signature check has nothing to forget).
local function sig_reset()
  if type(Install._sig_reset) == "function" then Install._sig_reset() end
end
local function base_case(name)
  set_base(GOOD); clear_record(); clear_cache(); sig_reset()
  return new_home(name)
end

-- ── D1 a cold deploy of the signed release ──────────────────────────────
case("D1 a cold deploy of the signed release", function()
  local h = base_case("d1")
  local r = deploy()
  chk("D1 the deploy ran without an error", r.ok, r.err)
  chk("D1 two ssh channels: the probe, then the upload", #r.runs == 2, runs_of(r))
  chk("D1 the remote holds the served bytes", same_file(remote_bin(h), GOOD_BIN))
  chk("D1 the marker beside it is their sha256", read_file(remote_bin(h) .. ".sha256") == GOOD_SHA,
      read_file(remote_bin(h) .. ".sha256"))
  chk("D1 another account's probe can read the marker", vim.fn.getfperm(remote_bin(h) .. ".sha256") == "rw-r--r--",
      vim.fn.getfperm(remote_bin(h) .. ".sha256"))
  chk("D1 the remote answered: ok, signature checked there", r.answer == "jnv-deploy ok signature", r.answer)
  chk("D1 the notice says it was updated, its signature checked",
      note(r, INFO, ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)), said(r))
  local rec = record()
  chk("D1 the deploy record names it", rec and rec.sha == GOOD_SHA and rec.arch == HERE_ARCH, vim.inspect(rec))
  chk("D1 the cache holds the asset and its .sig", same_file(CACHED, GOOD_BIN) and exists(CACHED .. ".sig"))
  chk("D1 one download of the release: the asset and its .sig", #r.curls == 2, vim.inspect(r.curls))
  chk("D1 no upload is left beside the binary", #up_left(h .. "/.local/bin") == 0, vim.inspect(up_left(h .. "/.local/bin")))
  local up = r.answers[1]
  chk("D1 the check here and the upload read one private copy, in a 0700 dir, removed after",
      private_ok(r, 1) and up ~= nil and up.file == r.privates[1].file,
      privates(r) .. "; uploaded " .. tostring(up and up.file))
end)

-- ── D2 warm: nothing to do ──────────────────────────────────────────────
case("D2 a warm deploy", function()
  local r = deploy()
  chk("D2 no ssh channel", #r.runs == 0, runs_of(r))
  chk("D2 no download", #r.curls == 0, vim.inspect(r.curls))
  chk("D2 no ssh-keygen run", r.keygens == 0, r.keygens)
end)

-- ── D3 a new session with the record ────────────────────────────────────
case("D3 a new session with the record", function()
  J._binary_verified, J._record_trusted = nil, nil
  sig_reset()
  local r = deploy()
  chk("D3 no ssh channel", #r.runs == 0, runs_of(r))
  chk("D3 no download", #r.curls == 0, vim.inspect(r.curls))
  chk("D3 no ssh-keygen run", r.keygens == 0, r.keygens)
  chk("D3 the spawn rests on the record", J._record_trusted and J._record_trusted.fake ~= nil)
end)

-- ── D1a the same cold deploy through the verify that waits for nothing ──
-- A remote open asks for its backend with J.client_for_async: the deploy runs
-- in a coroutine whose processes (the download, the signature checks, the
-- hash, the probe and the upload) resume it from their exit callbacks, so the
-- editor waits for none of them: no vim.wait (which a :wait() of vim.system
-- runs), no vim.fn.system. It does what the synchronous deploy does.
case("D1a a cold deploy through client_for_async waits for nothing", function()
  local h = base_case("d1a")
  local n0 = #log_lines()
  notes, curls, answers, outside = {}, {}, {}, {}
  local s0 = #spawned
  J.clients.fake = nil
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.fake = nil
  local real_wait, real_fn_system = vim.wait, vim.fn.system
  local waits = {}
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.wait = function(...)
    waits[#waits + 1] = "vim.wait: " .. debug.traceback("", 2):gsub("\n", " | "):sub(1, 300)
    return real_wait(...)
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.system = function(...)
    waits[#waits + 1] = "vim.fn.system: " .. debug.traceback("", 2):gsub("\n", " | "):sub(1, 300)
    return real_fn_system(...)
  end
  local got, err
  local ok_call, call_err = pcall(J.client_for_async, "fake", function(cl, e) got, err = cl, e end)
  local at_once = got == nil and err == nil
  local done = real_wait(60000, function() return got ~= nil or err ~= nil end, 10)
  vim.wait, vim.fn.system = real_wait, real_fn_system
  chk("D1a client_for_async returns before the deploy is done", ok_call and at_once, tostring(call_err))
  chk("D1a the backend is handed over once the deploy is done", done and got ~= nil, tostring(err))
  chk("D1a no wait of any kind: no vim.wait, no :wait(), no vim.fn.system", #waits == 0, vim.inspect(waits))
  local runs, all = {}, log_lines()
  for i = n0 + 1, #all do
    if all[i]:sub(1, 4) == "run " then runs[#runs + 1] = all[i] end
  end
  chk("D1a two ssh channels: the probe, then the upload", #runs == 2, table.concat(runs, "\n"))
  chk("D1a the remote holds the served bytes", same_file(remote_bin(h), GOOD_BIN))
  local last = answers[#answers]
  local answer = last and (last.out:match("([^\n]*)\n?$") or "") or nil
  chk("D1a the remote answered: ok, signature checked there", answer == "jnv-deploy ok signature", answer)
  chk("D1a one download of the release: the asset and its .sig", #curls == 2, vim.inspect(curls))
  local keygens = 0
  for i = s0 + 1, #spawned do
    if is_keygen(spawned[i]) then keygens = keygens + 1 end
  end
  chk("D1a the signature was checked here", keygens >= 1, keygens)
  local rec = record()
  chk("D1a the deploy record names it", rec and rec.sha == GOOD_SHA and rec.arch == HERE_ARCH, vim.inspect(rec))
end)

-- ── B5 a cold deploy of a binary of a real size ─────────────────────────
case("B5 a cold deploy of 12 MiB", function()
  local h = base_case("b5")
  set_base(BIG)
  local r = deploy({ heap = true })
  chk("B5 the remote holds the served bytes", same_file(remote_bin(h), BIG_BIN))
  local kib = r.heap_kib or math.huge
  io.write(("  B5 Lua heap growth during the cold deploy of 12 MiB: %.0f KiB (limit 2048), loadavg %s\n")
    :format(kib, loadavg()))
  chk("B5 the Lua heap grew by less than 2 MiB while 12 MiB went up", kib < 2048, ("%.0f KiB"):format(kib))
  local up = r.answers[1]
  -- B5's replacement time is the median of 5 cold uploads, this one and
  -- four more of the cached release to fresh remotes (each 2 channels, the
  -- served bytes there), so one stalled process start is not the cost.
  local ups, cold = { up and up.ms or math.huge }, true
  for i = 2, 5 do
    clear_record()
    local hi = new_home("b5-" .. i)
    local ri = deploy()
    local ui = ri.answers[1]
    cold = cold and #ri.runs == 2 and ui ~= nil and same_file(remote_bin(hi), BIG_BIN)
    ups[i] = ui and ui.ms or math.huge
  end
  local shown = {}
  for i, ms in ipairs(ups) do shown[i] = ("%.0f"):format(ms) end
  local med = median(vim.list_slice(ups))
  local lim, which = limit(500)
  io.write(("  B5 the upload and the remote replacement of 12 MiB: median %.0f ms of 5 (%s ms) (%s), the first whole deploy %.0f ms, loadavg %s\n")
    :format(med, table.concat(shown, " "), which, r.ms, loadavg()))
  chk("B5 four more cold deploys each upload the served bytes in 2 channels", cold, table.concat(shown, " "))
  chk("B5 the remote replacement of 12 MiB, the median of 5, within its time", med <= lim,
      ("%.0f ms (%s), %s"):format(med, table.concat(shown, " "), which))
  set_base(GOOD); clear_record(); clear_cache()
end)

-- ── D4 to D8 signatures refused here ────────────────────────────────────
for _, c in ipairs({
  { "D4", "a tampered asset", TAMPERED, "bad signature" },
  { "D5", "no signature", NOSIG, "no signature" },
  { "D6", "a signature by another key", OTHERKEY, "bad signature" },
  { "D7", "a signature of another tag", REPLAY, "bad signature" },
  { "D8", "a garbage signature", GARBAGE, "bad signature" },
}) do
  local id, what, dir, word = c[1], c[2], c[3], c[4]
  case(id .. " " .. what .. " is refused here", function()
    local h = base_case(id)
    if id == "D4" then
      chk("D4 setup: the asset is not the bytes its signature is over", not same_file(rel_asset(TAMPERED), TAMPERED_SIGNED))
    end
    set_base(dir)
    local r = deploy()
    chk(id .. " only the probe ran", #r.runs == 1, runs_of(r))
    chk(id .. " the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk(id .. " no deploy record", record() == nil, vim.inspect(record()))
    chk(id .. " the ERROR says it was refused: " .. word,
        note(r, ERROR, ("jupynvim: fake: v%s backend refused: %s"):format(VERSION, word)), said(r))
    chk(id .. " nothing is left in the cache", #cache_files() == 0, vim.inspect(cache_files()))
  end)
end

-- ── D9 a cached binary changed after its download ───────────────────────
case("D9 a changed cached binary is fetched again", function()
  base_case("d9-prime")
  local r0 = deploy()
  chk("D9 setup: a good deploy fills the cache", #r0.runs == 2 and same_file(CACHED, GOOD_BIN), runs_of(r0))
  flip_byte(CACHED, 4096)
  chk("D9 setup: the cached binary is changed", not same_file(CACHED, GOOD_BIN))
  clear_record()
  local h = new_home("d9")
  local r = deploy()
  chk("D9 two ssh channels", #r.runs == 2, runs_of(r))
  chk("D9 the release was fetched again: the asset and its .sig", #r.curls == 2, vim.inspect(r.curls))
  chk("D9 the remote holds the good bytes", same_file(remote_bin(h), GOOD_BIN))
  chk("D9 the cache holds the good bytes again", same_file(CACHED, GOOD_BIN))
  chk("D9 the notice says its signature was checked",
      note(r, INFO, ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)), said(r))
  chk("D9 the record names the good bytes", (record() or {}).sha == GOOD_SHA, vim.inspect(record()))
  chk("D9 the first private copy failed its check, the second went up, none is left",
      private_ok(r, 2) and r.answers[1] ~= nil and r.answers[1].file == r.privates[2].file, privates(r))
end)

-- ── D10 a cut upload ────────────────────────────────────────────────────
case("D10 a cut upload is refused by the remote", function()
  set_base(GOOD); clear_record()
  local h = new_home("d10")
  vim.env.JNV_FAKE_TRUNCATE = "4096"
  local ok, r = pcall(deploy)
  vim.env.JNV_FAKE_TRUNCATE = nil
  assert(ok, r)
  chk("D10 the probe and the upload ran", #r.runs == 2, runs_of(r))
  chk("D10 the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
  chk("D10 no upload is left beside it", #up_left(h .. "/.local/bin") == 0, vim.inspect(up_left(h .. "/.local/bin")))
  chk("D10 no deploy record", record() == nil, vim.inspect(record()))
  chk("D10 the private copy is removed after a refused upload", private_ok(r, 1), privates(r))
  chk("D10 the ERROR says the remote refused a damaged upload",
      note(r, ERROR, "jupynvim: fake refused the backend: the upload arrived damaged"), said(r))
  local r2 = deploy()
  chk("D10 the next deploy probes once and uploads", #r2.runs == 2 and same_file(remote_bin(h), GOOD_BIN), runs_of(r2))
  chk("D10 and records it", (record() or {}).sha == GOOD_SHA)
end)

-- ── D11 and D12 a remote ssh-keygen that cannot check signatures ────────
local function stub_dir(name, files)
  local dir = tmp .. "/remote-path-" .. name
  vim.fn.mkdir(dir, "p")
  for fname, body in pairs(files) do
    write_file(dir .. "/" .. fname, body)
    vim.fn.setfperm(dir .. "/" .. fname, "rwxr-xr-x")
  end
  return dir
end
-- A dir of links to these tools only (each that is here).
local function link_dir(name, tools)
  local dir = tmp .. "/links-" .. name
  vim.fn.mkdir(dir, "p")
  for _, t in ipairs(tools) do
    local p = vim.fn.exepath(t)
    if p ~= "" then assert(uv.fs_symlink(p, dir .. "/" .. t)) end
  end
  return dir
end
local OLD_KEYGEN = stub_dir("old-keygen", { ["ssh-keygen"] = table.concat({
  "#!/bin/sh",
  'echo "ssh-keygen: unknown option -- Y" >&2',
  'echo "usage: ssh-keygen [-q] [-a rounds] [-b bits] [-C comment] [-f output_keyfile]" >&2',
  "exit 1", "" }, "\n") })
local CHECKSUM = ("jupynvim: backend v%s updated on fake (checksum checked there)"):format(VERSION)
for _, c in ipairs({
  { "D11", "an old ssh-keygen", OLD_KEYGEN .. ":/usr/bin:/bin" },
  { "D12", "no ssh-keygen", link_dir("no-keygen", { "mkdir", "cat", "shasum", "sha256sum", "perl", "chmod", "mv", "rm", "head", "uname" }) },
}) do
  local id, what, path = c[1], c[2], c[3]
  case(id .. " a remote with " .. what .. " gets the checksum path", function()
    local h = base_case(id)
    vim.env.JNV_FAKE_PATH = path
    local ok, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    assert(ok, r)
    chk(id .. " two ssh channels", #r.runs == 2, runs_of(r))
    chk(id .. " the remote holds the served bytes", same_file(remote_bin(h), GOOD_BIN))
    chk(id .. " the remote answered: ok, checksum only",
        r.answer == "jnv-deploy ok checksum (ssh-keygen here cannot check signatures)", r.answer)
    chk(id .. " the notice says the checksum was checked there", note(r, INFO, CHECKSUM), said(r))
    chk(id .. " the deploy record names it", (record() or {}).sha == GOOD_SHA)
  end)
end

-- ── D13 a remote with no sha256 tool ────────────────────────────────────
case("D13 a remote with no sha256 tool is refused", function()
  local h = base_case("d13")
  vim.env.JNV_FAKE_PATH = link_dir("no-sha", { "mkdir", "cat", "chmod", "mv", "rm", "head", "uname", "ssh-keygen" })
  local ok, r = pcall(deploy)
  vim.env.JNV_FAKE_PATH = nil
  assert(ok, r)
  chk("D13 the probe and the upload ran", #r.runs == 2, runs_of(r))
  chk("D13 the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
  chk("D13 no upload is left beside it", #up_left(h .. "/.local/bin") == 0)
  chk("D13 no deploy record", record() == nil)
  chk("D13 the ERROR names what the remote lacks",
      note(r, ERROR, "jupynvim: fake refused the backend: neither sha256sum nor shasum is here"), said(r))
end)

-- ── D14 six login shells ────────────────────────────────────────────────
case("D14 the deploy and the probe under six login shells", function()
  local mac = uv.os_uname().sysname == "Darwin"
  local ran, skipped = {}, {}
  for _, shell in ipairs({ "/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/csh", "/bin/tcsh" }) do
    if vim.fn.executable(shell) ~= 1 then
      if mac or shell == "/bin/sh" or shell == "/bin/bash" then
        chk("D14 " .. shell .. " is here", false, "it must be on this system")
      else
        skipped[#skipped + 1] = shell
      end
    else
      local h = base_case("d14")
      vim.env.JNV_FAKE_SHELL = shell
      local ok, r = pcall(deploy)
      local okp, probe = pcall(function()
        return run({ "ssh", "-T", P.host, assert(J._probe_cmd(P.core_path)) })
      end)
      vim.env.JNV_FAKE_SHELL = nil
      assert(ok, r)
      chk("D14 " .. shell .. ": two ssh channels", #r.runs == 2, runs_of(r))
      chk("D14 " .. shell .. ": the remote holds the served bytes", same_file(remote_bin(h), GOOD_BIN))
      chk("D14 " .. shell .. ": ok, signature checked there", r.answer == "jnv-deploy ok signature", r.answer)
      chk("D14 " .. shell .. ": a later probe prints the arch, the path core_path resolves to there and the marker",
          okp and probe.code == 0 and probe.stdout == "Linux " .. HERE_ARCH .. "\njnv-path " .. remote_bin(h)
            .. "\njnv-sha " .. GOOD_SHA .. "\n",
          okp and show(probe.code, probe.stdout, probe.stderr) or probe)
      ran[#ran + 1] = shell
    end
  end
  io.write(("  D14 ran under: %s%s\n"):format(table.concat(ran, " "),
    #skipped > 0 and ("; not installed here: " .. table.concat(skipped, " ")) or ""))
end)

-- ── D15 core_path with a space, a variable, and a quote ─────────────────
-- The probe hands core_path to the remote's /bin/sh as one single-quoted
-- word, whatever the login shell, and that sh expands it once: a leading
-- ~, ~/ or ~user/, a variable of the remote's environment ($WORK on a
-- cluster, ${HOME}) and the POSIX parameter forms (${SCRATCH:-$HOME},
-- ${A:-${B}/x}, ${#HOME}, ${HOME%/*}). It prints the path it found
-- (jnv-path), and that path, single-quoted, is what the upload writes and
-- the spawn runs, so a slurm step on a compute node with another
-- environment still runs the file the probe found, and a record hit spawns
-- the path the record names. A space and a non-ASCII letter (an accented
-- or a CJK directory name) stay as they are, in the C locale and in a UTF-8
-- one (where bash 3.2 as sh would read a letter right after a variable name
-- as part of the name: every $NAME goes as ${NAME}), and so do # % ^ * ? [ ]
-- in a directory name and whatever follows a variable ($WORK[1], $WORK:h,
-- which zsh and csh would read as a subscript or a modifier). With no probe
-- (auto_install = false, a record from before the path was kept) the spawn
-- resolves it the same way itself. A $ that names no variable ($1, $$, $_,
-- ${1}, ${#}, a lone or trailing $, an unclosed ${) is refused before any
-- ssh, and so is a ~user with no slash (a home directory, not a file); a
-- core_path that does not resolve there (${NOPE:?unset}), or resolves to a
-- path the remote shell cannot take (a quote in a variable's value), gets
-- its WARN after the one probe, and nothing goes up. A ~ an expansion
-- leaves at the start (${SCRATCH:-~}/bin, SCRATCH unset) is expanded as a
-- login shell would; a ~user an expansion gives only for a user the remote
-- has, and nothing of a value is ever run. Neovim's own 'shell' (fish,
-- tcsh) changes no word that goes to the remote. The spawn command is run
-- through the fake remote to see where it lands.
local SHELLS = { "/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/csh", "/bin/tcsh" }
local DOLLARWARN = "jupynvim: fake: core_path has a $ that names no variable"
local NORESOLVE = "jupynvim: fake: core_path does not resolve there; backend not uploaded"
local BADRESOLVED = "jupynvim: fake: core_path resolves to a path the remote shell cannot take"
local HOMEWARN = "jupynvim: fake: core_path names a home directory, not a file"
-- A UTF-8 locale this system has, for the remote's LANG, or nil.
local function utf8_locale()
  local loc = vim.fn.exepath("locale")
  if loc == "" then return nil end
  for _, l in ipairs({ "C.UTF-8", "en_US.UTF-8", "C.utf8", "en_US.utf8" }) do
    local r = run({ "/usr/bin/env", "-i", "LANG=" .. l, "LC_ALL=" .. l, loc, "charmap" })
    if r.code == 0 and vim.trim(r.stdout or "") == "UTF-8" then return l end
  end
  return nil
end
-- One word as M._sh_quote writes it, read as a POSIX shell reads it: what is
-- inside single quotes as it is, a backslash outside them takes the next
-- byte ('\'' is a quote, '\\' a backslash).
local function unquote(w)
  local out, i = {}, 1
  while i <= #w do
    local c = w:sub(i, i)
    if c == "'" then
      local j = w:find("'", i + 1, true) or (#w + 1)
      out[#out + 1] = w:sub(i + 1, j - 1)
      i = j + 1
    elseif c == "\\" then
      out[#out + 1] = w:sub(i + 1, i + 1)
      i = i + 2
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out)
end
-- The command the spawn would run on the remote for the profile, and its
-- word for core_path: the command the wrapper's JNV_CMD holds, which its sh
-- evals (the word that followed exec before the wrapper).
local function spawn_cmd()
  local cmd = J._build_ssh_cmd(vim.tbl_extend("force", {}, P, { label = "fake" }))
  local q = (cmd[#cmd] or ""):match("^exec env JNV_CMD=(.-) JNV_REC=")
  return cmd, q and unquote(q) or nil
end
-- The processes the ssh stand-in's command started (the waiting sh and the
-- backend under it), not the stand-in itself: what a stopped remote is.
local function session_of(pid)
  local out, queue = {}, { pid }
  while #queue > 0 do
    local p = table.remove(queue)
    local r = real_system({ "pgrep", "-P", tostring(p) }, { text = true }):wait()
    for kid in (r.stdout or ""):gmatch("%d+") do
      out[#out + 1] = tonumber(kid)
      queue[#queue + 1] = tonumber(kid)
    end
  end
  return out
end
-- Signals the remote side of a client (see session_of).
local function signal_all(pids, sig)
  for _, p in ipairs(pids) do pcall(uv.kill, p, sig) end
end
-- What a backend that never answered says of its exit when no notebook is open on it (recover.lua start_failed_remote
-- and start_failed_slurm, held like any notice): its forms, widest first. `why` is the reason the exit gives
-- ("code=3"); a stderr line after it only lengthens the whole line.
local function not_started_forms(alias, why, slurm)
  local head = ("jupynvim: the %s backend could not be started"):format(alias)
  local way = slurm
      and (". :JupynvimUseJob %s <new jobid> if its job ended, :JupynvimConnect %s if the connection is gone"):format(alias, alias)
    or (". :JupynvimConnect %s if the connection is gone"):format(alias)
  local forms = { head .. " (" .. why .. ")" .. way, head .. way }
  if slurm then
    forms[#forms + 1] = ("%s; :JupynvimUseJob %s <new jobid> or :JupynvimConnect %s"):format(head, alias, alias)
    forms[#forms + 1] = ("%s; :JupynvimUseJob %s <new jobid>"):format(head, alias)
    forms[#forms + 1] = ("jupynvim: %s did not start; :JupynvimUseJob %s <new jobid>"):format(alias, alias)
  else
    forms[#forms + 1] = ("%s; :JupynvimConnect %s"):format(head, alias)
    forms[#forms + 1] = ("jupynvim: %s did not start; :JupynvimConnect %s"):format(alias, alias)
  end
  return forms
end
-- The first of those forms that fits `room` cells, else the last cut to them.
local function not_started_at(alias, why, slurm, room)
  local forms = not_started_forms(alias, why, slurm)
  for _, f in ipairs(forms) do
    if vim.fn.strdisplaywidth(f) <= room then return f end
  end
  local lastf = forms[#forms]
  local n = vim.fn.strchars(lastf, 1)
  while n > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(lastf, 0, n, 1)) > room do n = n - 1 end
  return (vim.fn.strcharpart(lastf, 0, n, 1):gsub("%s+$", ""))
end
-- Whether `msg` is that line for an exit with code `code`: where the message line is wide, the stderr of the exit
-- may be in its reason (cut to fit), so its start and its way back are compared; where it is narrow, the
-- line is one of the forms that name no reason, and the whole line is.
local function is_not_started(msg, alias, code, slurm, room)
  msg = msg or ""
  if room < 100 then return msg == not_started_at(alias, "code=" .. tostring(code), slurm, room) end
  local forms = not_started_forms(alias, "code=" .. tostring(code), slurm)
  local head = forms[1]:match("^(.-%(code=%d+)")
  local tail = forms[2]:sub(#forms[2] - #(forms[2]:match("%. :.*$") or "") + 1)
  return msg:sub(1, #head) == head and msg:sub(-#tail) == tail
end
-- Whether a spawn word is the inline form: the remote's sh resolves
-- core_path itself, then runs it.
local function inline_word(word) return type(word) == "string" and word:sub(1, 12) == "/bin/sh -c '" end
-- The file the spawn's word lands on there: a quoted path as the login
-- shell reads it (echoed), and the inline form with its exec "$c" replaced
-- by printf "%s\n" "$c".
local function spawn_resolves()
  local _, word = spawn_cmd()
  if not word then return nil end
  local cmd = "/bin/echo " .. word
  if inline_word(word) then
    local n
    cmd, n = word:gsub('exec "%$c"', 'printf "%%s\\n" "$c"')
    if n ~= 1 then return nil end
  end
  local r = run({ "ssh", "-T", P.host, cmd })
  return r.code == 0 and (r.stdout or ""):gsub("\n$", "") or nil
end
-- A login shell `shell` whose environment also has `vars` (NAME = value),
-- as a cluster's has $SCRATCH: a wrapper that exports them and runs the
-- shell with the arguments sshd gives it.
local envsh_n = 0
local function env_shell(shell, vars)
  envsh_n = envsh_n + 1
  local lines, names = { "#!/bin/sh" }, vim.tbl_keys(vars)
  table.sort(names)
  for _, k in ipairs(names) do lines[#lines + 1] = k .. "=" .. vim.fn.shellescape(vars[k]) .. "; export " .. k end
  lines[#lines + 1] = "exec " .. shell .. ' "$@"'
  local p = ("%s/envsh/%03d"):format(tmp, envsh_n)
  write_file(p, table.concat(lines, "\n") .. "\n")
  vim.fn.setfperm(p, "rwxr-xr-x")
  return p
end
-- The probe of each core_path of `cores` in one ssh channel (the commands
-- joined by ;, which every login shell here takes): what each one's
-- jnv-path line names, in order (false for a core_path the plugin makes
-- no probe for, with why), and the run.
local function probe_paths(cores)
  local cmds, out, why = {}, {}, {}
  for i, c in ipairs(cores) do
    local pc, pwhy = J._probe_cmd(c)
    if pc then cmds[#cmds + 1] = pc .. " ; echo jnv-probed" else why[i] = tostring(pwhy) end
  end
  local r = #cmds > 0 and run({ "ssh", "-T", P.host, table.concat(cmds, " ; ") }) or { stdout = "", code = 0 }
  local got, path = {}, nil
  for l in (r.stdout or ""):gmatch("[^\n]+") do
    local p = l:match("^jnv%-path (.*)$")
    if p then path = p
    elseif l == "jnv-probed" then got[#got + 1] = path or "(no jnv-path)"; path = nil end
  end
  local k = 0
  for i = 1, #cores do
    if why[i] then out[i] = false else k = k + 1; out[i] = got[k] end
  end
  return out, why, r
end
case("D15 core_path with a space, a variable and a quote", function()
  local ok, err = pcall(function()
    local h = base_case("d15-space")
    P.core_path = "~/my bin/jupynvim-core"
    local r = deploy()
    chk("D15 a space: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D15 a space: deployed there", same_file(remote_bin(h, "my bin/jupynvim-core"), GOOD_BIN))
    chk("D15 a space: the marker beside it", read_file(remote_bin(h, "my bin/jupynvim-core.sha256")) == GOOD_SHA)
    chk("D15 a space: the old binary elsewhere is left alone", read_file(remote_bin(h)) == "OLD\n")
    chk("D15 a space: the spawn runs that file", spawn_resolves() == remote_bin(h, "my bin/jupynvim-core"),
        show(spawn_resolves(), (select(2, spawn_cmd()))))
    chk("D15 a space: after the probe the spawn's word is the path it found there, single-quoted",
        select(2, spawn_cmd()) == "'" .. remote_bin(h, "my bin/jupynvim-core") .. "'", (select(2, spawn_cmd())))

    h = base_case("d15-home")
    P.core_path = "$HOME/.local/bin/jupynvim-core"
    r = deploy()
    chk("D15 $HOME: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D15 $HOME: deployed there", same_file(remote_bin(h), GOOD_BIN))
    chk("D15 $HOME: the marker beside it", read_file(remote_bin(h) .. ".sha256") == GOOD_SHA)
    chk("D15 $HOME: no directory named $HOME was made", not exists(h .. "/$HOME"))

    -- ${HOME}, as a profile may write it
    h = base_case("d15-brace")
    P.core_path = "${HOME}/bin/jupynvim-core"
    r = deploy()
    chk("D15 ${HOME}: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D15 ${HOME}: deployed there", same_file(remote_bin(h, "bin/jupynvim-core"), GOOD_BIN), said(r))
    chk("D15 ${HOME}: the spawn runs that file", spawn_resolves() == remote_bin(h, "bin/jupynvim-core"),
        tostring(spawn_resolves()))

    -- a variable of the remote's environment, as a cluster's $WORK
    h = base_case("d15-work")
    local work = h .. "/the-work-dir"
    vim.env.JNV_FAKE_WORK = work
    P.core_path = "$WORK/bin/jupynvim-core"
    r = deploy()
    chk("D15 $WORK: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D15 $WORK: deployed where $WORK is", same_file(work .. "/bin/jupynvim-core", GOOD_BIN), said(r))
    chk("D15 $WORK: the marker beside it", read_file(work .. "/bin/jupynvim-core.sha256") == GOOD_SHA)
    chk("D15 $WORK: no directory named $WORK was made", not exists(h .. "/$WORK"))
    chk("D15 $WORK: the spawn runs that file", spawn_resolves() == work .. "/bin/jupynvim-core",
        show(spawn_resolves(), (select(2, spawn_cmd()))))
    local r2 = deploy()
    chk("D15 $WORK: the record holds for the next connect", #r2.runs == 0, runs_of(r2))

    -- The wrapped spawn itself, under each login shell: the whole last word of
    -- the command (the waiting sh, with the backend's command in JNV_CMD), its
    -- inline form's exec "$c" replaced, in the quoted form it has there, by a
    -- printf of the path. With no probe for the core_path the remote's sh
    -- resolves it, and the file it prints is the one the deploy writes.
    do
      local wrapped = {
        { "$HOME", "$HOME/bin/jupynvim-core", function(hh) return remote_bin(hh, "bin/jupynvim-core") end },
        { "${HOME}", "${HOME}/bin/jupynvim-core", function(hh) return remote_bin(hh, "bin/jupynvim-core") end },
        { "$WORK", "$WORK/bin/jupynvim-core", function(_, wk) return wk .. "/bin/jupynvim-core" end },
      }
      for _, w in ipairs(wrapped) do
        for _, shell in ipairs(SHELLS) do
          if vim.fn.executable(shell) == 1 then
            local hh = base_case("d15-wrapped")
            local wk = hh .. "/the-work-dir"
            vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_SHELL = wk, shell
            P.core_path = w[2]
            local resolved0 = J._core_resolved.fake
            J._core_resolved.fake = nil
            local okc, cmd = pcall(spawn_cmd)
            J._core_resolved.fake = resolved0
            local okr, rr, n = false, nil, nil
            if okc and cmd then
              local run_cmd = vim.deepcopy(cmd)
              run_cmd[#run_cmd], n = cmd[#cmd]:gsub('exec "%$c"', 'printf "%%s\\n" "$c"')
              okr, rr = pcall(run, run_cmd)
            end
            vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_SHELL = nil, nil
            chk(("D15 the wrapped spawn lands on that file under every login shell: %s, %s"):format(w[1], shell),
                okr and n == 1 and rr.code == 0 and rr.stdout == w[3](hh, wk) .. "\n",
                okr and (show(rr.code, rr.stdout, rr.stderr) .. " exec replaced " .. tostring(n)) or tostring(rr))
          end
        end
      end
    end

    -- a non-ASCII directory (accented and CJK), the signed release
    h = base_case("d15-nonascii")
    P.core_path = "~/données 日本/jupynvim-core"
    r = deploy()
    chk("D15 a non-ASCII directory: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D15 a non-ASCII directory: ok, signature checked there", r.answer == "jnv-deploy ok signature", r.answer)
    chk("D15 a non-ASCII directory: deployed there", same_file(remote_bin(h, "données 日本/jupynvim-core"), GOOD_BIN),
        said(r))
    chk("D15 a non-ASCII directory: the marker beside it",
        read_file(remote_bin(h, "données 日本/jupynvim-core.sha256")) == GOOD_SHA)
    chk("D15 a non-ASCII directory: the old binary elsewhere is left alone", read_file(remote_bin(h)) == "OLD\n")
    chk("D15 a non-ASCII directory: the spawn runs that file",
        spawn_resolves() == remote_bin(h, "données 日本/jupynvim-core"), show(spawn_resolves(), (select(2, spawn_cmd()))))
    r2 = deploy()
    chk("D15 a non-ASCII directory: the record holds for the next connect", #r2.runs == 0, runs_of(r2))

    -- a variable the remote does not have: the probe finds the path empty
    -- there, and nothing goes up
    h = base_case("d15-unset")
    P.core_path = "$JNV_NOT_SET_THERE"
    r = deploy()
    chk("D15 an unset variable: the probe alone ran", #r.runs == 1, runs_of(r))
    chk("D15 an unset variable: the one notice, a WARN: " .. BADRESOLVED,
        #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == BADRESOLVED, said(r))
    chk("D15 an unset variable: the remote keeps OLD and nothing is left in its home",
        read_file(remote_bin(h)) == "OLD\n" and #up_left(h) == 0 and #up_left(h .. "/.local/bin") == 0,
        vim.inspect(up_left(h)))
    chk("D15 an unset variable: no deploy record", record() == nil, vim.inspect(record()))
    chk("D15 an unset variable: the spawn resolves it there itself", inline_word((select(2, spawn_cmd()))),
        (select(2, spawn_cmd())))

    -- your own backend at each of these, run by the spawn command itself
    -- under each login shell: the file the deploy put there answers
    local mine = tmp .. "/mine-d15/jupynvim-core"
    write_file(mine, "#!/bin/sh\necho NEW-BACKEND\n")
    vim.fn.setfperm(mine, "rwxr-xr-x")
    P.local_core = mine
    local UTF8 = utf8_locale()
    if uv.os_uname().sysname == "Darwin" then
      chk("D15 a UTF-8 locale is here", UTF8 ~= nil, "macOS has C.UTF-8 and en_US.UTF-8")
    end
    io.write(("  D15 the UTF-8 locale of the remote: %s\n"):format(tostring(UTF8 or "none here")))
    local routes = {
      { what = "$WORK with a space", core = "$WORK/my bin/jupynvim-core",
        at = function(_, w) return w .. "/my bin/jupynvim-core" end },
      { what = "a non-ASCII directory", core = "~/données 日本/jupynvim-core",
        at = function(hh) return hh .. "/données 日本/jupynvim-core" end },
      -- ${WORK} goes as $WORK, so the name must still end before the x
      { what = "a letter right after ${WORK}", core = "${WORK}x/jupynvim-core",
        at = function(_, w) return w .. "x/jupynvim-core" end },
    }
    if UTF8 then
      routes[#routes + 1] = { what = "a non-ASCII directory (" .. UTF8 .. ")", core = "~/données 日本/jupynvim-core",
        lang = UTF8, at = function(hh) return hh .. "/données 日本/jupynvim-core" end }
      routes[#routes + 1] = { what = "a non-ASCII letter right after $WORK (" .. UTF8 .. ")",
        core = "$WORKé/jupynvim-core", lang = UTF8, at = function(_, w) return w .. "é/jupynvim-core" end }
    end
    for _, route in ipairs(routes) do
      P.core_path = route.core
      for _, shell in ipairs(SHELLS) do
        if vim.fn.executable(shell) == 1 then
          h = base_case("d15-run")
          work = h .. "/work"
          write_file(work .. "/my", "a file where a split word would look\n")
          vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = work, shell, route.lang
          local okd, rd = pcall(deploy)
          local okr, rr = pcall(function() return run(spawn_cmd()) end)
          -- the same word behind a setup_cmd (bash -lc) and behind a slurm prefix
          P.setup_cmd = "true"
          local oks, rs = pcall(function() return run(spawn_cmd()) end)
          P.setup_cmd, P.slurm = nil, "/usr/bin/env"
          local okl, rl = pcall(function() return run(spawn_cmd()) end)
          P.slurm = nil
          vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil
          assert(okd, rd)
          local tag = "D15 " .. shell .. ": " .. route.what
          chk(tag .. ": deployed there", read_file(route.at(h, work)) == read_file(mine), runs_of(rd) .. " " .. said(rd))
          chk(tag .. ": the spawn command runs the deployed backend",
              okr and rr.code == 0 and rr.stdout == "NEW-BACKEND\n", okr and show(rr.code, rr.stdout, rr.stderr) or rr)
          chk(tag .. ": and so it does behind a setup_cmd",
              oks and rs.code == 0 and rs.stdout == "NEW-BACKEND\n", oks and show(rs.code, rs.stdout, rs.stderr) or rs)
          chk(tag .. ": and behind a slurm prefix",
              okl and rl.code == 0 and rl.stdout == "NEW-BACKEND\n", okl and show(rl.code, rl.stdout, rl.stderr) or rl)
        end
      end
    end
    P.local_core = nil
    vim.env.JNV_FAKE_WORK = nil

    -- the signed release at core_paths with # % ^ * ? [ ] in a directory
    -- name, and right after $WORK a modifier and a subscript for zsh and
    -- csh (:h, [1]) that must stay plain text: deployed with its signature
    -- checked there, probed and spawned under each login shell, in the C
    -- locale and a UTF-8 one. The release's binary is a script, so the
    -- spawn command can run it. It is downloaded once; each deploy has a
    -- fresh remote home and no record, so it probes and uploads.
    local SCRIPT = release("script")
    local SCRIPT_BIN = rel_asset(SCRIPT)
    write_file(SCRIPT_BIN, "#!/bin/sh\necho SIGNED-BACKEND\n")
    vim.fn.setfperm(SCRIPT_BIN, "rwxr-xr-x")
    sign(SCRIPT_BIN, RELEASE, NS, SCRIPT_BIN .. ".sig")
    local SCRIPT_SHA = sha_of(SCRIPT_BIN)
    local signed_routes = {}
    for _, lang in ipairs({ false, UTF8 or nil }) do
      local in_lang = lang and (" (" .. lang .. ")") or " (C)"
      signed_routes[#signed_routes + 1] = { what = "# % ^ * ? [ ] in a directory" .. in_lang,
        core = "~/c#1 [x]*?%^/jupynvim-core", lang = lang or nil,
        at = function(hh) return hh .. "/c#1 [x]*?%^/jupynvim-core" end }
      signed_routes[#signed_routes + 1] = { what = ":h[1] right after $WORK" .. in_lang,
        core = "$WORK:h[1]/jupynvim-core", lang = lang or nil,
        at = function(_, w) return w .. ":h[1]/jupynvim-core" end }
    end
    base_case("d15-signed")
    set_base(SCRIPT)
    local t_signed = uv.hrtime()
    for _, route in ipairs(signed_routes) do
      P.core_path = route.core
      for _, shell in ipairs(SHELLS) do
        if vim.fn.executable(shell) == 1 then
          clear_record()
          h = new_home("d15-signed")
          work = h .. "/work"
          vim.fn.mkdir(work, "p")
          vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = work, shell, route.lang
          local okd, rd = pcall(deploy)
          local okp, probe = pcall(function()
            return run({ "ssh", "-T", P.host, assert(J._probe_cmd(P.core_path)) })
          end)
          local okr, rr = pcall(function() return run(spawn_cmd()) end)
          P.setup_cmd = "true"
          local oks, rs = pcall(function() return run(spawn_cmd()) end)
          P.setup_cmd = nil
          vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil
          assert(okd, rd)
          local at = route.at(h, work)
          local tag = "D15 " .. shell .. ": " .. route.what
          chk(tag .. ": two ssh channels, ok, signature checked there",
              #rd.runs == 2 and rd.answer == "jnv-deploy ok signature", runs_of(rd) .. " / " .. tostring(rd.answer)
                .. " / " .. said(rd))
          chk(tag .. ": the signed bytes and the marker there", same_file(at, SCRIPT_BIN)
              and read_file(at .. ".sha256") == SCRIPT_SHA and read_file(remote_bin(h)) == "OLD\n", at)
          chk(tag .. ": the probe names that file and reads its marker",
              okp and probe.code == 0 and probe.stdout == "Linux " .. HERE_ARCH .. "\njnv-path " .. at
                .. "\njnv-sha " .. SCRIPT_SHA .. "\n",
              okp and show(probe.code, probe.stdout, probe.stderr) or probe)
          chk(tag .. ": the spawn command runs it",
              okr and rr.code == 0 and rr.stdout == "SIGNED-BACKEND\n", okr and show(rr.code, rr.stdout, rr.stderr) or rr)
          chk(tag .. ": and so it does behind a setup_cmd",
              oks and rs.code == 0 and rs.stdout == "SIGNED-BACKEND\n", oks and show(rs.code, rs.stdout, rs.stderr) or rs)
        end
      end
    end
    set_base(GOOD)
    vim.env.JNV_FAKE_WORK = nil
    io.write(("  D15 the signed routes: %d, %.2f s (load %s)\n"):format(#signed_routes,
      (uv.hrtime() - t_signed) / 1e9, loadavg()))

    h = base_case("d15-quote")
    P.core_path = "~/it's/jupynvim-core"
    r = deploy()
    chk("D15 a quote: no ssh channel", #r.runs == 0, runs_of(r))
    chk("D15 a quote: the WARN says the remote shell cannot take it",
        note(r, WARN, "jupynvim: fake: core_path has a character the remote shell cannot take"), said(r))
    chk("D15 a quote: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D15 a quote: nothing checked or fetched first (no ssh-keygen run, no download)",
        r.keygens == 0 and #r.curls == 0, show(r.keygens, #r.curls))
    -- and on a machine without ssh-keygen, the core_path WARN still comes
    -- first: it is the one thing to fix
    h = base_case("d15-quote-nokeygen")
    vim.env.PATH = FAKEBIN .. ":" .. link_dir("here-no-keygen-d15", { "sh", "curl", "shasum", "sha256sum", "perl", "cp", "mkdir", "chmod" })
    sig_reset()
    r = deploy()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    sig_reset()
    chk("D15 a quote, no ssh-keygen here: the core_path WARN, not another refusal",
        note(r, WARN, "jupynvim: fake: core_path has a character the remote shell cannot take")
          and not note(r, ERROR, "backend not checked"), said(r))
    -- a $ that names no variable: every character is one core_path may
    -- have, so the WARN says what is wrong with the $
    for _, cp in ipairs({ "$1/x", "$$/x", "$_/x", "${1}/x", "${#}/x", "$/x", "/x/$", "${A", "${A:-b" }) do
      h = base_case("d15-dollar")
      P.core_path = cp
      r = deploy()
      chk(("D15 %s: the one notice, a WARN: %s; no ssh channel, no ssh-keygen run, no download, and the remote keeps OLD"):format(
          cp, DOLLARWARN), #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == DOLLARWARN
          and #r.runs == 0 and r.keygens == 0 and #r.curls == 0 and read_file(remote_bin(h)) == "OLD\n",
          said(r) .. " / " .. runs_of(r) .. " / " .. show(r.keygens, #r.curls))
    end
    -- ~user with no slash is a home directory, never the backend's file:
    -- the WARN says so, rather than naming a character
    h = base_case("d15-homedir")
    P.core_path = "~bob"
    r = deploy()
    chk(("D15 ~bob: the one notice, a WARN: %s; no ssh channel, no ssh-keygen run, no download, and the remote keeps OLD"):format(
        HOMEWARN), #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == HOMEWARN
        and #r.runs == 0 and r.keygens == 0 and #r.curls == 0 and read_file(remote_bin(h)) == "OLD\n",
        said(r) .. " / " .. runs_of(r) .. " / " .. show(r.keygens, #r.curls))

    -- core_path expanded once by the remote's sh (G1-015). Every form,
    -- probed under each login shell in the C and a UTF-8 locale, in one
    -- channel each: the path its jnv-path line names there. The remote's
    -- environment has WORK and B, and in a second pass SCRATCH. ~user/ is
    -- this account's own home, climbed back to / and down into this run's
    -- temp dir, so nothing is written in the home itself.
    local pw = uv.os_get_passwd() or {}
    local user_ok = type(pw.username) == "string" and pw.username:find("^[A-Za-z0-9._-]+$") ~= nil
      and type(pw.homedir) == "string" and pw.homedir:find("^/[^/]") ~= nil
    chk("D15 this account's name and home make a ~user/ core_path", user_ok, vim.inspect(pw))
    local climb = user_ok and ("../"):rep(#vim.split((pw.homedir:gsub("^/", ""):gsub("/$", "")), "/", { plain = true })) or ""
    local function forms(hh, w)
      local rel = (hh:gsub("^/", "")) .. "/tilde-user/jupynvim-core"
      local t = {
        { "${SCRATCH:-$HOME}/bin/jupynvim-core", hh .. "/bin/jupynvim-core" },
        { "${A:-${B}/x}/jupynvim-core", hh .. "/bee/x/jupynvim-core" },
        { "~/my bin/jupynvim-core", hh .. "/my bin/jupynvim-core" },
        { "$HOME/.local/bin/jupynvim-core", hh .. "/.local/bin/jupynvim-core" },
        { "${HOME}/bin/jupynvim-core", hh .. "/bin/jupynvim-core" },
        { "$WORK/bin/jupynvim-core", w .. "/bin/jupynvim-core" },
        { "~/données 日本/jupynvim-core", hh .. "/données 日本/jupynvim-core" },
        { "$WORK[1]/jupynvim-core", w .. "[1]/jupynvim-core" },
        { "$WORK:h/jupynvim-core", w .. ":h/jupynvim-core" },
        { "$WORKé/jupynvim-core", w .. "é/jupynvim-core" },
        { "~", hh },
        { "${#HOME}/jupynvim-core", #hh .. "/jupynvim-core" },
        { "${HOME%/*}/up/jupynvim-core", (hh:gsub("/[^/]*$", "")) .. "/up/jupynvim-core" },
        { "${x:-y}/jupynvim-core", "y/jupynvim-core" },
      }
      if user_ok then
        t[#t + 1] = { "~" .. pw.username .. "/" .. climb .. rel, pw.homedir .. "/" .. climb .. rel }
      end
      return t
    end
    local t_forms = uv.hrtime()
    for _, lang in ipairs({ false, UTF8 or nil }) do
      local in_lang = lang and (" (" .. lang .. ")") or " (C)"
      for _, shell in ipairs(SHELLS) do
        if vim.fn.executable(shell) == 1 then
          for _, pass in ipairs({ "unset", "set" }) do
            h = new_home("d15-forms")
            local w = h .. "/work"
            local list = forms(h, w)
            if pass == "set" then list = { { "${SCRATCH:-$HOME}/bin/jupynvim-core", h .. "/scratch/bin/jupynvim-core" } } end
            local cores = {}
            for i, f in ipairs(list) do cores[i] = f[1] end
            vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_LANG = w, lang or nil
            vim.env.JNV_FAKE_SHELL = env_shell(shell, pass == "set" and { B = h .. "/bee", SCRATCH = h .. "/scratch" }
              or { B = h .. "/bee" })
            local okp, got, why = pcall(probe_paths, cores)
            vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_LANG, vim.env.JNV_FAKE_SHELL = nil, nil, nil
            assert(okp, got)
            for i, f in ipairs(list) do
              chk(("D15 %s%s: %s%s resolves there to %s"):format(shell, in_lang, f[1],
                  pass == "set" and " with SCRATCH set" or "", f[2]), got[i] == f[2], show(got[i], why[i]))
            end
          end
        end
      end
    end
    io.write(("  D15 the forms probed: %.2f s (load %s)\n"):format((uv.hrtime() - t_forms) / 1e9, loadavg()))

    -- ${SCRATCH:-$HOME}/bin/jupynvim-core, SCRATCH unset there and set
    -- there, under each login shell in the C and a UTF-8 locale: deployed
    -- where the probe found, the spawn and a slurm step (whose stand-in srun
    -- runs it with SCRATCH set elsewhere, where another backend waits) run
    -- that file, and with no probe (auto_install = false, the signed
    -- release: nothing goes up) the spawn's own sh lands on it
    local SRUN = tmp .. "/srun-scratch"
    write_file(SRUN, '#!/bin/sh\nSCRATCH="$HOME/other"; export SCRATCH; exec "$@"\n')
    vim.fn.setfperm(SRUN, "rwxr-xr-x")
    local function decoy(hh)
      write_file(hh .. "/other/bin/jupynvim-core", "#!/bin/sh\necho WRONG-BACKEND\n")
      vim.fn.setfperm(hh .. "/other/bin/jupynvim-core", "rwxr-xr-x")
    end
    local SCR = "${SCRATCH:-$HOME}/bin/jupynvim-core"
    local t_scr = uv.hrtime()
    for _, set in ipairs({ false, true }) do
      for _, lang in ipairs({ false, UTF8 or nil }) do
        for _, shell in ipairs(SHELLS) do
          if vim.fn.executable(shell) == 1 then
            h = base_case("d15-scratch")
            decoy(h)
            local at = h .. (set and "/scratch" or "") .. "/bin/jupynvim-core"
            P.core_path, P.local_core = SCR, mine
            vim.env.JNV_FAKE_SHELL = env_shell(shell, set and { SCRATCH = h .. "/scratch" } or {})
            vim.env.JNV_FAKE_LANG = lang or nil
            local okd, rd = pcall(deploy)
            local resolved = vim.deepcopy((J._core_resolved or {}).fake)
            local rec = record()
            local word = select(2, spawn_cmd())
            local okr, rr = pcall(function() return run(spawn_cmd()) end)
            P.slurm = SRUN
            local okl, rl = pcall(function() return run(spawn_cmd()) end)
            P.slurm, P.local_core = nil, nil
            J.config.auto_install = false
            local okn, rn = pcall(deploy)
            local nword = select(2, spawn_cmd())
            local nat = spawn_resolves()
            J.config.auto_install = nil
            vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil
            assert(okd, rd)
            assert(okn, rn)
            local tag = ("D15 %s%s: %s with SCRATCH %s there"):format(shell, lang and (" (" .. lang .. ")") or " (C)", SCR,
              set and "set" or "unset")
            chk(tag .. ": two ssh channels, deployed at " .. (set and "$SCRATCH" or "$HOME") .. "/bin",
                #rd.runs == 2 and read_file(at) == read_file(mine) and read_file(at .. ".sha256") == sha_of(mine),
                runs_of(rd) .. " / " .. said(rd))
            chk(tag .. ": the probe's jnv-path is that file, and the record and the spawn's word name it",
                type(resolved) == "table" and resolved.path == at and resolved.host == P.host and resolved.core_path == SCR
                  and rec ~= nil and rec.path == at and word == "'" .. at .. "'",
                show(vim.inspect(resolved), rec and rec.path, word))
            chk(tag .. ": the spawn runs it", okr and rr.code == 0 and rr.stdout == "NEW-BACKEND\n",
                okr and show(rr.code, rr.stdout, rr.stderr) or rr)
            chk(tag .. ": a slurm step with SCRATCH set elsewhere still runs it",
                okl and rl.code == 0 and rl.stdout == "NEW-BACKEND\n", okl and show(rl.code, rl.stdout, rl.stderr) or rl)
            chk(tag .. ": with no probe (auto_install = false) no channel, and the spawn's own sh lands on that file",
                #rn.runs == 0 and inline_word(nword) and nat == at, show(#rn.runs, nword, nat))
          end
        end
      end
    end
    io.write(("  D15 ${SCRATCH:-$HOME} deployed: %.2f s (load %s)\n"):format((uv.hrtime() - t_scr) / 1e9, loadavg()))

    -- a record hit spawns the path the record names, with no channel, even
    -- where the login environment now names another; a record kept before
    -- it named the path spawns the inline form, which runs the file too
    h = base_case("d15-record")
    decoy(h)
    P.core_path, P.local_core = SCR, mine
    r = deploy()
    local rec = record()
    chk("D15 a record: the deploy that made it", #r.runs == 2 and rec ~= nil and rec.path == h .. "/bin/jupynvim-core",
        runs_of(r) .. " / " .. vim.inspect(rec))
    if J._core_resolved then J._core_resolved.fake = nil end   -- a new Neovim: nothing resolved yet
    vim.env.JNV_FAKE_SHELL = env_shell("/bin/sh", { SCRATCH = h .. "/other" })
    r2 = deploy()
    local okr, rr = pcall(function() return run(spawn_cmd()) end)
    chk("D15 a record hit: no ssh channel, and the spawn's word is the path the record names",
        #r2.runs == 0 and select(2, spawn_cmd()) == "'" .. h .. "/bin/jupynvim-core'", runs_of(r2) .. " / "
          .. tostring((select(2, spawn_cmd()))))
    chk("D15 a record hit: the spawn runs that file, not the one $SCRATCH now names there",
        okr and rr.code == 0 and rr.stdout == "NEW-BACKEND\n", okr and show(rr.code, rr.stdout, rr.stderr) or rr)
    vim.env.JNV_FAKE_SHELL = nil
    if rec then J._deploy_record_set("fake", rec.arch, rec.sha, rec.host, rec.core_path) end
    if J._core_resolved then J._core_resolved.fake = nil end
    r2 = deploy()
    local w2 = select(2, spawn_cmd())
    okr, rr = pcall(function() return run(spawn_cmd()) end)
    chk("D15 a record with no path: no ssh channel, and the spawn resolves core_path there itself",
        #r2.runs == 0 and record() ~= nil and record().path == nil and inline_word(w2), runs_of(r2) .. " / " .. tostring(w2))
    chk("D15 a record with no path: that spawn runs the file", okr and rr.code == 0 and rr.stdout == "NEW-BACKEND\n",
        okr and show(rr.code, rr.stdout, rr.stderr) or rr)
    P.local_core = nil

    -- a core_path that does not resolve there, and one that resolves to a
    -- path with a quote, under each login shell: the one probe, its WARN,
    -- nothing written there; the spawn then resolves it itself
    local function all_under(dir)
      local t = {}
      for name in vim.fs.dir(dir, { depth = 20 }) do t[#t + 1] = name end
      table.sort(t)
      return t
    end
    local PRISTINE = { ".local", ".local/bin", ".local/bin/jupynvim-core" }
    for _, shell in ipairs(SHELLS) do
      if vim.fn.executable(shell) == 1 then
        h = base_case("d15-nope")
        P.core_path, P.local_core = "${NOPE:?unset}/x", mine
        vim.env.JNV_FAKE_SHELL = shell
        r = deploy()
        vim.env.JNV_FAKE_SHELL = nil
        chk(("D15 %s: ${NOPE:?unset}/x: one ssh channel, the one notice, a WARN: %s; nothing written there, no record"):format(
            shell, NORESOLVE), #r.runs == 1 and #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == NORESOLVE
            and vim.deep_equal(all_under(h), PRISTINE) and read_file(remote_bin(h)) == "OLD\n" and record() == nil,
            runs_of(r) .. " / " .. said(r) .. " / " .. vim.inspect(all_under(h)))

        -- a ~user/ the remote has no such user for: sh leaves it as written
        h = base_case("d15-nouser")
        P.core_path = "~jnvnosuchuser/bin/jupynvim-core"
        vim.env.JNV_FAKE_SHELL = shell
        r = deploy()
        vim.env.JNV_FAKE_SHELL = nil
        chk(("D15 %s: ~jnvnosuchuser/bin/jupynvim-core: one ssh channel, the one notice, a WARN: %s; nothing written there"
            .. " (no directory named ~jnvnosuchuser), no record"):format(shell, NORESOLVE), #r.runs == 1 and #r.notes == 1
            and r.notes[1].level == WARN and r.notes[1].msg == NORESOLVE and vim.deep_equal(all_under(h), PRISTINE)
            and record() == nil, runs_of(r) .. " / " .. said(r) .. " / " .. vim.inspect(all_under(h)))

        h = base_case("d15-quote-value")
        P.core_path = "$Q/x"
        vim.env.JNV_FAKE_SHELL = env_shell(shell, { Q = "it's" })
        r = deploy()
        local qword = select(2, spawn_cmd())
        local qat = spawn_resolves()
        vim.env.JNV_FAKE_SHELL = nil
        chk(("D15 %s: $Q/x with Q=\"it's\" there: one ssh channel, the one notice, a WARN: %s"):format(shell, BADRESOLVED),
            #r.runs == 1 and #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == BADRESOLVED,
            runs_of(r) .. " / " .. said(r))
        chk(("D15 %s: $Q/x with Q=\"it's\" there: nothing uploaded, no record"):format(shell),
            vim.deep_equal(all_under(h), PRISTINE) and record() == nil, vim.inspect(all_under(h)))
        chk(("D15 %s: $Q/x with Q=\"it's\" there: the spawn resolves it there itself, to it's/x"):format(shell),
            inline_word(qword) and qat == "it's/x", show(qword, qat))
      end
    end
    P.local_core = nil

    -- a ~ that an expansion leaves at the start of the path (${SCRATCH:-~},
    -- as users write it in their shells): sh does no tilde expansion of
    -- what a parameter gives, so the probe's sh expands that ~ as the login
    -- shell would, under each login shell in the C and a UTF-8 locale:
    -- deployed there, the probe's jnv-path that file, the spawn running it
    -- (and, with no probe, the spawn's own sh landing on it), nothing made
    -- under a directory named ~. A ~user an expansion gives is a home only
    -- for a user the remote has; an unknown one, or a value with a byte no
    -- user name has, does not resolve, and nothing of the value ever runs
    local TILDES = { { "${SCRATCH:-~}/bin/jupynvim-core", "bin/jupynvim-core" },
                     { "${SCRATCH:-~/s}/jupynvim-core", "s/jupynvim-core" } }
    local t_tilde = uv.hrtime()
    for _, lang in ipairs({ false, UTF8 or nil }) do
      local in_lang = lang and (" (" .. lang .. ")") or " (C)"
      for _, shell in ipairs(SHELLS) do
        if vim.fn.executable(shell) == 1 then
          for _, f in ipairs(TILDES) do
            h = base_case("d15-tilde")
            local at = h .. "/" .. f[2]
            P.core_path, P.local_core = f[1], mine
            vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = shell, lang or nil
            local okd, rd = pcall(deploy)
            local resolved = vim.deepcopy((J._core_resolved or {}).fake)
            local word = select(2, spawn_cmd())
            local okr, rr = pcall(function() return run(spawn_cmd()) end)
            P.local_core = nil
            J.config.auto_install = false
            local okn, rn = pcall(deploy)
            local nword = select(2, spawn_cmd())
            local nat = spawn_resolves()
            J.config.auto_install = nil
            vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil
            assert(okd, rd)
            assert(okn, rn)
            local tag = ("D15 %s%s: %s with SCRATCH unset there"):format(shell, in_lang, f[1])
            chk(tag .. ": two ssh channels, deployed at $HOME/" .. f[2],
                #rd.runs == 2 and read_file(at) == read_file(mine) and read_file(at .. ".sha256") == sha_of(mine),
                runs_of(rd) .. " / " .. said(rd))
            chk(tag .. ": the probe's jnv-path is that file", type(resolved) == "table" and resolved.path == at,
                vim.inspect(resolved))
            chk(tag .. ": the spawn's word is that file, single-quoted, and runs it",
                word == "'" .. at .. "'" and okr and rr.code == 0 and rr.stdout == "NEW-BACKEND\n",
                show(word, okr and rr.code, okr and rr.stdout, okr and rr.stderr or rr))
            chk(tag .. ": with no probe (auto_install = false) no channel, and the spawn's own sh lands on that file",
                #rn.runs == 0 and inline_word(nword) and nat == at, show(#rn.runs, nword, nat))
            chk(tag .. ": nothing under $HOME/~", not exists(h .. "/~"), vim.inspect(all_under(h)))
          end

          -- a ~user an expansion gives, for a user the remote does not have
          h = base_case("d15-tilde-nouser")
          P.core_path, P.local_core = "${SCRATCH:-~nosuchuser9}/x", mine
          vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = shell, lang or nil
          local r3 = deploy()
          vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil
          chk(("D15 %s%s: ${SCRATCH:-~nosuchuser9}/x with SCRATCH unset there: one ssh channel, the one notice, a WARN:"
              .. " %s; nothing written there, no record"):format(shell, in_lang, NORESOLVE),
              #r3.runs == 1 and #r3.notes == 1 and r3.notes[1].level == WARN and r3.notes[1].msg == NORESOLVE
              and vim.deep_equal(all_under(h), PRISTINE) and record() == nil,
              runs_of(r3) .. " / " .. said(r3) .. " / " .. vim.inspect(all_under(h)))

          -- a value whose ~ is followed by what no user name has: none of
          -- it runs, in the probe or in the spawn's own sh
          h = base_case("d15-tilde-marker")
          P.core_path = "${SCRATCH}/x"
          vim.env.JNV_FAKE_SHELL = env_shell(shell, { SCRATCH = "~;touch jnvmarker9" })
          vim.env.JNV_FAKE_LANG = lang or nil
          local okm, rm = pcall(deploy)
          local mmark = exists(h .. "/jnvmarker9")
          local mall = all_under(h)
          local mrec = record()
          P.local_core = nil
          J.config.auto_install = false
          local okm2, rm2 = pcall(deploy)
          local mword = select(2, spawn_cmd())
          local mat = spawn_resolves()
          J.config.auto_install = nil
          vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil
          assert(okm, rm)
          assert(okm2, rm2)
          chk(("D15 %s%s: ${SCRATCH}/x with SCRATCH='~;touch jnvmarker9' there: no marker, one ssh channel, the one"
              .. " notice, a WARN: %s; nothing written there, no record"):format(shell, in_lang, NORESOLVE),
              not mmark and #rm.runs == 1 and #rm.notes == 1 and rm.notes[1].level == WARN and rm.notes[1].msg == NORESOLVE
              and vim.deep_equal(mall, PRISTINE) and mrec == nil,
              runs_of(rm) .. " / " .. said(rm) .. " / " .. vim.inspect(mall))
          chk(("D15 %s%s: ${SCRATCH}/x with SCRATCH='~;touch jnvmarker9' there, no probe: the spawn's own sh resolves"
              .. " no path and makes no marker"):format(shell, in_lang),
              #rm2.runs == 0 and inline_word(mword) and mat == nil and not exists(h .. "/jnvmarker9"),
              show(#rm2.runs, mword, mat, vim.inspect(all_under(h))))
        end
      end
    end
    P.local_core = nil
    io.write(("  D15 the ~ an expansion leaves: %.2f s (load %s)\n"):format((uv.hrtime() - t_tilde) / 1e9, loadavg()))

    -- Neovim's own 'shell' is not the remote's: with 'shell' fish (where
    -- shellescape() doubles every backslash) and tcsh (where it escapes !
    -- and a newline), the spawn behind a setup_cmd (bash -lc <word>) with
    -- no probe in this Neovim (auto_install = false, a backend placed by
    -- hand) lands where the login shell's own expansion of core_path does:
    -- its whole remote command, run through the fake remote with its
    -- exec "$c" replaced by printf "%s\n" "$c"
    local SHELL0 = vim.o.shell
    local function command_resolves(shell_opt)
      vim.o.shell = shell_opt
      local okc, cmd = pcall(J._build_ssh_cmd, vim.tbl_extend("force", {}, P, { label = "fake" }))
      vim.o.shell = SHELL0
      if not okc then return nil, tostring(cmd) end
      local line, n = (cmd[#cmd] or ""):gsub('exec "%$c"', 'printf "%%s\\n" "$c"')
      if n ~= 1 then return nil, tostring(cmd[#cmd]) end
      local rr = run({ "ssh", "-T", P.host, line })
      return rr.code == 0 and (rr.stdout or ""):gsub("\n$", "") or nil, show(line, rr.code, rr.stdout, rr.stderr)
    end
    local okv, verr = pcall(function()
      for _, shell_opt in ipairs({ "/nonexistent/fish", "/nonexistent/tcsh" }) do
        for _, c in ipairs({
          { "~/.local/bin/jupynvim-core", function(hh) return hh .. "/.local/bin/jupynvim-core" end },
          { "$HOME/.local/bin/jupynvim-core", function(hh) return hh .. "/.local/bin/jupynvim-core" end },
          { "/x/my dir/bin/jupynvim-core", function() return "/x/my dir/bin/jupynvim-core" end },
          { "${SCRATCH:-~}/bin/jupynvim-core", function(hh) return hh .. "/bin/jupynvim-core" end },
        }) do
          h = base_case("d15-shell")
          P.core_path, P.setup_cmd = c[1], "true"
          J.config.auto_install = false
          local okd, rd = pcall(deploy)
          J.config.auto_install = nil
          local got, how = command_resolves(shell_opt)
          P.setup_cmd = nil
          assert(okd, rd)
          chk(("D15 'shell' %s: %s behind setup_cmd = \"true\", no probe: no ssh channel, and the spawn lands on %s"):format(
              shell_opt, c[1], c[2](h)), #rd.runs == 0 and got == c[2](h), runs_of(rd) .. " / " .. tostring(how))
        end
      end
    end)
    vim.o.shell = SHELL0
    P.setup_cmd = nil
    J.config.auto_install = nil
    assert(okv, verr)
    chk("D15 'shell' is restored", vim.o.shell == SHELL0, vim.o.shell)
  end)
  P.core_path, P.local_core, P.setup_cmd, P.slurm = CORE0, nil, nil, nil
  J.config.auto_install = nil
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  vim.env.JNV_FAKE_WORK, vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_LANG = nil, nil, nil
  assert(ok, err)
  for _, s in ipairs({ "a'b", "a\\b", "a!b", "a\nb", "a`b", "a;b", "a|b", "a&b", "a*b", "a(b)", "a{b}",
                       "a<b", "a>b", "a\tb", "", ("x"):rep(4097) }) do
    chk(("D15 the remote argument check refuses %q"):format(s:sub(1, 12)), J._remote_arg_ok(s) == false)
  end
  for _, s in ipairs({ "-", "~/.local/bin/jupynvim-core", "$HOME/x", "a b", 'valid-before="20270101"',
                       "AAAA+/=", "u@h:p,q", ("x"):rep(4096) }) do
    chk(("D15 the remote argument check takes %q"):format(s:sub(1, 30)), J._remote_arg_ok(s) == true)
  end
  chk("D15 the remote argument check refuses what is not a string", J._remote_arg_ok(nil) == false
      and J._remote_arg_ok(5) == false)
  -- core_path's argument to the remote's sh: one single-quoted word, so no
  -- quote, backslash, backtick, ! (csh's history), newline or tab, and no
  -- character the remote sh's eval would run rather than expand (& ; | < >
  -- ( )). A leading ~ only as ~, ~/ or ~user/. A $ must name a variable:
  -- $NAME, ${NAME}, ${#NAME} or ${NAME<op>word} with a POSIX operator and a
  -- word of the same characters (nested parameters, balanced braces); any
  -- other ($#, $1, $$, $_, ${1}, ${#}, ${x*}, an unclosed ${) is refused.
  -- Every plain $NAME goes as ${NAME}, so no sh reads a letter after it
  -- into the name.
  local function arg_of(s)
    if type(J._core_path_arg) ~= "function" then return nil, "no _core_path_arg" end
    return J._core_path_arg(s)
  end
  local CHARWHY, DOLLARWHY = "core_path has a character the remote shell cannot take", "core_path has a $ that names no variable"
  for _, s in ipairs({ "a'b", 'a"b', "a\\b", "a!b", "a\nb", "a`b", "a;b", "a|b", "a&b", "a$(b)",
                       "a<b", "a>b", "a(b", "a)b", "a\tb", "", ("x"):rep(4097), 'é"b', "é\\b", "日`b", "é\nb",
                       "~$X/x", "~{a}/x", "~a b/x", "~a:b/x", "~a b", "~a:b" }) do
    local w, why = arg_of(s)
    chk(("D15 core_path's argument refuses %q: a character the remote shell cannot take"):format(s:sub(1, 12)),
        w == nil and why == CHARWHY, show(w, why))
  end
  -- ~user with no slash names a home directory, never a backend's file
  local HOMEWHY = "core_path names a home directory, not a file"
  for _, s in ipairs({ "~bob", "~u", "~josé", "~a.b-c_d", "~1" }) do
    local w, why = arg_of(s)
    chk(("D15 core_path's argument refuses %q: it names a home directory, not a file"):format(s),
        w == nil and why == HOMEWHY, show(w, why))
  end
  for _, s in ipairs({ "$é/x", "$1é/x", "$$é/x", "${WORKé}/x",
                       "$#/x", "$*/x", "$?/x", "$%/x", "$^/x", "$[/x", "$1/x", "$$/x", "$/x",
                       "${x*}/x", "${x[1]}/x", "${}/x", "${1}/x", "${#}/x", "${##}/x", "${#x:-y}/x", "${#_}/x",
                       "${x:}/x", "${x/a/b}/x", "${x:1}/x", "${A:-$1}/x", "${A:-${B}/x", "${A:-{x}/y", "${A:-b",
                       "~/x/$", "/x/$", "${WORK", "${A", "$WORK}x/${", "~/a$-b/x", "~/a$@b/x",
                       "$_/x", "${_}/x", "$_", "~/a$_/x", "$_é/x", "${_:-x}/y" }) do
    local w, why = arg_of(s)
    chk(("D15 core_path's argument refuses %q: a $ that names no variable"):format(s:sub(1, 14)),
        w == nil and why == DOLLARWHY, show(w, why))
  end
  for p, w in pairs({ ["~/.local/bin/jupynvim-core"] = "'~/.local/bin/jupynvim-core'",
                      ["~/my bin/x"] = "'~/my bin/x'", ["$WORK/bin/x"] = "'${WORK}/bin/x'",
                      ["${HOME}/x"] = "'${HOME}/x'", ["~u/bin/x"] = "'~u/bin/x'", ["/opt/x"] = "'/opt/x'",
                      ["~/outils/données/jupynvim-core"] = "'~/outils/données/jupynvim-core'",
                      ["~/工具/jupynvim-core"] = "'~/工具/jupynvim-core'",
                      ["/srv/équipe/bin/jupynvim-core"] = "'/srv/équipe/bin/jupynvim-core'",
                      ["$WORK/日本/x"] = "'${WORK}/日本/x'", ["$WORKé/x"] = "'${WORK}é/x'",
                      ["$WORK_données/x"] = "'${WORK_donn}ées/x'", ["${WORK}é/x"] = "'${WORK}é/x'",
                      ["~josé/bin/x"] = "'~josé/bin/x'",
                      ["~/tools/c#/jupynvim-core"] = "'~/tools/c#/jupynvim-core'",
                      ["~/p%q/x"] = "'~/p%q/x'", ["~/x*y/x"] = "'~/x*y/x'",
                      ["$WORK/a^b?[1]/x"] = "'${WORK}/a^b?[1]/x'", ["$WORK[1]/x"] = "'${WORK}[1]/x'",
                      ["$WORK:h/x"] = "'${WORK}:h/x'", ["${WORK}[1]/x"] = "'${WORK}[1]/x'",
                      ["$WORK"] = "'${WORK}'", ["$A$B[1]/x"] = "'${A}${B}[1]/x'", ["${A}${B}/x"] = "'${A}${B}/x'",
                      ["${WORK}x/y"] = "'${WORK}x/y'", ["${WORK}"] = "'${WORK}'", ["${W}_1/x"] = "'${W}_1/x'",
                      ["$_x/y"] = "'${_x}/y'", ["${_x}/y"] = "'${_x}/y'", ["$__/x"] = "'${__}/x'",
                      ["~/c#1 [x]*?%^/jupynvim-core"] = "'~/c#1 [x]*?%^/jupynvim-core'",
                      ["~"] = "'~'", ["/a}b{c/x"] = "'/a}b{c/x'", ["$WORK}x"] = "'${WORK}}x'",
                      ["${SCRATCH:-$HOME}/bin/jupynvim-core"] = "'${SCRATCH:-${HOME}}/bin/jupynvim-core'",
                      ["${A:-${B}/x}/jupynvim-core"] = "'${A:-${B}/x}/jupynvim-core'",
                      ["${x:-y}/x"] = "'${x:-y}/x'", ["${#x}/x"] = "'${#x}/x'",
                      ["${x#y}/x"] = "'${x#y}/x'", ["${x%y}/x"] = "'${x%y}/x'",
                      ["${x##*/}/x"] = "'${x##*/}/x'", ["${x%%/*}/x"] = "'${x%%/*}/x'",
                      ["${x-y}/x"] = "'${x-y}/x'", ["${x:=y}/x"] = "'${x:=y}/x'", ["${x=y}/x"] = "'${x=y}/x'",
                      ["${x:?unset}/x"] = "'${x:?unset}/x'", ["${x?y}/x"] = "'${x?y}/x'",
                      ["${x:+y}/x"] = "'${x:+y}/x'", ["${x+y}/x"] = "'${x+y}/x'", ["${x:-}/y"] = "'${x:-}/y'",
                      ["${A:-{x}}/y"] = "'${A:-{x}}/y'", ["${A:-$Bé}/x"] = "'${A:-${B}é}/x'",
                      ["~/${A:-x}/y"] = "'~/${A:-x}/y'", ["~u/$A/x"] = "'~u/${A}/x'",
                      ["${A:-${B:-${C}}}/x"] = "'${A:-${B:-${C}}}/x'" }) do
    chk(("D15 core_path's argument for %s"):format(p), arg_of(p) == w, show(arg_of(p)))
  end
  local deep = ("${A:-"):rep(500) .. "x" .. ("}"):rep(500) .. "/y"
  chk("D15 core_path's argument takes 500 nested parameters", arg_of(deep) == "'" .. deep .. "'",
      tostring(arg_of(deep)):sub(1, 40))
  chk("D15 the probe command takes a non-ASCII directory", J._probe_cmd("~/données 日本/x") ~= nil)
  chk("D15 the probe command is refused for a quote", J._probe_cmd("~/it's/x") == nil)
  chk("D15 and says the remote shell cannot take that character",
      select(2, J._probe_cmd("~/it's/x")) == CHARWHY, show(J._probe_cmd("~/it's/x")))
  chk("D15 a $ that names no variable: the probe command is refused, saying so",
      J._probe_cmd("$1/x") == nil and select(2, J._probe_cmd("$1/x")) == DOLLARWHY, show(J._probe_cmd("$1/x")))
  local want_tail = "' jnv-probe '${SCRATCH:-${HOME}}/x'"
  chk("D15 the probe command takes ${SCRATCH:-$HOME}/x and hands it to the remote's sh single-quoted",
      (J._probe_cmd("${SCRATCH:-$HOME}/x") or ""):sub(-#want_tail) == want_tail, show(J._probe_cmd("${SCRATCH:-$HOME}/x")))
  chk("D15 the probe command is refused for a double quote", J._probe_cmd('~/a"b/x') == nil)
  -- the path the probe found: used only as one single-quoted word, so not
  -- empty and with no quote, backslash, !, backtick or control byte
  local function lit_ok(s)
    if type(J._remote_literal_ok) ~= "function" then return "no _remote_literal_ok" end
    return J._remote_literal_ok(s)
  end
  for _, s in ipairs({ "", "it's/x", 'a"b', "a\\b", "a!b", "a`b", "a\nb", "a\tb", "a\1b", "a\31b",
                       ("x"):rep(4097) }) do
    chk(("D15 a resolved path is refused: %q"):format(s:sub(1, 12)), lit_ok(s) == false, tostring(lit_ok(s)))
  end
  chk("D15 a resolved path that is not a string is refused", lit_ok(nil) == false and lit_ok(5) == false)
  for _, s in ipairs({ "/home/u/.local/bin/jupynvim-core", "/w/données 日本/x", "/a;b|c&d<e>f(g)h*?[]{}$x#%^~=+@,:/x",
                       "relative/x", ("x"):rep(4096) }) do
    chk(("D15 a resolved path is taken: %q"):format(s:sub(1, 30)), lit_ok(s) == true, tostring(lit_ok(s)))
  end
  -- the upload writes the path the probe found, single-quoted, and nothing
  -- else: no resolving there, and a path it cannot take is refused
  local dc, dwhy = J._deploy_cmd("/r/my bin/jupynvim-core", { sha = GOOD_SHA, source = "local" }, PLUG)
  chk("D15 the upload's command hands DEPLOY_SH the resolved path, single-quoted",
      type(dc) == "string" and dc:find("' jnv-deploy '/r/my bin/jupynvim-core' '" .. GOOD_SHA .. "' ", 1, true) ~= nil,
      show(dc and dc:sub(-120), dwhy))
  dc, dwhy = J._deploy_cmd("/r/it's/jupynvim-core", { sha = GOOD_SHA, source = "local" }, PLUG)
  chk("D15 the upload's command is refused for a resolved path with a quote",
      dc == nil and dwhy == "core_path resolves to a path the remote shell cannot take", show(dc, dwhy))
end)

-- ── D16 your own build only by opt-in ───────────────────────────────────
case("D16 your own build goes up only by opt-in", function()
  local ok, err = pcall(function()
    -- dev_core = true: the cross build of this checkout, unsigned
    local h = base_case("d16-dev")
    P.dev_core = true
    cross_calls = 0
    local art_dir = PLUG .. "/core/target/" .. TRIPLE .. "/release"
    ---@diagnostic disable-next-line: duplicate-set-field
    J._cross_build_cmd = function()
      cross_calls = cross_calls + 1
      return { "/bin/sh", "-c", 'mkdir -p "$1" && printf dev > "$1/jupynvim-core"', "sh", art_dir }
    end
    local r = deploy()
    chk("D16 dev_core: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D16 dev_core: the cross build ran once", cross_calls == 1, cross_calls)
    chk("D16 dev_core: the remote holds your build", read_file(remote_bin(h)) == "dev")
    chk("D16 dev_core: it went up unsigned", r.answer == "jnv-deploy ok unsigned", r.answer)
    chk("D16 dev_core: the notice names dev_core",
        note(r, INFO, "jupynvim: your backend build updated on fake (dev_core)"), said(r))
    chk("D16 dev_core: no release download", #r.curls == 0, vim.inspect(r.curls))
    -- dev_core = true, and the cross build fails with no build left: one
    -- notice of one line that says what to do, the rest in the log
    h = base_case("d16-dev-none")
    cross_fails()
    vim.fn.delete(PLUG .. "/core/target", "rf")
    cross_calls = 0
    r = deploy()
    chk("D16 dev_core, no build: the cross build was tried", cross_calls == 1, cross_calls)
    chk("D16 dev_core, no build: the WARN says to run :JupynvimCrossBuild",
        note(r, WARN, "jupynvim: fake: no cross build for dev_core; run :JupynvimCrossBuild"), said(r))
    local multi = {}
    for _, n in ipairs(r.notes) do
      if n.msg:find("\n") then multi[#multi + 1] = n.msg end
    end
    chk("D16 dev_core, no build: every notice is one line", #multi == 0, table.concat(multi, " / "))
    chk("D16 dev_core, no build: one WARN in all, so nothing stacks", #vim.tbl_filter(function(n)
      return n.level == WARN end, r.notes) == 1, said(r))
    local logged = read_file(Log.path()) or ""
    chk("D16 dev_core, no build: the log has the path and the one-time setup",
        logged:find("dev_core = true, but there is no linux build at " .. PLUG .. "/core/target/" .. TRIPLE
          .. "/release/jupynvim-core: run :JupynvimCrossBuild (one-time setup: brew install zig;", 1, true) ~= nil
        and logged:find("cross build of " .. TRIPLE .. " failed (exit 1); one-time setup", 1, true) ~= nil)
    chk("D16 dev_core, no build: nothing went up", #r.runs == 1 and read_file(remote_bin(h)) == "OLD\n", runs_of(r))

    -- dev_core = true on a machine with no Rust toolchain: the cross build
    -- cannot even start (vim.system raises for a program that is not
    -- there). That is a failed build: the same one WARN, and the log names
    -- the program that could not start and the one-time setup.
    local NOCARGO = tmp .. "/no-such-dir/cargo"
    ---@diagnostic disable-next-line: duplicate-set-field
    J._cross_build_cmd = function()
      cross_calls = cross_calls + 1
      return { NOCARGO, "zigbuild", "--release", "--target", TRIPLE }
    end
    h = base_case("d16-dev-nocargo")
    vim.fn.delete(PLUG .. "/core/target", "rf")
    cross_calls = 0
    local log0 = #(read_file(Log.path()) or "")
    r = deploy()
    local gained = (read_file(Log.path()) or ""):sub(log0 + 1)
    chk("D16 dev_core, cargo cannot start: the cross build was asked for", cross_calls == 1, cross_calls)
    chk("D16 dev_core, cargo cannot start: the WARN says to run :JupynvimCrossBuild",
        note(r, WARN, "jupynvim: fake: no cross build for dev_core; run :JupynvimCrossBuild"), said(r))
    chk("D16 dev_core, cargo cannot start: one WARN in all", #vim.tbl_filter(function(n)
      return n.level == WARN end, r.notes) == 1, said(r))
    chk("D16 dev_core, cargo cannot start: the log names the program and the one-time setup",
        gained:find(("cross build of %s could not start %s ("):format(TRIPLE, NOCARGO), 1, true) ~= nil
          and gained:find("one-time setup: install Rust (rustup), then brew install zig; cargo install cargo-zigbuild;",
            1, true) ~= nil, gained:sub(-600))
    chk("D16 dev_core, cargo cannot start: nothing went up", #r.runs == 1 and read_file(remote_bin(h)) == "OLD\n",
        runs_of(r))
    -- the same with an older build there: that one goes up, as after any
    -- failed build, and the WARN says so
    h = base_case("d16-dev-nocargo-old")
    local older = PLUG .. "/core/target/" .. TRIPLE .. "/release/jupynvim-core"
    write_file(older, "older build\n")
    uv.fs_utime(older, 1000, 1000)
    cross_calls = 0
    r = deploy()
    chk("D16 dev_core, cargo cannot start, an older build: the WARN says the older build goes up",
        note(r, WARN, "jupynvim: cross-build failed, the older build goes up; see the log"), said(r))
    chk("D16 dev_core, cargo cannot start, an older build: it went up", read_file(remote_bin(h)) == "older build\n"
      and r.answer == "jnv-deploy ok unsigned", tostring(r.answer))
    P.dev_core = nil
    cross_fails()
    vim.fn.delete(PLUG .. "/core/target", "rf")

    -- local_core = <file>: that file, unsigned
    h = base_case("d16-local")
    local mine = tmp .. "/mine/jupynvim-core"
    write_file(mine, "mine\n")
    P.local_core = mine
    cross_calls = 0
    r = deploy()
    chk("D16 local_core: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D16 local_core: the remote holds that file", read_file(remote_bin(h)) == "mine\n")
    chk("D16 local_core: it went up unsigned", r.answer == "jnv-deploy ok unsigned", r.answer)
    chk("D16 local_core: the notice names local_core",
        note(r, INFO, "jupynvim: your backend build updated on fake (local_core)"), said(r))
    chk("D16 local_core: no release download and no cross build", #r.curls == 0 and cross_calls == 0,
        show(#r.curls, cross_calls))
    -- local_core naming no file
    h = base_case("d16-local-missing")
    P.local_core = tmp .. "/nothing/jupynvim-core"
    r = deploy()
    chk("D16 local_core at no file: the WARN says so",
        note(r, WARN, "jupynvim: fake: local_core points at no file"), said(r))
    chk("D16 local_core at no file: nothing went up, and no channel was spent on a probe",
        #r.runs == 0 and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
    P.local_core = nil

    -- no opt-in, and the release publishes nothing for this triple
    h = base_case("d16-none")
    set_base(NONE)
    cross_calls = 0
    r = deploy()
    chk("D16 not published: the WARN says dev_core uploads yours",
        note(r, WARN, ("jupynvim: fake: no signed v%s backend for %s; dev_core uploads yours"):format(VERSION, HERE_ARCH)),
        said(r))
    chk("D16 not published: no cross build ran", cross_calls == 0, cross_calls)
    chk("D16 not published: no upload", #r.runs == 1 and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
    chk("D16 not published: no deploy record", record() == nil)
    local logged = read_file(Log.path()) or ""
    chk("D16 not published: the log says how to upload a build of your own",
        logged:find("set dev_core = true in remote.fake to upload a build of your own", 1, true) ~= nil)
  end)
  P.dev_core, P.local_core = nil, nil
  cross_fails()
  assert(ok, err)
end)

-- ── D17 this machine without ssh-keygen ─────────────────────────────────
case("D17 no ssh-keygen here: refused before download", function()
  local LOCAL = link_dir("here-no-keygen", { "sh", "curl", "shasum", "sha256sum", "perl", "cp", "mkdir", "chmod" })
  local ok, err = pcall(function()
    local h = base_case("d17")
    vim.env.PATH = FAKEBIN .. ":" .. LOCAL
    sig_reset()
    local r = deploy()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    chk("D17 the ERROR says the backend cannot be checked: ssh-keygen missing",
        note(r, ERROR, "jupynvim: fake: backend not checked: ssh-keygen missing"), said(r))
    chk("D17 nothing was downloaded", #r.curls == 0 and #cache_files() == 0, vim.inspect(r.curls))
    chk("D17 nothing went up, and no channel was spent on a probe", #r.runs == 0 and read_file(remote_bin(h)) == "OLD\n",
        runs_of(r))
    chk("D17 no deploy record", record() == nil)

    -- the release already cached: refused before the upload, and the cache
    -- (nothing wrong with it) is kept for when ssh-keygen is back
    h = base_case("d17-cached")
    local r0 = deploy()
    chk("D17 setup: a good deploy fills the cache", #r0.runs == 2 and same_file(CACHED, GOOD_BIN), runs_of(r0))
    clear_record()
    h = new_home("d17-cached")
    vim.env.PATH = FAKEBIN .. ":" .. LOCAL
    sig_reset()
    r = deploy()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    chk("D17 cached: the ERROR says it cannot be checked",
        note(r, ERROR, "jupynvim: fake: backend not checked: ssh-keygen missing"), said(r))
    chk("D17 cached: nothing went up", #r.runs == 1 and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
    chk("D17 cached: nothing was downloaded, and the cache is kept",
        #r.curls == 0 and same_file(CACHED, GOOD_BIN) and exists(CACHED .. ".sig"), vim.inspect(r.curls))
    chk("D17 cached: the private copy it could not check is removed", private_ok(r, 1), privates(r))
  end)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  sig_reset()
  assert(ok, err)
end)

-- ── D18 the other refusals here, each with its notice ───────────────────
-- A release base the installer must not use, a download that fails, a
-- signature that cannot be downloaded, a plugin with no release key and an
-- ssh-keygen too old to check: nothing goes up, the remote keeps OLD. What
-- does not hang on the remote's arch is found before the probe, so those
-- spend no channel; a failed download is not tried again by a connect
-- within 60 s that was not asked for, spends no probe then (it fails for
-- any arch), and its notice then names :JupynvimConnect, which tries it at
-- once (D44).
local BIGSIG = bad_release("bigsig", function(bin) write_file(bin .. ".sig", ("x"):rep(70000)) end)
local DLFAIL = "jupynvim: fake: backend download failed; set dev_core or local_core"
local DLFAIL_AGAIN = "jupynvim: fake: backend download failed; :JupynvimConnect retries"
case("D18 the other refusals here", function()
  local KEYS = PLUG .. "/keys/allowed_signers"
  local keys_text = read_file(KEYS)
  local ok, err = pcall(function()
    local function refused(id, what, setup, level, text, opts)
      opts = opts or {}
      local h = base_case(id)
      setup()
      local r = deploy()
      vim.env.PATH = FAKEBIN .. ":" .. PATH0
      write_file(KEYS, keys_text)
      sig_reset()
      chk(id .. " " .. what .. ": the notice says so", note(r, level, text), said(r))
      local runs = opts.runs or 0
      chk(id .. " " .. what .. (": %d ssh channel(s), the remote keeps OLD"):format(runs),
          #r.runs == runs and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
      chk(id .. " " .. what .. ": no deploy record, nothing in the cache", record() == nil and #cache_files() == 0,
          vim.inspect(cache_files()))
      chk(id .. " " .. what .. ": downloads " .. (opts.curls or 0), #r.curls == (opts.curls or 0), vim.inspect(r.curls))
      return r
    end
    refused("D18a", "a plain http release base", function()
      vim.env.JUPYNVIM_RELEASE_BASE = "http://example.invalid/releases"
    end, ERROR, "jupynvim: JUPYNVIM_RELEASE_BASE must start with https:// or file:// (it is http://example.invalid/releases); nothing was downloaded")
    refused("D18b", "a download that fails", function()
      vim.env.JUPYNVIM_RELEASE_BASE = "https://127.0.0.1:1/releases"
    end, WARN, DLFAIL, { curls = 1, runs = 1 })
    -- the same download within 60 s, not asked for: not tried again, no
    -- probe, and the WARN names :JupynvimConnect
    local r = refused("D18b", "the download that failed, again", function()
      vim.env.JUPYNVIM_RELEASE_BASE = "https://127.0.0.1:1/releases"
    end, WARN, DLFAIL_AGAIN, { curls = 0, runs = 0 })
    local logged = read_file(Log.path()) or ""
    chk("D18b the log says it failed earlier, how to upload a build of your own and when it is tried again",
        logged:find("it failed earlier in this Neovim; set dev_core = true or local_core = <path> in remote.fake"
          .. " to upload a build of your own; a connect 60 s after the failure tries it again, :JupynvimConnect at once",
          1, true) ~= nil)
    chk("D18b the WARN came with no network", #r.curls == 0, vim.inspect(r.curls))
    refused("D18c", "a signature that cannot be downloaded", function()
      set_base(BIGSIG)
    end, ERROR, ("jupynvim: fake: v%s backend refused: signature not downloaded"):format(VERSION), { curls = 2, runs = 1 })
    refused("D18d", "a plugin with no release key", function()
      write_file(KEYS, "# no key\n")
    end, ERROR, "jupynvim: fake: backend not checked: no release key")
    refused("D18e", "an ssh-keygen here too old to check", function()
      vim.env.PATH = FAKEBIN .. ":" .. OLD_KEYGEN .. ":" .. PATH0
    end, ERROR, "jupynvim: fake: backend not checked: ssh-keygen too old")
    -- the key file: none at all is no release key, like one with no key
    -- line; a file with a key line it cannot use is not
    refused("D18f", "a plugin with no keys/allowed_signers", function()
      os.remove(KEYS)
    end, ERROR, "jupynvim: fake: backend not checked: no release key")
    refused("D18g", "a key file with a line it cannot use", function()
      write_file(KEYS, "jupynvim-release ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 jnv-test\n")
    end, ERROR, "jupynvim: fake: backend not checked: release key file unusable")
    local logged = read_file(Log.path()) or ""
    chk("D18g the log has the line and why",
        logged:find("keys/allowed_signers line 1: ", 1, true) ~= nil, logged:sub(-400))
    -- the log of a refusal no ssh-keygen here can check says how a remote
    -- still gets a backend
    chk("D18e the log says dev_core or local_core still deploy",
        logged:find("cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: ssh-keygen: "
            .. "unknown option -- Y; set dev_core = true or local_core = <path> in remote.fake to upload a build of your own",
            1, true) ~= nil, logged:sub(-800))
  end)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  write_file(KEYS, keys_text)
  sig_reset()
  assert(ok, err)
end)

-- ── D19 what the remote's ssh-keygen says ───────────────────────────────
-- OpenSSH 8.1 to 8.6 print "bad options: unknown key option" on stderr for
-- a key line with an option (a retired key's valid-before) and still
-- verify: the remote takes the Good line on stdout. An ssh-keygen that
-- exits 0 without the Good line is refused, and a refusal's reason is cut
-- by characters, not bytes. The reason is the last line ssh-keygen wrote on
-- stderr, else on stdout (where it says "Could not verify signature." for
-- a key the allowed lines do not list), else its exit code.
case("D19 the remote's ssh-keygen: a warning, no Good line, a long reason", function()
  local KEYS = PLUG .. "/keys/allowed_signers"
  local keys_text = read_file(KEYS)
  local other_pub = assert((read_file(OTHER .. ".pub") or ""):match("^ssh%-ed25519 (%S+)"))
  local ok, err = pcall(function()
    -- a retired key with valid-before, as a key rotation leaves it
    write_file(KEYS, keys_text .. 'jupynvim-release valid-before="20200101" ssh-ed25519 ' .. other_pub .. " retired\n")
    sig_reset()
    local WARNS = stub_dir("keygen-warns", { ["ssh-keygen"] = table.concat({
      "#!/bin/sh",
      'echo "x:1: bad options: unknown key option" >&2',
      "exec " .. vim.fn.shellescape(KEYGEN) .. ' "$@"', "" }, "\n") })
    local h = base_case("d19-warns")
    vim.env.JNV_FAKE_PATH = WARNS .. ":/usr/bin:/bin"
    vim.env.JNV_FAKE_WORK = nil
    local okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    assert(okd, r)
    chk("D19 a key-option warning: two ssh channels", #r.runs == 2, runs_of(r))
    chk("D19 a key-option warning: ok, signature checked there", r.answer == "jnv-deploy ok signature", r.answer)
    chk("D19 a key-option warning: the remote holds the served bytes", same_file(remote_bin(h), GOOD_BIN))
    chk("D19 a key-option warning: the notice says its signature was checked",
        note(r, INFO, ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)), said(r))
    chk("D19 a key-option warning: nothing left beside it", #up_left(h .. "/.local/bin") == 0,
        vim.inspect(up_left(h .. "/.local/bin")))

    -- passes the self-test, then exits 0 on the release verify, saying nothing
    local SILENT = stub_dir("keygen-silent", { ["ssh-keygen"] = table.concat({
      "#!/bin/sh",
      'case "$*" in *jupynvim-selftest*) exec ' .. vim.fn.shellescape(KEYGEN) .. ' "$@" ;; esac',
      "exit 0", "" }, "\n") })
    h = base_case("d19-silent")
    vim.env.JNV_FAKE_PATH = SILENT .. ":/usr/bin:/bin"
    okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    assert(okd, r)
    chk("D19 no Good line: the remote refused", r.answer == "jnv-deploy fail signature: ssh-keygen gave no Good line",
        r.answer)
    chk("D19 no Good line: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D19 no Good line: nothing left beside it", #up_left(h .. "/.local/bin") == 0,
        vim.inspect(up_left(h .. "/.local/bin")))
    chk("D19 no Good line: no deploy record", record() == nil, vim.inspect(record()))
    chk("D19 no Good line: the ERROR says the remote refused it",
        note(r, ERROR, "jupynvim: fake refused the backend: signature: ssh-keygen gave no Good"), said(r))

    -- refuses with a reason whose 40th character is not ASCII: the notice
    -- keeps whole characters
    local why = "Could not verify signature: " .. ("\195\169"):rep(10)
    local REFUSES = stub_dir("keygen-refuses", { ["ssh-keygen"] = table.concat({
      "#!/bin/sh",
      'case "$*" in *jupynvim-selftest*) exec ' .. vim.fn.shellescape(KEYGEN) .. ' "$@" ;; esac',
      "echo '" .. why .. "' >&2", "exit 255", "" }, "\n") })
    h = base_case("d19-reason")
    vim.env.JNV_FAKE_PATH = REFUSES .. ":/usr/bin:/bin"
    okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    assert(okd, r)
    chk("D19 a refusal: the remote gives ssh-keygen's last line", r.answer == "jnv-deploy fail signature: " .. why, r.answer)
    local msg = note(r, ERROR, "jupynvim: fake refused the backend: ") or ""
    local reason = "signature: " .. why
    chk("D19 a refusal: the notice has its first 40 characters", msg == "jupynvim: fake refused the backend: "
        .. vim.fn.strcharpart(reason, 0, 40), msg)
    chk("D19 a refusal: the notice is whole UTF-8", utf8_whole(msg), msg)
    chk("D19 a refusal: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")

    -- refuses with its reason on stdout and nothing on stderr, as
    -- ssh-keygen does for a key the allowed lines do not list: the answer
    -- gives stdout's last line
    local STDOUT_ONLY = stub_dir("keygen-refuses-stdout", { ["ssh-keygen"] = table.concat({
      "#!/bin/sh",
      'case "$*" in *jupynvim-selftest*) exec ' .. vim.fn.shellescape(KEYGEN) .. ' "$@" ;; esac',
      "echo 'Could not verify signature.'", "exit 255", "" }, "\n") })
    h = base_case("d19-stdout")
    vim.env.JNV_FAKE_PATH = STDOUT_ONLY .. ":/usr/bin:/bin"
    okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    assert(okd, r)
    chk("D19 a refusal on stdout only: the remote gives stdout's last line",
        r.answer == "jnv-deploy fail signature: Could not verify signature.", r.answer)
    chk("D19 a refusal on stdout only: the ERROR names it",
        note(r, ERROR, "jupynvim: fake refused the backend: signature: Could not verify signature.") ~= nil, said(r))
    chk("D19 a refusal on stdout only: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D19 a refusal on stdout only: nothing left beside it", #up_left(h .. "/.local/bin") == 0,
        vim.inspect(up_left(h .. "/.local/bin")))

    -- refuses saying nothing at all: the answer still has a reason, its
    -- exit code
    local MUTE = stub_dir("keygen-refuses-mute", { ["ssh-keygen"] = table.concat({
      "#!/bin/sh",
      'case "$*" in *jupynvim-selftest*) exec ' .. vim.fn.shellescape(KEYGEN) .. ' "$@" ;; esac',
      "exit 255", "" }, "\n") })
    h = base_case("d19-mute")
    vim.env.JNV_FAKE_PATH = MUTE .. ":/usr/bin:/bin"
    okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    assert(okd, r)
    chk("D19 a refusal with no word: the remote gives the exit code",
        r.answer == "jnv-deploy fail signature: ssh-keygen exited 255", r.answer)
    chk("D19 a refusal with no word: the ERROR names it",
        note(r, ERROR, "jupynvim: fake refused the backend: signature: ssh-keygen exited 255") ~= nil, said(r))
    chk("D19 a refusal with no word: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D19 a refusal with no word: nothing left beside it", #up_left(h .. "/.local/bin") == 0,
        vim.inspect(up_left(h .. "/.local/bin")))
  end)
  vim.env.JNV_FAKE_PATH = nil
  write_file(KEYS, keys_text)
  sig_reset()
  assert(ok, err)
end)

-- ── D20 a record, and a release that cannot be had: no probe ────────────
-- With the deploy record there, a refusal that no arch could change (a
-- download that fails, nothing to check signatures with here, a local_core
-- at no file) ends the deploy before the probe's channel.
case("D20 a record and a release that cannot be had spend no channel", function()
  local LOCAL = link_dir("here-no-keygen-d20", { "sh", "curl", "shasum", "sha256sum", "perl", "cp", "mkdir", "chmod" })
  local ok, err = pcall(function()
    local h = base_case("d20")
    local r0 = deploy()
    chk("D20 setup: a good deploy sets the record", #r0.runs == 2 and record() ~= nil, runs_of(r0))
    clear_cache()
    vim.env.JUPYNVIM_RELEASE_BASE = "https://127.0.0.1:1/d20/releases"
    local r = deploy()
    chk("D20 a download that fails: no ssh channel", #r.runs == 0, runs_of(r))
    chk("D20 a download that fails: its WARN", note(r, WARN, DLFAIL), said(r))
    set_base(GOOD)
    vim.env.PATH = FAKEBIN .. ":" .. LOCAL
    sig_reset()
    r = deploy()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    sig_reset()
    chk("D20 no ssh-keygen here: no ssh channel", #r.runs == 0, runs_of(r))
    chk("D20 no ssh-keygen here: its ERROR", note(r, ERROR, "jupynvim: fake: backend not checked: ssh-keygen missing"),
        said(r))
    chk("D20 the remote keeps what the record names", same_file(remote_bin(h), GOOD_BIN))
  end)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  set_base(GOOD)
  sig_reset()
  assert(ok, err)
end)

-- ── D21 the check, the sha256 and the upload read one private copy ─────
-- The release that goes up is a private copy of the cached one: the
-- signature check here, the sha256 the remote checks and the upload all
-- read it, so a cache rewritten while it is checked, or right after, does
-- not change what goes up, even to a remote that can check only the
-- sha256. A copy that cannot be made uploads nothing and keeps the cache;
-- the copy is removed however the deploy ends (a remote that answers
-- nothing included).
-- vim.fn.tempname gives a path in `dir` while fn runs.
local function with_tempname(dir, fn)
  local real = vim.fn.tempname
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.tempname = function() return dir .. "/t" end
  local ok, r = pcall(fn)
  vim.fn.tempname = real
  assert(ok, r)
  return r
end
local RO = tmp .. "/read-only"
vim.fn.mkdir(RO, "p")
local COPYFAIL = "jupynvim: fake: could not copy the backend to upload it; see the log"
case("D21 the check, the sha256 and the upload read one private copy", function()
  local real_verify = Install.verify_sig
  local real_sys = vim.system
  local NOKEYGEN = link_dir("no-keygen-d21", { "mkdir", "cat", "shasum", "sha256sum", "perl", "chmod", "mv", "rm", "head", "tail", "uname" })
  local SWAP = tmp .. "/d21-swap"
  random_file(SWAP, nil, 256)
  local ok, err = pcall(function()
    -- (a) the cache holds other bytes, and the good ones only while it is
    -- checked: the copy taken before fails its check, the release is
    -- fetched again, and the good bytes go up
    base_case("d21-prime")
    local r0 = deploy()
    chk("D21 setup: a good deploy fills the cache", #r0.runs == 2 and same_file(CACHED, GOOD_BIN), runs_of(r0))
    assert(run({ CP, SWAP, CACHED }).code == 0)
    clear_record()
    local h = new_home("d21-during")
    ---@diagnostic disable-next-line: duplicate-set-field
    Install.verify_sig = function(...)
      assert(run({ CP, GOOD_BIN, CACHED }).code == 0)
      return real_verify(...)
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(cmd, ...)
      if type(cmd) == "table" and cmd[4] == "jnv-upload" then assert(run({ CP, SWAP, CACHED }).code == 0) end
      return real_sys(cmd, ...)
    end
    vim.env.JNV_FAKE_PATH = NOKEYGEN
    local okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    vim.system, Install.verify_sig = real_sys, real_verify
    assert(okd, r)
    chk("D21 rewritten while checked: the remote holds the good bytes, not the others",
        same_file(remote_bin(h), GOOD_BIN) and not same_file(remote_bin(h), SWAP), tostring(r.answer))
    chk("D21 rewritten while checked: the checksum path took them", r.answer == "jnv-deploy ok checksum (ssh-keygen here cannot check signatures)",
        r.answer)
    chk("D21 rewritten while checked: the record names the good bytes", (record() or {}).sha == GOOD_SHA,
        vim.inspect(record()))
    chk("D21 rewritten while checked: the private copy that went up is the one that passed, none left",
        private_ok(r, 2) and r.answers[1] ~= nil and r.answers[1].file == r.privates[2].file, privates(r))

    -- (b) the cache rewritten right after its check passed: the copy that
    -- passed is what is hashed and goes up
    base_case("d21-after")
    r0 = deploy()
    chk("D21 setup: a good deploy fills the cache again", #r0.runs == 2 and same_file(CACHED, GOOD_BIN), runs_of(r0))
    clear_record()
    h = new_home("d21-after")
    ---@diagnostic disable-next-line: duplicate-set-field
    Install.verify_sig = function(...)
      local res = { real_verify(...) }
      assert(run({ CP, SWAP, CACHED }).code == 0)
      return unpack(res, 1, 3)
    end
    vim.env.JNV_FAKE_PATH = NOKEYGEN
    okd, r = pcall(deploy)
    vim.env.JNV_FAKE_PATH = nil
    Install.verify_sig = real_verify
    assert(okd, r)
    chk("D21 rewritten after the check: the remote holds the good bytes, not the others",
        same_file(remote_bin(h), GOOD_BIN) and not same_file(remote_bin(h), SWAP), tostring(r.answer))
    chk("D21 rewritten after the check: the record names the good bytes", (record() or {}).sha == GOOD_SHA,
        vim.inspect(record()))
    chk("D21 rewritten after the check: one private copy, the one that went up, none left",
        private_ok(r, 1) and r.answers[1] ~= nil and r.answers[1].file == r.privates[1].file, privates(r))

    -- (c) no private copy can be made (its dir cannot be created): nothing
    -- goes up, the cache is kept, one line says so
    base_case("d21-nocopy-prime")
    r0 = deploy()
    chk("D21 setup: the cache is filled for the copy case", #r0.runs == 2 and same_file(CACHED, GOOD_BIN), runs_of(r0))
    clear_record()
    h = new_home("d21-nocopy")
    vim.fn.setfperm(RO, "r-x------")
    local okc, rc = pcall(with_tempname, RO, deploy)
    vim.fn.setfperm(RO, "rwx------")
    assert(okc, rc)
    chk("D21 no copy: the WARN says so", note(rc, WARN, COPYFAIL), said(rc))
    chk("D21 no copy: only the probe ran, the remote keeps OLD", #rc.runs == 1 and read_file(remote_bin(h)) == "OLD\n",
        runs_of(rc))
    chk("D21 no copy: no deploy record", record() == nil, vim.inspect(record()))
    chk("D21 no copy: the cache is kept, nothing downloaded",
        same_file(CACHED, GOOD_BIN) and exists(CACHED .. ".sig") and #rc.curls == 0, vim.inspect(rc.curls))
    local logged = read_file(Log.path()) or ""
    chk("D21 no copy: the log says why", logged:find("remote fake: the backend " .. CACHED .. " was not uploaded: could not make "
      .. RO .. "/t", 1, true) ~= nil)

    -- (d) a remote that answers nothing: the ERROR, and the copy removed
    h = new_home("d21-noanswer")
    local NOANSWER = stub_dir("noanswer-shell", { sh = table.concat({ "#!/bin/sh",
      'case "$2" in *jnv-deploy*) exit 3 ;; esac', 'exec /bin/sh "$@"', "" }, "\n") })
    vim.env.JNV_FAKE_SHELL = NOANSWER .. "/sh"
    okd, r = pcall(deploy)
    vim.env.JNV_FAKE_SHELL = nil
    assert(okd, r)
    chk("D21 no answer: the ERROR says the upload failed",
        note(r, ERROR, "jupynvim: binary upload to fake failed (exit 3)"), said(r))
    chk("D21 no answer: the remote keeps OLD, no record", read_file(remote_bin(h)) == "OLD\n" and record() == nil,
        vim.inspect(record()))
    chk("D21 no answer: the private copy is removed", private_ok(r, 1), privates(r))
  end)
  vim.env.JNV_FAKE_PATH, vim.env.JNV_FAKE_SHELL = nil, nil
  vim.system, Install.verify_sig = real_sys, real_verify
  vim.fn.setfperm(RO, "rwx------")
  clear_cache()
  assert(ok, err)
end)

-- ── D22 a remote of an arch with no build ───────────────────────────────
case("D22 a remote of an arch with no build gives one line", function()
  local ok, err = pcall(function()
    -- at 50 columns (v:echospace 38) the short form with the alias does not
    -- fit: the WARN is the form with no alias, the arch whole, never a cut
    -- (a cut of ppc64le reads ppc64, another arch); loongarch64's form is
    -- 38 cells, exactly the room
    for _, w in ipairs({ { 200, "ppc64le", "jupynvim: unsupported remote arch 'ppc64le' on fake; deploy jupynvim-core yourself" },
                         { 80, "ppc64le", "jupynvim: fake: unsupported arch ppc64le" },
                         { 50, "ppc64le", "jupynvim: unsupported arch ppc64le" },
                         { 50, "loongarch64", "jupynvim: unsupported arch loongarch64" } }) do
      local cols, arch, want = w[1], w[2], w[3]
      vim.o.columns = cols
      local h = base_case(("d22-%d-%s"):format(cols, arch))
      vim.env.JNV_FAKE_MACHINE = arch
      local okd, r = pcall(deploy)
      vim.env.JNV_FAKE_MACHINE = nil
      assert(okd, r)
      chk(("D22 %s at %d columns: only the probe ran, the remote keeps OLD"):format(arch, cols),
          #r.runs == 1 and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
      chk(("D22 %s at %d columns: the one WARN is exactly: %s"):format(arch, cols, want),
          #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == want, said(r))
      for _, n in ipairs(r.notes) do
        chk(("D22 %s at %d columns: %q is one line that fits"):format(arch, cols, n.msg:sub(1, 30)),
            not n.msg:find("\n") and vim.fn.strdisplaywidth(n.msg) <= vim.v.echospace, #n.msg)
      end
    end

    -- local_core is the user's own file, whatever the remote's CPU: it goes
    -- up, and a warm connect spends no channel, as for any other arch (at
    -- 80 columns, where its notice is the whole line)
    vim.o.columns = 80
    local h = base_case("d22-local")
    local mine = tmp .. "/mine-d22/jupynvim-core"
    write_file(mine, "#!/bin/sh\necho A-POWER-BACKEND\n")
    P.local_core = mine
    vim.env.JNV_FAKE_MACHINE = "ppc64le"
    local r = deploy()
    chk("D22 local_core: the probe and the upload", r.ok and #r.runs == 2, runs_of(r) .. " " .. said(r))
    chk("D22 local_core: the remote holds that file", same_file(remote_bin(h), mine))
    chk("D22 local_core: its notice", note(r, INFO, "jupynvim: your backend build updated on fake (local_core)"), said(r))
    chk("D22 local_core: the record", (record() or {}).arch == "ppc64le", vim.inspect(record()))
    r = deploy()
    chk("D22 local_core: the next connect spends no channel", r.ok and #r.runs == 0, runs_of(r))
  end)
  vim.env.JNV_FAKE_MACHINE = nil
  P.local_core = nil
  vim.o.columns = 200
  clear_record()
  assert(ok, err)
end)

-- ── D23 a release cache that cannot be stored ───────────────────────────
-- A cache dir that cannot be made is this machine's disk, not the network:
-- its own WARN, found before any download, and not remembered as a failed
-- download, so the next connect after the disk is fixed tries again.
case("D23 a release cache that cannot be stored", function()
  local before = vim.deepcopy(J._release_dl_failed or {})
  local ok, err = pcall(function()
    local h = base_case("d23")
    vim.fn.mkdir(vim.fs.dirname(RELDIR), "p")
    write_file(RELDIR, "a file where the release cache would go\n")
    local r = deploy()
    chk("D23 one ssh channel (the probe) and no download", #r.runs == 1 and #r.curls == 0,
        runs_of(r) .. " / " .. vim.inspect(r.curls))
    local want = "jupynvim: fake: could not store the backend download; see the log"
    chk("D23 the WARN: " .. want, note(r, WARN, want) == want, said(r))
    chk("D23 the remote keeps OLD and there is no deploy record", read_file(remote_bin(h)) == "OLD\n" and record() == nil,
        tostring(read_file(remote_bin(h))))
    chk("D23 it is not remembered as a failed download", vim.deep_equal(J._release_dl_failed or {}, before),
        vim.inspect(J._release_dl_failed))
  end)
  os.remove(RELDIR)
  -- a run that remembered a failed download of the good release must not
  -- turn the cases after it into the same refusal
  for k in pairs(J._release_dl_failed or {}) do
    if before[k] == nil then J._release_dl_failed[k] = nil end
  end
  assert(ok, err)
end)

-- ── D24 a release cache that cannot be written ─────────────────────────
-- The release dir is there but curl cannot write the download or its .sig
-- into it: a full disk, an exceeded home quota, a read-only cache (here a
-- directory where curl writes, which holds for root too). That is curl's
-- exit 23, this machine and not the network: D23's WARN, the reason with
-- the dir in the log, nothing remembered, and the connect after the disk
-- is fixed downloads and uploads.
case("D24 a release cache that cannot be written", function()
  local before = vim.deepcopy(J._release_dl_failed or {})
  local part = ("%s.download.%d"):format(CACHED, vim.fn.getpid())
  local want = "jupynvim: fake: could not store the backend download; see the log"
  local tagdir = vim.fs.dirname(CACHED)
  local cases = { { "the asset", part, 1, ASSET }, { "its .sig", part .. ".sig", 2, ASSET .. ".sig from " .. TAG } }
  -- the release dir read-only, as in a full or locked cache (root writes
  -- into it anyway)
  if not (uv.getuid and uv.getuid() == 0) then cases[#cases + 1] = { "a read-only release dir", nil, 1, ASSET } end
  local ok, err = pcall(function()
    for i, c in ipairs(cases) do
      local h = base_case("d24-" .. i)
      if c[2] then
        write_file(c[2] .. "/inside", "a dir where curl writes\n")
      else
        vim.fn.mkdir(tagdir, "p")
        vim.fn.setfperm(tagdir, "r-xr-xr-x")
      end
      local r = deploy()
      if not c[2] then vim.fn.setfperm(tagdir, "rwxr-xr-x") end
      local what = "D24 " .. c[1] .. ": "
      chk(what .. "the probe and " .. c[3] .. " download(s), no upload", #r.runs == 1 and #r.curls == c[3],
          runs_of(r) .. " / " .. vim.inspect(r.curls))
      -- the download said so when it started (D30), and the WARN replaced it
      chk(what .. "the download's notice, then the WARN: " .. want, #r.notes == 2 and r.notes[1].level == INFO
          and r.notes[1].msg == ("jupynvim: downloading the signed v%s backend for fake ..."):format(VERSION)
          and r.notes[2].level == WARN and r.notes[2].msg == want, said(r))
      local logged = read_file(Log.path()) or ""
      chk(what .. "the log names what could not be stored, the dir and curl's line",
          logged:find(("could not store %s in %s: curl: (23) "):format(c[4], vim.fs.dirname(CACHED)), 1, true) ~= nil,
          logged:sub(-600))
      chk(what .. "the remote keeps OLD and there is no deploy record",
          read_file(remote_bin(h)) == "OLD\n" and record() == nil, tostring(read_file(remote_bin(h))))
      chk(what .. "it is not remembered as a failed download", vim.deep_equal(J._release_dl_failed or {}, before),
          vim.inspect(J._release_dl_failed))
      local left = vim.fn.glob(tagdir .. "/*", false, true)
      chk(what .. "nothing is left beside what was in the way",
          c[2] and (exists(c[2] .. "/inside") and #left == 1) or (not c[2] and #left == 0), vim.inspect(left))
      if c[2] then vim.fn.delete(c[2], "rf") end
      local r2 = deploy()
      chk(what .. "once it can be written, the next connect downloads and uploads",
          #r2.curls == 2 and same_file(remote_bin(h), GOOD_BIN) and record() ~= nil, said(r2))
    end
  end)
  if exists(tagdir) then vim.fn.setfperm(tagdir, "rwxr-xr-x") end
  vim.fn.delete(part, "rf")
  vim.fn.delete(part .. ".sig", "rf")
  for k in pairs(J._release_dl_failed or {}) do
    if before[k] == nil then J._release_dl_failed[k] = nil end
  end
  assert(ok, err)
end)

-- ── D25 the signature self-test cannot write its temp files here ──────
-- A full disk or an unwritable temp dir here stops the self-test before
-- ssh-keygen runs. That is this machine's disk, not ssh-keygen: the notice
-- says the temp files could not be written, the log names the dir, nothing
-- is remembered, and the connect after the disk is fixed downloads and
-- uploads. Here vim.fn.tempname gives a path under a regular file. With
-- `selftest_only`, only the installer's calls get it (debug.getinfo of the
-- caller names install.lua), so the deploy's private copy can still be
-- made and the self-test is what fails, inside the check before the upload.
local TMPFILE = tmp .. "/d25-file"
write_file(TMPFILE, "a file where the self-test's dir would go\n")
local function with_unwritable_tmp(fn, selftest_only)
  local real = vim.fn.tempname
  local n = 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.tempname = function()
    local src = (debug.getinfo(2, "S") or {}).source or ""
    if selftest_only and not src:find("/backend/install%.lua$") then return real() end
    n = n + 1
    return TMPFILE .. "/x" .. n
  end
  local ok, r = pcall(fn)
  vim.fn.tempname = real
  assert(ok, r)
  return r
end
-- A full tmpfs (the temp dir on Debian 13, Fedora and Arch): the self-test's dir
-- and empty files are made and its buffered writes return, and the bytes
-- fail at the flush inside close with ENOSPC. Only the installer's calls
-- get a dir under TMPROOT, and io.open gives files there a handle that
-- keeps nothing and whose close says "No space left on device", errno 28,
-- leaving the real file empty.
local TMPROOT = tmp .. "/d25-full"
vim.fn.mkdir(TMPROOT, "p")
local function with_full_tmpfs(fn)
  local real, real_open = vim.fn.tempname, io.open
  local n = 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.fn.tempname = function()
    local src = (debug.getinfo(2, "S") or {}).source or ""
    if not src:find("/backend/install%.lua$") then return real() end
    n = n + 1
    return TMPROOT .. "/x" .. n
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  io.open = function(path, mode)
    if type(path) ~= "string" or path:sub(1, #TMPROOT + 1) ~= TMPROOT .. "/" then return real_open(path, mode) end
    local f, e1, e2 = real_open(path, mode)
    if not f then return f, e1, e2 end
    local h = {}
    function h.write(self) return self end
    function h.close()
      f:close()
      return nil, path .. ": No space left on device", 28
    end
    return h
  end
  local ok, r = pcall(fn)
  vim.fn.tempname, io.open = real, real_open
  assert(ok, r)
  return r
end
local TMPWARN = "jupynvim: fake: backend not checked: could not write temp files"
case("D25 the signature self-test cannot write its temp files here", function()
  local before = vim.deepcopy(J._release_dl_failed or {})
  local ok, err = pcall(function()
    local h = base_case("d25")
    local log0 = #(read_file(Log.path()) or "")
    local r = with_unwritable_tmp(deploy)
    chk("D25 no ssh channel, no ssh-keygen run and no download", #r.runs == 0 and r.keygens == 0 and #r.curls == 0,
        runs_of(r) .. " / " .. show(r.keygens, #r.curls))
    chk("D25 the one notice, a WARN: " .. TMPWARN, #r.notes == 1 and r.notes[1].level == WARN
        and r.notes[1].msg == TMPWARN, said(r))
    chk("D25 no ERROR", note(r, ERROR, "") == nil, said(r))
    chk("D25 the remote keeps OLD and there is no deploy record",
        read_file(remote_bin(h)) == "OLD\n" and record() == nil, tostring(read_file(remote_bin(h))))
    chk("D25 it is not remembered as a failed download", vim.deep_equal(J._release_dl_failed or {}, before),
        vim.inspect(J._release_dl_failed))
    chk("D25 nothing is cached", #cache_files() == 0, vim.inspect(cache_files()))
    local logged = (read_file(Log.path()) or ""):sub(log0 + 1)
    chk("D25 the log names the temp dir the self-test could not write",
        logged:find("the signature self-test could not write its files in " .. TMPFILE .. "/x", 1, true) ~= nil,
        logged:sub(-600))
    sig_reset()
    local r2 = deploy()
    chk("D25 with the temp dir writable again, the next connect downloads and uploads",
        #r2.runs == 2 and #r2.curls == 2 and r2.answer == "jnv-deploy ok signature"
          and same_file(remote_bin(h), GOOD_BIN) and record() ~= nil, runs_of(r2) .. " / " .. said(r2))

    -- the release cached, and the self-test failing in the check right
    -- before the upload: the cache is kept (nothing is wrong with it) and
    -- nothing is fetched again
    clear_record()
    h = new_home("d25-cached")
    sig_reset()
    local r3 = with_unwritable_tmp(deploy, true)
    chk("D25 cached: the probe, no download and no upload", #r3.runs == 1 and #r3.curls == 0 and #r3.answers == 0,
        runs_of(r3) .. " / " .. vim.inspect(r3.curls))
    chk("D25 cached: the one notice, a WARN: " .. TMPWARN, #r3.notes == 1 and r3.notes[1].level == WARN
        and r3.notes[1].msg == TMPWARN, said(r3))
    chk("D25 cached: the cached release and its .sig are kept", same_file(CACHED, GOOD_BIN)
        and read_file(CACHED .. ".sig") == read_file(GOOD_BIN .. ".sig"), vim.inspect(cache_files()))
    chk("D25 cached: the private copy is removed", private_ok(r3, 1), privates(r3))
    chk("D25 cached: the remote keeps OLD and there is no deploy record",
        read_file(remote_bin(h)) == "OLD\n" and record() == nil, tostring(read_file(remote_bin(h))))
    chk("D25 cached: not remembered as a failed download", vim.deep_equal(J._release_dl_failed or {}, before),
        vim.inspect(J._release_dl_failed))
    sig_reset()
    local r4 = deploy()
    chk("D25 cached: with the temp dir writable again, the cached release goes up with no download",
        #r4.runs == 2 and #r4.curls == 0 and r4.answer == "jnv-deploy ok signature"
          and same_file(remote_bin(h), GOOD_BIN) and record() ~= nil, runs_of(r4) .. " / " .. said(r4))

    -- a full tmpfs: the self-test's files are made and stay empty, their
    -- bytes failing only at close. The same WARN, no ssh-keygen run on
    -- empty files, and nothing remembered: the next connect, with no
    -- reset in between, checks the signature and uploads
    h = base_case("d25-full")
    local logf0 = #(read_file(Log.path()) or "")
    local r5 = with_full_tmpfs(deploy)
    chk("D25 full tmpfs: no ssh channel, no ssh-keygen run and no download",
        #r5.runs == 0 and r5.keygens == 0 and #r5.curls == 0, runs_of(r5) .. " / " .. show(r5.keygens, #r5.curls))
    chk("D25 full tmpfs: the one notice, a WARN: " .. TMPWARN, #r5.notes == 1 and r5.notes[1].level == WARN
        and r5.notes[1].msg == TMPWARN, said(r5))
    chk("D25 full tmpfs: the remote keeps OLD, no deploy record, nothing cached, not remembered as a failed download",
        read_file(remote_bin(h)) == "OLD\n" and record() == nil and #cache_files() == 0
          and vim.deep_equal(J._release_dl_failed or {}, before), said(r5))
    local loggedf = (read_file(Log.path()) or ""):sub(logf0 + 1)
    chk("D25 full tmpfs: the log names the temp dir the self-test could not write",
        loggedf:find("the signature self-test could not write its files in " .. TMPROOT .. "/x", 1, true) ~= nil,
        loggedf:sub(-600))
    chk("D25 full tmpfs: the self-test's dir is gone", #(vim.fn.readdir(TMPROOT) or {}) == 0,
        vim.inspect(vim.fn.readdir(TMPROOT)))
    local r6 = deploy()
    chk("D25 full tmpfs: with the disk free again and no reset, the next connect downloads and uploads",
        #r6.runs == 2 and #r6.curls == 2 and r6.answer == "jnv-deploy ok signature"
          and same_file(remote_bin(h), GOOD_BIN) and record() ~= nil, runs_of(r6) .. " / " .. said(r6))
  end)
  for k in pairs(J._release_dl_failed or {}) do
    if before[k] == nil then J._release_dl_failed[k] = nil end
  end
  assert(ok, err)
end)

-- ── D26 a tampered binary is refused on both sides ──────────────────────
-- Here: a release whose asset is not the bytes its signature is over never
-- goes up. In transit: one byte the connection changed (the fake ssh's
-- JNV_FAKE_FLIP) makes the remote refuse the upload by its sha256. On the
-- remote: a tampered file sent with its own sha256 and the signature of the
-- asset it was made from is refused by the remote's own ssh-keygen -Y
-- verify. The remote keeps OLD every time. And a build of your own still
-- goes through the cross build, cargo zigbuild of the backend package.
case("D26a a tampered release is refused here", function()
  local h = base_case("d26a")
  set_base(TAMPERED)
  local r = deploy()
  chk("D26a a tampered release: only the probe ran", #r.runs == 1, runs_of(r))
  chk("D26a the ERROR says it was refused: bad signature",
      note(r, ERROR, ("jupynvim: fake: v%s backend refused: bad signature"):format(VERSION)), said(r))
  chk("D26a the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
  chk("D26a no deploy record", record() == nil, vim.inspect(record()))
end)

-- (b) in transit: the bytes the remote gets are the release's with byte
-- 1000 XOR 1, the same length
case("D26b an upload damaged in transit is refused by the remote", function()
  local flipped = tmp .. "/d26-flipped"
  assert(uv.fs_copyfile(GOOD_BIN, flipped))
  do
    local f = assert(io.open(flipped, "r+b"))
    f:seek("set", 1000)
    local b = f:read(1):byte()
    f:seek("set", 1000)
    f:write(string.char(bit.bxor(b, 1)))
    f:close()
  end
  local FLIPPED_SHA = sha_of(flipped)
  local h = base_case("d26b")
  vim.env.JNV_FAKE_FLIP = "1000"
  local okb, rb = pcall(deploy)
  vim.env.JNV_FAKE_FLIP = nil
  assert(okb, rb)
  chk("D26b the probe and the upload ran", #rb.runs == 2, runs_of(rb))
  chk("D26b the remote refused the upload by its sha256: the release's bytes with one byte changed",
      FLIPPED_SHA ~= GOOD_SHA and rb.answer == "jnv-deploy fail the upload arrived damaged (sha256 " .. FLIPPED_SHA .. ")",
      rb.answer)
  chk("D26b the ERROR says the remote refused a damaged upload",
      note(rb, ERROR, "jupynvim: fake refused the backend: the upload arrived damaged"), said(rb))
  chk("D26b the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
  chk("D26b nothing is left beside it", #up_left(h .. "/.local/bin") == 0, vim.inspect(up_left(h .. "/.local/bin")))
  chk("D26b no deploy record", record() == nil, vim.inspect(record()))
end)

-- (c) on the remote: the command the plugin builds for the tampered file,
-- with its own sha256 and the asset's real signature, as local_artifact
-- gives it, run by the fake ssh with those bytes on stdin
case("D26c a tampered file sent with its own sha256 is refused by the remote's ssh-keygen", function()
  local h = base_case("d26c")
  local tbin = rel_asset(TAMPERED)
  sig_reset()
  chk("D26c setup: the signature is the asset's own (it verifies the bytes it was made over)",
      Install.verify_sig(TAMPERED_SIGNED, tbin .. ".sig", TAG, PLUG) == true and not same_file(tbin, TAMPERED_SIGNED))
  local cmd, cwhy = J._deploy_cmd(remote_bin(h), { sha = sha_of(tbin), source = "release", tag = TAG, sig = tbin .. ".sig" },
    PLUG)
  chk("D26c the plugin builds the command", type(cmd) == "string", tostring(cwhy))
  local rc = sh('exec "$1" "$2" "$3" < "$4"', FAKEBIN .. "/ssh", P.host, tostring(cmd), tbin)
  local answer = ((rc.stdout or ""):match("([^\n]*)\n?$")) or ""
  io.write("  D26c the remote answered: " .. answer .. "\n")
  chk("D26c the remote's ssh-keygen refuses it: jnv-deploy fail signature: and its reason",
      answer:match("^jnv%-deploy fail signature: %S") ~= nil and rc.code ~= 0, ("%s (exit %s)"):format(answer, tostring(rc.code)))
  chk("D26c the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
  chk("D26c no .up file is left", #up_left(h .. "/.local/bin") == 0, vim.inspect(up_left(h .. "/.local/bin")))
end)

-- (d) a build of your own: the cross build is cargo zigbuild, asked for
-- once for dev_core = true with no build yet, and it goes up unsigned
case("D26d a build of your own still goes through cargo zigbuild", function()
  local want = { "cargo", "zigbuild", "--release", "--target", TRIPLE, "--package", "jupynvim-core",
                 "--manifest-path", J._plugin_root() .. "/core/Cargo.toml" }
  chk("D26d the cross build is cargo zigbuild --release --target " .. TRIPLE
      .. " --package jupynvim-core --manifest-path <plugin>/core/Cargo.toml", vim.deep_equal(orig_cross(TRIPLE), want),
      vim.inspect(orig_cross(TRIPLE)))
  local okd, errd = pcall(function()
    local h = base_case("d26d")
    vim.fn.delete(PLUG .. "/core/target", "rf")
    P.dev_core = true
    cross_calls = 0
    local asked = {}
    local art_dir = PLUG .. "/core/target/" .. TRIPLE .. "/release"
    ---@diagnostic disable-next-line: duplicate-set-field
    J._cross_build_cmd = function(t)
      cross_calls = cross_calls + 1
      asked[#asked + 1] = orig_cross(t)
      return { "/bin/sh", "-c", 'mkdir -p "$1" && printf dev26 > "$1/jupynvim-core"', "sh", art_dir }
    end
    local rd = deploy()
    chk("D26d dev_core: the cross build was asked for once, for " .. TRIPLE,
        cross_calls == 1 and vim.deep_equal(asked[1], want), vim.inspect(asked))
    chk("D26d dev_core: it went up unsigned", rd.answer == "jnv-deploy ok unsigned" and read_file(remote_bin(h)) == "dev26",
        tostring(rd.answer))
  end)
  P.dev_core = nil
  cross_fails()
  vim.fn.delete(PLUG .. "/core/target", "rf")
  assert(okd, errd)
end)

-- ── D27 a remote connect needs no cargo, zig or cargo-zigbuild ──────────
-- The signed release goes up from a machine that has none of them.
case("D27 a deploy with no cargo, zig or cargo-zigbuild here", function()
  local LOCAL = link_dir("here-no-cargo", { "sh", "curl", "ssh-keygen", "shasum", "sha256sum", "perl", "cp", "mkdir", "chmod" })
  local ok, err = pcall(function()
    local h = base_case("d27")
    vim.env.PATH = FAKEBIN .. ":" .. LOCAL
    local here = {}
    for _, t in ipairs({ "cargo", "zig", "cargo-zigbuild" }) do
      if vim.fn.executable(t) == 1 then here[#here + 1] = t .. " at " .. vim.fn.exepath(t) end
    end
    chk("D27 setup: cargo, zig and cargo-zigbuild are not on PATH", #here == 0, table.concat(here, ", "))
    sig_reset()
    cross_calls = 0
    local r = deploy()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    chk("D27 two ssh channels", #r.runs == 2, runs_of(r))
    chk("D27 the remote answered: ok, signature checked there", r.answer == "jnv-deploy ok signature", r.answer)
    chk("D27 the remote holds the release's bytes", same_file(remote_bin(h), GOOD_BIN))
    chk("D27 the deploy record names it", (record() or {}).sha == GOOD_SHA, vim.inspect(record()))
    chk("D27 no cross build was asked for", cross_calls == 0, cross_calls)
  end)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  sig_reset()
  assert(ok, err)
end)

-- ── D28 no curl here ────────────────────────────────────────────────────
-- A machine without curl (a fresh desktop install has none) cannot
-- download the release: one WARN that names curl and the way on, in a
-- form that fits 80 and 50 columns, the reason in the log, no ssh channel
-- (no arch could change it), nothing cached, and nothing remembered, so
-- the connect after curl is installed downloads.
local NOCURL_WARN = "jupynvim: fake: curl not found; install it or set dev_core"
case("D28 no curl here: one WARN that names curl, before any channel", function()
  local NOCURL = link_dir("here-no-curl", { "sh", "ssh-keygen", "shasum", "sha256sum", "perl", "cp", "mkdir", "chmod" })
  local before = vim.deepcopy(J._release_dl_failed or {})
  local ok, err = pcall(function()
    for _, cols in ipairs({ 80, 50 }) do
      vim.o.columns = cols
      local room = vim.v.echospace
      local h = base_case("d28-" .. cols)
      vim.env.PATH = FAKEBIN .. ":" .. NOCURL
      local here = vim.fn.executable("curl") == 1
      local log0 = #(read_file(Log.path()) or "")
      local r = deploy()
      vim.env.PATH = FAKEBIN .. ":" .. PATH0
      local gained = (read_file(Log.path()) or ""):sub(log0 + 1)
      local what = ("D28 at %d columns: "):format(cols)
      chk(what .. "setup: curl is not on PATH", not here)
      chk(what .. "the deploy did not throw", r.ok, r.err)
      local want = cols == 80 and NOCURL_WARN or "jupynvim: fake: curl not found"
      chk(what .. "one notice, a WARN: " .. want, #r.notes == 1 and r.notes[1].level == WARN
          and r.notes[1].msg == want, said(r))
      chk(what .. ("it fits %d cells"):format(room), #want <= room, #want)
      chk(what .. "no ssh channel, the remote keeps OLD, no record, nothing cached",
          #r.runs == 0 and read_file(remote_bin(h)) == "OLD\n" and record() == nil and #cache_files() == 0,
          runs_of(r) .. " / " .. vim.inspect(cache_files()))
      chk(what .. "the log says curl is not on PATH and how to upload a build of your own",
          gained:find("curl is not on PATH; release downloads need it", 1, true) ~= nil
            and gained:find("install curl, or set dev_core = true or local_core = <path> in remote.fake", 1, true) ~= nil,
          gained:sub(-600))
      chk(what .. "it is not remembered as a failed download", vim.deep_equal(J._release_dl_failed or {}, before),
          vim.inspect(J._release_dl_failed))
    end
    -- the arch is known from the record and nothing is cached for it: the
    -- same WARN from the download itself
    vim.o.columns = 80
    local h = base_case("d28-record")
    J._deploy_record_set("fake", HERE_ARCH, ("0"):rep(64), P.host, P.core_path)
    vim.env.PATH = FAKEBIN .. ":" .. NOCURL
    local r = deploy()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    chk("D28 with a record: the deploy did not throw", r.ok, r.err)
    chk("D28 with a record: one notice, the WARN: " .. NOCURL_WARN, #r.notes == 1 and r.notes[1].level == WARN
        and r.notes[1].msg == NOCURL_WARN, said(r))
    chk("D28 with a record: no channel, the remote keeps OLD", #r.runs == 0 and read_file(remote_bin(h)) == "OLD\n",
        runs_of(r))
    -- curl back on PATH: the next connect downloads and uploads
    clear_record()
    r = deploy()
    chk("D28 with curl back, the next connect deploys", same_file(remote_bin(h), GOOD_BIN)
        and r.answer == "jnv-deploy ok signature", tostring(r.answer))
  end)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  vim.o.columns = 200
  clear_record()
  sig_reset()
  assert(ok, err)
end)

-- ── D29 a deploy that fails with an error says so ───────────────────────
-- Whatever goes wrong inside the deploy, the connect goes on to start the
-- backend and the user is told, in one line that fits, that the deploy
-- failed; the error is in the log.
case("D29 a deploy that raises an error says so in one line", function()
  local real_probe = J._probe_cmd
  local ok, err = pcall(function()
    for _, cols in ipairs({ 80, 50 }) do
      vim.o.columns = cols
      local room = vim.v.echospace
      local h = base_case("d29-" .. cols)
      ---@diagnostic disable-next-line: duplicate-set-field
      J._probe_cmd = function() error("jnv test: the probe raised this") end
      local log0 = #(read_file(Log.path()) or "")
      local r = deploy()
      J._probe_cmd = real_probe
      local gained = (read_file(Log.path()) or ""):sub(log0 + 1)
      local what = ("D29 at %d columns: "):format(cols)
      chk(what .. "the connect went on and the backend was spawned", r.ok and J.clients.fake ~= nil, r.err)
      local want = cols == 80 and "jupynvim: fake: the backend deploy failed; see the log"
        or "jupynvim: backend deploy failed"
      chk(what .. "one notice, a WARN: " .. want, #r.notes == 1 and r.notes[1].level == WARN
          and r.notes[1].msg == want, said(r))
      chk(what .. ("it fits %d cells"):format(room), #want <= room, #want)
      chk(what .. "the log has the error", gained:find("remote fake: the backend deploy failed: ", 1, true) ~= nil
          and gained:find("jnv test: the probe raised this", 1, true) ~= nil, gained:sub(-400))
      chk(what .. "the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    end
  end)
  J._probe_cmd = real_probe
  vim.o.columns = 200
  J.clients.fake = nil
  assert(ok, err)
end)

-- ── D30 a release download says so before it starts ─────────────────────
-- The download (about 5 MB from GitHub) runs on the UI thread, so its
-- notice is on the message line while it runs, in a form that fits; a
-- deploy that downloads nothing (warm, cached, or refused first) says
-- nothing of a download.
case("D30 a release download is announced before it starts", function()
  local DL = ("jupynvim: downloading the signed v%s backend for fake ..."):format(VERSION)
  local inner = Install._curl
  local seen = {}
  ---@diagnostic disable-next-line: duplicate-set-field
  Install._curl = function(args)
    if not tostring(args[#args]):find("%.sig$") then
      local n = notes[#notes]
      seen[#seen + 1] = n and ("[%s] %s"):format(tostring(n.level), n.msg) or "(no notice yet)"
    end
    return inner(args)
  end
  local function downloads(r)
    return #vim.tbl_filter(function(n) return n.msg:find("downloading", 1, true) ~= nil end, r.notes)
  end
  local ok, err = pcall(function()
    -- cold: the notice is the last one shown when curl starts the download
    local h = base_case("d30-cold")
    seen = {}
    local r = deploy()
    chk("D30 cold: one download, and the last notice when it started was: " .. DL,
        #seen == 1 and seen[1] == ("[%d] %s"):format(INFO, DL), table.concat(seen, " / "))
    chk("D30 cold: the download's notice was shown once, then the upload's and the update's",
        downloads(r) == 1 and r.notes[1].msg == DL and r.notes[#r.notes].msg
          == ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION), said(r))
    chk("D30 cold: the release went up", same_file(remote_bin(h), GOOD_BIN))
    -- warm: the record, no channel, no download, no notice of one
    seen = {}
    r = deploy()
    chk("D30 warm: no download and no notice of one", #seen == 0 and downloads(r) == 0 and #r.runs == 0, said(r))
    -- cached, another remote: the probe and the upload, no download
    clear_record()
    new_home("d30-cached")
    seen = {}
    r = deploy()
    chk("D30 cached: the probe and the upload, no download and no notice of one",
        #r.runs == 2 and #seen == 0 and downloads(r) == 0, said(r))
    -- refused before any download (no release key here): no notice of one
    local KEYS = PLUG .. "/keys/allowed_signers"
    local keys_text = read_file(KEYS)
    base_case("d30-nokey")
    write_file(KEYS, "# no key\n")
    sig_reset()
    seen = {}
    r = deploy()
    write_file(KEYS, keys_text)
    sig_reset()
    chk("D30 refused first: no download and no notice of one", #seen == 0 and downloads(r) == 0, said(r))
    -- at 50 columns, its short form
    vim.o.columns = 50
    base_case("d30-50")
    seen = {}
    r = deploy()
    vim.o.columns = 200
    chk("D30 at 50 columns: the notice when the download started was: jupynvim: downloading backend ...",
        #seen == 1 and seen[1] == ("[%d] jupynvim: downloading backend ..."):format(INFO), table.concat(seen, " / "))
  end)
  Install._curl = inner
  vim.o.columns = 200
  assert(ok, err)
end)

-- ── D31 a core_path that is a directory there ───────────────────────────
-- The remote refuses it before anything is replaced: nothing is moved
-- into the directory, no marker is written beside it, and a marker a
-- deploy left there before does not make the probe take the directory
-- for a backend.
case("D31 a core_path that is a directory there is refused", function()
  local ok, err = pcall(function()
    local h = base_case("d31")
    local dir = h .. "/tools/jupynvim-core"
    vim.fn.mkdir(dir, "p")
    P.core_path = "~/tools/jupynvim-core"
    local r = deploy()
    chk("D31 the remote refused it", r.answer == "jnv-deploy fail core_path is a directory there", tostring(r.answer))
    chk("D31 the ERROR says so", note(r, ERROR, "jupynvim: fake refused the backend: core_path is a directory there"),
        said(r))
    local inside = {}
    for name in vim.fs.dir(dir) do inside[#inside + 1] = name end
    chk("D31 nothing was moved into the directory", #inside == 0, table.concat(inside, " "))
    chk("D31 no marker beside it, no record", not exists(dir .. ".sha256") and record() == nil)
    local left = up_left(h .. "/tools")
    chk("D31 no upload is left beside it", #left == 0, table.concat(left, " "))
    -- a marker that names the release, left beside the directory
    write_file(dir .. ".sha256", GOOD_SHA)
    r = deploy()
    chk("D31 a marker beside a directory is not taken: the deploy uploads and is refused again",
        #r.runs == 2 and r.answer == "jnv-deploy fail core_path is a directory there", runs_of(r) .. " / " .. tostring(r.answer))
  end)
  P.core_path = CORE0
  clear_record()
  assert(ok, err)
end)

-- ── D32 a plugin at a pre-release deploys that pre-release ──────────────
-- A plugin whose core/Cargo.toml says 0.5.0-beta.1 uploads the release
-- v0.5.0-beta.1: it downloads that tag, caches it under that tag, and has
-- it checked here and on the remote for the namespace of the whole tag,
-- so an asset of that release signed for the final v0.5.0 is refused.
-- install.lua reads the version from core/Cargo.toml on every call, so
-- there is no cached version to reset around the rewrite.
local BETA_TAG = "v0.5.0-beta.1"
local BETA_NS = "jupynvim-release-v0.5.0-beta.1"
local FINAL_NS = "jupynvim-release-v0.5.0"
case("D32 a plugin at a pre-release deploys that pre-release", function()
  local cargo = PLUG .. "/core/Cargo.toml"
  local saved = assert(read_file(cargo), "no core/Cargo.toml in the plugin copy")
  local failed0 = vim.deepcopy(J._release_dl_failed or {})
  local ok, err = pcall(function()
    local lines, done = {}, false
    for line in (saved .. (saved:sub(-1) == "\n" and "" or "\n")):gmatch("([^\n]*)\n") do
      if not done and line:match('^version%s*=%s*"[^"]*"') then
        line, done = 'version = "0.5.0-beta.1"', true
      end
      lines[#lines + 1] = line
    end
    write_file(cargo, table.concat(lines, "\n") .. "\n")
    assert(Install.source_version(PLUG) == "0.5.0-beta.1",
      "setup: the plugin copy is not at 0.5.0-beta.1: " .. tostring(Install.source_version(PLUG)))
    -- <dir>/v0.5.0-beta.1/<asset>: GOOD_BIN's bytes, signed for `ns`
    local function beta_release(name, ns)
      local dir = release(name)
      local bin = dir .. "/" .. BETA_TAG .. "/" .. ASSET
      vim.fn.mkdir(vim.fs.dirname(bin), "p")
      assert(uv.fs_copyfile(GOOD_BIN, bin))
      sign(bin, RELEASE, ns, bin .. ".sig")
      return dir, bin
    end
    local BETA, BETA_BIN = beta_release("beta", BETA_NS)
    local BETA_FINAL = beta_release("beta-ns", FINAL_NS)
    local cached = RELDIR .. "/" .. BETA_TAG .. "/" .. ASSET

    -- the pre-release, signed for its own tag
    local h = base_case("d32")
    set_base(BETA)
    local r = deploy()
    chk("D32 the deploy runs without an error in two ssh channels: the probe, then the upload",
        r.ok and #r.runs == 2, (r.ok and "" or ("error: " .. tostring(r.err) .. "; ")) .. runs_of(r))
    chk("D32 the remote answered: ok, signature checked there", r.answer == "jnv-deploy ok signature", r.answer)
    chk("D32 the remote holds the pre-release's bytes", same_file(remote_bin(h), GOOD_BIN),
        read_file(remote_bin(h)) == "OLD\n" and "it still holds OLD" or "it holds other bytes")
    chk("D32 the notice names v0.5.0-beta.1",
        note(r, INFO, "jupynvim: backend v0.5.0-beta.1 updated on fake (signature checked)"), said(r))
    chk("D32 the cache holds it and its .sig under release/v0.5.0-beta.1/",
        same_file(cached, GOOD_BIN) and exists(cached .. ".sig"), vim.inspect(cache_files()))
    chk("D32 nothing is cached under release/v0.5.0/", not exists(RELDIR .. "/v0.5.0"),
        "release/v0.5.0/ exists; the cache: " .. vim.inspect(cache_files()))
    local want = { ["file://" .. BETA_BIN] = true, ["file://" .. BETA_BIN .. ".sig"] = true }
    local asked = #r.curls == 2
    for _, u in ipairs(r.curls) do asked = asked and want[u] == true end
    chk("D32 the download asks /v0.5.0-beta.1/ for the asset and its .sig", asked, vim.inspect(r.curls))
    local args, upload = ("'%s' 'signed' '%s' "):format(GOOD_SHA, BETA_NS), nil
    for _, l in ipairs(r.runs) do
      if l:find(" jnv-deploy ", 1, true) then upload = l end
    end
    chk("D32 the upload's command gives the remote " .. BETA_NS .. " as its namespace",
        upload ~= nil and upload:find(args, 1, true) ~= nil,
        upload and ("its namespace argument: " .. tostring(upload:match("' 'signed' '([^']*)' "))) or runs_of(r))

    -- warm: the next connect takes the record's word, on the pre-release
    -- cached under its whole tag; with no record, the probe finds it current
    local bin_id = uv.fs_stat(cached).ino
    r = deploy()
    chk("D32 warm: no channel and no download", r.ok and #r.runs == 0 and #r.curls == 0, runs_of(r))
    clear_record()
    r = deploy()
    chk("D32 warm with no record: only the probe, no download", r.ok and #r.runs == 1 and #r.curls == 0, runs_of(r))
    chk("D32 and the record names it again", (record() or {}).sha == GOOD_SHA, vim.inspect(record()))
    chk("D32 the cache for this profile is the pre-release's", J._release_cached_for("fake", P) == true
        and uv.fs_stat(cached).ino == bin_id, vim.inspect(cache_files()))

    -- an asset of the pre-release signed for the final release
    h = base_case("d32-ns")
    set_base(BETA_FINAL)
    r = deploy()
    chk("D32 an asset of v0.5.0-beta.1 signed for v0.5.0 is refused here: bad signature",
        note(r, ERROR, "jupynvim: fake: v0.5.0-beta.1 backend refused: bad signature"), said(r))
    chk("D32 and only the probe ran", #r.runs == 1, runs_of(r))
    chk("D32 and the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D32 and no deploy record", record() == nil, vim.inspect(record()))
    chk("D32 and nothing is left in the cache", #cache_files() == 0, vim.inspect(cache_files()))
  end)
  write_file(cargo, saved)
  for k in pairs(J._release_dl_failed or {}) do
    if failed0[k] == nil then J._release_dl_failed[k] = nil end
  end
  set_base(GOOD); clear_record(); clear_cache(); sig_reset()
  local back = Install.source_version(PLUG)
  assert(ok, err)
  assert(back == VERSION, "core/Cargo.toml of the plugin copy was not restored: " .. tostring(back))
end)

-- ── D33 a remote other than Linux ───────────────────────────────────────
-- A release and a cross build are Linux binaries, and macOS and the BSDs
-- print the arch names the release is keyed by (arm64, amd64), so only the
-- OS tells them apart. Such a remote is a Mac or a BSD box, with a backend
-- placed there by hand, which it must go on running, or with none yet: the
-- probe cannot tell which, so the WARN says only what was done. O2's (viii)
-- has the remote with none, through the real spawn.
case("D33 a remote other than Linux keeps what it has", function()
  local ok, err = pcall(function()
    for _, c in ipairs({ { "Darwin", "arm64" }, { "FreeBSD", "amd64" }, { "OpenBSD", "amd64" } }) do
      local sys, mach = c[1], c[2]
      local want = ("jupynvim: fake: %s: nothing uploaded; local_core uploads yours"):format(sys)
      local h = base_case("d33-" .. sys)
      vim.fn.setfperm(remote_bin(h), "rwxr-xr-x")
      vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = sys, mach
      for _, pass in ipairs({ "first", "second" }) do
        local at = ("D33 %s, %s connect:"):format(sys, pass)
        local r = deploy()
        chk(at .. " one channel, the probe, and no error", r.ok and #r.runs == 1, runs_of(r))
        chk(at .. " nothing downloaded", #r.curls == 0, vim.inspect(r.curls))
        chk(at .. " the remote keeps OLD byte for byte", read_file(remote_bin(h)) == "OLD\n")
        chk(at .. " no marker and no upload left", not exists(remote_bin(h) .. ".sha256")
            and #up_left(h .. "/.local/bin") == 0)
        chk(at .. " no record and nothing cached", record() == nil and #cache_files() == 0, vim.inspect(cache_files()))
        chk(at .. " one WARN naming the OS and local_core", #r.notes == 1 and r.notes[1].level == WARN
            and r.notes[1].msg == want, said(r))
      end
      local logged = read_file(Log.path()) or ""
      chk(("D33 %s: the log says what stays and how to upload one"):format(sys),
          logged:find(("remote fake runs %s and the signed release is a Linux binary"):format(sys), 1, true) ~= nil
          and logged:find("set local_core = <path> in remote.fake to upload one", 1, true) ~= nil)
    end

    -- dev_core is a Linux cross build too
    vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = "Darwin", "arm64"
    local h = base_case("d33-dev")
    P.dev_core = true
    local builds = cross_calls
    local r = deploy()
    chk("D33 dev_core on Darwin: only the probe, no cross build", r.ok and #r.runs == 1 and cross_calls == builds, runs_of(r))
    chk("D33 dev_core on Darwin: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D33 dev_core on Darwin: the one WARN", #r.notes == 1 and r.notes[1].level == WARN
        and r.notes[1].msg == "jupynvim: fake: Darwin: nothing uploaded; local_core uploads yours", said(r))
    chk("D33 dev_core on Darwin: the log names the cross build", (read_file(Log.path()) or ""):find(
      "remote fake runs Darwin and the cross build is a Linux binary", 1, true) ~= nil)
    P.dev_core = nil

    -- local_core is the user's own file for that remote: it goes up
    h = base_case("d33-local")
    local mine = tmp .. "/mine-d33/jupynvim-core"
    write_file(mine, "#!/bin/sh\necho A-MAC-BACKEND\n")
    P.local_core = mine
    r = deploy()
    chk("D33 local_core on Darwin: the probe and the upload", r.ok and #r.runs == 2, runs_of(r))
    chk("D33 local_core on Darwin: the remote holds that file", same_file(remote_bin(h), mine))
    chk("D33 local_core on Darwin: its notice", note(r, INFO, "jupynvim: your backend build updated on fake (local_core)"), said(r))
    chk("D33 local_core on Darwin: the record", (record() or {}).arch == "arm64", vim.inspect(record()))
    r = deploy()
    chk("D33 local_core on Darwin: the next connect spends no channel", r.ok and #r.runs == 0, runs_of(r))
    P.local_core = nil

    -- on the message line, at 80 and 50 columns
    for _, w in ipairs({ { 80, "jupynvim: fake: Darwin: nothing uploaded; local_core uploads yours" },
                         { 50, "jupynvim: fake: Darwin, not uploaded" } }) do
      vim.o.columns = w[1]
      base_case("d33-w" .. w[1])
      r = deploy()
      chk(("D33 at %d columns: the WARN"):format(w[1]), #r.notes == 1 and r.notes[1].msg == w[2], said(r))
      chk(("D33 at %d columns: it fits on one line"):format(w[1]), #r.notes[1].msg <= vim.v.echospace, #r.notes[1].msg)
    end
  end)
  vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = nil, nil
  P.dev_core, P.local_core = nil, nil
  vim.o.columns = 200
  clear_record()
  assert(ok, err)
end)

-- ── D34 a remote that names no OS and arch ──────────────────────────────
-- No build is right for a remote that cannot be named: a guess of x86_64
-- put that binary over a working arm64 one, and a record says nothing of
-- the OS. Nothing goes up, and the spawn uses what is there.
local NOANSWER = "jupynvim: fake: no OS or arch from the remote; backend not uploaded"
case("D34 a remote that names no OS and arch gets nothing", function()
  local REFUSE = tmp .. "/refuse-d34"
  local ok, err = pcall(function()
    -- a channel that cannot open, with no record, and the next one works
    vim.env.JNV_FAKE_REFUSE = REFUSE
    write_file(REFUSE, "")
    local h = base_case("d34-refused")
    local r = deploy()
    chk("D34 refused: only the probe was tried, no error", r.ok and #r.runs == 1, runs_of(r))
    chk("D34 refused: nothing downloaded", #r.curls == 0, vim.inspect(r.curls))
    chk("D34 refused: the remote keeps OLD, no marker, no record", read_file(remote_bin(h)) == "OLD\n"
        and not exists(remote_bin(h) .. ".sha256") and record() == nil)
    chk("D34 refused: one WARN", #r.notes == 1 and r.notes[1].level == WARN and r.notes[1].msg == NOANSWER, said(r))
    chk("D34 refused: the log has the probe's exit and what its stderr ended with", (read_file(Log.path()) or ""):find(
      'remote fake: its probe (exit 255) named no OS and arch: ""; its stderr ended: '
        .. '"mux_client_request_session: session request failed: Session open refused by peer"; nothing was uploaded',
      1, true) ~= nil)
    r = deploy()
    chk("D34 the next connect goes up for the arch the probe names", r.ok and #r.runs == 2
        and same_file(remote_bin(h), GOOD_BIN), runs_of(r))

    -- the same with a record: its arch is no answer about this remote now
    h = base_case("d34-record")
    J._deploy_record_set("fake", HERE_ARCH, ("0"):rep(64), P.host, P.core_path)
    assert(Install.fetch_signed(TAG, ASSET, CACHED, PLUG))
    write_file(REFUSE, "")
    r = deploy()
    chk("D34 refused with a record: only the probe was tried", r.ok and #r.runs == 1, runs_of(r))
    chk("D34 refused with a record: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    chk("D34 refused with a record: one WARN", #r.notes == 1 and r.notes[1].msg == NOANSWER, said(r))
    vim.env.JNV_FAKE_REFUSE = nil

    -- lines no uname -sm prints
    for _, out in ipairs({ "Linux", "not a uname line here", ("x"):rep(33) .. " x86_64", "Linux " .. ("x"):rep(33),
                           "Linux x86_64;rm" }) do
      h = base_case("d34-line")
      vim.env.JNV_FAKE_UNAME_OUT = out
      r = deploy()
      vim.env.JNV_FAKE_UNAME_OUT = nil
      chk(("D34 %q: only the probe ran and the remote keeps OLD"):format(out:sub(1, 24)), r.ok and #r.runs == 1
          and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
      chk(("D34 %q: one WARN"):format(out:sub(1, 24)), #r.notes == 1 and r.notes[1].msg == NOANSWER, said(r))
    end

    -- the short form
    vim.o.columns = 50
    write_file(REFUSE, "")
    vim.env.JNV_FAKE_REFUSE = REFUSE
    base_case("d34-50")
    r = deploy()
    chk("D34 at 50 columns: the short form", #r.notes == 1
        and r.notes[1].msg == "jupynvim: fake: backend not uploaded", said(r))
  end)
  vim.env.JNV_FAKE_REFUSE, vim.env.JNV_FAKE_UNAME_OUT = nil, nil
  vim.o.columns = 200
  clear_record()
  assert(ok, err)
end)

-- ── D35 a remote that prints without end ────────────────────────────────
-- Whatever it prints, this Neovim keeps a few KiB of it: the start of
-- stdout, where the answers are, and the end of stderr, for the log. Past
-- that on stdout it stops ssh and goes on; stderr decides nothing, so noise
-- there stops nothing until it is more than any rc file prints.
-- 32 MiB and 256 MiB stand for a stream with no end; they are bounded so
-- that nothing of this test outlives it.
case("D35 what a remote prints cannot outgrow its cap", function()
  local ok, err = pcall(function()
    local FLOOD = 32 * 1048576
    local h = base_case("d35-probe")
    vim.env.JNV_FAKE_FLOOD = tostring(FLOOD)
    local r = deploy({ heap = true })
    vim.env.JNV_FAKE_FLOOD = nil
    local max, say = limit(2000)
    io.write(("  D35 the probe's flood: %.0f ms, %s, Lua heap +%.0f KiB\n"):format(r.ms, say, r.heap_kib))
    chk("D35 the probe: one channel, no error, the remote keeps OLD", r.ok and #r.runs == 1
        and read_file(remote_bin(h)) == "OLD\n", runs_of(r))
    chk("D35 the probe: one WARN", #r.notes == 1 and r.notes[1].msg == NOANSWER, said(r))
    chk("D35 the probe: the Lua heap grows by less than 2 MiB", r.heap_kib < 2048, r.heap_kib)
    chk("D35 the probe: it returns within its limit", r.ms < max, r.ms)

    -- a remote that answers the probe, then prints during the upload
    h = base_case("d35-upload")
    vim.env.JNV_FAKE_PATH = stub_dir("noisy-mkdir", {
      mkdir = "#!/bin/sh\n/usr/bin/head -c 4194304 /dev/zero | /usr/bin/tr '\\0' x\n" }) .. ":/usr/bin:/bin"
    r = deploy({ heap = true })
    vim.env.JNV_FAKE_PATH = nil
    io.write(("  D35 the upload's flood: %.0f ms, Lua heap +%.0f KiB\n"):format(r.ms, r.heap_kib))
    chk("D35 the upload: stopped, one ERROR", r.ok and note(r, ERROR, "jupynvim: fake: too much output; upload stopped"), said(r))
    chk("D35 the upload: no record", record() == nil, vim.inspect(record()))
    chk("D35 the upload: the Lua heap grows by less than 2 MiB", r.heap_kib < 2048, r.heap_kib)
    chk("D35 the upload: the log says why", (read_file(Log.path()) or ""):find(
      "remote fake printed over 65536 bytes during the upload of ", 1, true) ~= nil)

    -- a remote that is noisy on stderr, then works: the upload goes up
    h = base_case("d35-noise")
    vim.env.JNV_FAKE_PATH = stub_dir("noisy-stderr-mkdir", {
      mkdir = '#!/bin/sh\n/usr/bin/head -c 1048576 /dev/zero >&2\nexec /bin/mkdir "$@"\n' }) .. ":/usr/bin:/bin"
    r = deploy()
    vim.env.JNV_FAKE_PATH = nil
    chk("D35 1 MiB on stderr during the upload: it goes up", r.ok and #r.runs == 2 and same_file(remote_bin(h), GOOD_BIN),
        said(r))

    -- run_bounded itself, each limit exactly
    local MIB = 1048576
    local function sh(script) return J._run_bounded({ "/bin/sh", "-c", script }) end
    local res = sh("/usr/bin/head -c 1048576 /dev/zero >&2; echo answer")
    chk("D35 1 MiB on stderr: the command runs to its end and its answer is whole", res.stdout == "answer\n"
        and res.code == 0 and not res.over and not res.interrupted, vim.inspect({ res.stdout, res.code, res.over }))
    chk("D35 1 MiB on stderr: its last 1 KiB is kept", #res.stderr == 1024, #res.stderr)
    res = sh("exec /usr/bin/head -c 268435456 /dev/zero >&2")
    chk("D35 a stderr with no end is stopped at 16 MiB", res.over == 16 * MIB and res.code == nil, vim.inspect({ res.over, res.code }))
    chk("D35 and of that its last 1 KiB is kept", #res.stderr == 1024, #res.stderr)
    res = sh("exec /usr/bin/head -c 1048576 /dev/zero")
    chk("D35 1 MiB on stdout is stopped at 64 KiB", res.over == 65536 and res.code == nil and #res.stdout == 65536,
        vim.inspect({ res.over, res.code, #res.stdout }))

    -- what the log says of a long stderr is its end: a line past what the
    -- start of the stream would have kept, and only a little of it
    local LONG = '/usr/bin/head -c 70000 /dev/zero | /usr/bin/tr "\\000" x >&2; echo >&2; echo the end >&2\n'
    res = sh(LONG)
    chk("D35 a stderr's last line is kept, past any length of what came before", res.stderr:sub(-9) == "\nthe end\n"
        and #res.stderr == 1024, vim.inspect({ #res.stderr, res.stderr:sub(-9) }))
    h = base_case("d35-probe-tail")
    vim.env.JNV_FAKE_UNAME_OUT = "no such answer"
    vim.env.JNV_FAKE_SHELL = stub_dir("long-stderr-shell", { sh = "#!/bin/sh\n" .. LONG .. 'exec /bin/sh "$@"\n' }) .. "/sh"
    r = deploy()
    vim.env.JNV_FAKE_UNAME_OUT, vim.env.JNV_FAKE_SHELL = nil, nil
    chk("D35 a probe with no answer: the log quotes the last line of its stderr", r.ok and note(r, WARN, NOANSWER)
        and (read_file(Log.path()) or ""):find('its stderr ended: "the end"', 1, true) ~= nil, said(r))
    h = base_case("d35-upload-tail")
    vim.env.JNV_FAKE_PATH = stub_dir("long-stderr-mkdir", { mkdir = "#!/bin/sh\n" .. LONG .. "kill -9 $PPID\n" })
      .. ":/usr/bin:/bin"
    local logged_before = #(read_file(Log.path()) or "")
    r = deploy()
    vim.env.JNV_FAKE_PATH = nil
    chk("D35 an upload with no answer: its ERROR", r.ok and note(r, ERROR, "jupynvim: binary upload to fake failed"), said(r))
    local logged = (read_file(Log.path()) or ""):sub(logged_before + 1)
    local told = logged:find("the upload gave no answer", 1, true)
    local ended = told and logged:find("\nthe end", told, true)
    chk("D35 an upload with no answer: the log has the end of its stderr and no more than what is kept",
        ended ~= nil and ended - told < 1100, vim.inspect({ told, ended }))
  end)
  vim.env.JNV_FAKE_FLOOD, vim.env.JNV_FAKE_PATH = nil, nil
  vim.env.JNV_FAKE_UNAME_OUT, vim.env.JNV_FAKE_SHELL = nil, nil
  clear_record()
  assert(ok, err)
end)

-- ── D36 a bare core_path ────────────────────────────────────────────────
-- The spawn finds it on the remote's PATH; an upload could only land in the
-- login directory, a file that nothing runs.
case("D36 a core_path with no directory", function()
  local ok, err = pcall(function()
    local h = base_case("d36")
    P.core_path = "jupynvim-core"
    local r = deploy()
    chk("D36 no channel, no download", r.ok and #r.runs == 0 and #r.curls == 0, runs_of(r))
    chk("D36 nothing in the login directory", not exists(h .. "/jupynvim-core") and not exists(h .. "/jupynvim-core.sha256"))
    chk("D36 one WARN", #r.notes == 1 and r.notes[1].level == WARN
        and r.notes[1].msg == "jupynvim: fake: core_path is a bare name; backend not uploaded", said(r))
    chk("D36 the log says the PATH decides", (read_file(Log.path()) or ""):find(
      'remote fake: core_path "jupynvim-core" has no directory, so the remote\'s PATH decides what runs', 1, true) ~= nil)
    chk("D36 no record", record() == nil)
    -- a variable names a directory there, which only the remote can tell
    h = base_case("d36-var")
    vim.env.JNV_FAKE_WORK = h .. "/work/jupynvim-core"
    P.core_path = "$WORK"
    r = deploy()
    vim.env.JNV_FAKE_WORK = nil
    chk("D36 $WORK alone is a path: it goes up", r.ok and same_file(h .. "/work/jupynvim-core", GOOD_BIN), said(r))
  end)
  vim.env.JNV_FAKE_WORK = nil
  P.core_path = CORE0
  clear_record()
  assert(ok, err)
end)

-- ── D37 a backend where this user cannot write ──────────────────────────
-- A shared install or a home over quota: the binary runs, and the bytes
-- cannot be written beside it. That is no refusal: the connect goes on with
-- the backend that is there. The probe sees a file that can run in a
-- directory this user cannot write (jnv-keep), so nothing is uploaded, and
-- that is said once in a Neovim for each alias, host and core_path; later
-- connects spend only the probe (B16) and log it. Nothing remembers "not
-- writable": each probe looks again, so the connect after the cause is
-- fixed goes up at once. A directory that can be written while the bytes
-- cannot (the upload's own keep, JNV_FAKE_UPLOAD_KEEP) is told the same
-- once. (Root writes into a read-only directory, so there it shows
-- nothing.)
case("D37 a backend that can run and a directory that cannot be written", function()
  if uv.getuid and uv.getuid() == 0 then return end
  local RO
  local HOST0 = P.host
  local KEEP = "jupynvim: fake: could not write to core_path; it keeps its backend"
  local KEEP_LOG = "in a directory this user cannot write, so nothing was uploaded"
  local UPLOAD_KEEP_LOG = "so the backend already at core_path (~/lab/bin/jupynvim-core) stays"
  local function told_none()
    for k in pairs(J._deploy_kept_told or {}) do J._deploy_kept_told[k] = nil end
  end
  local function logged(s)
    local n, at, all = 0, 1, read_file(Log.path()) or ""
    while true do
      local i = all:find(s, at, true)
      if not i then return n end
      n, at = n + 1, i + #s
    end
  end
  local function warns(r)
    return #vim.tbl_filter(function(n) return n.level == WARN end, r.notes)
  end
  local function stays(label)
    chk(label .. ": the backend stays, nothing beside it, no record",
        read_file(RO .. "/jupynvim-core") == "OLD\n" and #up_left(RO) == 0 and record() == nil)
  end
  local ok, err = pcall(function()
    local h = base_case("d37")
    -- as a new Neovim has it: nothing told yet
    told_none()
    RO = h .. "/lab/bin"
    write_file(RO .. "/jupynvim-core", "OLD\n")
    vim.fn.setfperm(RO .. "/jupynvim-core", "rwxr-xr-x")
    vim.fn.setfperm(RO, "r-xr-xr-x")
    P.core_path = "~/lab/bin/jupynvim-core"
    local r = deploy()
    chk("D37 connect 1: the probe alone, one channel, no upload", r.ok and #r.runs == 1 and #r.answers == 0,
        runs_of(r))
    chk("D37 connect 1: one WARN, no ERROR", warns(r) == 1 and note(r, WARN, KEEP) ~= nil and not note(r, ERROR, ""),
        said(r))
    stays("D37 connect 1")
    -- connects that were asked for (:JupynvimConnect), with the same file
    -- to upload: each probe looks again and finds the same
    for _, pass in ipairs({ 2, 3 }) do
      local n0 = logged(KEEP_LOG)
      r = asked_deploy()
      chk(("D37 connect %d, asked: the probe alone, one channel, no upload (B16)"):format(pass),
          r.ok and #r.runs == 1 and #r.answers == 0, runs_of(r))
      chk(("D37 connect %d: no notice (B16)"):format(pass), #r.notes == 0, said(r))
      chk(("D37 connect %d: the log has the line"):format(pass), logged(KEEP_LOG) == n0 + 1, logged(KEEP_LOG) - n0)
      local kept = J._deploy_said.fake or {}
      chk(("D37 connect %d: the WARN is kept for a backend that then cannot start"):format(pass),
          kept.level == WARN and kept.line == KEEP, vim.inspect(kept))
      stays(("D37 connect %d"):format(pass))
    end
    -- the cause fixed in this same Neovim: the next connect goes up at once
    vim.fn.setfperm(RO, "rwxr-xr-x")
    r = deploy()
    chk("D37 connect 4, the directory writable now: the probe and the upload, it goes up", r.ok and #r.runs == 2
        and #r.answers == 1 and same_file(RO .. "/jupynvim-core", GOOD_BIN), runs_of(r) .. " " .. said(r))
    chk("D37 and says so, with the record and the marker written", note(r, INFO,
        ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)) ~= nil
        and record() ~= nil and read_file(RO .. "/jupynvim-core.sha256") == GOOD_SHA, said(r))
    -- the release itself there, its marker beside it, in a directory that
    -- cannot be written: current, so the record is written and nothing said
    clear_record()
    vim.fn.setfperm(RO, "r-xr-xr-x")
    r = deploy()
    chk("D37 the release there, not writable: the probe alone, no notice, and the record says it is current",
        r.ok and #r.runs == 1 and #r.answers == 0 and #r.notes == 0 and (record() or {}).sha == GOOD_SHA,
        runs_of(r) .. " " .. said(r))
    -- a new Neovim: told again
    vim.fn.setfperm(RO, "rwxr-xr-x")
    write_file(RO .. "/jupynvim-core", "OLD\n")
    vim.fn.delete(RO .. "/jupynvim-core.sha256")
    clear_record()
    vim.fn.setfperm(RO, "r-xr-xr-x")
    told_none()
    r = deploy()
    chk("D37 in a new Neovim: the probe alone and the WARN again", r.ok and #r.runs == 1 and #r.answers == 0
        and warns(r) == 1 and note(r, WARN, KEEP) ~= nil, runs_of(r) .. " " .. said(r))
    -- another core_path for the same file is another install: told once too
    P.core_path = "$HOME/lab/bin/jupynvim-core"
    r = deploy()
    chk("D37 another core_path for that file: its own WARN, once", r.ok and #r.runs == 1 and #r.answers == 0
        and note(r, WARN, KEEP) ~= nil, runs_of(r) .. " " .. said(r))
    r = deploy()
    chk("D37 another core_path for that file: then no notice", r.ok and #r.runs == 1 and #r.notes == 0, said(r))
    P.core_path = "~/lab/bin/jupynvim-core"
    stays("D37 another core_path")
    -- the same alias and core_path on another host is another install too
    P.host = "u@fake2.invalid"
    r = deploy()
    P.host = HOST0
    chk("D37 another host for the alias: its own WARN", r.ok and #r.runs == 1 and #r.answers == 0
        and note(r, WARN, KEEP) ~= nil, runs_of(r) .. " " .. said(r))
    -- the file is there but cannot run: the remote has no backend, so this
    -- stays the refusal it is
    clear_record()
    vim.fn.setfperm(RO .. "/jupynvim-core", "rw-r--r--")
    r = deploy()
    chk("D37 a file that cannot run: the ERROR", note(r, ERROR, "jupynvim: fake refused the backend: could not write ")
        and not note(r, WARN, "it keeps its backend"), said(r))
    -- the short form, said by a new Neovim
    vim.fn.setfperm(RO .. "/jupynvim-core", "rwxr-xr-x")
    told_none()
    vim.o.columns = 50
    r = deploy()
    vim.o.columns = 200
    chk("D37 at 50 columns: the short form", note(r, WARN, "jupynvim: fake: core_path not writable") ~= nil, said(r))
    -- a directory that can be written, and bytes that cannot (a home over
    -- its quota): the upload's own keep, told once by the same rule
    vim.fn.setfperm(RO, "rwxr-xr-x")
    told_none()
    vim.env.JNV_FAKE_UPLOAD_KEEP = "1"
    r = deploy()
    chk("D37 the upload's keep: the probe and the upload, which answered keep", r.ok and #r.runs == 2
        and tostring(r.answer):find("^jnv%-deploy keep could not write ") ~= nil, runs_of(r) .. " " .. tostring(r.answer))
    chk("D37 the upload's keep: one WARN, no ERROR", warns(r) == 1 and note(r, WARN, KEEP) ~= nil
        and not note(r, ERROR, ""), said(r))
    local n0 = logged(UPLOAD_KEEP_LOG)
    r = deploy()
    vim.env.JNV_FAKE_UPLOAD_KEEP = nil
    chk("D37 the upload's keep on the next connect: the same two channels, no WARN, the log has it", r.ok
        and #r.runs == 2 and warns(r) == 0 and logged(UPLOAD_KEEP_LOG) == n0 + 1, runs_of(r) .. " " .. said(r))
    stays("D37 the upload's keep")
  end)
  vim.env.JNV_FAKE_UPLOAD_KEEP = nil
  P.host = HOST0
  if RO then vim.fn.setfperm(RO, "rwxr-xr-x") end
  vim.o.columns = 200
  P.core_path = CORE0
  for k in pairs(J._deploy_kept_told or {}) do J._deploy_kept_told[k] = nil end
  clear_record()
  assert(ok, err)
end)

-- ── D38 what a killed upload left beside core_path ──────────────────────
-- Only SIGKILL or a reboot leaves any, and each such upload leaves a file
-- of its own against a home quota.
case("D38 an old upload left beside core_path goes", function()
  local ok, err = pcall(function()
    local h = base_case("d38")
    local old = time_ago_days(2)
    local stale, stale_sig, young = remote_bin(h) .. ".up.4242", remote_bin(h) .. ".up.4242.sig", remote_bin(h) .. ".up.4243"
    for _, f in ipairs({ stale, stale_sig, young }) do write_file(f, "left\n") end
    uv.fs_utime(stale, old, old)
    uv.fs_utime(stale_sig, old, old)
    local r = deploy()
    chk("D38 the deploy goes up", r.ok and same_file(remote_bin(h), GOOD_BIN), said(r))
    chk("D38 one older than a day is gone, with its .sig", not exists(stale) and not exists(stale_sig))
    chk("D38 a younger one stays: a live upload could own it", exists(young))
    -- core_path's directory read as text: the glob is only the suffix
    h = base_case("d38-glob")
    P.core_path = "~/b*[1]/jupynvim-core"
    local mine, other = h .. "/b*[1]/jupynvim-core.up.1", h .. "/b1/jupynvim-core.up.1"
    write_file(mine, "left\n")
    write_file(other, "not this deploy's\n")
    uv.fs_utime(mine, old, old)
    uv.fs_utime(other, old, old)
    r = deploy()
    chk("D38 a glob character in the directory: its own goes up", r.ok and same_file(h .. "/b*[1]/jupynvim-core", GOOD_BIN), said(r))
    chk("D38 and its leftover goes", not exists(mine))
    chk("D38 and a directory the glob would match is left alone", exists(other))
  end)
  P.core_path = CORE0
  clear_record()
  assert(ok, err)
end)

-- ── D39 a download a Ctrl-C stopped ─────────────────────────────────────
-- vim.fn.system leaves -2 in v:shell_error. That says nothing of the host:
-- the next connect tries again, whichever of the two requests it stopped.
-- A Ctrl-C at the probe is the same, and says what it stopped. (signing_screen
-- G15 and G16 press a real Ctrl-C.)
case("D39 a download a Ctrl-C stopped is not remembered", function()
  local before = vim.deepcopy(J._release_dl_failed or {})
  local real_c, real_wait = Install._curl, vim.wait
  local function note_levels(r, level)
    return vim.tbl_filter(function(n) return n.level == level end, r.notes)
  end
  local ok, err = pcall(function()
    local h = base_case("d39")
    local stopped = 0
    ---@diagnostic disable-next-line: duplicate-set-field
    Install._curl = function()
      stopped = stopped + 1
      return "", false, -2, true
    end
    local r = deploy()
    Install._curl = real_c
    chk("D39 one try, and the remote keeps OLD", stopped == 1 and read_file(remote_bin(h)) == "OLD\n", stopped)
    chk("D39 its WARN", note(r, WARN, "jupynvim: fake: download interrupted; the next connect retries"), said(r))
    chk("D39 nothing is left in the cache", #cache_files() == 0, vim.inspect(cache_files()))
    chk("D39 nothing is remembered", vim.deep_equal(J._release_dl_failed or {}, before),
        vim.inspect(J._release_dl_failed))
    r = deploy()
    chk("D39 the next connect downloads and goes up", r.ok and #r.curls == 2 and same_file(remote_bin(h), GOOD_BIN), said(r))

    -- the same during the .sig's download, once the asset came
    h = base_case("d39-sig")
    stopped = 0
    ---@diagnostic disable-next-line: duplicate-set-field
    Install._curl = function(args)
      if not args[#args]:find("%.sig$") then return real_c(args) end
      stopped = stopped + 1
      return "", false, -2, true
    end
    r = deploy()
    Install._curl = real_c
    chk("D39 the .sig: one try, and the remote keeps OLD", stopped == 1 and read_file(remote_bin(h)) == "OLD\n", stopped)
    chk("D39 the .sig: the same WARN, and no refusal", note(r, WARN, "jupynvim: fake: download interrupted; the next connect retries")
        and not note(r, ERROR, ""), said(r))
    chk("D39 the .sig: nothing is left in the cache", #cache_files() == 0, vim.inspect(cache_files()))
    chk("D39 the .sig: nothing is remembered", vim.deep_equal(J._release_dl_failed or {}, before),
        vim.inspect(J._release_dl_failed))
    r = deploy()
    chk("D39 the .sig: the next connect downloads and goes up", r.ok and #r.curls == 2 and same_file(remote_bin(h), GOOD_BIN), said(r))

    -- at the probe: the wait for its ssh ends the way a Ctrl-C ends it
    h = base_case("d39-probe")
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.wait = function(ms, ...)
      local last = spawned[#spawned]
      if type(last) == "table" and table.concat(last, " "):find(" jnv-probe ", 1, true) then
        vim.wait = real_wait
        return false, -2
      end
      return real_wait(ms, ...)
    end
    r = deploy()
    vim.wait = real_wait
    chk("D39 the probe: one WARN that says so, no ERROR", r.ok and #note_levels(r, WARN) == 1
        and note(r, WARN, "jupynvim: fake: remote check interrupted; the next connect retries") ~= nil
        and not note(r, ERROR, ""), said(r))
    chk("D39 the probe: the remote keeps OLD, no record", read_file(remote_bin(h)) == "OLD\n" and record() == nil)
    -- at 50 columns its short form fits whole, for an alias of this length
    vim.o.columns = 50
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.wait = function(ms, ...)
      local last = spawned[#spawned]
      if type(last) == "table" and table.concat(last, " "):find(" jnv-probe ", 1, true) then
        vim.wait = real_wait
        return false, -2
      end
      return real_wait(ms, ...)
    end
    r = deploy()
    vim.wait = real_wait
    local room = vim.v.echospace
    vim.o.columns = 200
    chk("D39 the probe at 50 columns: the short form, whole", r.notes[#r.notes] ~= nil
        and r.notes[#r.notes].msg == "jupynvim: fake: check interrupted"
        and #r.notes[#r.notes].msg <= room, said(r))
    r = deploy()
    chk("D39 the probe: the next connect goes up", r.ok and same_file(remote_bin(h), GOOD_BIN), said(r))
    -- a Ctrl-C during the check of the cached release, right before the
    -- upload (vim.system's wait kills ssh-keygen as it does at the limit)
    h = new_home("d39-check")
    clear_record()
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.wait = function(ms, ...)
      local last = spawned[#spawned]
      if is_keygen(last) and table.concat(last, " "):find("jupynvim-release", 1, true) then
        vim.wait = real_wait
        return false, -2
      end
      return real_wait(ms, ...)
    end
    r = deploy()
    vim.wait = real_wait
    chk("D39 the check: one WARN that says so, no ERROR", r.ok and #note_levels(r, WARN) == 1
        and note(r, WARN, "jupynvim: fake: signature check interrupted; the next connect retries") ~= nil
        and not note(r, ERROR, ""), said(r))
    chk("D39 the check: the remote keeps OLD, no record", read_file(remote_bin(h)) == "OLD\n" and record() == nil)
    r = deploy()
    chk("D39 the check: the next connect goes up", r.ok and same_file(remote_bin(h), GOOD_BIN), said(r))
  end)
  Install._curl = real_c
  vim.wait = real_wait
  vim.o.columns = 200
  clear_record()
  assert(ok, err)
end)

-- ── D50 bounded inputs: a long ~name, a FIFO where a file is kept ───────
-- Nothing a profile or a kept file holds may stop Neovim. The remote's check
-- of a ~name runs one character at a time, in time that grows with the
-- square of its length under most shells, so a name of more than 256
-- characters is refused before it: the longest core_path the deploy takes
-- (4096 bytes) answers like any name the remote has no user for. And every
-- file the deploy keeps in Neovim's cache dir, or is pointed at, is read
-- only when it is a regular file: a FIFO at deployed.json reads as no
-- record and the next deploy's record replaces it, a local_core at a FIFO
-- points at no file, and the version of a build is read from a file only.
-- Each call runs in a Neovim of its own under a 20 s alarm, with its own
-- XDG dirs, so a call that hangs is a FAIL and not a spec that never ends.
case("D50 a long ~name and a FIFO where a file is kept never stop Neovim", function()
  local CHILD = tmp .. "/d50-child.lua"
  write_file(CHILD, [==[
local a = vim.json.decode(assert(io.open(vim.env.JNV_D50_ARGS, "rb")):read("*a"))
package.path = a.repo .. "/lua/?.lua;" .. a.repo .. "/lua/?/init.lua;" .. package.path
local uv = vim.uv
vim.o.columns = 200   -- the notices whole, as in the spec itself
local J = require("jupynvim")
local Install = require("jupynvim.backend.install")
local RPC = require("jupynvim.rpc")
J._plugin_root = function() return a.plug end
J._cross_build_cmd = function() return { "false" } end
RPC.spawn = function()
  return { job = 1, on = function() end, stop = function() end, request = function() end,
    notify = function() end, call_sync = function() return "no tty in headless test" end }
end
J.config = J.config or {}
J.config.remote = { fake = a.profile }
local notes = {}
vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end
local out = { steps = {}, cache = vim.fn.stdpath("cache"), log = require("jupynvim.log").path() }
local function shown(ok, v) return not ok and ("error: " .. tostring(v)) or v == nil and "nil" or v end
for _, step in ipairs(a.steps) do
  local r = { step = step }
  local t0 = uv.hrtime()
  if step == "record" then
    r.value = shown(pcall(J._deploy_record_get, "fake", a.profile.host, a.profile.core_path))
  elseif step == "deploy" then
    notes = {}
    J.clients.fake = nil
    J._binary_verified = J._binary_verified or {}
    J._binary_verified.fake = nil
    local ok, err = pcall(J.client_for, "fake")
    r.ok, r.err, r.notes = ok, not ok and tostring(err) or nil, notes
  elseif step == "version" then
    r.value = shown(pcall(J._artifact_version, a.fifo))
  elseif step == "sig_body" then
    local ok, body, why = pcall(Install.sig_body, a.fifo)
    r.value, r.why = shown(ok, body), why
  end
  r.ms = (uv.hrtime() - t0) / 1e6
  out.steps[#out.steps + 1] = r
end
local f = assert(io.open(a.out, "wb"))
f:write(vim.json.encode(out))
f:close()
vim.cmd("qa!")
]==])
  local n = 0
  -- One child: `steps` run in order with profile `profile`, a fresh remote
  -- home and XDG dirs of its own; `before(xdg)` sets the dirs up first (it
  -- may change `profile`, and what it returns is the FIFO the version and
  -- sig_body steps read). Returns what it wrote (nil when the alarm stopped
  -- it), how it ended, the remote's home, the ssh commands it ran and its
  -- XDG dir.
  local function child(name, profile, steps, before)
    n = n + 1
    local xdg = ("%s/d50-xdg/%02d-%s"):format(tmp, n, name)
    vim.fn.mkdir(xdg .. "/cache/nvim/jupynvim", "p")
    vim.fn.mkdir(xdg .. "/state", "p")
    local h = new_home("d50-" .. name)
    local sshlog, out, args = xdg .. "/ssh.log", xdg .. "/out.json", xdg .. "/args.json"
    write_file(sshlog, "")
    local fifo = before and before(xdg) or nil
    write_file(args, vim.json.encode({ repo = REPO, plug = PLUG, profile = profile, steps = steps, out = out, fifo = fifo }))
    local t0 = uv.hrtime()
    local res = real_system({ "perl", "-e", "alarm 20; exec @ARGV", vim.v.progpath, "--headless", "-u", "NONE", "-n",
      "-c", "luafile " .. CHILD, "-c", "cquit 3" }, { text = true, env = {
        XDG_CACHE_HOME = xdg .. "/cache", XDG_STATE_HOME = xdg .. "/state", JNV_D50_ARGS = args,
        JNV_FAKE_HOME = h, JNV_FAKE_SSH_LOG = sshlog, JUPYNVIM_RELEASE_BASE = "file://" .. GOOD,
        PATH = FAKEBIN .. ":" .. PATH0 } }):wait(60000)
    local s = (uv.hrtime() - t0) / 1e9
    local ok, got = pcall(vim.json.decode, read_file(out) or "")
    local runs = {}
    for l in (read_file(sshlog) or ""):gmatch("[^\n]+") do
      if l:sub(1, 4) == "run " then runs[#runs + 1] = l end
    end
    local how = res.signal == 14 and ("stopped by its 20 s alarm after %.1f s"):format(s)
      or ("exit %s, signal %s, %.1f s: %s"):format(tostring(res.code), tostring(res.signal), s,
        vim.trim((res.stderr or "") .. (res.stdout or "")):sub(-300))
    return ok and type(got) == "table" and got or nil, how, h, runs, xdg
  end
  local function warned(st, text)
    for _, nn in ipairs(st and st.notes or {}) do
      if nn.level == WARN and nn.msg == text then return true end
    end
    return false
  end
  local function told(st)
    local t = {}
    for _, nn in ipairs(st and st.notes or {}) do t[#t + 1] = ("[%s] %s"):format(tostring(nn.level), nn.msg:sub(1, 120)) end
    return table.concat(t, " / ")
  end
  local HOST = "u@fake.invalid"

  -- (i) a ~name the remote has no user for, at every length the deploy takes
  local names = {
    { "a ~name of 4093 letters (a core_path of 4096 bytes, the longest taken)", "~" .. ("a"):rep(4093) .. "/x", 2000 },
    { "${JNV_UNSET:-~name} with 4079 letters (4096 bytes)", "${JNV_UNSET:-~" .. ("a"):rep(4079) .. "}/x", 2000 },
    { "a ~name of 257 letters, one over the cap", "~" .. ("a"):rep(257) .. "/x", 2000 },
    { "a ~name of 256 letters, checked one by one", "~" .. ("a"):rep(256) .. "/x", 2000 },
    { "a ~name of 32 letters", "~" .. ("jnvnouser"):rep(4):sub(1, 32) .. "/x", 1000 },
  }
  for _, c in ipairs(names) do
    local lim, lim_said = limit(c[3])
    local got, how, h, runs = child("name", { host = HOST, core_path = c[2] }, { "deploy" })
    local st = got and got.steps[1]
    chk(("D50 %s: the deploy says core_path does not resolve there within %g ms (%s; %s)"):format(c[1], c[3],
        st and ("%.0f ms"):format(st.ms) or "no answer", lim_said),
        st ~= nil and st.ok and warned(st, NORESOLVE) and st.ms <= lim, st and told(st) or how)
    chk(("D50 %s: one ssh command, the probe, and the remote keeps OLD"):format(c[1]),
        st ~= nil and #runs == 1 and runs[1]:find(" jnv-probe ", 1, true) ~= nil and read_file(remote_bin(h)) == "OLD\n",
        #runs .. " runs")
  end
  -- the probe's script itself, given a name longer than any core_path the
  -- deploy takes: the remote's sh answers at once (B27)
  for _, form in ipairs({ "~" .. ("a"):rep(4095) .. "/x", "${JNV_UNSET:-~" .. ("a"):rep(4095) .. "}/x" }) do
    local cmd = assert(J._probe_cmd("~/x"))
    local tail = " jnv-probe '~/x'"
    assert(cmd:sub(-#tail) == tail, "the probe's command line does not end with its core_path word")
    cmd = cmd:sub(1, #cmd - #tail) .. " jnv-probe '" .. form .. "'"
    local lim, lim_said = limit(1000)
    local t0 = uv.hrtime()
    local res = real_system({ "perl", "-e", "alarm 20; exec @ARGV", "/usr/bin/env", "-i", "HOME=" .. tmp, "PATH=/usr/bin:/bin",
      "/bin/sh", "-c", cmd }, { text = true }):wait(60000)
    local ms = (uv.hrtime() - t0) / 1e6
    chk(("D50 the probe's script, a ~name of 4095 letters (%s...): exit 3 and no jnv-path line within 1000 ms (%.0f ms; %s)")
        :format(form:sub(1, 14), ms, lim_said),
        res.code == 3 and res.signal == 0 and not (res.stdout or ""):find("jnv-path", 1, true) and ms <= lim,
        ("exit %s signal %s"):format(tostring(res.code), tostring(res.signal)))
  end

  -- (ii) a FIFO at deployed.json: no record, and the next deploy's record
  -- replaces it
  do
    local lim, lim_said = limit(1000)
    local fifo
    local got, how, h, _, xdg = child("record", { host = HOST, core_path = CORE0 }, { "record", "deploy", "record" },
      function(x)
        fifo = x .. "/cache/nvim/jupynvim/deployed.json"
        assert(sh('mkfifo "$1"', fifo).code == 0 and uv.fs_stat(fifo).type == "fifo", "mkfifo failed")
      end)
    local s1, s2, s3 = got and got.steps[1], got and got.steps[2], got and got.steps[3]
    chk("D50 a FIFO at deployed.json: the child's cache dir is the case's own, with the FIFO in it",
        got ~= nil and got.cache == xdg .. "/cache/nvim", got and got.cache or how)
    chk(("D50 a FIFO at deployed.json: no record, within 1000 ms (%s; %s)"):format(
        s1 and ("%.0f ms"):format(s1.ms) or "no answer", lim_said), s1 ~= nil and s1.value == "nil" and s1.ms <= lim,
        s1 and tostring(s1.value) or how)
    chk("D50 a FIFO at deployed.json: a good deploy then goes up", s2 ~= nil and s2.ok and same_file(remote_bin(h), GOOD_BIN),
        s2 and told(s2) or how)
    local st = uv.fs_stat(fifo)
    local okj, all = pcall(vim.json.decode, st and st.type == "file" and read_file(fifo) or "")
    chk("D50 a FIFO at deployed.json: after the deploy a regular file is there, with its record",
        st ~= nil and st.type == "file" and okj and type(all) == "table" and type(all.fake) == "table"
        and all.fake.sha == GOOD_SHA, st and st.type or "nothing there")
    chk("D50 a FIFO at deployed.json: and the record is read back", s3 ~= nil and type(s3.value) == "table"
        and s3.value.sha == GOOD_SHA, s3 and vim.inspect(s3.value) or how)
    local left = vim.fn.glob(vim.fs.dirname(fifo) .. "/deployed.json.*", false, true)
    chk("D50 a FIFO at deployed.json: no temp file is left beside it", #left == 0, table.concat(left, " "))
    local logged = 0
    for l in (read_file(got and got.log or "") or ""):gmatch("[^\n]+") do
      if l:find("deployed.json is a fifo, not a file", 1, true) then logged = logged + 1 end
    end
    chk("D50 a FIFO at deployed.json: the log names it, once", logged == 1, logged .. " lines")
  end

  -- (iii) a local_core at a FIFO points at no file
  do
    local lim, lim_said = limit(2000)
    -- a FIFO in the child's own XDG dir
    local function fifo_in(x)
      local fifo = x .. "/cache/a-fifo"
      assert(sh('mkfifo "$1"', fifo).code == 0 and uv.fs_stat(fifo).type == "fifo", "mkfifo failed")
      return fifo
    end
    local prof = { host = HOST, core_path = CORE0 }
    local got, how, h, runs = child("local", prof, { "deploy" }, function(x)
      prof.local_core = fifo_in(x)
    end)
    local st = got and got.steps[1]
    chk(("D50 a local_core at a FIFO: jupynvim: fake: local_core points at no file, within 2000 ms (%s; %s)"):format(
        st and ("%.0f ms"):format(st.ms) or "no answer", lim_said),
        st ~= nil and st.ok and warned(st, "jupynvim: fake: local_core points at no file") and st.ms <= lim,
        st and told(st) or how)
    chk("D50 a local_core at a FIFO: nothing is uploaded, no ssh command at all",
        st ~= nil and #runs == 0 and read_file(remote_bin(h)) == "OLD\n", #runs .. " runs")
    -- (iv) the version of a build, and a signature's body, are read from a file only
    lim, lim_said = limit(1000)
    got, how = child("version", { host = HOST, core_path = CORE0 }, { "version" }, fifo_in)
    local v = got and got.steps[1]
    chk(("D50 the version of a build at a FIFO: none, within 1000 ms (%s; %s)"):format(
        v and ("%.0f ms"):format(v.ms) or "no answer", lim_said), v ~= nil and v.value == "nil" and v.ms <= lim,
        v and tostring(v.value) or how)
    got, how = child("sigbody", { host = HOST, core_path = CORE0 }, { "sig_body" }, fifo_in)
    local b = got and got.steps[1]
    chk("D50 a signature at a FIFO: no signature, at once", b ~= nil and b.value == "nil" and b.why == "no signature"
        and b.ms <= lim, b and (tostring(b.value) .. " / " .. tostring(b.why)) or how)
  end
  set_base(GOOD)
end)

-- ── D40 a file the hash cannot read ─────────────────────────────────────
-- sha256_of gives nothing both when no tool can hash and when the file went,
-- as a cached release does for a moment while another Neovim replaces it:
-- the notice must not blame a tool this machine has.
case("D40 a release that went before it was hashed", function()
  local real_f, real_h = Install.fetch_signed, Install.sha256_of
  local ok, err = pcall(function()
    local h = base_case("d40")
    ---@diagnostic disable-next-line: duplicate-set-field
    Install.fetch_signed = function() return true end
    local r = deploy()
    Install.fetch_signed = real_f
    chk("D40 a file that went: its WARN, no error", r.ok and #r.notes == 1 and r.notes[1].level == WARN
        and r.notes[1].msg == "jupynvim: fake: the backend file went; the next connect retries", said(r))
    chk("D40 nothing went up, and no record", read_file(remote_bin(h)) == "OLD\n" and record() == nil)
    chk("D40 the log names the file", (read_file(Log.path()) or ""):find(
      " was gone when it came to be hashed, so nothing was uploaded", 1, true) ~= nil)
    r = deploy()
    chk("D40 the next connect goes up", r.ok and same_file(remote_bin(h), GOOD_BIN), said(r))
    -- a file that is there and no tool that hashes it
    h = base_case("d40-tool")
    ---@diagnostic disable-next-line: duplicate-set-field
    Install.sha256_of = function() return nil end
    r = deploy()
    Install.sha256_of = real_h
    chk("D40 no tool here: its WARN", #r.notes >= 1 and r.notes[#r.notes].level == WARN
        and r.notes[#r.notes].msg == "jupynvim: fake: no shasum or sha256sum here; backend not uploaded", said(r))
    chk("D40 no tool here: nothing went up", read_file(remote_bin(h)) == "OLD\n")
  end)
  Install.fetch_signed, Install.sha256_of = real_f, real_h
  clear_record()
  assert(ok, err)
end)

-- ── D43 what is at a cached path is no file ─────────────────────────────
-- Only a regular file is a cached release. A FIFO at the asset or at its .sig
-- would stop the read that comes next, with Neovim on it, past a Ctrl-C: the
-- release is downloaded in its place. A directory there cannot be replaced:
-- the could-not-store WARN says so, not that nothing here can hash it. And
-- :checkhealth, which asks what is cached, counts no FIFO. A cached file no
-- one can read is not the hashing tools' fault.
case("D43 what is at a cached path is no file", function()
  local ok, err = pcall(function()
    for _, at in ipairs({ CACHED .. ".sig", CACHED }) do
      local name = at == CACHED and "the asset" or "the .sig"
      local h = base_case("d43")
      clear_cache()
      vim.fn.mkdir(vim.fs.dirname(CACHED), "p")
      write_file(CACHED, read_file(GOOD_BIN))
      write_file(CACHED .. ".sig", "stale\n")
      os.remove(at)
      vim.fn.system({ "mkfifo", at })
      chk(("D43 a FIFO at %s is there"):format(name), vim.v.shell_error == 0 and uv.fs_stat(at).type == "fifo")
      local r = deploy()
      chk(("D43 a FIFO at %s: the release is downloaded and goes up"):format(name),
          r.ok and #r.curls == 2 and same_file(remote_bin(h), GOOD_BIN), said(r) .. " / " .. vim.inspect(r.curls))
      chk(("D43 a FIFO at %s: a file is there now"):format(name), uv.fs_stat(at).type == "file")
    end
    local h = base_case("d43-dir")
    clear_cache()
    vim.fn.mkdir(CACHED, "p")
    vim.fn.mkdir(CACHED .. ".sig", "p")
    local r = deploy()
    local want = "jupynvim: fake: could not store the backend download; see the log"
    chk("D43 a directory at both: the WARN says it could not be stored", note(r, WARN, want) == want, said(r))
    chk("D43 a directory at both: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n")
    -- every other file in place, so counting the FIFO would answer true
    base_case("d43-health")
    local other = RELDIR .. "/" .. TAG .. "/jupynvim-core-" .. OTHER_TRIPLE
    write_file(other, "the other arch\n")
    write_file(other .. ".sig", "its signature\n")
    write_file(CACHED .. ".sig", "a signature\n")
    vim.fn.system({ "mkfifo", CACHED })
    local cached = J._release_cached_for("fake", P)
    chk("D43 a FIFO at the asset, no record: :checkhealth does not count that file", cached == nil, tostring(cached))
    J._deploy_record_set("fake", HERE_ARCH, ("0"):rep(64), P.host, P.core_path)
    cached = J._release_cached_for("fake", P)
    chk("D43 a FIFO at the asset, a record of that arch: not cached", cached == false, tostring(cached))
    clear_record()
    -- a good cached asset no one can read
    if uv.getuid() == 0 then
      io.write("  skip D43 a cached asset at mode 000: root reads any file\n")
    else
      for _, c in ipairs({ { 200, "jupynvim: fake: cannot read the cached backend; backend not uploaded" },
                           { 50, "jupynvim: fake: backend unreadable" } }) do
        h = base_case("d43-000-" .. c[1])
        write_file(CACHED, read_file(GOOD_BIN))
        write_file(CACHED .. ".sig", read_file(rel_asset(GOOD, ASSET) .. ".sig"))
        uv.fs_chmod(CACHED, 0)
        vim.o.columns = c[1]
        local ok000, r000 = pcall(deploy)
        vim.o.columns = 200
        uv.fs_chmod(CACHED, 420)
        assert(ok000, r000)
        chk(("D43 a cached asset at mode 000, %d columns: the WARN says so"):format(c[1]),
            note(r000, WARN, c[2]) == c[2], said(r000))
        chk(("D43 a cached asset at mode 000, %d columns: nothing blames the hashing tools"):format(c[1]),
            not said(r000):find("no shasum", 1, true) and not said(r000):find("not hashed", 1, true), said(r000))
        chk(("D43 a cached asset at mode 000, %d columns: the remote keeps OLD"):format(c[1]),
            read_file(remote_bin(h)) == "OLD\n")
      end
    end
  end)
  if exists(CACHED) then uv.fs_chmod(CACHED, 420) end
  vim.o.columns = 200
  clear_record()
  clear_cache()
  for k in pairs(J._release_dl_failed or {}) do J._release_dl_failed[k] = nil end
  assert(ok, err)
end)

-- ── D44 a release host that fails, then comes back ──────────────────────
-- A failed release download is kept with its time. A connect that was not
-- asked for (an open, a search, the explorer's first use) within 60 s of
-- it spends no download and no channel on it, so a host that drops packets
-- holds the editor for curl's whole wait at most once a minute (B16); one
-- 60 s after it tries again, and :JupynvimConnect tries at once. A success
-- forgets the failure, and a failure again starts its 60 s anew. The host
-- is a stand-in curl first on PATH that fails as one out of reach does
-- (exit 7) until the file net-up exists, and then runs the real curl.
case("D44 a release host that fails, then comes back", function()
  local NETUP = tmp .. "/d44-net-up"
  local NET404 = tmp .. "/d44-net-404"
  local CURLDIR = tmp .. "/d44-curl"
  write_file(CURLDIR .. "/curl", ("#!/bin/sh\nif [ -e %s ]; then exec %s \"$@\"; fi\n"
    .. "if [ -e %s ]; then echo 'curl: (22) The requested URL returned error: 404' >&2; exit 22; fi\n"
    .. "echo 'curl: (7) Failed to connect to the release host: Connection refused' >&2\nexit 7\n"):format(
    vim.fn.shellescape(NETUP), vim.fn.shellescape(vim.fn.exepath("curl")), vim.fn.shellescape(NET404)))
  vim.fn.setfperm(CURLDIR .. "/curl", "rwxr-xr-x")
  os.remove(NETUP)
  local UPDATED = ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)
  local AGAIN_LOG = "a connect 60 s after the failure tries it again, :JupynvimConnect at once"
  local URL
  local function failed() return (J._release_dl_failed or {})[URL] end
  local function tries(r, url)
    return #vim.tbl_filter(function(u) return u == url end, r.curls)
  end
  local STUB_SPAWN, BROWSE0 = RPC.spawn, J.remote_browse
  local ok, err = pcall(function()
    local h = base_case("d44")
    vim.env.PATH = FAKEBIN .. ":" .. CURLDIR .. ":" .. PATH0
    URL = Install._release_base() .. "/" .. TAG .. "/" .. ASSET
    if J._release_dl_failed then J._release_dl_failed[URL] = nil end
    -- connect 1: the host is out of reach
    local r = deploy()
    chk("D44 connect 1: one try of the download, after the probe", #r.curls == 1 and tries(r, URL) == 1
        and #r.runs == 1, runs_of(r) .. " " .. vim.inspect(r.curls))
    chk("D44 connect 1: its WARN names the opt-ins, and the remote keeps OLD", note(r, WARN, DLFAIL) ~= nil
        and read_file(remote_bin(h)) == "OLD\n", said(r))
    local f1 = failed()
    chk("D44 connect 1: the failure is kept with curl's reason and its time", type(f1) == "table"
        and tostring(f1[1]):find("could not be downloaded", 1, true) ~= nil and type(f1.at) == "number"
        and math.abs(uv.now() - f1.at) < 10000, vim.inspect(f1))
    -- connect 2, within 60 s and not asked for
    local log0 = #(read_file(Log.path()) or "")
    r = deploy()
    local logged = (read_file(Log.path()) or ""):sub(log0 + 1)
    chk("D44 connect 2 within 60 s, not asked: no download, no channel (B16)", #r.curls == 0 and #r.runs == 0,
        runs_of(r) .. " " .. vim.inspect(r.curls))
    chk("D44 connect 2: one WARN, which names :JupynvimConnect", #r.notes == 1 and r.notes[1].level == WARN
        and r.notes[1].msg == DLFAIL_AGAIN, said(r))
    chk("D44 connect 2: the log says when it is tried again", logged:find(AGAIN_LOG, 1, true) ~= nil, logged:sub(-400))
    chk("D44 connect 2: a skip keeps the failure's time", type(failed()) == "table" and type(f1) == "table"
        and failed().at == f1.at, vim.inspect(failed()))
    -- the host is back, and connect 3 is :JupynvimConnect: at once
    write_file(NETUP, "")
    r = asked_deploy()
    chk("D44 connect 3, asked: at once one download of the release (and its .sig), the probe and the upload",
        tries(r, URL) == 1 and tries(r, URL .. ".sig") == 1 and #r.runs == 2 and same_file(remote_bin(h), GOOD_BIN),
        runs_of(r) .. " " .. vim.inspect(r.curls))
    chk("D44 connect 3: it says the backend was updated", note(r, INFO, UPDATED) ~= nil, said(r))
    chk("D44 connect 3: the failure is forgotten, and no flag and no mark is kept", failed() == nil
        and J._connect_asked == nil and J._connecting == nil,
        vim.inspect({ failed(), J._connect_asked, J._connecting }))
    -- a new failure, then 61 s later a connect not asked for
    os.remove(NETUP)
    clear_record(); clear_cache()
    h = new_home("d44-b")
    r = deploy()
    chk("D44 a new failure: tried once, its WARN", tries(r, URL) == 1 and note(r, WARN, DLFAIL) ~= nil, said(r))
    local f4 = failed()
    if type(f4) == "table" then f4.at = f4.at - 61000 end
    r = deploy()
    chk("D44 61 s after the failure a connect not asked tries again, after the probe", tries(r, URL) == 1
        and #r.runs == 1 and note(r, WARN, DLFAIL) ~= nil, runs_of(r) .. " " .. said(r))
    local f5 = failed()
    chk("D44 and that failure starts its 60 s anew", type(f5) == "table" and math.abs(uv.now() - f5.at) < 10000,
        vim.inspect(f5))
    r = deploy()
    chk("D44 so the connect after it skips again", #r.curls == 0 and #r.runs == 0 and note(r, WARN, DLFAIL_AGAIN) ~= nil,
        runs_of(r) .. " " .. said(r))
    -- the host answers, though not with the release (it publishes no such
    -- asset): the failure is forgotten, so the next connect asks again
    write_file(NET404, "")
    r = asked_deploy()
    chk("D44 a host that answers, asked: tried at once, it publishes no such asset", tries(r, URL) == 1
        and note(r, WARN, "jupynvim: fake: no signed v") ~= nil, said(r))
    chk("D44 and the failure is forgotten", failed() == nil, vim.inspect(failed()))
    r = deploy()
    chk("D44 so the next connect, not asked, asks the host again", tries(r, URL) == 1
        and note(r, WARN, "jupynvim: fake: no signed v") ~= nil, said(r))
    os.remove(NET404)
    -- a fresh failure, then the release is cached here (another Neovim's
    -- download): it goes up from the cache, with no download
    r = deploy()
    chk("D44 a fresh failure", tries(r, URL) == 1 and type(failed()) == "table", said(r))
    write_file(NETUP, "")
    vim.fn.mkdir(vim.fs.dirname(CACHED), "p")
    assert(uv.fs_copyfile(GOOD_BIN, CACHED))
    assert(uv.fs_copyfile(GOOD_BIN .. ".sig", CACHED .. ".sig"))
    os.remove(NETUP)
    clear_record()
    h = new_home("d44-c")
    r = deploy()
    chk("D44 then the release cached here: no download, it goes up from the cache", #r.curls == 0 and #r.runs == 2
        and same_file(remote_bin(h), GOOD_BIN) and note(r, INFO, UPDATED) ~= nil, runs_of(r) .. " " .. said(r))
    chk("D44 and that success forgets the failure", failed() == nil, vim.inspect(failed()))
    clear_record(); clear_cache()
    h = new_home("d44-d")
    r = deploy()
    chk("D44 a failure again, kept", tries(r, URL) == 1 and type(failed()) == "table", said(r))
    -- D44-C. A deploy stopped short while a failed download is under 60 s
    -- old (the retry :JupynvimConnect asked for, stopped by a Ctrl-C at the
    -- download or at the probe) leaves the failure and its time as they
    -- were, so a connect that is not asked for would still skip: its line
    -- names :JupynvimConnect as what retries, and the next connect does
    -- skip. With the failure 61 s old, with the release cached here
    -- meanwhile, or with a build of your own to upload, the next connect
    -- does retry, and the line says so.
    do
      local real_c, real_wait = Install._curl, vim.wait
      -- the next download ends as a Ctrl-C ends it
      local function ctrlc_download()
        ---@diagnostic disable-next-line: duplicate-set-field
        Install._curl = function(args)
          curls[#curls + 1] = args[#args]
          Install._curl = real_c
          return "", false, -2, true
        end
      end
      -- the wait for the next probe's ssh ends as a Ctrl-C ends it
      local function ctrlc_probe()
        local n = #spawned
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.wait = function(ms, ...)
          local last = spawned[#spawned]
          if #spawned > n and type(last) == "table" and table.concat(last, " "):find(" jnv-probe ", 1, true) then
            vim.wait = real_wait
            return false, -2
          end
          return real_wait(ms, ...)
        end
      end
      -- the one WARN of R is exactly LINE
      local function warned(rr, line)
        local warns = vim.tbl_filter(function(n) return n.level == WARN end, rr.notes)
        return #warns == 1 and warns[1].msg == line and not note(rr, ERROR, "")
      end
      local okc2, cerr2 = pcall(function()
        local f0 = failed()
        local at0 = type(f0) == "table" and f0.at or nil
        local function unchanged() return failed() == f0 and type(f0) == "table" and f0.at == at0 end
        ctrlc_download()
        local rc = asked_deploy()
        Install._curl = real_c
        chk("D44-C within 60 s of a failure, an asked deploy stopped by a Ctrl-C at the download: one try, and its line"
            .. " names :JupynvimConnect as what retries", tries(rc, URL) == 1
            and warned(rc, "jupynvim: fake: download interrupted; :JupynvimConnect retries"), said(rc))
        chk("D44-C and the failure and its time are as they were", unchanged(), vim.inspect(failed()))
        rc = deploy()
        chk("D44-C so the next deploy, not asked, skips: no download, no channel, the WARN that names :JupynvimConnect",
            #rc.curls == 0 and #rc.runs == 0 and warned(rc, DLFAIL_AGAIN), runs_of(rc) .. " " .. said(rc))
        ctrlc_probe()
        rc = asked_deploy()
        vim.wait = real_wait
        chk("D44-C the same stopped at the probe: no download, and its line names :JupynvimConnect as what retries",
            #rc.curls == 0 and warned(rc, "jupynvim: fake: remote check interrupted; :JupynvimConnect retries"),
            said(rc))
        chk("D44-C and the failure and its time are as they were", unchanged(), vim.inspect(failed()))
        rc = deploy()
        chk("D44-C so the next deploy, not asked, skips again", #rc.curls == 0 and #rc.runs == 0
            and warned(rc, DLFAIL_AGAIN), runs_of(rc) .. " " .. said(rc))
        -- at 50 columns the short forms stand
        vim.o.columns = 50
        ctrlc_download()
        rc = asked_deploy()
        Install._curl = real_c
        local room = vim.v.echospace
        local last = rc.notes[#rc.notes] or {}
        chk("D44-C at 50 columns, stopped at the download: the short form, whole",
            last.msg == "jupynvim: fake: download interrupted" and #last.msg <= room, said(rc))
        ctrlc_probe()
        rc = asked_deploy()
        vim.wait = real_wait
        last = rc.notes[#rc.notes] or {}
        chk("D44-C at 50 columns, stopped at the probe: the short form, whole",
            last.msg == "jupynvim: fake: check interrupted" and #last.msg <= room, said(rc))
        vim.o.columns = 200
        -- the same stopped before the probe, at the check of what can
        -- verify signatures here
        local real_ready = Install.sig_ready
        ---@diagnostic disable-next-line: duplicate-set-field
        Install.sig_ready = function() return false, "ssh-keygen was interrupted" end
        rc = asked_deploy()
        Install.sig_ready = real_ready
        chk("D44-C the same stopped at the signature check: no download, and its line names :JupynvimConnect as what"
            .. " retries", #rc.curls == 0 and unchanged()
            and warned(rc, "jupynvim: fake: signature check interrupted; :JupynvimConnect retries"), said(rc))
        -- the release cached here meanwhile (another Neovim's download):
        -- the next connect goes up from the cache, and the line says so
        vim.fn.mkdir(vim.fs.dirname(CACHED), "p")
        assert(uv.fs_copyfile(GOOD_BIN, CACHED))
        assert(uv.fs_copyfile(GOOD_BIN .. ".sig", CACHED .. ".sig"))
        ctrlc_probe()
        rc = deploy()
        vim.wait = real_wait
        chk("D44-C with the release cached here meanwhile, a deploy stopped at the probe says the next connect retries",
            unchanged() and warned(rc, "jupynvim: fake: remote check interrupted; the next connect retries"), said(rc))
        clear_cache()
        -- a build of your own to upload needs no download
        P.local_core = GOOD_BIN
        ctrlc_probe()
        rc = deploy()
        vim.wait = real_wait
        P.local_core = nil
        chk("D44-C with a build of your own to upload (local_core), a deploy stopped at the probe says the next connect"
            .. " retries", unchanged()
            and warned(rc, "jupynvim: fake: remote check interrupted; the next connect retries"), said(rc))
        -- the failure 61 s old: a connect not asked for tries again
        if type(f0) == "table" then
          f0.at = f0.at - 61000
          at0 = f0.at
        end
        ctrlc_download()
        rc = deploy()
        Install._curl = real_c
        chk("D44-C with the failure 61 s old, a deploy not asked stopped at the download says the next connect retries",
            tries(rc, URL) == 1 and warned(rc, "jupynvim: fake: download interrupted; the next connect retries")
            and unchanged(), said(rc))
        rc = deploy()
        chk("D44-C and the one after it tries once", tries(rc, URL) == 1 and note(rc, WARN, DLFAIL) ~= nil
            and type(failed()) == "table", vim.inspect(rc.curls) .. " " .. said(rc))
        -- Another arch's download of the same release is held back (a
        -- second remote of the other arch). This remote's release comes,
        -- and its file is gone before it is hashed: nothing is cached now,
        -- so a connect that is not asked for skips, and the line says so.
        local URL_OTHER = Install._release_base() .. "/" .. TAG .. "/jupynvim-core-" .. OTHER_TRIPLE
        local real_f = Install.fetch_signed
        J._release_dl_failed[URL_OTHER] = { "the other arch's download failed", at = uv.now() }
        ---@diagnostic disable-next-line: duplicate-set-field
        Install.fetch_signed = function() return true end
        rc = asked_deploy()
        Install.fetch_signed = real_f
        chk("D44-C a release whose file went before it was hashed, another arch's download held back: its line names"
            .. " :JupynvimConnect as what retries",
            warned(rc, "jupynvim: fake: the backend file went; :JupynvimConnect retries"), said(rc))
        rc = deploy()
        chk("D44-C and the next deploy, not asked, does skip", #rc.curls == 0 and #rc.runs == 0
            and warned(rc, DLFAIL_AGAIN), runs_of(rc) .. " " .. said(rc))
        -- An upload has its release cached here, so whatever is held back
        -- the next connect retries it: its line says so, and that connect
        -- goes up.
        vim.fn.mkdir(vim.fs.dirname(CACHED), "p")
        assert(uv.fs_copyfile(GOOD_BIN, CACHED))
        assert(uv.fs_copyfile(GOOD_BIN .. ".sig", CACHED .. ".sig"))
        local n = #spawned
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.wait = function(ms, ...)
          local last = spawned[#spawned]
          if #spawned > n and type(last) == "table" and last[4] == "jnv-upload" then
            vim.wait = real_wait
            return false, -2
          end
          return real_wait(ms, ...)
        end
        rc = deploy()
        vim.wait = real_wait
        chk("D44-C an upload stopped by a Ctrl-C, another arch's download held back: its line says the next connect"
            .. " retries", type(J._release_dl_failed[URL_OTHER]) == "table"
            and warned(rc, "jupynvim: fake: upload interrupted; the next connect retries"), said(rc))
        -- (the stand-in ends only this side: what the fake remote had
        -- begun may still finish, and then that deploy finds the release
        -- there and records it with no upload of its own)
        rc = deploy()
        chk("D44-C and the next deploy, not asked, does not skip: no WARN, and the remote holds the release, recorded",
            rc.ok and not note(rc, WARN, "") and not note(rc, ERROR, "") and same_file(remote_bin(h), GOOD_BIN)
            and record() ~= nil, runs_of(rc) .. " " .. said(rc))
        J._release_dl_failed[URL_OTHER] = nil
      end)
      Install._curl, vim.wait = real_c, real_wait
      vim.o.columns = 200
      P.local_core = nil
      for k in pairs(J._release_dl_failed or {}) do
        if k ~= URL then J._release_dl_failed[k] = nil end
      end
      clear_cache()
      clear_record()
      assert(okc2, cerr2)
    end
    -- :JupynvimConnect on a live master: while the explorer opens (a
    -- stand-in here, which asks for the backend as the explorer's first
    -- listing does) the start is marked as the command's, so its deploy
    -- tries the download at once; after the command the mark is gone, and
    -- a deploy that follows was not asked for
    local browse, seen = J.remote_browse, "not called"
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function(alias)
      seen = J._connecting and J._connecting.alias
      pcall(J.client_for, alias)
    end
    notes, curls = {}, {}
    local okc, cerr = pcall(J.connect, "fake")
    J.remote_browse = browse
    local rlive = { notes = notes, curls = curls }
    chk("D44 :JupynvimConnect on a live master: while the explorer opens the start is marked, and after the command"
        .. " the mark is gone and no flag is kept", okc and seen == "fake" and J._connecting == nil
        and J._connect_asked == nil, tostring(cerr) .. " " .. tostring(seen) .. " " .. vim.inspect(J._connecting))
    chk("D44 and the start it leads to tries the download at once", tries(rlive, URL) == 1
        and note(rlive, WARN, DLFAIL) ~= nil, vim.inspect(rlive.curls) .. " " .. said(rlive))
    r = deploy()
    chk("D44 and a deploy after the command was not asked for: it skips", #r.curls == 0 and #r.runs == 0
        and note(r, WARN, DLFAIL_AGAIN) ~= nil, runs_of(r) .. " " .. said(r))
    -- only the alias the command names: a start for another remote made
    -- while the command runs (the explorer's stand-in makes one first) was
    -- not asked for, and skips the same release's failed download
    J.config.remote.fake2 = { host = "u@fake2.invalid", core_path = "~/.local/bin/jnv-fake2/jupynvim-core" }
    local other = {}
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function(alias)
      local c0 = #curls
      other.ok = pcall(J.client_for, "fake2")
      other.curls = #curls - c0
      other.skip = note({ notes = notes }, WARN, "jupynvim: fake2: backend download failed; :JupynvimConnect retries")
      pcall(J.client_for, alias)
    end
    notes, curls = {}, {}
    okc, cerr = pcall(J.connect, "fake")
    J.remote_browse = browse
    rlive = { notes = notes, curls = curls }
    chk("D44 a start for another remote while the command runs was not asked for: it skips, and the command's own"
        .. " start tries once", okc and other.ok == true and other.curls == 0 and other.skip ~= nil
        and tries(rlive, URL) == 1, tostring(cerr) .. " " .. vim.inspect(other) .. " " .. said(rlive))
    J.clients.fake2, J.config.remote.fake2 = nil, nil
    if J._binary_verified then J._binary_verified.fake2 = nil end
    if J._dl_failed_for then J._dl_failed_for.fake2 = nil end
    pcall(J._deploy_record_clear, "fake2")
    -- an error of the explorer is the command's error still, after the
    -- start the command then makes itself, and the mark is gone
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function() error("the explorer could not open", 0) end
    notes, curls = {}, {}
    okc, cerr = pcall(J.connect, "fake")
    J.remote_browse = browse
    chk("D44 an error of the explorer at the command is the command's error, the command has made its start, and the"
        .. " mark is gone", not okc and tostring(cerr):find("the explorer could not open", 1, true) ~= nil
        and tries({ curls = curls }, URL) == 1 and J._connecting == nil,
        tostring(okc) .. " " .. tostring(cerr) .. " " .. vim.inspect(curls) .. " " .. vim.inspect(J._connecting))
    -- a start the command cannot make (the spawn fails) is logged, and the
    -- command does not fail
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function() end
    ---@diagnostic disable-next-line: duplicate-set-field
    RPC.spawn = function() error("jupynvim: spawn failed: no such file", 0) end
    local logc = #(read_file(Log.path()) or "")
    okc, cerr = pcall(J.connect, "fake")
    RPC.spawn, J.remote_browse = STUB_SPAWN, browse
    local loggedc = (read_file(Log.path()) or ""):sub(logc + 1)
    chk("D44 a start the command cannot make is logged, the command does not fail, and the mark is gone", okc
        and J._connecting == nil
        and loggedc:find("remote fake: no backend at connect: jupynvim: spawn failed: no such file", 1, true) ~= nil,
        tostring(cerr) .. " " .. vim.inspect(J._connecting) .. " " .. loggedc:sub(-300))
    J.clients.fake = nil
    -- with no master yet the command opens the login and keeps nothing for
    -- the deploy after it: no flag, and no mark while the login waits
    local MASTER = tmp .. "/d44-master"
    os.remove(MASTER)
    vim.env.JNV_FAKE_MASTER = MASTER
    local before = vim.api.nvim_get_current_win()
    local okn, nerr = pcall(J.connect, "fake")
    local w = vim.api.nvim_get_current_win()
    local b = vim.api.nvim_win_get_buf(w)
    local job = w ~= before and vim.b[b].terminal_job_id or nil
    chk("D44 a connect with no master yet keeps no mark while the login waits", okn and job ~= nil
        and J._connecting == nil and J._connect_asked == nil,
        tostring(nerr) .. " " .. tostring(job) .. " " .. vim.inspect({ J._connecting, J._connect_asked }))
    if job then stop_login(job, b) end
    vim.cmd("stopinsert")
    -- the auth's exit says it failed, scheduled: said here, not in the
    -- next case
    local flushed = false
    vim.schedule(function() flushed = true end)
    vim.wait(2000, function() return flushed end, 5)
    if w ~= before and vim.api.nvim_win_is_valid(w) and #vim.api.nvim_list_wins() > 1 then
      pcall(vim.api.nvim_win_close, w, true)
    end
    if w ~= before and vim.api.nvim_buf_is_valid(b) then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    -- After a failed download the remote's older backend answered and ran;
    -- then the ssh master died (the laptop slept) and took that backend
    -- along. With the host back, :JupynvimConnect authenticates again, and
    -- the explorer's first use after it deploys: the download is tried at
    -- once, and no flag and no mark is kept. Then the same with that backend still
    -- running (its own connection outlived the master's check): the connect
    -- restarts it, as it does on a live master, so the download is tried at
    -- once there too. The real backend of this tree answers the ping.
    local REAL_CORE = REPO .. "/core/target/release/jupynvim-core"
    chk("D44 the real backend is built, for the rows of a backend that answered",
        vim.fn.executable(REAL_CORE) == 1, REAL_CORE)
    -- a fresh remote whose core_path holds the real backend, a connect with
    -- the master up whose download fails, and a ping that backend answers
    -- (SLURM, when given: the word :JupynvimUseJob leaves in front of it.
    -- ANSWERS: the host is not out of reach but answers that it publishes
    -- no such asset, so nothing is remembered.)
    local function answered(name, slurm, answers)
      os.remove(NETUP)
      os.remove(NET404)
      if answers then write_file(NET404, "") end
      clear_record(); clear_cache()
      local hb = new_home(name)
      os.remove(remote_bin(hb))
      assert(uv.fs_copyfile(REAL_CORE, remote_bin(hb)))
      vim.fn.setfperm(remote_bin(hb), "rwxr-xr-x")
      if J._release_dl_failed then J._release_dl_failed[URL] = nil end
      write_file(MASTER, "")
      J.clients.fake = nil
      J._binary_verified = {}
      J._slurm_cache = slurm and { fake = slurm } or {}
      notes, curls = {}, {}
      RPC.spawn = orig_spawn
      -- as the start :JupynvimConnect leads to: its deploy is asked for
      J._connecting = { alias = "fake" }
      local okb, cb = pcall(J.client_for, "fake")
      J._connecting = nil
      RPC.spawn = STUB_SPAWN
      local perr, pong
      if okb then perr, pong = cb:call_sync("ping", {}, 10000) end
      local good = okb and pong == "pong" and tries({ curls = curls }, URL) == 1
      if answers then
        good = good and note({ notes = notes }, WARN, "jupynvim: fake: no signed v") ~= nil and failed() == nil
      else
        good = good and note({ notes = notes }, WARN, DLFAIL) ~= nil and type(failed()) == "table"
      end
      return hb, okb and cb or nil, good,
        ("%s %s %s %s"):format(tostring(cb), tostring(perr), vim.inspect(curls), said({ notes = notes }))
    end
    -- :JupynvimConnect with no master up: the auth terminal, the password
    -- typed once it asks, then the explorer, stubbed to do what it does
    -- first, client_for. What that connect did, from the auth on.
    -- REAL: the backend that first use starts is a real one. DURING, when
    -- given, runs while the password prompt waits.
    local function reauth(real, during)
      os.remove(MASTER)
      local browse, browsed = J.remote_browse, false
      ---@diagnostic disable-next-line: duplicate-set-field
      J.remote_browse = function(alias)
        browsed = true
        if real then RPC.spawn = orig_spawn end
        pcall(J.client_for, alias)
        RPC.spawn = STUB_SPAWN
      end
      notes, curls = {}, {}
      local n0 = #log_lines()
      local win0 = vim.api.nvim_get_current_win()
      local okr, rerr = pcall(J.connect, "fake")
      local aw = vim.api.nvim_get_current_win()
      local ab = vim.api.nvim_win_get_buf(aw)
      local ajob = aw ~= win0 and vim.b[ab].terminal_job_id or nil
      local prompted = ajob ~= nil and vim.wait(10000, function()
        return table.concat(vim.api.nvim_buf_get_lines(ab, 0, -1, false), "\n"):find("password:", 1, true) ~= nil
      end, 20)
      if prompted and during then during() end
      if prompted then vim.fn.chansend(ajob, "pw\r") end
      vim.wait(15000, function() return browsed end, 20)
      vim.cmd("stopinsert")
      local fl = false
      vim.schedule(function() fl = true end)
      vim.wait(2000, function() return fl end, 5)
      J.remote_browse = browse
      if aw ~= win0 and vim.api.nvim_win_is_valid(aw) and #vim.api.nvim_list_wins() > 1 then
        pcall(vim.api.nvim_win_close, aw, true)
      end
      if aw ~= win0 and vim.api.nvim_buf_is_valid(ab) then pcall(vim.api.nvim_buf_delete, ab, { force = true }) end
      local runs, all = {}, log_lines()
      for i = n0 + 1, #all do
        if all[i]:sub(1, 4) == "run " then runs[#runs + 1] = all[i] end
      end
      return { ok = okr and prompted and browsed, err = tostring(rerr) .. " job=" .. tostring(ajob)
                 .. " prompted=" .. tostring(prompted) .. " browsed=" .. tostring(browsed),
               notes = notes, curls = curls, runs = runs }
    end
    local he, ce, goode, whye = answered("d44-e")
    chk("D44 a backend answered after a failed download", goode, whye)
    if ce and ce.pid then uv.kill(ce.pid, "sigkill") end
    vim.wait(10000, function() return ce == nil or ce.dead == true end, 10)
    local fle = false
    vim.schedule(function() fle = true end)
    vim.wait(2000, function() return fle end, 5)
    chk("D44 the master died and took it along: no backend is running, and with the failed download remembered its"
        .. " verify is cleared", ce ~= nil and ce.dead == true and J.clients.fake == nil
        and (J._binary_verified or {}).fake == nil,
        tostring(ce and ce.dead) .. " " .. tostring(J.clients.fake) .. " " .. tostring((J._binary_verified or {}).fake))
    write_file(NETUP, "")
    -- where the tree remembers each remote's home, the old backend could
    -- not say it (one that predates the path in fs_stat's reply)
    if J._remote_homes then J._remote_homes.fake = false end
    local ra = reauth()
    chk("D44 then, the host back, :JupynvimConnect authenticates again: at once one download of the release"
        .. " (and its .sig), the probe and the upload", ra.ok and tries(ra, URL) == 1 and tries(ra, URL .. ".sig") == 1
        and #ra.runs == 2 and same_file(remote_bin(he), GOOD_BIN),
        ra.err .. " " .. runs_of(ra) .. " " .. vim.inspect(ra.curls))
    chk("D44 and it says the backend was updated and forgets the failure, and no flag and no mark is kept",
        note(ra, INFO, UPDATED) ~= nil and failed() == nil and J._connect_asked == nil and J._connecting == nil,
        said(ra))
    if J._remote_homes then
      chk("D44 and the home the old backend could not say is asked of the new one",
          J._remote_homes.fake == nil, vim.inspect(J._remote_homes.fake))
    end
    local hf, cf, goodf, whyf = answered("d44-f")
    chk("D44 a backend answered after another failed download", goodf, whyf)
    write_file(NETUP, "")
    local rf = reauth()
    vim.wait(10000, function() return cf == nil or cf.dead == true end, 10)
    chk("D44 with that backend still running, :JupynvimConnect after the auth stops it, as on a live master",
        cf ~= nil and cf.stopping == true and cf.dead == true, tostring(cf and cf.stopping) .. " " .. rf.err)
    chk("D44 and the deploy after it tries the download at once, uploads and says the backend was updated, and no"
        .. " flag and no mark is kept", rf.ok and tries(rf, URL) == 1 and #rf.runs == 2
        and same_file(remote_bin(hf), GOOD_BIN) and note(rf, INFO, UPDATED) ~= nil and failed() == nil
        and J._connect_asked == nil and J._connecting == nil, runs_of(rf) .. " " .. said(rf))
    for _, c in ipairs({ ce, cf }) do
      if c and not c.dead then pcall(function() c:stop() end); vim.wait(10000, function() return c.dead end, 10) end
    end
    -- D44-A. A backend that answered after a failed download dies on its
    -- own while the ssh master lives (killed on the login node, a crash,
    -- its job ended). The next use of the backend, which nobody asked a
    -- deploy for, then deploys: within 60 s of the failure it skips the
    -- download and says so, after that it tries once. With no failure
    -- remembered for the alias the verify stands and a respawn spends no
    -- channel, and a backend stopped on purpose clears nothing.
    -- what is scheduled now has run
    local function flush()
      local fl = false
      vim.schedule(function() fl = true end)
      vim.wait(2000, function() return fl end, 5)
    end
    -- the backend C dies as a kill or a crash ends it; its exit and what
    -- that says have been handled
    local function killed(c)
      if c and c.pid then uv.kill(c.pid, "sigkill") end
      vim.wait(10000, function() return c == nil or c.dead == true end, 10)
      flush(); flush()
    end
    -- the failure is 61 s old
    local function aged()
      local f = failed()
      if type(f) == "table" then f.at = f.at - 61000 end
    end
    -- the next use of the backend (an open, a search): client_for, with the
    -- verify as the exit left it. What it tried, ran and said.
    local function use()
      J.clients.fake = nil
      notes, curls = {}, {}
      local n0 = #log_lines()
      local oku, uerr = pcall(J.client_for, "fake")
      flush()
      local runs, all = {}, log_lines()
      for i = n0 + 1, #all do
        if all[i]:sub(1, 4) == "run " then runs[#runs + 1] = all[i] end
      end
      J.clients.fake = nil
      return { ok = oku, err = tostring(uerr), notes = notes, curls = curls, runs = runs }
    end
    -- :JupynvimConnect that authenticates again deploys also when nothing
    -- is remembered: the host answered the first connect (no such asset),
    -- the remote's backend answered and then died with the master, its
    -- verify standing; the host now has the release
    local ho, co, goodo, whyo2 = answered("d44-o", nil, true)
    chk("D44 a backend answered after a connect the host answered (no such asset): nothing is remembered", goodo, whyo2)
    killed(co)
    chk("D44 the master died and took it along: with nothing remembered its verify stands", co ~= nil
        and co.dead == true and (J._binary_verified or {}).fake == true,
        tostring(co and co.dead) .. " " .. tostring((J._binary_verified or {}).fake))
    os.remove(NET404)
    write_file(NETUP, "")
    local ro = reauth()
    chk("D44 then :JupynvimConnect authenticates again: the deploy runs all the same, one download of the release, the"
        .. " probe and the upload, and it says the backend was updated, and no flag and no mark is kept", ro.ok
        and tries(ro, URL) == 1 and #ro.runs == 2 and same_file(remote_bin(ho), GOOD_BIN)
        and note(ro, INFO, UPDATED) ~= nil and J._connect_asked == nil and J._connecting == nil,
        ro.err .. " " .. runs_of(ro) .. " " .. said(ro))
    -- A use of the remote while the login waits. After a failed download
    -- the backend that answered died with the master; within 60 s the user
    -- types :JupynvimConnect, and while the password prompt waits goes back
    -- to a remote notebook and runs a cell: a start, which with no master
    -- can deploy nothing. The deploy at the login's end is asked for all
    -- the same: the download is tried at once.
    do
      local hx, cx, goodx, whyx = answered("d44-x")
      chk("D44 a use while the login waits: a backend answered after a failed download", goodx, whyx)
      killed(cx)
      write_file(NETUP, "")
      if J._remote_homes then J._remote_homes.fake = false end
      local used = { ran = false }
      local rx = reauth(false, function()
        used.ran = true
        used.curls0 = #curls
        J.clients.fake = nil
        used.ok, used.err = pcall(J.client_for, "fake")
        used.curls = #curls - used.curls0
        used.warned = note({ notes = notes }, WARN, "") ~= nil
      end)
      chk("D44 a use while the login waits: the use starts with no deploy (no master yet), and says nothing of one",
          used.ran and used.ok and used.curls == 0 and not used.warned,
          vim.inspect(used) .. " " .. said(rx))
      chk("D44 a use while the login waits, then the password: one try of the download (and its .sig), the probe and"
          .. " the upload", rx.ok and tries(rx, URL) == 1 and tries(rx, URL .. ".sig") == 1 and #rx.runs == 2
          and same_file(remote_bin(hx), GOOD_BIN), rx.err .. " " .. runs_of(rx) .. " " .. vim.inspect(rx.curls))
      chk("D44 a use while the login waits: it says the backend was updated and forgets the failure, and no line says"
          .. " :JupynvimConnect retries", note(rx, INFO, UPDATED) ~= nil and failed() == nil
          and said(rx):find(":JupynvimConnect retries", 1, true) == nil, said(rx))
      J.clients.fake = nil
    end
    -- (i) 61 s after the failure, the host back
    local hg, cg, goodg, whyg = answered("d44-g")
    chk("D44-A (i) a backend answered after a failed download", goodg, whyg)
    killed(cg)
    aged()
    write_file(NETUP, "")
    local ug = use()
    chk("D44-A (i) it died with the master alive; 61 s after the failure the next use, not asked, tries the download"
        .. " once (and its .sig), probes and uploads", cg ~= nil and cg.dead == true and ug.ok and tries(ug, URL) == 1
        and tries(ug, URL .. ".sig") == 1 and #ug.runs == 2 and same_file(remote_bin(hg), GOOD_BIN),
        ug.err .. " " .. runs_of(ug) .. " " .. vim.inspect(ug.curls))
    chk("D44-A (i) and it says the backend was updated and forgets the failure",
        note(ug, INFO, UPDATED) ~= nil and failed() == nil, said(ug))
    -- (ii) within 60 s of the failure
    local hh, ch, goodh, whyh = answered("d44-h")
    chk("D44-A (ii) a backend answered after a failed download", goodh, whyh)
    killed(ch)
    write_file(NETUP, "")
    local uh = use()
    chk("D44-A (ii) it died with the master alive; within 60 s of the failure the next use, not asked: no download and"
        .. " no deploy channel (B16), and the one WARN names :JupynvimConnect", ch ~= nil and ch.dead == true and uh.ok
        and #uh.curls == 0 and #uh.runs == 0 and #uh.notes == 1 and uh.notes[1].level == WARN
        and uh.notes[1].msg == DLFAIL_AGAIN and same_file(remote_bin(hh), REAL_CORE),
        runs_of(uh) .. " " .. vim.inspect(uh.curls) .. " " .. said(uh))
    -- another remote of the same arch, so the same release: its download
    -- fails (the host out of reach), or works
    J.config.remote.fake2 = { host = "u@fake2.invalid", core_path = "~/.local/bin/jnv-fake2/jupynvim-core" }
    local function other_remote(up)
      if up then write_file(NETUP, "") else os.remove(NETUP) end
      os.remove(NET404)
      J.clients.fake2 = nil
      J._binary_verified = J._binary_verified or {}
      J._binary_verified.fake2 = nil
      pcall(J._deploy_record_clear, "fake2")
      local n, c = notes, curls
      notes, curls = {}, {}
      -- as the start :JupynvimConnect fake2 leads to: asked for
      J._connecting = { alias = "fake2" }
      local oko, oerr = pcall(J.client_for, "fake2")
      J._connecting = nil
      flush()
      local tried = tries({ curls = curls }, URL)
      notes, curls = n, c
      J.clients.fake2 = nil
      return oko and tried == 1, tostring(oerr) .. " tries=" .. tostring(tried)
    end
    -- :JupynvimConnect on the live master, the explorer stubbed to do what
    -- it does first, client_for, which starts a real backend: that backend,
    -- whether it answered a ping, and what the connect tried and said
    local function connect_live()
      local browse = J.remote_browse
      ---@diagnostic disable-next-line: duplicate-set-field
      J.remote_browse = function(alias)
        RPC.spawn = orig_spawn
        pcall(J.client_for, alias)
        RPC.spawn = STUB_SPAWN
      end
      notes, curls = {}, {}
      local okc2, cerr2 = pcall(J.connect, "fake")
      J.remote_browse = browse
      local c = J.clients.fake
      local perr, pong
      if okc2 and c and c.pid then perr, pong = c:call_sync("ping", {}, 10000) end
      return c, okc2 and pong == "pong", { notes = notes, curls = curls },
        tostring(cerr2) .. " " .. tostring(perr)
    end
    -- (iii) no failure remembered for the alias. First: its own failure was
    -- forgotten when the host answered a later connect (it publishes no
    -- such asset, so the remote keeps its backend), and the failure
    -- remembered now is another remote's, 61 s old.
    local hi, ci, goodi, whyi = answered("d44-i")
    chk("D44-A (iii) a backend answered after a failed download", goodi, whyi)
    write_file(NET404, "")
    local ci2, pongi, ri, whyi2 = connect_live()
    chk("D44-A (iii) then :JupynvimConnect, and the host answers (no such asset): the failure is forgotten and the"
        .. " remote's backend answers", pongi and ci2 ~= ci and tries(ri, URL) == 1 and failed() == nil
        and note(ri, WARN, "jupynvim: fake: no signed v") ~= nil, whyi2 .. " " .. said(ri))
    vim.wait(10000, function() return ci == nil or ci.dead == true end, 10)
    local oko, whyo = other_remote(false)
    chk("D44-A (iii) another remote's download of the same release fails", oko and type(failed()) == "table", whyo)
    aged()
    write_file(NETUP, "")
    killed(ci2)
    chk("D44-A (iii) no failure remembered for this alias: its verify stands after its backend died",
        ci2 ~= nil and ci2.dead == true and (J._binary_verified or {}).fake == true and type(failed()) == "table",
        tostring(ci2 and ci2.dead) .. " " .. tostring((J._binary_verified or {}).fake))
    local ui = use()
    chk("D44-A (iii) and the next use spends no deploy channel and no download, and says nothing (B16)",
        ui.ok and #ui.runs == 0 and #ui.curls == 0 and #ui.notes == 0 and same_file(remote_bin(hi), REAL_CORE),
        runs_of(ui) .. " " .. vim.inspect(ui.curls) .. " " .. said(ui))
    -- second: its own failure, forgotten since by another remote's good
    -- download of the same release
    local hj, cj, goodj, whyj = answered("d44-j")
    chk("D44-A (iii) a backend answered after a failed download", goodj, whyj)
    local okp, whyp = other_remote(true)
    chk("D44-A (iii) another remote's download of the same release works: the failure is forgotten",
        okp and failed() == nil, whyp)
    killed(cj)
    chk("D44-A (iii) the failure forgotten since: the verify stands after the backend died",
        cj ~= nil and cj.dead == true and (J._binary_verified or {}).fake == true,
        tostring(cj and cj.dead) .. " " .. tostring((J._binary_verified or {}).fake))
    local uj = use()
    chk("D44-A (iii) and the next use spends no deploy channel and no download, and says nothing",
        uj.ok and #uj.runs == 0 and #uj.curls == 0 and #uj.notes == 0 and same_file(remote_bin(hj), REAL_CORE),
        runs_of(uj) .. " " .. vim.inspect(uj.curls) .. " " .. said(uj))
    -- (iv) the backend ran in a slurm job, which ended: srun exits 1. Then
    -- :JupynvimUseJob for another job, 61 s after the failure. The srun
    -- here runs the backend until the file job-ended exists, then ends it
    -- and exits 1, as srun does when its job is gone. The backend gets the
    -- srun's own stdin by a descriptor of its own: a shell with no job
    -- control (dash) gives a command started with & an empty stdin first.
    local SRUNDIR, JOBEND = tmp .. "/d44-srun", tmp .. "/d44-job-ended"
    write_file(SRUNDIR .. "/srun", ("#!/bin/sh\nwhile [ $# -gt 0 ]; do case $1 in -*) shift ;; *) break ;; esac; done\n"
      .. "exec 3<&0\n\"$@\" <&3 3<&- &\npid=$!\ntrap 'kill -9 \"$pid\" 2>/dev/null; exit 143' TERM HUP INT\n"
      .. "while kill -0 \"$pid\" 2>/dev/null; do\n  if [ -e %s ]; then\n    kill -9 \"$pid\" 2>/dev/null\n"
      .. "    wait \"$pid\" 2>/dev/null\n    echo 'srun: error: Unable to confirm allocation for job 4242: Invalid job id"
      .. " specified' >&2\n    exit 1\n  fi\n  /bin/sleep 0.1\ndone\nexit 1\n"):format(vim.fn.shellescape(JOBEND)))
    vim.fn.setfperm(SRUNDIR .. "/srun", "rwxr-xr-x")
    os.remove(JOBEND)
    vim.env.JNV_FAKE_PATH = SRUNDIR .. ":/usr/bin:/bin"
    local hk, ck, goodk, whyk = answered("d44-k", "srun --jobid=4242 --overlap --unbuffered")
    chk("D44-A (iv) a backend in a slurm job answered after a failed download", goodk, whyk)
    notes = {}
    write_file(JOBEND, "")
    vim.wait(10000, function() return ck == nil or ck.dead == true end, 10)
    flush(); flush()
    chk("D44-A (iv) its job ended: srun exits 1, which is said as the backend's exit", ck ~= nil and ck.dead == true
        and note({ notes = notes }, WARN, "jupynvim-core (fake) exited (code=1)") ~= nil, said({ notes = notes }))
    aged()
    write_file(NETUP, "")
    local browse_k = J.remote_browse
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function() end
    notes, curls = {}, {}
    local nk = #log_lines()
    local okk, kerr = pcall(J.use_job, "fake", "4243")
    flush()
    J.remote_browse = browse_k
    local rk, allk = { notes = notes, curls = curls, runs = {} }, log_lines()
    for i = nk + 1, #allk do
      if allk[i]:sub(1, 4) == "run " then rk.runs[#rk.runs + 1] = allk[i] end
    end
    chk("D44-A (iv) then :JupynvimUseJob for another job, 61 s after the failure: one try of the download, the probe"
        .. " and the upload, and it says the backend was updated", okk and tries(rk, URL) == 1 and #rk.runs == 2
        and same_file(remote_bin(hk), GOOD_BIN) and note(rk, INFO, UPDATED) ~= nil and failed() == nil,
        tostring(kerr) .. " " .. runs_of(rk) .. " " .. vim.inspect(rk.curls) .. " " .. said(rk))
    J._slurm_cache, J.clients.fake = {}, nil
    vim.env.JNV_FAKE_PATH = nil
    os.remove(JOBEND)
    -- (v) stopped on purpose: :JupynvimUseJob while the backend runs, a
    -- failure remembered and 61 s old, the host back
    local hl, cl, goodl, whyl = answered("d44-l")
    chk("D44-A (v) a backend answered after a failed download", goodl, whyl)
    aged()
    write_file(NETUP, "")
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function() end
    local okl, lerr = pcall(J.use_job, "fake", "4244")
    J.remote_browse = browse_k
    vim.wait(10000, function() return cl == nil or cl.dead == true end, 10)
    flush(); flush()
    chk("D44-A (v) :JupynvimUseJob while it runs stops it on purpose: the verify stands after its exit, the failure"
        .. " still remembered", okl and cl ~= nil and cl.stopping == true and cl.dead == true
        and (J._binary_verified or {}).fake == true and type(failed()) == "table",
        tostring(lerr) .. " " .. tostring(cl and cl.stopping) .. " " .. tostring((J._binary_verified or {}).fake))
    J._slurm_cache = {}
    local ul = use()
    chk("D44-A (v) and the next use tries no download and spends no deploy channel", ul.ok and #ul.curls == 0
        and #ul.runs == 0 and #ul.notes == 0 and same_file(remote_bin(hl), REAL_CORE),
        runs_of(ul) .. " " .. vim.inspect(ul.curls) .. " " .. said(ul))
    -- (vi) the failure is another remote's: this alias's connect, not asked
    -- and within 60 s of it, skips the download and says so, and the
    -- remote's backend answers. When that backend then dies, the failure
    -- counts for this alias too.
    os.remove(NETUP)
    write_file(NET404, "")
    local rm0 = asked_deploy()
    os.remove(NET404)
    chk("D44-A (vi) nothing is remembered for this alias: the host answered its last connect (no such asset)",
        tries(rm0, URL) == 1 and failed() == nil and note(rm0, WARN, "jupynvim: fake: no signed v") ~= nil
        and #cache_files() == 0, said(rm0))
    local okq, whyq = other_remote(false)
    chk("D44-A (vi) another remote's download of the same release fails", okq and type(failed()) == "table", whyq)
    clear_record()
    local hm = new_home("d44-m")
    os.remove(remote_bin(hm))
    assert(uv.fs_copyfile(REAL_CORE, remote_bin(hm)))
    vim.fn.setfperm(remote_bin(hm), "rwxr-xr-x")
    J.clients.fake, J._binary_verified.fake = nil, nil
    notes, curls = {}, {}
    RPC.spawn = orig_spawn
    local okm, cm = pcall(J.client_for, "fake")
    RPC.spawn = STUB_SPAWN
    local perrm, pongm
    if okm then perrm, pongm = cm:call_sync("ping", {}, 10000) end
    chk("D44-A (vi) this alias's connect within 60 s, not asked, skips the download and says so, and the remote's backend"
        .. " answers", okm and pongm == "pong" and #curls == 0 and note({ notes = notes }, WARN, DLFAIL_AGAIN) ~= nil,
        tostring(cm) .. " " .. tostring(perrm) .. " " .. said({ notes = notes }))
    killed(okm and cm or nil)
    aged()
    write_file(NETUP, "")
    local um = use()
    chk("D44-A (vi) that backend died; 61 s after the failure the next use tries the download once, probes and uploads",
        okm and cm.dead == true and um.ok and tries(um, URL) == 1 and #um.runs == 2
        and same_file(remote_bin(hm), GOOD_BIN) and note(um, INFO, UPDATED) ~= nil,
        um.err .. " " .. runs_of(um) .. " " .. vim.inspect(um.curls) .. " " .. said(um))
    -- (vii) the death is seen first by a call in flight. The calls a dead
    -- backend had in flight are failed before its exit is said, and what
    -- such a failure does can ask for the backend again at once: the
    -- explorer does, for the watch of a directory whose listing it asked
    -- for. That is the next use. The dead backend is out of routing by
    -- then, and the rule of its exit has been applied: the use deploys as
    -- (i) and (ii) do, spends nothing with no failure remembered as in
    -- (iii), and the death counts once.
    -- C, stopped so that it answers nothing more, gets a call and is
    -- killed; the call's failure asks for the backend. What that use tried,
    -- ran and said, whether C was dead and still in routing then, and the
    -- verify once C's exit has been said.
    local function killed_in_flight(c)
      notes, curls = {}, {}
      local n0 = #log_lines()
      local r = { ok = false, err = "the call in flight was never failed", runs = {} }
      local fired = false
      -- the backend, not the ssh stand-in: the waiting sh keeps it a process of its own
      local remote = session_of(c.pid)
      signal_all(remote, "sigstop")
      c:call("ping", {}, function(cerr)
        r.call_err = cerr
        r.routed, r.dead = J.clients.fake == c, c.dead == true
        r.ok, r.err = pcall(J.client_for, "fake")
        r.err = tostring(r.err)
        fired = true
      end)
      uv.kill(c.pid, "sigkill")
      signal_all(remote, "sigkill")
      vim.wait(10000, function() return fired end, 10)
      flush(); flush()
      local all = log_lines()
      for i = n0 + 1, #all do
        if all[i]:sub(1, 4) == "run " then r.runs[#r.runs + 1] = all[i] end
      end
      r.notes, r.curls = notes, curls
      r.verified = (J._binary_verified or {}).fake
      J.clients.fake = nil
      return r
    end
    -- the notices of such a use: the WARN given, if any, and then the
    -- exit's own line, nothing else
    -- (the exit is said before the calls it left in flight are failed, as rpc.lua's on_exit decides them first:
    -- the WARN that such a call's use gives comes after the exit's line, not before it)
    local EXIT_LINE = "jupynvim-core (fake) exited (SIGKILL)"
    local function exit_after(r, warn)
      local first, last = r.notes[1], r.notes[#r.notes]
      if not warn then return #r.notes == 1 and last.level == WARN and last.msg == EXIT_LINE end
      return #r.notes == 2 and first.level == WARN and first.msg == EXIT_LINE and last.level == WARN and last.msg == warn
    end
    local function in_flight(c, r)
      return c ~= nil and c.dead == true and type(r.call_err) == "string"
        and r.call_err:find("backend exited", 1, true) ~= nil and r.routed == false and r.dead == true
    end
    local IN_FLIGHT = "it died with a call in flight, whose failure asks for the backend: the dead one is out of routing"
      .. " when the failure runs"
    -- 61 s after the failure, the host back
    local hp, cp, goodp, whyp = answered("d44-p")
    chk("D44-A (vii) a backend answered after a failed download", goodp, whyp)
    aged()
    write_file(NETUP, "")
    local up = cp and killed_in_flight(cp) or { notes = {}, curls = {}, runs = {}, err = "no backend" }
    chk("D44-A (vii) " .. IN_FLIGHT, in_flight(cp, up),
        tostring(cp and cp.dead) .. " " .. tostring(up.call_err) .. " routed=" .. tostring(up.routed))
    chk("D44-A (vii) that use, 61 s after the failure, tries the download once (and its .sig), probes and uploads, and it"
        .. " says the backend was updated and forgets the failure", up.ok and tries(up, URL) == 1
        and tries(up, URL .. ".sig") == 1 and #up.runs == 2 and same_file(remote_bin(hp), GOOD_BIN)
        and note(up, INFO, UPDATED) ~= nil and failed() == nil,
        up.err .. " " .. runs_of(up) .. " " .. vim.inspect(up.curls) .. " " .. said(up))
    -- within 60 s of the failure
    local hq, cq, goodq, whyq = answered("d44-q")
    chk("D44-A (vii) a backend answered after a failed download", goodq, whyq)
    write_file(NETUP, "")
    local uq = cq and killed_in_flight(cq) or { notes = {}, curls = {}, runs = {}, err = "no backend" }
    chk("D44-A (vii) " .. IN_FLIGHT, in_flight(cq, uq),
        tostring(cq and cq.dead) .. " " .. tostring(uq.call_err) .. " routed=" .. tostring(uq.routed))
    chk("D44-A (vii) that use, within 60 s of the failure: no download and no deploy channel (B16), and the one WARN"
        .. " names :JupynvimConnect, the exit's line before it", uq.ok and #uq.curls == 0 and #uq.runs == 0
        and exit_after(uq, DLFAIL_AGAIN) and same_file(remote_bin(hq), REAL_CORE),
        uq.err .. " " .. runs_of(uq) .. " " .. vim.inspect(uq.curls) .. " " .. said(uq))
    local uq2 = use()
    chk("D44-A (vii) the death counts once: the verify that use left stands once the exit is handled, and the use after"
        .. " it spends nothing and says nothing", uq.verified == true and type(failed()) == "table" and uq2.ok
        and #uq2.curls == 0 and #uq2.runs == 0 and #uq2.notes == 0,
        tostring(uq.verified) .. " " .. runs_of(uq2) .. " " .. vim.inspect(uq2.curls) .. " " .. said(uq2))
    -- nothing remembered: the host answered the connect (no such asset)
    local hr, cr, goodr, whyr = answered("d44-r", nil, true)
    chk("D44-A (vii) a backend answered after a connect the host answered (no such asset): nothing is remembered",
        goodr, whyr)
    local ur = cr and killed_in_flight(cr) or { notes = {}, curls = {}, runs = {}, err = "no backend" }
    chk("D44-A (vii) " .. IN_FLIGHT, in_flight(cr, ur),
        tostring(cr and cr.dead) .. " " .. tostring(ur.call_err) .. " routed=" .. tostring(ur.routed))
    chk("D44-A (vii) with nothing remembered that use spends no deploy channel and no download, and only the exit is"
        .. " said", ur.ok and #ur.curls == 0 and #ur.runs == 0 and exit_after(ur, nil)
        and same_file(remote_bin(hr), REAL_CORE),
        ur.err .. " " .. runs_of(ur) .. " " .. vim.inspect(ur.curls) .. " " .. said(ur))
    -- its own failure, forgotten since by another remote's good download of
    -- the same release
    local hs, cs, goods, whys = answered("d44-s")
    chk("D44-A (vii) a backend answered after a failed download", goods, whys)
    local okt, whyt = other_remote(true)
    chk("D44-A (vii) another remote's download of the same release works: the failure is forgotten",
        okt and failed() == nil, whyt)
    local us = cs and killed_in_flight(cs) or { notes = {}, curls = {}, runs = {}, err = "no backend" }
    chk("D44-A (vii) " .. IN_FLIGHT, in_flight(cs, us),
        tostring(cs and cs.dead) .. " " .. tostring(us.call_err) .. " routed=" .. tostring(us.routed))
    chk("D44-A (vii) with the failure forgotten since, that use spends no deploy channel and no download, and only the"
        .. " exit is said", us.ok and #us.curls == 0 and #us.runs == 0 and exit_after(us, nil)
        and same_file(remote_bin(hs), REAL_CORE),
        us.err .. " " .. runs_of(us) .. " " .. vim.inspect(us.curls) .. " " .. said(us))
    -- The same use from an answer's callback: the backend answers a call
    -- and is killed before the loop runs again, so the answer and the exit
    -- are read in one turn. The answer's callback is scheduled when the
    -- answer is read, before the exit is handled; where the exit is seen
    -- first the call fails in flight, as above. Either way that use
    -- deploys.
    local ht, ct, goodt, whyt2 = answered("d44-t")
    chk("D44-A (vii) a backend answered after a failed download", goodt, whyt2)
    aged()
    write_file(NETUP, "")
    local ut = { ok = false, err = "the call's callback never ran", notes = {}, curls = {}, runs = {} }
    if ct then
      notes, curls = {}, {}
      local nt = #log_lines()
      local ran = false
      ct:call("ping", {}, function(perr, pong)
        ut.heard, ut.routed = tostring(pong or perr), J.clients.fake == ct
        ut.ok, ut.err = pcall(J.client_for, "fake")
        ut.err = tostring(ut.err)
        ran = true
      end)
      uv.sleep(400)
      uv.kill(ct.pid, "sigkill")
      uv.sleep(400)
      vim.wait(10000, function() return ran end, 10)
      flush(); flush()
      local all = log_lines()
      for i = nt + 1, #all do
        if all[i]:sub(1, 4) == "run " then ut.runs[#ut.runs + 1] = all[i] end
      end
      ut.notes, ut.curls = notes, curls
      J.clients.fake = nil
    end
    chk("D44-A (vii) it answered a call and was killed before the loop ran again; the call's callback asks for the"
        .. " backend: 61 s after the failure that use tries the download once (and its .sig), probes and uploads, and"
        .. " it says the backend was updated", ct ~= nil and ct.dead == true and ut.ok and tries(ut, URL) == 1
        and tries(ut, URL .. ".sig") == 1 and #ut.runs == 2 and same_file(remote_bin(ht), GOOD_BIN)
        and note(ut, INFO, UPDATED) ~= nil and failed() == nil,
        "the callback heard " .. tostring(ut.heard) .. ", the dead backend in routing=" .. tostring(ut.routed) .. " "
        .. ut.err .. " " .. runs_of(ut) .. " " .. vim.inspect(ut.curls) .. " " .. said(ut))
    -- The same use from an event's handler: an event the backend sent is
    -- read in the turn its exit is seen, and its handler, scheduled when
    -- the event is read, runs before the exit is handled (the kernel LSP
    -- answers a language server's request from the handler of its
    -- message). The backend searches an empty directory, says in an event
    -- that the search is done, and is killed before the loop runs again.
    do
      local hw, cw, goodw, whyw = answered("d44-w")
      chk("D44-A (vii) a backend answered after a failed download", goodw, whyw)
      aged()
      write_file(NETUP, "")
      local uw = { ok = false, err = "the event's handler never ran", notes = {}, curls = {}, runs = {} }
      if cw then
        vim.fn.mkdir(hw .. "/none", "p")
        notes, curls = {}, {}
        local nw = #log_lines()
        local ran = false
        cw:on("search_event", function()
          if uw.dead ~= nil then return end
          uw.dead, uw.routed = cw.dead == true, J.clients.fake == cw
          uw.ok, uw.err = pcall(J.client_for, "fake")
          uw.err = tostring(uw.err)
          ran = true
        end)
        cw:call("search_stream", { path = hw .. "/none", pattern = "x", sid = 1 }, function() end)
        uv.sleep(400)
        uv.kill(cw.pid, "sigkill")
        uv.sleep(400)
        vim.wait(10000, function() return ran end, 10)
        flush(); flush()
        local all = log_lines()
        for i = nw + 1, #all do
          if all[i]:sub(1, 4) == "run " then uw.runs[#uw.runs + 1] = all[i] end
        end
        uw.notes, uw.curls = notes, curls
        J.clients.fake = nil
      end
      chk("D44-A (vii) it sent an event and was killed before the loop ran again: the dead one is out of routing when"
          .. " the event's handler runs", cw ~= nil and uw.dead == true and uw.routed == false,
          "dead=" .. tostring(uw.dead) .. " in routing=" .. tostring(uw.routed) .. " " .. uw.err)
      chk("D44-A (vii) that handler asks for the backend: 61 s after the failure that use tries the download once (and"
          .. " its .sig), probes and uploads, and it says the backend was updated", uw.ok and tries(uw, URL) == 1
          and tries(uw, URL .. ".sig") == 1 and #uw.runs == 2 and same_file(remote_bin(hw), GOOD_BIN)
          and note(uw, INFO, UPDATED) ~= nil and failed() == nil,
          uw.err .. " " .. runs_of(uw) .. " " .. vim.inspect(uw.curls) .. " " .. said(uw))
    end
    -- (viii) a stop on purpose that leaves the backend in routing
    -- (Client:stop alone), with a call in flight whose failure asks for the
    -- backend. A stop on purpose clears nothing, in routing or out of it:
    -- that use deploys nothing, within 60 s of the failure and 61 s after
    -- it. C, stopped so that it answers nothing more, gets a call and the
    -- stop; then it is ended, since a backend that handles the stop's
    -- signal could answer the call first.
    local function stopped_in_flight(c)
      notes, curls = {}, {}
      local n0 = #log_lines()
      local r = { ok = false, err = "the call in flight was never failed", runs = {} }
      local fired = false
      local remote = session_of(c.pid)
      signal_all(remote, "sigstop")
      c:call("ping", {}, function(cerr)
        r.call_err = tostring(cerr)
        r.routed, r.dead, r.stopping = J.clients.fake == c, c.dead == true, c.stopping == true
        r.vbefore = (J._binary_verified or {}).fake
        r.ok, r.err = pcall(J.client_for, "fake")
        r.err = tostring(r.err)
        fired = true
      end)
      r.left_in_routing = J.clients.fake == c
      c:stop()
      r.still_routed = J.clients.fake == c
      uv.kill(c.pid, "sigkill")
      signal_all(remote, "sigkill")
      vim.wait(10000, function() return fired end, 10)
      flush(); flush()
      local all = log_lines()
      for i = n0 + 1, #all do
        if all[i]:sub(1, 4) == "run " then r.runs[#r.runs + 1] = all[i] end
      end
      r.notes, r.curls = notes, curls
      r.verified = (J._binary_verified or {}).fake
      J.clients.fake = nil
      return r
    end
    for _, when in ipairs({ "within 60 s of the failure", "61 s after the failure, the host back" }) do
      local late = when:find("^61") ~= nil
      local hv, cv, goodv, whyv = answered(late and "d44-v2" or "d44-v1")
      chk("D44-A (viii) a backend answered after a failed download", goodv, whyv)
      if late then aged() end
      write_file(NETUP, "")
      local uvr = cv and stopped_in_flight(cv) or { notes = {}, curls = {}, runs = {}, err = "no backend" }
      chk("D44-A (viii) stopped on purpose and left in routing, a call in flight: its failure asks for the backend, and"
          .. " the stopped one is out of routing by then", cv ~= nil and cv.dead == true and uvr.left_in_routing == true
          and uvr.still_routed == true and uvr.stopping == true and uvr.dead == true and uvr.routed == false
          and tostring(uvr.call_err):find("backend exited", 1, true) ~= nil,
          vim.inspect({ uvr.left_in_routing, uvr.still_routed, uvr.stopping, uvr.dead, uvr.routed, uvr.call_err }))
      chk("D44-A (viii) " .. when .. ": that use tries no download, spends no deploy channel and says no WARN, and the"
          .. " verify still stands", uvr.ok and tries(uvr, URL) == 0 and #uvr.curls == 0 and #uvr.runs == 0
          and not note(uvr, WARN, "") and not note(uvr, ERROR, "") and uvr.vbefore == true and uvr.verified == true
          and type(failed()) == "table" and same_file(remote_bin(hv), REAL_CORE),
          tostring(uvr.err) .. " " .. runs_of(uvr) .. " " .. vim.inspect(uvr.curls) .. " verify "
          .. tostring(uvr.vbefore) .. " then " .. tostring(uvr.verified) .. " " .. said(uvr))
    end
    -- A spawn that reports only the exit (a stand-in spawn, as other tests
    -- have them, calls on_exit and knows no on_gone): the exit itself then
    -- settles what ends with the backend. A remote one leaves routing and,
    -- a failed download remembered, has its verify cleared; the local one
    -- leaves J.client.
    do
      local function stand_in(keep)
        return function(o)
          keep.opts = o
          return { job = 1, on = function() end, stop = function() end, request = function() end,
                   notify = function() end, call_sync = function() return "no tty in headless test" end }
        end
      end
      local rem, loc = {}, {}
      J.clients.fake = nil
      J._binary_verified.fake = true
      notes, curls = {}, {}
      RPC.spawn = stand_in(rem)
      local oks, cs = pcall(J.client_for, "fake")
      RPC.spawn = STUB_SPAWN
      local routed0 = oks and J.clients.fake == cs
      if oks and rem.opts then
        cs.job, cs.dead = nil, true
        rem.opts.on_exit(0)
      end
      flush()
      chk("D44-A a spawn that reports only the exit: the exit takes the backend out of routing and, a failed download"
          .. " remembered, clears the verify", routed0 and type(failed()) == "table" and J.clients.fake == nil
          and (J._binary_verified or {}).fake == nil,
          tostring(cs) .. " routed before " .. tostring(routed0) .. ", after " .. tostring(J.clients.fake ~= nil)
          .. ", verify " .. tostring((J._binary_verified or {}).fake))
      -- the local backend is named by core_path here, and no plugin root is
      -- asked what else it could fetch
      local client0, core0, root0 = J.client, J.config.core_path, J._plugin_root
      J.client = nil
      J.config.core_path = REAL_CORE
      ---@diagnostic disable-next-line: duplicate-set-field
      J._plugin_root = function() error("no plugin root in this row", 0) end
      RPC.spawn = stand_in(loc)
      local okl, cl2 = pcall(J.client_for, "local")
      RPC.spawn = STUB_SPAWN
      J.config.core_path, J._plugin_root = core0, root0
      local held0 = okl and J.client == cl2
      if okl and loc.opts then
        cl2.job, cl2.dead = nil, true
        loc.opts.on_exit(0)
      end
      flush()
      chk("D44-A a spawn that reports only the exit: the local backend's exit takes it out of J.client",
          held0 and J.client == nil, tostring(cl2) .. " held before " .. tostring(held0) .. ", after "
          .. tostring(J.client ~= nil))
      J.client = client0
      J.clients.fake = nil
      notes = {}
    end
    -- D44-K. :JupynvimConnect that has to log in again while a backend for
    -- the alias still runs on a connection of its own (a key login: a
    -- remote notebook opened before any connect) restarts that backend, so
    -- the kernel it runs ends. The backend is this tree's, the kernel the
    -- suite's python3 kernelspec, put where the remote's backend looks (the
    -- remote's environment is empty and its home is the case's, so the
    -- interpreter's user site, where it may keep ipykernel, is named).
    os.remove(MASTER)
    os.remove(NETUP)
    write_file(NET404, "")
    clear_record(); clear_cache()
    local hn = new_home("d44-n")
    os.remove(remote_bin(hn))
    assert(uv.fs_copyfile(REAL_CORE, remote_bin(hn)))
    vim.fn.setfperm(remote_bin(hn), "rwxr-xr-x")
    local SPEC = tostring(vim.env.JUPYTER_PATH or ""):match("^[^:]+")
    local spec_json = SPEC and read_file(SPEC .. "/kernels/python3/kernel.json")
    local oks, kspec = pcall(vim.json.decode, spec_json or "")
    local have_spec = oks and type(kspec) == "table" and type(kspec.argv) == "table"
    chk("D44-K the suite's python3 kernelspec is there (tests/lib/suite/test_env.sh makes it)", have_spec,
        tostring(SPEC) .. "/kernels/python3/kernel.json")
    if have_spec then
      local base = run({ kspec.argv[1], "-c", "import site; print(site.getuserbase())" })
      kspec.env = vim.tbl_extend("force", kspec.env or {}, { PYTHONUSERBASE = vim.trim(base.stdout or "") })
      for _, d in ipairs({ "/Library/Jupyter/kernels/python3", "/.local/share/jupyter/kernels/python3" }) do
        write_file(hn .. d .. "/kernel.json", vim.json.encode(kspec))
      end
    end
    write_file(hn .. "/k.ipynb", vim.json.encode({
      cells = { { cell_type = "code", execution_count = vim.NIL, metadata = vim.empty_dict(), outputs = {},
                  source = { "x = 1" } } },
      metadata = { kernelspec = { display_name = "Python 3", language = "python", name = "python3" } },
      nbformat = 4, nbformat_minor = 5 }))
    -- whether the process PID runs, its command line, and its children
    local PS = tool("ps")
    local function runs_still(pid)
      local st = vim.trim(run({ PS, "-o", "stat=", "-p", tostring(pid) }).stdout or "")
      return st ~= "" and st:sub(1, 1) ~= "Z"
    end
    local function cmd_of(pid)
      return vim.trim(run({ PS, "-o", "command=", "-p", tostring(pid) }).stdout or "")
    end
    local function children(pid)
      local t = {}
      for c in (run({ "pgrep", "-P", tostring(pid) }).stdout or ""):gmatch("%d+") do t[#t + 1] = tonumber(c) end
      return t
    end
    J.clients.fake = nil
    J._binary_verified = {}
    J._slurm_cache = {}
    notes, curls = {}, {}
    local nn = #log_lines()
    RPC.spawn = orig_spawn
    local okn2, cn = pcall(J.client_for, "fake")
    RPC.spawn = STUB_SPAWN
    local perrn, pongn
    if okn2 then perrn, pongn = cn:call_sync("ping", {}, 10000) end
    local runs_n = 0
    for i = nn + 1, #log_lines() do
      if log_lines()[i]:sub(1, 4) == "run " then runs_n = runs_n + 1 end
    end
    chk("D44-K with no ssh master the backend starts on a connection of its own, no deploy before it, and answers",
        okn2 and pongn == "pong" and runs_n == 1 and #curls == 0 and #notes == 0,
        tostring(cn) .. " " .. tostring(perrn) .. " runs=" .. runs_n .. " " .. said({ notes = notes }))
    -- the backend's own process: the one the spawn started, or below it
    local core_pid
    if okn2 and pongn == "pong" then
      local queue = { cn.pid }
      for _ = 1, 4 do
        local next_q = {}
        for _, p in ipairs(queue) do
          if not core_pid and cmd_of(p):find("jupynvim-core", 1, true) and not cmd_of(p):find("fake_ssh", 1, true) then
            core_pid = p
          end
          vim.list_extend(next_q, children(p))
        end
        if core_pid then break end
        queue = next_q
      end
    end
    local kernel_pid, conn_file, kwhy
    if core_pid and have_spec then
      local oerr, opened = cn:call_sync("open", { path = hn .. "/k.ipynb" }, 30000)
      local sid = not oerr and type(opened) == "table" and opened.session_id or nil
      local serr = "not opened"
      if sid then
        -- the request as the plugin's start_kernel sends it for a remote
        -- notebook: no kernel name and no interpreter of its own
        serr = cn:call_sync("start_kernel", { session_id = sid, auto_venv = J.config.auto_venv ~= false }, 60000)
      end
      vim.wait(10000, function()
        for _, c in ipairs(children(core_pid)) do
          local cmd = cmd_of(c)
          if cmd:find("ipykernel_launcher", 1, true) then
            kernel_pid = c
            local words = vim.split(cmd, "%s+")
            for i, w in ipairs(words) do
              if (w == "-f" or w == "--f") and words[i + 1] then conn_file = words[i + 1] end
              if w:match("^%-%-?f=") then conn_file = w:gsub("^%-%-?f=", "") end
            end
          end
        end
        return kernel_pid ~= nil
      end, 100)
      kwhy = ("open: %s, start_kernel: %s"):format(tostring(oerr), tostring(serr))
    end
    chk("D44-K a python3 kernel started through it runs under the backend, its connection file there",
        core_pid ~= nil and kernel_pid ~= nil and conn_file ~= nil and exists(conn_file) and runs_still(kernel_pid),
        ("backend %s, kernel %s, file %s; %s"):format(tostring(core_pid), tostring(kernel_pid), tostring(conn_file),
          tostring(kwhy)))
    -- the moment the connect stops that backend
    local t_stop
    if okn2 then
      local stop0 = cn.stop
      cn.stop = function(self)
        t_stop = t_stop or uv.hrtime()
        return stop0(self)
      end
    end
    local rn = reauth(true)
    local gone = vim.wait(10000, function()
      return core_pid ~= nil and kernel_pid ~= nil and not runs_still(core_pid) and not runs_still(kernel_pid)
    end, 50)
    local took = t_stop and (uv.hrtime() - t_stop) / 1e9 or nil
    local cn2 = J.clients.fake
    local perr2, pong2
    if cn2 and cn2 ~= cn and cn2.pid then perr2, pong2 = cn2:call_sync("ping", {}, 10000) end
    chk(("D44-K :JupynvimConnect logs in again while that backend runs: it stops it (%s), within 10 s of that the"
        .. " kernel and the old backend are gone, and a new backend answers"):format(not took and "it was not stopped"
        or ("%s %.1f s after"):format(gone and "gone" or "not gone", took)), rn.ok and gone == true and took ~= nil
        and took <= 10 and cn ~= nil
        and cn.stopping == true and cn2 ~= nil and cn2 ~= cn and pong2 == "pong",
        ("%s; backend %s runs: %s, kernel %s runs: %s, new client: %s %s"):format(rn.err, tostring(core_pid),
          tostring(core_pid and runs_still(core_pid)), tostring(kernel_pid),
          tostring(kernel_pid and runs_still(kernel_pid)), tostring(cn2 ~= nil and cn2 ~= cn), tostring(perr2)))
    for _, c in ipairs({ cn, cn2 }) do
      if c and c.pid and not c.dead then
        pcall(function() c:stop() end)
        vim.wait(10000, function() return c.dead end, 10)
      end
    end
    if kernel_pid and runs_still(kernel_pid) then uv.kill(kernel_pid, "sigkill") end
    J.clients.fake = nil
    os.remove(NET404)
    os.remove(NETUP)
    local okd, derr = pcall(J.disconnect, "fake")
    chk("D44 :JupynvimDisconnect runs, and no flag and no mark is kept", okd and J._connect_asked == nil
        and J._connecting == nil, tostring(derr) .. " " .. vim.inspect({ J._connect_asked, J._connecting }))
  end)
  vim.env.JNV_FAKE_MASTER, vim.env.JNV_FAKE_PATH = nil, nil
  os.remove(tmp .. "/d44-master")
  -- a real backend a failed row left running
  for _, c in pairs(J.clients) do
    if type(c) == "table" and c.pid and not c.dead then
      pcall(function() c:stop() end)
      vim.wait(10000, function() return c.dead end, 10)
    end
  end
  RPC.spawn, J.remote_browse, J.clients.fake, J.clients.fake2 = STUB_SPAWN, BROWSE0, nil, nil
  J.config.remote.fake2 = nil
  J._slurm_cache = {}
  pcall(J._deploy_record_clear, "fake2")
  pcall(J._set_active_alias, nil)
  if J._remote_homes then J._remote_homes.fake = nil end
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  J._connecting = nil
  for k in pairs(J._release_dl_failed or {}) do J._release_dl_failed[k] = nil end
  set_base(GOOD)
  clear_record()
  clear_cache()
  notes = {}
  assert(ok, err)
end)

-- ── D45 :JupynvimConnect with the explorer already listed ────────────────
-- :JupynvimConnect stops the alias's backend, opens the explorer and makes
-- the one start it leads to, over a live master and after a login alike.
-- With the explorer already listed, opening it asks for no backend, so the
-- command makes that start itself: the probe, the upload and their notice
-- come at the command, not at the next use of the backend (so after a
-- core_path that could not be written is fixed, the upload is said at
-- once), and a listing right after reuses that backend. With the explorer
-- still to list, its first listing makes that start, and the command makes
-- no second one. The explorer is a stand-in in package.loaded: its open
-- notes the ssh channels so far and the command's mark, and asks for
-- nothing (listed) or for the backend (a first listing).
case("D45 :JupynvimConnect with the explorer already listed deploys at the command", function()
  local EX = "jupynvim.remote.explorer"
  local EX0, STUB_SPAWN, JOBSTART0 = package.loaded[EX], RPC.spawn, vim.fn.jobstart
  local UPDATED = ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)
  local REFUSED = ("jupynvim: fake: v%s backend refused: bad signature"):format(VERSION)
  local MASTER = tmp .. "/d45-master"
  local CURLDIR = tmp .. "/d45-curl"
  write_file(CURLDIR .. "/curl", "#!/bin/sh\n"
    .. "echo 'curl: (7) Failed to connect to the release host: Connection refused' >&2\nexit 7\n")
  vim.fn.setfperm(CURLDIR .. "/curl", "rwxr-xr-x")
  local n0, spawns, spawn_fails, opens, lists, answering = 0, 0, false, {}, false, false
  local function channels()
    local n, all = 0, log_lines()
    for i = n0 + 1, #all do
      if all[i]:sub(1, 4) == "run " then n = n + 1 end
    end
    return n
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  RPC.spawn = function(...)
    spawns = spawns + 1
    if spawn_fails then error("jupynvim: spawn failed: no such file", 0) end
    local c = STUB_SPAWN(...)
    if answering then
      -- a backend that answers each call at once: a listing of the home
      -- with one file, and an empty answer to anything else
      function c.call(_, method, params, cb)
        if not cb then return end
        if method == "fs_list" then
          local p = params and params.path or "~"
          cb(nil, { path = p == "~" and "/home/u" or p, entries = { { name = "marker-d45.ipynb", kind = "file" } } })
        else
          cb(nil, {})
        end
      end
    end
    return c
  end
  package.loaded[EX] = {
    open = function(alias)
      opens[#opens + 1] = { alias = alias, channels = channels(), mark = J._connecting and J._connecting.alias }
      if lists then pcall(J.client_for, alias) end
    end,
    reset = function() end,
    visible_win = function() return nil end,
    current_root = function() return nil end,
  }
  -- What one connect did: STALE, the backend a rebuild left running, is in
  -- routing first; RUN runs the command (J.connect, or the login's end).
  local function connect(run)
    local stale = { job = 1, stops = 0 }
    function stale.stop() stale.stops = stale.stops + 1 end
    J.clients.fake = stale
    notes, curls, opens, spawns = {}, {}, {}, 0
    n0 = #log_lines()
    local ok, err = pcall(run or J.connect, "fake")
    local r = { ok = ok, err = tostring(err), stale = stale, notes = notes, curls = curls, opens = opens,
                spawns = spawns, channels = channels(), client = J.clients.fake, mark = J._connecting }
    r.live = r.client ~= nil and r.client ~= stale and r.client.job ~= nil
    -- the explorer's listing right after: a use of the backend
    local c1, s1 = channels(), spawns
    local okl = pcall(J.client_for, "fake")
    r.after = { ok = okl, channels = channels() - c1, spawns = spawns - s1, same = J.clients.fake == r.client }
    return r
  end
  local function opened_once(r)
    return #r.opens == 1 and r.opens[1].alias == "fake" and r.opens[1].mark == "fake"
  end
  local function shown(r)
    return ("%s; stops %d; opens %s; %d channels, %d spawns; live %s; mark %s; after %s; %s"):format(r.err,
      r.stale.stops, vim.inspect(r.opens, { newline = "", indent = "" }), r.channels, r.spawns, tostring(r.live),
      vim.inspect(r.mark), vim.inspect(r.after, { newline = "", indent = "" }), said(r))
  end
  local function deployed_at_command(label, r, h)
    chk(("D45 %s: the stale backend is stopped, and the explorer opened once, the command's mark set at its call")
        :format(label), r.ok and r.stale.stops == 1 and opened_once(r), shown(r))
    chk(("D45 %s: when the command returns the probe and the upload have run (2 channels, B20), one spawn, and it"
        .. " says %s"):format(label, UPDATED), r.channels == 2 and r.spawns == 1 and note(r, INFO, UPDATED) ~= nil
        and same_file(remote_bin(h), GOOD_BIN), shown(r))
    chk(("D45 %s: a live backend is in routing and no mark is left"):format(label), r.live and r.mark == nil, shown(r))
    chk(("D45 %s: the explorer's listing right after reuses it: no channel, no spawn (B20)"):format(label),
        r.after.ok and r.after.channels == 0 and r.after.spawns == 0 and r.after.same, shown(r))
  end
  local ok, err = pcall(function()
    -- the master up, the explorer listed, the good release
    local h = base_case("d45")
    local r = connect()
    deployed_at_command("listed", r, h)
    io.write(("  B20 a connect with the explorer listed: %d channels, %d spawn; a listing right after: %d channels,"
      .. " %d spawns (load %s)\n"):format(r.channels, r.spawns, r.after.channels, r.after.spawns, loadavg()))
    -- the same again: the deploy record answers, so no channel, one spawn
    r = connect()
    chk("D45 a record hit: no channel, one spawn, the stale backend stopped, the explorer opened once with the mark",
        r.ok and r.channels == 0 and r.spawns == 1 and r.stale.stops == 1 and opened_once(r) and r.live
        and r.mark == nil and r.after.channels == 0 and r.after.spawns == 0, shown(r))
    -- after a login: the master appears once the auth terminal exits 0
    h = base_case("d45-auth")
    set_base(GOOD)
    os.remove(MASTER)
    vim.env.JNV_FAKE_MASTER = MASTER
    local pend
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.jobstart = function(a, o)
      if type(o) == "table" and o.term then pend = o.on_exit; return 4545 end
      return JOBSTART0(a, o)
    end
    local win0 = vim.api.nvim_get_current_win()
    local waiting
    r = connect(function(alias)
      J.connect(alias)
      waiting = { opens = #opens, channels = channels(), spawns = spawns, login = pend ~= nil }
      write_file(MASTER, "")
      pend(4545, 0)
      local fl = false
      vim.wait(10000, function() return #opens > 0 end, 10)
      vim.schedule(function() fl = true end)
      vim.wait(2000, function() return fl end, 5)
    end)
    vim.fn.jobstart = JOBSTART0
    pcall(vim.cmd, "stopinsert")
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if w ~= win0 and #vim.api.nvim_list_wins() > 1 then pcall(vim.api.nvim_win_close, w, true) end
    end
    chk("D45 after the login: while it waits nothing is opened, probed or spawned", waiting ~= nil and waiting.login
        and waiting.opens == 0 and waiting.channels == 0 and waiting.spawns == 0, vim.inspect(waiting))
    deployed_at_command("after the login", r, h)
    vim.env.JNV_FAKE_MASTER = nil
    os.remove(MASTER)
    -- a refused release: its ERROR at the command, the explorer opened once
    h = base_case("d45-refused")
    set_base(TAMPERED)
    r = connect()
    chk("D45 a refused release: its ERROR at the command, the explorer opened once with the mark, one spawn, and the"
        .. " remote keeps OLD", r.ok and note(r, ERROR, REFUSED) ~= nil and r.channels == 1 and r.spawns == 1
        and opened_once(r) and read_file(remote_bin(h)) == "OLD\n" and r.mark == nil, shown(r))
    -- a first listing within 60 s of a failed download: its start is the
    -- command's, so it tries the download at once, and it is the only one
    h = base_case("d45-first")
    vim.env.PATH = FAKEBIN .. ":" .. CURLDIR .. ":" .. PATH0
    local URL = Install._release_base() .. "/" .. TAG .. "/" .. ASSET
    if J._release_dl_failed then J._release_dl_failed[URL] = nil end
    local r0 = deploy()
    chk("D45 set-up: a download that failed, remembered", #r0.curls == 1 and type((J._release_dl_failed or {})[URL])
        == "table", said(r0))
    -- listed: the command's own start is the asked one
    r = connect()
    local tried = #vim.tbl_filter(function(u) return u == URL end, r.curls)
    local warned = #vim.tbl_filter(function(n) return n.level == WARN and n.msg:find(DLFAIL, 1, true) ~= nil end,
      r.notes)
    chk("D45 listed, within 60 s of a failed download: the command's own start is asked (one try, its WARN once),"
        .. " one spawn", r.ok and opened_once(r) and tried == 1 and warned == 1 and r.spawns == 1 and r.live
        and r.mark == nil, shown(r) .. "; tried " .. tried .. ", warned " .. warned)
    lists = true
    r = connect()
    tried = #vim.tbl_filter(function(u) return u == URL end, r.curls)
    warned = #vim.tbl_filter(function(n) return n.level == WARN and n.msg:find(DLFAIL, 1, true) ~= nil end,
      r.notes)
    chk("D45 a first listing within 60 s of a failed download: its start is asked (one try, its WARN once), and it is"
        .. " the only one (one spawn in all)", r.ok and opened_once(r) and tried == 1 and warned == 1
        and r.spawns == 1 and r.live and r.mark == nil, shown(r) .. "; tried " .. tried .. ", warned " .. warned)
    -- the same whose start fails at the spawn: the command makes no second
    J._binary_verified.fake = nil
    spawn_fails = true
    local log0 = #(read_file(Log.path()) or "")
    r = connect()
    spawn_fails = false
    local logged = (read_file(Log.path()) or ""):sub(log0 + 1)
    chk("D45 a first listing whose start fails at the spawn: the command makes no second start (one spawn tried)",
        r.ok and opened_once(r) and r.spawns == 1 and r.mark == nil
        and not logged:find("no backend at connect", 1, true), shown(r) .. "; log: " .. logged:sub(-300))
    lists = false
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    -- The explorers themselves, the tree and the snacks picker one (the
    -- stand-in for Snacks.picker of tests/spec/remote/explorer_list_spec.lua),
    -- each listed by a first :JupynvimConnect; then the remote needs the
    -- release again (its marker gone, no record), and a :JupynvimConnect
    -- with no disconnect deploys at the command. The backend answers every
    -- call, a listing with one file.
    answering = true
    package.loaded[EX] = nil
    local Real = require(EX)
    local picks = {}
    for _, kind in ipairs({ "tree", "picker" }) do
      if kind == "picker" then
        _G.Snacks = { picker = {
          pick = function(o)
            local p = { opts = o, closed = false, focused = 0, pattern = "", items = {} }
            p.matcher = { opts = {} }
            p.input = { filter = { meta = {} } }
            p.list = { set_target = function() end, win = { win = vim.api.nvim_get_current_win() } }
            function p.focus(self) self.focused = self.focused + 1 end
            function p.close(self) self.closed = true; if o.on_close then o.on_close() end end
            function p.find(self)
              local filter = { is_empty = function() return self.pattern == "" end }
              self.items = o.finder(o, { picker = self, filter = filter })
            end
            picks[#picks + 1] = p
            p:find()
            return p
          end,
          get = function() return {} end,
        } }
        package.loaded["snacks"] = _G.Snacks
      end
      local win0 = vim.api.nvim_get_current_win()
      h = base_case("d45-" .. kind)
      local r1 = connect()
      local listed
      if kind == "tree" then
        local w = Real.visible_win("fake")
        listed = w ~= nil and table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), "\n")
          :find("marker-d45.ipynb", 1, true) ~= nil
      else
        listed = #picks == 1 and not picks[1].closed
      end
      chk(("D45 the %s explorer: a first :JupynvimConnect lists it, and its listing's start deploys (2 channels,"
          .. " one spawn, %s)"):format(kind, UPDATED), r1.ok and listed and r1.channels == 2 and r1.spawns == 1
          and note(r1, INFO, UPDATED) ~= nil, shown(r1) .. "; listed " .. tostring(listed))
      clear_record()
      os.remove(remote_bin(h) .. ".sha256")
      r = connect()
      chk(("D45 the %s explorer listed: a :JupynvimConnect with no disconnect deploys at the command (2 channels, one"
          .. " spawn, %s, a live backend), and a listing right after adds none"):format(kind, UPDATED), r.ok
          and r.channels == 2 and r.spawns == 1 and note(r, INFO, UPDATED) ~= nil and r.live and r.mark == nil
          and r.after.channels == 0 and r.after.spawns == 0
          and (kind == "tree" or (#picks == 1 and picks[1].focused >= 1)), shown(r) .. "; picks " .. #picks)
      if kind == "tree" then
        -- listed, and its window closed (the toggle): opening it shows the
        -- tree it has and asks for nothing
        local w = Real.visible_win("fake")
        vim.cmd("vnew")
        if w then pcall(vim.api.nvim_win_close, w, true) end
        local hidden = Real.visible_win("fake") == nil
        clear_record()
        os.remove(remote_bin(h) .. ".sha256")
        r = connect()
        chk(("D45 the tree explorer listed, its window closed: a :JupynvimConnect deploys at the command (2 channels,"
            .. " one spawn, %s) and shows the tree again"):format(UPDATED), hidden and r.ok and r.channels == 2
            and r.spawns == 1 and note(r, INFO, UPDATED) ~= nil and r.live and r.mark == nil
            and Real.visible_win("fake") ~= nil, shown(r) .. "; hidden " .. tostring(hidden))
      end
      pcall(Real.reset, "fake")
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if w ~= win0 and #vim.api.nvim_list_wins() > 1 then pcall(vim.api.nvim_win_close, w, true) end
      end
    end
    answering = false
    _G.Snacks, package.loaded["snacks"] = nil, nil
  end)
  answering = false
  _G.Snacks, package.loaded["snacks"] = nil, nil
  package.loaded[EX] = EX0
  RPC.spawn, vim.fn.jobstart = STUB_SPAWN, JOBSTART0
  vim.env.JNV_FAKE_MASTER = nil
  os.remove(MASTER)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  J.clients.fake, J._connecting = nil, nil
  if J._binary_verified then J._binary_verified.fake = nil end
  for k in pairs(J._release_dl_failed or {}) do J._release_dl_failed[k] = nil end
  if J._dl_failed_for then J._dl_failed_for.fake = nil end
  pcall(J._set_active_alias, nil)
  set_base(GOOD)
  clear_record()
  clear_cache()
  notes = {}
  assert(ok, err)
end)

-- ── D48 the retry walk ───────────────────────────────────────────────────
-- When a deploy runs, whether it tries the release download and what it
-- says of a retry is no list of paths but a product: a state of one alias
-- times an event. The state: the ssh master, a login waiting in its
-- terminal, a backend in routing, the verify, the failed download
-- remembered and its age, the release cached here, the deploy record, and
-- what core_path holds on the remote. The events: a use, :JupynvimConnect
-- with the explorer still to list or already listed, the login's end, a
-- backend's death, a death or a stop with a call in flight whose failure
-- asks for the backend, :JupynvimUseJob, :JupynvimDisconnect, 60 s passing,
-- a Ctrl-C at the probe or at the download, a curl that cannot start, a
-- cache dir that cannot be made, each with the release host's answer where
-- it is asked (out of reach, no such asset, the release).
--
-- The rules are written once below as a model, and every cell the model
-- reaches from its four first states (a master or none, an old backend at
-- core_path or nothing) is run on the real code and compared: the
-- downloads tried, the probes, each WARN, the interrupted line whole, the
-- update notice and the eight state values. Part 1 takes every cell once,
-- by a tour with no reset while a path leads on; part 2 is two seeded
-- walks of 100 steps with no reset at all. The module may keep nothing
-- else that decides a cell: no asked flag, and no mark of a connect once a
-- step has ended.
--
-- The world: a stand-in curl as D44's, a master file, a release whose asset
-- is a backend that answers (one notification frame) and runs until its
-- stdin closes or a signal ends it, the real rpc.lua, an explorer that
-- asks for the backend as its first listing does (or for nothing, once
-- listed), and the login terminal's exit captured.
case("D48 the retry walk", function()
  local Image = require("jupynvim.notebook.image")
  local NETUP, NET404, CURLDIR = tmp .. "/d48-net-up", tmp .. "/d48-net-404", tmp .. "/d48-curl"
  local WM = tmp .. "/d48-master"
  write_file(CURLDIR .. "/curl", ("#!/bin/sh\nif [ -e %s ]; then exec %s \"$@\"; fi\n"
    .. "if [ -e %s ]; then echo 'curl: (22) The requested URL returned error: 404' >&2; exit 22; fi\n"
    .. "echo 'curl: (7) Failed to connect to the release host: Connection refused' >&2\nexit 7\n"):format(
    vim.fn.shellescape(NETUP), vim.fn.shellescape(vim.fn.exepath("curl")), vim.fn.shellescape(NET404)))
  vim.fn.setfperm(CURLDIR .. "/curl", "rwxr-xr-x")
  local STUB_SPAWN, BROWSE0, ATTACH0, JOBSTART0 = RPC.spawn, J.remote_browse, Image.attach, vim.fn.jobstart
  local wait0, curlw = vim.wait, Install._curl
  -- the commands enter insert mode for the login; with 'showmode' a
  -- headless Neovim prints that mode into the rows
  local showmode0 = vim.o.showmode
  vim.o.showmode = false
  local made = {}
  local function tries(r, url)
    return #vim.tbl_filter(function(u) return u == url end, r.curls)
  end
  local function wipe(t)
    for k in pairs(t or {}) do t[k] = nil end
  end
  local ok, err = pcall(function()
    local hw = new_home("d48")
    os.remove(NETUP); os.remove(NET404); os.remove(WM)
    -- every step counts its probes in the fake ssh's log, read whole: the
    -- walk starts with that log empty, so a step reads only the walk's own
    -- lines and not every command the cases before it ran (each case
    -- measures from the length it finds, so none after this one minds)
    write_file(SSHLOG, "")
    vim.env.PATH = FAKEBIN .. ":" .. CURLDIR .. ":" .. PATH0
    vim.env.JNV_FAKE_MASTER = WM
    local BK = "#!/bin/sh\nprintf '\\000\\000\\000\\005\\223\\002\\241x\\220'\nexec cat > /dev/null\n"
    local WREL = release("walk")
    write_file(rel_asset(WREL), BK)
    sign(rel_asset(WREL), RELEASE, NS, rel_asset(WREL) .. ".sig")
    set_base(WREL)
    sig_reset()
    local URL = Install._release_base() .. "/" .. TAG .. "/" .. ASSET
    ---@diagnostic disable-next-line: duplicate-set-field
    Image.attach = function() end
    ---@diagnostic disable-next-line: duplicate-set-field
    RPC.spawn = function(o)
      local c = orig_spawn(o)
      made[#made + 1] = c
      return c
    end
    local browsed, listed_now = 0, false
    ---@diagnostic disable-next-line: duplicate-set-field
    J.remote_browse = function(alias)
      browsed = browsed + 1
      if not listed_now then pcall(J.client_for, alias) end
    end
    -- the login: its terminal's exit, to be called as ssh's end
    local pend, authbuf
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.jobstart = function(a, o)
      if type(o) == "table" and o.term then
        pend, authbuf = o.on_exit, vim.api.nvim_get_current_buf()
        return 4242
      end
      return JOBSTART0(a, o)
    end
    local win0 = vim.api.nvim_get_current_win()
    local function flush()
      local fl = false
      vim.schedule(function() fl = true end)
      wait0(2000, function() return fl end, 1)
    end
    local function close_auth()
      pcall(vim.cmd, "stopinsert")
      if authbuf and vim.api.nvim_buf_is_valid(authbuf) then
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(w) == authbuf and #vim.api.nvim_list_wins() > 1 then
            pcall(vim.api.nvim_win_close, w, true)
          end
        end
        pcall(vim.api.nvim_buf_delete, authbuf, { force = true })
      end
      authbuf = nil
      if vim.api.nvim_win_is_valid(win0) then pcall(vim.api.nvim_set_current_win, win0) end
    end
    -- the backend in routing has answered or ended, and what that
    -- scheduled has run
    local function settle()
      local c = J.clients.fake
      if c and c.pid and not c.dead then wait0(10000, function() return c.heard or c.dead end, 1) end
      flush(); flush()
    end
    -- a fresh world in the first state S: no backend, nothing remembered,
    -- nothing cached or recorded (a tree that kept an asked flag starts
    -- without it)
    local function reset(s)
      for _, c in ipairs(made) do
        if c.pid and not c.dead then pcall(uv.kill, c.pid, "sigkill") end
      end
      wait0(10000, function()
        for _, c in ipairs(made) do
          if not c.dead then return false end
        end
        return true
      end, 1)
      flush(); flush()
      made = {}
      pend = nil
      close_auth()
      J.clients.fake = nil
      J._binary_verified = J._binary_verified or {}
      wipe(J._binary_verified); wipe(J._connect_asked); wipe(J._release_dl_failed); wipe(J._dl_failed_for)
      wipe(J._deploy_said); wipe(J._core_spawns)
      J._slurm_cache = {}
      clear_record(); clear_cache()
      os.remove(NETUP); os.remove(NET404); os.remove(WM)
      os.remove(remote_bin(hw)); os.remove(remote_bin(hw) .. ".sha256")
      if s.rb == "old" then
        write_file(remote_bin(hw), BK)
        vim.fn.setfperm(remote_bin(hw), "rwxr-xr-x")
      end
      if s.master then write_file(WM, "") end
      Install._curl, vim.wait = curlw, wait0
    end

    -- ── the model ──
    -- Rule 1, a start. A use with a backend in routing uses it. Else, when
    -- the verify is not set, a deploy that is not asked for, and the verify
    -- is set; then the spawn. With nothing at core_path the spawn dies
    -- before it answers: the verify is cleared, and the record too when the
    -- verify rested on it alone.
    -- Rule 2, a connect. On a live master the backend is stopped, the
    -- verify cleared, and exactly one start, whose deploy is asked for,
    -- runs at the command. With no master: the login; at its good end the
    -- same, at its bad end nothing. Nothing that happens while the login
    -- waits changes that its deploy is asked for.
    -- Rule 3, a deploy. No master: nothing. The record and the cache both
    -- there: nothing, on the record's word. No cache, a failure under 60 s
    -- old, not asked for: the skip WARN, no probe, no download. Else the
    -- probe, and with no cache the download: out of reach gives the failure
    -- WARN and a failure stamped now; no such asset gives its WARN and no
    -- failure; the release gives the cache and no failure. Then the upload,
    -- unless the remote holds the release, and the record.
    -- Rule 4, an exit. A backend that ends and was not stopped on purpose,
    -- while a failure is remembered: the verify is cleared the moment the
    -- exit is known. A stop on purpose clears nothing, in routing or out.
    -- Rule 5, a deploy stopped short (a Ctrl-C at the probe or at the
    -- download, a curl that cannot start, a cache dir that cannot be made)
    -- leaves the failure as it was. An interrupted notice ends
    -- "; :JupynvimConnect retries" while the failure is under 60 s old with
    -- nothing cached, else "; the next connect retries".
    -- Rule 6, a disconnect: no master, no backend, the verify and the
    -- record cleared.
    local function key(s)
      return (s.master and "M" or "m") .. (s.auth and "A" or "a") .. (s.bk and "B" or "b") .. (s.V and "V" or "v")
        .. (s.cached and "C" or "c") .. (s.rec and "R" or "r") .. " F=" .. s.F .. " rb=" .. s.rb
    end
    local EVENTS = { "auth_fail", "die", "disconnect", "age" }
    for _, b in ipairs({ "use", "connect", "auth_ok" }) do
      -- with a Ctrl-C at the download or at the probe, a curl that cannot
      -- start, a cache dir that cannot be made
      for _, c in ipairs({ "dl", "pr", "nc", "mk" }) do EVENTS[#EVENTS + 1] = b .. "_c" .. c end
    end
    -- lconnect, lauth_ok: the same with the explorer already listed (it
    -- asks for no backend when the command opens it)
    for _, b in ipairs({ "use", "connect", "auth_ok", "die_ask", "stop_ask", "use_job", "lconnect", "lauth_ok" }) do
      for _, n in ipairs({ "down", "404", "up" }) do EVENTS[#EVENTS + 1] = b .. "@" .. n end
    end
    -- an event's name: its base, what stops its deploy, the host's answer,
    -- and whether the explorer is already listed
    local function parts(ev)
      local net = ev:match("@(%w+)$") or "down"
      ev = ev:gsub("@%w+$", "")
      local base, cc = ev:match("^(.-)_c(%a%a)$")
      base = base or ev
      local listed = base == "lconnect" or base == "lauth_ok"
      if listed then base = base:sub(2) end
      return base, cc == "pr" and "probe" or cc, net, listed
    end
    -- the state after EV in state S0 and what must be tried and said, or
    -- nil when EV is no cell there
    local function model(s0, ev)
      local s = vim.deepcopy(s0)
      local o = { tries = 0, probes = 0, again = false, fail = false, absent = false, updated = false,
        nocurl = false, store = false }
      local base, cc, net = parts(ev)
      local used, consulted = false, false
      -- returns true when the verify rests on the deploy record alone
      local function deploy_m(asked)
        if not s.master then return end
        if s.rec and s.cached then return true end
        if not s.cached and s.F == "fresh" and not asked then o.again = true; return end
        o.probes = 1
        if cc == "probe" then used = true; o.intr = "remote check interrupted"; return end
        if not s.cached then
          if cc == "mk" then used = true; o.store = true; return end
          o.tries = 1
          if cc == "dl" then used = true; o.intr = "download interrupted"; return end
          if cc == "nc" then used = true; o.nocurl = true; return end
          consulted = true
          if net == "down" then o.fail = true; s.F = "fresh"; return end
          if net == "404" then o.absent = true; s.F = "none"; return end
          s.F = "none"; s.cached = true
        end
        if s.rb ~= "new" then o.updated = true; s.rb = "new" end
        s.rec = true
      end
      local function start(asked)
        if s.bk then return end
        local trusted
        if not s.V then trusted = deploy_m(asked); s.V = true end
        if s.rb == "none" then
          -- nothing to run there: the start dies before it answers
          s.V = false
          if trusted then s.rec = false end
        else
          s.bk = true
        end
      end
      if base == "use" then
        if s.bk and cc then return nil end
        start(false)
      elseif base == "connect" then
        if s.master then
          s.bk = false; s.V = false; start(true)
        else
          if s.auth or cc then return nil end
          s.auth = true
        end
      elseif base == "auth_ok" then
        if not s.auth then return nil end
        s.auth = false; s.master = true; s.bk = false; s.V = false; start(true)
      elseif base == "auth_fail" then
        if not s.auth then return nil end
        s.auth = false
      elseif base == "die" then
        if not s.bk then return nil end
        s.bk = false
        if s.F ~= "none" then s.V = false end
      elseif base == "die_ask" then
        if not s.bk then return nil end
        s.bk = false
        if s.F ~= "none" then s.V = false end
        start(false)
      elseif base == "stop_ask" then
        if not s.bk then return nil end
        s.bk = false
        start(false)
      elseif base == "use_job" then
        s.bk = false
        if not s.master then
          if s.auth then return nil end
          s.auth = true
        else
          start(false)
        end
      elseif base == "disconnect" then
        s.master = false; s.bk = false; s.V = false; s.rec = false
      elseif base == "age" then
        if s.F ~= "fresh" then return nil end
        s.F = "old"
      end
      -- the host's answer is a cell only where the host is asked
      if net ~= "down" and not consulted then return nil end
      -- what stops a deploy is a cell only where the deploy reaches it
      if cc and not used then return nil end
      if o.intr then
        o.intr = o.intr .. (s.F == "fresh" and "; :JupynvimConnect retries" or "; the next connect retries")
      end
      return s, o
    end

    -- ── the events on the real code ──
    local function arm(cc)
      if cc == "dl" then
        ---@diagnostic disable-next-line: duplicate-set-field
        Install._curl = function(args)
          curls[#curls + 1] = args[#args]
          Install._curl = curlw
          return "", false, -2, true
        end
      elseif cc == "nc" then
        ---@diagnostic disable-next-line: duplicate-set-field
        Install._curl = function(args)
          curls[#curls + 1] = args[#args]
          Install._curl = curlw
          return "walk: curl could not be started", false, nil, false
        end
      elseif cc == "mk" then
        vim.fn.delete(RELDIR, "rf")
        write_file(RELDIR, "a file where the cache dir goes\n")
      elseif cc == "probe" then
        local n = #spawned
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.wait = function(ms, ...)
          local last = spawned[#spawned]
          if #spawned > n and type(last) == "table" and table.concat(last, " "):find(" jnv-probe ", 1, true) then
            vim.wait = wait0
            return false, -2
          end
          return wait0(ms, ...)
        end
      end
    end
    local function run_event(ev)
      local base, cc, net, listed = parts(ev)
      listed_now = listed
      os.remove(NET404); os.remove(NETUP)
      if net == "404" then write_file(NET404, "") elseif net == "up" then write_file(NETUP, "") end
      arm(cc)
      if base == "use" then
        pcall(J.client_for, "fake")
        settle()
      elseif base == "connect" then
        pcall(J.connect, "fake")
        pcall(vim.cmd, "stopinsert")
        settle()
      elseif base == "auth_ok" or base == "auth_fail" then
        local f = pend
        pend = nil
        if f then
          local b0 = browsed
          if base == "auth_ok" then write_file(WM, "") end
          f(4242, base == "auth_ok" and 0 or 255)
          if base == "auth_ok" then vim.wait(10000, function() return browsed > b0 end, 1) end
          flush()
          close_auth()
          settle()
        end
      elseif base == "die" then
        local c = J.clients.fake
        if c and c.pid then
          uv.kill(c.pid, "sigkill")
          wait0(10000, function() return c.dead end, 1)
        end
        flush(); flush()
      elseif base == "die_ask" or base == "stop_ask" then
        local c = J.clients.fake
        if c and c.pid then
          local fired = false
          c:call("ping", {}, function()
            pcall(J.client_for, "fake")
            fired = true
          end)
          if base == "die_ask" then uv.kill(c.pid, "sigkill") else c:stop() end
          wait0(10000, function() return fired end, 1)
        end
        settle()
      elseif base == "use_job" then
        pcall(J.use_job, "fake", "")
        pcall(vim.cmd, "stopinsert")
        settle()
      elseif base == "disconnect" then
        pcall(J.disconnect, "fake")
        flush(); flush()
      elseif base == "age" then
        local f = (J._release_dl_failed or {})[URL]
        if type(f) == "table" then f.at = f.at - 61000 end
      end
      Install._curl, vim.wait = curlw, wait0
      if vim.fn.isdirectory(RELDIR) == 0 then os.remove(RELDIR) end
    end
    local function real_state()
      local c = J.clients.fake
      local f = (J._release_dl_failed or {})[URL]
      return {
        master = exists(WM), auth = pend ~= nil,
        bk = c ~= nil and c.job ~= nil and not c.stopping,
        V = (J._binary_verified or {}).fake == true,
        F = type(f) ~= "table" and "none" or (uv.now() - f.at < 60000 and "fresh" or "old"),
        cached = exists(CACHED) and exists(CACHED .. ".sig"), rec = record() ~= nil,
        connecting = J._connecting ~= nil,
        rb = not exists(remote_bin(hw)) and "none" or exists(remote_bin(hw) .. ".sha256") and "new" or "old",
      }
    end

    -- ── the model's graph ──
    local INITS = {}
    for _, m in ipairs({ true, false }) do
      for _, rb in ipairs({ "old", "none" }) do
        INITS[#INITS + 1] = { master = m, auth = false, bk = false, V = false, F = "none", cached = false,
          rec = false, rb = rb }
      end
    end
    local states, order = {}, {}
    do
      local q = {}
      for _, s in ipairs(INITS) do
        states[key(s)] = s; q[#q + 1] = s; order[#order + 1] = key(s)
      end
      local i = 1
      while q[i] do
        for _, ev in ipairs(EVENTS) do
          local s1 = model(q[i], ev)
          if s1 and not states[key(s1)] then
            states[key(s1)] = s1; q[#q + 1] = s1; order[#order + 1] = key(s1)
          end
        end
        i = i + 1
      end
    end
    local visited, total, cells, bad, steps = {}, 0, 0, 0, 0
    for _, k in ipairs(order) do
      visited[k] = {}
      for _, ev in ipairs(EVENTS) do
        if model(states[k], ev) then total = total + 1 end
      end
    end
    chk("D48 the model reaches 44 states and 485 cells", #order == 44 and total == 485,
        ("%d states, %d cells"):format(#order, total))
    local function open_event(s)
      for _, ev in ipairs(EVENTS) do
        if model(s, ev) and not visited[key(s)][ev] then return ev end
      end
    end
    -- the events from S to the nearest state with a cell not yet taken
    local function path_on(s)
      local from, q, i = { [key(s)] = false }, { s }, 1
      while q[i] do
        local u = q[i]
        if open_event(u) then
          local p, k = {}, key(u)
          while from[k] do
            table.insert(p, 1, from[k].ev)
            k = from[k].k
          end
          return p, u
        end
        for _, ev in ipairs(EVENTS) do
          local s1 = model(u, ev)
          if s1 and from[key(s1)] == nil then
            from[key(s1)] = { ev = ev, k = key(u) }
            q[#q + 1] = s1
          end
        end
        i = i + 1
      end
    end
    local cur, world
    local function fresh(init)
      reset(init)
      cur, world = init, init
    end
    local first_bad = {}
    -- one event on the real code, compared with the model; false when it
    -- differs, and then a fresh world
    local function step(ev, tag)
      local s1, o = model(cur, ev)
      steps = steps + 1
      notes, curls = {}, {}
      local n0 = #log_lines()
      run_event(ev)
      local all, probes = log_lines(), 0
      for i = n0 + 1, #all do
        if all[i]:sub(1, 4) == "run " and all[i]:find("uname -sm", 1, true) then probes = probes + 1 end
      end
      local r = { notes = notes, curls = curls }
      local intr
      for _, nn in ipairs(notes) do
        if not intr and nn.msg:find("interrupted", 1, true) then intr = nn.msg:gsub("^jupynvim: fake: ", "") end
      end
      local got = { tries = tries(r, URL), probes = probes, again = note(r, WARN, DLFAIL_AGAIN) ~= nil,
        fail = note(r, WARN, DLFAIL) ~= nil, absent = note(r, WARN, "jupynvim: fake: no signed v") ~= nil,
        intr = intr, updated = note(r, INFO, "updated on fake") ~= nil,
        nocurl = note(r, WARN, "jupynvim: fake: curl not found") ~= nil,
        store = note(r, WARN, "jupynvim: fake: could not store the backend download") ~= nil }
      local rs = real_state()
      local diff = {}
      for _, k in ipairs({ "tries", "probes", "again", "fail", "absent", "intr", "updated", "nocurl", "store" }) do
        -- a probe a Ctrl-C ended may not have reached the remote
        if got[k] ~= o[k] and not (k == "probes" and o.intr and o.intr:find("^remote check")) then
          diff[#diff + 1] = ("%s: want %s, got %s"):format(k, tostring(o[k]), tostring(got[k]))
        end
      end
      for _, k in ipairs({ "master", "auth", "bk", "V", "F", "cached", "rec", "rb" }) do
        if rs[k] ~= s1[k] then diff[#diff + 1] = ("state %s: want %s, got %s"):format(k, tostring(s1[k]), tostring(rs[k])) end
      end
      if rs.connecting then diff[#diff + 1] = "the connect's mark is left set" end
      if #diff > 0 then
        bad = bad + 1
        local line = ("%s [%s] + %s: %s; said: %s"):format(tag, key(cur), ev, table.concat(diff, "; "), said(r))
        if #first_bad < 3 then first_bad[#first_bad + 1] = line end
        io.write("  D48 differs, " .. line .. "\n")
        fresh(world)
        return false
      end
      cur = s1
      -- time does not pass in the model: the failure keeps its age
      local f = (J._release_dl_failed or {})[URL]
      if type(f) == "table" then f.at = uv.now() - (cur.F == "old" and 61000 or 0) end
      return true
    end

    -- ── part 1: every cell once ──
    local t0 = uv.hrtime()
    fresh(INITS[1])
    while cells < total do
      local ev = open_event(cur)
      if ev then
        visited[key(cur)][ev] = true
        cells = cells + 1
        step(ev, "the cell")
      else
        local p, target = path_on(cur)
        if not p then
          -- nothing left from here: a fresh world that leads to one
          for _, init in ipairs(INITS) do
            p, target = path_on(init)
            if p then
              fresh(init)
              break
            end
          end
        end
        if not p then break end
        local reached = true
        for _, pe in ipairs(p) do
          if not step(pe, "on the way to [" .. key(target) .. "], the step") then
            reached = false
            break
          end
        end
        if not reached then
          -- the way there differs from the model: that state's open cells
          -- are not reached, and fail as such
          for _, oe in ipairs(EVENTS) do
            if model(target, oe) and not visited[key(target)][oe] then
              visited[key(target)][oe] = true
              cells = cells + 1
              bad = bad + 1
              io.write(("  D48 differs, not reached: [%s] + %s\n"):format(key(target), oe))
            end
          end
        end
      end
    end
    local t1 = uv.hrtime()
    chk(("D48 every cell of the retry model (%d cells, %d steps)"):format(cells, steps), cells == total and bad == 0,
        ("%d of %d cells taken, %d differ; the first: %s"):format(cells, total, bad, table.concat(first_bad, " // ")))
    io.write(("  D48 part 1: %.1f s (load %s)\n"):format((t1 - t0) / 1e9, loadavg()))

    -- ── part 2: two seeded walks, no reset ──
    local bad1, steps1 = bad, steps
    first_bad = {}
    local REVENTS = {}
    for _, ev in ipairs(EVENTS) do
      if not ev:find("@up", 1, true) then REVENTS[#REVENTS + 1] = ev end
    end
    for seed, init in ipairs({ INITS[1], INITS[4] }) do
      local x = seed * 7919
      local function rnd(n)
        x = (x * 1103515245 + 12345) % 2147483648
        return math.floor(x / 65536) % n + 1
      end
      fresh(init)
      for _ = 1, 100 do
        local ev
        repeat ev = REVENTS[rnd(#REVENTS)] until model(cur, ev)
        step(ev, "seed " .. seed * 7919 .. ", the step")
      end
    end
    chk(("D48 two seeded walks (%d steps)"):format(steps - steps1), bad == bad1,
        ("%d differ; the first: %s"):format(bad - bad1, table.concat(first_bad, " // ")))
    io.write(("  D48 part 2: %.1f s (load %s)\n"):format((uv.hrtime() - t1) / 1e9, loadavg()))
    chk("D48 the module keeps no asked flag", J._connect_asked == nil, vim.inspect(J._connect_asked))
    reset({ master = false, rb = "none" })
  end)
  -- the world as it was, whatever the walk found
  Image.attach, J.remote_browse, vim.fn.jobstart, vim.wait, Install._curl = ATTACH0, BROWSE0, JOBSTART0, wait0, curlw
  for _, c in ipairs(made) do
    if c.pid and not c.dead then
      pcall(uv.kill, c.pid, "sigkill")
      vim.wait(10000, function() return c.dead end, 10)
    end
  end
  RPC.spawn, J.clients.fake = STUB_SPAWN, nil
  vim.o.showmode = showmode0
  vim.env.JNV_FAKE_MASTER = nil
  os.remove(WM); os.remove(NETUP); os.remove(NET404)
  if vim.fn.isdirectory(RELDIR) == 0 then os.remove(RELDIR) end
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  J._connecting = nil
  J._binary_verified = {}
  J._slurm_cache = {}
  wipe(J._release_dl_failed); wipe(J._dl_failed_for); wipe(J._deploy_said); wipe(J._core_spawns)
  pcall(J._set_active_alias, nil)
  if J._remote_homes then J._remote_homes.fake = nil end
  set_base(GOOD)
  sig_reset()
  clear_record()
  clear_cache()
  notes = {}
  assert(ok, err)
end)

-- ── N1 the notices fit the message line at 80 columns ───────────────────
case("N1 the notices fit the message line at 80 columns", function()
  vim.o.columns = 80
  local ok, err = pcall(function()
    local room = vim.v.echospace
    base_case("n1-cut")
    vim.env.JNV_FAKE_TRUNCATE = "4096"
    local okd, r = pcall(deploy)
    vim.env.JNV_FAKE_TRUNCATE = nil
    assert(okd, r)
    chk("N1 a refused upload gives its short form", note(r, ERROR, "jupynvim: fake refused the backend") ~= nil, said(r))
    local h = base_case("n1-none")
    set_base(NONE)
    local r2 = deploy()
    chk("N1 not published gives its short form", note(r2, WARN, "jupynvim: fake: no signed backend") ~= nil, said(r2))
    chk("N1 setup", read_file(remote_bin(h)) == "OLD\n")
    -- dev_core with no build, and a download that fails
    base_case("n1-dev")
    P.dev_core = true
    vim.fn.delete(PLUG .. "/core/target", "rf")
    local okv, r3 = pcall(deploy)
    P.dev_core = nil
    assert(okv, r3)
    chk("N1 dev_core with no build gives its line", note(r3, WARN, "jupynvim: fake: no cross build for dev_core; run :JupynvimCrossBuild") ~= nil, said(r3))
    base_case("n1-dl")
    vim.env.JUPYNVIM_RELEASE_BASE = "https://127.0.0.1:1/n1/releases"
    local r4 = deploy()
    set_base(GOOD)
    chk("N1 a failed download gives its line, naming dev_core and local_core", note(r4, WARN, DLFAIL) ~= nil, said(r4))
    base_case("n1-dl-again")
    vim.env.JUPYNVIM_RELEASE_BASE = "https://127.0.0.1:1/n1/releases"
    local r5 = deploy()
    set_base(GOOD)
    chk("N1 the same download again gives its line, naming :JupynvimConnect, which fits",
        note(r5, WARN, DLFAIL_AGAIN) ~= nil and #DLFAIL_AGAIN <= room, said(r5))
    -- the release cached first (the signature check's own temp files need
    -- the real tempname), then a deploy that cannot copy it
    base_case("n1-nocopy")
    deploy()
    clear_record()
    new_home("n1-nocopy")
    vim.fn.setfperm(RO, "r-x------")
    local okc, r6 = pcall(with_tempname, RO, deploy)
    vim.fn.setfperm(RO, "rwx------")
    assert(okc, r6)
    chk("N1 a copy that cannot be made gives its line", note(r6, WARN, COPYFAIL) ~= nil, said(r6))
    -- a release cache that cannot be stored (D23), and where its line does
    -- not fit, its short form
    base_case("n1-local")
    vim.fn.mkdir(vim.fs.dirname(RELDIR), "p")
    write_file(RELDIR, "a file where the release cache would go\n")
    local okl, r7 = pcall(deploy)
    local STORE = "jupynvim: fake: could not store the backend download; see the log"
    local okn, r8, room60 = false, nil, nil
    if okl then
      vim.o.columns = 60
      room60 = vim.v.echospace
      okn, r8 = pcall(deploy)
      vim.o.columns = 80
    end
    os.remove(RELDIR)
    assert(okl, r7)
    assert(okn, r8)
    chk("N1 a release cache that cannot be stored gives its line", note(r7, WARN, STORE) ~= nil, said(r7))
    chk(("N1 where that does not fit (%d cells), its short form"):format(room60),
        #STORE > room60 and #r8.notes == 1 and r8.notes[1].level == WARN
          and r8.notes[1].msg == "jupynvim: fake: backend not stored", said(r8))
    chk(("N1 and it fits in %d cells"):format(room60), #r8.notes[1].msg <= room60, said(r8))
    -- the self-test's temp files cannot be written here (D25), and where
    -- its line does not fit, its short form
    base_case("n1-tmp")
    local okt, r9 = pcall(with_unwritable_tmp, deploy)
    local okt60, r10, room60t = false, nil, nil
    if okt then
      vim.o.columns = 60
      room60t = vim.v.echospace
      sig_reset()
      okt60, r10 = pcall(with_unwritable_tmp, deploy)
      vim.o.columns = 80
    end
    assert(okt, r9)
    assert(okt60, r10)
    chk("N1 a temp dir the self-test cannot write gives its line", #r9.notes == 1 and r9.notes[1].level == WARN
        and r9.notes[1].msg == TMPWARN, said(r9))
    chk(("N1 where that does not fit (%d cells), its short form"):format(room60t),
        #TMPWARN > room60t and #r10.notes == 1 and r10.notes[1].level == WARN
          and r10.notes[1].msg == "jupynvim: fake: backend not checked", said(r10))
    chk(("N1 and that fits in %d cells"):format(room60t), #r10.notes[1].msg <= room60t, said(r10))
    -- a core_path whose $ names no variable
    base_case("n1-dollar")
    P.core_path = "$1/jupynvim-core"
    local okq, r11 = pcall(deploy)
    P.core_path = CORE0
    assert(okq, r11)
    chk("N1 a $ that names no variable gives its line", #r11.notes == 1 and r11.notes[1].msg == DOLLARWARN, said(r11))
    -- a core_path that does not resolve there, and one that resolves to a
    -- path with a quote: neither line fits, so each its short form
    base_case("n1-noresolve")
    P.core_path, P.local_core = "${NOPE:?unset}/jupynvim-core", tmp .. "/mine-d15/jupynvim-core"
    local okn, r12 = pcall(deploy)
    base_case("n1-badresolved")
    P.core_path = "$Q/jupynvim-core"
    vim.env.JNV_FAKE_SHELL = env_shell("/bin/sh", { Q = "it's" })
    local okb, r13 = pcall(deploy)
    vim.env.JNV_FAKE_SHELL = nil
    P.core_path, P.local_core = CORE0, nil
    assert(okn, r12)
    assert(okb, r13)
    chk(("N1 %s does not fit, so its short form"):format(NORESOLVE), #NORESOLVE > room and #r12.notes == 1
        and r12.notes[1].level == WARN and r12.notes[1].msg == "jupynvim: fake: bad core_path", said(r12))
    chk(("N1 %s does not fit, so its short form"):format(BADRESOLVED), #BADRESOLVED > room and #r13.notes == 1
        and r13.notes[1].level == WARN and r13.notes[1].msg == "jupynvim: fake: bad core_path", said(r13))
    local all = vim.list_slice(r.notes)
    for _, x in ipairs({ r2, r3, r4, r5, r6, r7, r9, r11, r12, r13 }) do vim.list_extend(all, x.notes) end
    for _, n in ipairs(all) do
      chk(("N1 %q fits in %d cells"):format(n.msg:sub(1, 40), room), #n.msg <= room and not n.msg:find("\n"), #n.msg)
    end
  end)
  vim.o.columns = 200
  assert(ok, err)
end)

-- ── N2 the upload's own notices at 50 columns ───────────────────────────
-- The first connect after an update from a narrow window: the notice that
-- the download starts, the one that the upload starts, the update's and
-- the one for an upload that got no answer each go up in a form that fits
-- (signing_screen G5 shows the connect on a real screen), and at 200
-- columns whole.
case("N2 the upload's notices fit the message line at 50 columns", function()
  local NOANSWER = stub_dir("noanswer-shell-n2", { sh = table.concat({ "#!/bin/sh",
    'case "$2" in *jnv-deploy*) exit 3 ;; esac', 'exec /bin/sh "$@"', "" }, "\n") })
  local function notes_are(r, want)
    if #r.notes ~= #want then return false end
    for i, w in ipairs(want) do
      if r.notes[i].level ~= w[1] or r.notes[i].msg ~= w[2] then return false end
    end
    return true
  end
  local ok, err = pcall(function()
    for _, cols in ipairs({ 50, 200 }) do
      vim.o.columns = cols
      local room = vim.v.echospace
      local h = base_case("n2-good-" .. cols)
      local okd, r = pcall(deploy)
      assert(okd, r)
      chk(("N2 at %d columns: the release went up"):format(cols), same_file(remote_bin(h), GOOD_BIN), said(r))
      local want = cols == 50 and {
        { INFO, "jupynvim: downloading backend ..." },
        { INFO, "jupynvim: uploading backend ..." },
        { INFO, "jupynvim: backend updated on fake" },
      } or {
        { INFO, ("jupynvim: downloading the signed v%s backend for fake ..."):format(VERSION) },
        { INFO, "jupynvim: uploading backend to fake ..." },
        { INFO, ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION) },
      }
      chk(("N2 at %d columns: the download's notice, the upload's, then the update's"):format(cols), notes_are(r, want),
          said(r))
      h = base_case("n2-noanswer-" .. cols)
      local log0 = #(read_file(Log.path()) or "")
      vim.env.JNV_FAKE_SHELL = NOANSWER .. "/sh"
      local okn, rn = pcall(deploy)
      vim.env.JNV_FAKE_SHELL = nil
      assert(okn, rn)
      chk(("N2 at %d columns: no answer, the remote keeps OLD, no record"):format(cols),
          read_file(remote_bin(h)) == "OLD\n" and record() == nil, vim.inspect(record()))
      local nwant = cols == 50 and {
        { INFO, "jupynvim: downloading backend ..." },
        { INFO, "jupynvim: uploading backend ..." },
        { ERROR, "jupynvim: backend upload failed" },
      } or {
        { INFO, ("jupynvim: downloading the signed v%s backend for fake ..."):format(VERSION) },
        { INFO, "jupynvim: uploading backend to fake ..." },
        { ERROR, "jupynvim: binary upload to fake failed (exit 3)" },
      }
      chk(("N2 at %d columns: no answer, the download's and the upload's notices, then the ERROR"):format(cols),
          notes_are(rn, nwant), said(rn))
      for _, n in ipairs(vim.list_extend(vim.list_slice(r.notes), rn.notes)) do
        chk(("N2 at %d columns: %q is one line that fits %d cells"):format(cols, n.msg:sub(1, 40), room),
            #n.msg <= room and not n.msg:find("\n"), #n.msg)
      end
      local logged = (read_file(Log.path()) or ""):sub(log0 + 1)
      chk(("N2 at %d columns: the log says the upload gave no answer"):format(cols),
          logged:find("remote fake: the upload gave no answer (exit 3)", 1, true) ~= nil)
    end
  end)
  vim.env.JNV_FAKE_SHELL = nil
  vim.o.columns = 200
  clear_record()
  assert(ok, err)
end)

-- ── H1 :checkhealth names what each profile uploads ─────────────────────
case("H1 checkhealth names what each remote profile uploads", function()
  local saved = J.config.remote
  J.config.remote = {
    a_rel = { host = "u@a.invalid" },
    b_dev = { host = "u@b.invalid", dev_core = true },
    c_mine = { host = "u@c.invalid", local_core = tmp .. "/mine/jupynvim-core" },
    d_job = { transport_cmd = { "true" } },
  }
  local ok, text = pcall(function()
    vim.opt.runtimepath:prepend(REPO)
    vim.cmd("checkhealth jupynvim")
    io.write("\n")
    vim.wait(2000, function() return #vim.api.nvim_buf_get_lines(0, 0, -1, false) > 3 end, 20)
    local t = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    vim.cmd("bwipeout!")
    return t
  end)
  J.config.remote = saved
  assert(ok, text)
  chk("H1 a remote deploy section", text:find("jupynvim: remote deploy", 1, true) ~= nil, text)
  chk("H1 a profile with no opt-in uploads the signed release",
      text:find("a_rel: uploads the signed release", 1, true) ~= nil, text)
  chk("H1 dev_core uploads your own build", text:find("b_dev: uploads your own build (dev_core)", 1, true) ~= nil, text)
  chk("H1 local_core names its file",
      text:find("c_mine: uploads your own build (local_core " .. tmp .. "/mine/jupynvim-core)", 1, true) ~= nil, text)
  chk("H1 a transport_cmd profile uploads nothing",
      text:find("d_job: its transport_cmd starts the backend; nothing is uploaded", 1, true) ~= nil, text)
  chk("H1 it says what a remote other than Linux gets",
      text:find("a remote other than Linux gets nothing uploaded unless its profile sets local_core", 1, true) ~= nil, text)
  -- from a machine that cannot check the release (here: no release key)
  -- the release cannot go up: said, with the way on. With no curl, the same
  -- when the release is not cached here (the remote's arch from the deploy
  -- record; with no record, a release cached for some arches only cannot
  -- be downloaded here), and nothing to warn of when it is. A check that
  -- could not run (a temp dir it cannot write, no answer in time) holds
  -- only for now: the release cannot go up right now, and the advice is
  -- the check's own, above.
  local KEYS = PLUG .. "/keys/allowed_signers"
  local keys_text = read_file(KEYS)
  local NOCURLH = link_dir("h1-no-curl", { "sh", "ssh-keygen", "shasum", "sha256sum" })
  local SLOWKG = stub_dir("h1-slow-keygen", { ["ssh-keygen"] = "#!/bin/sh\nexec sleep 5\n" })
  local function health()
    vim.cmd("checkhealth jupynvim")
    io.write("\n")
    vim.wait(2000, function() return #vim.api.nvim_buf_get_lines(0, 0, -1, false) > 3 end, 20)
    local t = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    vim.cmd("bwipeout!")
    return t
  end
  local function cache_triple(t)
    write_file(RELDIR .. "/" .. TAG .. "/jupynvim-core-" .. t, "x")
    write_file(RELDIR .. "/" .. TAG .. "/jupynvim-core-" .. t .. ".sig", "x")
  end
  local T0 = Install.SIG_TIMEOUT_MS
  -- the release cache of the cases before, put back after
  local SAVED_REL = RELDIR .. ".h1-saved"
  vim.fn.delete(SAVED_REL, "rf")
  if exists(RELDIR) then assert(os.rename(RELDIR, SAVED_REL)) end
  J.config.remote = { a_rel = { host = "u@a.invalid" } }
  local h = {}
  local ok2, err2 = pcall(function()
    -- with auto_install = false a connect uploads no release, and nothing
    -- about the release can stand in its way
    J.config.auto_install = false
    J.config.remote.b_dev = { host = "u@b.invalid", dev_core = true }
    J.config.remote.c_mine = { host = "u@c.invalid", local_core = tmp .. "/mine/jupynvim-core" }
    h.off = health()
    J.config.remote = { a_rel = { host = "u@a.invalid" } }
    h.off_only = health()
    write_file(KEYS, "# no key\n")
    sig_reset()
    h.off_nokey = health()
    J.config.auto_install = nil
    h.nokey = health()
    write_file(KEYS, keys_text)
    sig_reset()
    vim.env.PATH = FAKEBIN .. ":" .. NOCURLH
    clear_cache()
    J._deploy_record_clear("a_rel")
    h.nocurl = health()
    cache_triple(TRIPLE)
    J._deploy_record_set("a_rel", HERE_ARCH, "x", "u@a.invalid", "~/.local/bin/jupynvim-core")
    h.cached = health()
    J._deploy_record_clear("a_rel")
    h.some = health()
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    sig_reset()
    vim.fn.setfperm(RO, "r-x------")
    local okt, tt = pcall(with_tempname, RO, health)
    vim.fn.setfperm(RO, "rwx------")
    assert(okt, tt)
    h.tmp = tt
    sig_reset()
    -- a Ctrl-C during the check, which vim.system's wait turns into a kill
    local real_wait, n0 = vim.wait, #spawned
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.wait = function(ms, ...)
      if #spawned > n0 and is_keygen(spawned[#spawned]) then
        vim.wait = real_wait
        return false, -2
      end
      return real_wait(ms, ...)
    end
    local okh, th = pcall(health)
    vim.wait = real_wait
    assert(okh, th)
    h.ctrlc = th
    sig_reset()
    Install.SIG_TIMEOUT_MS = 300
    vim.env.PATH = SLOWKG .. ":" .. FAKEBIN .. ":" .. PATH0
    h.slow = health()
  end)
  Install.SIG_TIMEOUT_MS = T0
  J.config.auto_install = nil
  vim.fn.setfperm(RO, "rwx------")
  write_file(KEYS, keys_text)
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  J._deploy_record_clear("a_rel")
  clear_cache()
  if exists(SAVED_REL) then assert(os.rename(SAVED_REL, RELDIR)) end
  sig_reset()
  J.config.remote = saved
  assert(ok2, err2)
  local function has(t, part) return type(t) == "string" and t:find(part, 1, true) ~= nil end
  local MINE = "Set dev_core = true or local_core = <path> in remote.a_rel to upload a build of your own"
  local CURLMINE = "Install curl, or set dev_core = true or local_core = <path> in remote.a_rel to upload a build of your own"
  local NOCURL = "(curl is not on PATH; release downloads need it)"
  local OFFLINE = "a_rel: uploads nothing: auto_install is off; dev_core or local_core uploads your own build"
  chk("H1 with auto_install = false a profile with no opt-in uploads nothing, and says what would",
      has(h.off, OFFLINE) and not has(h.off, "a_rel: uploads the signed release"), h.off)
  chk("H1 with auto_install = false the opt-ins still upload",
      has(h.off, "b_dev: uploads your own build (dev_core)") and has(h.off, "c_mine: uploads your own build (local_core "), h.off)
  chk("H1 with auto_install = false dev_core still is a Linux build", has(h.off, "a remote other than Linux gets nothing uploaded"), h.off)
  chk("H1 with auto_install = false and no opt-in nothing goes up, so no word about Linux builds",
      has(h.off_only, OFFLINE) and not has(h.off_only, "a remote other than Linux"), h.off_only)
  chk("H1 with auto_install = false and no release key the line is the same, with no way on to give",
      has(h.off_nokey, OFFLINE) and not has(h.off_nokey, "a_rel: uploads the signed release"), h.off_nokey)
  chk("H1 with no release key here, the release cannot go up from here, and dev_core or local_core is the way",
      has(h.nokey, "a_rel: uploads the signed release, which cannot go up from here (keys/allowed_signers lists no release key)")
        and has(h.nokey, MINE), h.nokey)
  chk("H1 with no curl here and nothing cached, the same, naming curl, and the way on: curl, dev_core or local_core",
      has(h.nocurl, "a_rel: uploads the signed release, which cannot go up from here " .. NOCURL)
        and has(h.nocurl, CURLMINE), h.nocurl)
  chk("H1 with no curl here and the release cached for the arch the deploy record names, it goes up: no warning",
      has(h.cached, "a_rel: uploads the signed release, cached here") and not has(h.cached, "a_rel: uploads the signed release, which"),
      h.cached)
  chk("H1 with no curl here, no record and the release cached for one arch of two, it cannot be downloaded here",
      has(h.some, "a_rel: uploads the signed release, which cannot be downloaded here " .. NOCURL)
        and has(h.some, CURLMINE), h.some)
  chk("H1 with a temp dir the check cannot write, the release cannot go up right now, the advice the check's own",
      has(h.tmp, "a_rel: uploads the signed release, which cannot go up right now (the signature self-test could not write its files in "
        .. RO .. "/t)") and has(h.tmp, "Do what the release check above advises; the next connect checks again")
        and has(h.tmp, "free space there, or set TMPDIR") and not has(h.tmp, MINE), h.tmp)
  chk("H1 with a Ctrl-C during the check, the release cannot go up right now, and the advice is to check again",
      has(h.ctrlc, "prebuilt downloads are refused: ssh-keygen was interrupted")
        and has(h.ctrlc, "The check was interrupted: run :checkhealth again")
        and has(h.ctrlc, "a_rel: uploads the signed release, which cannot go up right now (ssh-keygen was interrupted)")
        and not has(h.ctrlc, MINE) and not has(h.ctrlc, "Install OpenSSH 8.1"), h.ctrlc)
  chk("H1 with an ssh-keygen that gives no answer in time, the release cannot go up right now",
      has(h.slow, "a_rel: uploads the signed release, which cannot go up right now (ssh-keygen gave no answer within 300 ms)")
        and has(h.slow, "Do what the release check above advises; the next connect checks again") and not has(h.slow, MINE),
      h.slow)
end)

-- ── C1 :JupynvimCrossBuild says who gets its build ──────────────────────
case("C1 :JupynvimCrossBuild says the build is for dev_core profiles", function()
  require("jupynvim.backend.commands").install(J, require("jupynvim.notebook.image"))
  local real_systemlist = vim.fn.systemlist
  local sys = vim.system
  local function finish(argv, _, cb)
    local res = { code = 0, stdout = "", stderr = "" }
    if cb then cb(res) end
    return { wait = function() return res end, argv = argv }
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.system = finish
  vim.fn.systemlist = function() return { "x86_64-unknown-linux-musl", "aarch64-apple-darwin" } end
  local got = {}
  local ok, err = pcall(function()
    for _, cols in ipairs({ 200, 80 }) do
      vim.o.columns = cols
      notes = {}
      vim.cmd("JupynvimCrossBuild")
      vim.wait(2000, function()
        for _, n in ipairs(notes) do if n.msg:find("built", 1, true) then return true end end
        return false
      end, 10)
      for _, n in ipairs(notes) do
        if n.level == INFO and n.msg:find("built", 1, true) then got[cols] = n.msg end
      end
    end
  end)
  vim.system, vim.fn.systemlist = sys, real_systemlist
  vim.o.columns = 200
  assert(ok, err)
  chk("C1 the build's notice says profiles with dev_core = true get it on their next connect",
      got[200] == "jupynvim: x86_64-unknown-linux-musl built; uploaded on the next connect of profiles with dev_core = true",
      tostring(got[200]))
  chk("C1 and at 80 columns it fits the message line and still names dev_core",
      got[80] ~= nil and #got[80] <= 68 and got[80]:find("dev_core = true", 1, true) ~= nil, tostring(got[80]))
end)

-- ── C2 :JupynvimCrossBuild on a machine with no Rust toolchain ──────────
-- The dev_core WARN sends such a machine here: no rustup, or a cargo that
-- cannot start, gives one notice with the one-time setup, never an error
-- out of the command.
case("C2 :JupynvimCrossBuild with no rustup or no cargo says what to install", function()
  local real_systemlist, sys = vim.fn.systemlist, vim.system
  local ok, err = pcall(function()
    -- no rustup: vim.fn.systemlist raises, as it does for a program that is
    -- not there
    vim.fn.systemlist = function(argv)
      error(("Vim:E475: Invalid value for argument cmd: '%s' is not executable"):format(argv[1]))
    end
    notes = {}
    local okc, cerr = pcall(vim.cmd, "JupynvimCrossBuild")
    chk("C2 no rustup: the command raised no error", okc, cerr)
    chk("C2 no rustup: one WARN naming rustup and the one-time setup", #notes == 1 and notes[1].level == WARN
        and notes[1].msg:find("needs rustup, which is not on PATH; one-time setup: install Rust (rustup)", 1, true) ~= nil,
        said({ notes = notes }))
    -- rustup lists a target, and the build (the plugin's own command)
    -- cannot start
    vim.fn.systemlist = function() return { "x86_64-unknown-linux-musl" } end
    J._cross_build_cmd = orig_cross
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.system = function(argv)
      error(("ENOENT: no such file or directory (cmd): '%s'"):format(argv[1]))
    end
    notes = {}
    okc, cerr = pcall(vim.cmd, "JupynvimCrossBuild")
    chk("C2 no cargo: the command raised no error", okc, cerr)
    chk("C2 no cargo: the start, then one ERROR naming the program and the one-time setup",
        #notes == 2 and notes[2].level == ERROR
          and notes[2].msg:find("x86_64-unknown-linux-musl build could not start cargo (", 1, true) ~= nil
          and notes[2].msg:find("one-time setup: install Rust (rustup)", 1, true) ~= nil, said({ notes = notes }))
  end)
  vim.fn.systemlist, vim.system = real_systemlist, sys
  cross_fails()
  notes = {}
  assert(ok, err)
end)

-- ── O1 a notice cut to the room by cells ────────────────────────────────
-- An alias in CJK, emoji or with combining marks counts as it shows: a
-- line that fits on screen stays whole, and a cut ends between characters,
-- never inside one or between a letter and its combining mark.
case("O1 a notice fits and is cut by cells, never inside a character", function()
  local N = require("jupynvim.native")
  local cells = vim.fn.strdisplaywidth
  local ok, err = pcall(function()
    vim.o.columns = 51
    local room = vim.v.echospace
    local alias = "超级计算机集群"
    local short = "jupynvim: backend updated on " .. alias
    local got = N._one_line(("jupynvim: backend v%s updated on %s (signature checked)"):format(VERSION, alias), short)
    chk(("O1 at %d cells a CJK alias is cut between characters (%q)"):format(room, got), utf8_whole(got), got)
    chk(("O1 and the cut fits (%d cells) and is the most of the short form that does"):format(cells(got)),
        cells(got) <= room and cells(got) >= room - 1 and short:sub(1, #got) == got, got)
    vim.o.columns = 50
    room = vim.v.echospace
    local cjk = "jupynvim: " .. alias .. " connected"
    chk(("O1 a line of %d cells (%d bytes) fits %d cells whole"):format(cells(cjk), #cjk, room),
        N._one_line(cjk, "jupynvim: connected") == cjk, N._one_line(cjk, "jupynvim: connected"))
    local comb = "jupynvim: " .. ("e\204\129"):rep(40)
    local got2 = N._one_line(comb, comb)
    chk(("O1 a cut never parts a letter from its combining mark (%d cells, ends %q)"):format(cells(got2), got2:sub(-3)),
        cells(got2) == room and got2:sub(-3) == "e\204\129", got2)
    local emoji = "jupynvim: backend updated on " .. ("\240\159\154\128"):rep(10)
    local got3 = N._one_line(emoji, emoji)
    chk(("O1 wide emoji are cut whole (%d cells)"):format(cells(got3)), utf8_whole(got3) and cells(got3) <= room, got3)
    chk("O1 a line break becomes a space", N._one_line("jupynvim: a\n  b") == "jupynvim: a b",
        N._one_line("jupynvim: a\n  b"))
    local blank = N._one_line("jupynvim: authenticate u_fake_invalid below", "jupynvim: authenticate u_fake_invalid below")
    chk(("O1 a cut does not end on a blank (%q)"):format(blank), blank == "jupynvim: authenticate u_fake_invalid", blank)
  end)
  vim.o.columns = 200
  assert(ok, err)
end)

-- ── D41 a directory another Neovim is making at the same moment ─────────
-- mkdir(dir, "p") stops with an error when another process makes a parent
-- first, which first connects started together on a cold cache reach. Here
-- every try loses that race, one level further each time.
case("D41 a directory another Neovim is making at the same moment", function()
  local real_mkdir, cache0 = vim.fn.mkdir, CACHE
  local lost = 0
  local function race_under(root)
    lost = 0
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.mkdir = function(dir, ...)
      if dir:sub(1, #root) ~= root or vim.fn.isdirectory(dir) == 1 then return real_mkdir(dir, ...) end
      local level = dir
      while vim.fn.isdirectory(vim.fs.dirname(level)) ~= 1 do level = vim.fs.dirname(level) end
      real_mkdir(level)
      lost = lost + 1
      error("Vim:E739: Cannot create directory " .. level .. ": File exists")
    end
  end
  local ok, err = pcall(function()
    -- the release folder and the tag's folder in it
    local h = base_case("d41")
    race_under(RELDIR)
    local r = deploy()
    vim.fn.mkdir = real_mkdir
    chk("D41 no release folder: both levels lost, and the deploy goes up", lost == 2 and r.ok and #r.runs == 2
        and same_file(remote_bin(h), GOOD_BIN), lost .. " " .. tostring(r.err) .. " " .. said(r))
    -- a cache with nothing in it: the control socket's folder comes first
    h = base_case("d41-cold")
    CACHE = tmp .. "/cache-d41"
    race_under(CACHE)
    r = deploy()
    vim.fn.mkdir = real_mkdir
    chk("D41 a cold cache: all four levels lost, and the deploy goes up", lost == 4 and r.ok and #r.runs == 2
        and same_file(remote_bin(h), GOOD_BIN), lost .. " " .. tostring(r.err) .. " " .. said(r))
    -- the deploy record's own write
    CACHE = tmp .. "/cache-d41-record"
    race_under(CACHE)
    local wrote, why = pcall(J._deploy_record_set, "fake", HERE_ARCH, GOOD_SHA, P.host, P.core_path)
    vim.fn.mkdir = real_mkdir
    chk("D41 the deploy record: its folder lost, and it is written", wrote and lost == 2 and record() ~= nil, why)
    CACHE = cache0
    -- as many levels as the path has can be lost
    local deep = tmp .. "/d41-deep/a/b/c"
    race_under(tmp .. "/d41-deep")
    local reached = Install._make_dir(deep)
    vim.fn.mkdir = real_mkdir
    chk("D41 four levels, each lost in turn: it is made", reached == true and lost == 4
        and vim.fn.isdirectory(deep) == 1, lost)
    -- a directory that cannot be made is still said to be so
    write_file(tmp .. "/d41-file", "")
    local made, cause = Install._make_dir(tmp .. "/d41-file/below")
    chk("D41 a file in the way: not made, and why", made == false and tostring(cause):find("E739", 1, true) ~= nil, cause)
    -- the logger's folder, made as the plugin loads, before anything else
    CACHE = tmp .. "/cache-d41-log"
    race_under(CACHE)
    local loaded = package.loaded["jupynvim.log"]
    package.loaded["jupynvim.log"] = nil
    local okl, fresh = pcall(require, "jupynvim.log")
    package.loaded["jupynvim.log"] = loaded
    vim.fn.mkdir = real_mkdir
    chk("D41 the logger: its folder lost as the plugin loads, and it loads and logs", okl and lost == 2
        and vim.fn.isdirectory(CACHE .. "/jupynvim") == 1 and pcall(fresh.warn, "d41")
        and (read_file(CACHE .. "/jupynvim/lua.log") or ""):find("d41", 1, true) ~= nil, tostring(fresh) .. " " .. lost)
    CACHE = cache0
    -- every directory another Neovim can be making goes through that one
    -- place; a tempname() is this Neovim's alone
    for _, file in ipairs({ "install", "connect" }) do
      local plain = {}
      for line in (read_file(REPO .. "/lua/jupynvim/backend/" .. file .. ".lua") or ""):gmatch("[^\n]+") do
        if line:find("vim.fn.mkdir", 1, true) and not line:find("^%s*%-%-") then plain[#plain + 1] = vim.trim(line) end
      end
      local want = file == "install"
        and { 'local ok, err = pcall(vim.fn.mkdir, dir, "p")', 'local made = pcall(vim.fn.mkdir, dir, "p", 448)' } or {}
      chk(("D41 %s.lua has no other mkdir"):format(file), vim.deep_equal(plain, want), vim.inspect(plain))
    end
    -- and no file of the plugin lets that error out
    local bare = {}
    for _, path in ipairs(vim.fs.find(function(n) return n:find("%.lua$") ~= nil end,
      { path = REPO .. "/lua", type = "file", limit = math.huge })) do
      for line in (read_file(path) or ""):gmatch("[^\n]+") do
        if line:find("vim.fn.mkdir(", 1, true) and not line:find("^%s*%-%-") then
          bare[#bare + 1] = path:sub(#REPO + 2) .. ": " .. vim.trim(line)
        end
      end
    end
    chk("D41 no file under lua/ calls mkdir with nothing to catch its error", #bare == 0, vim.inspect(bare))
  end)
  vim.fn.mkdir = real_mkdir
  CACHE = cache0
  clear_record()
  assert(ok, err)
end)

-- ── D42 auto_install = false ────────────────────────────────────────────
-- The option promises that nothing is downloaded without being asked, and a
-- connect does not ask. So a profile with no opt-in gets no download and no
-- upload, whether nothing is cached here, the release is, or a deploy record
-- vouches for one, at no ssh channel. Nothing is said of it: a backend
-- placed there by hand runs, the log has the line, and it is kept for the
-- spawn, whose exit, when no backend is there, says
-- auto_install is off; no backend started (O2 (ix)). A build of your own is
-- asked for, so it still goes up.
local AUTO_OFF = "jupynvim: fake: auto_install is off; backend not uploaded"
local AUTO_GONE = "jupynvim: fake: auto_install is off; no backend started"
case("D42 auto_install = false fetches and uploads no release", function()
  local function off_deploy()
    J.config.auto_install = false
    local log0 = #(read_file(Log.path()) or "")
    local okd, r = pcall(deploy)
    J.config.auto_install = nil
    assert(okd, r)
    r.logged = (read_file(Log.path()) or ""):sub(log0 + 1)
    return r
  end
  local function left_alone(label, r)
    chk(label .. ": no download, no ssh channel, no ssh-keygen", #r.curls == 0 and #r.runs == 0 and r.keygens == 0,
        ("%d curls, %d keygens, runs %s"):format(#r.curls, r.keygens, runs_of(r)))
    chk(label .. ": no notice", #r.notes == 0, said(r))
    chk(label .. ": the log names the option and both opt-ins", r.logged:find("auto_install = false", 1, true) ~= nil
        and r.logged:find("dev_core = true or local_core = <path> in remote.fake", 1, true) ~= nil, r.logged:sub(-400))
    local kept = J._deploy_said.fake or {}
    chk(label .. ": kept for the spawn, which says it only when no backend starts, marked as not said",
        kept.level == WARN and kept.line == AUTO_OFF and kept.short == "jupynvim: fake: auto_install is off"
          and kept.gone == AUTO_GONE and kept.unsaid == "auto_install is off", vim.inspect(kept))
  end
  local ok, err = pcall(function()
    -- nothing here yet, and a release host that would answer
    local h = base_case("d42")
    local r = off_deploy()
    left_alone("D42 nothing cached", r)
    chk("D42 nothing cached: the remote keeps OLD, with no marker, no record and nothing in the cache",
        read_file(remote_bin(h)) == "OLD\n" and not exists(remote_bin(h) .. ".sha256") and record() == nil
        and #cache_files() == 0, vim.inspect(cache_files()))
    -- a release host that cannot be reached costs nothing, and nothing is
    -- remembered of it
    clear_record(); clear_cache()
    vim.env.JUPYNVIM_RELEASE_BASE = "https://127.0.0.1:1/d42/releases"
    r = off_deploy()
    set_base(GOOD)
    left_alone("D42 a release host out of reach", r)
    local tried = vim.tbl_filter(function(url) return url:find("/d42/", 1, true) ~= nil end,
      vim.tbl_keys(J._release_dl_failed or {}))
    chk("D42 a release host out of reach: no failure is remembered", #tried == 0, vim.inspect(tried))
    -- the option on again: the same remote gets the release
    r = deploy()
    chk("D42 with the option on, the same connect goes up", #r.curls == 2 and same_file(remote_bin(h), GOOD_BIN), said(r))
    -- a deploy record and the release cached
    local rec = record()
    r = off_deploy()
    left_alone("D42 a record, the release cached", r)
    chk("D42 a record, the release cached: the record stands, and this connect does not rest on it",
        vim.deep_equal(record(), rec) and (J._record_trusted or {}).fake == nil, vim.inspect(record()))
    -- a deploy record with nothing cached, which would download first
    clear_cache()
    r = off_deploy()
    left_alone("D42 a record, nothing cached", r)
    chk("D42 a record, nothing cached: nothing in the cache", #cache_files() == 0, vim.inspect(cache_files()))
    -- the release cached and no record, which would probe and go up
    h = base_case("d42-cached")
    deploy()
    clear_record()
    h = new_home("d42-cached")
    r = off_deploy()
    left_alone("D42 the release cached, no record", r)
    chk("D42 the release cached, no record: the remote keeps OLD", read_file(remote_bin(h)) == "OLD\n" and record() == nil)
    -- a build of your own is asked for
    h = base_case("d42-local")
    local mine = tmp .. "/d42-mine/jupynvim-core"
    write_file(mine, "mine")
    P.local_core = mine
    r = off_deploy()
    P.local_core = nil
    chk("D42 local_core goes up, with no download", read_file(remote_bin(h)) == "mine" and #r.curls == 0
        and r.answer == "jnv-deploy ok unsigned" and not note(r, WARN, "auto_install"), said(r))
    h = base_case("d42-dev")
    P.dev_core = true
    local art_dir = PLUG .. "/core/target/" .. TRIPLE .. "/release"
    ---@diagnostic disable-next-line: duplicate-set-field
    J._cross_build_cmd = function()
      return { "/bin/sh", "-c", 'mkdir -p "$1" && printf dev > "$1/jupynvim-core"', "sh", art_dir }
    end
    vim.fn.delete(PLUG .. "/core/target", "rf")
    r = off_deploy()
    P.dev_core = nil
    chk("D42 dev_core goes up, with no download", read_file(remote_bin(h)) == "dev" and #r.curls == 0
        and r.answer == "jnv-deploy ok unsigned" and not note(r, WARN, "auto_install"), said(r))
    -- nothing said at any width (O2 (ix) has the exit's line at each)
    for _, cols in ipairs({ 80, 50 }) do
      vim.o.columns = cols
      h = base_case("d42-" .. cols)
      r = off_deploy()
      vim.o.columns = 200
      chk(("D42 at %d columns: no notice"):format(cols), #r.notes == 0, said(r))
    end
  end)
  J.config.auto_install = nil
  P.dev_core, P.local_core = nil, nil
  J._cross_build_cmd = orig_cross
  vim.o.columns = 200
  set_base(GOOD)
  clear_record()
  assert(ok, err)
end)

-- ── A1 the auth split's bar fits its window ─────────────────────────────
-- The bar is a space and then the hint: the long form is taken only when
-- both fit, so at one cell short of that the short form shows, never a
-- long form cut at its first letter. A real auth terminal (fake ssh -N
-- asking for the password); the width the bar takes is Neovim's own
-- (nvim_eval_statusline). signing_screen G7a and G7b show the bar on a
-- real screen.
case("A1 the auth split's bar fits its window", function()
  local MASTER = tmp .. "/a1-master"
  local ok, err = pcall(function()
    vim.env.JNV_FAKE_MASTER = MASTER
    os.remove(MASTER)
    local want = {
      [61] = " authenticate fake here; press i to type",
      [62] = " jupynvim: authenticate fake here; press i if you clicked away",
    }
    for _, cols in ipairs({ 61, 62 }) do
      vim.o.columns = cols
      notes = {}
      local before = vim.api.nvim_get_current_win()
      J.connect("fake")
      local w = vim.api.nvim_get_current_win()
      local b = vim.api.nvim_win_get_buf(w)
      local job = vim.b[b].terminal_job_id
      local bar = vim.wo[w].winbar
      local width = vim.api.nvim_win_get_width(w)
      -- measured whole: without maxwidth the result is cut to the window,
      -- so a bar wider than the window would measure the window's width
      local took = vim.api.nvim_eval_statusline(bar, { winid = w, use_winbar = true, maxwidth = 1000 }).width
      chk(("A1 at %d columns a fresh connect opens the auth split (%s)"):format(cols, tostring(job)),
          w ~= before and job ~= nil)
      chk(("A1 at %d columns its bar is %q (%q)"):format(cols, want[cols], bar), bar == want[cols], bar)
      chk(("A1 at %d columns the bar takes %d cells, at most the window's %d"):format(cols, took, width),
          took <= width, took)
      if job then stop_login(job, b) end
      vim.cmd("stopinsert")
      local flushed = false
      vim.schedule(function() flushed = true end)
      vim.wait(2000, function() return flushed end, 5)
      if vim.api.nvim_win_is_valid(w) and #vim.api.nvim_list_wins() > 1 then pcall(vim.api.nvim_win_close, w, true) end
      if vim.api.nvim_buf_is_valid(b) then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    end
  end)
  vim.env.JNV_FAKE_MASTER = nil
  os.remove(MASTER)
  vim.o.columns = 200
  notes = {}
  assert(ok, err)
end)

-- ── N3 every connect notice, from each entry point ──────────────────────
-- Each notice is one line that fits (the auth notice, a session profile's,
-- :JupynvimUseJob's, a disconnect's, a browse with no master, a profile or
-- host that does not exist), with a :redraw before and after it so that,
-- inside an Ex command, the next message replaces it instead of taking a
-- second row (signing_screen G6 to G9 show that on a real screen). When
-- :JupynvimUseJob has to connect first, the connect's notice, which says
-- where to type the password, is the one left. A backend stopped on
-- purpose says nothing of its exit; one that died says so in one line.
case("N3 every connect notice is one line with a redraw on each side", function()
  local Explorer = require("jupynvim.remote.explorer")
  local real_cmd, real_jobstart = vim.cmd, vim.fn.jobstart
  local real_open, real_reset = Explorer.open, Explorer.reset
  local real_hosts, real_spawn = J._ssh_config_hosts, RPC.spawn
  local events = {}
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.notify = function(msg, level)
    notes[#notes + 1] = { msg = tostring(msg), level = level }
    events[#events + 1] = "note"
  end
  vim.cmd = setmetatable({}, {
    __call = function(_, c, ...)
      if c == "redraw" then events[#events + 1] = "redraw" end
      if c == "startinsert" then return end
      return real_cmd(c, ...)
    end,
    __index = function(_, k) return real_cmd[k] end,
  })
  local auth_job
  vim.fn.jobstart = function(_, o) auth_job = o; return 1 end
  Explorer.open, Explorer.reset = function() end, function() end
  J._ssh_config_hosts = function() return {} end
  local exits = {}
  ---@diagnostic disable-next-line: duplicate-set-field
  RPC.spawn = function(opts)
    local c = real_spawn(opts)
    -- a backend that answered: the notice of :JupynvimUseJob that the alias runs in the job
    -- waits for the answer, and a backend that exits after it says so as one that was up
    c.heard = true
    exits[#exits + 1] = { client = c, on_exit = opts.on_exit }
    return c
  end
  local MASTER = tmp .. "/n3-master"
  -- run fn and what it scheduled; its notices, and whether each had a
  -- redraw right before and after
  local function run_notes(fn)
    notes, events = {}, {}
    local okf, ferr = pcall(fn)
    assert(okf, ferr)
    local flushed = false
    vim.schedule(function() flushed = true end)
    vim.wait(2000, function() return flushed end, 5)
    pcall(real_cmd, "silent! only")
    local framed = true
    local n = 0
    for i, e in ipairs(events) do
      if e == "note" then
        n = n + 1
        if events[i - 1] ~= "redraw" or events[i + 1] ~= "redraw" then framed = false end
      end
    end
    return notes, framed and n == #notes
  end
  local function is(got, want)
    if #got ~= #want then return false end
    for i, w in ipairs(want) do
      if got[i].level ~= w[1] or got[i].msg ~= w[2] then return false end
    end
    return true
  end
  local function shown(got)
    local t = {}
    for _, n in ipairs(got) do t[#t + 1] = ("[%s] %s"):format(tostring(n.level), n.msg) end
    return table.concat(t, " / ")
  end
  local all = {}
  local ok, err = pcall(function()
    -- Client:stop on a real process marks it stopped on purpose, and its
    -- exit still arrives
    local code
    local c = orig_spawn({ cmd = { "/bin/sleep", "30" }, on_exit = function(n) code = n end })
    c:stop()
    chk("N3 Client:stop marks the client as stopped on purpose", c.stopping == true, tostring(c.stopping))
    vim.wait(5000, function() return code ~= nil end, 10)
    chk("N3 and its exit still arrives", code ~= nil)
    -- on_gone runs when the client lets go of its job, first of all: before
    -- on_exit, which decides what becomes of the calls in flight, and so before
    -- they are failed
    local seq, in_gone = {}, nil
    local g
    g = orig_spawn({ cmd = { "/bin/sh", "-c", "cat > /dev/null" },
      on_gone = function()
        in_gone = { dead = g.dead, job = g.job }
        seq[#seq + 1] = "gone"
      end,
      on_exit = function() seq[#seq + 1] = "exit" end })
    g:call("x", {}, function() seq[#seq + 1] = "call" end)
    uv.kill(g.pid, "sigkill")
    vim.wait(5000, function() return #seq >= 3 end, 10)
    chk("N3 on_gone runs the moment the exit is known: before on_exit, which decides the calls in flight, and before"
        .. " they are failed", table.concat(seq, " ") == "gone exit call", table.concat(seq, " "))
    chk("N3 and inside on_gone the client is dead and has no job", in_gone ~= nil and in_gone.dead == true
        and in_gone.job == nil, vim.inspect(in_gone))
    -- an on_gone that raises an error does not stop the exit
    local gone_code, exit_code
    orig_spawn({ cmd = { "/bin/sh", "-c", "exit 7" },
      on_gone = function(n)
        gone_code = n
        error("an error of the owner's")
      end,
      on_exit = function(n) exit_code = n end })
    vim.wait(5000, function() return exit_code ~= nil end, 10)
    chk("N3 an on_gone that raises an error does not stop the exit: on_exit still runs, and both get the exit code",
        gone_code == 7 and exit_code == 7, tostring(gone_code) .. " " .. tostring(exit_code))
    for _, cols in ipairs({ 50, 200 }) do
      vim.o.columns = cols
      local room = vim.v.echospace
      local narrow = cols == 50
      local function expect(label, fn, want)
        local got, framed = run_notes(fn)
        chk(("N3 at %d columns: %s"):format(cols, label), is(got, want), shown(got))
        chk(("N3 at %d columns: %s, a redraw before and after each notice"):format(cols, label), framed,
            table.concat(events, " "))
        for _, n in ipairs(got) do all[#all + 1] = { n = n, room = room, cols = cols } end
      end
      local AUTH = narrow and "jupynvim: authenticate fake below"
        or "jupynvim: authenticate fake in the split below (press i to type)"
      -- no master yet: the auth terminal
      vim.env.JNV_FAKE_MASTER = MASTER
      os.remove(MASTER)
      local bar
      expect("a fresh connect gives the auth notice", function()
        J.connect("fake")
        bar = vim.wo.winbar
      end, { { INFO, AUTH } })
      local BAR = narrow and " authenticate fake here; press i to type"
        or " jupynvim: authenticate fake here; press i if you clicked away"
      chk(("N3 at %d columns: the auth split's bar says: %s"):format(cols, BAR), bar == BAR, bar)
      -- an auth that fails: its split says so; and one whose split was
      -- closed by hand first still gives its notice
      local FAILED = narrow and "jupynvim: connect failed (code=255)" or "jupynvim: fake connect failed (code=255)"
      local failbar
      expect("a failed auth says so", function()
        J.connect("fake")
        local win = vim.api.nvim_get_current_win()
        auth_job.on_exit(1, 255)
        local flushed = false
        vim.schedule(function() flushed = true end)
        vim.wait(2000, function() return flushed end, 5)
        failbar = vim.api.nvim_win_is_valid(win) and vim.wo[win].winbar or "(no window)"
      end, { { INFO, AUTH }, { WARN, FAILED } })
      local FAILBAR = narrow and " jupynvim: connect failed (code=255)"
        or " jupynvim: fake connect failed (code=255); :q closes this split"
      chk(("N3 at %d columns: and its split's bar says: %s"):format(cols, FAILBAR), failbar == FAILBAR, failbar)
      expect("a failed auth whose split was closed by hand", function()
        J.connect("fake")
        real_cmd("close")
        auth_job.on_exit(1, 255)
      end, { { INFO, AUTH }, { WARN, FAILED } })
      -- the alias a host gives (u_fake_invalid, 14 cells) does not fit a
      -- 50 column message line in either notice: each is its whole form
      -- with no alias, never a cut inside the alias
      expect("a session profile, then the auth notice", function() J.connect_adhoc("u@fake.invalid") end, {
        { INFO, narrow and "jupynvim: session profile added"
          or "jupynvim: session profile u_fake_invalid -> u@fake.invalid; add it to config.remote to keep it" },
        { INFO, narrow and "jupynvim: authenticate below"
          or "jupynvim: authenticate u_fake_invalid in the split below (press i to type)" },
      })
      J.config.remote.u_fake_invalid = nil
      expect(":JupynvimUseJob with no master: its notice, then the auth notice last",
        function() J.use_job("fake", "4242") end, {
          { INFO, narrow and "jupynvim: fake -> job 4242" or "jupynvim: fake -> job 4242 (connecting)" },
          { INFO, AUTH },
        })
      expect("a browse with no master", function() J.remote_browse("fake") end, {
        { WARN, narrow and "jupynvim: fake not connected" or "jupynvim: fake not connected; run :JupynvimConnect fake first" },
      })
      -- the master up: :JupynvimUseJob deploys, then names the job last
      vim.env.JNV_FAKE_MASTER = nil
      base_case("n3-job-" .. cols)
      J.clients.fake = nil
      J._binary_verified = {}
      expect(":JupynvimUseJob with the master up: the deploy, then the job", function() J.use_job("fake", "4242") end, {
        { INFO, narrow and "jupynvim: downloading backend ..."
          or ("jupynvim: downloading the signed v%s backend for fake ..."):format(VERSION) },
        { INFO, narrow and "jupynvim: uploading backend ..." or "jupynvim: uploading backend to fake ..." },
        { INFO, narrow and "jupynvim: backend updated on fake"
          or ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION) },
        { INFO, "jupynvim: fake -> job 4242" },
      })
      -- the backend it spawned: stopped on purpose (the mark Client:stop
      -- sets, checked on a real process below) it says nothing; a death
      -- says so in one line
      local last = exits[#exits]
      expect("a backend stopped on purpose says nothing of its exit", function()
        last.client.stopping = true
        last.on_exit(143)
        vim.wait(200, function() return false end, 10)
      end, {})
      expect("a backend that died says so", function()
        last.client.stopping = nil
        last.on_exit(127)
        vim.wait(2000, function() return #notes > 0 end, 10)
      end, { { WARN, "jupynvim-core (fake) exited (code=127)" } })
      expect(":JupynvimUseJob with no job id: back to the login node", function() J.use_job("fake", "") end, {
        { INFO, narrow and "jupynvim: fake -> login node" or "jupynvim: fake -> login node (no slurm)" },
      })
      J._slurm_cache = {}
      expect("a disconnect", function() J.disconnect("fake") end, { { INFO, "jupynvim: fake control socket closed" } })
      expect("a profile that does not exist", function() J.connect("nope") end, {
        { ERROR, "jupynvim: no remote profile 'nope'" },
      })
      expect(":JupynvimConnect of a name that is no profile nor host", function() real_cmd("JupynvimConnect nosuchhost") end, {
        { WARN, narrow and "jupynvim: no profile 'nosuchhost'"
          or "jupynvim: no profile or ssh-config host 'nosuchhost'; use user@host for a new one" },
      })
    end
  end)
  vim.cmd, vim.fn.jobstart = real_cmd, real_jobstart
  Explorer.open, Explorer.reset = real_open, real_reset
  J._ssh_config_hosts, RPC.spawn = real_hosts, real_spawn
  vim.notify = function(msg, level) notes[#notes + 1] = { msg = tostring(msg), level = level } end
  vim.env.JNV_FAKE_MASTER = nil
  J.config.remote.u_fake_invalid = nil
  J._slurm_cache, J.clients.fake, J._binary_verified = {}, nil, {}
  vim.o.columns = 200
  clear_record()
  assert(ok, err)
  for _, a in ipairs(all) do
    chk(("N3 at %d columns: %q is one line that fits %d cells"):format(a.cols, a.n.msg:sub(1, 40), a.room),
        vim.fn.strdisplaywidth(a.n.msg) <= a.room and not a.n.msg:find("\n"), vim.fn.strdisplaywidth(a.n.msg))
  end
end)

-- ── O2 a refused deploy, then a backend that cannot start ───────────────
-- After this session's deploy for a remote gave a WARN or ERROR, a backend
-- there that dies before it answers with 127 (nothing at its path) or 126
-- (a file that cannot run) died for want of what the notice says did not go
-- up: the deploy's notice is shown again, at its level, in the longest form
-- that fits and saying no backend started, in place of the spawn's exit,
-- which goes to the log. Another early exit, one after a deploy
-- that said nothing worse than INFO, and a 127 or 126 of a setup_cmd or a
-- slurm wrapper (the profile's, or the srun :JupynvimUseJob puts in front)
-- still say the backend exited. A deploy that found no curl here, or that
-- raised an error, is a deploy that gave a WARN. The backend here really
-- starts: ssh is the fake one, which runs the remote's login shell in the
-- case's home. (x): what the callers of that backend say of their call.
case("O2 a refused deploy is the last notice when the backend cannot start", function()
  local stub = RPC.spawn
  local exited, spawn_word0
  ---@diagnostic disable-next-line: duplicate-set-field
  RPC.spawn = function(opts)
    local inner = opts.on_exit
    -- what rpc.lua passes on_exit and takes back from it (what becomes of each call in flight)
    opts.on_exit = function(code, signal, pending)
      local disposition = inner(code, signal, pending)
      exited = code
      return disposition
    end
    -- the command the wrapper's sh evals: its JNV_CMD word, read as a shell reads it
    local word = type(opts.cmd) == "table" and tostring(opts.cmd[#opts.cmd] or ""):match("^exec env JNV_CMD=(.-) JNV_REC=")
    spawn_word0 = word and unquote(word) or nil
    return orig_spawn(opts)
  end
  -- one connect of `fake` to a release REL, the remote's backend SEED
  -- (nil: no file; "OLD": the text OLD, mode 0644; else an executable
  -- script), the remote's login shell SHELL (nil: /bin/sh), BEFORE (when
  -- given) called right before the connect, INFLIGHT (when set) a call
  -- made as the spawn returns, as the explorer's first listing is, and
  -- "stop" a stop landing as the backend exits by itself: its notices, the
  -- exit, what the log gained, what that call heard
  local function attempt(name, rel, seed, shell, before, inflight)
    local h = base_case(name)
    set_base(rel)
    vim.env.JNV_FAKE_SHELL = shell
    if seed == nil then
      os.remove(remote_bin(h))
    elseif seed ~= "OLD" then
      write_file(remote_bin(h), seed)
      vim.fn.setfperm(remote_bin(h), "rwxr-xr-x")
    end
    notes, exited, spawn_word0 = {}, nil, nil
    J.clients.fake = nil
    J._binary_verified = {}
    local log0 = #(read_file(Log.path()) or "")
    if before then before() end
    local okc, cerr = pcall(J.client_for, "fake")
    local heard
    if okc and inflight then cerr:call("ping", {}, function(e, res) heard = e or tostring(res) end) end
    if okc and inflight == "stop" then cerr.stopping = true end
    vim.wait(20000, function() return exited ~= nil end, 10)
    local flushed = false
    vim.schedule(function() flushed = true end)
    vim.wait(2000, function() return flushed end, 5)
    vim.env.JNV_FAKE_SHELL = nil
    assert(okc, cerr)
    return { notes = notes, code = exited, logged = (read_file(Log.path()) or ""):sub(log0 + 1),
             inline = inline_word(spawn_word0), heard = heard }
  end
  local function last(r) return r.notes[#r.notes] or {} end
  local REFUSED = ("jupynvim: fake: v%s backend refused: bad signature"):format(VERSION)
  local STARTED = "; no backend started"
  -- A missing backend: exec of a missing file exits 127 in dash (the login
  -- shell of Debian and Ubuntu, used here where it exists) and in bash 4
  -- or newer; macOS's bash 3.2, /bin/sh here, exits 126. A spawn with no
  -- probe before it (inline) has the remote's /bin/sh run the backend, so
  -- its code is the one that sh gives, measured here.
  local DASH = vim.fn.executable("/bin/dash") == 1 and "/bin/dash" or nil
  local SH_MISSING = run({ "/bin/sh", "-c", 'exec "$1"', "sh", tmp .. "/o2-no-such-dir/jupynvim-core" }).code
  local function missing(code, inline)
    if inline then return code == SH_MISSING end
    if DASH then return code == 127 end
    return code == 126 or code == 127
  end
  local ok, err = pcall(function()
    -- (i) a refused release and no backend there: 127
    local r = attempt("o2-none", TAMPERED, nil, DASH)
    chk(("O2 (i) no backend at core_path: it exited with %s (%s, under %s)"):format(DASH and "127" or "126 or 127",
        tostring(r.code), DASH or "/bin/sh"), missing(r.code))
    chk("O2 (i) the last notice is the deploy's refusal, an ERROR, saying no backend started",
        last(r).level == ERROR and last(r).msg == REFUSED .. STARTED, said(r))
    chk("O2 (i) no notice says the backend exited", not said(r):find("exited (code=", 1, true), said(r))
    chk("O2 (i) the log has the exit, after the refusal",
        r.logged:find(("remote fake: jupynvim-core exited (code=%s) before it answered, after the deploy said: %s")
          :format(tostring(r.code), REFUSED), 1, true) ~= nil, r.logged:sub(-400))
    -- where the whole line does not fit, the cause comes first: at 80
    -- columns the refusal itself (that no backend started is in :messages
    -- and the log), at 50 its short form
    vim.o.columns = 80
    r = attempt("o2-none-80", TAMPERED, nil, DASH)
    chk("O2 (i) at 80 columns the last notice is the refusal itself, the cause first, an ERROR",
        missing(r.code) and #(REFUSED .. STARTED) > vim.v.echospace and last(r).level == ERROR and last(r).msg == REFUSED,
        said(r))
    chk("O2 (i) at 80 columns it fits, and the log has the exit after the refusal",
        #last(r).msg <= vim.v.echospace and r.logged:find(("remote fake: jupynvim-core exited (code=%s) before it answered,"
          .. " after the deploy said: %s"):format(tostring(r.code), REFUSED), 1, true) ~= nil, #last(r).msg)
    vim.o.columns = 50
    r = attempt("o2-none-50", TAMPERED, nil, DASH)
    chk("O2 (i) at 50 columns the last notice is the refusal's short form, an ERROR",
        missing(r.code) and last(r).level == ERROR and last(r).msg == "jupynvim: fake: backend refused", said(r))
    chk("O2 (i) at 50 columns it fits", #last(r).msg <= vim.v.echospace, #last(r).msg)
    -- the rule behind it, J._not_started: the line is the deploy's line
    -- with the fact (or the entry's `gone`); the short is the first that
    -- fits of the deploy's line (none for a `gone` entry), the short form
    -- with the fact, the entry's forms (or its short), then the bare fact
    -- (none for an entry the deploy did not say)
    chk("O2 J._not_started is there", type(J._not_started) == "function", type(J._not_started))
    if type(J._not_started) == "function" then
      local function width_fit(cands)
        for _, c in ipairs(cands) do
          if vim.fn.strdisplaywidth(c) <= vim.v.echospace then return c end
        end
        return cands[#cands]
      end
      local SHORT_R = "jupynvim: fake: backend refused"
      local refused = { level = ERROR, line = REFUSED, short = SHORT_R }
      for _, cols in ipairs({ 120, 80, 70, 50, 30 }) do
        vim.o.columns = cols
        local line, short = J._not_started("fake", refused)
        local want = width_fit({ REFUSED, SHORT_R .. STARTED, SHORT_R, "jupynvim: fake: no backend started" })
        chk(("O2 J._not_started, a refusal at %d columns (%d cells): the line with the fact, the short %s"):format(cols,
            vim.v.echospace, want), line == REFUSED .. STARTED and short == want, vim.inspect({ line, short }))
      end
      -- the entry auto_install = false keeps (D42): a `gone` line, forms,
      -- not said
      local function p(s) return "jupynvim: fake: " .. s end
      local auto = { level = WARN, line = p("auto_install is off; backend not uploaded"), short = p("auto_install is off"),
        gone = p("auto_install is off; no backend started"),
        forms = { p("auto_install off; none started"), p("auto_install is off"), "jupynvim: auto_install is off",
          "jupynvim: auto_install off" }, unsaid = "auto_install is off", unsaid_short = "auto_install off" }
      for _, w in ipairs({ { 80, p("auto_install is off; no backend started") }, { 60, p("auto_install off; none started") },
                           { 30, "jupynvim: auto_install off" } }) do
        vim.o.columns = w[1]
        local line, short = J._not_started("fake", auto)
        chk(("O2 J._not_started, the auto_install entry at %d columns: its gone line, the short %s"):format(w[1], w[2]),
            line == auto.gone and short == w[2], vim.inspect({ line, short }))
      end
      -- local_core at no file (D42-R15-SHORT), a longer alias, 50 columns
      local A = "fake-login-01"
      local lc = { level = WARN, line = ("jupynvim: %s: local_core points at no file"):format(A),
        short = "jupynvim: local_core points at no file",
        forms = { "jupynvim: local_core points at no file", "jupynvim: local_core: no file" } }
      vim.o.columns = 50
      local lline, lshort = J._not_started(A, lc)
      chk("O2 J._not_started, local_core at no file for fake-login-01 at 50 columns: the cause, whole",
          lline == lc.line .. STARTED and lshort == "jupynvim: local_core points at no file"
            and vim.fn.strdisplaywidth(lshort) <= vim.v.echospace, vim.inspect({ lline, lshort }))
      vim.o.columns = 50
    end
    vim.o.columns = 200
    chk("O2 (i) at 50 columns no notice says the backend exited", not said(r):find("exited (code=", 1, true), said(r))
    r = attempt("o2-exit1", TAMPERED, "#!/bin/sh\nexit 1\n")
    chk("O2 (i) a backend that exits 1 before it answers: the refusal, saying no backend started",
        r.code == 1 and last(r).level == ERROR and last(r).msg == REFUSED .. STARTED
          and not said(r):find("exited (code=", 1, true), said(r))
    chk("O2 (i) the log has the exit of 1", r.logged:find("jupynvim-core exited (code=1) before it answered", 1, true) ~= nil,
        r.logged:sub(-400))
    -- a csh or tcsh login shell: it only starts the waiting /bin/sh, which runs the command, so the code for a
    -- missing file is the remote sh's (it was 1, csh's own, when csh ran the command)
    for _, sh in ipairs({ "/bin/csh", "/bin/tcsh" }) do
      if vim.fn.executable(sh) == 1 then
        r = attempt("o2-csh", TAMPERED, nil, sh)
        chk(("O2 (i) under %s, nothing at core_path: the refusal, saying no backend started"):format(sh),
            missing(r.code, r.inline) and last(r).level == ERROR and last(r).msg == REFUSED .. STARTED
              and not said(r):find("exited (code=", 1, true), tostring(r.code) .. ": " .. said(r))
      end
    end
    -- a file that cannot run (the text OLD, not executable): 126
    r = attempt("o2-noexec", TAMPERED, "OLD")
    chk(("O2 (i) a backend that cannot run: it exited with 126 (%s)"):format(tostring(r.code)), r.code == 126)
    chk("O2 (i) and the last notice is the deploy's refusal, an ERROR, saying no backend started",
        last(r).level == ERROR and last(r).msg == REFUSED .. STARTED and not said(r):find("exited (code=", 1, true), said(r))
    chk("O2 (i) the log has that exit", r.logged:find("jupynvim-core exited (code=126) before it answered", 1, true) ~= nil,
        r.logged:sub(-400))
    -- a call in flight as it dies, the explorer's first listing: the same
    -- cause, whole, whatever the width
    r = attempt("o2-inflight", TAMPERED, nil, DASH, nil, true)
    chk("O2 (i) a call in flight hears the refusal, saying no backend started",
        missing(r.code) and r.heard == (REFUSED:gsub("^jupynvim: ", "")) .. STARTED, tostring(r.heard))
    -- a stop on purpose (a reconnect) is no death for want of the deploy,
    -- whatever the code it lands on
    r = attempt("o2-inflight-stop", TAMPERED, nil, DASH, nil, "stop")
    chk("O2 (i) a call in flight as the backend is stopped hears the exit, not the refusal",
        missing(r.code) and tostring(r.heard):find("backend exited (code=", 1, true) ~= nil, tostring(r.heard))
    -- (ii) a refused release and a backend that exits 3: the exit's notice
    r = attempt("o2-exit3-inflight", TAMPERED, "#!/bin/sh\nexit 3\n", nil, nil, true)
    chk("O2 (ii) a call in flight as it exits 3 hears the start failure, whole",
        r.code == 3 and r.heard == not_started_forms("fake", "code=3", false)[1], tostring(r.heard))
    r = attempt("o2-exit3", TAMPERED, "#!/bin/sh\nexit 3\n")
    chk("O2 (ii) a backend that exits 3: the refusal, then the exit's notice last",
        r.code == 3 and note(r, ERROR, REFUSED) ~= nil and last(r).level == WARN
          and last(r).msg == not_started_at("fake", "code=3", false, vim.v.echospace), said(r))
    -- a good deploy (INFO only) of a file that cannot run: the exit's notice
    r = attempt("o2-good", GOOD, "OLD")
    chk(("O2 a good deploy, then a backend that dies (%s): the update, then the exit's notice last"):format(tostring(r.code)),
        r.code ~= nil and r.code ~= 0
          and note(r, INFO, ("jupynvim: backend v%s updated on fake (signature checked)"):format(VERSION)) ~= nil
          and last(r).level == WARN and is_not_started(last(r).msg, "fake", r.code, false, vim.v.echospace),
        said(r))
    -- (iii) a refused release, no backend, and a setup_cmd whose command
    -- the remote lacks: setup_cmd is what exits 127, so the exit is said
    local function exit_last(rr, code, slurm)
      return last(rr).level == WARN and is_not_started(last(rr).msg, "fake", code, slurm, vim.v.echospace)
    end
    P.setup_cmd = "jnv_no_such_setup_cmd"
    local oks, rs = pcall(attempt, "o2-setup", TAMPERED, nil, DASH)
    P.setup_cmd = nil
    assert(oks, rs)
    chk(("O2 (iii) a setup_cmd the remote lacks: it exited with 127 (%s)"):format(tostring(rs.code)), rs.code == 127)
    chk("O2 (iii) the refusal, then the exit's notice last", note(rs, ERROR, REFUSED) ~= nil and exit_last(rs, rs.code),
        said(rs))
    P.setup_cmd = "jnv_no_such_setup_cmd"
    oks, rs = pcall(attempt, "o2-setup-inflight", TAMPERED, nil, DASH, nil, true)
    P.setup_cmd = nil
    assert(oks, rs)
    chk("O2 (iii) and a call in flight hears the start failure, with the exit, which is the setup_cmd's",
        rs.code == 127 and tostring(rs.heard):find("jupynvim: the fake backend could not be started (code=127: ", 1, true) == 1
        and tostring(rs.heard):find("jnv_no_such_setup_cmd", 1, true) ~= nil, tostring(rs.heard))
    -- (iv) the same with a slurm wrapper the remote lacks
    P.slurm = "jnv_no_such_srun --overlap"
    local okw, rw = pcall(attempt, "o2-slurm", TAMPERED, nil, DASH)
    P.slurm = nil
    assert(okw, rw)
    chk(("O2 (iv) a slurm wrapper the remote lacks: it exited with 126 or 127 (%s)"):format(tostring(rw.code)),
        rw.code == 126 or rw.code == 127)
    chk("O2 (iv) the refusal, then the exit's notice last", note(rw, ERROR, REFUSED) ~= nil and exit_last(rw, rw.code, true),
        said(rw))
    -- (v) what :JupynvimUseJob leaves: the deploy of earlier in the session
    -- (here a WARN that its download failed) is not run again, and the
    -- backend starts through srun, which the remote lacks: the exit is
    -- said, not the old WARN
    local h = base_case("o2-usejob")
    os.remove(remote_bin(h))
    J._deploy_said.fake = { level = WARN, line = DLFAIL, short = "jupynvim: fake: backend download failed" }
    J._binary_verified = { fake = true }
    J._slurm_cache = { fake = "srun --jobid=4242 --overlap --unbuffered" }
    J.clients.fake = nil
    notes, exited = {}, nil
    vim.env.JNV_FAKE_SHELL = DASH
    local okj, jerr = pcall(J.client_for, "fake")
    vim.wait(20000, function() return exited ~= nil end, 10)
    local flushed = false
    vim.schedule(function() flushed = true end)
    vim.wait(2000, function() return flushed end, 5)
    vim.env.JNV_FAKE_SHELL = nil
    J._slurm_cache = {}
    assert(okj, jerr)
    local rj = { notes = notes, code = exited }
    chk(("O2 (v) after :JupynvimUseJob, srun is not there: it exited with 126 or 127 (%s)"):format(tostring(exited)),
        exited == 126 or exited == 127)
    chk("O2 (v) the exit's notice, not the earlier deploy's WARN", exit_last(rj, exited, true)
        and not said(rj):find(DLFAIL, 1, true), said(rj))
    -- (vi) no curl here and no backend there: the curl WARN stays last
    local NOCURL = link_dir("o2-no-curl", { "sh", "ssh-keygen", "shasum", "sha256sum", "perl", "cp", "mkdir", "chmod" })
    vim.env.PATH = FAKEBIN .. ":" .. NOCURL
    local okc, rc = pcall(attempt, "o2-nocurl", GOOD, nil, DASH)
    vim.env.PATH = FAKEBIN .. ":" .. PATH0
    assert(okc, rc)
    chk(("O2 (vi) no curl here, no backend there: no probe, so the spawn resolves core_path there itself, and it exited"
        .. " with the remote /bin/sh's code for a missing file, %s (%s)"):format(tostring(SH_MISSING), tostring(rc.code)),
        rc.inline and missing(rc.code, true))
    chk("O2 (vi) the last notice is the curl WARN", last(rc).level == WARN and last(rc).msg == NOCURL_WARN .. STARTED
        and not said(rc):find("exited (code=", 1, true), said(rc))
    -- (vii) a deploy that raised an error and no backend there: its WARN
    -- stays last
    local real_probe = J._probe_cmd
    ---@diagnostic disable-next-line: duplicate-set-field
    J._probe_cmd = function() error("jnv test: the probe raised this") end
    local okx, rx = pcall(attempt, "o2-raised", GOOD, nil, DASH)
    J._probe_cmd = real_probe
    assert(okx, rx)
    chk(("O2 (vii) a deploy that raised, no backend there: no probe, so the spawn resolves core_path there itself, and it"
        .. " exited with the remote /bin/sh's code for a missing file, %s (%s)"):format(tostring(SH_MISSING),
        tostring(rx.code)), rx.inline and missing(rx.code, true))
    chk("O2 (vii) the last notice is the deploy-failed WARN", last(rx).level == WARN
        and last(rx).msg == "jupynvim: fake: the backend deploy failed; see the log" .. STARTED
        and not said(rx):find("exited (code=", 1, true), said(rx))
    -- (viii) D33's remote with nothing at core_path, the first connect of a
    -- Mac nobody set up by hand: the WARN claims no backend, and the line
    -- shown for the exit says none started and keeps the way out
    local D33_WARN = "jupynvim: fake: Darwin: nothing uploaded; local_core uploads yours"
    local D33_GONE = "jupynvim: fake: Darwin: no backend started; local_core uploads yours"
    vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = "Darwin", "arm64"
    local function darwin(name, cols)
      vim.o.columns = cols
      local okd, rd = pcall(attempt, name, GOOD, nil, DASH)
      assert(okd, rd)
      return rd
    end
    local rd = darwin("o2-darwin", 200)
    chk(("D33 nothing at core_path: it exited with 126 or 127 (%s)"):format(tostring(rd.code)), missing(rd.code))
    chk("D33 nothing at core_path: the WARN, then the line for the exit, a WARN too", #rd.notes == 2
        and rd.notes[1].level == WARN and rd.notes[1].msg == D33_WARN
        and last(rd).level == WARN and last(rd).msg == D33_GONE, said(rd))
    chk("D33 nothing at core_path: no notice claims a backend there, or says it exited",
        not said(rd):find("keeps its", 1, true) and not said(rd):find("exited (code=", 1, true), said(rd))
    chk("D33 nothing at core_path: the log has the exit, after the WARN", rd.logged:find(
      ("remote fake: jupynvim-core exited (code=%s) before it answered, after the deploy said: %s"):format(
        tostring(rd.code), D33_WARN), 1, true) ~= nil, rd.logged:sub(-400))
    rd = darwin("o2-darwin-80", 80)
    chk("D33 nothing at core_path at 80 columns: the same line, which fits", last(rd).msg == D33_GONE
        and #D33_GONE <= vim.v.echospace, said(rd))
    rd = darwin("o2-darwin-70", 70)
    chk("D33 nothing at core_path at 70 columns: the short form, saying no backend started",
        last(rd).msg == "jupynvim: fake: Darwin, not uploaded" .. STARTED, said(rd))
    rd = darwin("o2-darwin-50", 50)
    chk("D33 nothing at core_path at 50 columns: the cause, the WARN's short form, which fits",
        last(rd).msg == "jupynvim: fake: Darwin, not uploaded" and #last(rd).msg <= vim.v.echospace, said(rd))
    vim.o.columns = 200
    vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = nil, nil
    -- (ix) D42's line, kept and not said, and nothing at core_path: the
    -- line for the exit is the one notice, saying none started and why
    local function auto_off(name, seed, cols)
      vim.o.columns = cols
      local oka, ra = pcall(attempt, name, GOOD, seed, DASH, function() J.config.auto_install = false end)
      J.config.auto_install = nil
      assert(oka, ra)
      return ra
    end
    local ra = auto_off("o2-auto-off", nil, 80)
    chk(("D42 nothing at core_path: no probe, so the spawn resolves core_path there itself, and it exited with the remote"
        .. " /bin/sh's code for a missing file, %s (%s)"):format(tostring(SH_MISSING), tostring(ra.code)),
        ra.inline and missing(ra.code, true))
    chk("D42 nothing at core_path: one notice, the line for the exit, a WARN, which fits", #ra.notes == 1
        and ra.notes[1].level == WARN and ra.notes[1].msg == AUTO_GONE and #AUTO_GONE <= vim.v.echospace, said(ra))
    chk("D42 nothing at core_path: no notice says the backend exited, and the log has it and the deploy's line,"
        .. " which the deploy logged and did not say",
        not said(ra):find("exited (code=", 1, true) and ra.logged:find(
        ("remote fake: jupynvim-core exited (code=%s) before it answered, after the deploy logged (and did not say): %s")
          :format(tostring(ra.code), AUTO_OFF), 1, true) ~= nil
        and ra.logged:find("auto_install = false, so the signed release was neither downloaded nor uploaded", 1, true)
          ~= nil, said(ra))
    -- nothing said the reason before this line, so at every width the line
    -- keeps it: with the fact while both fit, else the reason alone (D33,
    -- whose WARN was said, gives only the fact at 50)
    local function auto_narrow(cols, want, what)
      local rn = auto_off(("o2-auto-off-%d"):format(cols), nil, cols)
      chk(("D42 nothing at core_path at %d columns: %s, a WARN, which fits: %s"):format(cols, what, want),
          missing(rn.code, true) and #rn.notes == 1 and last(rn).level == WARN and last(rn).msg == want
            and vim.fn.strdisplaywidth(want) <= vim.v.echospace, said(rn))
    end
    auto_narrow(60, "jupynvim: fake: auto_install off; none started", "the one notice names auto_install and the fact")
    auto_narrow(50, "jupynvim: fake: auto_install is off", "the one notice names auto_install, which nothing said before")
    -- too narrow for the alias as well, as a longer alias is at 50 columns
    auto_narrow(45, "jupynvim: auto_install is off", "the reason with no alias")
    -- narrower still: the reason's last form, whole, not the bare fact that
    -- D33 ends with
    auto_narrow(40, "jupynvim: auto_install off", "the reason's last form, whole")
    -- narrower than that form: it is cut to fit, and what is left of it is
    -- still the reason, not the bare fact
    do
      local rn = auto_off("o2-auto-off-30", nil, 30)
      local msg = last(rn).msg or ""
      chk(("D42 nothing at core_path at 30 columns: the reason's last form cut to fit, a WARN: %s"):format(msg),
          missing(rn.code, true) and #rn.notes == 1 and last(rn).level == WARN
            and #msg >= #"jupynvim: a" and vim.startswith("jupynvim: auto_install off", msg)
            and vim.fn.strdisplaywidth(msg) <= vim.v.echospace, said(rn))
    end
    -- where the WARN and the tail would fit too, it is still the line that
    -- says what happened
    ra = auto_off("o2-auto-off-100", nil, 100)
    chk("D42 nothing at core_path at 100 columns: the line for the exit, not the WARN with the tail",
        #(AUTO_OFF .. STARTED) <= vim.v.echospace and last(ra).msg == AUTO_GONE, said(ra))
    -- a setup_cmd or a slurm wrapper in front, which can be what exits 126
    -- or 127 (O2 (iii), (iv)): the exit is said, and since the deploy said
    -- nothing, with the reason, claiming nothing of what exited; at each
    -- width the longest form that fits
    local function auto_exit(code) return ("jupynvim-core (fake) exited (code=%s); auto_install is off"):format(code) end
    for _, w in ipairs({ { "setup_cmd", "true" }, { "slurm", "/usr/bin/env" } }) do
      for _, cols in ipairs({ 80, 70, 60, 50, 40 }) do
        P[w[1]] = w[2]
        local okw2, rw2 = pcall(auto_off, ("o2-auto-off-%s-%d"):format(w[1], cols), nil, cols)
        P[w[1]] = nil
        assert(okw2, rw2)
        local code = tostring(rw2.code)
        local want = ({ [80] = auto_exit(code),
          [70] = ("jupynvim-core exited (code=%s); auto_install is off"):format(code),
          [60] = "jupynvim-core exited; auto_install is off", [50] = "jupynvim-core exited; auto_install off",
          [40] = "jupynvim: auto_install off" })[cols]
        chk(("D42 nothing at core_path, a %s in front, at %d columns: it exited with 126 or 127 (%s), and the one"
            .. " notice is the exit's, naming auto_install, a WARN, which fits: %s"):format(w[1], cols, code, want),
            (rw2.code == 126 or rw2.code == 127) and #rw2.notes == 1 and rw2.notes[1].level == WARN
              and rw2.notes[1].msg == want and vim.fn.strdisplaywidth(want) <= vim.v.echospace, said(rw2))
        if cols == 80 then
          chk(("D42 nothing at core_path, a %s in front: no notice claims no backend started"):format(w[1]),
              not said(rw2):find("no backend started", 1, true), said(rw2))
          chk(("D42 nothing at core_path, a %s in front: the log has the exit, what may have exited, and the deploy's"
              .. " line"):format(w[1]), rw2.logged:find(("remote fake: jupynvim-core exited (code=%s) before it answered,"
              .. " with a setup_cmd or slurm wrapper in front that may be what exited, after the deploy logged (and did"
              .. " not say): %s"):format(code, AUTO_OFF), 1, true) ~= nil, rw2.logged:sub(-500))
        end
      end
    end
    -- a backend there that exits 3 behind a setup_cmd ran: its exit alone
    P.setup_cmd = "true"
    local ok3, r3 = pcall(auto_off, "o2-auto-off-exit3", "#!/bin/sh\nexit 3\n", 80)
    P.setup_cmd = nil
    assert(ok3, r3)
    chk("D42 a setup_cmd and a backend that exits 3: the exit's notice alone, nothing of auto_install",
        r3.code == 3 and #r3.notes == 1 and last(r3).msg == not_started_at("fake", "code=3", false, vim.v.echospace),
        said(r3))
    -- what :JupynvimUseJob leaves after such a deploy (O2 (v)): the deploy
    -- is not run again, and the backend starts through srun, which the
    -- remote lacks: the exit, with the reason
    ra = auto_off("o2-auto-usejob", nil, 80)
    J._binary_verified = { fake = true }
    J._slurm_cache = { fake = "jnv_no_such_srun --jobid=4242 --overlap" }
    J.clients.fake = nil
    notes, exited = {}, nil
    vim.env.JNV_FAKE_SHELL = DASH
    local oku, uerr = pcall(J.client_for, "fake")
    vim.wait(20000, function() return exited ~= nil end, 10)
    local flushed_u = false
    vim.schedule(function() flushed_u = true end)
    vim.wait(2000, function() return flushed_u end, 5)
    vim.env.JNV_FAKE_SHELL = nil
    J._slurm_cache = {}
    assert(oku, uerr)
    chk(("D42 after :JupynvimUseJob, srun is not there (%s): the exit's notice, naming auto_install"):format(
        tostring(exited)), (exited == 126 or exited == 127) and #notes == 1
        and notes[1].msg == auto_exit(tostring(exited)), said({ notes = notes }))
    -- a backend placed by hand at core_path, which answers, then
    -- :JupynvimUseJob (it stops that backend and spawns through srun) for a
    -- job that has ended, where srun exits 1, then on a login node with no
    -- srun (127): what exited is srun, so the exit is said alone and
    -- nothing names auto_install. The first exit puts the deploy back, so
    -- the second follows a deploy of its own, which logged the line again.
    -- After a disconnect nothing has answered: the reason again.
    local REAL_CORE = REPO .. "/core/target/release/jupynvim-core"
    chk("D42 the real backend is built, for the rows of a backend that answered",
        vim.fn.executable(REAL_CORE) == 1, REAL_CORE)
    -- a connect of a fresh remote whose core_path holds the real backend,
    -- with auto_install = false, and a ping: whether it answered pong and
    -- said nothing, and why not
    local function answer(name)
      local hb = base_case(name)
      J.config.auto_install = false
      os.remove(remote_bin(hb))
      assert(uv.fs_copyfile(REAL_CORE, remote_bin(hb)))
      vim.fn.setfperm(remote_bin(hb), "rwxr-xr-x")
      J.clients.fake = nil
      J._binary_verified = {}
      J._slurm_cache = {}
      notes, exited = {}, nil
      vim.env.JNV_FAKE_SHELL = DASH
      local okb, cb = pcall(J.client_for, "fake")
      local perr, pong
      if okb then perr, pong = cb:call_sync("ping", {}, 10000) end
      return okb and pong == "pong" and #notes == 0, tostring(cb) .. " " .. tostring(perr) .. " " .. said({ notes = notes })
    end
    chk("D42 a backend at core_path answers the ping, and no notice", answer("o2-auto-answered"))
    local SRUN_DIR = tmp .. "/o2-srun-ended"
    vim.fn.mkdir(SRUN_DIR, "p")
    write_file(SRUN_DIR .. "/srun", "#!/bin/sh\necho 'srun: error: Unable to confirm allocation for job 4242:"
      .. " Invalid job id specified' >&2\nexit 1\n")
    vim.fn.setfperm(SRUN_DIR .. "/srun", "rwxr-xr-x")
    -- what :JupynvimUseJob does with the master up: the backend stopped,
    -- the srun word cached, then client_for. LATE: the stopped backend has
    -- not exited yet when srun does (one still shutting its kernels down),
    -- so it is marked stopping and goes on running until after; else its
    -- exit comes first.
    local function use_job(slurm, late)
      local cur = J.clients.fake
      local live = cur and cur.job and cur or nil
      if live and late then live.stopping = true elseif live then pcall(function() live:stop() end) end
      J.clients.fake = nil
      exited = nil
      if live and not late then vim.wait(10000, function() return exited ~= nil end, 10) end
      notes, exited = {}, nil
      J._slurm_cache = { fake = slurm }
      local log0 = #(read_file(Log.path()) or "")
      local okj2, jerr2 = pcall(J.client_for, "fake")
      vim.wait(20000, function() return exited ~= nil end, 10)
      local flushed_j = false
      vim.schedule(function() flushed_j = true end)
      vim.wait(2000, function() return flushed_j end, 5)
      local code, running = exited, live ~= nil and late and not live.dead
      if live and late then
        exited = nil
        pcall(function() live:stop() end)
        vim.wait(10000, function() return exited ~= nil end, 10)
      end
      assert(okj2, jerr2)
      return { notes = notes, code = code, logged = (read_file(Log.path()) or ""):sub(log0 + 1), running = running }
    end
    local DEPLOY_LOGGED = "auto_install = false, so the signed release was neither downloaded nor uploaded"
    local re = use_job(SRUN_DIR .. "/srun --jobid=4242 --overlap --unbuffered", true)
    chk(("D42 a backend answered and is still running, stopped, when :JupynvimUseJob's srun exits 1 for a job that has"
        .. " ended (%s): the exit's own notice alone, nothing of auto_install"):format(tostring(re.code)),
        re.running and re.code == 1 and #re.notes == 1 and re.notes[1].level == WARN
        and re.notes[1].msg == not_started_at("fake", "code=1", true, vim.v.echospace), said(re))
    local rn = use_job("jnv_no_such_srun --jobid=4242 --overlap")
    chk(("D42 a backend answered, then srun is not there (%s), after a deploy again: the exit's own notice alone,"
        .. " nothing of auto_install"):format(tostring(rn.code)), (rn.code == 126 or rn.code == 127)
        and #rn.notes == 1 and rn.notes[1].level == WARN
        and rn.notes[1].msg == not_started_at("fake", "code=" .. tostring(rn.code), true, vim.v.echospace)
        and rn.logged:find(DEPLOY_LOGGED, 1, true) ~= nil, said(rn) .. " " .. rn.logged:sub(-300))
    vim.env.JNV_FAKE_SHELL = nil
    J._slurm_cache = {}
    J.config.auto_install = nil
    local okd2, derr2 = pcall(J.disconnect, "fake")
    assert(okd2, derr2)
    P.setup_cmd = "true"
    local okg, rg = pcall(auto_off, "o2-auto-answered-gone", nil, 80)
    P.setup_cmd = nil
    assert(okg, rg)
    chk(("D42 after a disconnect nothing has answered: a setup_cmd in front and nothing at core_path (%s), the exit"
        .. " names auto_install again"):format(tostring(rg.code)), (rg.code == 126 or rg.code == 127)
        and #rg.notes == 1 and rg.notes[1].msg == auto_exit(tostring(rg.code)), said(rg))
    local gone_spawns = (J._core_spawns or {}).fake
    chk("D42 a backend gone without answering leaves the list of those that may yet answer",
        type(gone_spawns) == "table" and #gone_spawns == 0, vim.inspect(gone_spawns))
    -- a backend answers again; then the profile names another core_path:
    -- what answered ran from the old one, so nothing has answered from this
    -- one
    chk("D42 a backend at core_path answers again", answer("o2-auto-answered-again"))
    local again = J.clients.fake
    exited = nil
    if again and again.job then
      pcall(function() again:stop() end)
      vim.wait(10000, function() return exited ~= nil end, 10)
    end
    vim.env.JNV_FAKE_SHELL = nil
    J.config.auto_install = nil
    P.core_path, P.setup_cmd = "~/.local/bin/jnv-moved/jupynvim-core", "true"
    local okm, rmv = pcall(auto_off, "o2-auto-answered-moved", nil, 80)
    P.core_path, P.setup_cmd = CORE0, nil
    assert(okm, rmv)
    chk(("D42 a backend answered from another core_path: a setup_cmd in front and nothing at this one (%s), the exit"
        .. " names auto_install"):format(tostring(rmv.code)), (rmv.code == 126 or rmv.code == 127)
        and #rmv.notes == 1 and rmv.notes[1].msg == auto_exit(tostring(rmv.code)), said(rmv))
    J._core_spawns = {}
    vim.o.columns = 200
    -- The other ways a remote ends with no backend, each with the line it
    -- must say. flush: what is scheduled now has run.
    local function flush()
      local fl = false
      vim.schedule(function() fl = true end)
      vim.wait(2000, function() return fl end, 5)
    end
    local function warns_of(t)
      return vim.tbl_filter(function(n) return n.level == WARN end, t)
    end
    -- D42-R4: :JupynvimUseJob for a job that has ended, with auto_install =
    -- false and nothing at core_path: srun exits 1, and the exit names
    -- auto_install in the longest form that fits
    for _, cols in ipairs({ 80, 50 }) do
      local h4 = base_case("o2-r4-" .. cols)
      os.remove(remote_bin(h4))
      vim.o.columns = cols
      J.config.auto_install = false
      vim.env.JNV_FAKE_PATH = SRUN_DIR .. ":/usr/bin:/bin"
      vim.env.JNV_FAKE_SHELL = DASH
      J.clients.fake, J._binary_verified, J._slurm_cache, J._core_spawns = nil, {}, {}, {}
      local browse4 = J.remote_browse
      ---@diagnostic disable-next-line: duplicate-set-field
      J.remote_browse = function() end
      notes, exited = {}, nil
      local ok4, err4 = pcall(J.use_job, "fake", "4242")
      vim.wait(20000, function() return exited ~= nil end, 10)
      flush(); flush()
      J.remote_browse = browse4
      vim.env.JNV_FAKE_PATH, vim.env.JNV_FAKE_SHELL = nil, nil
      J.config.auto_install = nil
      J._slurm_cache, J.clients.fake = {}, nil
      pcall(J._set_active_alias, nil)
      assert(ok4, err4)
      -- the command's own INFO (the job it now uses) comes before or after
      -- the exit, as the exit is quick or slow
      local w4 = warns_of(notes)
      local want4 = cols == 80 and "jupynvim-core (fake) exited (code=1); auto_install is off"
        or "jupynvim-core exited; auto_install off"
      chk(("D42-R4 :JupynvimUseJob for a job that has ended, nothing at core_path, at %d columns: srun exits 1 (%s), and"
          .. " the one WARN is the exit's, naming auto_install, which fits: %s; the one other notice is the command's"
          .. " INFO, the start in the job (the backend never answers, so not the line that it runs there)"):format(cols,
          tostring(exited), want4), exited == 1 and #w4 == 1 and w4[1].msg == want4
          and vim.fn.strdisplaywidth(want4) <= vim.v.echospace and #notes == 2
          and note({ notes = notes }, INFO, cols == 80 and "jupynvim: starting the fake backend in job 4242"
            or "jupynvim: starting in job 4242") ~= nil, said({ notes = notes }))
    end
    vim.o.columns = 80
    -- D42-R5b: a backend placed by hand answered; then it is removed and
    -- its process is gone. The next start, with nothing in front, says once
    -- that auto_install is off and no backend started
    chk("D42-R5b a backend placed by hand at core_path answers", answer("o2-r5b"))
    do
      local c5, h5 = J.clients.fake, vim.env.JNV_FAKE_HOME
      os.remove(remote_bin(h5))
      exited = nil
      if c5 and c5.pid then uv.kill(c5.pid, "sigkill") end
      vim.wait(10000, function() return exited ~= nil end, 10)
      flush(); flush()
      notes, exited = {}, nil
      J.clients.fake = nil
      local ok5, err5 = pcall(J.client_for, "fake")
      vim.wait(20000, function() return exited ~= nil end, 10)
      flush(); flush()
      vim.env.JNV_FAKE_SHELL = nil
      J.config.auto_install = nil
      assert(ok5, err5)
      chk(("D42-R5b then it is removed and gone: the next start, nothing in front, exits (%s) and says once that"
          .. " auto_install is off and no backend started, and nothing else"):format(tostring(exited)),
          c5 ~= nil and c5.dead == true and missing(exited, true) and #notes == 1 and notes[1].level == WARN
          and notes[1].msg == AUTO_GONE and #AUTO_GONE <= vim.v.echospace, said({ notes = notes }))
    end
    J._core_spawns = {}
    -- D42-R9: a password or 2FA login. The connect's verify rests on the
    -- deploy record; its backend answers; the ssh master dies and takes the
    -- backend along. With no reconnect, the next open's ssh cannot log in
    -- (255): the exit alone, once, the record kept, nothing downloaded
    do
      local wrap9 = RPC.spawn
      local MASTER9, REFUSE9 = tmp .. "/o2-r9-master", tmp .. "/o2-r9-refuse"
      local h9 = base_case("o2-r9")
      write_file(MASTER9, "")
      vim.env.JNV_FAKE_MASTER = MASTER9
      RPC.spawn = stub
      local d9 = deploy()
      RPC.spawn = wrap9
      local rec9 = record()
      os.remove(remote_bin(h9))
      assert(uv.fs_copyfile(REAL_CORE, remote_bin(h9)))
      vim.fn.setfperm(remote_bin(h9), "rwxr-xr-x")
      J.clients.fake, J._binary_verified = nil, {}
      notes, curls, exited = {}, {}, nil
      local okc9, c9 = pcall(J.client_for, "fake")
      local perr9, pong9
      if okc9 then perr9, pong9 = c9:call_sync("ping", {}, 10000) end
      chk("D42-R9 a connect whose verify rests on the deploy record, and its backend answers", d9.ok and rec9 ~= nil
          and okc9 and pong9 == "pong" and type((J._record_trusted or {}).fake) == "table" and #curls == 0
          and #notes == 0, tostring(c9) .. " " .. tostring(perr9) .. " " .. vim.inspect(rec9) .. " " .. said({ notes = notes }))
      os.remove(MASTER9)
      exited = nil
      if okc9 and c9.pid then uv.kill(c9.pid, "sigkill") end
      vim.wait(10000, function() return exited ~= nil end, 10)
      flush(); flush()
      write_file(REFUSE9, "")
      vim.env.JNV_FAKE_REFUSE = REFUSE9
      notes, curls, exited = {}, {}, nil
      J.clients.fake = nil
      local ok9, err9 = pcall(J.client_for, "fake")
      vim.wait(20000, function() return exited ~= nil end, 10)
      flush(); flush()
      vim.env.JNV_FAKE_REFUSE, vim.env.JNV_FAKE_MASTER = nil, nil
      os.remove(REFUSE9)
      assert(ok9, err9)
      local rec9b = record()
      chk(("D42-R9 the ssh master died with that backend running; with no reconnect the next open's ssh cannot log in"
          .. " (%s): exactly one notice, the exit's, the deploy record kept, nothing downloaded"):format(tostring(exited)),
          exited == 255 and #notes == 1 and notes[1].level == WARN
          and notes[1].msg == not_started_at("fake", "connection failed", false, vim.v.echospace)
          and rec9 ~= nil and rec9b ~= nil
          and rec9b.sha == rec9.sha and #curls == 0, said({ notes = notes }) .. " " .. vim.inspect(rec9b))
      J.clients.fake, J._binary_verified = nil, {}
    end
    -- D42-R9c: no ssh master (a key login before any :JupynvimConnect, or
    -- the master gone) and nothing at core_path: no deploy runs, so the
    -- start says the exit alone, with auto_install off or on
    for _, auto in ipairs({ false, true }) do
      local MASTER9c = tmp .. "/o2-r9c-master"
      os.remove(MASTER9c)
      vim.env.JNV_FAKE_MASTER = MASTER9c
      curls = {}
      local n9c = #log_lines()
      local ok9c, r9c = pcall(attempt, "o2-r9c-" .. tostring(auto), GOOD, nil, DASH, function()
        if auto == false then J.config.auto_install = false end
      end)
      J.config.auto_install = nil
      vim.env.JNV_FAKE_MASTER = nil
      assert(ok9c, r9c)
      local runs9c, all9c = 0, log_lines()
      for i = n9c + 1, #all9c do
        if all9c[i]:sub(1, 4) == "run " then runs9c = runs9c + 1 end
      end
      chk(("D42-R9c no ssh master, nothing at core_path, auto_install %s: the start exits (%s) and the one notice is the"
          .. " exit alone; no deploy ran (one ssh run, the start's), nothing was downloaded and nothing is kept"):format(
          auto and "on" or "= false", tostring(r9c.code)), r9c.inline and missing(r9c.code, true) and #r9c.notes == 1
          and r9c.notes[1].level == WARN
          and r9c.notes[1].msg == not_started_at("fake", "code=" .. tostring(r9c.code), false, vim.v.echospace)
          and #curls == 0 and runs9c == 1 and J._deploy_said.fake == nil,
          said(r9c) .. " runs=" .. runs9c .. " curls=" .. #curls .. " kept=" .. vim.inspect(J._deploy_said.fake))
    end
    -- D42-R12: a remote whose arch has no release (ppc64le), nothing at
    -- core_path. With nothing in front, the arch WARN and then the line for
    -- the exit, in the form that fits, saying no backend started; behind a
    -- setup_cmd the arch WARN and then the exit's own notice last
    local ARCH_SHORT = "jupynvim: fake: unsupported arch ppc64le"
    for _, cols in ipairs({ 80, 50 }) do
      for _, front in ipairs({ false, true }) do
        vim.o.columns = cols
        vim.env.JNV_FAKE_MACHINE = "ppc64le"
        if front then P.setup_cmd = "true" end
        local ok12, r12 = pcall(attempt, ("o2-r12-%d-%s"):format(cols, front and "setup" or "bare"), GOOD, nil, DASH)
        P.setup_cmd = nil
        vim.env.JNV_FAKE_MACHINE = nil
        assert(ok12, r12)
        local first, room = (r12.notes[1] or {}), vim.v.echospace
        -- the deploy's WARN: its short form, or at 50 columns, where that
        -- does not fit, the form with no alias and the arch whole; no cut
        local ARCH_WANT = cols == 80 and ARCH_SHORT or "jupynvim: unsupported arch ppc64le"
        local arch_said = #r12.notes == 2 and first.level == WARN and first.msg == ARCH_WANT
          and vim.fn.strdisplaywidth(ARCH_WANT) <= room
        if front then
          local want = not_started_at("fake", "code=" .. tostring(r12.code), false, room)
          chk(("D42-R12 an arch with no release, nothing at core_path, a setup_cmd in front, at %d columns: it exited"
              .. " with 126 or 127 (%s); the arch WARN (%s), then the exit's notice last: %s"):format(cols,
              tostring(r12.code), ARCH_WANT, want), (r12.code == 126 or r12.code == 127) and arch_said
              and last(r12).level == WARN and last(r12).msg == want and not said(r12):find("no backend started", 1, true),
              said(r12))
        else
          -- at 50 the exit's line is the cause, the arch whole: the form
          -- with no alias, not the bare fact
          local want = cols == 80 and ARCH_SHORT .. STARTED or "jupynvim: unsupported arch ppc64le"
          chk(("D42-R12 an arch with no release, nothing at core_path, nothing in front, at %d columns: the arch WARN,"
              .. " then the line for the exit, a WARN, which fits: %s"):format(cols, want), missing(r12.code)
              and arch_said and last(r12).level == WARN and last(r12).msg == want
              and vim.fn.strdisplaywidth(want) <= room and not said(r12):find("exited (code=", 1, true), said(r12))
        end
      end
    end
    vim.o.columns = 80
    -- D42-R14: dev_core with no cross build, nothing at core_path, behind a
    -- setup_cmd and behind slurm: the WARN, then the exit's notice last
    local DEV_WARN = "jupynvim: fake: no cross build for dev_core; run :JupynvimCrossBuild"
    for _, w in ipairs({ { "setup_cmd", "true" }, { "slurm", "/usr/bin/env" } }) do
      P.dev_core, P[w[1]] = true, w[2]
      vim.fn.delete(PLUG .. "/core/target", "rf")
      local ok14, r14 = pcall(attempt, "o2-r14-" .. w[1], GOOD, nil, DASH)
      P.dev_core, P[w[1]] = nil, nil
      assert(ok14, r14)
      -- (an INFO that the cross build starts comes before them)
      local w14 = warns_of(r14.notes)
      chk(("D42-R14 dev_core with no cross build, nothing at core_path, a %s in front: it exited with 126 or 127 (%s);"
          .. " two WARNs, the one for dev_core and then the exit's notice last"):format(w[1], tostring(r14.code)),
          (r14.code == 126 or r14.code == 127) and #w14 == 2 and w14[1].msg == DEV_WARN
          and exit_last(r14, r14.code, w[1] == "slurm")
          and #r14.notes <= 3 and not said(r14):find("no backend started", 1, true), said(r14))
    end
    -- D42-R15: local_core names no file, nothing at core_path. With nothing
    -- in front, the WARN and then the line for the exit, saying no backend
    -- started; behind a setup_cmd the WARN and then the exit's notice last
    local LOCAL_WARN = "jupynvim: fake: local_core points at no file"
    for _, front in ipairs({ false, true }) do
      P.local_core = tmp .. "/o2-r15-nothing/jupynvim-core"
      if front then P.setup_cmd = "true" end
      local ok15, r15 = pcall(attempt, "o2-r15-" .. (front and "setup" or "bare"), GOOD, nil, DASH)
      P.local_core, P.setup_cmd = nil, nil
      assert(ok15, r15)
      local warned = #r15.notes == 2 and r15.notes[1].level == WARN and r15.notes[1].msg == LOCAL_WARN
      if front then
        chk(("D42-R15 local_core at no file, nothing at core_path, a setup_cmd in front: it exited with 126 or 127 (%s);"
            .. " the WARN, then the exit's notice last"):format(tostring(r15.code)),
            (r15.code == 126 or r15.code == 127) and warned and exit_last(r15, r15.code, false)
            and not said(r15):find("no backend started", 1, true), said(r15))
      else
        chk("D42-R15 local_core at no file, nothing at core_path, nothing in front, at 80 columns: the WARN, then the line"
            .. " for the exit, a WARN, which fits: " .. LOCAL_WARN .. STARTED, missing(r15.code, true) and warned
            and last(r15).level == WARN and last(r15).msg == LOCAL_WARN .. STARTED
            and #(LOCAL_WARN .. STARTED) <= vim.v.echospace and not said(r15):find("exited (code=", 1, true), said(r15))
      end
    end
    -- D42-R15-SHORT: the same with nothing in front, a longer alias and a
    -- narrow message line (a 50 column split, and narrower): the WARN and
    -- the line for the exit both keep the cause, each in a form that fits
    do
      local A = "fake-login-01"
      J.config.remote[A] = { host = "u@fake-login-01.invalid", core_path = CORE0,
                             local_core = tmp .. "/o2-r15-nothing/jupynvim-core" }
      local CAUSE, CAUSE_SHORT = "jupynvim: local_core points at no file", "jupynvim: local_core: no file"
      for _, cols in ipairs({ 50, 45 }) do
        local hs = base_case("o2-r15s-" .. cols)
        os.remove(remote_bin(hs))
        vim.o.columns = cols
        vim.env.JNV_FAKE_SHELL = DASH
        J.clients[A], J._binary_verified = nil, {}
        notes, exited = {}, nil
        local oks, serr = pcall(J.client_for, A)
        vim.wait(20000, function() return exited ~= nil end, 10)
        flush(); flush()
        vim.env.JNV_FAKE_SHELL = nil
        J.clients[A] = nil
        assert(oks, serr)
        local room = vim.v.echospace
        local want = room >= #CAUSE and CAUSE or CAUSE_SHORT
        -- the deploy's own WARN: the first of its forms that fits, whole (at
        -- 45 columns, 33 cells, the narrower form, not a cut of the wider)
        local warn_ok = #notes == 2 and notes[1].level == WARN and notes[1].msg == want
        chk(("D42-R15-SHORT local_core at no file, nothing at core_path, alias %s, at %d columns (v:echospace %d): the"
            .. " WARN and the line for the exit are each the cause in the first form that fits, whole: %s"):format(A, cols,
            room, want), missing(exited, true) and warn_ok and notes[2].level == WARN and notes[2].msg == want
            and #want <= room and not said({ notes = notes }):find("exited (code=", 1, true), said({ notes = notes }))
      end
      J.config.remote[A] = nil
      J._deploy_said[A] = nil
      if J._core_spawns then J._core_spawns[A] = nil end
      pcall(J._deploy_record_clear, A)
    end
    J._core_spawns = {}
    vim.o.columns = 200
    -- ── D46 whole forms on a narrow message line ──
    -- On a message line of 38 cells or more (v:echospace at 50 columns) no
    -- deploy or connect notice, and no line for the exit of a backend after
    -- one, is cut: the text is the first of its forms that fits, whole; the
    -- last form of a WARN or ERROR names no alias; the word that names a
    -- fact (an arch, an OS, a tool, an option, a job id, a call) is whole.
    -- At 80 columns nothing changes. A case of its own inside O2, where the
    -- real spawn and its exit (`exited`) are wired.
    case("D46 whole forms on a narrow message line", function()
      local A = "fake-login-01"
      local cells = vim.fn.strdisplaywidth
      local RO_D46
      local function exact(label, n, level, want)
        n = n or {}
        chk(("D46 %s at %d columns: %s"):format(label, vim.o.columns, want), n.level == level and n.msg == want
          and cells(want) <= vim.v.echospace, ("got [%s] %s"):format(tostring(n.level), tostring(n.msg)))
      end
      local function of_level(r, level)
        return vim.tbl_filter(function(n) return n.level == level end, r.notes)
      end
      -- every note of R is one line that fits
      local function all_fit(label, r)
        local bad = vim.tbl_filter(function(n)
          return n.msg:find("\n") ~= nil or cells(n.msg) > vim.v.echospace
        end, r.notes)
        chk(("D46 %s at %d columns: every note is one line that fits"):format(label, vim.o.columns), #bad == 0, said(r))
      end
      -- one connect of ALIAS (the real spawn, its exit awaited) to the
      -- release REL; SEED at core_path as attempt has it; opts.before(h)
      -- right before it; opts.stub: no process (RPC.spawn's stand-in)
      local function connect_as(alias, name, rel, seed, opts)
        opts = opts or {}
        local h = base_case(name)
        set_base(rel)
        pcall(J._deploy_record_clear, alias)
        if seed == nil then
          os.remove(remote_bin(h))
        elseif seed ~= "OLD" then
          write_file(remote_bin(h), seed)
          vim.fn.setfperm(remote_bin(h), "rwxr-xr-x")
        end
        notes, exited = {}, nil
        J.clients[alias] = nil
        J._binary_verified = {}
        vim.env.JNV_FAKE_SHELL = DASH
        if opts.before then opts.before(h) end
        local wrap = RPC.spawn
        if opts.stub then RPC.spawn = stub end
        local okc, cerr = pcall(J.client_for, alias)
        RPC.spawn = wrap
        if not opts.stub then vim.wait(20000, function() return exited ~= nil end, 10) end
        flush(); flush()
        vim.env.JNV_FAKE_SHELL = nil
        J.clients[alias] = nil
        assert(okc, cerr)
        return { notes = notes, code = exited, h = h }
      end
      local okd, derr = pcall(function()
        -- (a) alias fake, a release host out of reach (curl exits 7), nothing
        -- at core_path: the WARN and the line for the exit
        local CURL7 = tmp .. "/d46-curl"
        write_file(CURL7 .. "/curl", "#!/bin/sh\necho 'curl: (7) Failed to connect to the release host' >&2\nexit 7\n")
        vim.fn.setfperm(CURL7 .. "/curl", "rwxr-xr-x")
        vim.o.columns = 50
        vim.env.PATH = FAKEBIN .. ":" .. CURL7 .. ":" .. PATH0
        local oka, ra = pcall(connect_as, "fake", "d46-a", GOOD, nil)
        vim.env.PATH = FAKEBIN .. ":" .. PATH0
        -- the failure is not kept for the connects after this one
        set_base(GOOD)
        if J._release_dl_failed then J._release_dl_failed[Install._release_base() .. "/" .. TAG .. "/" .. ASSET] = nil end
        if J._dl_failed_for then J._dl_failed_for.fake = nil end
        assert(oka, ra)
        local wa = of_level(ra, WARN)
        chk(("D46 (a) a failed download, nothing at core_path: it exited (%s), two WARNs"):format(tostring(ra.code)),
            missing(ra.code) and #wa == 2, said(ra))
        exact("(a) the WARN", wa[1], WARN, "jupynvim: backend download failed")
        exact("(a) the line for the exit, last", last(ra), WARN, "jupynvim: backend download failed")
        all_fit("(a)", ra)

        -- (b) alias fake, dev_core with no cross build, nothing at core_path,
        -- nothing in front: the cross build's INFO names the arch, whole
        P.dev_core = true
        vim.fn.delete(PLUG .. "/core/target", "rf")
        local okb, rb = pcall(connect_as, "fake", "d46-b", GOOD, nil)
        P.dev_core = nil
        assert(okb, rb)
        local ARCH1 = TRIPLE:match("^[^-]+")
        exact("(b) the cross build's INFO", of_level(rb, INFO)[1], INFO, "jupynvim: cross-building " .. ARCH1 .. " ...")
        exact("(b) the WARN", of_level(rb, WARN)[1], WARN, "jupynvim: no cross build for dev_core")
        exact("(b) the line for the exit, last", last(rb), WARN, "jupynvim: no cross build for dev_core")
        chk("D46 (b) three notes: the INFO, the WARN, the line for the exit", #rb.notes == 3, said(rb))
        all_fit("(b)", rb)

        -- (c) alias fake-login-01 (13 cells)
        J.config.remote[A] = { host = "u@fake-login-01.invalid", core_path = CORE0 }
        -- a release refused here (a bad signature), nothing at core_path
        local rc = connect_as(A, "d46-c-refused", TAMPERED, nil)
        local ec = of_level(rc, ERROR)
        chk(("D46 (c) a refused release, nothing at core_path: it exited (%s), two ERRORs"):format(tostring(rc.code)),
            missing(rc.code) and #ec == 2, said(rc))
        exact("(c) the ERROR", ec[1], ERROR, "jupynvim: backend refused")
        exact("(c) the line for the exit, last", last(rc), ERROR, "jupynvim: backend refused")
        all_fit("(c) refused", rc)
        -- the remote's own refusal: a file that cannot run, where nothing
        -- can be written (D37's set-up)
        J.config.remote[A].core_path = "~/lab/bin/jupynvim-core"
        local function ro(h, mode)
          RO_D46 = h .. "/lab/bin"
          write_file(RO_D46 .. "/jupynvim-core", "OLD\n")
          vim.fn.setfperm(RO_D46 .. "/jupynvim-core", mode)
          vim.fn.setfperm(RO_D46, "r-xr-xr-x")
        end
        rc = connect_as(A, "d46-c-remote", GOOD, "OLD", { before = function(h) ro(h, "rw-r--r--") end })
        vim.fn.setfperm(RO_D46, "rwxr-xr-x")
        exact("(c) the remote's refusal", of_level(rc, ERROR)[1], ERROR, "jupynvim: remote refused the backend")
        exact("(c) the remote's refusal, the line for the exit", last(rc), ERROR, "jupynvim: remote refused the backend")
        all_fit("(c) the remote's refusal", rc)
        -- a backend that can run where this user cannot write: the WARN,
        -- then (said earlier in this Neovim) the entry alone, with its forms
        rc = connect_as(A, "d46-c-kept", GOOD, "OLD", { before = function(h) ro(h, "rwxr-xr-x") end })
        exact("(c) core_path not writable", of_level(rc, WARN)[1], WARN, "jupynvim: core_path not writable")
        all_fit("(c) kept", rc)
        vim.fn.setfperm(RO_D46, "r-xr-xr-x")
        notes, exited = {}, nil
        J.clients[A], J._binary_verified = nil, {}
        vim.env.JNV_FAKE_SHELL = DASH
        local okk, kerr = pcall(J.client_for, A)
        local forms = vim.deepcopy((J._deploy_said[A] or {}).forms)
        vim.wait(20000, function() return exited ~= nil end, 10)
        flush(); flush()
        vim.env.JNV_FAKE_SHELL = nil
        J.clients[A] = nil
        vim.fn.setfperm(RO_D46, "rwxr-xr-x")
        assert(okk, kerr)
        chk("D46 (c) told earlier: the entry's forms end with the form with no alias: jupynvim: core_path not writable",
            type(forms) == "table" and forms[#forms] == "jupynvim: core_path not writable", vim.inspect(forms))
        exact("(c) told earlier, the line for the exit", last({ notes = notes }), WARN, "jupynvim: core_path not writable")
        J.config.remote[A].core_path = CORE0
        -- a remote other than Linux (D33's set-up), nothing at core_path
        vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = "Darwin", "arm64"
        local okr, rd = pcall(connect_as, A, "d46-c-darwin", GOOD, nil)
        vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = nil, nil
        assert(okr, rd)
        exact("(c) Darwin", rd.notes[1], WARN, "jupynvim: Darwin, not uploaded")
        exact("(c) Darwin, the line for the exit, last", last(rd), WARN, "jupynvim: Darwin, not uploaded")
        chk("D46 (c) Darwin: two notes", #rd.notes == 2, said(rd))
        -- a good deploy: at 50 the update with no alias; at 80 B10's line
        for _, cols in ipairs({ 50, 80 }) do
          vim.o.columns = cols
          local rg = connect_as(A, "d46-c-good-" .. cols, GOOD, "OLD", { stub = true })
          local L80 = ("jupynvim: backend v%s updated on %s (signature checked)"):format(VERSION, A)
          local want = cols == 50 and "jupynvim: backend updated"
            or (cells(L80) <= vim.v.echospace and L80 or ("jupynvim: backend updated on %s"):format(A))
          exact("(c) a good deploy", of_level(rg, INFO)[#of_level(rg, INFO)], INFO, want)
          all_fit("(c) a good deploy", rg)
        end
        vim.o.columns = 50

        -- (e) :JupynvimUseJob for a job, as D42-R4 drives it, alias
        -- fake-login-01: the job id whole
        for _, cols in ipairs({ 50, 80 }) do
          local he = base_case("d46-e-" .. cols)
          os.remove(remote_bin(he))
          pcall(J._deploy_record_clear, A)
          vim.o.columns = cols
          J.config.auto_install = false
          vim.env.JNV_FAKE_PATH = SRUN_DIR .. ":/usr/bin:/bin"
          vim.env.JNV_FAKE_SHELL = DASH
          J.clients[A], J._binary_verified, J._slurm_cache, J._core_spawns = nil, {}, {}, {}
          local browse = J.remote_browse
          ---@diagnostic disable-next-line: duplicate-set-field
          J.remote_browse = function() end
          notes, exited = {}, nil
          local oke, eerr = pcall(J.use_job, A, "34567890")
          vim.wait(20000, function() return exited ~= nil end, 10)
          flush(); flush()
          J.remote_browse = browse
          vim.env.JNV_FAKE_PATH, vim.env.JNV_FAKE_SHELL = nil, nil
          J.config.auto_install = nil
          J._slurm_cache, J.clients[A] = {}, nil
          pcall(J._set_active_alias, nil)
          assert(oke, eerr)
          -- the backend never answers here (its srun exits), so the line that says the alias runs in the job
          -- is not said: the start is, with the job id whole at both widths
          exact("(e) :JupynvimUseJob 34567890, the start in the job", of_level({ notes = notes }, INFO)[1], INFO,
            cols == 50 and "jupynvim: starting in job 34567890"
              or ("jupynvim: starting the %s backend in job 34567890"):format(A))
          all_fit("(e)", { notes = notes })
        end
        vim.o.columns = 50

        -- (d) the table: every member's short as connect.lua passes it (each
        -- text is found in connect.lua, so a short changed there fails here),
        -- for the aliases fake and fake-login-01, at 80 and 50 columns: at 80
        -- the short itself; at 50 a whole form of at most 38 cells with the
        -- member's fact word whole; the last form of a deploy's WARN or ERROR
        -- names no alias; a short with no alias prefix gets no form of its own; no form
        -- twice; the caller's list is left as it was
        local NF, FF = J._notice_forms, J._first_fit
        chk("D46 (d) J._notice_forms and J._first_fit are there", type(NF) == "function" and type(FF) == "function",
            type(NF) .. " " .. type(FF))
        local function whole_word(s, w) return s:find("%f[%w_]" .. vim.pesc(w) .. "%f[^%w_]") ~= nil end
        -- the first of FORMS that fits the message line (a string: itself)
        local function pick(forms)
          if type(forms) ~= "table" then return forms end
          for _, f in ipairs(forms) do if cells(f) <= vim.v.echospace then return f end end
          return forms[#forms]
        end
        if type(NF) == "function" and type(FF) == "function" then
          local SRC = read_file(REPO .. "/lua/jupynvim/backend/connect.lua") or ""
          local T = {}
          local function row(id, lv, src, mk, fact, forms)
            T[#T + 1] = { id = id, lv = lv, src = src, mk = mk, fact = fact, forms = forms }
          end
          local function pre(s) return function(a) return ("jupynvim: %s: %s"):format(a, s) end end
          local function lit(s) return function() return s end end
          for _, s in ipairs({ { 1, "W", "no signed backend" }, { 2, "W", "check interrupted" },
                               { 3, "E", "backend not checked" }, { 4, "W", "curl not found", "curl" },
                               { 5, "W", "download interrupted" }, { 7, "W", "backend not checked" },
                               { 8, "W", "backend not stored" }, { 9, "W", "backend download failed" },
                               { 10, "E", "backend refused" }, { 11, "W", "core_path not writable", "core_path" },
                               { 12, "W", "core_path not writable", "core_path" }, { 13, "W", "no signed backend" },
                               { 14, "W", "backend file gone" }, { 15, "W", "backend unreadable" },
                               { 16, "W", "backend not hashed" }, { 17, "W", "no cross build for dev_core", "dev_core" },
                               { 19, "W", "bad core_path", "core_path" }, { 20, "W", "backend not uploaded" },
                               { 21, "W", "check interrupted" }, { 24, "W", "backend not copied" },
                               { 25, "E", "backend refused" }, { 26, "W", "upload interrupted" } }) do
            row(s[1], s[2], ('prefix("%s")'):format(s[3]), pre(s[3]), s[4])
          end
          for _, sys in ipairs({ "Darwin", "FreeBSD", "OpenBSD", "NetBSD", "SunOS" }) do
            row(22, "W", 'prefix(("%s, not uploaded"):format(sys))', pre(sys .. ", not uploaded"), sys)
          end
          for _, arch in ipairs({ "ppc64le", "riscv64", "sparc64", "armv7l", "armv6l", "mips64", "ppc64", "s390x", "i686",
                                  "i386", "loongarch64" }) do
            row(23, "W", 'prefix("unsupported arch " .. arch)', pre("unsupported arch " .. arch), arch)
          end
          row(6, "E", '"jupynvim: bad JUPYNVIM_RELEASE_BASE"', lit("jupynvim: bad JUPYNVIM_RELEASE_BASE"),
            "JUPYNVIM_RELEASE_BASE")
          row(18, "W", '"jupynvim: local_core points at no file"', lit("jupynvim: local_core points at no file"),
            "local_core", { "jupynvim: local_core points at no file", "jupynvim: local_core: no file" })
          row(27, "E", '"jupynvim: backend upload failed"', lit("jupynvim: backend upload failed"))
          row(28, "E", '("jupynvim: %s refused the backend"):format(alias)',
            function(a) return ("jupynvim: %s refused the backend"):format(a) end, nil,
            { "jupynvim: remote refused the backend" })
          row(29, "I", '("jupynvim: backend updated on %s"):format(alias)',
            function(a) return ("jupynvim: backend updated on %s"):format(a) end, nil, { "jupynvim: backend updated" })
          row(30, "I", '"jupynvim: downloading backend ..."', lit("jupynvim: downloading backend ..."))
          row(30, "I", '"jupynvim: uploading backend ..."', lit("jupynvim: uploading backend ..."))
          row(34, "W", '"jupynvim: backend deploy failed"', lit("jupynvim: backend deploy failed"))
          -- 39: the connect notices that fit already
          row(39, "I", '"jupynvim: connected"', lit("jupynvim: connected"))
          row(39, "W", '"jupynvim: no ssh master after the auth"', lit("jupynvim: no ssh master after the auth"))
          row(39, "W", '"jupynvim: connect failed (code=" .. code .. ")"', lit("jupynvim: connect failed (code=255)"))
          row(39, "W", '("jupynvim: %s respawn failed"):format(alias)',
            function(a) return ("jupynvim: %s respawn failed"):format(a) end)
          row(39, "W", '"jupynvim: " .. alias .. " not connected"', function(a) return "jupynvim: " .. a .. " not connected" end)
          row(39, "I", '"jupynvim: " .. alias .. " disconnected"', function(a) return "jupynvim: " .. a .. " disconnected" end)
          row(39, "E", '"jupynvim: no such remote profile"', lit("jupynvim: no such remote profile"))
          for _, t in ipairs(T) do
            local bad = {}
            if not SRC:find(t.src, 1, true) then bad[#bad + 1] = "not in connect.lua: " .. t.src end
            for _, f in ipairs(t.forms or {}) do
              if not SRC:find('"' .. f .. '"', 1, true) then bad[#bad + 1] = "form not in connect.lua: " .. f end
            end
            for _, a in ipairs({ "fake", A }) do
              local short = t.mk(a)
              local given = t.forms and vim.deepcopy(t.forms) or nil
              local forms = NF(a, short, t.forms)
              local seen = {}
              for _, f in ipairs(forms) do
                if seen[f] then bad[#bad + 1] = a .. ": twice: " .. f end
                seen[f] = true
              end
              if forms[1] ~= short then bad[#bad + 1] = a .. ": not the short first: " .. vim.inspect(forms) end
              if forms == t.forms or not vim.deep_equal(t.forms, given) then bad[#bad + 1] = a .. ": the caller's list changed" end
              local p = ("jupynvim: %s: "):format(a)
              if short:sub(1, #p) ~= p then
                local want = { short }
                for _, f in ipairs(t.forms or {}) do if f ~= short then want[#want + 1] = f end end
                if not vim.deep_equal(forms, want) then bad[#bad + 1] = a .. ": a form of its own for a short with no alias: "
                  .. vim.inspect(forms) end
              end
              -- (a deploy's WARN or ERROR, the entry kept for the exit; the
              -- connect notices of 39 keep no entry and fit with a 13 cell alias)
              if t.lv ~= "I" and t.id < 35 and forms[#forms]:find(a, 1, true) then
                bad[#bad + 1] = a .. ": the last form names the alias"
              end
              for _, cols in ipairs({ 80, 50 }) do
                vim.o.columns = cols
                local s = FF(forms)
                if cols == 80 and s ~= short then bad[#bad + 1] = ("%s at 80: %s, not the short"):format(a, tostring(s)) end
                if cols == 50 and not (cells(s) <= 38 and cells(s) <= vim.v.echospace and vim.tbl_contains(forms, s)
                    and (not t.fact or whole_word(s, t.fact))) then
                  bad[#bad + 1] = ("%s at 50: %s (%d cells)"):format(a, tostring(s), cells(s or ""))
                end
              end
            end
            chk(("D46 (d) member %d, %s: whole at 80 and 50 columns, aliases fake and %s"):format(t.id, t.mk(A), A),
                #bad == 0, table.concat(bad, "; "))
          end
          chk("D46 (d) no short: the caller's forms alone, nothing raised",
              vim.deep_equal({ pcall(NF, A, nil, { "jupynvim: x" }) }, { true, { "jupynvim: x" } }),
              vim.inspect({ pcall(NF, A, nil, { "jupynvim: x" }) }))
          -- B21: the forms and the pick, at 50 columns
          vim.o.columns = 50
          local short21 = ("jupynvim: %s: unsupported arch ppc64le"):format(A)
          local t21 = uv.hrtime()
          for _ = 1, 10000 do FF(NF(A, short21)) end
          local mean21 = (uv.hrtime() - t21) / 1e6 / 10000
          local lim21, why21 = limit(0.05)
          chk(("D46 B21 J._first_fit(J._notice_forms(alias, short)) at 50 columns: mean of 10,000 %.5f ms, %s (load %s)")
              :format(mean21, why21, loadavg()), mean21 <= lim21, mean21)
        end
        -- the members whose forms the call site gives, by the real call (each
        -- runs on a tree with no J._notice_forms too)
        vim.o.columns = 50
        do
          -- 36: M._call_failed's default short, by every `what` lua/ passes
          local WHATS, wseen = {}, {}
          for _, f in ipairs(vim.fn.globpath(REPO .. "/lua", "**/*.lua", false, true)) do
            for l in (read_file(f) or ""):gmatch("[^\n]+") do
              local wh = l:match('_call_failed%([^,]+,%s*"([%w_]+)"') or l:match('[^%w_]failed%(state,%s*"([%w_]+)"')
                or l:match('list_failed%(state%.alias,%s*"([%w_]+)"')
              if wh and not wseen[wh] then wseen[wh] = true; WHATS[#WHATS + 1] = wh end
            end
          end
          local known = { "fs_read", "fs_write", "create", "delete", "rename", "find_files", "search", "proc_spawn", "fs_list" }
          chk("D46 (d) member 36: every `what` lua/ passes to M._call_failed is found: " .. table.concat(WHATS, " "),
              #vim.tbl_filter(function(k) return not wseen[k] end, known) == 0, table.concat(WHATS, " "))
          local real_notice, got = J._notice, nil
          ---@diagnostic disable-next-line: duplicate-set-field
          J._notice = function(level, line, short, full) got = { level = level, line = line, short = short, full = full } end
          local okw, werr = pcall(function()
            for _, wh in ipairs(WHATS) do
              local bad = {}
              for _, a in ipairs({ "fake", A }) do
                for _, cols in ipairs({ 80, 50 }) do
                  vim.o.columns = cols
                  got = nil
                  J._call_failed(a, wh, "the reason", {}, nil)
                  local short = got and got.short
                  local s = pick(short)
                  local wide = ("jupynvim: %s failed; see the log"):format(wh)
                  if cols == 80 and s ~= wide then bad[#bad + 1] = ("%s at 80: %s"):format(a, tostring(s)) end
                  if cols == 50 and not (type(s) == "string" and cells(s) <= 38 and whole_word(s, wh)
                      and (type(short) ~= "table" or vim.tbl_contains(short, s))) then
                    bad[#bad + 1] = ("%s at 50: %s"):format(a, tostring(s))
                  end
                end
              end
              chk(("D46 (d) member 36, %s: at 80 %s; at 50 a whole form that fits"):format(wh,
                  ("jupynvim: %s failed; see the log"):format(wh)), #bad == 0, table.concat(bad, "; "))
            end
            got = nil
            J._call_failed(A, "fs_list", "the reason", {}, { short = "jupynvim: listing failed; see the log" })
            chk("D46 (d) member 36: a given opts.short stays", got ~= nil and got.short == "jupynvim: listing failed; see the log",
                vim.inspect(got))
          end)
          J._notice = real_notice
          assert(okw, werr)
          -- 37: the session profile INFO, by a connect to a host with no
          -- profile (the connect itself not run)
          local real_connect = J.connect
          ---@diagnostic disable-next-line: duplicate-set-field
          J.connect = function() end
          local okp, perr = pcall(function()
            for _, host in ipairs({ "fake", "fake-login-01" }) do
              local alias = host:gsub("[^%w]+", "_")
              for _, cols in ipairs({ 80, 50 }) do
                vim.o.columns = cols
                local saved = J.config.remote[alias]
                J.config.remote[alias] = nil
                notes = {}
                J.connect_adhoc(host)
                J.config.remote[alias] = saved
                local line = ("jupynvim: session profile %s -> %s; add it to config.remote to keep it"):format(alias, host)
                local want = cells(line) <= vim.v.echospace and line
                  or cols == 80 and ("jupynvim: session profile %s"):format(alias)
                  or (cells(("jupynvim: session profile %s"):format(alias)) <= vim.v.echospace
                    and ("jupynvim: session profile %s"):format(alias) or "jupynvim: session profile added")
                exact(("(d) member 37, session profile %s"):format(alias), notes[1], INFO, want)
              end
            end
            -- 38: :JupynvimUseJob with no ssh master yet: its INFO before the
            -- connect
            vim.env.JNV_FAKE_MASTER = tmp .. "/d46-no-master"
            os.remove(vim.env.JNV_FAKE_MASTER)
            for _, a in ipairs({ "fake", A }) do
              for _, job in ipairs({ "34567890", "" }) do
                for _, cols in ipairs({ 80, 50 }) do
                  vim.o.columns = cols
                  notes = {}
                  J.use_job(a, job)
                  local brief = job ~= "" and ("job " .. job) or "login node"
                  local line = ("jupynvim: %s -> %s (connecting)"):format(a, job ~= "" and brief or "login node (no slurm)")
                  local want = cells(line) <= vim.v.echospace and line
                    or cells(("jupynvim: %s -> %s"):format(a, brief)) <= vim.v.echospace and ("jupynvim: %s -> %s"):format(a, brief)
                    or ("jupynvim: now on %s"):format(brief)
                  exact(("(d) member 38, :JupynvimUseJob %s %s"):format(a, job), notes[1], INFO, want)
                end
              end
            end
            -- the login node's form with no alias, for an alias the first
            -- form does not fit with (18 cells)
            local LONG = "fake-login-node-01"
            J.config.remote[LONG] = { host = "u@fake-login-node-01.invalid", core_path = CORE0 }
            vim.o.columns = 50
            notes = {}
            local okl, lerr = pcall(J.use_job, LONG, "")
            J.config.remote[LONG] = nil
            assert(okl, lerr)
            exact("(d) member 38, :JupynvimUseJob " .. LONG .. " back to the login node", notes[1], INFO,
              "jupynvim: now on login node")
          end)
          vim.env.JNV_FAKE_MASTER = nil
          J.connect = real_connect
          J._slurm_cache = {}
          J.config.remote.fake = P
          J.config.remote.fake_login_01 = nil
          assert(okp, perr)
          -- 31, 32 and the cross build's done INFO: the cross build of the
          -- arch's triple, missing (the build fails, then makes one) and older
          -- than the source (the build fails, the older one goes up)
          local ART = PLUG .. "/core/target/" .. TRIPLE .. "/release/jupynvim-core"
          local okx, xerr = pcall(function()
            -- (45 columns, 33 cells: each one's narrowest form)
            for _, cols in ipairs({ 80, 50, 45 }) do
              vim.o.columns = cols
              local function fit(line, forms)
                if cells(line) <= vim.v.echospace then return line end
                for _, f in ipairs(forms) do if cells(f) <= vim.v.echospace then return f end end
              end
              vim.fn.delete(PLUG .. "/core/target", "rf")
              cross_fails()
              notes = {}
              J._cross_build_if_stale(TRIPLE)
              exact("(d) member 31, the cross build starts", notes[1], INFO,
                fit(("jupynvim: linux binary missing, cross-building %s ..."):format(TRIPLE),
                  { ("jupynvim: cross-building %s ..."):format(TRIPLE), ("jupynvim: cross-building %s ..."):format(ARCH1),
                    "jupynvim: cross-building ..." }))
              write_file(ART, "older\n")
              uv.fs_utime(ART, 1000, 1000)
              notes = {}
              J._cross_build_if_stale(TRIPLE)
              exact("(d) member 32, the cross build failed, the older build goes up", notes[#notes], WARN,
                fit("jupynvim: cross-build failed, the older build goes up; see the log",
                  { "jupynvim: cross-build failed; see the log", "jupynvim: cross-build failed" }))
              vim.fn.delete(PLUG .. "/core/target", "rf")
              ---@diagnostic disable-next-line: duplicate-set-field
              J._cross_build_cmd = function()
                return { "/bin/sh", "-c", 'mkdir -p "$1" && printf dev > "$1/jupynvim-core"', "sh", vim.fs.dirname(ART) }
              end
              notes = {}
              J._cross_build_if_stale(TRIPLE)
              exact("(d) the cross build done", notes[#notes], INFO,
                fit("jupynvim: cross-build done, uploading to the remote",
                  { "jupynvim: cross-build done; uploading", "jupynvim: cross-build done" }))
            end
          end)
          cross_fails()
          vim.fn.delete(PLUG .. "/core/target", "rf")
          assert(okx, xerr)
        end
      end)
      vim.env.PATH = FAKEBIN .. ":" .. PATH0
      vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE, vim.env.JNV_FAKE_SHELL, vim.env.JNV_FAKE_PATH = nil, nil, nil, nil
      if RO_D46 then vim.fn.setfperm(RO_D46, "rwxr-xr-x") end
      P.dev_core = nil
      J.config.auto_install = nil
      J.config.remote[A] = nil
      J._deploy_said[A] = nil
      if J._core_spawns then J._core_spawns[A] = nil end
      pcall(J._deploy_record_clear, A)
      J._core_spawns = {}
      vim.o.columns = 200
      assert(okd, derr)
    end)
    -- (x) a call to a backend that cannot start, after a refused deploy: the
    -- caller says nothing of it (M._call_failed: the start said it, and the log
    -- has that it is not said again), whether the call was in flight as the
    -- backend died or found it gone, and the refusal stays last. The deploy's
    -- word stands, so each call spawns a backend that exits again.
    attempt("o2-calls", TAMPERED, nil, DASH)
    local Pick, Term = require("jupynvim.remote.pick"), require("jupynvim.remote.term")
    local function call(what, logged, fn)
      notes, exited = {}, nil
      local log0 = #(read_file(Log.path()) or "")
      vim.env.JNV_FAKE_SHELL = DASH
      local okf, ferr = pcall(fn)
      vim.wait(20000, function() return exited ~= nil end, 10)
      local flushed = false
      vim.schedule(function() flushed = true end)
      vim.wait(2000, function() return flushed end, 5)
      vim.env.JNV_FAKE_SHELL = nil
      local rc2 = { notes = notes, code = exited, logged = (read_file(Log.path()) or ""):sub(log0 + 1) }
      chk(("O2 (x) %s: the refusal is the last notice, saying no backend started"):format(what),
          okf and missing(rc2.code) and last(rc2).level == ERROR and last(rc2).msg == REFUSED .. STARTED,
          tostring(ferr) .. " " .. said(rc2))
      chk(("O2 (x) %s: no notice says the call failed or that the shell is missing, and the log has that the start said it"):format(what),
          not said(rc2):find(" failed: ", 1, true) and not said(rc2):find("unavailable", 1, true)
          and rc2.logged:find(logged, 1, true) ~= nil, said(rc2) .. " " .. rc2.logged:sub(-300))
    end
    local SAID = "not said again, the start of the fake backend said it: "
    call("an open", SAID, function() J.open("nb.ipynb", { alias = "fake" }) end)
    call("the file picker", SAID, function() Pick.files("fake", "~") end)
    call("a grep", SAID, function() Pick.grep("fake", "~", "needle") end)
    call("a terminal", SAID, function() Term.open("fake") end)
    pcall(vim.cmd, "silent! only!")
    -- a shell of the profile's own: its retry with bash is for a remote that
    -- lacks it, not for a backend that is gone
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b):find("term://fake/", 1, true) then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
    end
    P.shell = "zsh"
    local okz, zerr = pcall(call, "a terminal with a shell of its own", SAID,
      function() Term.open("fake") end)
    P.shell = nil
    pcall(vim.cmd, "silent! only!")
    assert(okz, zerr)
  end)
  vim.env.JNV_FAKE_OS, vim.env.JNV_FAKE_MACHINE = nil, nil
  P.setup_cmd, P.slurm = nil, nil
  J._slurm_cache = {}
  vim.env.PATH = FAKEBIN .. ":" .. PATH0
  vim.env.JNV_FAKE_SHELL = nil
  RPC.spawn = stub
  vim.o.columns = 200
  J.clients.fake, J._binary_verified = nil, {}
  clear_record()
  assert(ok, err)
end)

-- ── D47 a new backend is told to the remote explorer ────────────────────
-- A tree the explorer shows is listed and watched on one backend; the next
-- (a reconnect, the start after a login, a respawn by any caller) passes
-- spawn_client, which tells the explorer, right after it put the client in
-- routing, so the tree is listed and watched again on it
-- (tests/spec/remote/explorer_list_spec.lua W has what the explorer does).
-- It reads package.loaded: a spawn never loads the explorer.
case("D47 a new backend is told to the remote explorer", function()
  local EX = "jupynvim.remote.explorer"
  local EX0, STUB_SPAWN = package.loaded[EX], RPC.spawn
  local told, spawns = {}, 0
  local function teller(raise)
    return { backend_started = function(alias, cl)
      told[#told + 1] = { alias = alias, cl = cl, routed = J.clients[alias] == cl }
      if raise then error("the explorer's hook raised", 0) end
    end }
  end
  local function shown()
    local t = {}
    for i, x in ipairs(told) do
      t[i] = ("%s %s%s"):format(x.alias, tostring(x.cl), x.routed and " (in routing)" or "")
    end
    return ("%d spawns; told %d: %s"):format(spawns, #told, table.concat(t, ", "))
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  RPC.spawn = function(...)
    spawns = spawns + 1
    return STUB_SPAWN(...)
  end
  local ok, err = pcall(function()
    base_case("d47")
    package.loaded[EX] = teller(false)
    local r = deploy()
    chk("D47 a remote spawn: one spawn, and the explorer told once, of fake and the client in routing",
      r.ok and spawns == 1 and #told == 1 and told[1].alias == "fake" and told[1].cl == J.clients.fake
        and told[1].routed and J.clients.fake ~= nil, tostring(r.err) .. "; " .. shown())
    local n = #told
    local okc, c = pcall(J.client_for, "fake")
    chk("D47 a client_for of the backend in routing spawns nothing and tells nothing",
      okc and c == J.clients.fake and spawns == 1 and #told == n, tostring(c) .. "; " .. shown())
    -- an explorer whose hook raises: the spawn goes on
    J.clients.fake = nil
    package.loaded[EX] = teller(true)
    local okr, cr = pcall(J.client_for, "fake")
    chk("D47 an explorer whose hook raises: it was told, and the spawn still gives its client, in routing",
      okr and cr ~= nil and J.clients.fake == cr and spawns == 2 and #told == n + 1, tostring(cr) .. "; " .. shown())
    n = #told
    -- no explorer loaded
    J.clients.fake = nil
    package.loaded[EX] = nil
    local okn, cn = pcall(J.client_for, "fake")
    chk("D47 with no explorer loaded a spawn raises nothing and loads none",
      okn and cn ~= nil and spawns == 3 and package.loaded[EX] == nil, tostring(cn) .. "; " .. shown())
    -- the local backend
    package.loaded[EX] = teller(false)
    local client0, core0, root0 = J.client, J.config.core_path, J._plugin_root
    J.client = nil
    J.config.core_path = REPO .. "/core/target/release/jupynvim-core"
    ---@diagnostic disable-next-line: duplicate-set-field
    J._plugin_root = function() error("no plugin root in this row", 0) end
    local okl, cl = pcall(J.client_for, "local")
    J.client, J.config.core_path, J._plugin_root = client0, core0, root0
    chk("D47 a spawn of the local backend tells the explorer nothing", okl and spawns == 4 and #told == n,
      tostring(cl) .. "; " .. shown())
  end)
  RPC.spawn = STUB_SPAWN
  package.loaded[EX] = EX0
  J.clients.fake = nil
  assert(ok, err)
end)

-- ── restore ─────────────────────────────────────────────────────────────
vim.system = real_system
vim.notify = real_notify
vim.fn.stdpath = orig_stdpath
Install._curl = real_curl
RPC.spawn = orig_spawn
J._plugin_root, J._cross_build_cmd = orig_root, orig_cross
vim.env.PATH = PATH0
vim.env.JUPYNVIM_RELEASE_BASE = BASE0
vim.env.JNV_FAKE_HOME, vim.env.JNV_FAKE_SSH_LOG = nil, nil
sig_reset()
vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL DEPLOY-SIGN CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nDEPLOY-SIGN: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
