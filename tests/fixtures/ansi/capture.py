#!/usr/bin/env python3
"""
Writes corpus.json next to this file: the output texts tests/spec/outputs/outtext_spec.lua
feeds both output builders (the library's and the Lua fallback), which must
give the same rows for every one.

Three kinds of entry, told apart by "source":

  captured  the code in "code" was run in a real python3 kernel through
            jupyter_client and the text is what the kernel sent, verbatim:
            the joined text of a stream, the text/plain of a result, the
            joined traceback of an error ("<name>_traceback") or the error
            line ("<name>_message": ename, a colon, evalue).
  "IJulia 1.12 capture", "IRkernel capture"
            the same, from a real Julia or R kernel, run by hand in Neovim
            on a real screen (tests/fixtures/ansi/README.md says how). This
            script cannot start those kernels: it keeps the entries the
            existing corpus.json holds and fails when it holds none, so a
            regeneration never turns them back into hand written forms.
  authored  a text written down by hand from the escape sequences a library
            is known to send (rich), the incomplete sequences a chunk
            boundary leaves, and every literal of the escape scan tests of
            core/native/src/outtext (read from those files when this script
            runs).

tests/fixtures/ansi/README.md says where each authored form comes from.

Run by hand, never by the suite, inside the test env with the test kernel's
python:

  bash -c 'source tests/lib/suite/test_env.sh; "$JNV_KERNEL_PYTHON" tests/fixtures/ansi/capture.py'

The file is written to a temporary name next to the target, read back and
validated, and renamed into place, so an interrupted run never leaves a
truncated corpus. Captured entries that hold a timing (tqdm) change with each
run; the committed file is the one the spec was written against.
"""
import json
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "corpus.json")
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
OUTTEXT_SRC = os.path.join(ROOT, "core", "native", "src", "outtext")
KERNEL_TIMEOUT = 120


def fail(msg):
    print(f"capture: {msg}", file=sys.stderr)
    sys.exit(1)


# ── the captured entries ────────────────────────────────────────────────────
# (name, code, channels): channels name what of the run becomes an entry:
# "stdout", "stderr", "result" (text/plain of an execute_result or display),
# "traceback" and "message" (of an error).

STATUS = '''class Status:
    def __repr__(self):
        return "\\x1b[31mred\\x1b[0m and \\x1b[1;32mbold green\\x1b[0m"

Status()'''

CASES = [
    ("ipython_zero_division", "1/0", ["traceback", "message"]),
    ("ipython_name_error", "undefined_name", ["traceback", "message"]),
    ("ipython_syntax_error", "1 +* 2", ["traceback", "message"]),
    ("ipython_error_with_escapes_in_message", 'raise ValueError("\\x1b[31mred\\x1b[0m")', ["traceback", "message"]),
    ("ipython_chained_exception", '''try:
    1/0
except Exception as e:
    raise RuntimeError("wrapped") from e''', ["traceback", "message"]),
    ("ipython_recursion_error", "def f(n):\n    return f(n + 1)\nf(0)", ["traceback", "message"]),
    ("status_repr", STATUS, ["result"]),
    ("print_16_colors", '''print("".join(f"\\x1b[{c}m{c}\\x1b[0m " for c in list(range(30, 38)) + list(range(90, 98))))
print("".join(f"\\x1b[{c}m {c} \\x1b[0m" for c in list(range(40, 48)) + list(range(100, 108))))''', ["stdout"]),
    ("print_256_colors", '''print("".join(f"\\x1b[38;5;{n}m#\\x1b[0m" for n in range(256)))
print("".join(f"\\x1b[48;5;{n}m \\x1b[0m" for n in range(256)))''', ["stdout"]),
    ("print_truecolor", '''print("".join(f"\\x1b[38;2;{r};{255 - r};128m\\u2588\\x1b[0m" for r in range(0, 256, 16)))
print("".join(f"\\x1b[48;2;{r};64;{255 - r}m \\x1b[0m" for r in range(0, 256, 16)))''', ["stdout"]),
    ("print_attributes", '''for n, name in ((1, "bold"), (2, "dim"), (3, "italic"), (4, "underline"), (5, "blink"), (7, "reverse"),
                (8, "hidden"), (9, "strike"), (21, "double underline"), (53, "overline")):
    print(f"\\x1b[{n}m{name}\\x1b[0m", end=" ")
print()
print("\\x1b[4:3mcurly\\x1b[4:0m \\x1b[4:2mdouble\\x1b[24m \\x1b[58;5;196;4munderline color\\x1b[59;24m done")
print("\\x1b[1;31;4mboth\\x1b[22m not bold\\x1b[24;39m plain")''', ["stdout"]),
    ("erase_line_and_column", 'print("\\x1b[2K\\x1b[1Gdone")', ["stdout"]),
    ("cursor_movement", 'print("a\\x1b[2Ab\\x1b[1Bc\\x1b[10;20Hd\\x1b[sx\\x1b[u")', ["stdout"]),
    ("alternate_screen_and_private_modes", 'print("\\x1b[?1049h\\x1b[?25lscreen\\x1b[?25h\\x1b[?1049l\\x1b[?2004h")', ["stdout"]),
    ("shell_printf", '!printf "\\033[32mok\\033[0m\\n"', ["stdout"]),
    ("tput_sgr0", '''import subprocess
try:
    reset = subprocess.run(["tput", "sgr0"], capture_output=True, text=True, timeout=10).stdout
except Exception:
    reset = ""
print("\\x1b[1mbold" + (reset or "\\x1b(B\\x1b[m") + " plain")''', ["stdout"]),
    ("osc8_link_ended_by_bel", 'print("\\x1b]8;;https://example.com/a\\x07link a\\x1b]8;;\\x07 after")', ["stdout"]),
    ("osc8_link_ended_by_st", 'print("\\x1b]8;;https://example.com/b\\x1b\\\\link b\\x1b]8;;\\x1b\\\\ after")', ["stdout"]),
    ("window_title_osc", 'print("\\x1b]0;a title\\x07shown")', ["stdout"]),
    ("kitty_graphics_apc", 'print("A\\x1b_Ga=T,f=100,m=0;iVBORw0KGgo=\\x1b\\\\B")', ["stdout"]),
    ("tqdm_to_stdout", '''import sys
import tqdm
for _ in tqdm.tqdm(range(5), file=sys.stdout):
    pass''', ["stdout"]),
    ("tqdm_to_stderr", '''import tqdm
for _ in tqdm.tqdm(range(5)):
    pass''', ["stderr"]),
    ("pip_style_progress", '''import sys
sys.stdout.write("\\x1b[?25l")
for i in range(4):
    sys.stdout.write("\\r\\x1b[2K\\x1b[32m" + "\\u2501" * (i * 8) + "\\x1b[0m\\x1b[90m" + "\\u2578" + "\\x1b[0m " + str(i * 120) + " kB")
sys.stdout.write("\\x1b[?25h\\n")
sys.stdout.write("\\x1b[32mSuccessfully installed\\x1b[0m pkg-1.0\\n")''', ["stdout"]),
    ("logging_with_colorlog_codes", '''import logging, sys
log = logging.getLogger("demo")
log.setLevel(logging.DEBUG)
log.handlers.clear()
h = logging.StreamHandler(sys.stdout)
h.setFormatter(logging.Formatter("\\x1b[32m%(levelname)-8s\\x1b[0m \\x1b[36m%(name)s\\x1b[0m: \\x1b[1m%(message)s\\x1b[0m"))
log.addHandler(h)
log.info("started")
log.warning("\\x1b[33mcareful\\x1b[0m")
log.error("failed")''', ["stdout"]),
    ("stderr_colored", 'import sys\nprint("\\x1b[31merr\\x1b[0m plain", file=sys.stderr)', ["stderr"]),
    ("plain_stderr_line", 'import sys\nprint("a plain line on stderr", file=sys.stderr)', ["stderr"]),
    ("carriage_return_counter", 'for i in range(5):\n    print(i, end="\\r")', ["stdout"]),
    ("progress_row_cleared", """for i in range(3):
    print(f'\\rprocessing {i}', end='', flush=True)
print('\\r\\033[K', end='')""", ["stdout"]),
    ("progress_row_cleared_then_text", """for i in range(3):
    print(f'\\rprocessing {i}', end='', flush=True)
print('\\r\\033[Kdone')""", ["stdout"]),
    ("row_cleared_before_carriage_return", """print('working', end='', flush=True)
print('\\033[2K', end='\\r', flush=True)""", ["stdout"]),
    # IPython's `!` runs its command on a pty, so a tool that animates a terminal
    # with backspaces does so here too. The real 7-Zip and pip are needed.
    ("sevenzip_progress", """!d=$(mktemp -d); cd "$d" && head -c 40000000 /dev/urandom > f.bin && 7z a -mx=9 -mmt=1 out.7z f.bin; cd /; rm -rf "$d\"""", ["stdout"]),
    ("pip_spinner", """import os, sys
os.environ["KERNEL_PYTHON"] = sys.executable
!d=$(mktemp -d); cd "$d" && mkdir pkg && printf 'import time\\ntime.sleep(1)\\nfrom setuptools import setup\\nsetup(name="pkg", version="1.0", py_modules=[])\\n' > pkg/setup.py && "$KERNEL_PYTHON" -m pip install --no-index --no-deps --no-build-isolation --disable-pip-version-check --target t ./pkg; cd /; rm -rf "$d\"""", ["stdout"]),
    ("keras_style_progress", """import sys, time
width = 0
for i in range(1, 4):
    bar = f"{i}/3 [" + "=" * i + ">" + "." * (3 - i) + f"] - {i}s - loss: 0.{9 - i}"
    sys.stdout.write("\\b" * width + "\\r" + bar)
    sys.stdout.flush()
    width = len(bar)
sys.stdout.write("\\n")""", ["stdout"]),
    ("bell_in_text", 'print("ding\\a dong")\nprint("\\a")', ["stdout"]),
    ("crlf_line_endings", 'import sys\nsys.stdout.write("one\\r\\ntwo\\r\\n")', ["stdout"]),
    ("unicode_in_color", '''print("\\x1b[31m\\u6f22\\u5b57 \\U0001f600 e\\u0301 \\u05e9\\u05dc\\u05d5\\u05dd \\u0627\\u0644\\x1b[0m end")
print("\\x1b[7m\\u00e9\\u00e8\\x1b[0m \\u2603 \\x1b[1m\\u2764\\ufe0f\\x1b[0m")''', ["stdout"]),
    ("blank_with_colors", 'print("   ")\nprint("\\x1b[31m  \\x1b[0m")\nprint("\\t")', ["stdout"]),
    ("long_line_with_one_color", 'print("x" * 5000 + "\\x1b[31m" + "y" * 5000 + "\\x1b[0m")', ["stdout"]),
    ("many_colored_rows", 'for i in range(300):\n    print(f"\\x1b[3{i % 8}mline {i}\\x1b[0m")', ["stdout"]),
]


def run_cases():
    try:
        from jupyter_client.manager import start_new_kernel
    except Exception as e:  # pragma: no cover
        fail(f"jupyter_client is not importable here ({e}); run it with the test kernel's python")
    try:
        km, kc = start_new_kernel(kernel_name="python3", startup_timeout=KERNEL_TIMEOUT)
    except Exception as e:
        fail(f"could not start the python3 kernel ({e}); run it inside tests/lib/suite/test_env.sh")
    entries = []
    try:
        for name, code, channels in CASES:
            got = execute(kc, code)
            for ch in channels:
                if ch == "stdout":
                    text = got["stdout"]
                elif ch == "stderr":
                    text = got["stderr"]
                elif ch == "result":
                    text = "\n".join(got["results"]) if len(got["results"]) == 1 else None
                elif ch == "traceback":
                    text = "\n".join(got["error"]["traceback"]) if got["error"] else None
                elif ch == "message":
                    text = f'{got["error"]["ename"]}: {got["error"]["evalue"]}' if got["error"] else None
                else:
                    fail(f"{name}: unknown channel {ch}")
                if name == "sevenzip_progress" and "7-Zip" not in (text or ""):
                    fail(f"{name}: 7z is needed on the PATH (stdout {got['stdout'][:200]!r})")
                if name == "pip_spinner" and "\b" not in (text or ""):
                    fail(f"{name}: pip drew no spinner (stdout {got['stdout'][:400]!r})")
                if name == "pip_spinner":
                    # the one thing changed: the local path of pip's temporary wheel cache
                    text = re.sub(r"(Stored in directory: )\S+", r"\1/cache/wheels", text)
                if text is None or text == "":
                    fail(f"{name}: the kernel sent no {ch} (stdout {got['stdout']!r}, stderr {got['stderr']!r}, "
                         f"results {got['results']!r}, error {got['error']!r})")
                suffix = "" if ch in ("stdout", "stderr", "result") else "_" + ch
                entries.append({"name": name + suffix, "source": "captured", "channel": ch, "code": code, "text": text})
    finally:
        kc.stop_channels()
        km.shutdown_kernel(now=True)
    return entries


def execute(kc, code):
    msg_id = kc.execute(code, store_history=True, allow_stdin=False)
    got = {"stdout": "", "stderr": "", "results": [], "error": None}
    while True:
        try:
            msg = kc.get_iopub_msg(timeout=KERNEL_TIMEOUT)
        except Exception as e:
            fail(f"no reply from the kernel for {code[:40]!r} ({e})")
        if msg["parent_header"].get("msg_id") != msg_id:
            continue
        kind, c = msg["msg_type"], msg["content"]
        if kind == "stream":
            got[c["name"]] += c["text"]
        elif kind in ("execute_result", "display_data"):
            got["results"].append(c["data"].get("text/plain", ""))
        elif kind == "error":
            got["error"] = {"ename": c["ename"], "evalue": c["evalue"], "traceback": c["traceback"]}
        elif kind == "status" and c["execution_state"] == "idle":
            return got


# ── the authored entries ────────────────────────────────────────────────────
E = "\x1b"

AUTHORED = [
    # rich (Console: 1;31, 2, 3, 4, 38;2;r;g;b, 48;2;r;g;b, 38;5;n, reset 0, a box table)
    ("rich_styles", f"{E}[1;31mError{E}[0m: {E}[2mdetails{E}[0m {E}[38;2;255;100;0morange{E}[0m {E}[1;4;38;5;208mbold underline 256{E}[0m"),
    ("rich_table",
     f"{E}[3m          Results          {E}[0m\n"
     f"\u250f\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2533\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2513\n"
     f"\u2503{E}[1m name      {E}[0m\u2503{E}[1m value {E}[0m\u2503\n"
     f"\u2521\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2547\u2501\u2501\u2501\u2501\u2501\u2501\u2501\u2529\n"
     f"\u2502{E}[36m alpha     {E}[0m\u2502{E}[32m 1     {E}[0m\u2502\n"
     f"\u2502{E}[36m beta      {E}[0m\u2502{E}[48;2;40;40;40m{E}[38;2;255;255;255m 2     {E}[0m\u2502\n"
     f"\u2514\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2534\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2518"),
    ("rich_live_redraw", f"{E}[?25l\r{E}[2K{E}[32m\u280b{E}[0m working\r{E}[2K{E}[32m\u2819{E}[0m working\r{E}[2K{E}[32m\u2713{E}[0m done\n{E}[?25h"),
    ("rich_traceback_fragment",
     f"{E}[31m\u256d\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500 {E}[0m{E}[1;31mTraceback {E}[0m{E}[2;33m(most recent call last){E}[0m{E}[31m \u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u2500\u256e{E}[0m\n"
     f"{E}[31m\u2502{E}[0m {E}[2;33m/tmp/x.py{E}[0m:{E}[94m3{E}[0m in {E}[92m<module>{E}[0m {E}[31m\u2502{E}[0m"),
    # incomplete sequences left at the end of a chunk
    ("cut_esc_alone", f"abc{E}"),
    ("cut_csi_introducer", f"abc{E}["),
    ("cut_csi_parameters", f"abc{E}[3"),
    ("cut_csi_semicolon", f"abc{E}[38;5;"),
    ("cut_sgr_without_final_byte", f"{E}[31"),
    ("cut_osc_title", f"abc{E}]0;ti"),
    ("cut_osc_hyperlink", f"{E}]8;;https://example.com/very/long/url"),
    ("cut_osc_before_st", f"abc{E}]8;;u{E}"),
    ("cut_dcs", f"abc{E}Pq#0;2;0;0;0"),
    ("cut_apc", f"abc{E}_Ga=T;AAAA"),
    ("cut_nf_charset", f"abc{E}("),
    ("cut_in_the_middle_of_a_row_then_text", f"first\x1b[3\nsecond{E}[1m bold"),
    ("sequence_spans_a_line_feed", f"{E}[3\n1mnot a color{E}[0m"),
    ("osc_spans_a_line_feed", f"x{E}]0;ti\ntle\x07y"),
    ("style_carries_across_rows", f"{E}[31mred\nstill red\n{E}[0mplain"),
    ("style_then_cr_overwrite", f"{E}[31mabc\rdef\r{E}[32mghi"),
    ("only_resets", f"{E}[0m{E}[m{E}[0;0m"),
    ("sgr_with_empty_and_large_parameters", f"{E}[;;1;;mx{E}[99999999mx{E}[38;5;256mx{E}[38;2;1;2mx{E}[38;9;1mx{E}[0m"),
    ("sgr_colon_forms", f"{E}[38:5:196mx{E}[38:2::1:2:3mx{E}[38:2:0:1:2:3mx{E}[48:5:21mx{E}[58:2::9:8:7mx{E}[4:5mx{E}[4:9mx{E}[0m"),
    ("private_and_intermediate_csi", f"{E}[?1mx{E}[>4;1mx{E}[<1mx{E}[=1mx{E}[1 mx{E}[1\"mx{E}[!px{E}[2~x"),
    ("c1_bytes_are_text", "\u009b31mnot a color \u0085 \u009d0;t\u009c"),
    ("c0_controls_removed", f"a\x00b\x08c\x7fd\x07e\x0bf\x0cg"),
    # backspaces: conda's spinner, man's overstrike, the terminal's rubout, colors and
    # wide characters taken back, more backspaces than the row holds
    ("conda_spinner", "Solving environment: /\x08-\x08\\\x08|\x08done\n"),
    ("overstrike_bold_and_underline", "b\x08bo\x08ol\x08ld\x08d _\x08u_\x08n_\x08d\n"),
    ("rubout", "abc\x08 \x08\x08 \x08d\n"),
    ("backspace_through_colors", f"{E}[31mred{E}[32m green{E}[0m\x08\x08\x08\x08{E}[1mbold{E}[0m\n"),
    ("backspace_over_wide_characters", f"{E}[31m\u6f22\u5b57\U0001f600{E}[0m\x08\x08x\n"),
    ("more_backspaces_than_the_row_holds", f"ab\x08\x08\x08\x08\x08\ncd\r\x08\x08\n{E}[31mef\x08\x08\x08{E}[0m"),
    ("blank_rows_with_escapes", f"{E}[31m   {E}[0m\n\t{E}[2K\n{E}[1m{E}[0m"),
    ("only_a_carriage_return", "\r"),
    ("only_line_feeds", "\n\n\n"),
    ("empty", ""),
    ("whitespace_only", "  \t \x0b \x0c "),
]


def unescape_rust(s):
    """The bytes of a Rust string or byte string literal body (the escapes the test files use)."""
    out = bytearray()
    i = 0
    while i < len(s):
        c = s[i]
        if c != "\\":
            out += c.encode("utf-8")
            i += 1
            continue
        n = s[i + 1]
        if n == "x":
            out.append(int(s[i + 2:i + 4], 16))
            i += 4
        elif n == "u":
            j = s.index("}", i)
            out += chr(int(s[i + 3:j], 16)).encode("utf-8")
            i = j + 1
        else:
            out += {"n": b"\n", "r": b"\r", "t": b"\t", "0": b"\x00", "\\": b"\\", '"': b'"', "'": b"'"}[n]
            i += 2
    return bytes(out)


def scan_literals():
    """Every literal the escape scan tests and the row rule tests pass to their helpers."""
    pat = re.compile(r'\b(?:end|sgr_params|check_build|r|rows|doc)\(\s*(b?)"((?:[^"\\]|\\.)*)"')
    out = []
    seen = set()
    for fname in ("scan.rs", "mod.rs"):
        path = os.path.join(OUTTEXT_SRC, fname)
        if not os.path.exists(path):
            fail(f"{path} is missing (the Rust builder's tests are the source of the scan_ entries)")
        with open(path, encoding="utf-8") as f:
            src = f.read()
        tests = src[src.index("#[cfg(test)]"):]
        for m in pat.finditer(tests):
            data = unescape_rust(m.group(2))
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError:
                continue  # not valid UTF-8: the spec's fuzz section covers raw bytes
            if text in seen:
                continue
            seen.add(text)
            out.append(text)
    return out


def authored():
    entries = [{"name": n, "source": "authored", "text": t} for n, t in AUTHORED]
    lits = scan_literals()
    if len(lits) < 100:
        fail(f"only {len(lits)} scan literals found; the pattern no longer matches the tests")
    for i, t in enumerate(lits, 1):
        entries.append({"name": f"scan_{i:03d}", "source": "authored", "text": t})
    return entries


REAL_SOURCES = ("IJulia 1.12 capture", "IRkernel capture")


def real_kernel_entries():
    """The entries of real Julia and R kernels that the corpus on disk holds (see the docstring)."""
    try:
        with open(OUT, encoding="utf-8") as f:
            old = json.load(f)
    except (OSError, ValueError) as e:
        fail(f"{OUT} cannot be read ({e}); it holds the IJulia and IRkernel captures this script keeps")
    keep = [e for e in old if e.get("source") in REAL_SOURCES]
    for src in REAL_SOURCES:
        if not any(e["source"] == src for e in keep):
            fail(f"{OUT} holds no '{src}' entry; the real-kernel captures are made by hand and cannot be regenerated here")
    return keep


def main():
    entries = run_cases() + real_kernel_entries() + authored()
    names = [e["name"] for e in entries]
    if len(set(names)) != len(names):
        fail("duplicate entry names")
    text = json.dumps(entries, ensure_ascii=False, indent=1) + "\n"
    back = json.loads(text)
    if back != entries:
        fail("the corpus does not read back equal")
    for e in back:
        if not isinstance(e["text"], str) or set(e) - {"name", "source", "channel", "code", "text"}:
            fail(f"bad entry {e['name']}")
    fd, tmp = tempfile.mkstemp(prefix="corpus.", suffix=".tmp", dir=HERE)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, OUT)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    cap = sum(1 for e in entries if e["source"] == "captured")
    real = sum(1 for e in entries if e["source"] in REAL_SOURCES)
    print(f"capture: wrote {len(entries)} entries ({cap} captured, {real} kept from real kernels, "
          f"{len(entries) - cap - real} authored) to {OUT}", file=sys.stderr)
    import IPython
    import ipykernel
    import jupyter_client
    print(f"capture: python {sys.version.split()[0]}, ipykernel {ipykernel.__version__}, IPython {IPython.__version__}, "
          f"jupyter_client {jupyter_client.__version__}", file=sys.stderr)


if __name__ == "__main__":
    main()
