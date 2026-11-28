-- Regression test for the number of SSH round trips a remote connect spends
-- verifying the backend binary.
--
-- Why this is worth a test: on a loaded cluster login node one ssh channel is
-- not cheap. Measured against PSC bridges2 on 2026-08-28, `hostname` over an
-- already-authenticated ControlMaster took 21.4s, 44.7s and 47.4s back to
-- back. ensure_remote_binary used to spend TWO of those (a `uname` probe,
-- then a separate `cat <marker>`) before the backend was even spawned, every
-- single connect, on the UI thread. That is where "takes forever to load"
-- came from, so the round-trip count is the thing to pin down.
--
-- Asserted here:
--   1. a cold verify costs exactly ONE ssh round trip (arch + marker folded
--      into one channel), not two, and a cold deploy TWO in all (the probe,
--      then the upload, which writes the marker in the same channel);
--   2. a second verify with an unchanged local binary costs ZERO, because the
--      confirmed sha is remembered across sessions;
--   3. that memory is dropped when a spawn reports 127 (binary gone), so we
--      re-probe instead of trusting a stale record;
--   4. a changed local binary re-probes and re-uploads.

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local fails = 0
local function fail(m) io.write("FAIL: " .. m .. "\n"); fails = fails + 1 end
local function ok(m) io.write("  ok " .. m .. "\n") end

local J = require("jupynvim")

-- Isolate the persisted deploy record from the real cache dir.
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local orig_stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  if what == "cache" then return tmp end
  return orig_stdpath(what)
end

-- A stand-in for the cross-built linux artifact. Its bytes are the "version".
local fake_bin = tmp .. "/jupynvim-core-linux"
local function write_bin(contents)
  local f = assert(io.open(fake_bin, "w")); f:write(contents); f:close()
end
write_bin("v1")

J.config = J.config or {}
J.config.remote = J.config.remote or {}
J.config.remote.probehost = {
  host = "user@probehost.invalid",
  core_path = "~/.local/bin/jupynvim-core",
  local_core = fake_bin,   -- pins the artifact, so no cross-build is attempted
}

-- ---- stub the outside world -------------------------------------------
-- Count only ssh invocations that actually cross the network. `ssh -O check`
-- (master_alive) is a local query against the control socket and costs
-- nothing, so it must not be counted as a round trip.
local ssh_cmds = {}
local probe_cmds = {}   -- the staleness probes specifically
local orig_system = vim.system
local orig_fn_system = vim.fn.system
local uploaded = 0

---@diagnostic disable-next-line: duplicate-set-field
vim.system = function(cmd, opts, on_exit)
  local joined = table.concat(cmd, " ")
  local out = ""
  -- The local hash (install.lua sha256_of), told apart by argv's first word:
  -- the upload's remote script names shasum too.
  if cmd[1] == "shasum" then
    _G.__shasums = (_G.__shasums or 0) + 1
    -- stand-in hash: the file's own bytes, so "v1" and "v2" differ
    local f = io.open(fake_bin, "r")
    local body = f and f:read("*a") or ""
    if f then f:close() end
    -- must be HEX: the production code parses it with match("^(%x+)")
    _G.__local_sha = (body:gsub(".", function(c) return ("%02x"):format(c:byte()) end))
    local res = { stdout = _G.__local_sha .. "  " .. fake_bin .. "\n", code = 0, stderr = "" }
    if on_exit then on_exit(res) end
    return { wait = function() return res end }
  end
  if joined:match("ssh") and not joined:match("%-O check") then
    table.insert(ssh_cmds, joined)
    -- A staleness probe is any read of the arch or the marker. The combined
    -- form matches on "uname -sm" and counts once; the pre-fix code issued two
    -- separate ones (uname, then `cat <marker>`) and counts twice. Writing the
    -- marker back after an upload is a write, not a probe.
    if joined:match("uname %-sm")
       or (joined:match("sha256") and not joined:match("printf")) then
      table.insert(probe_cmds, joined)
    end
    if joined:match("uname %-sm") then
      -- one channel answering BOTH probes: OS and arch, then the path the
      -- remote's sh resolved core_path to (its home is /home/u) and the
      -- marker beside it, as the probe prints them
      local arg = joined:match("jnv%-probe '([^']*)'$") or "~/missing"
      out = "Linux x86_64\njnv-path " .. (arg:gsub("^~/", "/home/u/")) .. "\n"
        .. (_G.__remote_sha and ("jnv-sha " .. _G.__remote_sha .. "\n") or "")
    elseif joined:match("jnv%-deploy") then
      -- the upload: the bytes stream in from the file, and the remote
      -- script writes the marker and answers in the same channel
      uploaded = uploaded + 1
      _G.__remote_sha = _G.__local_sha       -- upload lands
      out = "jnv-deploy ok unsigned\n"
    end
  end
  local res = { stdout = out, code = 0, stderr = "" }
  if on_exit then on_exit(res) end
  return { wait = function() return res end }
end

---@diagnostic disable-next-line: duplicate-set-field
vim.fn.system = function(cmd)
  local joined = type(cmd) == "table" and table.concat(cmd, " ") or tostring(cmd)
  -- vim.v.shell_error is READ-ONLY, so it cannot be set directly. Run a
  -- real trivial command through the original to make it 0, which is what
  -- master_alive actually checks.
  orig_fn_system({ "true" })
  if joined:match("%-O check") then return "Master running" end
  return ""
end

-- ensure_remote_binary is a local inside Connect.install; drive it the way
-- production does, through client_for, with the actual spawn stubbed out.
local RPC = require("jupynvim.rpc")
local orig_spawn = RPC.spawn
local spawn_exit                     -- captured on_exit, to simulate a dying spawn
local spawned                        -- the stub client, to mark it as having answered
---@diagnostic disable-next-line: duplicate-set-field
RPC.spawn = function(o)
  spawn_exit = o.on_exit
  spawned = {
    job = 1,
    on = function() end,
    stop = function() end,
    request = function() end,
    notify = function() end,
    -- Image.attach probes kitty_attach; a non-nil error puts it in remote
    -- mode, which needs nothing else from us.
    call_sync = function() return "no tty in headless test" end,
  }
  return spawned
end

-- Returns (probe round trips, total round trips). Only the probes are what
-- this fix is about: an upload that genuinely has to happen costs its own
-- channel (the bytes stream in and the marker is written there) and always
-- will.
local function verify(label)
  ssh_cmds = {}
  probe_cmds = {}
  J.clients.probehost = nil
  J._binary_verified = J._binary_verified or {}
  J._binary_verified.probehost = nil        -- force the deploy check to run
  local okc, err = pcall(function() return J.client_for("probehost") end)
  if not okc then fail(label .. ": client_for errored: " .. tostring(err)) end
  return #probe_cmds, #ssh_cmds
end

-- ---- 1. cold verify: ONE round trip, not two --------------------------
_G.__remote_sha = nil
local n1, t1 = verify("cold")
if n1 ~= 1 then
  fail(("cold verify made %d probe round trips, expected exactly 1 (arch+marker in one channel); cmds:\n    %s")
    :format(n1, table.concat(ssh_cmds, "\n    ")))
else
  ok("cold verify: 1 probe round trip (was 2 before the fix)")
end
-- documents the rest of a first deploy: one upload, which writes the marker too
if t1 ~= 2 then
  fail(("cold verify total round trips = %d, expected 2 (probe + upload, the marker written by the upload)"):format(t1))
else
  ok("cold verify total: 2 (probe + upload, the marker written by the upload)")
end
-- and it really did carry both probes
local combined = false
for _, c in ipairs(ssh_cmds) do
  if c:match("uname %-sm") and c:match("sha256") then combined = true end
end
if not combined and n1 == 1 then
  fail("the single round trip did not carry both the arch probe and the marker read")
elseif combined then
  ok("that one channel carried both the arch probe and the marker read")
end
if uploaded ~= 1 then fail("expected the cold verify to upload once, got " .. uploaded)
else ok("cold verify uploaded the binary once") end

-- ---- 2. unchanged binary: ZERO round trips ----------------------------
local _, n2 = verify("warm")
if n2 ~= 0 then
  fail(("warm verify made %d ssh round trips, expected 0 (sha unchanged, already recorded); cmds:\n    %s")
    :format(n2, table.concat(ssh_cmds, "\n    ")))
else
  ok("warm verify with unchanged binary: 0 ssh round trips")
end

local HOST, CORE = J.config.remote.probehost.host, J.config.remote.probehost.core_path

-- the record must survive a fresh nvim session, not just this one
local rec = J._deploy_record_get("probehost", HOST, CORE)
if not rec or rec.sha ~= _G.__local_sha or rec.arch ~= "x86_64" then
  fail("deploy record not persisted correctly: " .. vim.inspect(rec))
else
  ok("deploy record persisted (arch=" .. rec.arch .. ")")
end

-- ---- 3. a spawn that dies before answering drops the record -----------
-- when that spawn trusted the record without a probe: 127 missing binary,
-- 126 wrong arch, 2 srun, 1 tcsh all say the record lied
for _, code in ipairs({ 127, 126, 2, 1 }) do
  verify("re-probe before " .. code)   -- after a drop this probes and records again
  verify("trusted before " .. code)    -- warm: the spawn rests on the record alone
  if spawn_exit then spawn_exit(code) end
  vim.wait(50)
  if J._deploy_record_get("probehost", HOST, CORE) ~= nil then
    fail(("a trusted spawn dying with %d before it answered must drop the deploy record"):format(code))
  else
    ok(("a trusted spawn dying with %d before answering dropped the deploy record"):format(code))
  end
end
local n3 = verify("after a failed spawn")
if n3 ~= 1 then
  fail("after a failed spawn the next verify must re-probe exactly once, made " .. n3)
else
  ok("after a failed spawn the next verify re-probed (" .. n3 .. " round trip)")
end
-- that verify probed, so the spawn did not rest on the record: an early
-- death there is the transport's or the job's, not the binary's
if spawn_exit then spawn_exit(1) end
vim.wait(50)
if J._deploy_record_get("probehost", HOST, CORE) == nil then
  fail("a spawn that followed a probe must not drop the record it just confirmed")
else
  ok("a spawn that followed a probe keeps the record when it dies")
end
-- ssh's own 255 (no master yet, auth refused, our own stop) is not the binary
verify("trusted before 255")
if spawn_exit then spawn_exit(255) end
vim.wait(50)
if J._deploy_record_get("probehost", HOST, CORE) == nil then
  fail("ssh exiting 255 must not drop the deploy record")
else
  ok("ssh exiting 255 keeps the deploy record")
end
-- a backend that answered and later went away (stopped, link cut) says
-- nothing about the binary; clearing then would cost a probe every reconnect
verify("trusted before a late exit")
spawned.heard = true
if spawn_exit then spawn_exit(1) end
vim.wait(50)
if J._deploy_record_get("probehost", HOST, CORE) == nil then
  fail("a backend that answered and then exited must keep the deploy record")
else
  ok("a backend exiting after it answered keeps the record")
end
-- the respawn behind it runs no verify, as from :JupynvimUseJob with the
-- master up or a reopen after the backend exited. It rests on a binary that answered,
-- not on the record, so srun rejecting an expired job there is not the binary's
J.clients.probehost = nil
pcall(J.client_for, "probehost")
if spawn_exit then spawn_exit(1) end
vim.wait(50)
if J._deploy_record_get("probehost", HOST, CORE) == nil then
  fail("a respawn after a trusted backend answered must not drop the record when it dies with 1")
else
  ok("a respawn after a trusted backend answered keeps the record when srun fails")
end
-- a trusted spawn stopped before it answered proved nothing, so the respawn
-- behind it still rests on the record alone and its early death counts
verify("re-probe before a stop")
verify("trusted before a stop")
local stopped_exit = spawn_exit
J.clients.probehost = nil
pcall(J.client_for, "probehost")
if stopped_exit then stopped_exit(255) end
if spawn_exit then spawn_exit(1) end
vim.wait(50)
if J._deploy_record_get("probehost", HOST, CORE) ~= nil then
  fail("a respawn behind a trusted spawn that never answered must drop the record when it dies with 1")
else
  ok("a respawn behind a trusted spawn that never answered still drops the record")
end
-- after a probe found the binary, 127 is a setup_cmd whose command the login
-- shell lacks, like conda activate, not the binary, and every connect probed again
verify("re-probe before a setup_cmd 127")
if spawn_exit then spawn_exit(127) end
vim.wait(50)
if J._deploy_record_get("probehost", HOST, CORE) == nil then
  fail("a spawn that followed a probe must keep the record when it dies with 127")
else
  ok("a spawn that followed a probe keeps the record when it dies with 127")
end
-- and the probe vouches for the marker only while the binary is there
do
  local last = probe_cmds[#probe_cmds] or ""
  if last:match("test %-x") then
    ok("the probe reads the marker only when the binary exists")
  else
    fail("the probe must check the binary exists before trusting its marker: " .. last)
  end
end
-- :JupynvimUseJob stops the old backend and spawns the new one at once; the
-- old one's exit arrives after and took the new one out of routing
do
  J.clients.probehost = nil
  pcall(J.client_for, "probehost")
  local old_exit = spawn_exit
  J.clients.probehost = nil
  local new = J.client_for("probehost")
  if old_exit then old_exit(255) end
  vim.wait(50)
  if J.clients.probehost ~= new then
    fail("an old backend's exit must not unregister the one that replaced it")
  else
    ok("an old backend's exit leaves the one that replaced it in place")
  end
end

-- the real RPC client marks a backend that has spoken at all
do
  local function run(cmd)
    local done = false
    local cl = orig_spawn({ cmd = cmd, on_exit = function() done = true end })
    vim.wait(3000, function() return done end, 20)
    vim.wait(100)
    return cl
  end
  -- one framed msgpack notification, [2, "x", []], then exit 1
  local talker = run({ "sh", "-c", "printf '\\000\\000\\000\\005\\223\\002\\241x\\220'; exit 1" })
  local mute = run({ "sh", "-c", "exit 1" })
  if talker.heard and not mute.heard then
    ok("a backend that sent anything counts as heard, one that sent nothing does not")
  else
    fail(("heard: talker=%s mute=%s"):format(tostring(talker.heard), tostring(mute.heard)))
  end
end

-- ---- 4. a changed binary re-probes and re-uploads ----------------------
uploaded = 0
write_bin("v2")                       -- new artifact => new sha
_G.__shasums = 0
local n4 = verify("changed")
if _G.__shasums ~= 1 then
  fail(("a changed binary must be hashed once per verify, was hashed %d times"):format(_G.__shasums))
else
  ok("the changed binary was hashed once, not once per lookup")
end
if n4 ~= 1 then
  fail("a changed local binary must re-probe exactly once, made " .. n4)
else
  ok("changed binary re-probed (" .. n4 .. " round trip)")
end
if uploaded ~= 1 then
  fail("a changed local binary must be re-uploaded, uploads=" .. uploaded)
else
  ok("changed binary was re-uploaded")
end

-- ---- 4b. the record vouches for one path on one host ------------------
do
  local n = select(2, verify("warm again"))
  if n ~= 0 then fail("setup: expected a warm verify, made " .. n) end
  J.config.remote.probehost.core_path = "~/bin/jupynvim-core"
  local probes = verify("new core_path")
  if probes ~= 1 then
    fail(("a changed core_path must be probed, not trusted to the old record (%d probes)"):format(probes))
  else
    ok("a changed core_path is probed, not taken on the old record")
  end
  J.config.remote.probehost.core_path = CORE
end

-- ---- 4c. :JupynvimDisconnect forgets the record -------------------------
do
  verify("before disconnect")
  pcall(J.disconnect, "probehost")
  if J._deploy_record_get("probehost", HOST, CORE) ~= nil then
    fail("disconnect must drop the deploy record, so a reconnect checks the remote")
  else
    ok("disconnect drops the deploy record")
  end
end

-- ---- 5. a newer-but-older artifact counts as stale ---------------------
-- mtime is not proof of freshness. This is the case that actually bit: the
-- cross-built musl binary had a newer mtime than every source file, so it was
-- treated as current, while the code inside it was two releases behind and the
-- remote kept running it.
do
  local root = vim.fn.tempname()
  vim.fn.mkdir(root .. "/core/target/x86_64-unknown-linux-musl/release", "p")
  vim.fn.mkdir(root .. "/core/src", "p")
  local function put(path, body)
    local f = assert(io.open(path, "w")); f:write(body); f:close()
  end
  put(root .. "/core/src/main.rs", "fn main() {}\n")
  put(root .. "/core/Cargo.toml", '[package]\nname = "jupynvim-core"\nversion = "0.4.5"\n')
  local art = root .. "/core/target/x86_64-unknown-linux-musl/release/jupynvim-core"
  -- built from an OLDER manifest, but written last => newest mtime of the lot
  put(art, "\0\0padding\0jupynvim-core starting (v0.4.3)\0more padding\0")

  local orig_root = J._plugin_root
  ---@diagnostic disable-next-line: duplicate-set-field
  J._plugin_root = function() return root end

  local stale, why = J._linux_core_stale("x86_64-unknown-linux-musl")
  if not stale then
    fail("an artifact built from v0.4.3 against a v0.4.5 manifest must be stale, "
         .. "even with the newest mtime (this is how the remote silently ran old code)")
  else
    ok("version-mismatched artifact is stale (" .. tostring(why) .. ")")
  end

  -- and the matching case must NOT be stale, or every connect would rebuild
  put(art, "\0jupynvim-core starting (v0.4.5)\0")
  local stale2 = J._linux_core_stale("x86_64-unknown-linux-musl")
  if stale2 then
    fail("an artifact matching the manifest version must not be reported stale")
  else
    ok("version-matched artifact is not stale")
  end

  J._plugin_root = orig_root
  vim.fn.delete(root, "rf")
end

-- ---- 6. the version marker is really in a built binary ------------------
-- artifact_version greps for main.rs's startup log line. Rewording that line
-- would switch the staleness check off without a sound, so read a real build.
do
  local bin = J._plugin_root() .. "/core/target/release/jupynvim-core"
  local want
  for line in io.lines(J._plugin_root() .. "/core/Cargo.toml") do
    want = want or line:match('^version%s*=%s*"([^"]+)"')
  end
  if vim.fn.filereadable(bin) == 1 then
    local got = J._artifact_version(bin)
    if got ~= want then
      fail(("a real build must carry its version where artifact_version looks (got %s, want %s)")
        :format(tostring(got), tostring(want)))
    else
      ok("the built binary carries its version where artifact_version looks")
    end
  else
    io.write("  skip version marker: core not built\n")
  end
end

-- ---- restore -----------------------------------------------------------
vim.system = orig_system
vim.fn.system = orig_fn_system
vim.fn.stdpath = orig_stdpath
RPC.spawn = orig_spawn
vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL DEPLOY-PROBE CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nDEPLOY-PROBE: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
