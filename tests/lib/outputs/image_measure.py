"""The notebooks and the readings of tests/spec/outputs/image_measure.sh (run it with the harness python:
python3 -I -B tests/lib/outputs/image_measure.py COMMAND ...).

Notebooks (each writes the file named first):
  nb-demo OUT FIXTURES       what examples/demo.ipynb holds as far as images go: a plot (PNG), the 60 frame
                             500 x 320 GIF of its animation cell, a JPEG, an SVG, and filler text below
  nb-big OUT BIGDIR N        one code cell that shows the next of N big PNGs of BIGDIR each time it runs
  nb-open OUT FIXTURES N KIND TAG  N cells, each with a 640 x 480 plot of its own (KIND plots) or a text output of
                             about the same number of rows (KIND text); TAG marks the plots and the text, so that
                             two notebooks of other tags share no picture. Written as Jupyter writes a notebook
                             (write_nb_jupyter: nbformat's lists of lines, sorted keys, an indent of one, UTF-8, a
                             final newline; a plot's base64 with the kernel's line end)
  nb-form FILE...            each notebook is as Jupyter writes it (run by open_time on its notebooks)
  nb-type OUT GIF            a cell of text to type into, above the animation cell (KIND with-gif), or the
                             same notebook without the animation (KIND without)
Pictures:
  bigpngs DIR N              N PNGs of noise of 5 MB or more, different from each other

Readings:
  big-report REC RUN WORK N  big_png: the time from the arrival of each cell event to the picture on the screen,
                             and the UI thread's time, over the N runs
  open-report WORK RUN COUNT ASIS_N TAG...  open_time: every session with the CPU's state of its windows, and the 6
                             figures at COUNT cells judged on the sessions that state left clean (D36, below)
  open-clean WORK COUNT TAG...  open_time: the clean sessions of each kind so far (plots=P text=T)
  open-rule-check            open_time: the session rule on made-up sessions (run first by the case)
  measure-rule-check         big_png and latency_60k: the runner rule on made-up figures (run first by each case)
  (more commands are added with their cases)

A timed check is decided like the stream measure decides: when a limit is missed, the host's waits in the window
(the sampler of tests/lib/stream/stream_sampler.py) say whether the run was disturbed. Exit status: 0 ok,
1 failed, 3 undecided (the host was busy: run it again). On a GitHub runner a figure over its limit but within 3
times it is reported (a REPORT line) and passes first (tests/lib/suite/machine_factor.py report).
"""
import base64
import importlib.util
import json
import os
import statistics
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
LIB = os.path.normpath(os.path.join(HERE, ".."))
if LIB not in sys.path:
    sys.path.insert(0, LIB)


def _machine_factor():
    """tests/lib/suite/machine_factor.py: the run's machine factor (how much slower this machine runs than the M3 Max
    the limits were set on; 1.00 there at rest)."""
    path = os.path.join(LIB, "suite", "machine_factor.py")
    spec = importlib.util.spec_from_file_location("jnv_machine_factor", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


MF = _machine_factor()


def _stream_measure():
    path = os.path.join(LIB, "stream", "stream_measure.py")
    spec = importlib.util.spec_from_file_location("jnv_stream_measure", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def read_b64(path):
    with open(path, "rb") as fh:
        return base64.b64encode(fh.read()).decode("ascii")


def code_cell(n, source, outputs=(), count=None):
    return {"cell_type": "code", "id": "c%d" % n, "metadata": {}, "source": source,
            "execution_count": count if count is not None else (n if outputs else None),
            "outputs": list(outputs)}


def display(mime, data, text="<image>"):
    return {"output_type": "display_data", "metadata": {}, "data": {mime: data, "text/plain": text}}


def write_nb(path, cells):
    nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
          "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
    with open(path, "w", encoding="ascii") as fh:
        json.dump(nb, fh)


# A notebook as Jupyter writes it (nbformat.write, nbformat/v4/nbjson.py and rwbase.py split_lines): every multiline
# string a cell holds (its source, a stream's text, an output's text/* members and its SVG or JavaScript) as the list of
# its lines, each with its own line end (str.splitlines(True)); a raster stays one string, base64 as the kernel sends it
# (ipykernel's b2a_base64, a line end at its close); the JSON with its keys sorted, an indent of one, ", " and ": ",
# non-ASCII text as it is (UTF-8), and a final newline.
JUPYTER_SPLIT_MIMES = ("application/javascript", "image/svg+xml")
JUPYTER_METADATA = {
    "kernelspec": {"display_name": "Python 3 (ipykernel)", "language": "python", "name": "python3"},
    "language_info": {"codemirror_mode": {"name": "ipython", "version": 3}, "file_extension": ".py",
                      "mimetype": "text/x-python", "name": "python", "nbconvert_exporter": "python",
                      "pygments_lexer": "ipython3", "version": "3.12.7"},
}


def jupyter_split(nb):
    """nbformat's split_lines on a copy of NB: the multiline strings above as lists of lines."""
    nb = json.loads(json.dumps(nb))
    for cell in nb["cells"]:
        if isinstance(cell.get("source"), str):
            cell["source"] = cell["source"].splitlines(True)
        if cell.get("cell_type") != "code":
            continue
        for out in cell.get("outputs", ()):
            if out.get("output_type") in ("execute_result", "display_data"):
                data = out.get("data", {})
                for key, value in list(data.items()):
                    if isinstance(value, str) and (key.startswith("text/") or key in JUPYTER_SPLIT_MIMES):
                        data[key] = value.splitlines(True)
            elif out.get("output_type") == "stream" and isinstance(out.get("text"), str):
                out["text"] = out["text"].splitlines(True)
    return nb


def jupyter_text(nb):
    """The text nbformat.write writes for NB (a dict whose strings are not split yet)."""
    text = json.dumps(jupyter_split(nb), sort_keys=True, indent=1, separators=(",", ": "), ensure_ascii=False)
    return text if text.endswith("\n") else text + "\n"


def write_nb_jupyter(path, cells):
    nb = {"cells": cells, "metadata": JUPYTER_METADATA, "nbformat": 4, "nbformat_minor": 5}
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(jupyter_text(nb))


def cmd_nb_form(argv):
    """nb-form FILE...: each notebook is as Jupyter writes it (above): its text is the text nbformat.write gives for
    what it holds once joined, no multiline string is left whole where Jupyter splits one, every raster's base64 ends
    with the kernel's line end, and it ends with a newline. One ok or FAIL line a file; exit 1 on any FAIL."""
    bad = 0
    for path in argv:
        with open(path, "rb") as fh:
            raw = fh.read()
        problems = []
        try:
            text = raw.decode("utf-8")
            nb = json.loads(text)
        except (UnicodeDecodeError, ValueError) as e:
            problems.append("not UTF-8 JSON: %s" % e)
            text, nb = "", None
        if nb is not None:
            joined = json.loads(json.dumps(nb))
            whole = 0
            rasters = []
            for cell in joined.get("cells", ()):
                if isinstance(cell.get("source"), list):
                    cell["source"] = "".join(cell["source"])
                elif "\n" in cell.get("source", "")[:-1]:
                    whole += 1
                for out in cell.get("outputs", ()):
                    for key, value in list(out.get("data", {}).items()):
                        if isinstance(value, list) and all(isinstance(x, str) for x in value):
                            out["data"][key] = "".join(value)
                        elif isinstance(value, str) and (key.startswith("text/") or key in JUPYTER_SPLIT_MIMES) \
                                and "\n" in value[:-1]:
                            whole += 1
                        if key.startswith("image/") and key != "image/svg+xml":
                            rasters.append(value)
                    if isinstance(out.get("text"), list):
                        out["text"] = "".join(out["text"])
                    elif "\n" in out.get("text", "")[:-1]:
                        whole += 1
            if whole:
                problems.append("%d multiline string(s) left whole" % whole)
            if text != jupyter_text(joined):
                at = next((i for i, (a, b) in enumerate(zip(text, jupyter_text(joined))) if a != b),
                          min(len(text), len(jupyter_text(joined))))
                problems.append("not the text nbformat.write gives (first difference at byte %d: %r)"
                                % (at, text[max(0, at - 20):at + 20]))
            if not text.endswith("\n"):
                problems.append("no final newline")
            plain = [v for v in rasters if not (isinstance(v, str) and v.endswith("\n"))]
            if plain:
                problems.append("%d of %d raster(s) without the kernel's line end" % (len(plain), len(rasters)))
            if not rasters and "plots" in os.path.basename(path):
                problems.append("no raster")
        if problems:
            bad += 1
            print("FAIL nb-form %s: %s" % (os.path.basename(path), "; ".join(problems)))
        else:
            print("ok nb-form %s: as Jupyter writes it (%d bytes)" % (os.path.basename(path), len(raw)))
    return 1 if bad else 0


# ------------------------------------------------------------------------------------------ pictures
def photo_png(path, w, h, seed, noise):
    """A photograph-like PNG: smooth colour fields with seeded noise (the picture image_perf.rs times, a seed apart),
    compressed as PNG compresses a photograph."""
    import numpy as np
    from PIL import Image
    rng = np.random.default_rng(seed)
    x = np.arange(w)[None, :] / (97.0 + seed)
    y = np.arange(h)[:, None] / (71.0 + seed)
    base = np.stack([128 + 100 * np.sin(x) * np.cos(y), 128 + 90 * np.sin(x + y),
                     128 + 100 * np.cos(x - y)], axis=-1)
    pix = base + rng.integers(-noise, noise + 1, size=(h, w, 3))
    Image.fromarray(np.clip(pix, 0, 255).astype("uint8"), "RGB").save(path, optimize=False, compress_level=6)


def cmd_bigpngs(argv):
    out, n = argv[0], int(argv[1])
    os.makedirs(out, exist_ok=True)
    for i in range(1, n + 1):
        path = os.path.join(out, "big%d.png" % i)
        photo_png(path, 1900, 1300, i, 14)
        size = os.path.getsize(path)
        if size < 5 * 1000 * 1000:
            sys.exit("%s is %d bytes, 5 MB expected" % (path, size))


# --------------------------------------------------------------------------------------- notebooks
def cmd_nb_demo(argv):
    out, fix = argv[0], argv[1]
    cells = [
        code_cell(1, "# img1\nplot()", [display("image/png", read_b64(fix + "/plot.png"), "<Figure>")]),
        code_cell(2, "# img2\nanimation()",
                  [{"output_type": "execute_result", "execution_count": 2, "metadata": {},
                    "data": {"image/gif": read_b64(fix + "/demo.gif"), "text/plain": "<gif>"}}], 2),
        code_cell(3, "# img3\nphoto()", [display("image/jpeg", read_b64(fix + "/photo.jpg"), "<jpeg>")]),
        code_cell(4, "# img4\nshapes()",
                  [display("image/svg+xml", open(fix + "/shapes.svg", encoding="utf-8").read(), "<svg>")]),
        code_cell(5, "\n".join("filler = %d" % i for i in range(120))),
    ]
    write_nb(out, cells)


def cmd_nb_big(argv):
    out, bigdir, n = argv[0], argv[1], int(argv[2])
    src = ("from IPython.display import Image, display\n"
           "try:\n    big_n += 1\nexcept NameError:\n    big_n = 1\n"
           "display(Image(filename=%r + '/big%%d.png' %% big_n))" % bigdir)
    write_nb(out, [code_cell(1, src, count=None)])


def cmd_nb_open(argv):
    out, fix, n, kind = argv[0], argv[1], int(argv[2]), argv[3]
    tag = argv[4] if len(argv) > 4 else "a"
    from PIL import Image, ImageDraw
    cells = []
    plot = Image.open(fix + "/plot.png").convert("RGB").resize((640, 480))
    for i in range(1, n + 1):
        if kind == "plots":
            im = plot.copy()
            ImageDraw.Draw(im).text((20, 20), "plot %d %s" % (i, tag), fill=(0, 0, 0))
            path = os.path.join(os.path.dirname(os.path.abspath(out)), "open_plot_%s_%d.png" % (tag, i))
            im.save(path)
            # (the base64 as the kernel sends it, with its line end; the text a matplotlib figure gives)
            outputs = [display("image/png", read_b64(path) + "\n", "<Figure %d size 640x480 with 1 Axes>" % i)]
        else:
            rows = "\n".join("row %d of output %d %s" % (r, i, tag) for r in range(14))
            outputs = [{"output_type": "stream", "name": "stdout", "text": rows + "\n"}]
        cells.append(code_cell(i, "# cell %d\nshow(%d)" % (i, i), outputs, i))
    write_nb_jupyter(out, cells)


# --------------------------------------------------------------------------------------- the clock
def host_busy(run, a, b, factor=1.0):
    sm = _stream_measure()
    procs = sm.load_procs(run)
    return sm, sm.host_window(procs, a, b, factor) if procs else {"known": False, "busy": False}


def decide(ok, detail, run, a, b, scaled=False, measure=None):
    """(state, line): ok, fail or undecided, by the stream measure's rule. SCALED says the check's limit is held at the
    machine factor (MF.limit, MF.ratio): the host's waits for a CPU are then held at it too (stream_measure.host_window),
    so that a machine that is slower or clamped, and steady, decides the check rather than leaving it undecided every
    time (a 3 vCPU macOS runner's processes waited 2.3 % of a window for a CPU, against the 2.1 % an M3 Max allows).
    MEASURE, for a performance figure against its limit (never a functional check): (check, figure, limit, unit, base)
    of the runner rule (tests/lib/suite/machine_factor.py report): on a GitHub runner a figure over its limit within 3
    times it is reported and passes, its REPORT line after the check's own, whatever the host did."""
    if ok:
        return "ok", "ok %s" % detail
    if measure is not None:
        said = []
        check, figure, limit, unit, base = measure
        if MF.report(check, figure, limit, unit=unit, base=base, say=said.append):
            return "ok", "ok %s; over its limit on a GitHub runner, within 3 times it (the REPORT line below)\n%s" % (
                detail, said[0])
    sm, w = host_busy(run, a, b, MF.factor() if scaled else 1.0)
    if w.get("busy"):
        return "undecided", ("UNDECIDED %s; the host was busy: %s-%s waited %.0f ms for a CPU in %.1f s "
                             "(limit %.0f ms)%s" % (detail, a, b, w["wait"] * 1000, w["wall"], w["limit"] * 1000,
                                                    sm.saturated_note(w)))
    if w.get("known"):
        return "fail", ("FAIL %s; the host was quiet: %s-%s waited %.0f ms for a CPU (limit %.0f ms)"
                        % (detail, a, b, w["wait"] * 1000, w["limit"] * 1000))
    return "fail", "FAIL %s; no host numbers" % detail


def finish(states):
    if "fail" in states:
        return 1
    if "undecided" in states:
        return 3
    return 0


# ----------------------------------------------------------------------------------------- big_png
def visible_state(term):
    """{image id: stamp of the stored image} for the images that have a placeholder on the screen, a stored image
    and a virtual placement."""
    from vkitty import unicode_place
    sc = term.active
    st = sc.kitty
    if st is None or not st.images:
        return {}
    virt = {iid for (iid, _pk), place in st.placements.items() if place.location is None}
    ids = {vp.image_id for vp in unicode_place.iterate(sc, term.styles.styles)}
    return {i: (st.images[i].transmit_seq, st.images[i].version) for i in ids if i in st.images and i in virt}


def clock_offset(rec, work):
    """The recording's clock against the editor's (hrtime): recording t = hrtime seconds + offset. The editor
    notes its clock and asks the relay for the mark align<i> in one call (__align), so the relay's time of the mark
    minus the editor's time is the offset plus the delay of the relay: the least of them is the offset."""
    with open(os.path.join(work, "align.json")) as fh:
        aligns = json.load(fh)
    best = None
    for a in aligns:
        name = "align%d" % a["i"]
        if name not in rec.marks:
            continue
        off = rec.events[rec.marks[name]]["t"] - a["ns"] / 1e9
        best = off if best is None else min(best, off)
    if best is None:
        raise SystemExit("no align mark in the recording")
    return best


def first_visible_after(rec, arrivals):
    """arrivals {n: recording time}: {n: the time of the first event after it that leaves a picture on the screen
    that was not there at the arrival (another image, or the same id stored again)}."""
    term = rec._terminal()
    todo = sorted(arrivals.items(), key=lambda kv: kv[1])
    pending, found = {}, {}
    for ev in rec.events:
        kind = ev.get("e")
        if kind == "resize":
            term.resize(ev["cols"], ev["rows"])
            continue
        if kind != "data":
            continue
        while todo and todo[0][1] <= ev["t"]:
            n, _t = todo.pop(0)
            pending[n] = visible_state(term)
        term.feed(rec._chunk(ev), ev["ch"], ev["t"])
        if not pending or ev["ch"] != "tui" or term.sync:
            continue
        now = visible_state(term)
        for n, before in list(pending.items()):
            if any(before.get(i) != tok for i, tok in now.items()):
                found[n] = ev["t"]
                del pending[n]
    return found


def big_checks(med, n):
    """The figures big-report judges, from the medians MED of its N runs ({"asis" or "settled": [arrival to the
    screen, UI thread, RPC frame read, window CPU]}): [(ok, detail, the runner rule's (check, figure, limit))]."""
    # (each limit held at this machine's speed: times the run's machine factor, 1.00 on the M3 Max they were set on)
    l2, l7, l40, note = MF.limit(2.0), MF.limit(7.0), MF.limit(40.0), MF.note()
    return [
        (med["settled"][1] < l2, "big_png: the UI thread's Lua time for a 5 MB PNG output (the reader's garbage "
         "collected first), median of %d: %.2f ms (limit %g ms%s)" % (n // 2, med["settled"][1], l2, note),
         ("big_png: the UI thread's Lua time, garbage collected first", med["settled"][1], l2)),
        (med["asis"][1] < l2, "big_png: the UI thread's Lua time for a 5 MB PNG output as the editor is (the "
         "reader's garbage paid inside it), median of %d: %.2f ms (limit %g ms%s)"
         % (n // 2, med["asis"][1], l2, note),
         ("big_png: the UI thread's Lua time as the editor is", med["asis"][1], l2)),
        (med["asis"][2] <= l7, "big_png: the pipe's reads of the 5 MB PNG output as the editor is (the reader's "
         "copies and decoding of the frame), median of %d: %.1f ms (limit %g ms%s)"
         % (n // 2, med["asis"][2], l7, note),
         ("big_png: the pipe's reads as the editor is", med["asis"][2], l7)),
        (med["asis"][0] < l40, "big_png: from the arrival of the 5 MB PNG output in Lua to its placement on "
         "the screen, median of %d: %.1f ms (limit %g ms%s)" % (n // 2, med["asis"][0], l40, note),
         ("big_png: from the arrival in Lua to the placement on the screen", med["asis"][0], l40))]


def cmd_big_report(argv):
    """big-report REC RUN WORK N: N runs, the first half as the editor is, the second half with the garbage the Lua
    reader owes collected before the clock starts. Judged: the UI thread's Lua time of the second half (what the
    pipeline costs); the UI thread's Lua time of the first half (the pipeline's calls as the editor is, the
    collector's work that lands in them included); the pipe's reads of the first half (what the editor's reader
    costs: a reader that copies the growing frame at every read fails it); and the arrival to the picture on the
    screen of the first half (the time a user sees)."""
    rec_dir, run, work, n = argv[0], argv[1], argv[2], int(argv[3])
    from vkitty.recording import Recording
    rec = Recording.load(rec_dir)
    offset = clock_offset(rec, work)
    runs = {}
    for i in range(1, n + 1):
        path = os.path.join(work, "big_%d.json" % i)
        if os.path.exists(path):
            with open(path) as fh:
                runs[i] = json.load(fh)
    seen = first_visible_after(rec, {i: h["arrive_ns"] / 1e9 + offset for i, h in runs.items()})
    got = {"asis": [], "settled": []}
    for i in range(1, n + 1):
        h = runs.get(i)
        if h is None:
            print("run %d: no arrival was recorded in the editor" % i)
            continue
        if i not in seen:
            print("run %d: the picture never reached the screen after the arrival" % i)
            continue
        vis = (seen[i] - (h["arrive_ns"] / 1e9 + offset)) * 1000.0
        got["settled" if h.get("settled") else "asis"].append((vis, h["lua_ms"], h["rpc_ms"], h["window_cpu_ms"]))
        by = ", ".join("%s %.2f" % (k, v) for k, v in sorted(h.get("by", {}).items(), key=lambda kv: -kv[1])
                       if not k.startswith(("#", "~")))
        # the UI thread's state over its Lua calls (the editor's counters around each outermost call, D36): printed, the
        # judging stays as it is (the clock starts at the arrival, after the reader has read the frame in that thread)
        st = h.get("state") if isinstance(h.get("state"), dict) else None
        g = ghz(st) if st else None
        state = ("UI thread at %s GHz, %.2f ms on efficiency cores" % ("-" if g is None else "%.2f" % g, st["ecore"])
                 if st else "state unknown")
        print("run %d (%s): arrival to the picture on the screen %.1f ms; UI thread %.2f ms in the Lua calls of the "
              "output (%s), %.2f ms of its CPU in the 400 ms after; RPC frame read %.1f ms; Lua heap %.0f MB; %s"
              % (i, "garbage collected first" if h.get("settled") else "as is", vis, h["lua_ms"], by,
                 h["window_cpu_ms"], h["rpc_ms"], h.get("by", {}).get("#heap_kb", 0) / 1024.0, state))
    if len(got["asis"]) < n // 2 or len(got["settled"]) < n // 2:
        print("FAIL big_png: %d and %d of %d runs produced a measurement" % (len(got["asis"]), len(got["settled"]),
                                                                           n // 2))
        return 1
    med = {k: [statistics.median(v[j] for v in rows) for j in range(4)] for k, rows in got.items()}
    print("big_png medians of %d: as is: arrival to the screen %.1f ms, UI thread %.2f ms (the reader's garbage is "
          "paid inside it), RPC frame read %.1f ms; garbage collected first: arrival to the screen %.1f ms, UI thread "
          "%.2f ms" % (n // 2, med["asis"][0], med["asis"][1], med["asis"][2], med["settled"][0], med["settled"][1]))
    states = []
    for ok, detail, measure in big_checks(med, n):
        state, line = decide(ok, detail, run, "a0", "a1", scaled=True, measure=measure + (" ms", 0.0))
        print(line)
        states.append(state)
    return finish(states)


def cmd_nb_anim(argv):
    """nb-anim OUT GIF: the animation, then a cell of filler text that G scrolls it away for."""
    out, gif = argv[0], argv[1]
    write_nb(out, [
        code_cell(1, "# img1\nplay()", [display("image/gif", read_b64(gif), "<gif>")], 1),
        code_cell(2, "\n".join("filler = %d" % i for i in range(120)))])


def cmd_nb_type(argv):
    """nb-type OUT GIF KIND: a cell to type in, then the animation (KIND gif) or an empty cell (KIND none)."""
    out, gif, kind = argv[0], argv[1], argv[2]
    outputs = [display("image/gif", read_b64(gif), "<gif>")] if kind == "gif" else []
    write_nb(out, [code_cell(1, "# type below"), code_cell(2, "# img2\nplay()", outputs, 2 if outputs else None)])


# ------------------------------------------------------------------------------------------ open_time
def cmd_open_first_image(argv):
    """open-first-image REC OUT: the time the notebook's text is on the screen and the time the first picture is (a
    stored image with a placeholder on the screen), from the start of the recording, as a line of JSON in OUT."""
    from vkitty.recording import Recording
    rec = Recording.load(argv[0])
    term = rec._terminal()
    t_text = t_image = None
    for ev in rec.events:
        kind = ev.get("e")
        if kind == "resize":
            term.resize(ev["cols"], ev["rows"])
            continue
        if kind != "data":
            continue
        term.feed(rec._chunk(ev), ev["ch"], ev["t"])
        if ev["ch"] != "tui" or term.sync:
            continue
        if t_text is None and any("# cell 1" in "".join(r.text) for r in term.active.grid):
            t_text = ev["t"]
        if t_text is not None and t_image is None and visible_state(term):
            t_image = ev["t"]
            break
    with open(argv[1], "w") as fh:
        json.dump({"text_ms": None if t_text is None else t_text * 1000.0,
                   "image_ms": None if t_image is None else t_image * 1000.0}, fh)


OPEN_FIELDS = ("cold_first_ms", "cold_last_ms", "first_ms", "last_ms", "edit_first_ms", "edit_last_ms", "cpu_ms",
               "renders", "edit_renders", "reader_ms", "edit_reader_ms", "reader_bytes", "open_rpc_ms",
               "edit_open_rpc_ms")
OPEN_FIGURES = (("cold_first_ms", "from the start of the session to the first render"),
                ("cold_last_ms", "from the start of the session to the last render"),
                ("first_ms", "from the read to the first render"),
                ("last_ms", "from the read to the last render"),
                ("edit_first_ms", "from :edit to the first render"),
                ("edit_last_ms", "from :edit to the last render"))


# The CPU's state of a session (D36): image_measure.lua writes, for each window from the read (or the :edit) to the
# first render, the counters of the editor (e) and of the backend (b) as "state": {cpu, ecore, ptime, pcyc}, ms on any
# core, ms on the efficiency cores, ms on the performance cores and their cycles (macOS; none elsewhere). A thread woken
# from idle can run on the efficiency cores or at about half the performance cores' clock for tens of ms, the whole
# window, and then the session times the CPU's power state, not the code. A session is clean when in each window and
# process the efficiency cores ran at most STATE_SHARE of the window plus STATE_SLACK ms, and the performance cores'
# clock (where they ran STATE_MIN_P ms or more) was at least STATE_FLOOR of the attempt's highest cold-open editor clock.
# Every figure is judged on the clean sessions, OPEN_CLEAN of each kind at least, with more alternating pairs up to
# OPEN_MAX_PAIRS; fewer is undecided. Counters that are not known count as clean.
STATE_SHARE, STATE_SLACK, STATE_FLOOR, STATE_MIN_P = 0.05, 0.2, 0.80, 0.05
OPEN_CLEAN, OPEN_MAX_PAIRS = 9, 27

# The limit of every open_time figure is the median ratio OPEN_LIMIT, plots against text, on the machine it was set on
# (an M3 Max). What plots add to an open is mostly work that scales with the notebook's bytes (its line count, the
# backend's read of 2.6 or 10.5 MB, the early render); the text twin's open is mostly the editor's own work. A slower
# machine slows those kinds of work by more or less than each other (the ubuntu runner read plots 1.111 to 1.230
# against text where an M3 Max under the same Linux reads 0.93 to 1.08), so the margin over 1 is held at the run's
# machine factor (tests/lib/suite/machine_factor.py ratio: 1 + 0.10 times the factor, at most 1.5): on that Mac at rest
# the limit is OPEN_LIMIT exactly. (A reading of what fresh memory costs against warm memory stood here before; on the
# ubuntu runner it read 8.6 against the 10.0 of Docker's Linux on the M3 Max and widened nothing.)
OPEN_LIMIT = 1.10


def open_limit():
    """The median ratio a figure is held to on this machine."""
    return MF.ratio(OPEN_LIMIT)


def ghz(st):
    """The performance cores' clock in a window (GHz), None when they ran less than STATE_MIN_P ms in it."""
    if not st or st.get("ptime") is None or st["ptime"] < STATE_MIN_P:
        return None
    return st["pcyc"] / (st["ptime"] * 1e6)


def steady_offcore(one):
    """Whether a window's process ran on the efficiency cores alone (at most STATE_MIN_P ms on the performance cores)
    on a machine the run's factor says is slower than the M3 Max (above 1): a process clamped below the default QoS (the
    jobs of the 3 vCPU macOS runner) runs there in every window, so such a window is the machine's steady state, not a
    disturbance, and its figures are judged at the factor. A window split between the two kinds of cores still is one;
    on the M3 Max at rest (factor 1) every window on efficiency cores is."""
    return MF.factor() > 1.0 and one.get("ptime") is not None and one["ptime"] < STATE_MIN_P


def window_faults(st, wall, ref, where):
    """What disturbed a window of WALL ms whose state is ST ({e, b}); REF the attempt's reference clock (GHz)."""
    faults = []
    if not isinstance(st, dict):   # (none known: the editor's encoder writes an empty table as [])
        return faults
    for who, key in (("editor", "e"), ("backend", "b")):
        one = st.get(key)
        if not one:
            continue
        if one["ecore"] > STATE_SHARE * wall + STATE_SLACK and not steady_offcore(one):
            faults.append("%s %s: %.1f ms on efficiency cores" % (who, where, one["ecore"]))
        g = ghz(one)
        if ref is not None and g is not None and g < STATE_FLOOR * ref:
            faults.append("%s %s: %.2f GHz, under 80 %% of %.2f" % (who, where, g, ref))
    return faults


def open_sessions(work, count, tags, ref=None):
    """{kind: rows} of the sessions of the tags (the run numbers) at COUNT cells, each row the open's fields and the
    :edit's (edit_<field>), state_open and state_edit, its faults and whether it is clean; and the reference clock (the
    highest editor clock of the cold opens of these rows, or REF when given)."""
    kinds = {}
    for kind in ("plots", "text"):
        rows = []
        for tag in tags:
            row = {"tag": tag}
            for f in ("open", "edit"):
                with open(os.path.join(work, "%s_%s_%d_%s.json" % (f, kind, count, tag))) as fh:
                    for k, v in json.load(fh).items():
                        row[k if f == "open" else "edit_" + k] = v
            row["state_open"], row["state_edit"] = row.pop("state", None), row.pop("edit_state", None)
            rows.append(row)
        kinds[kind] = rows
    if ref is None:
        clocks = [g for rows in kinds.values() for r in rows for g in [ghz((r["state_open"] or {}).get("e"))]
                  if g is not None]
        ref = max(clocks) if clocks else None
    for rows in kinds.values():
        for r in rows:
            r["faults"] = (window_faults(r["state_open"], r["first_ms"], ref, "at the read")
                           + window_faults(r["state_edit"], r["edit_first_ms"], ref, "at :edit"))
            r["clean"] = not r["faults"]
    return kinds, ref


def open_medians(work, count, tags, ref=None, clean_only=True):
    """{kind: {field: median}} over the clean sessions of the tags at COUNT cells (None for a kind with none; over every
    session with clean_only False), the rows of every session (open_sessions, each with "used": in the median) and the
    reference clock."""
    kinds, ref = open_sessions(work, count, tags, ref)
    med = {}
    for k, rows in kinds.items():
        for r in rows:
            r["used"] = r["clean"] or not clean_only
        used = [r for r in rows if r["used"]]
        med[k] = {f: statistics.median(r[f] for r in used) for f in OPEN_FIELDS} if used else None
    return med, kinds, ref


def session_line(count, kind, r):
    """One line a session: its figures from the read and from :edit, the state of each window and whether it counts."""
    def part(st, who, words):
        one = st.get(who) if isinstance(st, dict) else None
        g = ghz(one) if one else None
        return "%s ms%s at %s GHz" % ("-" if not one else "%.1f" % one["ecore"], words, "-" if g is None else "%.2f" % g)
    so, se = r["state_open"], r["state_edit"]
    return ("open_time %d session %s %s: read %.1f ms, :edit %.1f ms; editor %s at the read, %s at :edit; backend %s "
            "at :edit: %s" % (count, kind, r["tag"], r["first_ms"], r["edit_first_ms"],
                              part(so, "e", " on efficiency cores"), part(se, "e", ""), part(se, "b", ""),
                              "clean" if r["clean"] else "left out (%s)" % "; ".join(r["faults"])))


def cmd_open_clock_check(argv):
    """open-clock-check OPEN EDIT HOLD: the clock's own check (image_measure.sh im_open_clock). The loop was held HOLD ms
    right after the redraw that drew the first render of each open: the first render is timed at the end of that redraw
    (clock "redraw"), before the hold, so the loop's timer saw the render at least HOLD ms after it (loop_first_ms)."""
    hold = float(argv[2])
    states = []
    for path, what in ((argv[0], "the open"), (argv[1], "the :edit")):
        with open(path) as fh:
            row = json.load(fh)
        first, loop_first = row.get("first_ms"), row.get("loop_first_ms")
        ok = (row.get("clock") == "redraw" and first is not None and loop_first is not None
              and loop_first - first >= 0.9 * hold)
        print("%s open_time clock: %s timed its first render at %s ms by %s, the loop's timer saw it at %s ms, after the "
              "loop was held %g ms past that redraw (at least %g ms apart)"
              % ("ok" if ok else "FAIL", what, "-" if first is None else "%.1f" % first, row.get("clock") or "the timer",
                 "-" if loop_first is None else "%.1f" % loop_first, hold, 0.9 * hold))
        states.append("ok" if ok else "fail")
    return finish(states)


def cmd_open_clean(argv):
    """open-clean WORK COUNT TAG...: how many sessions of each kind the CPU's state left clean (plots=P text=T)."""
    work, count, tags = argv[0], int(argv[1]), argv[2:]
    kinds, _ = open_sessions(work, count, tags)
    print("plots=%d text=%d" % (sum(r["clean"] for r in kinds["plots"]), sum(r["clean"] for r in kinds["text"])))


def print_open(count, what, med, kinds):
    for kind in ("plots", "text"):
        m = med[kind]
        if m is None:
            print("open_time %d %s %-5s: no clean session" % (count, what, kind))
            continue
        n = sum(r["used"] for r in kinds[kind])
        print("open_time %d %s %-5s: cold first render %.1f ms (last %.1f); from the read %.1f ms (last %.1f); from "
              ":edit %.1f ms (last %.1f); %.0f and %.0f renders, %.1f ms of the thread's CPU; the answer to open %.1f "
              "ms (:edit %.1f), the pipe's reads in it %.1f ms (:edit %.1f) for %.1f MB (medians of %d); cold first "
              "renders: %s"
              % (count, what, kind, m["cold_first_ms"], m["cold_last_ms"], m["first_ms"], m["last_ms"],
                 m["edit_first_ms"], m["edit_last_ms"], m["renders"], m["edit_renders"], m["cpu_ms"],
                 m["open_rpc_ms"], m["edit_open_rpc_ms"], m["reader_ms"], m["edit_reader_ms"],
                 m["reader_bytes"] / 1e6, n, " ".join("%.0f" % r["cold_first_ms"] for r in kinds[kind] if r["used"])))


def stage_median(rows, fn):
    """The median of fn(row) over ROWS where it is known (None when it is known for none)."""
    vals = []
    for r in rows:
        try:
            v = fn(r)
        except (KeyError, TypeError):
            v = None
        if v is not None:
            vals.append(v)
    return statistics.median(vals) if vals else None


def figure_stages(f):
    """The stages of the figure F (a field of OPEN_FIGURES), each (name, fn of a session's row): what the window from
    the read (or the :edit) to the first render spent, the start of the session before the read for a cold figure, the
    time after the first render for a last one. The stages of a first render add up to it (the rest is what the editor
    did besides: the scheduling of the open, the buffer's lines, the cell mode, the windows)."""
    w = "edit_" if f.startswith("edit_") else ""

    def get(k):
        return lambda r: r.get(w + k)

    def rest(r):
        parts = [r.get(w + k) for k in ("count_ms", "open_rpc_ms", "render_ms")]
        if any(p is None for p in parts):
            return None
        return r[w + "first_ms"] - sum(parts)
    stages = []
    if f.startswith("cold_"):
        stages.append(("the start of the session before the read", lambda r: r["cold_first_ms"] - r["first_ms"]))
    stages += [("the line count", get("count_ms")), ("the answer to open", get("open_rpc_ms")),
               ("  the backend's open in it (its log)", get("core_open_ms")),
               ("  the pipe's reads in it", get("reader_ms")), ("the early render", get("render_ms")),
               ("  the image calls before the first render (IM_DIAG)", get("image_ms")),
               ("the rest of the editor", rest)]
    if f.endswith("last_ms"):
        stages.append(("after the first render", lambda r: r[w + "last_ms"] - r[w + "first_ms"]))
    return w, stages


# The stages every session must have recorded in both windows (the read's and the :edit's): without them a figure over
# its limit names no stage. The image calls are recorded with IM_DIAG only, the fill only where the backend skimmed.
STAGES_NEEDED = (("count_ms", "the line count"), ("open_rpc_ms", "the answer to open"), ("render_ms", "the early render"),
                 ("core_open_ms", "the backend's open from its log"))


def print_stages(count, kinds):
    """open_time COUNT stages: for each figure, the median of each stage over the sessions the figure is judged on, of
    plots and of text and their difference, so that a figure over its limit names the stage that holds the extra
    (families.md T7). A stage nothing measured in these sessions (the image calls without IM_DIAG) prints as -.
    Returns what of STAGES_NEEDED some session did not record (["plots: the line count at :edit (3 sessions)", ...])."""
    missing = []
    for k in ("plots", "text"):
        for key, name in STAGES_NEEDED:
            for w, where in (("", "at the read"), ("edit_", "at :edit")):
                n = sum(1 for r in kinds[k] if r.get("used") and r.get(w + key) is None)
                if n:
                    missing.append("%s: %s %s (%d sessions)" % (k, name, where, n))
    def num(v):
        return "-" if v is None else "%.2f" % v

    for f, what in OPEN_FIGURES:
        w, stages = figure_stages(f)
        used = {k: [r for r in kinds[k] if r.get("used")] for k in ("plots", "text")}
        parts = []
        for name, fn in [("the figure", lambda r, f=f: r[f])] + stages:
            p, t = stage_median(used["plots"], fn), stage_median(used["text"], fn)
            d = "" if p is None or t is None else " (%+.2f)" % (p - t)
            parts.append("%s %s / %s%s" % (name.strip(), num(p), num(t), d))
        extra = []
        for name, key, scale, unit in (("the answer", "reader_bytes", 1e-3, "KB"),
                                       ("the backend's fill after it", "core_fill_ms", 1.0, "ms"),
                                       ("stand-ins", "core_stand_ins", 1.0, ""), ("renders", "renders", 1.0, "")):
            if key == "renders" and not f.endswith("last_ms"):
                continue
            p = stage_median(used["plots"], lambda r, k=w + key: r.get(k))
            t = stage_median(used["text"], lambda r, k=w + key: r.get(k))
            extra.append("%s %s / %s%s" % (name, "-" if p is None else "%.0f" % (p * scale) if unit != "ms" else num(p),
                                           "-" if t is None else "%.0f" % (t * scale) if unit != "ms" else num(t),
                                           " " + unit if unit else ""))
        print("open_time %d stages %s, plots / text in ms (medians of %d and %d sessions): %s; %s"
              % (count, what, len(used["plots"]), len(used["text"]), "; ".join(parts), "; ".join(extra)))
    return missing


def cmd_open_report(argv):
    """open-report WORK RUN COUNT ASIS_N TAG...: the sessions TAG... (the run numbers, alternating pairs) of each kind at
    COUNT cells (open_<kind>_<count>_<tag>.json and edit_<kind>_<count>_<tag>.json), read with the linear reader, one
    line each with the CPU's state of its windows. Every figure is judged on the sessions that state left clean (D36,
    above; OPEN_CLEAN of each kind at least, else every figure is undecided), each the median ratio of the notebook of
    plots to the one with text outputs, at most 1.10 (OPEN_LIMIT, held at the machine factor: open_limit): the
    first render (the notebook on the screen) and the last render
    of the open (the moment the notebook stands as it will stay: the follow-up render a notebook gets, the rows of its
    images and the first transmissions are all done), each from the start of the session (`nvim notebook.ipynb`), from
    the read of its file and from an :edit in the running editor. Printed beside them: the ASIS_N pairs read by the
    editor's own reader (..._asis<i>.json) with their state and ratios, and what the backend's pipe cost the UI thread
    until the first render in each."""
    work, run, count, asis_n, tags = argv[0], argv[1], int(argv[2]), int(argv[3]), argv[4:]
    med, kinds, ref = open_medians(work, count, tags)
    linear = all(r.get("reader_linear") for rows in kinds.values() for r in rows)
    print("open_time %d: judged with %s" % (count, "the linear stand-in for this tree's reader of the backend's pipe"
                                            if linear else "the editor's own reader of the backend's pipe"))
    for kind in ("plots", "text"):
        for r in kinds[kind]:
            print(session_line(count, kind, r))
    pc, tc = (sum(r["clean"] for r in kinds[k]) for k in ("plots", "text"))
    print("open_time %d: judged on %d of %d sessions of plots and %d of %d of text that the CPU's state left clean "
          "(efficiency cores at most 5 %% of the window + 0.2 ms, performance cores at 80 %% of %s GHz or more)"
          % (count, pc, len(kinds["plots"]), tc, len(kinds["text"]), "-" if ref is None else "%.2f" % ref))
    decided = pc >= OPEN_CLEAN and tc >= OPEN_CLEAN
    print_open(count, "judged", med, kinds)
    missing = print_stages(count, kinds)
    waits = []
    for tag in tags:
        path = os.path.join(work, "first_image_%d_%s.json" % (count, tag))
        if os.path.exists(path):
            with open(path) as fh:
                row = json.load(fh)
            if row["text_ms"] is not None and row["image_ms"] is not None:
                waits.append(row["image_ms"] - row["text_ms"])
    if waits:
        print("open_time %d: the first picture is on the screen %.0f ms after the notebook's text (median of %d; the "
              "runs: %s)" % (count, statistics.median(waits), len(waits), " ".join("%.0f" % w for w in waits)))
    states = []
    if asis_n:
        # (the as-is pairs, read by the editor's own reader: printed with their state, their medians over every one of
        # them; the ratios are not judged here, the pipe's reads with plots are, below)
        amed, akinds, _ = open_medians(work, count, ["asis%d" % i for i in range(1, asis_n + 1)], ref, False)
        for kind in ("plots", "text"):
            for r in akinds[kind]:
                print(session_line(count, kind, r))
        print_open(count, "as is", amed, akinds)
        p, t = amed["plots"], amed["text"]
        print("open_time %d as is (the editor's own reader, printed, not judged): %s"
              % (count, "; ".join("%s %.3f (%+.1f ms)" % (what, p[f] / t[f], p[f] - t[f]) for f, what in OPEN_FIGURES)))
        for f, rf, what in (("first_ms", "reader_ms", "from the read"), ("edit_first_ms", "edit_reader_ms", "from :edit")):
            print("open_time %d as is: the pipe's reads %s to the first render %.1f ms with plots against %.1f ms with "
                  "text (the judged runs: %s)" % (count, what, p[rf], t[rf], "%.1f and %.1f" % (med["plots"][rf],
                                                                                              med["text"][rf])
                                                  if med["plots"] and med["text"] else "-"))
        # the as-is pipe reads with plots are judged: at most 7 ms to the first render at every count, from the read
        # and from :edit. The editor's reader is linear, so they cost about as much as the bytes the answer to open
        # carries, and with stand-ins that is small (about 256 bytes a plot); a reader that copies the frame at each
        # read, or an open that carries the image bytes (160 plots: 7.7 MB, about 42 to 50 ms through the old reader),
        # fails them. A reader that copies the frame of a 5 MB output at each read is judged by big_png's as-is
        # pipe-read line. The bytes term proves the hook timed the answer to open. The window is the as-is sessions'
        # own (marks o1 to the end of the run)
        floor = 100 * count
        l7 = MF.limit(7.0)
        for rf, bf, what in (("reader_ms", "reader_bytes", "from the read"),
                             ("edit_reader_ms", "edit_reader_bytes", "from :edit")):
            got = min(r[bf] for r in akinds["plots"])
            ok = amed["plots"][rf] <= l7 and got >= floor
            # (the runner rule for the time only: an answer that carried too few bytes timed nothing, and fails)
            measure = (("open_time %d as is: the pipe's reads %s" % (count, what), amed["plots"][rf], l7, " ms", 0.0)
                       if got >= floor else None)
            state, line = decide(ok, "open_time %d as is: the pipe's reads %s to the first render with plots, median of "
                                 "%d: %.1f ms for at least %.1f kB (limit %g ms%s, at least %.1f kB)"
                                 % (count, what, asis_n, amed["plots"][rf], got / 1e3, l7, MF.note(), floor / 1e3),
                                 run, "o1", "e", scaled=True, measure=measure)
            print(line)
            states.append(state)
    limit = open_limit()
    limit_text = ("limit %.2f" % OPEN_LIMIT if limit == OPEN_LIMIT
                  else "limit %.3f: %.2f at x%.2f for this machine" % (limit, OPEN_LIMIT, MF.factor()))
    for f, what in OPEN_FIGURES:
        if not decided:
            print("UNDECIDED open_time %d %s: %d clean sessions of plots and %d of text, %d needed (the CPU's state "
                  "disturbed the rest; the limit is not relaxed)" % (count, what, pc, tc, OPEN_CLEAN))
            states.append("undecided")
            continue
        p, t = med["plots"], med["text"]
        ratio = p[f] / t[f]
        state, line = decide(ratio <= limit, "open_time %d %s: median ratio of %d and %d clean sessions %.3f "
                             "(%+.1f ms; %s)" % (count, what, pc, tc, ratio, p[f] - t[f], limit_text), run, "o0", "o1",
                             scaled=True, measure=("open_time %d %s, plots against text" % (count, what), ratio,
                                                   limit, "", 1.0))
        print(line)
        states.append(state)
    if missing:
        print("FAIL open_time %d: the stages of the open were not recorded, so a figure names no stage: %s"
              % (count, "; ".join(missing)))
        states.append("fail")
    return finish(states)


def _rule_session(work, kind, tag, edit_first, e_open=(0.0, 3.6), e_edit=(0.0, 3.6), b_edit=(0.0, 3.5), state=True,
                  stages=None, reader=(1.0, 40000)):
    """open-rule-check: the made-up files of one session at 160 cells; each state given as (ms on efficiency cores,
    the performance cores' GHz) over 10 ms on the performance cores; STAGES, the stage fields of both windows; READER,
    the pipe's reads to the first render in both windows (ms, bytes)."""
    def st(ecore, g):
        # (g None: the window ran on the efficiency cores alone)
        if g is None:
            return {"cpu": ecore, "ecore": ecore, "ptime": 0.0, "pcyc": 0.0}
        return {"cpu": 10.0 + ecore, "ecore": ecore, "ptime": 10.0, "pcyc": 10.0 * 1e6 * g}
    rows = {"open": {"first_ms": 50.0, "last_ms": 300.0, "renders": 5, "cpu_ms": 80.0, "reader_ms": reader[0],
                     "reader_reads": 3, "reader_bytes": reader[1], "open_rpc_ms": 6.0, "reader_linear": True,
                     "cold_first_ms": 70.0, "cold_last_ms": 320.0},
            "edit": {"first_ms": edit_first, "last_ms": 200.0, "renders": 4, "cpu_ms": 60.0, "reader_ms": reader[0],
                     "reader_reads": 3, "reader_bytes": reader[1], "open_rpc_ms": 5.0, "reader_linear": True}}
    if state:
        rows["open"]["state"] = {"e": st(*e_open)}
        rows["edit"]["state"] = {"e": st(*e_edit), "b": st(*b_edit)}
    for row in rows.values():
        row.update(stages or {})
    for f, row in rows.items():
        with open(os.path.join(work, "%s_%s_160_%s.json" % (f, kind, tag)), "w") as fh:
            json.dump(row, fh)


def cmd_open_rule_check(argv):
    """open-rule-check: the session rule of open-report (D36) on made-up sessions at 160 cells, twelve of each kind, in a
    folder of its own (removed after) with an empty run folder (a missed limit then fails with no host numbers). Prints
    "ok open rule: ..." or "FAIL open rule: ... -- ..." for each case; exit status 1 on any failure."""
    import contextlib
    import io
    import shutil
    import tempfile

    # (case f: the stages of each window, as image_measure.lua writes them; the text has no image calls and no fill)
    plots_stages = {"count_ms": 0.5, "render_ms": 3.0, "core_open_ms": 2.0, "core_fill_ms": 1.5, "core_stand_ins": 160,
                    "image_ms": 1.25}
    text_stages = {"count_ms": 0.1, "render_ms": 2.0, "core_open_ms": 1.0, "core_stand_ins": 0}

    def build(work, plots_clean_ms=15.0, plots9_bad=False, case_c=False, state=True, unstaged=(), asis=None,
              offcore=False):
        # (asis: the pipe's reads (ms, bytes) of three as-is pairs, read by the editor's own reader)
        for tag in ("asis1", "asis2", "asis3") if asis else ():
            _rule_session(work, "plots", tag, 50.0, state=state, stages=plots_stages, reader=asis)
            _rule_session(work, "text", tag, 50.0, state=state, stages=text_stages, reader=(1.0, 40000))
        if offcore:
            # (every window on the efficiency cores alone, as a clamped process runs: no time on the performance cores)
            for tag in range(1, 13):
                for kind, ms_ in (("text", 17.0), ("plots", plots_clean_ms)):
                    _rule_session(work, kind, tag, ms_, e_open=(12.0, None), e_edit=(12.0, None), b_edit=(3.0, None),
                                  stages=text_stages if kind == "text" else plots_stages)
            return
        for tag in range(1, 13):
            _rule_session(work, "text", tag, 17.0, state=state, stages=text_stages)
            if tag <= 9 and not (plots9_bad and tag == 9):
                _rule_session(work, "plots", tag, plots_clean_ms, state=state,
                              stages=None if tag in unstaged else plots_stages)
            elif case_c and tag == 10:
                _rule_session(work, "plots", tag, 45.0, e_edit=(0.0, 1.8), stages=plots_stages)
            elif case_c and tag == 11:
                _rule_session(work, "plots", tag, 45.0, b_edit=(0.0, 1.8), stages=plots_stages)
            elif case_c and tag == 12:
                _rule_session(work, "plots", tag, 45.0, e_open=(12.0, 3.6), stages=plots_stages)
            else:
                _rule_session(work, "plots", tag, 45.0, e_edit=(12.0, 3.6), state=state, stages=plots_stages)

    def has(text):
        return ("prints '%s'" % text, lambda out: text in out)

    def session(kind, tag, end):
        def check(out):
            line = [ln for ln in out.splitlines() if ln.startswith("open_time 160 session %s %d:" % (kind, tag))]
            return len(line) == 1 and line[0].endswith(end)
        return ("the session %s %d ends '%s'" % (kind, tag, end), check)

    left = ": left out (editor at :edit: 12.0 ms on efficiency cores)"
    edit_first = "open_time 160 from :edit to the first render: median ratio of "

    def asis_reads(what, ms, kb):
        return "open_time 160 as is: the pipe's reads %s to the first render with plots, median of 3: %.1f ms for " \
               "at least %.1f kB (limit 7 ms, at least 16.0 kB)" % (what, ms, kb)
    # (every case at the machine factor it names, 1 unless it says: the figures are made up, so they read the same on
    # every machine)
    cases = (
        ("a: three disturbed sessions of plots left out, the figures judged on 9 and 12 clean ones", {}, 0,
         [session("plots", t, ": clean") for t in range(1, 10)] + [session("plots", t, left) for t in (10, 11, 12)]
         + [has("judged on 9 of 12 sessions of plots and 12 of 12 of text that the CPU's state left clean"),
            has("ok " + edit_first + "9 and 12 clean sessions 0.882"),
            has("ok open_time 160 from the read to the first render: median ratio of 9 and 12 clean sessions 1.000")]),
        ("b: the clean sessions of plots over the limit fail it", {"plots_clean_ms": 20.0}, 1,
         [has("FAIL " + edit_first + "9 and 12 clean sessions 1.176")]),
        ("c: a window at half the reference clock (editor or backend at :edit) or on efficiency cores at the read is "
         "left out", {"case_c": True}, 0,
         [session("plots", 10, ": left out (editor at :edit: 1.80 GHz, under 80 % of 3.60)"),
          session("plots", 11, ": left out (backend at :edit: 1.80 GHz, under 80 % of 3.60)"),
          session("plots", 12, ": left out (editor at the read: 12.0 ms on efficiency cores)"),
          has("ok " + edit_first + "9 and 12 clean sessions 0.882")]),
        ("d: 8 clean sessions of plots leave every figure undecided", {"plots9_bad": True}, 3,
         [has("UNDECIDED " + "open_time 160 from :edit to the first render: 8 clean sessions of plots and 12 of text, "
              "9 needed (the CPU's state disturbed the rest; the limit is not relaxed)"),
          ("six figures undecided", lambda out: sum(ln.startswith("UNDECIDED open_time 160 ")
                                                    for ln in out.splitlines()) == 6)]),
        ("e: sessions with no state all count", {"state": False}, 0,
         [has("judged on 12 of 12 sessions of plots and 12 of 12 of text"),
          has("ok " + edit_first + "12 and 12 clean sessions 0.882"),
          has("editor - ms on efficiency cores at - GHz at the read, - ms at - GHz at :edit; backend - ms at - GHz")]),
        ("f: each figure printed with its stages, plots against text, over the sessions it is judged on", {}, 0,
         [has("open_time 160 stages from the read to the first render, plots / text in ms (medians of 9 and 12 "
              "sessions): the figure 50.00 / 50.00 (+0.00); the line count 0.50 / 0.10 (+0.40); the answer to open "
              "6.00 / 6.00 (+0.00); the backend's open in it (its log) 2.00 / 1.00 (+1.00); the pipe's reads in it "
              "1.00 / 1.00 (+0.00); the early render 3.00 / 2.00 (+1.00); the image calls before the first render "
              "(IM_DIAG) 1.25 / -; the rest of the editor 40.50 / 41.90 (-1.40); the answer 40 / 40 KB; the "
              "backend's fill after it 1.50 / - ms; stand-ins 160 / 0"),
          has("open_time 160 stages from :edit to the first render, plots / text in ms (medians of 9 and 12 sessions): "
              "the figure 15.00 / 17.00 (-2.00); the line count 0.50 / 0.10 (+0.40); the answer to open 5.00 / 5.00 "
              "(+0.00)"),
          has("the rest of the editor 6.50 / 9.90 (-3.40)"),
          has("open_time 160 stages from the start of the session to the first render, plots / text in ms (medians of "
              "9 and 12 sessions): the figure 70.00 / 70.00 (+0.00); the start of the session before the read 20.00 / "
              "20.00 (+0.00); the line count"),
          has("after the first render 250.00 / 250.00 (+0.00); the answer 40 / 40 KB; the backend's fill after it "
              "1.50 / - ms; stand-ins 160 / 0; renders 5 / 5"),
          has("after the first render 185.00 / 183.00 (+2.00)"),
          ("six stage lines", lambda out: sum(ln.startswith("open_time 160 stages ") for ln in out.splitlines()) == 6)]),
        ("g: a judged session that recorded no stages fails the figures' report", {"unstaged": (3,)}, 1,
         [has("FAIL open_time 160: the stages of the open were not recorded, so a figure names no stage: plots: the "
              "line count at the read (1 sessions); plots: the line count at :edit (1 sessions)"),
          has("ok " + edit_first + "9 and 12 clean sessions 0.882")]),
        ("h: the as-is pipe reads with plots, from the read and from :edit, are judged: at most 7 ms for at least 100 "
         "bytes a plot", {"asis": (6.9, 40000)}, 0,
         [has("ok " + asis_reads("from the read", 6.9, 40.0)), has("ok " + asis_reads("from :edit", 6.9, 40.0))]),
        ("i: a reader that spends 42 ms in the pipe's reads fails both lines", {"asis": (42.0, 40000)}, 1,
         [has("FAIL " + asis_reads("from the read", 42.0, 40.0) + "; no host numbers"),
          has("FAIL " + asis_reads("from :edit", 42.0, 40.0) + "; no host numbers"),
          has("ok " + edit_first + "9 and 12 clean sessions 0.882")]),
        ("j: an answer of under 100 bytes a plot (nothing of it timed) fails both lines", {"asis": (0.1, 8000)}, 1,
         [has("FAIL " + asis_reads("from the read", 0.1, 8.0) + "; no host numbers"),
          has("FAIL " + asis_reads("from :edit", 0.1, 8.0) + "; no host numbers")]),
        ("k: plots 1.176 against text at a machine factor of 2: the limit 1.20 passes it",
         {"plots_clean_ms": 20.0, "factor": 2.0}, 0,
         [has("ok " + edit_first + "9 and 12 clean sessions 1.176 (+3.0 ms; limit 1.200: 1.10 at x2.00 for this "
              "machine)")]),
        ("l: the same at a factor of 1: the limit 1.10 fails it",
         {"plots_clean_ms": 20.0}, 1,
         [has("FAIL " + edit_first + "9 and 12 clean sessions 1.176 (+3.0 ms; limit 1.10)")]),
        ("m: every window on the efficiency cores alone at a factor of 3 (a clamped, steady machine): every session "
         "clean, the figures judged at 1.30", {"offcore": True, "plots_clean_ms": 20.0, "factor": 3.0}, 0,
         [has("judged on 12 of 12 sessions of plots and 12 of 12 of text that the CPU's state left clean"),
          has("ok " + edit_first + "12 and 12 clean sessions 1.176 (+3.0 ms; limit 1.300: 1.10 at x3.00 for this "
              "machine)")]),
        ("n: the same windows at a factor of 1 (on the M3 Max, a window on the efficiency cores is a disturbance): "
         "every figure undecided", {"offcore": True, "plots_clean_ms": 20.0}, 3,
         [has("judged on 0 of 12 sessions of plots and 0 of 12 of text"),
          session("plots", 1, ": left out (editor at the read: 12.0 ms on efficiency cores; editor at :edit: 12.0 ms "
                              "on efficiency cores; backend at :edit: 3.0 ms on efficiency cores)")]),
        ("o: a window split between the two kinds of cores is still left out at a factor of 3",
         {"case_c": True, "factor": 3.0}, 0,
         [session("plots", 12, ": left out (editor at the read: 12.0 ms on efficiency cores)")]),
        ("p: the as-is pipe reads at a factor of 2: 13 ms is within the 7 ms held at it", {"asis": (13.0, 40000),
                                                                                         "factor": 2.0}, 0,
         [has("ok open_time 160 as is: the pipe's reads from the read to the first render with plots, median of 3: "
              "13.0 ms for at least 40.0 kB (limit 14 ms (x2.00 for this machine), at least 16.0 kB)")]),
        # the runner rule (machine_factor.py report): every case above runs off a runner, these on one
        ("t: on a GitHub runner, case l's 1.176 against the limit 1.10 is within 3 times its margin: reported, not "
         "failed", {"plots_clean_ms": 20.0, "runner": True}, 0,
         [has("ok " + edit_first + "9 and 12 clean sessions 1.176 (+3.0 ms; limit 1.10); over its limit on a GitHub "
              "runner"),
          has("\nREPORT open_time 160 from :edit to the first render, plots against text: 1.176 over its limit 1.1, "
              "within 3 times it on a GitHub runner: reported, not failed\n")]),
        ("u: round 3's figure on the ubuntu runner, 1.205 at its factor of 1.18 (limit 1.118): reported, not failed",
         {"plots_clean_ms": 20.485, "runner": True, "factor": 1.18}, 0,
         [has("REPORT open_time 160 from :edit to the first render, plots against text: 1.205 over its limit 1.118 (x1.18 "
              "for this machine), within 3 times it on a GitHub runner: reported, not failed")]),
        ("v: on a runner, plots twice text (beyond 1.30, 3 times the margin) fails", {"plots_clean_ms": 34.0,
                                                                                    "runner": True}, 1,
         [has("FAIL " + edit_first + "9 and 12 clean sessions 2.000"),
          ("no REPORT line", lambda out: "REPORT" not in out)]),
        ("w: on a runner, the as-is pipe reads at 13 ms against 7 are reported, not failed",
         {"asis": (13.0, 40000), "runner": True}, 0,
         [has("REPORT open_time 160 as is: the pipe's reads from the read: 13 ms over its limit 7 ms, within 3 times it "
              "on a GitHub runner: reported, not failed")]),
        ("x: on a runner, an answer of under 100 bytes a plot still fails both lines (that part times nothing)",
         {"asis": (0.1, 8000), "runner": True}, 1,
         [has("FAIL " + asis_reads("from the read", 0.1, 8.0) + "; no host numbers"),
          ("no REPORT line", lambda out: "REPORT" not in out)]),
        ("y: on a runner, 42 ms pipe reads (6 times the limit) fail", {"asis": (42.0, 40000), "runner": True}, 1,
         [has("FAIL " + asis_reads("from the read", 42.0, 40.0) + "; no host numbers")]),
    )
    bad = 0
    for what, opts, want, checks in cases:
        d = tempfile.mkdtemp(prefix="jnv_open_rule_")
        try:
            work, run = os.path.join(d, "work"), os.path.join(d, "run")
            os.makedirs(work)
            os.makedirs(run)
            opts = dict(opts)
            factor = opts.pop("factor", 1.0)
            runner = opts.pop("runner", False)
            build(work, **opts)
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf), MF.pinned(factor), MF.runner_pinned(runner):
                rc = cmd_open_report([work, run, "160", "3" if opts.get("asis") else "0"]
                                     + [str(t) for t in range(1, 13)])
            out = buf.getvalue()
        finally:
            shutil.rmtree(d, ignore_errors=True)
        got = ([] if rc == want else ["returned %s, not %d" % (rc, want)]) + [c for c, ok in checks if not ok(out)]
        if got:
            bad += 1
            print("FAIL open rule: %s -- %s" % (what, "; ".join(got)))
            print("\n".join("  | " + ln for ln in out.splitlines()))
        else:
            print("ok open rule: %s" % what)
    # the limit itself: OPEN_LIMIT at a factor of 1, the margin times the factor above it, at most the ratio cap
    near = lambda a, b: abs(a - b) < 1e-9
    for what, f, want in (("q: at a factor of 1 the limit is 1.10", 1.0, 1.10),
                          ("r: at a factor of 2.5 the limit is 1.25", 2.5, 1.25),
                          ("s: at a factor of 8 the limit is the cap, %.2f" % MF.RATIO_CAP, 8.0, MF.RATIO_CAP)):
        with MF.pinned(f):
            got = open_limit()
        if near(got, want):
            print("ok open rule: %s" % what)
        else:
            bad += 1
            print("FAIL open rule: %s -- %r" % (what, got))
    return 1 if bad else 0


# ------------------------------------------------------------------------------------------ latency_60k
# the letters typed (not o, which opens the line, and not i)
TYPED = "abcdefghjklmnpqrstuv"

def echo_latencies(rec_dir, work, tag, typed):
    """The time from each typed letter reaching the editor to the terminal showing it: the keys the editor
    logged (keys_<tag>.json, its clock) against the recording (align_<tag>.json and the marks)."""
    from vkitty.recording import Recording
    rec = Recording.load(rec_dir)
    with open(os.path.join(work, "align_%s.json" % tag)) as fh:
        aligns = json.load(fh)
    with open(os.path.join(work, "keys_%s.json" % tag)) as fh:
        keys = json.load(fh)
    best = None
    for a in aligns:
        name = "align%d" % a["i"]
        if name in rec.marks:
            off = rec.events[rec.marks[name]]["t"] - a["ns"] / 1e9
            best = off if best is None else min(best, off)
    if best is None:
        raise SystemExit("%s: no align mark in the recording" % tag)
    # the keys after the one that opened the line: the letters typed
    start = next((i for i, k in enumerate(keys) if k["k"] == "o"), None)
    letters = [] if start is None else keys[start + 1:start + 1 + len(typed)]
    sent = [(k["ns"] / 1e9 + best) for k in letters]
    term = rec._terminal()
    got = [None] * len(sent)
    for ev in rec.events:
        kind = ev.get("e")
        if kind == "resize":
            term.resize(ev["cols"], ev["rows"])
            continue
        if kind != "data":
            continue
        term.feed(rec._chunk(ev), ev["ch"], ev["t"])
        if ev["ch"] != "tui" or term.sync or all(g is not None for g in got):
            continue
        pending = [j for j in range(len(sent)) if got[j] is None and ev["t"] >= sent[j]]
        if not pending:
            continue
        rows = ["".join(r.text) for r in term.active.grid]
        for j in pending:
            want = "".join(k["k"] for k in letters[:j + 1])
            if any(want in r for r in rows):
                got[j] = ev["t"] - sent[j]
    return [g * 1000.0 if g is not None else None for g in got], len(sent)


def pct(values, q):
    v = sorted(values)
    return v[min(len(v) - 1, int(round(q * (len(v) - 1))))]


def latency_checks(d50, d90):
    """The figures latency-report judges, from the echo's median D50 and 90th percentile D90 beyond the same keys with no
    GIF (ms): [(ok, detail, the runner rule's (check, figure, limit))]."""
    # (+40 and +80 ms on the M3 Max they were set on, held at this machine's speed: times the run's machine factor; the
    # GIF's frames are paced by timers, which a macOS runner clamped below the default QoS wakes up to five times late)
    l40, l80, note = MF.limit(40.0), MF.limit(80.0), MF.note()
    return [
        (d50 <= l40, "latency_60k: the echo's median is %+.0f ms beyond the same keys with no GIF "
         "(limit +%g ms%s)" % (d50, l40, note), ("latency_60k: the echo's median beyond no GIF", d50, l40)),
        (d90 <= l80, "latency_60k: the echo's 90th percentile is %+.0f ms beyond the same keys "
         "with no GIF (limit +%g ms%s)" % (d90, l80, note),
         ("latency_60k: the echo's 90th percentile beyond no GIF", d90, l80))]


def cmd_measure_rule_check(argv):
    """measure-rule-check: the runner rule (tests/lib/suite/machine_factor.py report) through the figures of big-report
    and latency-report, made up, with an empty run folder (a missed limit then has no host numbers): on a GitHub runner
    at the runner's machine factor round 3's figures (big_png's UI thread 3.27 ms against 2.36 on the ubuntu runner,
    latency_60k's +178 ms against +170 on the macOS one) are reported and pass, and 3.5 times a limit fails; off a
    runner at a factor of 1 a figure 1.1 times its limit fails. Prints "ok measure rule: ..." or "FAIL measure rule:
    ... -- ..."; exit status 1 on any failure."""
    import shutil
    import tempfile

    def big(asis_ui):
        return lambda: big_checks({"asis": [33.8, asis_ui, 5.7, 0.0], "settled": [28.6, 1.08, 0.0, 0.0]}, 10)
    cases = (
        ("big_png on the ubuntu runner (x1.18): the UI thread's 3.27 ms against 2.36 is reported", big(3.27), 1.18,
         True, "ok", "REPORT big_png: the UI thread's Lua time as the editor is: 3.27 ms over its limit 2.36 ms (x1.18 "
         "for this machine), within 3 times it on a GitHub runner: reported, not failed"),
        ("big_png on a runner: 3.5 times the limit fails", big(3.5 * 2.36), 1.18, True, "fail", None),
        ("big_png off a runner at x1.00: 1.1 times the limit fails", big(2.2), 1.0, False, "fail", None),
        ("latency_60k on the macos runner (x4.25): +178 ms against +170 is reported", lambda: latency_checks(178, 207),
         4.25, True, "ok", "REPORT latency_60k: the echo's median beyond no GIF: 178 ms over its limit 170 ms (x4.25 "
         "for this machine), within 3 times it on a GitHub runner: reported, not failed"),
        ("latency_60k on a runner: 3.5 times the limit fails", lambda: latency_checks(3.5 * 170, 207), 4.25, True,
         "fail", None),
        ("latency_60k off a runner at x1.00: 1.1 times the limit fails", lambda: latency_checks(44, 50), 1.0, False,
         "fail", None),
    )
    bad = 0
    for what, figures, factor, runner, want, line in cases:
        d = tempfile.mkdtemp(prefix="jnv_measure_rule_")
        try:
            out, states = [], []
            with MF.pinned(factor), MF.runner_pinned(runner):
                for ok, detail, measure in figures():
                    state, said = decide(ok, detail, d, "a0", "a1", scaled=True, measure=measure + (" ms", 0.0))
                    states.append(state)
                    out.append(said)
        finally:
            shutil.rmtree(d, ignore_errors=True)
        text = "\n".join(out)
        got = "fail" if "fail" in states else "ok"
        problems = ([] if got == want else ["%s, not %s" % (got, want)])
        if line is not None and line not in text.split("\n"):
            problems.append("no line %r" % line)
        if line is None and "REPORT" in text:
            problems.append("a REPORT line")
        if problems:
            bad += 1
            print("FAIL measure rule: %s -- %s" % (what, "; ".join(problems)))
            print("\n".join("  | " + ln for ln in text.splitlines()))
        else:
            print("ok measure rule: %s" % what)
    return 1 if bad else 0


def cmd_latency_report(argv):
    """latency-report WORK RUN REC_GIF REC_NONE N: the echo of N typed letters above the GIF against the same
    letters with no GIF in the notebook: median at most 40 ms more, 90th percentile at most 80 ms more."""
    work, run, rec_gif, rec_none, n = argv[0], argv[1], argv[2], argv[3], int(argv[4])
    typed = TYPED[:n]
    with_gif, n1 = echo_latencies(rec_gif, work, "gif", typed)
    without, n2 = echo_latencies(rec_none, work, "none", typed)
    for tag, vals, cnt in (("with the GIF", with_gif, n1), ("without it", without, n2)):
        print("latency_60k %s: %d of %d keys echoed: %s" % (
            tag, len([v for v in vals if v is not None]), n,
            " ".join("-" if v is None else "%.0f" % v for v in vals)))
    if any(v is None for v in with_gif + without) or n1 < n or n2 < n:
        print("FAIL latency_60k: a typed key never reached the screen (or was not logged): %d and %d of %d"
              % (n1, n2, n))
        return 1
    from vkitty.recording import Recording
    for tag, rec_path in (("with the GIF", rec_gif), ("without it", rec_none)):
        w = window_changes(Recording.load(rec_path), "k0", "k1")
        print("latency_60k %s: while typing (%.1f s) the terminal got %d bytes of output, %d graphics commands of %d "
              "bytes, %d frame changes" % (tag, w["span"], w["tui_bytes"], w["apc_n"], w["apc"], len(w["changes"])))
    d50 = statistics.median(with_gif) - statistics.median(without)
    d90 = pct(with_gif, 0.9) - pct(without, 0.9)
    print("latency_60k: median %.0f ms with the GIF, %.0f without (%+.0f); 90th percentile %.0f against %.0f (%+.0f)"
          % (statistics.median(with_gif), statistics.median(without), d50, pct(with_gif, 0.9), pct(without, 0.9),
             d90))
    states = []
    for ok, detail, measure in latency_checks(d50, d90):
        state, line = decide(ok, detail, run, "k0", "k1", scaled=True, measure=measure + (" ms", 0.0))
        print(line)
        states.append(state)
    return finish(states)


# ------------------------------------------------------------------------------------ the frames of a window
def window_changes(rec, a, b):
    """What the terminal showed and received between two marks: the times the pictures on the screen changed to
    another set of the same size (a frame change: the notebook may show static pictures beside the animation, whose ids
    stay), the APC bytes it received, the cut escape sequences, the ids seen and the span in seconds. A recolour that
    reaches the screen in two writes (a set of another size for a moment) is no change of its own."""
    from vkitty import unicode_place

    def ids(term):
        return frozenset(vp.image_id for vp in unicode_place.iterate(term.active, term.styles.styles))

    start_t, end_t = rec.events[rec.marks[a]]["t"], rec.events[rec.marks[b]]["t"]
    changes, seen = [], set()
    last = size = None
    apc0 = apc1 = cuts0 = cuts1 = n0 = n1 = None
    tui_bytes = 0
    for term, ev, phase in rec.walk(a, b):
        if phase == "start":
            apc0, cuts0, n0 = term.stats["apc_bytes"], term.stats["cuts"], term.stats["apc"]
            last = ids(term)
            size = len(last)
            seen.update(last)
            continue
        if phase == "end":
            apc1, cuts1, n1 = term.stats["apc_bytes"], term.stats["cuts"], term.stats["apc"]
            continue
        if ev.get("e") == "data" and ev.get("ch") == "tui":
            tui_bytes += ev["n"]
        if ev.get("e") != "data" or ev.get("ch") != "tui" or term.sync:
            continue
        now = ids(term)
        if now != last:
            if len(now) == size:
                changes.append(ev["t"])
            seen.update(now)
            last = now
    return {"changes": changes, "apc": (apc1 or 0) - (apc0 or 0), "cuts": (cuts1 or 0) - (cuts0 or 0),
            "ids": len(seen), "span": end_t - start_t, "shown": size, "apc_n": (n1 or 0) - (n0 or 0),
            "tui_bytes": tui_bytes}


def cmd_anim_window(argv):
    """anim-window REC FROM TO [apc-max=N] [changes-min=N] [changes-max=N]: the pictures' changes and the APC bytes
    between two marks, each bound checked (the notebook may show static pictures beside the animation)."""
    from vkitty.recording import Recording
    rec = Recording.load(argv[0])
    opts = dict(x.split("=") for x in argv[3:])
    w = window_changes(rec, argv[1], argv[2])
    print("anim %s..%s: %.1f s, apc_bytes=%d changes=%d ids=%d pictures_shown=%s cuts=%d"
          % (argv[1], argv[2], w["span"], w["apc"], len(w["changes"]), w["ids"], w["shown"], w["cuts"]))
    bad = []
    if "apc-max" in opts and w["apc"] > int(opts["apc-max"]):
        bad.append("the terminal received %d APC bytes, at most %s expected" % (w["apc"], opts["apc-max"]))
    if "changes-min" in opts and len(w["changes"]) < int(opts["changes-min"]):
        bad.append("%d frame changes, at least %s expected" % (len(w["changes"]), opts["changes-min"]))
    if "changes-max" in opts and len(w["changes"]) > int(opts["changes-max"]):
        bad.append("%d frame changes, at most %s expected" % (len(w["changes"]), opts["changes-max"]))
    for line in bad:
        print("FAIL anim %s..%s: %s" % (argv[1], argv[2], line))
    if not bad:
        print("ok anim %s..%s" % (argv[1], argv[2]))
    return 1 if bad else 0


# ------------------------------------------------------------------------------------------- swap011
def cmd_anim_rate(argv):
    """anim-rate REC FROM TO DELAY_MS FRAC CUTS_MAX RUN REDRAWS: the frame changes of the animation between two marks
    against the GIF's own rate (a frame every DELAY_MS ms): at least FRAC of it, and at most CUTS_MAX cut
    escape sequences in the stretch."""
    from vkitty.recording import Recording
    rec_dir, a, b, delay, frac, cuts_max, run = argv[0], argv[1], argv[2], float(argv[3]), float(argv[4]), \
        int(argv[5]), argv[6]
    with open(argv[7]) as fh:
        redraws = json.load(fh)
    w = window_changes(Recording.load(rec_dir), a, b)
    span, n = w["span"], len(w["changes"])
    want = frac * span * 1000.0 / delay
    print("swap011: %d frame changes in %.2f s (the GIF's own rate gives %.1f; %.0f %% of it is %.1f), %d cut "
          "escape sequences, %d graphics commands of %d bytes, %d bytes of the editor's output"
          % (n, span, span * 1000.0 / delay, frac * 100, want, w["cuts"], w["apc_n"], w["apc"], w["tui_bytes"]))
    states = []
    # the scenario is the one of G3-123: the editor redraws and does not pause for 150 ms (the time its writer waits for)
    if redraws["n"] < 200 or redraws["quiet_gaps"] != 0:
        print("FAIL swap011: the editor redrew %d times with %d pauses of 150 ms or more (the longest %.0f ms): not "
              "the nonstop redraws the case is about" % (redraws["n"], redraws["quiet_gaps"], redraws["max_gap_ms"]))
        states.append("fail")
    else:
        print("ok swap011: the editor redrew %d times in the window and never paused 150 ms (the longest gap %.0f ms)"
              % (redraws["n"], redraws["max_gap_ms"]))
    state, line = decide(n >= want, "swap011: %d frame changes in %.1f s of nonstop scrolling, at least "
                         "%.0f %% of the GIF's rate (%.1f) expected" % (n, span, frac * 100, want), run, "s0", "s1")
    print(line)
    states.append(state)
    if w["cuts"] > cuts_max:
        print("FAIL swap011: %d cut escape sequences while scrolling beside the GIF, %d allowed" % (w["cuts"], cuts_max))
        states.append("fail")
    else:
        print("ok swap011: %d cut escape sequences while scrolling beside the GIF" % w["cuts"])
    return finish(states)


def cmd_host_busy(argv):
    """host-busy RUN A B: whether the host disturbed the run between the marks A and B (the processes of the run waited
    for a CPU for more than a fiftieth of the time, plus 20 ms). Exit 3 when it did, 0 when it did not (or no number)."""
    sm, w = host_busy(argv[0], argv[1], argv[2])
    if w.get("known"):
        print("host between %s and %s: the run waited %.0f ms for a CPU in %.1f s (limit %.0f ms): %s"
              % (argv[1], argv[2], w["wait"] * 1000, w["wall"], w["limit"] * 1000, "busy" if w["busy"] else "quiet"))
    else:
        print("host between %s and %s: no numbers" % (argv[1], argv[2]))
    return 3 if w.get("busy") else 0


def cmd_prepare_report(argv):
    """prepare-report FILE RUN A B WHAT LIMIT_MS: the library's PREPARE of the GIF (an answer of two frames or
    more) took under LIMIT_MS from its submit to its answer on the loop."""
    path, run, a, b, what, limit = argv[0], argv[1], argv[2], argv[3], argv[4], float(argv[5])
    rows = []
    if os.path.exists(path):
        with open(path) as fh:
            rows = [json.loads(ln) for ln in fh if ln.strip()]
    gifs = [r for r in rows if r.get("frames", 0) >= 2]
    if not gifs:
        print("FAIL prepare: the pipeline submitted no PREPARE that answered an animation (%d PREPAREs in all)"
              % len(rows))
        return 1
    worst = max(r["ms"] for r in gifs)
    limit = MF.limit(limit)
    detail = "prepare: the PREPARE of the %s (%d frames, %d bytes) took %.1f ms from its submit to its " \
        "answer (limit %g ms%s)" % (what.upper(), gifs[0]["frames"], gifs[0]["bytes"], worst, limit, MF.note())
    state, line = decide(worst < limit, detail, run, a, b, scaled=True,
                         measure=("prepare: the PREPARE of the %s" % what.upper(), worst, limit, " ms", 0.0))
    print(line)
    return finish([state])


COMMANDS = {
    "nb-demo": cmd_nb_demo, "nb-big": cmd_nb_big, "nb-open": cmd_nb_open, "bigpngs": cmd_bigpngs,
    "big-report": cmd_big_report, "prepare-report": cmd_prepare_report, "nb-anim": cmd_nb_anim,
    "nb-type": cmd_nb_type, "open-report": cmd_open_report, "open-clean": cmd_open_clean, "open-clock-check": cmd_open_clock_check,
    "open-rule-check": cmd_open_rule_check, "open-first-image": cmd_open_first_image, "latency-report": cmd_latency_report,
    "measure-rule-check": cmd_measure_rule_check,
    "anim-rate": cmd_anim_rate, "host-busy": cmd_host_busy, "anim-window": cmd_anim_window, "nb-form": cmd_nb_form,
}


def main(argv):
    if len(argv) < 2 or argv[1] not in COMMANDS:
        sys.exit(__doc__)
    return COMMANDS[argv[1]](argv[2:]) or 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
