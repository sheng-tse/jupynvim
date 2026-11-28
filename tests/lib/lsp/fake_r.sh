#!/usr/bin/env bash
# An R that answers the plugin's kernel-environment probe, for the specs.
#
#   ln -s .../fake_r.sh BIN/R      (a kernelspec's argv[1]; BIN/Rscript too)
#
# The probe is `R --no-echo --no-restore -e <script>` run in the notebook's
# folder with the kernelspec's environment (lua/jupynvim/lsp/env.lua), and the
# same script is run by the R that runs the language server (its own command's
# environment, the root as folder). The script prints a marker line and then
# what it asks for, one line each: R.home(), the "major minor platform" line
# when it names R.version, and .libPaths(); a startup file of the project may
# print before the marker (renv does), so the plugin reads what follows the
# marker. This one answers what the script names, from what it was started
# with, as R does: the project's own libraries first (the lines of a
# `.jnv-libpaths` file in the folder, standing for a project .Rprofile or renv
# that sets .libPaths()), then R_LIBS, then R_LIBS_USER, then the system
# libraries (FAKE_R_LIBRARY, default /fake/R/library).
#
# Knobs, read from the environment (a kernelspec's env or a server's cmd_env,
# so each R binary a spec makes has its own home, version and libraries):
#   FAKE_R_HOME      R.home(), default /fake/R/home
#   FAKE_R_VER       the "major minor platform" line, default "4 5.1 x86_64-fake-linux-gnu"
#   FAKE_R_LIBRARY   the system libraries, colon separated, default /fake/R/library
#   JNV_PROBE_LOG    append one JSON line per run: the binary, the start time, argv, cwd and the variables
#   JNV_PROBE_SLEEP  seconds to wait before answering
#   JNV_PROBE_RC     exit with this status and print nothing (but a line of noise)
#   JNV_PROBE_NOISE  a line printed before the marker, as a startup file does
set -u
JNV_FAKE_R_BIN="${JNV_FAKE_R_BIN:-$0}" exec python3 -I -c '
import json, os, sys, time

argv = sys.argv[1:]
log = os.environ.get("JNV_PROBE_LOG")
if log:
    with open(log, "a", encoding="utf-8") as f:
        f.write(json.dumps({"tool": "R", "bin": os.environ.get("JNV_FAKE_R_BIN"), "t": time.time(), "argv": argv, "cwd": os.getcwd(),
                            "env": {k: os.environ.get(k) for k in
                                    ("R_LIBS", "R_LIBS_USER", "PATH", "JNV_PROBE_TAG")}}) + "\n")
time.sleep(float(os.environ.get("JNV_PROBE_SLEEP", "0") or 0))
rc = int(os.environ.get("JNV_PROBE_RC", "0") or 0)
if rc:
    sys.stderr.write("fake R: failing with %d\n" % rc)
    sys.exit(rc)

paths = []
try:
    with open(".jnv-libpaths", encoding="utf-8") as f:
        paths += [l.strip() for l in f if l.strip()]
except OSError:
    pass
for var in ("R_LIBS", "R_LIBS_USER"):
    for p in (os.environ.get(var) or "").split(":"):
        if p:
            paths.append(p)
for p in (os.environ.get("FAKE_R_LIBRARY") or "/fake/R/library").split(":"):
    if p:
        paths.append(p)
seen, out = set(), []
for p in paths:
    if p not in seen:
        seen.add(p)
        out.append(p)
if os.environ.get("JNV_PROBE_NOISE"):
    sys.stdout.write(os.environ["JNV_PROBE_NOISE"] + "\n")
script = argv[-1] if argv else ""
lines = ["@@jnv-libpaths@@"]
if "R.home()" in script:
    lines.append(os.environ.get("FAKE_R_HOME") or "/fake/R/home")
if "R.version" in script:
    lines.append(os.environ.get("FAKE_R_VER") or "4 5.1 x86_64-fake-linux-gnu")
sys.stdout.write("\n".join(lines + out) + "\n")
' "$@"
