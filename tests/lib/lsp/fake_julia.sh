#!/usr/bin/env bash
# A Julia that answers the plugin's kernel-environment probe, for the specs.
#
#   ln -s .../fake_julia.sh BIN/julia     (a kernelspec's argv[1])
#
# The probe is `julia --startup-file=no --history-file=no <--project flags of
# the kernelspec> -e <script>` run in the notebook's folder with the kernelspec's
# environment (lua/jupynvim/lsp/env.lua). It prints three fields separated by a
# NUL: the active project's directory ("" when there is none), the load path
# (entries joined by \x1f) and the directories of the project manifest's `path`
# dependencies (joined by \x1f). This one reads the answer from what it was
# started with, as Julia does: the --project flag (a directory, `@.` for the
# nearest Project.toml above the folder, none for JULIA_PROJECT or no project),
# JULIA_LOAD_PATH, and the manifest beside the project (Manifest-v<major>.<minor>
# .toml, JuliaManifest.toml, Manifest.toml: entries of "deps" when the file has a
# manifest_format, else the top level).
#
# Knobs, read from the environment (a kernelspec's env):
#   JNV_PROBE_LOG    append one JSON line per run: argv, cwd and the variables
#   JNV_PROBE_SLEEP  seconds to wait before answering
#   JNV_PROBE_RC     exit with this status and print nothing
set -u
exec python3 -I -c '
import json, os, sys, time

argv = sys.argv[1:]
log = os.environ.get("JNV_PROBE_LOG")
if log:
    with open(log, "a", encoding="utf-8") as f:
        f.write(json.dumps({"tool": "julia", "argv": argv, "cwd": os.getcwd(),
                            "env": {k: os.environ.get(k) for k in
                                    ("JULIA_LOAD_PATH", "JULIA_PROJECT", "JNV_PROBE_TAG")}}) + "\n")
time.sleep(float(os.environ.get("JNV_PROBE_SLEEP", "0") or 0))
rc = int(os.environ.get("JNV_PROBE_RC", "0") or 0)
if rc:
    sys.stderr.write("fake julia: failing with %d\n" % rc)
    sys.exit(rc)

cwd = os.getcwd()
flag = None
for a in argv:
    if a == "--project" or a.startswith("--project="):
        flag = a.partition("=")[2] or "@."
project = None
if flag is None and os.environ.get("JULIA_PROJECT"):
    flag = os.environ["JULIA_PROJECT"]
if flag == "@.":
    d = cwd
    while True:
        for n in ("JuliaProject.toml", "Project.toml"):
            if os.path.isfile(os.path.join(d, n)):
                project = d
                break
        if project or os.path.dirname(d) == d:
            break
        d = os.path.dirname(d)
elif flag:
    project = os.path.normpath(os.path.join(cwd, os.path.expanduser(flag)))

lp = os.environ.get("JULIA_LOAD_PATH")
load_path = lp.split(":") if lp else ["@", "@v1.12", "@stdlib"]

deps = []
if project:
    manifest = None
    for n in ("Manifest-v1.12.toml", "JuliaManifest.toml", "Manifest.toml"):
        c = os.path.join(project, n)
        if os.path.isfile(c):
            manifest = c
            break
    if manifest:
        try:
            import tomllib
        except ImportError:  # Python before 3.11: every `path = "..."` line of the manifest
            import re
            with open(manifest, encoding="utf-8") as f:
                for m in re.finditer(r"^path = \"([^\"]*)\"", f.read(), re.M):
                    deps.append(os.path.normpath(os.path.join(os.path.dirname(manifest), m.group(1))))
        else:
            with open(manifest, "rb") as f:
                t = tomllib.load(f)
            table = t.get("deps", {}) if "manifest_format" in t else t
            for entries in table.values():
                for e in entries if isinstance(entries, list) else [entries]:
                    if isinstance(e, dict) and "path" in e:
                        deps.append(os.path.normpath(os.path.join(os.path.dirname(manifest), e["path"])))
sys.stdout.write(project or "")
sys.stdout.write("\0" + "\x1f".join(load_path) + "\0" + "\x1f".join(deps))
' "$@"
