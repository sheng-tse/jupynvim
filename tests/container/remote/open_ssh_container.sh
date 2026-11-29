#!/usr/bin/env bash
# Opens remote notebooks over real ssh to a container behind a slow link, and
# times them.
#
# A proof harness for the remote open (nothing of the suite runs it): the
# remote is a Debian container (python:3.12-slim with openssh-server and
# ipykernel, built here) on 127.0.0.1, reached with a key and a known-hosts
# file made in the run dir (never ~/.ssh) and an ssh ControlMaster, with
# `tc netem` giving the link 50 ms each way. The linux backend it runs is the
# aarch64 one built from this tree and uploaded by the plugin's own verify.
#
#   10 warm opens (the backend of the profile is running; one untimed open
#                  first) and 3 cold ones (a new editor each: the backend is
#                  started over ssh by the open)
#
# Judged: the placeholder (the notebook's own buffer holding the line that
# says what is opened) is there at a median of at most 200 ms after the
# :edit; the notebook is filled, warm, at a median of at most 200 ms plus the
# median ping round trip of the link plus 50 ms. The cold numbers are
# printed. The table and the verdict go to stdout; the exit code is the
# verdict. Needs docker and a built aarch64-unknown-linux-musl backend:
#
#   cd core && cargo zigbuild --release --target aarch64-unknown-linux-musl --package jupynvim-core
#   bash tests/container/remote/open_ssh_container.sh
#
# JNV_CONTAINER_KEEP_IMAGE=1 keeps the image for the next run.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
source "$ROOT/tests/lib/suite/test_env.sh"
type -P docker >/dev/null 2>&1 || { echo "SKIP $(basename "$0"): no docker"; exit 0; }
docker info >/dev/null 2>&1 || { echo "SKIP $(basename "$0"): the docker daemon is not running"; exit 0; }
BIN_LINUX="$ROOT/core/target/aarch64-unknown-linux-musl/release/jupynvim-core"
[ -x "$BIN_LINUX" ] || { echo "SKIP $(basename "$0"): build $BIN_LINUX first"; exit 0; }
[ -x "$ROOT/core/target/release/jupynvim-core" ] || { echo "SKIP $(basename "$0"): build core first"; exit 0; }
case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in
  aarch64|arm64) ;;
  *) echo "SKIP $(basename "$0"): the docker daemon is not arm64 (the backend uploaded is aarch64)"; exit 0 ;;
esac

WARM=10 COLD=3 BUDGET_PLACEHOLDER=200 BUDGET_EXTRA=50
NAME="jnv-w2fo-$$"
IMAGE="jnv-w2fo-sshd"
RUN="$JNV_RUN_ROOT/ssh-container"
mkdir -p "$RUN/nb"
# A unix socket's path is at most 104 bytes and ssh adds 17 to the master's
# while it makes it, which the run dir's own path (macOS puts it deep in
# /var/folders) leaves no room for. The editor is run in the run dir with a
# relative XDG_CACHE_HOME, and finds its control socket, as the master
# connection below is made, at the short relative path
# c/nvim/jupynvim/cm-ct (the plugin makes it <cache>/jupynvim/cm-<alias>).
mkdir -p "$RUN/c/nvim/jupynvim"
CP="c/nvim/jupynvim/cm-ct"
KEY="$RUN/key" KNOWN="$RUN/known_hosts" OUT="$RUN/opens.txt"

MASTER_UP=0
cleanup() {
  [ "$MASTER_UP" = 1 ] && (cd "$RUN" && ssh -O exit -o "ControlPath=$CP" root@127.0.0.1 >/dev/null 2>&1)
  docker stop -t 1 "$NAME" >/dev/null 2>&1
  [ "${JNV_CONTAINER_KEEP_IMAGE:-}" = 1 ] || docker rmi "$IMAGE" >/dev/null 2>&1
}
jnv_on_exit cleanup

# ── the image ───────────────────────────────────────────────────────────
mkdir -p "$RUN/image"
cat > "$RUN/image/Dockerfile" <<'DOCKER'
FROM python:3.12-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssh-server iproute2 iputils-ping \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir ipykernel \
 && python -m ipykernel install --sys-prefix \
 && mkdir -p /run/sshd /root/.ssh /root/nb && chmod 700 /root/.ssh && ssh-keygen -A \
 && printf '%s\n' 'PermitRootLogin prohibit-password' 'PasswordAuthentication no' 'StrictModes no' \
      'SetEnv PATH=/usr/local/bin:/usr/bin:/bin' 'ClientAliveInterval 30' >> /etc/ssh/sshd_config
COPY entry.sh /entry.sh
RUN chmod +x /entry.sh
ENTRYPOINT ["/entry.sh"]
DOCKER
# the link: 50 ms on what leaves the container and 50 ms on what comes in
# (an ifb device carries the incoming half); where the kernel has no ifb the
# whole 100 ms goes on what leaves, the same round trip
cat > "$RUN/image/entry.sh" <<'ENTRY'
#!/bin/sh
MODE=none
if tc qdisc add dev eth0 root netem delay 50ms 2>/dev/null; then
  MODE=egress-50ms
  if ip link add ifb0 type ifb 2>/dev/null && ip link set ifb0 up \
     && tc qdisc add dev eth0 handle ffff: ingress \
     && tc filter add dev eth0 parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb0 \
     && tc qdisc add dev ifb0 root netem delay 50ms; then
    MODE=both-50ms
  else
    tc qdisc replace dev eth0 root netem delay 100ms
    MODE=egress-100ms
  fi
fi
echo "$MODE" > /run/netem-mode
exec /usr/sbin/sshd -D -e
ENTRY
echo "building the image $IMAGE ..."
perl -e 'alarm 1200; exec @ARGV' docker build -q -t "$IMAGE" "$RUN/image" > "$RUN/build.log" 2>&1 \
  || { echo "FAIL the image did not build"; tail -5 "$RUN/build.log"; exit 1; }

# ── the container and its keys ──────────────────────────────────────────
ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C jnv-w2fo >/dev/null
docker run -d --rm --name "$NAME" --cap-add NET_ADMIN -p 127.0.0.1::22 "$IMAGE" >/dev/null \
  || { echo "FAIL the container did not start"; exit 1; }
docker exec -i "$NAME" sh -c 'cat > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys' < "$KEY.pub"
PORT="$(docker port "$NAME" 22/tcp | head -1 | sed 's/.*://')"
ssh_ready() { ssh-keyscan -p "$PORT" 127.0.0.1 > "$KNOWN" 2>/dev/null && [ -s "$KNOWN" ]; }
up=0
for _ in $(seq 1 150); do ssh_ready && { up=1; break; }; sleep 0.2; done
[ "$up" = 1 ] || { echo "FAIL sshd did not come up"; docker logs "$NAME" | tail -5; exit 1; }
NETEM="$(docker exec "$NAME" cat /run/netem-mode 2>/dev/null)"
SSHO=(-p "$PORT" -i "$KEY" -o IdentitiesOnly=yes -o "UserKnownHostsFile=$KNOWN" -o StrictHostKeyChecking=yes -o BatchMode=yes)
ssh ${SSHO[@]+"${SSHO[@]}"} root@127.0.0.1 true || { echo "FAIL ssh to the container does not work"; exit 1; }

# the link's round trip: ping from the container to its gateway (what it
# sends is delayed by the link, and what it gets back too)
GW="$(docker exec "$NAME" sh -c "ip route | awk '/default/ {print \$3}'")"
PING_MS="$(docker exec "$NAME" ping -c 15 -i 0.2 -q "$GW" 2>/dev/null | awk -F'[/ =]+' '/min\/avg\/max/ {print $0}')"
PING_RAW="$(docker exec "$NAME" ping -c 15 -i 0.2 "$GW" 2>/dev/null | sed -n 's/.*time=\([0-9.]*\) ms.*/\1/p' | sort -n)"
PING_MEDIAN="$(printf '%s\n' "$PING_RAW" | awk '{a[NR]=$1} END {if (NR) printf "%.1f", a[int((NR + 1) / 2)]}')"
[ -n "$PING_MEDIAN" ] || { echo "FAIL no ping answer from the gateway $GW"; exit 1; }

# ── the notebooks ───────────────────────────────────────────────────────
python3 - "$RUN/nb" $((WARM + COLD + 3)) <<'PY'
import json, sys
d, n = sys.argv[1], int(sys.argv[2])
for i in range(n):
    cells = [{"cell_type": "markdown", "id": "m%d" % j, "metadata": {}, "source": "# Notebook %d, section %d\n\nSome text." % (i, j)}
             for j in range(3)]
    cells += [{"cell_type": "code", "id": "c%d" % j, "metadata": {}, "execution_count": 1,
               "source": "x = %d\nprint(x)" % j, "outputs": [{"output_type": "stream", "name": "stdout", "text": "%d\n" % j}]}
              for j in range(5)]
    json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
               "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}},
              open("%s/n%02d.ipynb" % (d, i), "w"))
PY
docker cp "$RUN/nb/." "$NAME:/root/nb/" >/dev/null || { echo "FAIL the notebooks were not copied"; exit 1; }

# ── the master connection and the probe's environment ───────────────────
(cd "$RUN" && ssh ${SSHO[@]+"${SSHO[@]}"} -fN -o ControlMaster=yes -o "ControlPath=$CP" -o ControlPersist=30m root@127.0.0.1) \
  || { echo "FAIL the ssh master did not start"; exit 1; }
MASTER_UP=1
probe() {   # probe MODE WARMUP PATH...
  local mode="$1" warmup="$2"; shift 2
  local list; list="$(printf '%s\n' "$@")"
  (cd "$RUN" && XDG_CACHE_HOME=c CT_ROOT="$ROOT" CT_PORT="$PORT" CT_KEY="$KEY" CT_KNOWN="$KNOWN" CT_BIN="$BIN_LINUX" \
    CT_MODE="$mode" CT_WARMUP="$warmup" CT_PATHS="$list" CT_OUT="$OUT" \
    perl -e 'alarm 600; exec @ARGV' nvim --headless -u NONE -i NONE -c "luafile $ROOT/tests/lib/remote/container_open_probe.lua" \
      -c 'cquit 3' 2>> "$RUN/probe.err")
}
nbpath() { printf '/root/nb/n%02d.ipynb' "$1"; }

# the first open deploys the backend: the plugin's own verify uploads it
echo "deploying and warming up ..."
t0=$(perl -MTime::HiRes=time -e 'printf "%.0f", time*1000')
probe deploy 1 "$(nbpath 0)" "$(nbpath 1)"
t1=$(perl -MTime::HiRes=time -e 'printf "%.0f", time*1000')
DEPLOY_MS=$((t1 - t0))

# warm: one editor, the backend running, one untimed open first
paths=(); for i in $(seq 2 $((WARM + 1))); do paths+=("$(nbpath $i)"); done
probe warm 1 "$(nbpath 2)" ${paths[@]+"${paths[@]}"}
# cold: a new editor each, the backend started by the open
for i in $(seq 1 "$COLD"); do probe cold 0 "$(nbpath $((WARM + 2 + i)))"; done

# ── the table ───────────────────────────────────────────────────────────
echo
echo "link: netem $NETEM, median ping round trip ${PING_MEDIAN} ms to the gateway ($GW)"
echo "first open of the run, backend uploaded and started (not judged): ${DEPLOY_MS} ms for two opens and the editor's start"
echo
printf '%-5s %-28s %12s %10s %10s\n' mode notebook placeholder filled kernel
grep '^open' "$OUT" | grep -v ' deploy ' | while read -r _ mode path ph fi ke; do
  printf '%-5s %-28s %12s %10s %10s\n' "$mode" "$path" "${ph#placeholder=}" "${fi#filled=}" "${ke#kernel=}"
done
echo
median() { sort -n | awk '{a[NR]=$1} END {if (NR) printf "%.1f", a[int((NR + 1) / 2)]; else print "none"}'; }
col() { grep "^open $1 " "$OUT" | sed -n "s/.* $2=\([0-9.]*\).*/\1/p"; }
W_PH="$(col warm placeholder | median)"; W_FI="$(col warm filled | median)"
C_PH="$(col cold placeholder | median)"; C_FI="$(col cold filled | median)"
ALL_PH="$( (col warm placeholder; col cold placeholder) | median)"
LIMIT="$(awk -v p="$PING_MEDIAN" -v e="$BUDGET_PLACEHOLDER" -v x="$BUDGET_EXTRA" 'BEGIN {printf "%.1f", e + p + x}')"
echo "warm ($WARM opens):  placeholder median $W_PH ms, filled median $W_FI ms"
echo "cold ($COLD opens):  placeholder median $C_PH ms, filled median $C_FI ms (not judged)"
FAILS=0
verdict() { if awk -v a="$1" -v b="$2" 'BEGIN {exit !(a != "none" && a + 0 <= b + 0)}'; then echo "ok   $3"; else echo "FAIL $3"; FAILS=$((FAILS + 1)); fi; }
verdict "$ALL_PH" "$BUDGET_PLACEHOLDER" "the placeholder is up at a median of $ALL_PH ms (at most $BUDGET_PLACEHOLDER ms), warm and cold"
verdict "$W_FI" "$LIMIT" "the warm notebook is filled at a median of $W_FI ms (at most $BUDGET_PLACEHOLDER + ping ${PING_MEDIAN} + $BUDGET_EXTRA = $LIMIT ms)"
n_warm="$(col warm filled | grep -c .)"; n_cold="$(col cold filled | grep -c .)"
if [ "$n_warm" -eq "$WARM" ] && [ "$n_cold" -eq "$COLD" ]; then echo "ok   every open came through ($n_warm warm, $n_cold cold)"; else echo "FAIL not every open came through ($n_warm warm of $WARM, $n_cold cold of $COLD)"; FAILS=$((FAILS + 1)); fi
grep -q '^notify: ' "$RUN/probe.err" 2>/dev/null && { echo "notices the plugin said:"; sort "$RUN/probe.err" | uniq -c | head -8; }
[ "$FAILS" -eq 0 ] && echo "remote open over ssh: ALL OK" || echo "remote open over ssh: $FAILS FAILED"
exit $((FAILS > 0))
