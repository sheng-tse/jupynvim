#!/usr/bin/env bash
# The whole suite with the tools tests/ci/provision.sh made, then a check that
# it really ran whole: tests/lib/screen/tmux.sh and the screen tests print SKIP and
# exit 0 when a tool is missing, which would pass here without testing a thing.
set -u
cd "$(dirname "$0")/../.." || exit 2
C="${JNV_CI_CACHE:-$HOME/.cache/jupynvim-ci}"
L="${JNV_CI_LOGS:-${RUNNER_TEMP:-$HOME}/jupynvim-ci-logs}"
mkdir -p "$L"
export PATH="$C/nvim/bin:$C/tools-bin:$C/env/bin:$PATH"
export JUPYNVIM_TEST_KERNEL_PYTHON="$C/env/bin/python" JUPYNVIM_TEST_TS_SITE="$C/site"
export JNV_SPEC_LOGS="$L/specs"
bash tests/run_all.sh 2>&1 | tee "$L/suite.log"
rc=${PIPESTATUS[0]}
python3 -I tests/ci/check_log.py "$L/suite.log" "$rc"
