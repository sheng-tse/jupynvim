#!/usr/bin/env bash
# The remote deploy over real ssh. Every other deploy test stands on
# tests/lib/remote/fake_ssh.sh, so what only real ssh does is proven here: sshd on
# 127.0.0.1 with a throwaway host key and client key, a real ControlMaster
# (ssh -M), and the plugin's own deploy and spawn in a headless nvim going
# through them. The remote is this machine under a ForceCommand that gives
# each case a home of its own and a uname of this script's, which says Linux
# wherever this runs. The release is a file:// one on disk whose
# asset for this machine's arch is the real jupynvim-core built here, signed
# by the real ssh-keygen with a throwaway key that a copy of the plugin lists.
#
#   R1  a cold deploy through the master: two channels, the bytes as a
#       regular file on stdin arrive whole, the remote's own ssh-keygen
#       checks the signature, the marker is written
#   R2  the backend starts over the same master and answers a ping
#   R3  a warm deploy spends no channel
#   R4  a directory at core_path: the remote exits with the upload's bytes
#       unread; the refusal comes at once, and nothing hangs
#   R5  a backend that can run and a directory that cannot be written: the
#       same early exit, a WARN, and the backend stays; once the directory
#       can be written a :JupynvimConnect goes up and its backend answers
#   R6  a remote that says Darwin: one channel, nothing goes up
#   R7  a remote that prints without end where the probe expects one line:
#       ssh is stopped here at once and no ssh of this Neovim is left, the
#       master lives on, and the next deploy works
#   R8  the master killed during the upload: the deploy returns, the old
#       backend stays and nothing is left beside it
#   R9  a remote noisy on stderr: past what is kept the deploy goes on; one
#       that prints there without end is stopped too, with no ssh left and
#       the heap no larger for it (run before R8, which ends the master)
#   R10 what a remote prints on stderr does not hold the UI thread: a very
#       long line and a run of blank lines, against a quiet deploy of the
#       same run (run before R8 too)
#
# Skipped where sshd cannot start or cannot be reached (no sshd, or one that
# needs root or a directory this user cannot make), since that is the
# machine and not the deploy. sshd and the master stop when this script
# exits, and each by itself within 240 s.
#
#   bash tests/spec/remote/deploy_real_ssh_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BIN="$ROOT/core/target/release/jupynvim-core"
skip() { echo "SKIP deploy real ssh: $1"; exit 0; }
[ -x "$BIN" ] || skip "build core first ($BIN)"
type -P nvim >/dev/null 2>&1 || { echo "FAIL deploy real ssh: no nvim on PATH"; exit 1; }
for tool in ssh ssh-keygen perl; do
  type -P "$tool" >/dev/null 2>&1 || skip "no $tool"
done
SSHD="$(type -P sshd 2>/dev/null)"
[ -n "$SSHD" ] || SSHD=/usr/sbin/sshd
[ -x "$SSHD" ] || skip "no sshd"
REAL_SSH="$(type -P ssh)"
KEYGEN="$(type -P ssh-keygen)"
unset SSH_AUTH_SOCK

case "$(uname -m)" in
  x86_64|amd64) TRIPLE=x86_64-unknown-linux-musl ;;
  aarch64|arm64) TRIPLE=aarch64-unknown-linux-musl ;;
  *) skip "this machine's uname -m ($(uname -m)) has no musl release triple" ;;
esac
VERSION="$(sed -n 's/^version *= *"\([^"]*\)".*/\1/p' "$ROOT/core/Cargo.toml" | head -n 1)"
TAG="v$VERSION"
ASSET="jupynvim-core-$TRIPLE"

WORK="$(mktemp -d "$TMPDIR/jnvssh.XXXXXX")" || { echo "FAIL deploy real ssh: no work dir"; exit 1; }
jnv_on_exit "rm -rf '$WORK'"
mkdir -p "$WORK/bin" "$WORK/remote/bin" "$WORK/remote/tmp" "$WORK/remote/first" "$WORK/plug/core" "$WORK/plug/keys" \
  "$WORK/rel/$TAG" "$WORK/c/jupynvim" "$WORK/s"
# Everything runs from here and the cache dir is the relative c: a Unix
# socket's path has room for about 100 bytes, and the master's lives in the
# cache dir, which under the run's temp dir would be past that.
cd "$WORK" || { echo "FAIL deploy real ssh: cannot enter $WORK"; exit 1; }
CP=c/jupynvim/cm-real

for key in release client hostkey; do
  "$KEYGEN" -q -t ed25519 -N '' -C jnv-test -f "$WORK/$key" || { echo "FAIL deploy real ssh: no $key key"; exit 1; }
done

# The plugin copy and the release.
cp -R "$ROOT/lua" "$WORK/plug/lua"
cp "$ROOT/core/Cargo.toml" "$WORK/plug/core/Cargo.toml"
printf '# A throwaway key of this test.\njupynvim-release %s\n' "$(cut -d' ' -f1,2 "$WORK/release.pub")" \
  > "$WORK/plug/keys/allowed_signers"
cp "$BIN" "$WORK/rel/$TAG/$ASSET"
"$KEYGEN" -q -Y sign -f "$WORK/release" -n "jupynvim-release-$TAG" < "$WORK/rel/$TAG/$ASSET" > "$WORK/rel/$TAG/$ASSET.sig" \
  || { echo "FAIL deploy real ssh: could not sign"; exit 1; }

# The remote: a case writes these files between deploys, and each channel
# reads them. Nothing runs in the real home.
printf '%s' "$WORK/remote/first" > "$WORK/remote/home"
printf '%s' /usr/bin:/bin > "$WORK/remote/path"
cat > "$WORK/force.sh" <<SH
#!/bin/sh
R='$WORK/remote'
HOME=\$(cat "\$R/home") || exit 1
cd "\$HOME" || exit 1
PATH="\$R/bin":\$(cat "\$R/path")
TMPDIR="\$R/tmp"
export HOME PATH TMPDIR
exec /bin/sh -c "\$SSH_ORIGINAL_COMMAND"
SH
# The remote's uname -sm: the file os names the OS, else it is Linux. With
# the file flood it prints on one line without end instead. With the file
# noise it first prints that many bytes on stderr, and with the file errtext
# that file there. With the file errflood it prints on stderr without end, in
# place of any answer: random bytes, since equal chunks are one interned
# string to Lua and a heap check would see nothing of them, 33 MiB at once,
# past where a deploy stops it, then slowly, so that a deploy that kept every
# byte fails its limit and does not fill this machine's memory. Each flood
# ends by itself after 30 s: nothing outlives this test, and only being
# stopped ends one within any limit here.
PERL="$(type -P perl)"
cat > "$WORK/remote/errflood.pl" <<'PL'
alarm 30;
open(my $in, "<", "/dev/urandom") or exit 1;
for (my $n = 0; ; $n++) {
  sysread($in, my $chunk, 1048576);
  syswrite(STDERR, $chunk);
  select(undef, undef, undef, 0.05) if $n >= 32;
}
PL
cat > "$WORK/remote/bin/uname" <<SH
#!/bin/sh
R='$WORK/remote'
real=/usr/bin/uname
[ -x "\$real" ] || real=/bin/uname
[ "\${1:-}" = -sm ] || exec "\$real" "\$@"
if [ -e "\$R/flood" ]; then exec '$PERL' -e 'alarm 30; exec @ARGV' /bin/cat /dev/zero; fi
if [ -e "\$R/errflood" ]; then exec '$PERL' "\$R/errflood.pl" >&2; fi
if [ -e "\$R/noise" ]; then /usr/bin/head -c "\$(cat "\$R/noise")" /dev/zero >&2; fi
if [ -e "\$R/errtext" ]; then /bin/cat "\$R/errtext" >&2; fi
os=Linux
[ ! -e "\$R/os" ] || os=\$(cat "\$R/os")
echo "\$os \$("\$real" -m)"
SH
chmod 755 "$WORK/remote/bin/uname"

PORT="$(perl -MIO::Socket::INET -e '$s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => 0) or exit 1; print $s->sockport')" \
  || skip "no free port on 127.0.0.1"
cp "$WORK/client.pub" "$WORK/authorized_keys"
cat > "$WORK/sshd_config" <<CFG
Port $PORT
ListenAddress 127.0.0.1
HostKey $WORK/hostkey
PidFile none
AuthorizedKeysFile $WORK/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
ForceCommand /bin/sh $WORK/force.sh
CFG
cat > "$WORK/ssh_config" <<CFG
Host jnvtest
  HostName 127.0.0.1
  Port $PORT
  User $(id -un)
  IdentityFile $WORK/client
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile $WORK/known_hosts
  LogLevel ERROR
CFG
# The ssh the plugin finds first: this config, and a line per call.
cat > "$WORK/bin/ssh" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> '$WORK/ssh.log'
exec '$REAL_SSH' -F '$WORK/ssh_config' "\$@"
SH
chmod 755 "$WORK/bin/ssh" "$WORK/force.sh"

# reached N: ssh answers within N tenths of a second
reached() {
  local i=0
  while [ "$i" -lt "$1" ]; do
    [ "$("$REAL_SSH" -F "$WORK/ssh_config" -o BatchMode=yes -o ConnectTimeout=2 jnvtest 'echo here' 2>/dev/null)" = here ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}
perl -e 'alarm 240; exec @ARGV' "$SSHD" -D -e -f "$WORK/sshd_config" > "$WORK/sshd.log" 2>&1 &
SSHD_PID=$!
jnv_on_exit "kill $SSHD_PID 2>/dev/null"
if ! reached 50; then
  tail -n 3 "$WORK/sshd.log" 2>/dev/null
  skip "sshd did not start or could not be reached here"
fi

perl -e 'alarm 240; exec @ARGV' "$REAL_SSH" -F "$WORK/ssh_config" -N -o BatchMode=yes -o ControlMaster=yes \
  -o ControlPath="$CP" -o ControlPersist=no jnvtest > "$WORK/master.log" 2>&1 &
MASTER_PID=$!
jnv_on_exit "kill $MASTER_PID 2>/dev/null"
i=0
until "$REAL_SSH" -F "$WORK/ssh_config" -o ControlPath="$CP" -O check jnvtest >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -lt 100 ] || { cat "$WORK/master.log"; echo "FAIL deploy real ssh: the master did not come up"; exit 1; }
  sleep 0.1
done

cat > "$WORK/drive.lua" <<'LUA'
local WORK, PLUG, BIN = vim.env.JNV_RS_WORK, vim.env.JNV_RS_WORK .. "/plug", vim.env.JNV_RS_BIN
local CP, MASTER = vim.env.JNV_RS_CP, vim.env.JNV_RS_MASTER
local REMOTE = WORK .. "/remote"
local uv = vim.uv
local orig_stdpath = vim.fn.stdpath
vim.fn.stdpath = function(what)
  if what == "cache" then return "c" end
  if what == "state" then return WORK .. "/s" end
  return orig_stdpath(what)
end
vim.opt.rtp:prepend(PLUG)
vim.env.JUPYNVIM_RELEASE_BASE = "file://" .. WORK .. "/rel"

local fails = 0
local function chk(name, cond, detail)
  if cond then io.write("ok " .. name .. "\n")
  else io.write("FAIL " .. name .. (detail ~= nil and ("  -- " .. tostring(detail)) or "") .. "\n"); fails = fails + 1 end
end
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
local function same_file(a, b)
  local x, y = read_file(a), read_file(b)
  return x ~= nil and x == y
end
local function up_left(dir)
  local left = {}
  for name in vim.fs.dir(dir) do
    if name:find(".up.", 1, true) then left[#left + 1] = name end
  end
  return left
end

local J = require("jupynvim")
J.config = J.config or {}
J.config.log_level = "info"
local P = { host = "jnvtest" }
J.config.remote = { real = P }

local notes = {}
vim.notify = function(m, l) notes[#notes + 1] = { msg = tostring(m), level = l } end
local INFO, WARN, ERROR = vim.log.levels.INFO, vim.log.levels.WARN, vim.log.levels.ERROR
local function note(level, text)
  for _, n in ipairs(notes) do
    if n.level == level and n.msg:find(text, 1, true) then return true end
  end
  return false
end
local function said()
  local t = {}
  for _, n in ipairs(notes) do t[#t + 1] = ("[%s] %s"):format(tostring(n.level), n.msg) end
  return table.concat(t, " / ")
end

-- the deploy's channels: the ssh calls that carry the probe or the upload
local function channels()
  local n = 0
  for line in (read_file(WORK .. "/ssh.log") or ""):gmatch("[^\n]+") do
    if line:find(" jnv-probe ", 1, true) or line:find(" jnv-deploy ", 1, true) then n = n + 1 end
  end
  return n
end
local function new_home(name)
  local h = REMOTE .. "/home-" .. name
  write_file(h .. "/.local/bin/jupynvim-core", "OLD\n")
  vim.fn.setfperm(h .. "/.local/bin/jupynvim-core", "rwxr-xr-x")
  write_file(REMOTE .. "/home", h)
  J._deploy_record_clear("real")
  return h, h .. "/.local/bin/jupynvim-core"
end
local function deploy()
  notes = {}
  local c0, t0 = channels(), uv.hrtime()
  local ok, err = pcall(J._ensure_remote_binary, "real", P)
  return { ok = ok, err = err, channels = channels() - c0, ms = (uv.hrtime() - t0) / 1e6 }
end
-- within this a refusal has come, however long the bytes would have taken
local PROMPT_MS = (uv.loadavg()) <= 8 and 5000 or 25000
-- the ssh processes this Neovim started that are still there, by parent
-- pid; one that was just killed may need a moment to be reaped
local function ssh_children()
  local t = {}
  local out = vim.system({ "pgrep", "-P", tostring(vim.fn.getpid()), "-l" }, { text = true }):wait(5000).stdout or ""
  for line in out:gmatch("[^\n]+") do
    if line:find("ssh", 1, true) then t[#t + 1] = line end
  end
  return t
end
local function ssh_gone()
  vim.wait(3000, function() return #ssh_children() == 0 end, 20)
  return #ssh_children() == 0, table.concat(ssh_children(), " / ")
end
-- fn(), the most it held on the Lua heap, garbage aside, and how many times
-- that was read: a timer collects and counts while it runs, since the
-- collector cannot simply be stopped for a stream of this size
local function live_growth(fn)
  collectgarbage("collect")
  collectgarbage("collect")
  local base, peak, reads = collectgarbage("count"), 0, 0
  local timer = uv.new_timer()
  timer:start(1, 1, function()
    collectgarbage("collect")
    peak, reads = math.max(peak, collectgarbage("count")), reads + 1
  end)
  local res = fn()
  timer:stop()
  timer:close()
  return res, peak - base, reads
end
-- fn(), and the longest the loop stood still during it, by a timer that
-- runs while the deploy's own waits turn the loop
local function longest_stop(fn)
  local last, worst = uv.hrtime(), 0
  local timer = uv.new_timer()
  timer:start(5, 5, function()
    local now = uv.hrtime()
    worst = math.max(worst, (now - last) / 1e6)
    last = now
  end)
  local res = fn()
  vim.wait(30, function() return false end, 5)
  timer:stop()
  timer:close()
  return res, worst
end
local ASSET = WORK .. "/rel/" .. vim.env.JNV_RS_TAG .. "/" .. vim.env.JNV_RS_ASSET

-- R1 a cold deploy through the master
local h, bin = new_home("r1")
local r = deploy()
chk("R1 two channels, no error", r.ok and r.channels == 2, ("%s %s"):format(r.channels, tostring(r.err)))
chk("R1 the bytes arrived whole", same_file(bin, ASSET))
chk("R1 the remote's ssh-keygen checked the signature",
    note(INFO, ("updated on real (signature checked)")), said())
chk("R1 the marker is written", #(read_file(bin .. ".sha256") or "") == 64)
chk("R1 nothing else is left there", #up_left(h .. "/.local/bin") == 0)

-- R2 the backend over the same master
local okc, client = pcall(J.client_for, "real")
chk("R2 the client comes up", okc, client)
if okc then
  local err, res = client:call_sync("ping", {}, 10000)
  chk("R2 the backend answers a ping", err == nil and res == "pong", ("%s %s"):format(tostring(err), tostring(res)))
  client:stop()
  J.clients.real = nil
end

-- R3 warm
r = deploy()
chk("R3 a warm deploy spends no channel", r.ok and r.channels == 0, r.channels)

-- R4 the remote exits with the upload unread
h = new_home("r4")
vim.fn.mkdir(h .. "/tools/jupynvim-core", "p")
P.core_path = "~/tools/jupynvim-core"
r = deploy()
chk("R4 a directory at core_path: refused", r.ok and note(ERROR, "real refused the backend: core_path is a directory there"), said())
chk(("R4 at once (%.0f ms, limit %d ms)"):format(r.ms, PROMPT_MS), r.ms < PROMPT_MS, r.ms)
chk("R4 nothing is left", #up_left(h .. "/tools") == 0)

-- R5 a backend where this user cannot write (root writes there anyway)
if uv.getuid() ~= 0 then
  h = new_home("r5")
  local ro = h .. "/lab"
  write_file(ro .. "/jupynvim-core", "OLD\n")
  vim.fn.setfperm(ro .. "/jupynvim-core", "rwxr-xr-x")
  vim.fn.setfperm(ro, "r-xr-xr-x")
  P.core_path = "~/lab/jupynvim-core"
  r = deploy()
  vim.fn.setfperm(ro, "rwxr-xr-x")
  chk("R5 a WARN and no ERROR", r.ok and note(WARN, "could not write to core_path; it keeps its backend")
      and not note(ERROR, ""), said())
  chk(("R5 at once (%.0f ms, limit %d ms)"):format(r.ms, PROMPT_MS), r.ms < PROMPT_MS, r.ms)
  chk("R5 the backend stays", read_file(ro .. "/jupynvim-core") == "OLD\n")
  -- the cause fixed, on the same master: the way to retry takes the upload
  notes = {}
  local c0 = channels()
  local okj, jerr = pcall(J.connect, "real")
  vim.wait(10000, function() return J.clients.real ~= nil and J.clients.real.heard end, 20)
  chk("R5 once the directory can be written a :JupynvimConnect goes up", okj and channels() - c0 == 2
      and same_file(ro .. "/jupynvim-core", ASSET) and note(INFO, "updated on real (signature checked)"),
      ("%s %d %s"):format(tostring(jerr), channels() - c0, said()))
  chk("R5 and the backend it started answers", J.clients.real ~= nil and J.clients.real.heard)
  if J.clients.real then
    J.clients.real:stop()
    J.clients.real = nil
  end
  require("jupynvim.remote.explorer").reset("real")
  J._set_active_alias(nil)
end
P.core_path = nil

-- R6 a remote other than Linux
h, bin = new_home("r6")
write_file(REMOTE .. "/os", "Darwin")
r = deploy()
os.remove(REMOTE .. "/os")
chk("R6 one channel, nothing goes up", r.ok and r.channels == 1 and read_file(bin) == "OLD\n", said())
chk("R6 its WARN", note(WARN, "Darwin: nothing uploaded; local_core uploads yours"), said())

-- R7 a remote that prints without end
h, bin = new_home("r7")
write_file(REMOTE .. "/flood", "")
collectgarbage("collect")
collectgarbage("stop")
local kib0 = collectgarbage("count")
r = deploy()
local grown = collectgarbage("count") - kib0
collectgarbage("restart")
os.remove(REMOTE .. "/flood")
chk(("R7 a flood at the probe: stopped at once (%.0f ms, limit %d ms)"):format(r.ms, PROMPT_MS), r.ok and r.ms < PROMPT_MS, r.ms)
chk(("R7 the Lua heap grows by less than 2 MiB (%.0f KiB)"):format(grown), grown < 2048, grown)
chk("R7 one WARN, and the remote keeps OLD", note(WARN, "no OS or arch from the remote; backend not uploaded")
    and read_file(bin) == "OLD\n", said())
chk("R7 no ssh of this Neovim is left", ssh_gone())
local check = vim.system({ "ssh", "-o", "ControlPath=" .. CP, "-O", "check", "jnvtest" }, { text = true }):wait(10000)
chk("R7 the master lives on", check.code == 0, check.stderr)
r = deploy()
chk("R7 the next deploy goes up", r.ok and r.channels == 2 and same_file(bin, ASSET), said())

-- R9 stderr decides nothing: a remote that prints 1 MiB there and answers
-- deploys, and one that prints there without end is stopped like R7's.
h, bin = new_home("r9-noise")
write_file(REMOTE .. "/noise", tostring(1048576))
r = deploy()
os.remove(REMOTE .. "/noise")
chk("R9 1 MiB on stderr at the probe: the deploy goes up", r.ok and r.channels == 2 and same_file(bin, ASSET), said())
h, bin = new_home("r9-flood")
write_file(REMOTE .. "/errflood", "")
local live, reads
r, live, reads = live_growth(deploy)
os.remove(REMOTE .. "/errflood")
chk(("R9 a stderr with no end: stopped at once (%.0f ms, limit %d ms)"):format(r.ms, PROMPT_MS), r.ok and r.ms < PROMPT_MS, r.ms)
chk(("R9 the Lua heap holds less than 2 MiB more (%.0f KiB, read %d times)"):format(live, reads), reads > 0 and live < 2048, live)
chk("R9 one WARN, and the remote keeps OLD", note(WARN, "no OS or arch from the remote; backend not uploaded")
    and read_file(bin) == "OLD\n", said())
chk("R9 no ssh of this Neovim is left", ssh_gone())
r = deploy()
chk("R9 the next deploy goes up", r.ok and r.channels == 2 and same_file(bin, ASSET), said())

-- R10 stderr holds nothing up. A line of 64 KiB costs the square of its
-- length in a Lua pattern and blank lines cost that in vim.trim on Neovim
-- 0.11, on the UI thread, where a Ctrl-C does not reach them. The load moves
-- a limit in ms, so the stop is held against a quiet deploy of this same run.
local function stop_with(name, text)
  h, bin = new_home(name)
  if text then write_file(REMOTE .. "/errtext", text) end
  local res, stop = longest_stop(deploy)
  os.remove(REMOTE .. "/errtext")
  return res, stop
end
local quiet
r, quiet = stop_with("r10-quiet")
chk("R10 a quiet deploy goes up", r.ok and r.channels == 2 and same_file(bin, ASSET), said())
local most = math.max(2000, 20 * quiet)
for _, shape in ipairs({
  { "long", "one line of 65,000 bytes, then a short one", ("x"):rep(65000) .. "\nb\n" },
  { "blank", "70,000 blank lines", ("\n"):rep(70000) },
}) do
  local stop
  r, stop = stop_with("r10-" .. shape[1], shape[3])
  chk(("R10 %s: the deploy goes up"):format(shape[2]), r.ok and r.channels == 2 and same_file(bin, ASSET), said())
  chk(("R10 %s: the loop stood still %.0f ms (limit %.0f ms, %.0f ms when quiet)"):format(shape[2], stop, most, quiet),
      stop < most, stop)
end

-- R8 the master killed during the upload. The remote's cat takes 1 KiB and
-- waits for the master to go (10 s at most), so the upload is under way.
h, bin = new_home("r8")
write_file(WORK .. "/slowcat/cat", table.concat({
  "#!/bin/sh",
  '[ $# -eq 0 ] || exec /bin/cat "$@"',
  "/usr/bin/head -c 1024 > /dev/null",
  ": > '" .. WORK .. "/stalled'",
  'i=0; while kill -0 ' .. MASTER .. ' 2>/dev/null && [ "$i" -lt 200 ]; do /bin/sleep 0.05; i=$((i + 1)); done',
  "exec /bin/cat", "" }, "\n"))
vim.fn.setfperm(WORK .. "/slowcat/cat", "rwxr-xr-x")
write_file(REMOTE .. "/path", WORK .. "/slowcat:/usr/bin:/bin")
local killer = vim.system({ "perl", "-e", "alarm 60; exec @ARGV", "/bin/sh", "-c",
  'until [ -e "$1" ]; do sleep 0.05; done; kill "$2"', "killer", WORK .. "/stalled", MASTER })
r = deploy()
killer:wait(5000)
chk(("R8 the deploy returns (%.0f ms) with no error out of it"):format(r.ms), r.ok, r.err)
chk("R8 the failure is said", note(ERROR, "binary upload to real failed"), said())
chk("R8 the old backend stays", read_file(bin) == "OLD\n")
local gone = vim.wait(8000, function() return #up_left(h .. "/.local/bin") == 0 end, 50)
chk("R8 nothing is left beside it", gone, table.concat(up_left(h .. "/.local/bin"), " "))

io.write(fails == 0 and "ALL REAL SSH CHECKS PASSED\n" or ("REAL SSH: " .. fails .. " CHECK(S) FAILED\n"))
io.stdout:flush()
vim.cmd("cquit " .. (fails == 0 and 0 or 1))
LUA

JNV_RS_WORK="$WORK" JNV_RS_BIN="$BIN" JNV_RS_CP="$CP" JNV_RS_MASTER="$MASTER_PID" JNV_RS_TAG="$TAG" JNV_RS_ASSET="$ASSET" \
  PATH="$WORK/bin:$PATH" perl -e 'alarm 180; exec @ARGV' nvim --clean --headless -l "$WORK/drive.lua" 2>&1
rc=$?
[ "$rc" -eq 0 ] || echo "FAIL deploy real ssh: the run ended with exit $rc"
exit "$rc"
