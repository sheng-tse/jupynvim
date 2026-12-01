#!/usr/bin/env bash
# The whole suite with the tools tests/ci/provision.sh made, then a check that
# it really ran whole: tests/lib/screen/tmux.sh and the screen tests print SKIP and
# exit 0 when a tool is missing, which would pass here without testing a thing.
# With JNV_SUITE_PART=K/N (a CI job of each part) the suite runs part K of N
# (tests/run_all.sh reads the variable), its log is suite-partK.log and
# run_all.sh's exit status goes beside it in suite-partK.rc, one line, for the
# check of every part's log together (check_log.py --dir, the workflow's job
# whole); the check here is the part's own. Without it the log is suite.log, of
# the whole suite.
# The Julia and the R the language servers' env was made with are the PATH's
# (the specs that run the real Julia and R take PATH's); the oldest Neovim the
# plugin supports and that env are named for the specs that ask for them.
set -u
cd "$(dirname "$0")/../.." || exit 2
C="${JNV_CI_CACHE:-$HOME/.cache/jupynvim-ci}"
L="${JNV_CI_LOGS:-${RUNNER_TEMP:-$HOME}/jupynvim-ci-logs}"
mkdir -p "$L"
# R: on Linux the folder of the one the env recorded (Posit's /opt/R/<version>/bin
# holds R and Rscript alone); CRAN's installer for macOS links both into
# /usr/local/bin, and its own folder holds more (an fc-cache among them) that
# must not answer for the system's.
R_DIR=""
if [ "$(uname -s)" = Linux ]; then
  R_DIR="$(cat "$C/lsp/r/R" 2>/dev/null)"
  R_DIR="${R_DIR%/*}"
  # (none on a machine provision.sh found no R on and left alone, which it said: the R servers then skip, and the
  # log check fails the run; on a runner provision.sh fails first)
  [ -n "$R_DIR" ] && R_DIR="$R_DIR:" || echo "run_suite: no R is recorded in $C/lsp/r/R: the R language servers' cases do not run"
fi
export PATH="$C/nvim/bin:$C/tools-bin:$C/env/bin:$C/julia/bin:$R_DIR$PATH"
export JUPYNVIM_TEST_KERNEL_PYTHON="$C/env/bin/python" JUPYNVIM_TEST_TS_SITE="$C/site"
export JNV_NVIM_0115="$C/nvim-0.11.5/bin" JUPYNVIM_TEST_LSP_ENV="$C/lsp"
export JNV_SPEC_LOGS="$L/specs"
# On a GitHub runner (GITHUB_ACTIONS=true) a section that fails beside the others runs once more alone at the end of
# the run, and that run decides (JNV_SUITE_RERUN, tests/lib/suite/sections.sh): the summary names it FLAKY or FAIL. A
# run alone that a section asked for (its timing undecided beside the others) runs once more right away when it fails.
# Anywhere else nothing is run again; a JNV_SUITE_RERUN of the caller's is dropped. With one section at a time
# (JNV_JOBS=1, the workflow's macOS jobs) a section that fails runs once more right away, and that run decides
# (cargo test and the web engine run a failed case of theirs once more alone).
unset JNV_SUITE_RERUN
[ "${GITHUB_ACTIONS:-}" != true ] || export JNV_SUITE_RERUN=1
# On Linux the suite runs on an X display of its own (xvfb-run -a, from the
# xvfb provision.sh installs), as .github/workflows/web-engine.yml runs the
# engine suite: the web sections' engines there are fake, WebKitGTK and
# Chrome (core/web/tests/support/fixtures.rs), and WebKitGTK draws only in a
# desktop session.
display=()
[ "$(uname -s)" != Linux ] || display=(xvfb-run -a)
LOG="$L/suite.log"
PART="${JNV_SUITE_PART:-}"
[ -z "$PART" ] || LOG="$L/suite-part${PART%%/*}.log"
"${display[@]+"${display[@]}"}" bash tests/run_all.sh 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
[ -z "$PART" ] || echo "$rc" > "${LOG%.log}.rc"
python3 -I tests/ci/check_log.py "$LOG" "$rc"
