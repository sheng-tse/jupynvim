#!/usr/bin/env python3
"""Drive the five Python language servers directly, in notebook mode and in text
mode, on the fixtures of tests/fixtures/lsp/notebooks, and print checks C1 to C8 per mode.

    python3 -I tests/lib/lsp/probe_modes.py ENV [--servers a,b] [--modes text,text-pull,nb-push,nb-pull,nb-base]
                                                [--out FILE] [--quiet SECONDS]
    python3 -I tests/lib/lsp/probe_modes.py --seed-julia ENV     (provision.sh only)

ENV is the folder tests/lib/lsp/provision.sh made. No Neovim and no plugin are
involved: this is the server's own answer to the two ways a notebook can be
sent to it, which is what decides the TEXT_MODE and NO_CELL_PULL members of the
plan (F4).

  text     one textDocument for the notebook: the code view of cells_py (a
           code row keeps its text, every other row is blank, a magic, shell or
           help row is blank, a cell magic blanks its cell), in the file the
           notebook has on disk; a client that does not advertise pull
           diagnostics (the server pushes)
  text-pull the same document, a client that advertises pull diagnostics (what
           Neovim's own clients do) and asks textDocument/diagnostic
  nb-push  the LSP notebook protocol, code cells only, a client that does not
           advertise pull diagnostics (the server pushes)
  nb-base  what the plugin sends today (lsp/notebook.lua): the notebook under a
           jupynvim: URI and every cell, markdown ones included; a client that
           does not advertise pull diagnostics
  nb-pull  the same as nb-push, a client that advertises pull diagnostics; one
           textDocument/diagnostic is asked per cell and each answer is read

Output lines:  PROBE <server> <mode> <check> ok|FAIL|n/a <detail>
               INFO <server> <mode> <text>
               DIAG <server> <mode> <cell>:<row> <code> <message>
"""

import json
import os
import select
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.abspath(os.path.join(HERE, "..", "..", "fixtures", "lsp", "notebooks"))
# (no bytecode of it in the tree: -I does not read PYTHONDONTWRITEBYTECODE)
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(HERE, "..", "suite"))
import machine_factor  # noqa: E402


def held(s):
    """The ceiling of a wait for a server (s) held at the run's machine factor (tests/lib/suite/machine_factor.py):
    on the clamped 3 vCPU macOS VM of CI (x4.1), beside the matrix runs of lsp_servers_spec, basedpyright took 54 s
    to its first diagnostics, past the 40 s a session waited for them, and pyright's first completion past 30 s."""
    return machine_factor.limit(s)

PY_SERVERS = ["pyright", "basedpyright", "pylsp", "ruff", "ty"]
BIN = {
    "pyright": ["pyright-langserver", "--stdio"],
    "basedpyright": ["basedpyright-langserver", "--stdio"],
    "pylsp": ["pylsp"],
    "ruff": ["ruff", "server"],
    "ty": ["ty", "server"],
}

UNDEF = ["is not defined", "undefined name", "is unbound", "used when not defined", "possibly unbound",
         "unresolved reference", "unresolved-reference", "unresolved-import", "is not a known"]


def is_undef(d):
    m = d["message"].lower()
    if str(d.get("code")) in ("F821", "reportUndefinedVariable"):
        return True
    return any(p in m for p in UNDEF)


def is_unused_expr(d):
    m = d["message"].lower()
    return (str(d.get("code")) in ("reportUnusedExpression", "B018") or "expression value is unused" in m
            or "useless expression" in m or "unused-expression" in m or "unused expression" in m)


def one(s, n=140):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[:n] + "..."


# ---------------------------------------------------------------- code view

PY_BODY_MAGICS = {"time", "timeit", "capture", "prun", "debug", "python", "python3", "pypy"}


def code_view(cells):
    """The F2 code view of python cells: rows of the document, and where each
    cell starts. A cell is (id, type, source)."""
    rows, starts = [], {}
    for cid, kind, src in cells:
        starts[cid] = len(rows)
        lines = src.split("\n")
        if kind != "code":
            rows.extend([""] * len(lines))
        else:
            first = next((l for l in lines if l.strip()), "")
            whole = False
            if first.lstrip().startswith("%%"):
                magic = first.lstrip()[2:].split()[0] if first.lstrip()[2:].split() else ""
                whole = magic not in PY_BODY_MAGICS
            for i, l in enumerate(lines):
                s = l.strip()
                if whole:
                    rows.append("")
                elif s.startswith(("%", "!")) or s.startswith("?") or (s.endswith("?") and len(s) > 1 and s[-2] not in " ("):
                    rows.append("")
                else:
                    rows.append(l)
        rows.append("")  # the separator row
    while rows and not rows[-1].strip():
        rows.pop()
    return rows, starts


# ---------------------------------------------------------------- the server

def py_cmd_env(name, env, work):
    bindir = os.path.join(env, "py", "bin")
    cmd = [os.path.join(bindir, BIN[name][0])] + BIN[name][1:]
    penv = {
        "PATH": bindir + ":/usr/bin:/bin",
        "HOME": os.path.join(work, "home"),
        "PYRIGHT_PYTHON_CACHE_DIR": os.path.join(env, "pyright-cache"),
        "PYTHONDONTWRITEBYTECODE": "1",
        "LANG": "en_US.UTF-8",
    }
    return cmd, penv


class Server:
    def __init__(self, name, cmd, penv, work, py, pull):
        self.name = name
        self.work = work
        self.py = py
        self.pull = pull
        os.makedirs(penv["HOME"], exist_ok=True)
        self.err = open(os.path.join(work, "%s.stderr" % name), "w")
        self.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err,
                                  cwd=work, env=penv)
        self.buf = b""
        self.inbox = []
        self.nid = 100
        self.diags = {}      # uri -> latest pushed diagnostics
        self.push_count = 0
        self.registrations = []

    # ---- wire
    def send(self, obj):
        b = json.dumps(obj).encode()
        self.p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b)
        self.p.stdin.flush()

    def pump(self, t):
        r, _, _ = select.select([self.p.stdout.fileno()], [], [], t)
        if not r:
            return False
        c = os.read(self.p.stdout.fileno(), 1 << 20)
        if not c:
            raise RuntimeError("%s exited" % self.name)
        self.buf += c
        while b"\r\n\r\n" in self.buf:
            h, rest = self.buf.split(b"\r\n\r\n", 1)
            n = int([l for l in h.split(b"\r\n") if l.lower().startswith(b"content-length")][0].split(b":")[1])
            if len(rest) < n:
                break
            msg = json.loads(rest[:n])
            self.buf = rest[n:]
            self.handle(msg)
        return True

    def handle(self, msg):
        if "method" in msg and "id" in msg:  # a request from the server
            m = msg["method"]
            res = None
            if m == "workspace/configuration":
                res = [self.config(it.get("section", "")) for it in msg["params"]["items"]]
            elif m == "client/registerCapability":
                for reg in msg["params"].get("registrations", []):
                    self.registrations.append(reg.get("method"))
            self.send({"jsonrpc": "2.0", "id": msg["id"], "result": res})
        elif msg.get("method") == "textDocument/publishDiagnostics":
            self.push_count += 1
            self.diags[msg["params"]["uri"]] = msg["params"]["diagnostics"]
        elif "method" not in msg:
            self.inbox.append(msg)

    def config(self, section):
        if self.py is None:
            return None
        sp = os.path.join(self.py_prefix(), "lib", "python3.13", "site-packages")
        if section == "python":
            return {"pythonPath": self.py}
        if section in ("python.analysis", "basedpyright.analysis"):
            return {"typeCheckingMode": "standard", "diagnosticMode": "openFilesOnly", "extraPaths": [sp]}
        if section == "basedpyright":
            return {"analysis": {"typeCheckingMode": "standard", "diagnosticMode": "openFilesOnly", "extraPaths": [sp]}}
        return None

    def py_prefix(self):
        return os.path.dirname(os.path.dirname(self.py))

    def request(self, method, params, timeout=60):
        self.nid += 1
        i = self.nid
        self.send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
        end = time.time() + timeout
        while time.time() < end:
            for m in self.inbox:
                if m.get("id") == i:
                    self.inbox.remove(m)
                    return m
            self.pump(0.3)
        return None

    def notify(self, method, params):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def settle(self, quiet, maxwait, want_diag=True):
        """Pump until a diagnostic exists and nothing arrived for `quiet` s."""
        t0 = time.time()
        last = time.time()
        seen = -1
        while time.time() - t0 < maxwait:
            got = self.pump(0.25)
            n = self.push_count + sum(len(v) for v in self.diags.values())
            if got and n != seen:
                seen, last = n, time.time()
            have = sum(len(v) for v in self.diags.values()) > 0
            if time.time() - last >= quiet and (have or not want_diag):
                return True
        return False

    def stop(self):
        try:
            self.request("shutdown", None, 8)
            self.notify("exit", None)
            self.p.wait(5)
        except Exception:
            self.p.kill()
        self.err.close()


# ---------------------------------------------------------------- one session

def load_cells(name):
    nb = json.load(open(os.path.join(FIX, name + ".ipynb")))
    cells = []
    for c in nb["cells"]:
        src = c["source"] if isinstance(c["source"], str) else "".join(c["source"])
        cells.append((c["id"], c["cell_type"], src))
    return cells


def labels_of(res):
    items = res.get("items", res) if isinstance(res, dict) else (res or [])
    return [str(i.get("label", "")).strip() for i in items]


def hover_text(res):
    if not res:
        return ""
    c = res.get("contents", res)
    if isinstance(c, str):
        return c
    if isinstance(c, dict):
        return c.get("value", "")
    return "\n".join(x if isinstance(x, str) else x.get("value", "") for x in c)


def locs_of(res):
    if not res:
        return []
    if isinstance(res, dict):
        res = [res]
    out = []
    for l in res:
        rg = l.get("range") or l.get("targetSelectionRange")
        out.append((l.get("uri") or l.get("targetUri"), rg["start"]["line"]))
    return out


class Session:
    def __init__(self, env, name, mode, work, emit):
        self.env, self.name, self.mode, self.work, self.emit = env, name, mode, work, emit
        self.py = os.path.join(env, "pykernel", "bin", "python")
        self.nbs = {}  # fixture -> dict(uri, cells, cell_uris/starts)

    def line(self, kind, text):
        self.emit("%s %s %s %s" % (kind, self.name, self.mode, text))

    def check(self, cid, status, detail):
        self.line("PROBE", "%s %s %s" % (cid, status, one(detail, 260)))

    def open_all(self, srv):
        for fixture in ("cells_py", "no_import"):
            cells = load_cells(fixture)
            path = os.path.join(self.work, fixture + ".ipynb")
            uri = "file://" + path
            nb = {"uri": uri, "cells": cells, "path": path}
            if not self.mode.startswith("nb"):
                rows, starts = code_view(cells)
                nb["starts"] = starts
                nb["rows"] = rows
                srv.notify("textDocument/didOpen", {"textDocument": {
                    "uri": uri, "languageId": "python", "version": 1, "text": "\n".join(rows)}})
            else:
                # nb-base is what the plugin sends today (lsp/notebook.lua): the notebook
                # under a jupynvim: URI, every cell including the markdown ones
                virtual = self.mode == "nb-base"
                sent = cells if virtual else [c for c in cells if c[1] == "code"]
                nuri = "jupynvim:" + path if virtual else uri
                curi = {c[0]: "vscode-notebook-cell:" + path + "#" + c[0] for c in sent}
                nb["uri"] = nuri
                nb["cell_uris"] = {cid: u for cid, u in curi.items() if dict((c[0], c[1]) for c in cells)[cid] == "code"}
                srv.notify("notebookDocument/didOpen", {
                    "notebookDocument": {"uri": nuri, "notebookType": "jupyter-notebook", "version": 1,
                                         "cells": [{"kind": 2 if c[1] == "code" else 1, "document": curi[c[0]]} for c in sent]},
                    "cellTextDocuments": [{"uri": curi[c[0]], "languageId": "python" if c[1] == "code" else "markdown",
                                           "version": 1, "text": c[2]} for c in sent]})
            self.nbs[fixture] = nb

    def addr(self, fixture, cid, row, col):
        nb = self.nbs[fixture]
        if not self.mode.startswith("nb"):
            return {"textDocument": {"uri": nb["uri"]}, "position": {"line": nb["starts"][cid] + row, "character": col}}
        return {"textDocument": {"uri": nb["cell_uris"][cid]}, "position": {"line": row, "character": col}}

    def diag_list(self, srv, fixture):
        """(cell id, row in cell, code, message, raw) of everything the server said about the notebook."""
        nb = self.nbs[fixture]
        out = []
        if not self.mode.startswith("nb"):
            inv = sorted(nb["starts"].items(), key=lambda kv: kv[1])
            for d in self.collected.get(nb["uri"], []):
                row = d["range"]["start"]["line"]
                cid, rel = "-", row
                for k, (c, s) in enumerate(inv):
                    e = inv[k + 1][1] if k + 1 < len(inv) else 10 ** 9
                    if s <= row < e:
                        cid, rel = c, row - s
                out.append((cid, rel, d.get("code"), d["message"], d))
        else:
            for cid, u in nb["cell_uris"].items():
                for d in self.collected.get(u, []):
                    out.append((cid, d["range"]["start"]["line"], d.get("code"), d["message"], d))
        return out

    def run(self):
        work = self.work
        os.makedirs(work, exist_ok=True)
        for f in ("cells_py", "no_import"):
            with open(os.path.join(FIX, f + ".ipynb")) as src, open(os.path.join(work, f + ".ipynb"), "w") as dst:
                dst.write(src.read())
        if not os.path.exists(os.path.join(work, ".venv")):
            os.symlink(os.path.join(self.env, "pykernel"), os.path.join(work, ".venv"))
        cmd, penv = py_cmd_env(self.name, self.env, work)
        srv = Server(self.name, cmd, penv, work, self.py, self.mode.endswith("pull"))
        try:
            td = {"publishDiagnostics": {}, "hover": {"contentFormat": ["markdown", "plaintext"]},
                  "completion": {"completionItem": {"snippetSupport": False}},
                  "definition": {"linkSupport": True}, "references": {}, "synchronization": {"didSave": True}}
            if self.mode.endswith("pull"):
                td["diagnostic"] = {"dynamicRegistration": True}
            r = srv.request("initialize", {
                "processId": os.getpid(), "rootUri": "file://" + work, "workspaceFolders": [{"uri": "file://" + work, "name": "w"}],
                "capabilities": {"textDocument": td,
                                 "notebookDocument": {"synchronization": {"dynamicRegistration": True}},
                                 "workspace": {"configuration": True, "diagnostics": {"refreshSupport": True}, "workspaceFolders": True,
                                               "didChangeConfiguration": {"dynamicRegistration": True}}}}, held(120))
            caps = r["result"]["capabilities"]
            srv.notify("initialized", {})
            if self.name == "pylsp":
                sp = os.path.join(srv.py_prefix(), "lib", "python3.13", "site-packages")
                srv.notify("workspace/didChangeConfiguration", {"settings": {"pylsp": {"plugins": {
                    "jedi": {"environment": self.py, "extra_paths": [sp]}}}}})
            srv.pump(1)
            nbsync = caps.get("notebookDocumentSync")
            self.line("INFO", "notebookDocumentSync=%s diagnosticProvider=%s hover=%s completion=%s definition=%s references=%s" % (
                bool(nbsync), bool(caps.get("diagnosticProvider")), bool(caps.get("hoverProvider")),
                bool(caps.get("completionProvider")), bool(caps.get("definitionProvider")), bool(caps.get("referencesProvider"))))
            if self.mode.startswith("nb") and not nbsync:
                for cid in ("C1", "C2", "C3", "C4", "C5", "C6", "C7", "C8"):
                    self.check(cid, "n/a", "%s advertises no notebookDocumentSync" % self.name)
                return
            self.open_all(srv)
            srv.settle(QUIET, held(40))
            self.collected = dict(srv.diags)
            # pull: one request per cell (notebook mode) or per document (text mode)
            if self.mode.endswith("pull"):
                pulled_any = False
                for fx, nb in self.nbs.items():
                    targets = list(nb["cell_uris"].items()) if self.mode.startswith("nb") else [("doc", nb["uri"])]
                    for cid, u in targets:
                        rr = srv.request("textDocument/diagnostic", {"textDocument": {"uri": u}}, held(30))
                        if rr is None:
                            self.line("INFO", "pull %s %s: no answer" % (fx, cid))
                        elif "error" in rr:
                            self.line("INFO", "pull %s %s: error %s" % (fx, cid, one(rr["error"].get("message", ""), 100)))
                        else:
                            res = rr.get("result") or {}
                            items = res.get("items")
                            self.line("INFO", "pull %s %s: kind=%s items=%s pushed=%s" % (
                                fx, cid, res.get("kind"), None if items is None else len(items), len(srv.diags.get(u, []))))
                            if items is not None:
                                pulled_any = True
                                self.collected[u] = items
                if not pulled_any:
                    self.line("INFO", "pull gave no items for any document; pushed diagnostics are used where there are any")
            for fx in ("cells_py", "no_import"):
                for cid, rel, code, msg, _ in self.diag_list(srv, fx):
                    self.line("DIAG", "%s %s:%d %s %s" % (fx, cid, rel, code, one(msg, 130)))
            self.checks(srv, caps)
        finally:
            srv.stop()

    def find(self, fixture, cid, text, extra=0):
        cells = {c[0]: c for c in self.nbs[fixture]["cells"]}
        for i, l in enumerate(cells[cid][2].split("\n")):
            j = l.find(text)
            if j >= 0:
                return i, j + extra
        raise KeyError(text)

    def checks(self, srv, caps):
        fx = "cells_py"
        dl = self.diag_list(srv, fx)

        def on(cid, rows=None):
            return [x for x in dl if x[0] == cid and (rows is None or x[1] in rows)]

        def tx(lst):
            return "; ".join("%s:%d %s" % (x[0], x[1], one(x[3], 60)) for x in lst[:3])

        have = bool(dl) or bool(self.diag_list(srv, "no_import"))
        # C1
        bad = [x for x in on("c3") if is_undef(x[4])]
        if not have:
            self.check("C1", "FAIL", "the server published no diagnostic for any cell, so nothing was analyzed")
        else:
            self.check("C1", "FAIL" if bad else "ok", ("undefined-name reports in c3: " + tx(bad)) if bad else "%d diagnostics in c3, none for a c1 name" % len(on("c3")))
        # C2
        c4 = [x for x in on("c4") if is_undef(x[4])]
        ni = [x for x in self.diag_list(srv, "no_import") if x[0] == "c1" and is_undef(x[4])]
        if c4 and ni:
            self.check("C2", "ok", "c4 flagged (%s); no_import c1 flagged (%s)" % (one(c4[0][3], 50), one(ni[0][3], 50)))
        else:
            self.check("C2", "FAIL", "c4 pd above its import %s; no_import c1 np %s" % ("flagged" if c4 else "NOT flagged", "flagged" if ni else "NOT flagged"))
        # C3
        if self.name == "ruff":
            self.check("C3", "n/a", "ruff's hover explains noqa comments only, it names no module")
        elif not caps.get("hoverProvider"):
            self.check("C3", "n/a", "no hoverProvider")
        else:
            r, c = self.find(fx, "c3", "np", 1)
            rr = srv.request("textDocument/hover", self.addr(fx, "c3", r, c), held(30))
            t = hover_text((rr or {}).get("result"))
            if "numpy" in t.lower():
                self.check("C3", "ok", one(t, 90))
            else:
                self.check("C3", "FAIL", "hover on np: " + (one(t, 100) if t else ("empty" if rr and "error" not in rr else str(rr and rr.get("error")))))
        # C4
        if not caps.get("completionProvider"):
            self.check("C4", "n/a", "no completionProvider")
        else:
            r, c = self.find(fx, "c8", "np.ar", 5)
            rr = srv.request("textDocument/completion", self.addr(fx, "c8", r, c), held(30))
            labs = labels_of((rr or {}).get("result"))
            hit = any(l == "arange" or l.startswith("arange(") or l.startswith("arange ") for l in labs)
            self.check("C4", "ok" if hit else "FAIL", "%d items%s" % (len(labs), "" if hit else ", no arange: " + ",".join(labs[:5])))
        # C5
        if not caps.get("definitionProvider"):
            self.check("C5", "n/a", "no definitionProvider")
        else:
            r, c = self.find(fx, "c3", "helper", 1)
            rr = srv.request("textDocument/definition", self.addr(fx, "c3", r, c), held(30))
            ls = locs_of((rr or {}).get("result"))
            nb = self.nbs[fx]
            if not self.mode.startswith("nb"):
                want = (nb["uri"], nb["starts"]["c1"] + 1)
            else:
                want = (nb["cell_uris"]["c1"], 1)
            r2, c2 = self.find(fx, "c3", "np", 1)
            rr2 = srv.request("textDocument/definition", self.addr(fx, "c3", r2, c2), held(30))
            l2 = locs_of((rr2 or {}).get("result"))
            if want in ls and l2:
                self.check("C5", "ok", "helper -> c1 row 1; np -> %s" % os.path.basename(l2[0][0]))
            else:
                self.check("C5", "FAIL", "helper -> %s (want c1 row 1); np -> %s" % (
                    [(os.path.basename(u.split('#')[0]) + ('#' + u.split('#')[1] if '#' in u else ''), l) for u, l in ls[:2]],
                    [os.path.basename(u) for u, _ in l2[:1]]))
        # C6
        if not caps.get("referencesProvider"):
            self.check("C6", "n/a", "no referencesProvider")
        else:
            ok, why = True, []
            nb = self.nbs[fx]
            for sym in ("np", "helper"):
                r, c = self.find(fx, "c3", sym, 1)
                p = self.addr(fx, "c3", r, c)
                p["context"] = {"includeDeclaration": True}
                rr = srv.request("textDocument/references", p, held(30))
                ls = locs_of((rr or {}).get("result"))
                if not self.mode.startswith("nb"):
                    c1 = nb["starts"]["c1"]
                    hit = any(u == nb["uri"] and c1 <= l < c1 + 3 for u, l in ls)
                else:
                    hit = any(u == nb["cell_uris"]["c1"] for u, _ in ls)
                ok &= hit
                why.append("%s: %d refs%s" % (sym, len(ls), "" if hit else " (no c1 row)"))
            self.check("C6", "ok" if ok else "FAIL", ", ".join(why))
        # C7
        bad = on("c6", {0, 1, 2}) + on("c7", {0, 1})
        if not have:
            self.check("C7", "FAIL", "the server published no diagnostic for any cell, so nothing was analyzed")
        else:
            self.check("C7", "FAIL" if bad else "ok", ("%d diagnostics on magic, help or %%%%bash rows: %s" % (len(bad), tx(bad))) if bad else "none on the magic, shell, help and %%bash rows")
        # C8
        bad = [x for x in on("c3", {2}) if is_unused_expr(x[4])]
        if not have:
            self.check("C8", "FAIL", "the server published no diagnostic for any cell, so nothing was analyzed")
        else:
            self.check("C8", "FAIL" if bad else "ok", ("unused-expression on c3's last row: " + tx(bad)) if bad else "none on c3's last row")


def seed_julia(env):
    """Run LanguageServer.jl once on cells_jl, in a notebook folder of a copy of the
    kernel's project, until it has indexed the project's packages into the symbol
    store env/julia/symstore. provision.sh calls this."""
    import glob
    import shutil
    top = tempfile.mkdtemp(prefix="jnv-seed-")
    work = os.path.join(top, "kernelproj", "notebooks")
    os.makedirs(work)
    for f in ("Project.toml", "Manifest.toml"):
        shutil.copy(os.path.join(env, "julia", "kernelproj", f), os.path.join(top, "kernelproj", f))
    julia = None
    for d in os.environ.get("PATH", "").split(":"):
        if d and os.access(os.path.join(d, "julia"), os.X_OK):
            julia = os.path.join(d, "julia")
            break
    if julia is None:
        print("seed: no julia on PATH", file=sys.stderr)
        return 1
    store = os.path.join(env, "julia", "symstore")
    script = ('pushfirst!(LOAD_PATH, "%s")\nusing LanguageServer\npopfirst!(LOAD_PATH)\n'
              'LanguageServer.runserver(stdin, stdout, LanguageServer.choose_env(), nothing, "%s")\n') % (
                  os.path.join(env, "julia", "ls"), store)
    penv = {"PATH": "/usr/bin:/bin:" + os.path.dirname(julia), "HOME": os.path.join(top, "home"),
            "JULIA_DEPOT_PATH": os.path.join(top, "jdepot") + ":" + os.path.join(env, "julia", "depot"),
            "JULIA_PKG_OFFLINE": "true", "LANG": "en_US.UTF-8"}
    if os.environ.get("DYLD_LIBRARY_PATH"):
        penv["DYLD_LIBRARY_PATH"] = os.environ["DYLD_LIBRARY_PATH"]
    cells = load_cells("cells_jl")
    rows, starts = [], {}
    for cid, kind, src in cells:
        starts[cid] = len(rows)
        first = src.lstrip()[:1]
        rows.extend([""] * len(src.split("\n")) if kind != "code" or first in ("]", "?", ";") else src.split("\n"))
        rows.append("")
    uri = "file://" + os.path.join(work, "cells_jl.ipynb")
    srv = Server("julials", [julia, "--startup-file=no", "--history-file=no", "-e", script], penv, work, None, False)
    try:
        srv.request("initialize", {"processId": os.getpid(), "rootUri": "file://" + work,
                                   "workspaceFolders": [{"uri": "file://" + work, "name": "w"}],
                                   "capabilities": {"textDocument": {"publishDiagnostics": {}},
                                                    "workspace": {"configuration": True}}}, 600)
        srv.notify("initialized", {})
        srv.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "julia", "version": 1, "text": "\n".join(rows)}})
        want = ("L/LinearAlgebra", "J/JnvKernelOnly")
        t0 = time.time()
        while time.time() - t0 < 1500:
            srv.settle(10, 15, want_diag=False)
            if all(glob.glob(os.path.join(store, w, "*", "*.jstore")) for w in want):
                break
        missing = [w for w in want if not glob.glob(os.path.join(store, w, "*", "*.jstore"))]
        if missing:
            print("seed: no cache for %s after %.0f s" % (", ".join(missing), time.time() - t0), file=sys.stderr)
            return 1
        print("seed: store seeded after %.0f s: %s" % (time.time() - t0, sorted(os.listdir(store))))
        srv.settle(10, 60, want_diag=False)
    finally:
        srv.stop()
        shutil.rmtree(top, ignore_errors=True)
    return 0


QUIET = 3.0


def main(argv):
    global QUIET
    args = argv[1:]
    if not args or args[0] in ("-h", "--help"):
        print(__doc__)
        return 2
    if args[0] == "--seed-julia":
        return seed_julia(os.path.abspath(args[1]))
    env = os.path.abspath(args[0])
    servers, modes, out = PY_SERVERS, ["text", "text-pull", "nb-push", "nb-pull", "nb-base"], None
    i = 1
    while i < len(args):
        a = args[i]
        if a == "--servers":
            servers = args[i + 1].split(",")
            i += 2
        elif a == "--modes":
            modes = args[i + 1].split(",")
            i += 2
        elif a == "--out":
            out = args[i + 1]
            i += 2
        elif a == "--quiet":
            QUIET = float(args[i + 1])
            i += 2
        else:
            print("unknown argument", a, file=sys.stderr)
            return 2
    outf = open(out, "w") if out else None

    def emit(line):
        print(line, flush=True)
        if outf:
            outf.write(line + "\n")
            outf.flush()

    for name in servers:
        if not os.path.exists(os.path.join(env, "py", "bin", BIN[name][0])):
            emit("SKIP %s: not provisioned in %s" % (name, env))
            continue
        for mode in modes:
            with tempfile.TemporaryDirectory(prefix="jnv-probe-") as work:
                try:
                    Session(env, name, mode, work, emit).run()
                except Exception as e:  # a server that dies is a result, not a crash of the probe
                    emit("PROBE %s %s ERROR FAIL %s" % (name, mode, one(repr(e), 200)))
    if outf:
        outf.close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
