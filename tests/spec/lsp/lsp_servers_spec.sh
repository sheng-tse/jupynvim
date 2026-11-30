#!/usr/bin/env bash
# The seven real language servers on a notebook: what the fake servers of the
# other lsp specs cannot show. One run of the matrix (tests/lib/lsp/matrix.lua,
# checks C1 to C11 of tests/fixtures/lsp/notebooks) per server, strict, each in
# a Neovim of its own started in a generated foreign checkout and under a
# 600 s alarm (held at the machine factor):
#
#   pyright, basedpyright, pylsp, ruff, ty, julials, r_language_server
#
# plus julials once more with MATRIX_LOOSE=1 (the notebook outside the kernel's
# project, so only the plugin's hand-over of the kernel's project can make the
# server know it), plus the guard of the notebook-mode tables: probe_modes.py
# drives the five Python servers over stdio, in the notebook protocol and as
# one text document, and this spec derives from its answers by the rule of the
# plan (F4) which servers belong in TEXT_MODE and NO_CELL_PULL of
# lua/jupynvim/lsp/bridge.lua, and fails when the tables of the plugin are not
# those sets for the pinned versions.
#
#   JUPYNVIM_TEST_LSP_ENV=<dir> bash tests/spec/lsp/lsp_servers_spec.sh
#
#   JUPYNVIM_TEST_LSP_ENV  the folder bash tests/lib/lsp/provision.sh made. Unset,
#                          or a server missing there: that server prints
#                          SKIP <server>: ... and is not run (a skip is no pass
#                          of anything; the line says why)
#   JNV_LSP_SERVERS        a space or comma list of the servers to run (default:
#                          all seven, with the loose julials run and the guard).
#                          The guard runs when a Python server is in the list.
#                          For a run by hand; the suite sets nothing
#   JNV_LSP_TREE           the plugin tree to test (default: this repo): the
#                          matrix runs load their plugin from it and the guard
#                          reads its lua/jupynvim/lsp/bridge.lua. For a run on
#                          the tree before a change, or on a changed copy of
#                          bridge.lua (the proof that the guard can fail)
#
# A run takes the time of the slowest server (all runs go at once, each in a
# Neovim, a private home and a run folder of its own). It prints its wall time
# against the budget B7 of the plan, 780 s on this machine (held at the machine
# factor). Beside other sections of a parallel suite (JNV_SECTION_QUIET names a file, given by
# tests/lib/suite/sections.sh) a run over the limit is not judged: the spec
# names it in that file and ends 0, so the suite runs it again alone, where the
# load rule decides (over the limit it fails only when the 1-minute load average
# before and after was at most the CPU count, else it is reported UNDECIDED and
# passed). JNV_COALESCE_FORCE_OVER=1 makes the run read as over its limit (the
# test of this rule only). Exit 0 when nothing failed, 1 on any FAIL.
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"
ROOT="$JNV_REPO"
cd "$ROOT" || exit 1
# The machine factor of the run (tests/lib/suite/machine_factor.sh): the matrix and the probe hold the ceilings of
# their waits at it, and so is the cap of a run and the budget B7 here (a run on the clamped 3 vCPU macOS VM of CI,
# x4.1, takes what 600 s would bound on the Mac the numbers were set on many times over).
source "$JNV_REPO/tests/lib/suite/machine_factor.sh"
jnv_machine_factor

LSP_ENV="${JUPYNVIM_TEST_LSP_ENV:-}"
TREE="${JNV_LSP_TREE:-$ROOT}"
QUIET_FILE="${JNV_SECTION_QUIET:-}"
FORCE_OVER="${JNV_COALESCE_FORCE_OVER:-}"
ALL_SERVERS="pyright basedpyright pylsp ruff ty julials r_language_server"
PY_SERVERS="pyright basedpyright pylsp ruff ty"
CAP="$(jnv_mf_scale 600)"     # seconds one run may take (the matrix's own hard stop comes first), held at the factor
BUDGET="$(jnv_mf_scale 780)"  # B7, seconds, held at the factor
CHECKS="C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11"

WANT="${JNV_LSP_SERVERS:-$ALL_SERVERS}"
WANT=" ${WANT//,/ } "

fails=0
chk() {
  if [ "$2" = 0 ]; then
    echo "  ok $1"
  else
    echo "FAIL $1${3:+  -- $3}"
    fails=$((fails + 1))
  fi
}
wanted() { case "$WANT" in *" $1 "*) return 0 ;; esac; return 1; }

D="$(mktemp -d "$TMPDIR/lsp_servers.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
T0=$(date +%s)
load1() { python3 -I -c 'import os; print("%.1f" % os.getloadavg()[0])' 2>/dev/null || echo 0; }
cpus() { python3 -I -c 'import os; print(os.cpu_count() or 1)' 2>/dev/null || echo 1; }
LOAD_BEFORE="$(load1)"

if [ -z "$LSP_ENV" ] || [ ! -d "$LSP_ENV" ]; then
  why="JUPYNVIM_TEST_LSP_ENV is not set (bash tests/lib/lsp/provision.sh <dir> makes the folder)"
  [ -n "$LSP_ENV" ] && why="$LSP_ENV is no folder (bash tests/lib/lsp/provision.sh <dir> makes it)"
  for s in $ALL_SERVERS; do wanted "$s" && echo "SKIP $s: $why"; done
  wanted julials && echo "SKIP julials-loose: $why"
  echo "SKIP probe_modes: $why"
  echo "lsp_servers_spec: nothing was run, 0 failed"
  exit 0
fi
LSP_ENV="$(cd "$LSP_ENV" && pwd -P)"
echo "lsp_servers_spec: $(nvim --version | head -1), servers from $LSP_ENV"

# start_matrix LABEL SERVER [NAME=VALUE...]: one matrix run in the background,
# its output in $D/LABEL.out and its status in $D/LABEL.rc. Each Neovim has a
# state folder of its own ($D/LABEL.state): the runs start at once, and two
# Neovims that make the same new undo folder together can fail
# ("E5003: Unable to create directory ... file already exists"), which breaks
# the open of the notebook (the plugin asks undofile() for it).
PIDS=""
start_matrix() {
  local label="$1" server="$2"
  shift 2
  (
    env MATRIX_ENV="$LSP_ENV" MATRIX_SERVER="$server" MATRIX_STRICT=1 MATRIX_OUT="$D/$label.log" MATRIX_TREE="$TREE" \
      XDG_STATE_HOME="$D/$label.state" \
      MATRIX_HARD_TIMEOUT=$((CAP - 40)) "$@" \
      perl -e 'alarm shift; exec @ARGV' "$CAP" \
      nvim --headless -u NONE -i NONE -c "luafile $ROOT/tests/lib/lsp/matrix.lua" -c 'cquit 3' \
      > "$D/$label.out" 2>&1
    echo "$?" > "$D/$label.rc"
  ) &
  PIDS="$PIDS $!"
}

# the runs, the slowest first
for s in julials r_language_server pyright basedpyright pylsp ruff ty; do
  wanted "$s" && start_matrix "$s" "$s"
done
wanted julials && start_matrix julials-loose julials MATRIX_LOOSE=1

PROBE_RAN=0
for s in $PY_SERVERS; do wanted "$s" && PROBE_RAN=1; done
if [ "$PROBE_RAN" = 1 ]; then
  probe_servers=""
  for s in $PY_SERVERS; do wanted "$s" && probe_servers="${probe_servers:+$probe_servers,}$s"; done
  (
    perl -e 'alarm shift; exec @ARGV' "$CAP" \
      python3 -I "$ROOT/tests/lib/lsp/probe_modes.py" "$LSP_ENV" --servers "$probe_servers" \
      --modes text,nb-push,nb-pull > "$D/probe.out" 2>&1
    echo "$?" > "$D/probe.rc"
  ) &
  PIDS="$PIDS $!"
fi

for p in $PIDS; do wait "$p"; done
RUNS_END=$(date +%s)

# judge_matrix LABEL SERVER: print the run's checks, one verdict line
judge_matrix() {
  local label="$1" server="$2" out="$D/$1.out" rc id n bad=0 detail=""
  rc="$(cat "$D/$label.rc" 2>/dev/null || echo missing)"
  if grep -q "^SKIP $server" "$out" 2>/dev/null; then
    echo "SKIP $label: $(grep "^SKIP $server" "$out" | head -1 | cut -d' ' -f3-)"
    return
  fi
  grep -E '^(CHECK|DONE|FATAL) ' "$out" | cut -c1-240 | sed "s/^/    [$label] /"
  if grep -q '^FATAL ' "$out"; then detail="$detail the run hit its hard stop;"; bad=1; fi
  grep -q "^DONE $server " "$out" || { detail="$detail no DONE line (the run did not finish);"; bad=1; }
  n="$(grep -c "^CHECK $server .* FAIL " "$out")"
  [ "$n" = 0 ] || { detail="$detail $n check(s) FAIL;"; bad=1; }
  for id in $CHECKS; do
    n="$(grep -c "^CHECK $server $id " "$out")"
    [ "$n" = 1 ] || { detail="$detail $id printed $n times (want 1);"; bad=1; }
  done
  [ "$rc" = 0 ] || { detail="$detail exit status $rc;"; bad=1; }
  [ "$bad" = 0 ]; chk "real $label: C1 to C11, strict" $? "${detail# } output: $out"
  # a failed run's output is kept for whoever reads the log
  if [ "$bad" != 0 ]; then tail -40 "$out" | cut -c1-240 | sed "s/^/    [$label tail] /"; fi
}

for s in julials julials-loose r_language_server pyright basedpyright pylsp ruff ty; do
  case "$s" in julials-loose) w=julials ;; *) w="$s" ;; esac
  wanted "$w" || continue
  judge_matrix "$s" "$w"
done

# the guard of the notebook-mode tables
if [ "$PROBE_RAN" = 1 ] && ! grep -q '^PROBE ' "$D/probe.out" 2>/dev/null && grep -q '^SKIP ' "$D/probe.out" 2>/dev/null; then
  echo "SKIP probe_modes: no Python server is provisioned in $LSP_ENV"
elif [ "$PROBE_RAN" = 1 ]; then
  prc="$(cat "$D/probe.rc" 2>/dev/null || echo missing)"
  tables="$(perl -e 'alarm 60; exec @ARGV' nvim --headless -u NONE --cmd "set rtp^=$TREE" \
    -c 'lua local b = require("jupynvim.lsp.bridge"); local function keys(t) local k = {} for n in pairs(t) do k[#k + 1] = n end table.sort(k) return table.concat(k, ",") end; io.stdout:write("TEXT_MODE=" .. keys(b.TEXT_MODE) .. "\nNO_CELL_PULL=" .. keys(b.NO_CELL_PULL) .. "\n")' \
    -c 'qa!' 2>&1)"
  echo "$tables" > "$D/tables.out"
  [ "$prc" = 0 ]; chk "probe_modes.py ran to its end" $? "exit status $prc; output: $D/probe.out"
  verdict="$(python3 -I - "$D/probe.out" "$D/tables.out" <<'PY'
import re
import sys

probe, tables = sys.argv[1], sys.argv[2]
CHECKS = ["C%d" % i for i in range(1, 9)]
res = {}
seen = []
for line in open(probe, errors="replace"):
    m = re.match(r"PROBE (\S+) (\S+) (C\d+) (ok|FAIL|n/a)\b", line)
    if m:
        res[(m.group(1), m.group(2), m.group(3))] = m.group(4)
        if m.group(1) not in seen:
            seen.append(m.group(1))

# a server that advertises no notebookDocumentSync answers n/a in nb-push: text only by capability
capable = [s for s in seen if any(res.get((s, "nb-push", c), "n/a") != "n/a" for c in CHECKS)]
text_mode, no_cell_pull, why = set(), set(), []
for s in capable:
    # TEXT_MODE: a notebook-mode check fails that the text mode (the code view) passes.
    # The raw text mode's C8 is the report on a cell's last value, which the plugin drops.
    for c in CHECKS:
        text_ok = res.get((s, "text", c), "n/a") != "FAIL" or c == "C8"
        if res.get((s, "nb-push", c)) == "FAIL" and text_ok:
            text_mode.add(s)
            why.append("TEXT_MODE %s: %s fails in nb-push and passes in text" % (s, c))
            break
    # NO_CELL_PULL: a check the server passes with push fails when it is pulled per cell
    for c in CHECKS:
        if res.get((s, "nb-push", c)) == "ok" and res.get((s, "nb-pull", c)) == "FAIL":
            no_cell_pull.add(s)
            why.append("NO_CELL_PULL %s: %s ok in nb-push, FAIL in nb-pull" % (s, c))
            break

plugin = {}
for line in open(tables):
    m = re.match(r"(TEXT_MODE|NO_CELL_PULL)=(.*)$", line.strip())
    if m:
        plugin[m.group(1)] = set(x for x in m.group(2).split(",") if x)

bad = []
if not seen:
    bad.append("probe_modes.py printed no PROBE line")
if len(plugin) != 2:
    bad.append("the plugin's tables could not be read: %r" % open(tables).read()[-200:])
else:
    # only servers the probe drove can be judged
    # (when every Python server was driven the table must hold no other name either)
    full = set(["pyright", "basedpyright", "pylsp", "ruff", "ty"]) <= set(seen)
    for name, derived in (("TEXT_MODE", text_mode), ("NO_CELL_PULL", no_cell_pull)):
        have = plugin[name] if full else plugin[name] & set(seen)
        if have != derived:
            bad.append("%s of lua/jupynvim/lsp/bridge.lua is {%s}, the probes of the pinned versions give {%s}"
                       % (name, ",".join(sorted(have)), ",".join(sorted(derived))))
print("capable=%s" % ",".join(capable))
print("TEXT_MODE=%s" % ",".join(sorted(text_mode)))
print("NO_CELL_PULL=%s" % ",".join(sorted(no_cell_pull)))
for w in why:
    print("why %s" % w)
print("RESULT " + ("; ".join(bad) if bad else "ok"))
sys.exit(1 if bad else 0)
PY
  )"
  vrc=$?
  echo "$verdict" | grep -v '^RESULT' | sed 's/^/    [probe_modes] /'
  [ "$vrc" = 0 ]; chk "TEXT_MODE and NO_CELL_PULL are what the probes of the pinned versions give" $? "$(echo "$verdict" | grep '^RESULT' | cut -c8-)"
fi

# B7
RUNS_AT=$(date +%s)
WALL=$((RUNS_AT - T0))
LOAD_AFTER="$(load1)"
NCPU="$(cpus)"
echo "lsp_servers_spec: wall time $WALL s (budget B7 $BUDGET s$(jnv_mf_note); the runs $((RUNS_END - T0)) s); load $LOAD_BEFORE/$LOAD_AFTER on $NCPU CPUs"
over=0
[ "$WALL" -gt "$BUDGET" ] && over=1
[ -n "$FORCE_OVER" ] && over=1
if [ "$over" = 1 ]; then
  if [ -n "$QUIET_FILE" ]; then
    echo "  DEFERRED beside other sections (run again alone): B7 wall time $WALL s > $BUDGET s${FORCE_OVER:+ (JNV_COALESCE_FORCE_OVER=1)} (load $LOAD_BEFORE/$LOAD_AFTER on $NCPU CPUs)"
    echo "B7 wall time $WALL s over $BUDGET s" >> "$QUIET_FILE"
  elif python3 -I -c "import sys; sys.exit(0 if float('$LOAD_BEFORE') <= $NCPU and float('$LOAD_AFTER') <= $NCPU else 1)"; then
    chk "B7 wall time $WALL s <= $BUDGET s" 1 "load $LOAD_BEFORE/$LOAD_AFTER on $NCPU CPUs"
  else
    echo "  UNDECIDED B7 wall time $WALL s > $BUDGET s: load $LOAD_BEFORE/$LOAD_AFTER on $NCPU CPUs is above the CPU count, measure again"
  fi
else
  chk "B7 wall time $WALL s <= $BUDGET s" 0
fi

echo "lsp_servers_spec: $fails failed"
[ "$fails" = 0 ]
