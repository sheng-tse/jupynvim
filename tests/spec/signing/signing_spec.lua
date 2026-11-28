-- Release signatures: the verifier in install.lua, its self-test and the
-- rules for keys/allowed_signers.
--
-- The installer and the remote deploy use a release asset only when its
-- signature (<asset>.sig, made with ssh-keygen -Y sign -n
-- jupynvim-release-<tag>, the whole tag, a pre-release's suffix included)
-- verifies with ssh-keygen -Y verify against a key in the plugin's
-- keys/allowed_signers. Every case here runs the real
-- ssh-keygen with throwaway keys made under this run's temp dir; small
-- stubs stand in only for an ssh-keygen that is missing, too old, lying or
-- hanging. Nothing touches the network: the release the download cases
-- read is a file:// one on disk.
--
-- Timings use the low-load limit when the 1-minute load is at most 8 and
-- five times it otherwise, and print which one applied.

local fails = 0
-- A FAIL line starts on a line of its own, so run_all.sh's spec_out finds it.
local function chk(name, cond, detail)
  if cond then io.write("  ok " .. name .. "\n")
  else io.write("\nFAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
-- A case whose code throws (a function install.lua does not have) is a
-- failure, and the cases after it still run. Each case prints its time.
local function case(name, fn)
  local t0 = vim.uv.hrtime()
  local ok, err = pcall(fn)
  if not ok then chk(name, false, tostring(err)) end
  io.write(("  time %s: %.2f s\n"):format(name:match("^S%d+") or name, (vim.uv.hrtime() - t0) / 1e9))
end

local REPO = vim.fn.getcwd()
local uv = vim.uv
local I = dofile(REPO .. "/lua/jupynvim/backend/install.lua")
local real_system, real_curl = vim.system, I._curl
local PATH0 = vim.env.PATH
local BASE0 = vim.env.JUPYNVIM_RELEASE_BASE
-- Signing here uses the key file it is given, never an agent.
vim.env.SSH_AUTH_SOCK = nil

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
local function run(argv) return real_system(argv, { text = true }):wait(60000) end
local function sh(script, ...) return run({ "/bin/sh", "-c", script, "sh", ... }) end
local function ms_since(t0) return (uv.hrtime() - t0) / 1e6 end
local function loadavg()
  local a, b, c = uv.loadavg()
  return ("%.2f %.2f %.2f"):format(a, b, c)
end
local function limit(ms)
  local l = (uv.loadavg())
  if l <= 8 then return ms, ("low-load limit %g ms"):format(ms) end
  return ms * 5, ("limit %g ms, five times %g ms at load %.2f"):format(ms * 5, ms, l)
end
local function median(t)
  table.sort(t)
  return t[math.floor((#t + 1) / 2)]
end
-- Run fn with PATH set to `path`; PATH comes back whatever fn does.
local function with_path(path, fn)
  vim.env.PATH = path
  local ok, err = pcall(fn)
  vim.env.PATH = PATH0
  if not ok then error(err, 0) end
end
-- Run fn with JUPYNVIM_RELEASE_BASE set to `base`, and the real download.
local function with_base(base, fn)
  vim.env.JUPYNVIM_RELEASE_BASE = base
  local ok, err = pcall(fn)
  vim.env.JUPYNVIM_RELEASE_BASE = BASE0
  I._curl = real_curl
  if not ok then error(err, 0) end
end
-- The number of processes started through vim.system while fn runs.
local function counting(fn)
  local n = 0
  vim.system = function(...)
    n = n + 1
    return real_system(...)
  end
  local ok, err = pcall(fn)
  vim.system = real_system
  if not ok then error(err, 0) end
  return n
end
-- An executable #!/bin/sh script named ssh-keygen in a dir of its own.
local function stub_keygen(name, body)
  local dir = tmp .. "/stub-" .. name
  write_file(dir .. "/ssh-keygen", "#!/bin/sh\n" .. body)
  vim.fn.setfperm(dir .. "/ssh-keygen", "rwxr-xr-x")
  return dir
end
local function starts(s, prefix) return type(s) == "string" and s:sub(1, #prefix) == prefix end
local function has(s, part) return type(s) == "string" and s:find(part, 1, true) ~= nil end
local function show(...)
  local t = { ... }
  for i = 1, select("#", ...) do t[i] = tostring(t[i]) end
  return table.concat(t, " | ")
end

local KEYGEN = vim.fn.exepath("ssh-keygen")
if KEYGEN == "" then
  io.write("\nFAIL ssh-keygen is not on PATH; this spec runs the real one\n")
  vim.cmd("cquit 1")
  do return end
end

-- ── the keys, the plugin dir and the release on disk ────────────────────
local KDIR = tmp .. "/k"
vim.fn.mkdir(KDIR, "p")
local function new_key(name)
  local f = KDIR .. "/" .. name
  local r = run({ KEYGEN, "-q", "-t", "ed25519", "-N", "", "-C", "jnv-test", "-f", f })
  assert(r.code == 0, "ssh-keygen could not make a key: " .. tostring(r.stderr))
  return f, assert((read_file(f .. ".pub") or ""):match("^ssh%-ed25519 (%S+)"))
end
local RELEASE, RELEASE_KEY = new_key("release")
local OTHER, OTHER_KEY = new_key("other")

-- The comment header keys/allowed_signers ships with.
local HEADER = table.concat({
  "# Release signing keys for jupynvim. The installer and the remote deploy",
  "# use a release asset only when its signature (<asset>.sig, made with",
  "# ssh-keygen -Y sign -n jupynvim-release-<tag>) verifies against a key here.",
  "#",
  "# One key per line, in ssh-keygen's allowed signers format:",
  "#   jupynvim-release ssh-ed25519 <base64 key> [comment]",
  "# The key that signs releases goes on a line with no option: some",
  "# ssh-keygen versions (OpenSSH 8.4, for one) skip a line that has one.",
  '# A retired key may stay, with a valid-before="YYYYMMDD" option.',
}, "\n") .. "\n"
-- The number of lines HEADER takes, so a line right after it is line HL + 1.
local HL = select(2, HEADER:gsub("\n", "\n"))
local KEY_LINE = "jupynvim-release ssh-ed25519 " .. RELEASE_KEY

-- A plugin dir of its own whose keys/allowed_signers holds `allowed`
-- (none when nil).
local function plugin(name, allowed)
  local dir = tmp .. "/plugins/" .. name
  vim.fn.mkdir(dir .. "/keys", "p")
  if allowed then write_file(dir .. "/keys/allowed_signers", allowed) end
  return dir
end
local PLUG = plugin("plug", HEADER .. KEY_LINE .. " jnv-test\n")

local TAG, NS = "v9.9.9", "jupynvim-release-v9.9.9"
local REL = tmp .. "/rel"   -- a release on disk: REL/<tag>/<asset>
local function asset_path(name) return REL .. "/" .. TAG .. "/" .. name end
-- Sign `file` with `key` for namespace `ns` into `out` (ssh-keygen signs
-- its stdin to its stdout, so no old .sig can stand in for a new one).
local function sign(file, key, ns, out)
  vim.fn.mkdir(vim.fs.dirname(out), "p")
  local r = sh('exec "$1" -q -Y sign -f "$2" -n "$3" < "$4" > "$5"', KEYGEN, key, ns, file, out)
  assert(r.code == 0 and ((uv.fs_stat(out) or {}).size or 0) > 0, "ssh-keygen could not sign: " .. tostring(r.stderr))
  return out
end

-- The 16 MiB asset and its signature.
local BIG = asset_path("jupynvim-core-test")
vim.fn.mkdir(vim.fs.dirname(BIG), "p")
assert(run({ "dd", "if=/dev/urandom", "of=" .. BIG, "bs=1048576", "count=16" }).code == 0)
assert(uv.fs_stat(BIG).size == 16 * 1048576)
local SIG = sign(BIG, RELEASE, NS, BIG .. ".sig")

-- Small assets for the download cases: signed, unsigned, signed by the
-- other key, signed for another tag, and one whose .sig is over 64 KiB.
local SMALL = asset_path("jupynvim-core-small")
write_file(SMALL, ("small asset\n"):rep(100))
sign(SMALL, RELEASE, NS, SMALL .. ".sig")
write_file(asset_path("jupynvim-core-nosig"), "no signature for this one\n")
write_file(asset_path("jupynvim-core-othersig"), "signed by another key\n")
sign(asset_path("jupynvim-core-othersig"), OTHER, NS, asset_path("jupynvim-core-othersig") .. ".sig")
write_file(asset_path("jupynvim-core-replay"), "signed for another tag\n")
sign(asset_path("jupynvim-core-replay"), RELEASE, "jupynvim-release-v0.0.1", asset_path("jupynvim-core-replay") .. ".sig")
write_file(asset_path("jupynvim-core-bigsig"), "its signature is too large\n")
write_file(asset_path("jupynvim-core-bigsig") .. ".sig", ("x"):rep(70000))

-- Stubs: an ssh-keygen older than OpenSSH 8.1, liars and a slow one.
local OLD = stub_keygen("old", table.concat({
  'echo "ssh-keygen: unknown option -- Y" >&2',
  'echo "usage: ssh-keygen [-q] [-a rounds] [-b bits] [-C comment] [-f output_keyfile]" >&2',
  "exit 1", "" }, "\n"))
local SELFTEST_GOOD = "Good \"jupynvim-selftest\" signature for jupynvim-selftest with ED25519 key SHA256:x"
local function liar(name, otherwise)
  return stub_keygen(name, table.concat({
    'for a in "$@"; do',
    '  if [ "$a" = jupynvim-selftest ]; then echo \'' .. SELFTEST_GOOD .. '\'; exit 0; fi',
    "done",
    otherwise, "" }, "\n"))
end

-- ── S1 the self-test vector ──────────────────────────────────────────────
case("S1 the self-test vector", function()
  local T = I.SIG_SELFTEST
  chk("S1 the self-test is the fixed vector",
      T.message == "jupynvim signature self-test\n" and T.principal == "jupynvim-selftest"
        and T.namespace == "jupynvim-selftest"
        and starts(T.allowed, "jupynvim-selftest ssh-ed25519 AAAAC3NzaC1lZDI1NTE5")
        and type(T.body) == "string" and T.body:match("^[%w%+/]+=*$") ~= nil, vim.inspect(T))
  -- the vector itself, checked with the real ssh-keygen and not install.lua
  local d = tmp .. "/s1"
  write_file(d .. "/m", T.message)
  write_file(d .. "/a", T.allowed .. "\n")
  write_file(d .. "/s", "-----BEGIN SSH SIGNATURE-----\n" .. T.body .. "\n-----END SSH SIGNATURE-----\n")
  local verify = 'exec "$1" -Y verify -f "$2" -I jupynvim-selftest -n jupynvim-selftest -s "$3" < "$4"'
  local r = sh(verify, KEYGEN, d .. "/a", d .. "/s", d .. "/m")
  chk("S1 the vector verifies with the real ssh-keygen",
      r.code == 0 and starts(r.stdout, 'Good "jupynvim-selftest" signature for jupynvim-selftest with '),
      show(r.code, r.stdout, r.stderr))
  write_file(d .. "/m2", T.message:sub(1, 9) .. "S" .. T.message:sub(11))
  r = sh(verify, KEYGEN, d .. "/a", d .. "/s", d .. "/m2")
  chk("S1 and a message with one byte changed does not", r.code ~= 0, show(r.code, r.stdout, r.stderr))

  I._sig_reset()
  local ready, why = I.sig_ready(PLUG)
  chk("S1 sig_ready passes the self-test with the real ssh-keygen",
      ready ~= nil and ready.keygen == KEYGEN and ready.allowed == PLUG .. "/keys/allowed_signers"
        and #ready.lines == 1 and ready.lines[1] == KEY_LINE .. " jnv-test", show(why, vim.inspect(ready)))
  local ok, swhy = I._selftest(KEYGEN)
  chk("S1 the self-test helper passes the vector's message", ok == true, swhy)
  ok, swhy = I._selftest(KEYGEN, T.message:sub(1, 9) .. "S" .. T.message:sub(11))
  chk("S1 the self-test helper fails a message with one byte changed",
      ok == false and starts(swhy, "this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: "),
      show(ok, swhy))
end)

-- ── S2 a good signature, and B1 ──────────────────────────────────────────
case("S2 a good signature", function()
  I._sig_reset()
  local ok, why, kind = I.verify_sig(BIG, SIG, TAG, PLUG)
  chk("S2 a good signature over a 16 MiB file verifies", ok == true and why == nil, show(ok, why, kind))
  local times, all = {}, true
  for i = 1, 5 do
    local t0 = uv.hrtime()
    all = I.verify_sig(BIG, SIG, TAG, PLUG) == true and all
    times[i] = ms_since(t0)
  end
  local med = median(times)
  local lim, which = limit(100)
  io.write(("  B1 verify_sig of 16 MiB: median %.1f ms of 5 (%s), loadavg %s\n"):format(med, which, loadavg()))
  chk("S2 B1 verify_sig of 16 MiB, median of 5 within the budget", all and med <= lim,
      ("%.1f ms, %s"):format(med, which))
end)

-- ── S2b a release-size SHA256SUMS, and B9 ───────────────────────────────
-- What a release signs besides each asset: a SHA256SUMS of every asset it
-- publishes, the four cores and the four libraries, one `<sha256>  <name>`
-- line each. Its signature is checked like an asset's; after a warm-up,
-- the median of ten checks stays within 100 ms ("tens of milliseconds,
-- once per install").
case("S2b a release-size SHA256SUMS", function()
  I._sig_reset()
  local names = {}
  for _, t in ipairs({ "aarch64-apple-darwin", "x86_64-unknown-linux-musl", "x86_64-unknown-linux-gnu",
                       "aarch64-unknown-linux-musl" }) do
    names[#names + 1] = "jupynvim-core-" .. t
  end
  for _, t in ipairs(I._lib_targets_all()) do names[#names + 1] = I._lib_asset(t) end
  local lines = {}
  for i, name in ipairs(names) do lines[i] = vim.fn.sha256(name .. "\n") .. "  " .. name end
  local sums = asset_path("SHA256SUMS")
  write_file(sums, table.concat(lines, "\n") .. "\n")
  sign(sums, RELEASE, NS, sums .. ".sig")
  local shaped = #lines == 8
  for _, l in ipairs(lines) do shaped = shaped and l:find("^%x+  [%w%._%-]+$") ~= nil and #l:match("^%x+") == 64 end
  chk("S2b the SHA256SUMS has 8 lines, each a 64-hex sha256, two spaces and an asset name", shaped,
      table.concat(lines, " / "))
  local ok, why, kind = I.verify_sig(sums, sums .. ".sig", TAG, PLUG)
  chk("S2b its signature verifies (the warm-up)", ok == true and why == nil, show(ok, why, kind))
  local times, all = {}, true
  for i = 1, 10 do
    local t0 = uv.hrtime()
    all = I.verify_sig(sums, sums .. ".sig", TAG, PLUG) == true and all
    times[i] = ms_since(t0)
  end
  local med = median(times)
  local lim, which = limit(100)
  io.write(("  B9 verify_sig of a release SHA256SUMS (%d lines, %d bytes): median %.1f ms of 10 (%s), loadavg %s\n")
    :format(#lines, uv.fs_stat(sums).size, med, which, loadavg()))
  chk("S2b B9 all ten checks verify, median of 10 within the budget", all and med <= lim,
      ("%s, %.1f ms, %s"):format(tostring(all), med, which))
end)

-- ── S3 a tampered file ───────────────────────────────────────────────────
case("S3 a tampered file", function()
  local data = assert(read_file(BIG))
  local pos = 8 * 1048576
  local t = tmp .. "/s3/jupynvim-core-test"
  write_file(t, data:sub(1, pos - 1) .. string.char((data:byte(pos) + 1) % 256) .. data:sub(pos + 1))
  data = nil
  local ok, why, kind = I.verify_sig(t, SIG, TAG, PLUG)
  chk("S3 one changed byte in 16 MiB is refused as bad",
      ok == false and kind == "bad" and starts(why, "bad signature (") and has(why, "incorrect signature"),
      show(ok, why, kind))
end)

-- ── S4 another key ───────────────────────────────────────────────────────
case("S4 another key", function()
  local s = sign(BIG, OTHER, NS, tmp .. "/s4/other.sig")
  local ok, why, kind = I.verify_sig(BIG, s, TAG, PLUG)
  chk("S4 a signature by a key not in allowed_signers is refused as bad",
      ok == false and kind == "bad" and starts(why, "bad signature ("), show(ok, why, kind))
end)

-- ── S5 no signature ──────────────────────────────────────────────────────
case("S5 no signature", function()
  local ok, why, kind = I.verify_sig(BIG, tmp .. "/s5/none.sig", TAG, PLUG)
  chk("S5 a missing .sig is refused as missing", ok == false and why == "no signature" and kind == "missing",
      show(ok, why, kind))
  ok, why, kind = I.verify_sig(tmp .. "/s5/gone", SIG, TAG, PLUG)
  chk("S5 a download that is gone is refused as bad", ok == false and why == "the download is gone" and kind == "bad",
      show(ok, why, kind))
end)

-- ── S6 garbage, empty and oversized signatures ───────────────────────────
case("S6 garbage, empty and oversized signatures", function()
  local d = tmp .. "/s6"
  write_file(d .. "/garbage.sig", "not a signature\n")
  write_file(d .. "/empty.sig", "")
  write_file(d .. "/big.sig", read_file(SIG) .. ("A"):rep(65536))
  for _, c in ipairs({ { "garbage", "a .sig of text" }, { "empty", "an empty .sig" } }) do
    local ok, why, kind = I.verify_sig(BIG, d .. "/" .. c[1] .. ".sig", TAG, PLUG)
    chk("S6 " .. c[2] .. " is refused as bad", ok == false and kind == "bad" and starts(why, "bad signature ("),
        show(ok, why, kind))
  end
  local ok, why, kind
  I.sig_ready(PLUG)
  local n = counting(function() ok, why, kind = I.verify_sig(BIG, d .. "/big.sig", TAG, PLUG) end)
  chk("S6 a .sig over 64 KiB is refused as bad without running ssh-keygen",
      ok == false and kind == "bad" and why == "bad signature (larger than 64 KiB)" and n == 0, show(ok, why, kind, n))
end)

-- ── S7 another tag's signature (replay) ──────────────────────────────────
case("S7 another tag's signature", function()
  local s = sign(BIG, RELEASE, "jupynvim-release-v0.0.1", tmp .. "/s7/replay.sig")
  local ok, why, kind = I.verify_sig(BIG, s, TAG, PLUG)
  chk("S7 a signature for v0.0.1 is refused for v9.9.9", ok == false and kind == "bad" and starts(why, "bad signature (")
      and has(why, "namespace"), show(ok, why, kind))
  chk("S7 while it verifies for its own tag", I.verify_sig(BIG, s, "v0.0.1", PLUG) == true)
  chk("S7 the namespace binds the tag", I.sig_namespace(TAG) == NS and I.SIG_NS_PREFIX == "jupynvim-release-"
      and I.SIG_PRINCIPAL == "jupynvim-release")
end)

-- ── S8 the rules for keys/allowed_signers ────────────────────────────────
case("S8 allowed_signers rules", function()
  local function refused(name, allowed, n)
    local dir = plugin("s8-" .. name, allowed)
    I._sig_reset()
    local ready, why = I.sig_ready(dir)
    local a, awhy = I.allowed_signers(dir)
    chk(("S8 %s: the whole file is refused at line %d"):format(name, n),
        ready == nil and a == nil and starts(why, ("keys/allowed_signers line %d: "):format(n)) and why == awhy,
        show(why, awhy))
  end
  local function fine(name, allowed, nlines, verifies)
    local dir = plugin("s8-" .. name, allowed)
    I._sig_reset()
    local ready, why = I.sig_ready(dir)
    chk(("S8 %s is fine (%d key line%s)"):format(name, nlines, nlines == 1 and "" or "s"),
        ready ~= nil and #ready.lines == nlines and ready.allowed == dir .. "/keys/allowed_signers", show(why))
    if ready then
      local ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, dir)
      chk(("S8 %s: %s"):format(name, verifies and "the release signature verifies" or "the release signature is refused"),
          (ok == true) == verifies and (verifies or kind == "bad"), show(ok, vwhy, kind))
    end
  end
  local K = RELEASE_KEY
  refused("the release key under another principal only", HEADER .. "someone-else ssh-ed25519 " .. K .. "\n", HL + 1)
  refused("a wildcard principal", HEADER .. "jupynvim-* ssh-ed25519 " .. K .. "\n", HL + 1)
  refused("a principal list", HEADER .. "jupynvim-release,someone-else ssh-ed25519 " .. K .. "\n", HL + 1)
  refused("a cert-authority option", HEADER .. "jupynvim-release cert-authority ssh-ed25519 " .. K .. "\n", HL + 1)
  refused("a namespaces option", HEADER .. 'jupynvim-release namespaces="x" ssh-ed25519 ' .. K .. "\n", HL + 1)
  refused("a valid-before that is not a date", HEADER .. 'jupynvim-release valid-before="2099x" ssh-ed25519 ' .. K .. "\n", HL + 1)
  refused("a single quote in a comment", HEADER .. KEY_LINE .. " it's\n", HL + 1)
  refused("a shell substitution in a comment", HEADER .. KEY_LINE .. " $(id)\n", HL + 1)
  refused("a tab", HEADER .. "jupynvim-release\tssh-ed25519 " .. K .. "\n", HL + 1)
  refused("a double space", HEADER .. "jupynvim-release  ssh-ed25519 " .. K .. "\n", HL + 1)
  refused("a trailing space", HEADER .. KEY_LINE .. " \n", HL + 1)
  refused("a carriage return", HEADER .. KEY_LINE .. "\r\n", HL + 1)
  refused("an ssh-rsa key after a good line",
          HEADER .. KEY_LINE .. "\njupynvim-release ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDxW2r\n", HL + 2)
  refused("a key cut short", HEADER .. "jupynvim-release ssh-ed25519 " .. K:sub(1, 60) .. "\n", HL + 1)
  refused("no key after the type", HEADER .. "jupynvim-release ssh-ed25519\n", HL + 1)
  refused("a bad line after comments and blank lines",
          HEADER .. "\n   # indented note\n" .. KEY_LINE .. "\n\nsomeone-else ssh-ed25519 " .. K .. "\n", HL + 5)

  fine("comments, blank lines and a comment of words",
       HEADER .. "\n  # indented note\n\n" .. KEY_LINE .. " release@2026 key-1:a.b_c\n\n", 1, true)
  fine('valid-before="20991231"', HEADER .. 'jupynvim-release valid-before="20991231" ssh-ed25519 ' .. K .. "\n", 1, true)
  fine("valid-after and valid-before",
       HEADER .. 'jupynvim-release valid-after="20000101",valid-before="20991231" ssh-ed25519 ' .. K .. "\n", 1, true)
  fine("a retired key before the current one",
       HEADER .. 'jupynvim-release valid-before="20000101" ssh-ed25519 ' .. OTHER_KEY .. "\n" .. KEY_LINE .. "\n", 2, true)
  fine("the release key retired in 2000", HEADER .. 'jupynvim-release valid-before="20000101" ssh-ed25519 ' .. K .. "\n",
       1, false)

  for _, body in ipairs({ HEADER, HEADER .. "\n\n# more\n", "" }) do
    local dir = plugin("s8-nokey-" .. #body, body)
    I._sig_reset()
    local ready, why = I.sig_ready(dir)
    chk("S8 zero key lines (" .. #body .. " bytes): lists no release key",
        ready == nil and why == "keys/allowed_signers lists no release key", show(why))
  end
  local nofile = plugin("s8-nofile", nil)
  I._sig_reset()
  local ready, why = I.sig_ready(nofile)
  chk("S8 no file: the plugin has no keys/allowed_signers",
      ready == nil and why == "the plugin has no keys/allowed_signers", show(why))
  local ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, nofile)
  chk("S8 and verify_sig says it cannot be checked here",
      ok == false and kind == "unchecked" and vwhy == "cannot be checked here, the plugin has no keys/allowed_signers",
      show(ok, vwhy, kind))

  local a = I.allowed_signers(PLUG)
  chk("S8 allowed_signers gives the absolute path and the key lines",
      a ~= nil and a.path == PLUG .. "/keys/allowed_signers" and a.path:sub(1, 1) == "/"
        and #a.lines == 1 and a.lines[1] == KEY_LINE .. " jnv-test", vim.inspect(a))
  chk("S8 _signer_line_ok takes a plain key line", I._signer_line_ok(KEY_LINE) == true)
  local bad_ok, bad_why = I._signer_line_ok("jupynvim-release ssh-ed25519 " .. K .. " it's")
  chk("S8 _signer_line_ok refuses with a reason", bad_ok == false and type(bad_why) == "string" and bad_why ~= "",
      show(bad_ok, bad_why))
end)

-- ── S9 no ssh-keygen ─────────────────────────────────────────────────────
case("S9 no ssh-keygen", function()
  local nokg = tmp .. "/nokg"
  vim.fn.mkdir(nokg, "p")
  uv.fs_symlink("/bin/sh", nokg .. "/sh")
  local ready, why, ok, vwhy, kind
  with_path(nokg, function()
    I._sig_reset()
    ready, why = I.sig_ready(PLUG)
    ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, PLUG)
  end)
  chk("S9 sig_ready says ssh-keygen is not found",
      ready == nil and why == "ssh-keygen not found; it comes with OpenSSH 8.1 or newer", show(why))
  chk("S9 verify_sig says it cannot be checked here",
      ok == false and kind == "unchecked" and starts(vwhy, "cannot be checked here, ssh-keygen not found"),
      show(ok, vwhy, kind))
end)

-- ── S10 an ssh-keygen older than OpenSSH 8.1 ─────────────────────────────
case("S10 an old ssh-keygen", function()
  local ready, why, ok, vwhy, kind
  with_path(OLD .. ":" .. PATH0, function()
    I._sig_reset()
    ready, why = I.sig_ready(PLUG)
    ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, PLUG)
  end)
  chk("S10 sig_ready refuses it and says what it said",
      ready == nil and has(why, "OpenSSH 8.1 or newer is needed") and has(why, "unknown option -- Y")
        and starts(why, "this ssh-keygen cannot check signatures; "), show(why))
  chk("S10 verify_sig says it cannot be checked here",
      ok == false and kind == "unchecked" and starts(vwhy, "cannot be checked here, this ssh-keygen cannot check"),
      show(ok, vwhy, kind))
end)

-- ── S11 an ssh-keygen that exits 0 without verifying ─────────────────────
case("S11 liars", function()
  local silent = stub_keygen("silent", "exit 0\n")
  local ready, why
  with_path(silent .. ":" .. PATH0, function()
    I._sig_reset()
    ready, why = I.sig_ready(PLUG)
  end)
  chk("S11 one that exits 0 and says nothing fails the self-test",
      ready == nil and starts(why, "this ssh-keygen cannot check signatures; "), show(why))
  local liars = {
    { "says nothing for the release", liar("liar-silent", "exit 0") },
    { "says Good for another tag", liar("liar-tag",
        "echo 'Good \"jupynvim-release-v0.0.1\" signature for jupynvim-release with ED25519 key SHA256:x'; exit 0") },
    { "says Good for another principal", liar("liar-principal",
        "echo 'Good \"jupynvim-release-v9.9.9\" signature for someone-else with ED25519 key SHA256:x'; exit 0") },
    { "says Good on stderr", liar("liar-stderr",
        "echo 'Good \"jupynvim-release-v9.9.9\" signature for jupynvim-release with ED25519 key SHA256:x' >&2; exit 0") },
    { "says Good and exits 1", liar("liar-exit",
        "echo 'Good \"jupynvim-release-v9.9.9\" signature for jupynvim-release with ED25519 key SHA256:x'; exit 1") },
  }
  for _, l in ipairs(liars) do
    local r, rwhy, ok, vwhy, kind
    with_path(l[2] .. ":" .. PATH0, function()
      I._sig_reset()
      r, rwhy = I.sig_ready(PLUG)
      ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, PLUG)
    end)
    chk("S11 one that passes the self-test but " .. l[1] .. " is refused as bad",
        r ~= nil and ok == false and kind == "bad" and starts(vwhy, "bad signature ("), show(rwhy, ok, vwhy, kind))
  end
end)

-- ── S12 caching, and B2 ──────────────────────────────────────────────────
case("S12 caching", function()
  local dir = plugin("s12", HEADER .. KEY_LINE .. "\n")
  local allowed = dir .. "/keys/allowed_signers"
  -- B2's first call is the median of 5 cold ones (each after the cache is
  -- forgotten, each running the self-test once), as B1 and B9 take theirs:
  -- one process start that a busy machine stalls is not the cost.
  local ready
  local firsts, procs, each = {}, {}, true
  for i = 1, 5 do
    I._sig_reset()
    procs[i] = counting(function()
      local t0 = uv.hrtime()
      ready = I.sig_ready(dir)
      firsts[i] = ms_since(t0)
    end)
    each = each and ready ~= nil and procs[i] == 1
  end
  local shown = {}
  for i, t in ipairs(firsts) do shown[i] = ("%.2f"):format(t) end
  local first = median(vim.list_slice(firsts))
  local lim, which = limit(50)
  io.write(("  B2 sig_ready first call: median %.2f ms of 5 cold calls (%s ms), processes %s (%s), loadavg %s\n")
    :format(first, table.concat(shown, " "), table.concat(procs, " "), which, loadavg()))
  chk("S12 B2 each cold sig_ready is ready and runs the self-test once", each,
      show(table.concat(procs, " "), ready ~= nil))
  chk("S12 B2 the first sig_ready, the median of 5 cold calls, is within the budget",
      first <= lim, show(("%.2f ms"):format(first), table.concat(shown, " "), which))
  local times = {}
  local n = counting(function()
    for i = 1, 51 do
      local t0 = uv.hrtime()
      ready = I.sig_ready(dir)
      times[i] = ms_since(t0)
    end
  end)
  local med = median(times)
  local clim, cwhich = limit(0.1)
  io.write(("  B2 sig_ready cached: median %.4f ms of 51, %d processes (%s), loadavg %s\n"):format(med, n, cwhich, loadavg()))
  chk("S12 B2 a cached sig_ready starts no process and takes under the budget",
      ready ~= nil and n == 0 and med < clim, show(n, ("%.4f ms"):format(med), cwhich))
  n = counting(function() I.verify_sig(BIG, SIG, TAG, dir) end)
  chk("S12 verify_sig with readiness cached starts one process (the verify)", n == 1, n)

  local st = uv.fs_stat(allowed)
  uv.fs_utime(allowed, st.atime.sec, st.mtime.sec + 7)
  n = counting(function() ready = I.sig_ready(dir) end)
  chk("S12 a new mtime of allowed_signers runs the self-test again", ready ~= nil and n == 1, n)
  n = counting(function() ready = I.sig_ready(dir) end)
  chk("S12 and is cached again after", ready ~= nil and n == 0, n)
  I._sig_reset()
  n = counting(function() ready = I.sig_ready(dir) end)
  chk("S12 _sig_reset runs the self-test again", ready ~= nil and n == 1, n)

  local w1, w2
  with_path(OLD .. ":" .. PATH0, function()
    local n1 = counting(function() w1 = select(2, I.sig_ready(dir)) end)
    local n2 = counting(function() w2 = select(2, I.sig_ready(dir)) end)
    chk("S12 another ssh-keygen on PATH runs its own self-test, and its failure is cached",
        n1 == 1 and n2 == 0 and w1 ~= nil and w1 == w2, show(n1, n2, w1, w2))
  end)
  n = counting(function() ready = I.sig_ready(dir) end)
  chk("S12 the real one is still cached", ready ~= nil and n == 0, n)

  -- OpenSSH upgraded in place while Neovim runs: the same path now holds
  -- another ssh-keygen (another size and mtime), whose answer is its own
  local inplace = stub_keygen("s12-inplace", "echo 'ssh-keygen: unknown option -- Y' >&2\nexit 1\n")
  local w3
  with_path(inplace .. ":" .. PATH0, function()
    local n1 = counting(function() w3 = select(2, I.sig_ready(dir)) end)
    chk("S12 an old ssh-keygen at a path fails its self-test", n1 == 1 and w3 ~= nil, show(n1, w3))
    write_file(inplace .. "/ssh-keygen", ("#!/bin/sh\n# OpenSSH, upgraded in place\nexec '%s' \"$@\"\n"):format(KEYGEN))
    vim.fn.setfperm(inplace .. "/ssh-keygen", "rwxr-xr-x")
    local kst = uv.fs_stat(inplace .. "/ssh-keygen")
    uv.fs_utime(inplace .. "/ssh-keygen", kst.atime.sec, kst.mtime.sec + 11)
    local ready2
    local n2 = counting(function() ready2 = I.sig_ready(dir) end)
    chk("S12 the newer ssh-keygen put at that path runs its own self-test, and passes", n2 == 1 and ready2 ~= nil,
        show(n2, ready2 and "ready" or "refused"))
  end)
end)

-- ── S13 an ssh-keygen that gives no answer ───────────────────────────────
case("S13 timeout", function()
  local slow = stub_keygen("slow", table.concat({
    'for a in "$@"; do',
    '  if [ "$a" = jupynvim-selftest ]; then exec "' .. KEYGEN .. '" "$@"; fi',
    "done",
    "exec /bin/sleep 5", "" }, "\n"))
  local saved = I.SIG_TIMEOUT_MS
  local ready, why, ok, vwhy, kind, el
  with_path(slow .. ":" .. PATH0, function()
    I._sig_reset()
    ready, why = I.sig_ready(PLUG)
    I.SIG_TIMEOUT_MS = 300
    local t0 = uv.hrtime()
    local okc, err = pcall(function() ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, PLUG) end)
    el = ms_since(t0)
    I.SIG_TIMEOUT_MS = saved
    if not okc then error(err, 0) end
  end)
  chk("S13 the slow stub passes the self-test", ready ~= nil, show(why))
  chk("S13 no answer within SIG_TIMEOUT_MS is unchecked and names the timeout, within 2 s",
      ok == false and kind == "unchecked" and starts(vwhy, "cannot be checked here, ") and has(vwhy, "no answer")
        and has(vwhy, "300 ms") and el < 2000, show(ok, vwhy, kind, ("%.0f ms"):format(el)))
  chk("S13 the timeout is back at 30 s", I.SIG_TIMEOUT_MS == 30000 and I.SIG_MAX_BYTES == 65536, I.SIG_TIMEOUT_MS)
end)

-- ── S13b a self-test with no answer is not remembered ───────────────────
-- An ssh-keygen that hangs for a moment (a loaded machine, a slow disk)
-- says nothing about its version: the self-test gives up after
-- SIG_TIMEOUT_MS and says so, and the next call runs it again instead of
-- refusing every prebuilt until Neovim restarts.
case("S13b a self-test with no answer is not remembered", function()
  local dir = tmp .. "/slowkg"
  local flag = dir .. "/flag"
  write_file(dir .. "/ssh-keygen", table.concat({
    "#!/bin/sh",
    'if [ -e "' .. flag .. '" ]; then exec sleep 5; fi',
    'exec "' .. KEYGEN .. '" "$@"', "" }, "\n"))
  vim.fn.setfperm(dir .. "/ssh-keygen", "rwxr-xr-x")
  write_file(flag, "")
  local saved = I.SIG_TIMEOUT_MS
  local r1, w1, r2, w2, el
  with_path(dir .. ":" .. PATH0, function()
    I.SIG_TIMEOUT_MS = 300
    local okc, err = pcall(function()
      I._sig_reset()
      local t0 = uv.hrtime()
      r1, w1 = I.sig_ready(PLUG)
      el = ms_since(t0)
      os.remove(flag)
      -- 300 ms is for the call above, which waits for no answer: a real
      -- answer can take longer on a loaded machine
      I.SIG_TIMEOUT_MS = saved
      r2, w2 = I.sig_ready(PLUG)
    end)
    I.SIG_TIMEOUT_MS = saved
    if not okc then error(err, 0) end
  end)
  I._sig_reset()
  chk("S13b a self-test with no answer within SIG_TIMEOUT_MS says exactly that, within 2 s",
      r1 == nil and w1 == "ssh-keygen gave no answer within 300 ms" and el < 2000,
      show(r1, w1, ("%.0f ms"):format(el or -1)))
  chk("S13b and does not blame the OpenSSH version", type(w1) == "string" and not has(w1, "OpenSSH"), show(w1))
  chk("S13b and is not remembered: the same ssh-keygen and file are ready on the next call",
      r2 ~= nil and r2.keygen == dir .. "/ssh-keygen", show(r2 and r2.keygen, w2))
  chk("S13b the timeout is back at 30 s", I.SIG_TIMEOUT_MS == 30000, I.SIG_TIMEOUT_MS)
end)

-- ── S13d a Ctrl-C while ssh-keygen runs ─────────────────────────────────
-- vim.system's wait kills the process on a Ctrl-C just as it does at the
-- limit, so only the time it took tells them apart. Here the wait returns
-- as a Ctrl-C makes it, at once, and the process is really killed.
case("S13d a Ctrl-C while ssh-keygen runs is not a timeout", function()
  local slow = stub_keygen("slow-ctrl-c", table.concat({
    'for a in "$@"; do',
    '  if [ "$a" = jupynvim-selftest ]; then exec "' .. KEYGEN .. '" "$@"; fi',
    "done",
    "exec /bin/sleep 5", "" }, "\n"))
  local real_wait = vim.wait
  local function ctrl_c_once()
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.wait = function()
      vim.wait = real_wait
      return false, -2
    end
  end
  local ready, why, ok, vwhy, kind, r1, w1, r2, w2
  with_path(slow .. ":" .. PATH0, function()
    I._sig_reset()
    ready, why = I.sig_ready(PLUG)
    ctrl_c_once()
    local okc, err = pcall(function() ok, vwhy, kind = I.verify_sig(BIG, SIG, TAG, PLUG) end)
    vim.wait = real_wait
    if not okc then error(err, 0) end
    I._sig_reset()
    ctrl_c_once()
    okc, err = pcall(function() r1, w1 = I.sig_ready(PLUG) end)
    vim.wait = real_wait
    if not okc then error(err, 0) end
    r2, w2 = I.sig_ready(PLUG)
  end)
  I._sig_reset()
  chk("S13d the slow stub passes the self-test", ready ~= nil, show(why))
  chk("S13d the check says it was interrupted, not that no answer came, and stays unchecked",
      ok == false and kind == "unchecked" and vwhy == "cannot be checked here, ssh-keygen was interrupted",
      show(ok, vwhy, kind))
  chk("S13d a self-test says the same and does not blame the OpenSSH version",
      r1 == nil and w1 == "ssh-keygen was interrupted", show(r1, w1))
  chk("S13d and is not remembered: the next call runs it again", r2 ~= nil, show(r2, w2))
end)

-- ── S13c a self-test whose temp files cannot be written ────────────────
-- A full disk or an unwritable temp dir stops the self-test before
-- ssh-keygen runs: that is this machine's disk, not ssh-keygen, so every
-- step that asks for it says kind local with the self-test's own reason,
-- nothing is downloaded, and nothing is remembered. Here vim.fn.tempname
-- gives a path under a regular file, so the self-test's dir cannot be made.
case("S13c a self-test whose temp files cannot be written is kind local", function()
  local file = tmp .. "/s13c-file"
  write_file(file, "a file where the self-test's dir would go\n")
  local real_tempname = vim.fn.tempname
  local n, last = 0, nil
  local cache = tmp .. "/s13c-cache/release"
  local dest = cache .. "/" .. TAG .. "/jupynvim-core-small"
  local vd = tmp .. "/s13c-vd"
  write_file(vd .. "/jupynvim-core-small", read_file(SMALL))
  local st, sr, sv, sd, sf = {}, {}, {}, {}, {}
  local n_curl, vd_curl = 0, 0
  I._sig_reset()
  local okc, err = pcall(function()
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.tempname = function()
      n = n + 1
      last = file .. "/x" .. n
      return last
    end
    st = { I._selftest(KEYGEN) }
    st.dir = last
    sr = { I.sig_ready(PLUG) }
    sr.dir = last
    sv = { I.verify_sig(BIG, SIG, TAG, PLUG) }
    sv.dir = last
    with_base("file://" .. REL, function()
      I._curl = function(args)
        n_curl = n_curl + 1
        return real_curl(args)
      end
      sd = { I._verify_download(vd .. "/jupynvim-core-small", TAG, "jupynvim-core-small", PLUG) }
      sd.dir = last
      vd_curl, n_curl = n_curl, 0
      sf = { I.fetch_signed(TAG, "jupynvim-core-small", dest, PLUG) }
      sf.dir = last
    end)
  end)
  vim.fn.tempname = real_tempname
  I._curl = real_curl
  if not okc then error(err, 0) end
  local pre = "the signature self-test could not write its files in " .. file .. "/"
  local function why_of(dir) return "the signature self-test could not write its files in " .. tostring(dir) end
  chk("S13c _selftest: false, the reason naming its dir, could not run, kind local",
      st[1] == false and starts(st[2], pre) and st[2] == why_of(st.dir) and st[3] == true and st[4] == "local",
      show(st[1], st[2], st[3], st[4]))
  chk("S13c sig_ready: nil, that reason, kind local",
      sr[1] == nil and sr[2] == why_of(sr.dir) and sr[3] == "local", show(sr[1], sr[2], sr[3]))
  chk("S13c verify_sig: false, that reason, kind local",
      sv[1] == false and sv[2] == why_of(sv.dir) and sv[3] == "local", show(sv[1], sv[2], sv[3]))
  chk("S13c _verify_download: false, that reason, kind local, its .sig gone",
      sd[1] == false and sd[2] == why_of(sd.dir) and sd[3] == "local" and vd_curl == 1
        and not exists(vd .. "/jupynvim-core-small.sig"), show(sd[1], sd[2], sd[3], vd_curl))
  chk("S13c fetch_signed: false, that reason, kind local, no download",
      sf[1] == false and sf[2] == why_of(sf.dir) and sf[3] == "local" and n_curl == 0,
      show(sf[1], sf[2], sf[3], n_curl))
  chk("S13c and nothing was cached for the release", not exists(cache), cache)
  chk("S13c every reason named its own dir under the file", n == 5 and sf.dir == file .. "/x5", show(n, sf.dir))
  local ready
  local np = counting(function() ready = I.sig_ready(PLUG) end)
  chk("S13c with the temp dir writable again sig_ready is ready: nothing was remembered",
      ready ~= nil and ready.keygen == KEYGEN and np == 1, show(ready and ready.keygen, np))
end)

-- ── S13d a self-test whose files fail only when they are closed ─────────
-- On a full tmpfs (the temp dir on Debian 13, Fedora and Arch) the dir and the
-- empty files are made and the buffered write returns: the bytes fail at
-- the flush inside close, with ENOSPC, and the files stay empty. Here
-- io.open gives the self-test's files a handle that does just that (the
-- real file is made and stays empty; its close says "No space left on
-- device", errno 28). That is this machine's disk too: kind local, no
-- ssh-keygen run on empty files, its dir gone, nothing remembered.
case("S13d a self-test whose files fail when closed is kind local", function()
  local root = tmp .. "/s13d"
  vim.fn.mkdir(root, "p")
  local real_tempname, real_open = vim.fn.tempname, io.open
  local n, last, opened, sizes = 0, nil, 0, {}
  local st, sr, sv = {}, {}, {}
  local np
  I._sig_reset()
  local okc, err = pcall(function()
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.tempname = function()
      n = n + 1
      last = root .. "/x" .. n
      return last
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    io.open = function(path, mode)
      if type(path) ~= "string" or path:sub(1, #root + 1) ~= root .. "/" then return real_open(path, mode) end
      local f, e1, e2 = real_open(path, mode)
      if not f then return f, e1, e2 end
      opened = opened + 1
      local h = {}
      function h.write(self) return self end
      function h.close()
        f:close()
        sizes[#sizes + 1] = (uv.fs_stat(path) or { size = -1 }).size
        return nil, path .. ": No space left on device", 28
      end
      return h
    end
    np = counting(function()
      st = { I._selftest(KEYGEN) }
      st.dir = last
      sr = { I.sig_ready(PLUG) }
      sr.dir = last
      sv = { I.verify_sig(BIG, SIG, TAG, PLUG) }
      sv.dir = last
    end)
  end)
  io.open = real_open
  vim.fn.tempname = real_tempname
  if not okc then error(err, 0) end
  local function why_of(dir) return "the signature self-test could not write its files in " .. tostring(dir) end
  chk("S13d the files were made and stayed empty, as on a full tmpfs",
      opened >= 3 and #sizes == opened and math.max(unpack(sizes)) == 0, show(opened, vim.inspect(sizes)))
  chk("S13d _selftest: false, the reason naming its dir, could not run, kind local",
      st[1] == false and st[2] == why_of(st.dir) and st[3] == true and st[4] == "local",
      show(st[1], st[2], st[3], st[4]))
  chk("S13d sig_ready: nil, that reason, kind local",
      sr[1] == nil and sr[2] == why_of(sr.dir) and sr[3] == "local", show(sr[1], sr[2], sr[3]))
  chk("S13d verify_sig: false, that reason, kind local",
      sv[1] == false and sv[2] == why_of(sv.dir) and sv[3] == "local", show(sv[1], sv[2], sv[3]))
  chk("S13d no ssh-keygen ran on the empty files", np == 0, np)
  chk("S13d the self-test's dirs are gone", n == 3 and not exists(st.dir) and not exists(sv.dir), show(n))
  local ready
  local np2 = counting(function() ready = I.sig_ready(PLUG) end)
  chk("S13d with the disk free again sig_ready is ready: nothing was remembered",
      ready ~= nil and ready.keygen == KEYGEN and np2 == 1, show(ready and ready.keygen, np2))
  -- a wrong verdict remembered here must fail only this case
  I._sig_reset()
end)

-- ── S14 sig_body and armor ───────────────────────────────────────────────
case("S14 sig_body and armor", function()
  local d = tmp .. "/s14"
  local body, why = I.sig_body(SIG)
  local lines = vim.split(vim.trim(read_file(SIG)), "\n", { plain = true })
  chk("S14 sig_body of a real .sig is its base64 on one line",
      type(body) == "string" and not body:find("\n") and body:match("^[%w%+/]+=*$") ~= nil and #lines > 3
        and body == table.concat(lines, "", 2, #lines - 1), show(why, #lines))
  chk("S14 armor wraps a body", I.armor("QUJD") == "-----BEGIN SSH SIGNATURE-----\nQUJD\n-----END SSH SIGNATURE-----\n")
  write_file(d .. "/one-line.sig", I.armor(body))
  local ok, vwhy, kind = I.verify_sig(BIG, d .. "/one-line.sig", TAG, PLUG)
  chk("S14 the body armored again on one line verifies", ok == true, show(ok, vwhy, kind))
  chk("S14 and gives the same body", I.sig_body(d .. "/one-line.sig") == body)
  local bad = {
    { "no header", body .. "\n-----END SSH SIGNATURE-----\n" },
    { "no footer", "-----BEGIN SSH SIGNATURE-----\n" .. body .. "\n" },
    { "text before the header", "x\n" .. I.armor(body) },
    { "text after the footer", I.armor(body) .. "more\n" },
    { "a carriage return", (I.armor(body):gsub("\n", "\r\n")) },
    { "a body that is not base64", I.armor("abc$def") },
    { "an empty body", "-----BEGIN SSH SIGNATURE-----\n-----END SSH SIGNATURE-----\n" },
    { "over 64 KiB", I.armor(("A"):rep(65536)) },
  }
  for i, b in ipairs(bad) do
    write_file(d .. "/bad" .. i .. ".sig", b[2])
    local got, gwhy = I.sig_body(d .. "/bad" .. i .. ".sig")
    chk("S14 sig_body refuses " .. b[1], got == nil and type(gwhy) == "string" and gwhy ~= "", show(got and #got, gwhy))
  end
  local got, gwhy = I.sig_body(d .. "/none.sig")
  chk("S14 sig_body of no file is nil", got == nil and type(gwhy) == "string", show(gwhy))
end)

-- ── S14b a carriage return inside the body ──────────────────────────────
-- The armor lines intact and "\r\n" only between the body lines: the body
-- check itself must refuse it (the remote deploy passes the body to a
-- remote shell as one word).
case("S14b a carriage return inside the body", function()
  local lines = vim.split(vim.trim(read_file(SIG)), "\n", { plain = true })
  chk("S14b the real .sig has at least two body lines", #lines >= 4, #lines)
  local text = lines[1] .. "\n" .. table.concat(lines, "\r\n", 2, #lines - 1) .. "\n" .. lines[#lines] .. "\n"
  local p = tmp .. "/s14b/crlf-body.sig"
  write_file(p, text)
  local got, why = I.sig_body(p)
  chk("S14b sig_body refuses it: the signature's body is not base64",
      got == nil and why == "the signature's body is not base64", show(got and #got, why))
end)

-- ── S15 the shipped keys/allowed_signers ─────────────────────────────────
case("S15 the shipped keys/allowed_signers", function()
  local text = read_file(REPO .. "/keys/allowed_signers")
  chk("S15 the plugin ships keys/allowed_signers", text ~= nil)
  chk("S15 it starts with its comment header", starts(text, HEADER), text)
  local n, bad, keys = 0, nil, 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if not line:find("^[ \t]*$") and not line:find("^[ \t]*#") then
      keys = keys + 1
      local ok, why = I._signer_line_ok(line)
      if not ok then bad = ("line %d: %s"):format(n, tostring(why)) end
    end
  end
  chk(("S15 every key line in it passes the rules (%d key line%s)"):format(keys, keys == 1 and "" or "s"), bad == nil, bad)
  local a, why = I.allowed_signers(REPO)
  chk("S15 allowed_signers reads it (no key line yet is allowed here; the release job refuses that)",
      (a ~= nil and #a.lines == keys) or (keys == 0 and why == "keys/allowed_signers lists no release key"), show(why))
end)

-- ── S16 the signature download and _verify_download ──────────────────────
case("S16 _fetch_sig and _verify_download", function()
  local d = tmp .. "/s16"
  vim.fn.mkdir(d, "p")
  with_base("file://" .. REL, function()
    local argv
    I._curl = function(args) argv = args; return real_curl(args) end
    local ok, why, absent = I._fetch_sig(TAG, "jupynvim-core-small", d .. "/a.sig")
    I._curl = real_curl
    chk("S16 _fetch_sig downloads <base>/<tag>/<asset>.sig",
        ok == true and read_file(d .. "/a.sig") == read_file(SMALL .. ".sig"), show(ok, why, absent))
    local s = table.concat(argv or {}, " ")
    chk("S16 with the installer's protocols, 64 KiB and 30 s at most",
        argv and argv[1] == "curl" and argv[#argv] == "file://" .. REL .. "/" .. TAG .. "/jupynvim-core-small.sig"
          and has(s, "--proto =https,file --proto-redir =https") and has(s, "--max-filesize 65536")
          and has(s, "--max-time 30 ") and has(s, "--connect-timeout 10") and has(s, "-o " .. d .. "/a.sig"), s)
    ok, why, absent = I._fetch_sig(TAG, "jupynvim-core-nosig", d .. "/b.sig")
    chk("S16 a .sig the release does not publish is absent", ok == false and absent == true and not exists(d .. "/b.sig"),
        show(ok, why, absent))
    ok, why, absent = I._fetch_sig(TAG, "jupynvim-core-bigsig", d .. "/c.sig")
    chk("S16 a .sig over 64 KiB is not downloaded and leaves nothing",
        ok == false and absent == false and has(why, "(63)") and not exists(d .. "/c.sig"), show(ok, why, absent))

    local function copy(name)
      local p = d .. "/" .. name
      write_file(p, assert(read_file(asset_path(name))))
      return p
    end
    local small = copy("jupynvim-core-small")
    local kind
    ok, why, kind = I._verify_download(small, TAG, "jupynvim-core-small", PLUG)
    chk("S16 _verify_download verifies a signed download and drops its .sig",
        ok == true and not exists(small .. ".sig"), show(ok, why, kind))
    ok, why, kind = I._verify_download(small, TAG, "jupynvim-core-small", PLUG, true)
    chk("S16 and keeps the .sig when asked", ok == true and read_file(small .. ".sig") == read_file(SMALL .. ".sig"),
        show(ok, why, kind))

    local p = copy("jupynvim-core-nosig")
    ok, why, kind = I._verify_download(p, TAG, "jupynvim-core-nosig", PLUG)
    chk("S16 no signature published: missing",
        ok == false and kind == "missing" and why == "signature: v9.9.9 publishes no signature for jupynvim-core-nosig"
          and not exists(p .. ".sig"), show(ok, why, kind))
    for _, name in ipairs({ "jupynvim-core-othersig", "jupynvim-core-replay" }) do
      p = copy(name)
      ok, why, kind = I._verify_download(p, TAG, name, PLUG)
      chk("S16 " .. name .. ": bad", ok == false and kind == "bad"
          and starts(why, "signature: " .. name .. " from v9.9.9 failed its signature check (")
          and not exists(p .. ".sig"), show(ok, why, kind))
    end
    p = d .. "/tampered"
    write_file(p, read_file(SMALL) .. "x")
    ok, why, kind = I._verify_download(p, TAG, "jupynvim-core-small", PLUG)
    chk("S16 bytes other than the signed ones: bad", ok == false and kind == "bad"
        and starts(why, "signature: jupynvim-core-small from v9.9.9 failed its signature check ("),
        show(ok, why, kind))
    chk("S16 and it says so once: what ssh-keygen said, in one pair of brackets",
        ok == false and not why:find("bad signature", 1, true) and not why:find("))", 1, true), show(ok, why, kind))
    ok, why, kind = I._verify_download(small, TAG, "jupynvim-core-bigsig", PLUG)
    chk("S16 a .sig over 64 KiB: network, nothing left",
        ok == false and kind == "network" and starts(why, "signature: jupynvim-core-bigsig.sig from " .. TAG .. " could not be downloaded (curl: (63)")
          and not exists(small .. ".sig"), show(ok, why, kind))
    I._curl = function(args)
      if args[#args]:find("%.sig$") then return "curl: (6) Could not resolve host: mirror.example", false end
      return real_curl(args)
    end
    os.remove(small .. ".sig")
    ok, why, kind = I._verify_download(small, TAG, "jupynvim-core-small", PLUG)
    I._curl = real_curl
    chk("S16 a .sig that cannot be downloaded: network", ok == false and kind == "network"
        and why == "signature: jupynvim-core-small.sig from " .. TAG .. " could not be downloaded (curl: (6) Could not resolve host: mirror.example)",
        show(ok, why, kind))
    -- a curl that printed nothing (a wrapper whose interpreter is missing)
    -- still leaves a reason
    I._curl = function() return "", false, 127, true end
    local d2 = tmp .. "/s16-noreason/" .. TAG
    vim.fn.mkdir(d2, "p")
    ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", d2 .. "/jupynvim-core-small", PLUG)
    I._curl = real_curl
    chk("S16 a download whose curl printed nothing: its exit is the reason", ok == false and kind == "network"
        and why == "jupynvim-core-small could not be downloaded (curl exit 127)", show(ok, why, kind))
    with_path(OLD .. ":" .. PATH0, function()
      I._sig_reset()
      ok, why, kind = I._verify_download(small, TAG, "jupynvim-core-small", PLUG)
    end)
    chk("S16 an ssh-keygen that cannot check: unchecked", ok == false and kind == "unchecked"
        and starts(why, "signature: cannot be checked here, this ssh-keygen cannot check signatures; "),
        show(ok, why, kind))
  end)
end)

-- ── S17 fetch_signed, the remote deploy's download ───────────────────────
case("S17 fetch_signed", function()
  local cache = tmp .. "/cache/jupynvim/release"
  write_file(cache .. "/v0.0.1/jupynvim-core-small", "an older tag's download\n")
  write_file(cache .. "/v0.0.1/jupynvim-core-small.sig", "its signature\n")
  -- unused for two days, so a new download prunes it (S20: a younger one stays)
  uv.fs_utime(cache .. "/v0.0.1", os.time() - 2 * 86400, os.time() - 2 * 86400)
  write_file(cache .. "/notes", "a file, not a tag\n")
  local tagdir = cache .. "/" .. TAG
  local function left()
    local names = {}
    for name in vim.fs.dir(tagdir) do names[#names + 1] = name end
    table.sort(names)
    return table.concat(names, ",")
  end
  local n_curl = 0
  local function count_curl(fail_asset)
    I._curl = function(args)
      n_curl = n_curl + 1
      if fail_asset and not args[#args]:find("%.sig$") then
        return "curl: (6) Could not resolve host: mirror.example", false
      end
      return real_curl(args)
    end
  end
  with_base("file://" .. REL, function()
    count_curl()
    local ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-none", tagdir .. "/jupynvim-core-none", PLUG)
    chk("S17 an asset the release does not publish: absent",
        ok == false and kind == "absent" and why == "v9.9.9 publishes no jupynvim-core-none" and left() == "",
        show(ok, why, kind, left()))
    ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-nosig", tagdir .. "/jupynvim-core-nosig", PLUG)
    chk("S17 no signature: missing, nothing left",
        ok == false and kind == "missing" and why == "signature: v9.9.9 publishes no signature for jupynvim-core-nosig"
          and left() == "", show(ok, why, kind, left()))
    ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-othersig", tagdir .. "/jupynvim-core-othersig", PLUG)
    chk("S17 another key: bad, nothing left", ok == false and kind == "bad"
        and starts(why, "signature: jupynvim-core-othersig from v9.9.9 failed its signature check (") and left() == "",
        show(ok, why, kind, left()))
    count_curl(true)
    ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", tagdir .. "/jupynvim-core-small", PLUG)
    chk("S17 an asset that cannot be downloaded: network, nothing left", ok == false and kind == "network"
        and why == "jupynvim-core-small could not be downloaded (curl: (6) Could not resolve host: mirror.example)"
        and left() == "", show(ok, why, kind, left()))
    count_curl()
    n_curl = 0
    with_path(OLD .. ":" .. PATH0, function()
      I._sig_reset()
      ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", tagdir .. "/jupynvim-core-small", PLUG)
    end)
    chk("S17 an ssh-keygen that cannot check: unchecked before any download", ok == false and kind == "unchecked"
        and starts(why, "signature: cannot be checked here, ") and n_curl == 0, show(ok, why, kind, n_curl))
    chk("S17 no failure prunes another tag's download", exists(cache .. "/v0.0.1/jupynvim-core-small"))

    I._sig_reset()
    n_curl = 0
    local dest = tagdir .. "/jupynvim-core-small"
    ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", dest, PLUG)
    chk("S17 a signed asset lands with its .sig, in two downloads",
        ok == true and n_curl == 2 and read_file(dest) == read_file(SMALL)
          and read_file(dest .. ".sig") == read_file(SMALL .. ".sig")
          and left() == "jupynvim-core-small,jupynvim-core-small.sig", show(ok, why, kind, n_curl, left()))
    chk("S17 and verifies where it landed", I.verify_sig(dest, dest .. ".sig", TAG, PLUG) == true)
    chk("S17 other tags' downloads are pruned, other files kept",
        not exists(cache .. "/v0.0.1") and exists(cache .. "/notes"))
    n_curl = 0
    ok = I.fetch_signed(TAG, "jupynvim-core-small", dest, PLUG)
    chk("S17 a second call downloads nothing", ok == true and n_curl == 0, n_curl)
    os.remove(dest .. ".sig")
    n_curl = 0
    ok = I.fetch_signed(TAG, "jupynvim-core-small", dest, PLUG)
    chk("S17 a download without its .sig is fetched again", ok == true and n_curl == 2 and exists(dest .. ".sig"), n_curl)

    local elsewhere = tmp .. "/elsewhere"
    write_file(elsewhere .. "/keepme/file", "not a release cache\n")
    ok = I.fetch_signed(TAG, "jupynvim-core-small", elsewhere .. "/" .. TAG .. "/jupynvim-core-small", PLUG)
    chk("S17 outside a release/ dir nothing is pruned", ok == true and exists(elsewhere .. "/keepme/file"))

    write_file(tmp .. "/blocked", "a file where a directory would go\n")
    local okb, whyb, kindb
    local okc, err = pcall(function()
      okb, whyb, kindb = I.fetch_signed(TAG, "jupynvim-core-small",
        tmp .. "/blocked/release/" .. TAG .. "/jupynvim-core-small", PLUG)
    end)
    chk("S17 a dest whose dir cannot be made fails as kind local, naming the dir, without an error",
        okc and okb == false and kindb == "local"
          and whyb == "could not make " .. tmp .. "/blocked/release/" .. TAG, show(err, okb, whyb, kindb))
  end)
  with_base("http://mirror.example", function()
    count_curl()
    n_curl = 0
    local ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", tagdir .. "/jupynvim-core-other", PLUG)
    chk("S17 a base that is not https:// or file://: base, nothing downloaded", ok == false and kind == "base"
        and why == "JUPYNVIM_RELEASE_BASE must start with https:// or file://" and n_curl == 0, show(ok, why, kind, n_curl))
  end)
  chk("S17 sha256_of is exported", type(I.sha256_of) == "function"
      and I.sha256_of(SMALL) == vim.fn.system({ "shasum", "-a", "256", SMALL }):match("^(%x+)"))
end)

-- ── S17b a release cache that cannot be stored ─────────────────────────
-- A cache dir that cannot be made, or a download that cannot be moved into
-- place, is about this machine's disk, not the network: kind local, and
-- the first is found before anything is downloaded.
case("S17b a release cache that cannot be stored is kind local", function()
  local d = tmp .. "/s17b"
  write_file(d .. "/release", "a file where the release cache would go\n")
  local n_curl = 0
  with_base("file://" .. REL, function()
    I._curl = function(args)
      n_curl = n_curl + 1
      return real_curl(args)
    end
    local dest = d .. "/release/" .. TAG .. "/jupynvim-core-small"
    local okc, ok, why, kind = pcall(I.fetch_signed, TAG, "jupynvim-core-small", dest, PLUG)
    chk("S17b a release dir that cannot be made: kind local, could not make, before any download",
        okc and ok == false and kind == "local" and starts(why, "could not make ") and n_curl == 0,
        show(okc, ok, why, kind, n_curl))
    local dest2 = d .. "/c2/release/" .. TAG .. "/jupynvim-core-small"
    write_file(dest2 .. "/inside", "a dir where the download would go\n")
    n_curl = 0
    okc, ok, why, kind = pcall(I.fetch_signed, TAG, "jupynvim-core-small", dest2, PLUG)
    local left = vim.fn.glob(vim.fs.dirname(dest2) .. "/*.download.*", false, true)
    chk("S17b a download that cannot be moved into place: kind local, nothing left beside it",
        okc and ok == false and kind == "local" and starts(why, "could not move the download into ")
          and n_curl == 2 and #left == 0 and exists(dest2 .. "/inside"),
        show(okc, ok, why, kind, n_curl, table.concat(left, ",")))
  end)
end)

-- ── S17c a release cache that cannot be written ────────────────────────
-- The release dir is there, but curl cannot write the download or its
-- .sig into it: a full disk, an exceeded home quota, a read-only cache.
-- That is curl's exit 23, this machine and not the network: kind local,
-- naming the dir and curl's line, and nothing left beside it. A directory
-- in the way stands in for the disk (it holds for root too). curl 8.14
-- exits 23 printing nothing for a small file on a full disk; curl 7.74
-- exits 0, prints "(23) Failed writing body" and leaves an empty file.
case("S17c a release cache that cannot be written is kind local", function()
  local tagdir = tmp .. "/s17c/release/" .. TAG
  local dest = tagdir .. "/jupynvim-core-small"
  local part = ("%s.download.%d"):format(dest, vim.fn.getpid())
  vim.fn.mkdir(tagdir, "p")
  local function names()
    local t = {}
    for name in vim.fs.dir(tagdir) do t[#t + 1] = name end
    table.sort(t)
    return table.concat(t, ",")
  end
  local n_curl, sig_curl = 0, 0
  -- the real curl, or `fake(args)` for the URLs `which` picks
  local function curl_with(fake, which)
    I._curl = function(args)
      n_curl = n_curl + 1
      local is_sig = args[#args]:find("%.sig$") ~= nil
      if is_sig then sig_curl = sig_curl + 1 end
      if fake and (which == "all" or (which == "sig") == is_sig) then return fake(args) end
      return real_curl(args)
    end
  end
  local function out_of(args)
    for i, a in ipairs(args) do if a == "-o" then return args[i + 1] end end
  end
  local function run_it()
    n_curl, sig_curl = 0, 0
    local okc, ok, why, kind = pcall(I.fetch_signed, TAG, "jupynvim-core-small", dest, PLUG)
    return okc, ok, why, kind
  end
  local base = vim.fs.basename(part)
  -- the download gives curl's exit code with its output (curl 8.14 says
  -- nothing about a small file on a full disk, so the code is what tells)
  local obstacle = tmp .. "/s17c/obstacle"
  write_file(obstacle .. "/inside", "a dir where curl writes\n")
  local cout, cgot, ccode = real_curl({ "curl", "-fsS", "-o", obstacle, "file://" .. SMALL })
  chk("S17c _curl gives curl's exit code: 23 for a file it cannot write", cgot == false and ccode == 23,
      show(cout, cgot, ccode))
  with_base("file://" .. REL, function()
    -- the asset: a directory where curl writes it
    write_file(part .. "/inside", "a dir where the download would go\n")
    curl_with(nil)
    local okc, ok, why, kind = run_it()
    chk("S17c curl cannot write the asset: kind local, naming the dir and curl's line, no .sig fetched",
        okc and ok == false and kind == "local"
          and starts(why, "could not store jupynvim-core-small in " .. tagdir .. ": curl: (23) ")
          and n_curl == 1 and sig_curl == 0, show(okc, ok, why, kind, n_curl, sig_curl))
    chk("S17c and leaves nothing beside what was in the way", names() == base and exists(part .. "/inside"), names())
    vim.fn.delete(part, "rf")

    -- its .sig: a directory where curl writes the signature
    write_file(part .. ".sig/inside", "a dir where the signature would go\n")
    okc, ok, why, kind = run_it()
    chk("S17c curl cannot write the .sig: kind local, naming the dir and curl's line",
        okc and ok == false and kind == "local"
          and starts(why, "could not store jupynvim-core-small.sig from " .. TAG .. " in " .. tagdir .. ": curl: (23) ")
          and n_curl == 2, show(okc, ok, why, kind, n_curl))
    chk("S17c and the asset it got is gone", names() == base .. ".sig" and exists(part .. ".sig/inside"), names())
    vim.fn.delete(part .. ".sig", "rf")

    -- curl 7.74 on a full disk: exit 0, an empty file, "(23) Failed writing body"
    local function curl7(args)
      write_file(out_of(args), "")
      return "(23) Failed writing body\n", true, 0
    end
    curl_with(curl7, "all")
    okc, ok, why, kind = run_it()
    chk("S17c a curl that exits 0 but says it could not write the asset: kind local",
        okc and ok == false and kind == "local"
          and why == "could not store jupynvim-core-small in " .. tagdir .. ": (23) Failed writing body"
          and n_curl == 1 and names() == "", show(okc, ok, why, kind, n_curl, names()))
    curl_with(curl7, "sig")
    okc, ok, why, kind = run_it()
    chk("S17c the same for the .sig: kind local, not a bad signature, nothing left",
        okc and ok == false and kind == "local"
          and why == "could not store jupynvim-core-small.sig from " .. TAG .. " in " .. tagdir .. ": (23) Failed writing body"
          and n_curl == 2 and names() == "", show(okc, ok, why, kind, n_curl, names()))

    -- curl 8.14 on a full disk: exit 23, nothing printed
    curl_with(function() return "", false, 23 end, "all")
    okc, ok, why, kind = run_it()
    chk("S17c a curl that exits 23 printing nothing: kind local, naming its exit",
        okc and ok == false and kind == "local"
          and why == "could not store jupynvim-core-small in " .. tagdir .. ": curl exit 23" and names() == "",
        show(okc, ok, why, kind, names()))

    -- a read-only release dir (root writes into it anyway)
    curl_with(nil)
    if uv.getuid and uv.getuid() == 0 then
      io.write("  note S17c a read-only release dir: not checked as root, which writes into it anyway\n")
    else
      vim.fn.setfperm(tagdir, "r-xr-xr-x")
      okc, ok, why, kind = run_it()
      vim.fn.setfperm(tagdir, "rwxr-xr-x")
      chk("S17c a read-only release dir: kind local, nothing left",
          okc and ok == false and kind == "local"
            and starts(why, "could not store jupynvim-core-small in " .. tagdir .. ": curl: (23) ") and names() == "",
          show(okc, ok, why, kind, names()))
    end

    -- and once it can be written, the same call downloads it
    okc, ok, why, kind = run_it()
    chk("S17c once the dir can be written, the download lands with its .sig",
        okc and ok == true and n_curl == 2 and names() == "jupynvim-core-small,jupynvim-core-small.sig",
        show(okc, ok, why, kind, n_curl, names()))
  end)
end)

-- ── S19 release_sign.sh --check-allowed agrees with the installer ───────
-- The release job checks keys/allowed_signers with the installer's own
-- rules, so a release whose key file every install would refuse never goes
-- out. Each file is HEADER and a body (the empty file has no header); the
-- installer's verdict and the script's must agree, and match the one
-- given here. A refusal names the same line in both.
case("S19 release_sign.sh --check-allowed agrees with the installer", function()
  local K, KO = RELEASE_KEY, OTHER_KEY
  local L = "jupynvim-release ssh-ed25519 " .. K
  local ECDSA = "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBHfBnTWL8iM9gTbTgkBD0kSQVjL0a7wZ2HKnM6q8JDz9"
    .. "cNfWbZb6e4aWyR1VrVHqVJK7zYLnGkDn2dZRZ4h6u0s="
  local SK = "AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIDpAoRLe+nW+B5vTEHWxL8JzGQiQm9MrnFKP3YZGEZn+AAAABHNzaDo="
  local entries = {
    { "a plain key line", L .. "\n", true },
    { "a comment of words", L .. " release@2026 key-1:a.b_c\n", true },
    { "valid-before", 'jupynvim-release valid-before="20991231" ssh-ed25519 ' .. K .. "\n", true },
    { "valid-after and valid-before",
      'jupynvim-release valid-after="20000101",valid-before="20991231" ssh-ed25519 ' .. K .. "\n", true },
    { "a retired key, then the plain line",
      'jupynvim-release valid-before="20000101" ssh-ed25519 ' .. KO .. "\n" .. L .. "\n", true },
    { "blank lines and an indented comment around it", "\n   # note\n\n" .. L .. "\n\n", true },
    { "a comment line with non-ASCII letters", "# clé de Zoë, 日本\n" .. L .. "\n", true },
    { "another principal", "someone-else ssh-ed25519 " .. K .. "\n", false },
    { "a wildcard principal", "jupynvim-* ssh-ed25519 " .. K .. "\n", false },
    { "a principal list", "jupynvim-release,other ssh-ed25519 " .. K .. "\n", false },
    { "cert-authority", "jupynvim-release cert-authority ssh-ed25519 " .. K .. "\n", false },
    { "namespaces", 'jupynvim-release namespaces="x" ssh-ed25519 ' .. K .. "\n", false },
    { "a valid-before that is not a date", 'jupynvim-release valid-before="2099x" ssh-ed25519 ' .. K .. "\n", false },
    { "an empty valid-before", 'jupynvim-release valid-before="" ssh-ed25519 ' .. K .. "\n", false },
    { "a lower-case z", 'jupynvim-release valid-before="20991231z" ssh-ed25519 ' .. K .. "\n", false },
    { "an empty option item", 'jupynvim-release valid-before="20991231", ssh-ed25519 ' .. K .. "\n", false },
    { "an ssh-rsa key", "jupynvim-release ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDxW2r\n", false },
    { "an ecdsa key", "jupynvim-release ecdsa-sha2-nistp256 " .. ECDSA .. "\n", false },
    { "a security key", "jupynvim-release sk-ssh-ed25519@openssh.com " .. SK .. "\n", false },
    { "a key cut to 60 characters", "jupynvim-release ssh-ed25519 " .. K:sub(1, 60) .. "\n", false },
    { "68 characters with another prefix", "jupynvim-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE4" .. K:sub(21) .. "\n", false },
    { "a star in the key", "jupynvim-release ssh-ed25519 " .. K:sub(1, 40) .. "*" .. K:sub(42) .. "\n", false },
    { "no key after the type", "jupynvim-release ssh-ed25519\n", false },
    { "the principal alone", "jupynvim-release\n", false },
    { "a tab", "jupynvim-release\tssh-ed25519 " .. K .. "\n", false },
    { "a double space", "jupynvim-release  ssh-ed25519 " .. K .. "\n", false },
    { "a leading space", " " .. L .. "\n", false },
    { "a trailing space", L .. " \n", false },
    { "a CRLF line end", L .. "\r\n", false },
    { "a comment word (laptop)", L .. " (laptop)\n", false },
    { "a comment word it's", L .. " it's\n", false },
    { "a comment word née", L .. " née\n", false },
    { "a star principal after the plain line", L .. "\n* ssh-ed25519 " .. K .. "\n", false },
    { "a NUL byte in a comment word", L .. " x\0y\n", false },
    { "a NUL byte in a comment line", "# a\0b\n" .. L .. "\n", true },
    { "the header alone", "", false },
    { "an empty file", "", false, whole = true },
  }
  chk(("S19 %d files"):format(#entries), #entries >= 35, #entries)
  local SCRIPT = REPO .. "/.github/scripts/release_sign.sh"
  for i, e in ipairs(entries) do
    local root = tmp .. "/s19/" .. i
    local file = root .. "/keys/allowed_signers"
    write_file(file, e.whole and e[2] or (HEADER .. e[2]))
    local a, awhy = I.allowed_signers(root)
    local r = real_system({ "sh", SCRIPT, "--check-allowed", file }, { text = true }):wait(10000)
    local inst = a ~= nil and "ok" or "refused"
    local scr = r.code == 0 and "ok"
      or ((r.code == 1 and starts(r.stderr, "release_sign: ")) and "refused" or ("exit " .. tostring(r.code)))
    local want = e[3] and "ok" or "refused"
    local n = a == nil and tostring(awhy):match("^keys/allowed_signers line (%d+): ")
    local same_line = not n or scr ~= "refused" or has(r.stderr, file .. " line " .. n .. ": ")
    chk(("S19 %s: installer %s, script %s"):format(e[1], inst, scr), inst == scr and inst == want and same_line,
        show(want, awhy, r.code, vim.trim(r.stderr or "")))
  end
end)

-- ── S20 the release cache keeps folders in use ──────────────────────────
-- A Neovim of another plugin version may be downloading into its tag's
-- folder or about to upload from it: a new download prunes only folders
-- of other tags older than a day, and a cache hit touches its folder so
-- the folder of a release in use never looks old.
case("S20 the release cache keeps folders in use", function()
  local cache = tmp .. "/s20/release"
  write_file(cache .. "/v0.0.1/jupynvim-core-small", "two days old\n")
  write_file(cache .. "/v0.0.2/jupynvim-core-small", "a minute old\n")
  local now = os.time()
  uv.fs_utime(cache .. "/v0.0.1", now - 2 * 86400, now - 2 * 86400)
  uv.fs_utime(cache .. "/v0.0.2", now - 60, now - 60)
  local tagdir = cache .. "/" .. TAG
  local dest = tagdir .. "/jupynvim-core-small"
  -- what Neovims left in this tag's folder. Under a pid gone from this
  -- machine, a minute old: the Neovim killed mid-download that this retry
  -- follows. Under a pid alive here, a partial and a .sig between the two
  -- renames, two days old: another machine's on a shared cache, or the pid
  -- reused. And one a live Neovim is writing now.
  local gone = vim.system({ "true" })
  local gone_pid, live_pid = gone.pid, vim.fn.getpid()
  gone:wait()
  local killed, killed_sig = ("%s.download.%d"):format(dest, gone_pid), ("%s.download.%d.sig"):format(dest, gone_pid)
  local third = tagdir .. "/jupynvim-core-third"
  local stale, stale_sig = ("%s.download.%d"):format(third, live_pid), ("%s.download.%d.sig"):format(third, live_pid)
  local fresh = ("%s/jupynvim-core-other.download.%d"):format(tagdir, live_pid)
  write_file(killed, "a partial download\n")
  write_file(killed_sig, "a partial signature\n")
  write_file(stale, "a partial download\n")
  write_file(stale_sig, "a partial signature\n")
  write_file(fresh, "being written\n")
  uv.fs_utime(killed, now - 60, now - 60)
  uv.fs_utime(killed_sig, now - 60, now - 60)
  uv.fs_utime(stale, now - 2 * 86400, now - 2 * 86400)
  uv.fs_utime(stale_sig, now - 2 * 86400, now - 2 * 86400)
  with_base("file://" .. REL, function()
    local ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", dest, PLUG)
    chk("S20 a new download lands with its .sig", ok == true and exists(dest) and exists(dest .. ".sig"),
        show(ok, why, kind))
    chk("S20 another tag's folder older than a day is pruned", not exists(cache .. "/v0.0.1"))
    chk("S20 another tag's folder a minute old is kept", exists(cache .. "/v0.0.2/jupynvim-core-small"))
    chk("S20 partial downloads older than a day in its own folder are removed", not exists(stale) and not exists(stale_sig))
    chk("S20 a young one whose Neovim is gone is removed by the retry that follows it",
        not exists(killed) and not exists(killed_sig))
    chk("S20 one being written now is kept", exists(fresh))
    uv.fs_utime(tagdir, now - 2 * 86400, now - 2 * 86400)
    local t0 = os.time() - 1
    local n = 0
    I._curl = function(args)
      n = n + 1
      return real_curl(args)
    end
    ok, why, kind = I.fetch_signed(TAG, "jupynvim-core-small", dest, PLUG)
    I._curl = real_curl
    local st = uv.fs_stat(tagdir)
    chk("S20 a cache hit downloads nothing", ok == true and n == 0, show(ok, why, kind, n))
    chk("S20 and touches its folder", st ~= nil and st.mtime.sec >= t0, show(st and st.mtime.sec, t0))
  end)
end)

-- ── S18 a self-test or a verify that could not run ──────────────────────
case("S18 a process that could not start", function()
  local function failing()
    vim.system = function() error("EAGAIN: resource temporarily unavailable") end
  end
  I._sig_reset()
  failing()
  local okc, ready, why = pcall(I.sig_ready, PLUG)
  vim.system = real_system
  chk("S18 a self-test whose process cannot start is refused without an error",
      okc and ready == nil and starts(why, "the signature self-test could not run (ssh-keygen could not start: "),
      show(okc, ready, why))
  local n = counting(function() ready = I.sig_ready(PLUG) end)
  chk("S18 and is not remembered: the next call runs the self-test", ready ~= nil and n == 1, n)
  failing()
  local okv, ok, vwhy, kind = pcall(I.verify_sig, BIG, SIG, TAG, PLUG)
  vim.system = real_system
  chk("S18 a verify whose process cannot start is unchecked",
      okv and ok == false and kind == "unchecked" and starts(vwhy, "cannot be checked here, ssh-keygen could not start: "),
      show(okv, ok, vwhy, kind))

  write_file(tmp .. "/blocked-tmp", "a file where the self-test's dir would go\n")
  local real_tempname = vim.fn.tempname
  vim.fn.tempname = function() return tmp .. "/blocked-tmp/selftest" end
  I._sig_reset()
  okc, ready, why = pcall(I.sig_ready, PLUG)
  vim.fn.tempname = real_tempname
  chk("S18 a self-test that cannot write its files is refused without an error",
      okc and ready == nil and starts(why, "the signature self-test could not write its files in "), show(okc, ready, why))
  n = counting(function() ready = I.sig_ready(PLUG) end)
  chk("S18 and is not remembered either", ready ~= nil and n == 1, n)
end)

-- ── S21 a pre-release tag ────────────────────────────────────────────────
-- A pre-release is a tag like any other: its namespace is the whole tag,
-- so what is signed for v0.5.0-beta.1 verifies for that tag only, never
-- for the final v0.5.0, a longer pre-release (v0.5.0-beta.10) or a shorter
-- one (v0.5.0-beta), and what is signed for v0.5.0 does not verify for it.
local BETA_TAG = "v0.5.0-beta.1"
local BETA_NS = "jupynvim-release-v0.5.0-beta.1"
local FINAL_NS = "jupynvim-release-v0.5.0"
case("S21 a pre-release tag", function()
  local ns = I.sig_namespace(BETA_TAG)
  chk("S21 the namespace of v0.5.0-beta.1 is " .. BETA_NS, ns == BETA_NS, show(ns))
  ns = I.sig_namespace("v0.5.0-rc.1")
  chk("S21 the namespace of v0.5.0-rc.1 is jupynvim-release-v0.5.0-rc.1", ns == "jupynvim-release-v0.5.0-rc.1", show(ns))
  local beta = REL .. "/" .. BETA_TAG .. "/jupynvim-core-beta"
  write_file(beta, ("a pre-release asset\n"):rep(50))
  sign(beta, RELEASE, BETA_NS, beta .. ".sig")
  local ok, why, kind = I.verify_sig(beta, beta .. ".sig", BETA_TAG, PLUG)
  chk("S21 a file signed for v0.5.0-beta.1 verifies for v0.5.0-beta.1", ok == true and why == nil, show(ok, why, kind))
  for _, t in ipairs({ "v0.5.0", "v0.5.0-beta.10", "v0.5.0-beta" }) do
    ok, why, kind = I.verify_sig(beta, beta .. ".sig", t, PLUG)
    chk("S21 a file signed for v0.5.0-beta.1 is refused as bad for " .. t,
        ok == false and type(why) == "string" and why ~= "" and kind == "bad", show(ok, why, kind))
  end
  local final = REL .. "/" .. BETA_TAG .. "/jupynvim-core-final"
  write_file(final, ("an asset signed for the final release\n"):rep(50))
  sign(final, RELEASE, FINAL_NS, final .. ".sig")
  ok, why, kind = I.verify_sig(final, final .. ".sig", BETA_TAG, PLUG)
  chk("S21 a file signed for v0.5.0 is refused as bad for v0.5.0-beta.1",
      ok == false and type(why) == "string" and why ~= "" and kind == "bad", show(ok, why, kind))
  ok, why, kind = I.verify_sig(final, final .. ".sig", "v0.5.0", PLUG)
  chk("S21 while it verifies for v0.5.0", ok == true and why == nil, show(ok, why, kind))
end)

pcall(I._sig_reset)
vim.fn.delete(tmp, "rf")

if fails == 0 then
  io.write("\nALL SIGNING CHECKS PASSED\n")
  vim.cmd("qa!")
else
  io.write(("\nSIGNING: %d CHECK(S) FAILED\n"):format(fails))
  vim.cmd("cquit 1")
end
