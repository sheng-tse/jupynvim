#!/usr/bin/env bash
# The remote deploy's two commands on a real Linux remote: a python:3.6
# container (Debian 11, dash as /bin/sh, OpenSSH 8.4p1) with no network.
# A headless nvim builds each case's commands with the plugin's own
# J._deploy_cmd, J._probe_cmd and J._build_ssh_cmd, for a 12 MiB file signed
# with a throwaway release key that a plugin dir of this run lists; each
# runs through docker exec under the remote's /bin/sh -c, as sshd runs a
# command, with the file on its stdin and a home of its own per case that
# holds an old backend (OLD). The upload writes the path the probe found
# (each case's own, /root/<case>/.local/bin/jupynvim-core). L1 runs once
# more under /bin/bash -c.
#
#   L1  the signed file: "ok signature", the file in place byte for byte,
#       executable, with its marker; and from the container's own disk,
#       within 0.5 s by the container's clock (B5; five times that at a
#       1-minute load over 8)
#   L2  an upload cut after 4096 bytes: refused as damaged
#   L3  a signature by another key: refused, with ssh-keygen's reason
#   L4  a signature for another tag: refused
#   L5  an ssh-keygen too old for -Y first on PATH: "ok checksum ..."
#   L6  no ssh-keygen on PATH: "ok checksum ..."
#   L7  neither sha256sum nor shasum on PATH: refused
#   L8  the probe after L1: Linux and the container's uname -m, the path
#       core_path resolves to there, then the marker
#   L9  a build of your own (unsigned): "ok unsigned", the file in place
#   L10 core_path expanded once by the container's dash, under /bin/sh and
#       /bin/bash as the login shell, in the C and the C.UTF-8 locale:
#       ${SCRATCH:-$HOME} with SCRATCH unset and set, ${A:-${B}/x}, ~root/,
#       $WORKé and a space; ${NOPE:?unset} prints no path; ~jnvé/, a user
#       whose name is not ASCII (in the container's /etc/passwd), is that
#       user's home, by sh's own tilde expansion of the name as written;
#       ${SCRATCH:-~}/bin with SCRATCH unset is $HOME/bin (the ~ the
#       expansion leaves is expanded as the login shell would); the spawn's
#       inline form (no probe) lands on the same file, and its slurm form
#       under a stand-in srun that sets SCRATCH runs the probed file
#   L11 core_path right under / (/jupynvim-core), a file that can run there,
#       for root, who can write /: under /bin/sh and /bin/bash the probe
#       prints no jnv-keep, so the upload goes, and lands there
#
# Every refusal (L2, L3, L4, L7) keeps the old binary and leaves nothing
# beside it. Not part of tests/run_all.sh: it needs docker and a local
# python:3.6 image (docker pull python:3.6). The container's name is this
# run's own (jnv-deploy-remote-<pid>-<random>), so two runs at once keep
# apart and a run never removes another's; it is removed when this script
# exits and stops by itself after 600 s.
#
#   bash tests/container/signing/deploy_remote.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
IMAGE=python:3.6
CT="jnv-deploy-remote-$$-$RANDOM"

type -P docker >/dev/null 2>&1 || { echo "FAIL deploy_remote: no docker"; exit 1; }
docker image inspect "$IMAGE" >/dev/null 2>&1 \
  || { echo "FAIL deploy_remote: no local $IMAGE image (docker pull $IMAGE)"; exit 1; }
type -P nvim >/dev/null 2>&1 || { echo "FAIL deploy_remote: no nvim on PATH"; exit 1; }

WORK="$(mktemp -d "$TMPDIR/jnv_linux.XXXXXX")" || { echo "FAIL deploy_remote: no work dir"; exit 1; }
jnv_on_exit "rm -rf '$WORK'"
FAILS=0
holds() {
  if eval "$2"; then echo "ok $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi
}

VERSION="$(sed -n 's/^version *= *"\([^"]*\)".*/\1/p' "$ROOT/core/Cargo.toml" | head -n 1)"
TAG="v$VERSION"
NS="jupynvim-release-$TAG"
sha_of() { local s; s="$(shasum -a 256 "$1" 2>/dev/null || sha256sum "$1")"; printf '%s' "${s%% *}"; }

# ── the keys, the file, its signatures ──────────────────
keygen() { env -u SSH_AUTH_SOCK ssh-keygen "$@"; }
keygen -q -t ed25519 -N '' -C jnv-test -f "$WORK/release" || { echo "FAIL deploy_remote: ssh-keygen could not make a key"; exit 1; }
keygen -q -t ed25519 -N '' -C jnv-test -f "$WORK/other" || { echo "FAIL deploy_remote: ssh-keygen could not make a key"; exit 1; }
mkdir -p "$WORK/plug/keys"
printf 'jupynvim-release %s jnv-test\n' "$(cut -d' ' -f1,2 "$WORK/release.pub")" > "$WORK/plug/keys/allowed_signers"
dd if=/dev/urandom of="$WORK/bin" bs=1048576 count=12 2>/dev/null
SHA="$(sha_of "$WORK/bin")"
[ "${#SHA}" = 64 ] || { echo "FAIL deploy_remote: no sha256 of the file"; exit 1; }
# sign KEY NAMESPACE OUT: a signature of the file
sign() { keygen -q -Y sign -f "$WORK/$1" -n "$2" < "$WORK/bin" > "$WORK/$3" && [ -s "$WORK/$3" ]; }
sign release "$NS" good.sig && sign other "$NS" otherkey.sig && sign release "jupynvim-release-v0.0.1" oldtag.sig \
  || { echo "FAIL deploy_remote: ssh-keygen could not sign"; exit 1; }

# ── the commands, as the plugin builds them ─────────────
cat > "$WORK/gen.lua" <<'LUA'
local root, out, plug, sha, tag = arg[1], arg[2], arg[3], arg[4], arg[5]
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local function put(name, text)
  local f = assert(io.open(out .. "/" .. name, "w")); f:write(text); f:close()
end
-- the path the probe resolved, per case: JNVCASE is the case's name
local core = "/root/JNVCASE/.local/bin/jupynvim-core"
-- each command to cmd-NAME, or why there is none to cmd-NAME.err
local function gen(name, fn)
  local ok, cmd, why = pcall(fn)
  if ok and type(cmd) == "string" then put("cmd-" .. name, cmd)
  else put("cmd-" .. name .. ".err", tostring(ok and why or cmd)) end
end
local J = require("jupynvim")
local function signed(sig)
  return function()
    return J._deploy_cmd(core, { sha = sha, source = "release", tag = tag, sig = out .. "/" .. sig }, plug)
  end
end
gen("good", signed("good.sig"))
gen("otherkey", signed("otherkey.sig"))
gen("oldtag", signed("oldtag.sig"))
gen("unsigned", function() return J._deploy_cmd(core, { sha = sha, source = "local" }, plug) end)
gen("probe", function() return J._probe_cmd("~/.local/bin/jupynvim-core") end)
-- L11: a core_path right under /, and its upload
gen("probe-root", function() return J._probe_cmd("/jupynvim-core") end)
gen("good-root", function()
  return J._deploy_cmd("/jupynvim-core", { sha = sha, source = "release", tag = tag, sig = out .. "/good.sig" }, plug)
end)
-- L10: the probe of each form, and the spawn's word for it with no probe
-- (inline) and after one (the path, single-quoted), with a stand-in srun
local forms = { "${SCRATCH:-$HOME}/bin/jupynvim-core", "${A:-${B}/x}/jupynvim-core", "~root/L10/jupynvim-core",
                "$WORKé/jupynvim-core", "~/my bin/jupynvim-core", "${NOPE:?unset}/x",
                "${SCRATCH:-~}/bin/jupynvim-core", "~jnvé/bin/jupynvim-core" }
for i, f in ipairs(forms) do
  gen("probe-" .. i, function() return J._probe_cmd(f) end)
  gen("inline-" .. i, function()
    local cmd = J._build_ssh_cmd({ host = "h", core_path = f, label = "l10-" .. i })
    return (cmd[#cmd]:gsub("^exec ", ""))
  end)
end
J._core_resolved = J._core_resolved or {}
J._core_resolved["l10"] = { host = "h", core_path = forms[1], path = "/root/L10/bin/jupynvim-core" }
gen("slurm-literal", function()
  local cmd = J._build_ssh_cmd({ host = "h", core_path = forms[1], label = "l10", slurm = "/root/L10/srun" })
  return cmd[#cmd]
end)
gen("slurm-inline", function()
  local cmd = J._build_ssh_cmd({ host = "h", core_path = forms[1], label = "l10-x", slurm = "/root/L10/srun" })
  return cmd[#cmd]
end)
LUA
nvim --headless -u NONE -l "$WORK/gen.lua" "$ROOT" "$WORK" "$WORK/plug" "$SHA" "$TAG" > "$WORK/gen.out" 2>&1 \
  || { echo "   the headless nvim failed:"; sed 's/^/   /' "$WORK/gen.out" | tail -n 5; }
# cmd NAME: the command, or nothing (and why on stderr)
cmd() {
  if [ -f "$WORK/cmd-$1" ]; then cat "$WORK/cmd-$1"; return 0; fi
  echo "   no $1 command: $(cat "$WORK/cmd-$1.err" 2>/dev/null || echo 'the headless nvim wrote none')" >&2
  return 1
}

# ── the container ───────────────────────────────────────
# removed on exit only once it is this run's: a name taken already is
# another's
docker run -d --rm --network none --name "$CT" "$IMAGE" sleep 600 >/dev/null \
  || { echo "FAIL deploy_remote: docker could not start $CT"; exit 1; }
jnv_on_exit "docker rm -f '$CT' >/dev/null 2>&1"
# in_ct SCRIPT [ARGS]: SCRIPT as root under the container's /bin/sh
in_ct() { local s="$1"; shift; docker exec "$CT" /bin/sh -c "$s" sh "$@"; }
echo "   remote: $(in_ct 'printf "%s, %s, /bin/sh is %s" "$(uname -m)" "$(ssh -V 2>&1)" "$(readlink -f /bin/sh)"')"
ARCH="$(in_ct 'uname -m')"
# home NAME: /root/NAME with the old backend (OLD) in place
home() {
  in_ct 'mkdir -p "/root/$1/.local/bin" && printf "OLD\n" > "/root/$1/.local/bin/jupynvim-core" && chmod 755 "/root/$1/.local/bin/jupynvim-core"' "$1"
}
# bindir NAME TOOL...: /root/NAME/bin, a PATH dir with every program of the
# container's PATH except TOOL...
bindir() {
  in_ct '
    n=$1; shift; d=/root/$n/bin; mkdir -p "$d"
    for p in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
      for f in "$p"/*; do
        b=${f##*/}; skip=
        for x in "$@"; do [ "$b" = "$x" ] && skip=1; done
        [ -n "$skip" ] || [ -e "$d/$b" ] || ln -s "$f" "$d/$b"
      done
    done' "$@"
}
DEFAULT_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# deploy NAME CMDNAME [SHELL] [PATH] [INPUT]: the upload of case NAME, as
# sshd runs it: the login shell -c with the command, the file on stdin;
# OUT is its stdout, ANSWER its jnv-deploy line
deploy() {
  local name="$1" c sh="${3:-/bin/sh}" path="${4:-$DEFAULT_PATH}" input="${5:-}"
  OUT=""; ANSWER=""
  c="$(cmd "$2")" || return 1
  c="${c//JNVCASE/$name}"
  if [ -n "$input" ]; then
    OUT="$(head -c "$input" "$WORK/bin" | docker exec -i -e HOME="/root/$name" -e PATH="$path" "$CT" "$sh" -c "$c" 2>"$WORK/err-$name")"
  else
    OUT="$(docker exec -i -e HOME="/root/$name" -e PATH="$path" "$CT" "$sh" -c "$c" < "$WORK/bin" 2>"$WORK/err-$name")"
  fi
  ANSWER="$(printf '%s\n' "$OUT" | grep '^jnv-deploy ' | tail -n 1)"
  echo "   $name: ${ANSWER:-no answer}$( [ -s "$WORK/err-$name" ] && printf ' (stderr: %s)' "$(tail -n 1 "$WORK/err-$name")")"
}
# the files in /root/NAME/.local/bin, one line
files_of() { in_ct 'cd "/root/$1/.local/bin" && ls -A | tr "\n" " "' "$1" | sed 's/ $//'; }
remote_sha() { in_ct 'sha256sum "$1" | cut -d" " -f1' "/root/$1/.local/bin/jupynvim-core"; }
marker_of() { in_ct 'cat "$1.sha256" 2>/dev/null' "/root/$1/.local/bin/jupynvim-core"; }
old_kept() { [ "$(in_ct 'cat "$1"' "/root/$1/.local/bin/jupynvim-core")" = OLD ] && [ "$(files_of "$1")" = jupynvim-core ]; }
# landed NAME: the file is in place byte for byte, executable, with its marker
# and nothing else beside it
landed() {
  [ "$(remote_sha "$1")" = "$SHA" ] && in_ct 'test -x "$1"' "/root/$1/.local/bin/jupynvim-core" \
    && [ "$(marker_of "$1")" = "$SHA" ] && [ "$(files_of "$1")" = "jupynvim-core jupynvim-core.sha256" ]
}

# ── the cases ───────────────────────────────────────────
echo "-- L1 the signed file"
home L1
t0="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"
deploy L1 good
t1="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"
dt_all="$(perl -e "printf '%.3f', $t1 - $t0")"
holds "L1 the remote verified the signature (${ANSWER:-no answer}; $dt_all s through docker exec)" \
  '[ "$ANSWER" = "jnv-deploy ok signature" ]'
holds "L1 the file is in place byte for byte, executable, with its marker, nothing else there ($(files_of L1))" 'landed L1'
# B5: the remote replacement of 12 MiB within 0.5 s, five times that at a
# 1-minute load over 8. Timed by the container's own clock, from the login
# shell's start to its answer, with the stream read from the container's
# own disk: docker's transport (its exec start, its stdin relay, which
# stalled for minutes once while another run started its container) is not
# the remote's work.
docker exec -i "$CT" /bin/sh -c 'cat > /root/upload.bin' < "$WORK/bin"
home L1t
times=""
if c="$(cmd good)"; then
  c="${c//JNVCASE/L1t}"
  times="$(docker exec -e HOME=/root/L1t -e PATH="$DEFAULT_PATH" -e JNV_CMD="$c" "$CT" /bin/sh -c \
    't0=$(date +%s.%N); /bin/sh -c "$JNV_CMD" < /root/upload.bin > /root/L1t.out 2> /root/L1t.err; t1=$(date +%s.%N); echo "$t0 $t1"')"
fi
TANSWER="$(in_ct 'grep "^jnv-deploy " /root/L1t.out | tail -n 1')"
echo "   L1t: ${TANSWER:-no answer} ($times)"
load1="$( (sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg) | tr -d '{}' | awk '{print $1}')"
lim="$(perl -e "print(($load1 > 8) ? 2.5 : 0.5)")"
dt="$(printf '%s\n' "$times" | perl -ne 'printf "%.3f", $2 - $1 if /^(\d+\.\d+) (\d+\.\d+)$/')"
holds "L1 the remote replaced 12 MiB in ${dt:-no time} s by its own clock (limit $lim s at load $load1)" \
  '[ -n "$dt" ] && [ "$TANSWER" = "jnv-deploy ok signature" ] && landed L1t && perl -e "exit !($dt <= $lim)"'
home L1b
deploy L1b good /bin/bash
holds "L1 under /bin/bash -c too (${ANSWER:-no answer})" '[ "$ANSWER" = "jnv-deploy ok signature" ] && landed L1b'

echo "-- L2 an upload cut after 4096 bytes"
home L2
deploy L2 good /bin/sh "$DEFAULT_PATH" 4096
holds "L2 refused as damaged (${ANSWER:-no answer})" \
  'case $ANSWER in "jnv-deploy fail the upload arrived damaged (sha256 "*")") true ;; *) false ;; esac'
holds "L2 the old binary stays and nothing is left beside it ($(files_of L2))" 'old_kept L2'

echo "-- L3 a signature by another key"
home L3
deploy L3 otherkey
# ssh-keygen says why on stdout here ("Could not verify signature."), with
# nothing on stderr; the answer carries that line
holds "L3 refused on its signature, with ssh-keygen's reason (${ANSWER:-no answer})" \
  '[ "$ANSWER" = "jnv-deploy fail signature: Could not verify signature." ]'
holds "L3 the old binary stays and nothing is left beside it ($(files_of L3))" 'old_kept L3'

echo "-- L4 a signature for another tag"
home L4
deploy L4 oldtag
holds "L4 refused on its signature (${ANSWER:-no answer})" \
  'case $ANSWER in "jnv-deploy fail signature: "?*) true ;; *) false ;; esac'
holds "L4 the old binary stays and nothing is left beside it ($(files_of L4))" 'old_kept L4'

echo "-- L5 an ssh-keygen too old for -Y"
home L5
in_ct 'mkdir -p /root/L5/old && printf "%s\n" "#!/bin/sh" "echo \"ssh-keygen: illegal option -- Y\" >&2" "exit 1" > /root/L5/old/ssh-keygen && chmod 755 /root/L5/old/ssh-keygen'
deploy L5 good /bin/sh "/root/L5/old:$DEFAULT_PATH"
holds "L5 the checksum alone, said so (${ANSWER:-no answer})" \
  '[ "$ANSWER" = "jnv-deploy ok checksum (ssh-keygen here cannot check signatures)" ] && landed L5'

echo "-- L6 no ssh-keygen"
home L6
bindir L6 ssh-keygen
holds "L6 the PATH dir has sha256sum and no ssh-keygen" \
  'in_ct "test -e /root/L6/bin/sha256sum && ! test -e /root/L6/bin/ssh-keygen"'
deploy L6 good /bin/sh /root/L6/bin
holds "L6 the checksum alone, said so (${ANSWER:-no answer})" \
  '[ "$ANSWER" = "jnv-deploy ok checksum (ssh-keygen here cannot check signatures)" ] && landed L6'

echo "-- L7 neither sha256sum nor shasum"
home L7
bindir L7 sha256sum shasum
holds "L7 the PATH dir has ssh-keygen and neither sha tool" \
  'in_ct "test -e /root/L7/bin/ssh-keygen && ! test -e /root/L7/bin/sha256sum && ! test -e /root/L7/bin/shasum"'
deploy L7 good /bin/sh /root/L7/bin
holds "L7 refused (${ANSWER:-no answer})" '[ "$ANSWER" = "jnv-deploy fail neither sha256sum nor shasum is here" ]'
holds "L7 the old binary stays and nothing is left beside it ($(files_of L7))" 'old_kept L7'

echo "-- L8 the probe after L1"
if c="$(cmd probe)"; then
  OUT="$(docker exec -e HOME=/root/L1 -e PATH="$DEFAULT_PATH" "$CT" /bin/sh -c "$c" < /dev/null)"
else
  OUT=""
fi
echo "   L8: $(printf '%s' "$OUT" | tr '\n' ' ')"
WANT="$(printf 'Linux %s\njnv-path /root/L1/.local/bin/jupynvim-core\njnv-sha %s' "$ARCH" "$SHA")"
holds "L8 the probe prints Linux and the container's arch ($ARCH), the path, then L1's marker" '[ -n "$ARCH" ] && [ "$OUT" = "$WANT" ]'

echo "-- L9 a build of your own"
home L9
deploy L9 unsigned
holds "L9 unsigned, checked by its sha256 (${ANSWER:-no answer})" '[ "$ANSWER" = "jnv-deploy ok unsigned" ] && landed L9'

echo "-- L10 core_path expanded once by the remote's sh"
in_ct 'mkdir -p /root/L10/other/bin /root/L10/bin && printf "#!/bin/sh\necho WRONG-BACKEND\n" > /root/L10/other/bin/jupynvim-core && printf "#!/bin/sh\necho THE-BACKEND\n" > /root/L10/bin/jupynvim-core && chmod 755 /root/L10/other/bin/jupynvim-core /root/L10/bin/jupynvim-core && printf "#!/bin/sh\nSCRATCH=/root/L10/other; export SCRATCH; exec \"\$@\"\n" > /root/L10/srun && chmod 755 /root/L10/srun'
# a user whose name is not ASCII, for form 8
in_ct 'printf "jnv\303\251:x:4242:4242::/root/L10u:/bin/sh\n" >> /etc/passwd'
# path_of CMDNAME SHELL LANG [SCRATCH]: what the command prints as jnv-path
# (or, for an inline spawn word, its printf of "$c") with HOME=/root/L10,
# WORK=/root/w, B=/root/b
path_of() {
  local c; c="$(cmd "$1")" || return 1
  c="${c/exec \"\$c\"/printf \"%s\\n\" \"\$c\"}"
  docker exec -e HOME=/root/L10 -e PATH="$DEFAULT_PATH" -e WORK=/root/w -e B=/root/b -e LANG="$3" -e LC_ALL="$3" \
    ${4:+-e SCRATCH="$4"} "$CT" "$2" -c "$c" 2>/dev/null | sed -n 's/^jnv-path //p; /^\//p' | head -n 1
}
for sh in /bin/sh /bin/bash; do
  for lang in C C.UTF-8; do
    for i in 1 2 3 4 5 6 7 8; do
      case $i in
        1) want=/root/L10/bin/jupynvim-core ;; 2) want=/root/b/x/jupynvim-core ;; 3) want=/root/L10/jupynvim-core ;;
        4) want="/root/wé/jupynvim-core" ;; 5) want="/root/L10/my bin/jupynvim-core" ;;
        7) want=/root/L10/bin/jupynvim-core ;; 8) want=/root/L10u/bin/jupynvim-core ;;
      esac
      if [ "$i" = 6 ]; then
        # ${NOPE:?unset}: the probe runs, names the OS, and its sh stops there
        out6=""
        if c="$(cmd probe-6)"; then
          out6="$(docker exec -e HOME=/root/L10 -e PATH="$DEFAULT_PATH" -e LANG="$lang" -e LC_ALL="$lang" "$CT" "$sh" -c "$c" 2>/dev/null)"
        fi
        holds "L10 $sh ($lang): form 6 probes to the OS and then no path ($(printf '%s' "$out6" | tr '\n' ' '))" \
          '[ "$(printf "%s\n" "$out6" | head -n 1 | cut -d" " -f1)" = Linux ] && ! printf "%s\n" "$out6" | grep -q "^jnv-path"'
        continue
      fi
      got="$(path_of "probe-$i" "$sh" "$lang")"
      holds "L10 $sh ($lang): form $i probes to $want (${got:-none})" '[ "$got" = "$want" ]'
      got="$(path_of "inline-$i" "$sh" "$lang")"
      holds "L10 $sh ($lang): form $i, the spawn with no probe lands there too (${got:-none})" '[ "$got" = "$want" ]'
    done
    got="$(path_of probe-1 "$sh" "$lang" /root/s)"
    holds "L10 $sh ($lang): with SCRATCH set the probe names \$SCRATCH/bin/jupynvim-core (${got:-none})" \
      '[ "$got" = /root/s/bin/jupynvim-core ]'
    for k in literal inline; do
      c="$(cmd "slurm-$k")" || c=false
      SOUT="$(docker exec -e HOME=/root/L10 -e PATH="$DEFAULT_PATH" -e LANG="$lang" -e LC_ALL="$lang" "$CT" "$sh" -c "$c" 2>&1)"
      eval "SOUT_$k=\$SOUT"
    done
    holds "L10 $sh ($lang): a slurm step that sets SCRATCH runs the probed file ($SOUT_literal), the inline form would not ($SOUT_inline)" \
      '[ "$SOUT_literal" = THE-BACKEND ] && [ "$SOUT_inline" = WRONG-BACKEND ]'
  done
done

echo "-- L11 core_path right under /, for root"
for sh in /bin/sh /bin/bash; do
  in_ct 'printf "OLD\n" > /jupynvim-core && chmod 755 /jupynvim-core && rm -f /jupynvim-core.sha256'
  OUT=""
  if c="$(cmd probe-root)"; then
    OUT="$(docker exec -e HOME=/root -e PATH="$DEFAULT_PATH" "$CT" "$sh" -c "$c" < /dev/null)"
  fi
  echo "   L11 $sh: $(printf '%s' "$OUT" | tr '\n' ' ')"
  WANT="$(printf 'Linux %s\njnv-path /jupynvim-core\njnv-sha ' "$ARCH")"
  holds "L11 $sh: root can write /, so the probe prints no jnv-keep, then the path and its (empty) marker" \
    '[ -n "$ARCH" ] && [ "$OUT" = "$WANT" ]'
  RANSWER=""
  if c="$(cmd good-root)"; then
    RANSWER="$(docker exec -i -e HOME=/root -e PATH="$DEFAULT_PATH" "$CT" "$sh" -c "$c" < "$WORK/bin" 2>/dev/null \
      | grep '^jnv-deploy ' | tail -n 1)"
  fi
  holds "L11 $sh: and the upload lands there (${RANSWER:-no answer})" \
    '[ "$RANSWER" = "jnv-deploy ok signature" ] && [ "$(in_ct "sha256sum /jupynvim-core | cut -d\" \" -f1")" = "$SHA" ]'
done

echo
if [ "$FAILS" -eq 0 ]; then echo "deploy remote: ALL OK"; else echo "deploy remote: $FAILS FAILED"; fi
exit $((FAILS > 0))
