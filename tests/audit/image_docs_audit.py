#!/usr/bin/env python3
"""Image docs audit for the jupynvim tree.

    python3 -I tests/audit/image_docs_audit.py [REPO]
    python3 -I tests/audit/image_docs_audit.py --self-test

Every sentence the docs state about images is true of the code. The docs are
the README, CONTRIBUTING.md, SECURITY.md and the pages of docs/ (doc_files),
read as one text: the README is the short version, and the detail is in the
pages. The audit ties each claim to the code it is about, so a change on either
side fails it:

  D1 names    nothing names ImageMagick or chafa but the alias: the lines of
              ALIAS_LINES (the old name of the text renderer, accepted and
              mapped), one line of the docs that says so, and the tests that
              prove no such process starts (PROOF_FILES). The docs name neither
              ImageMagick nor `magick` anywhere
  D2 options  each image option (image_renderer, image_rows, image_cols,
              image_scale, image_memory_mb, fetch_fonts) is in the block of every
              option (the lua block of docs/configuration.md, or of the README,
              that sets image_renderer) with the default lua/jupynvim/init.lua
              gives it; the README's short block gives those it shows the same
              default; and the :JupynvimImageMode row lists the modes the
              command takes
  D3 commands every :Jupynvim command the docs name is one the plugin creates
  D4 claims   each CLAIMS row: a phrase the docs must hold, and the code
              line that makes it true (a number, a name, a file); and the
              size range of a fetched font, computed from the smallest and
              the largest pack of image_fonts.lua as its fetch notice writes
              a size
  D5 stale    the sentences the old pipeline made true are gone from the docs
  D6 text     no em or en dash in the docs
  D7 rpc      the backend's kitty_* methods and the Lua frontend's calls of them
              are the same set: a backend method nobody calls is dead code, a
              call nobody answers is a fault
  D8 quotes   a string the docs quote exactly is the one the code makes,
              computed from the code: the line shown in place of an image
              without libjupynvim (for the type each quote names), the names
              of the shared-memory objects and files (and that their numbers
              are hex when the code writes hex), every stdpath() path (written
              stdpath("k")/a/b or as Lua) is one the plugin's Lua builds, in one
              expression or in steps (a folder kept in a local or a field, or
              returned by a function of this or another module, and joined later;
              vim.fs.joinpath; string.format; a name that holds a literal), and every JUPYNVIM_
              variable is one a file of code reads (any crate, script or Lua file;
              a comment, a doc or this audit does not count)

REPO defaults to the folder two above this file's folder. The rules run on
made-up trees first (--self-test stops there), so the audit can never pass by
having gone blind. Every violation prints as `RULE path: text`; the last line
is `ALL IMAGE DOCS AUDIT CHECKS PASSED` (exit 0) or `N IMAGE DOCS AUDIT
VIOLATIONS` (exit 1). Exit 2 is a usage error.
"""
import os
import re
import shutil
import sys
import tempfile

SKIP_DIRS = {".git", "target", "node_modules", ".tmp", "vendor", "golden", "fixtures", "__pycache__"}
TEXT_EXT = {".md", ".lua", ".rs", ".sh", ".py", ".toml", ".yml", ".yaml", ".txt", ".h", ".c", ".json", ".js", ".tmux", ".conf"}

# D1: the lines that name the old renderer on purpose. A file maps to the regexes of its allowed lines.
ALIAS_LINES = {
    "lua/jupynvim/backend/commands.lua": [r'if mode == "chafa" then mode = "text" end'],
    "lua/jupynvim/notebook/image.lua": [
        r'if r == "chafa" then r = "text" end',
        r'renderer == "chafa" and "text" or renderer',
        r'if rd == "chafa" then rd = "text" end',
    ],
    "lua/jupynvim/init.lua": [r'"chafa" is accepted as its old name'],
}
# D1: the tests that prove no such process starts, that the old name still works, or that measure what the
# pipeline replaced (the before numbers of the proposal's table): they have to name the tools
PROOF_FILES = {
    "tests/spec/outputs/image_measure.sh",
    "tests/lib/outputs/image_measure.lua",
    "tests/spec/outputs/image_b64_spec.lua",
    "tests/spec/outputs/image_pipeline_spec.lua",
    "tests/audit/image_docs_audit.py",
}
NAME_RE = re.compile(r"(?i)magick|chafa")

IMAGE_OPTIONS = ["image_renderer", "image_rows", "image_cols", "image_scale", "image_memory_mb", "fetch_fonts"]

# D4: (id, docs regex, [(file, code regex)]). Every pair must match somewhere in its file.
CLAIMS = [
    ("types", r"PNG, JPEG, GIF, WebP, BMP and SVG", [
        ("lua/jupynvim/notebook/image.lua", r'\["image/png"\] = 1, \["image/jpeg"\] = 2, \["image/gif"\] = 3, \["image/webp"\] = 4, \["image/bmp"\] = 5'),
        ("lua/jupynvim/notebook/image.lua", r'\["image/svg\+xml"\] = 6'),
    ]),
    ("animated types", r"GIFs?, APNGs? and animated WebPs?", [
        ("core/native/src/image/decode.rs", r"d\.apng\(\)"),
        ("lua/jupynvim/notebook/image.lua", r"a GIF, an APNG or an animated WebP"),
    ]),
    ("297 cells", r"297 (?:columns|cells|rows)", [("core/native/src/image/fit.rs", r"MAX_CELLS: u32 = 297")]),
    ("three media", r"(?i)shared memory.{0,700}temporary file.{0,700}directly", [
        ("lua/jupynvim/notebook/image.lua", r"Three steps, in this order: shared memory \(t=s\), a temporary file \(t=t\), direct"),
        ("core/native/src/image/wire.rs", r"MEDIUM_FILE: u8 = 2"),
    ]),
    ("zlib direct", r"zlib", [("core/native/src/image/encode.rs", r"o=z")]),
    ("budget 80 percent", r"80 ?%", [("lua/jupynvim/notebook/image.lua", r"M\.storage\(\) \* 0\.8")]),
    ("terminal memory", r"320 MB", [
        ("lua/jupynvim/notebook/image.lua", r"320000000"),
        ("lua/jupynvim/notebook/image.lua", r"320 \* 1024 \* 1024"),
    ]),
    ("swap mode", r"colour (?:swap|change)", [
        ("lua/jupynvim/notebook/image.lua", r'M\._anim_mode'),
        ("core/native/src/image/mod.rs", r"fn swap_room"),
    ]),
    ("replace mode", r"replace mode", [("lua/jupynvim/notebook/image.lua", r'"replace"')]),
    ("swap margin", r"16 MB", [("lua/jupynvim/notebook/image.lua", r"A\.margin = 16 \* 1024 \* 1024")]),
    ("svg scheme", r"prefers-color-scheme", [
        ("core/native/src/image/wire.rs", r"light-dark\(\)`, `prefers-color-scheme`"),
        ("lua/jupynvim/notebook/image.lua", r"lum < 0\.179"),
    ]),
    ("text mode groups", r"20,000", [("lua/jupynvim/notebook/image_job.lua", r"M\.HL_MAX = 20000")]),
    ("without the library", r"`\[jpeg image: needs libjupynvim, see :checkhealth jupynvim\]`", [
        ("lua/jupynvim/notebook/image.lua", r'MISSING = "\[%s image: needs libjupynvim, see :checkhealth jupynvim\]"'),
        ("lua/jupynvim/notebook/image.lua", r'MISSING:format\(\(tostring\(mime or "image"\)\):gsub\("\^image/", ""\)\)'),
    ]),
    ("object names", r"`/jnv<pid>_<n>` and files `tty-graphics-protocol-jnv<pid>_<n>`[^.]*\bhex\b", [
        ("core/native/src/image/shm.rs", r'let name = format!\("/jnv\{pid:x\}_\{n:x\}"\)'),
        ("core/native/src/image/shm.rs", r'pub const FILE_MARK: &str = "tty-graphics-protocol-jnv"'),
        ("core/native/src/image/shm.rs", r'format!\("\{dir\}/\{FILE_MARK\}\{pid:x\}_\{n:x\}"\)'),
    ]),
    ("shipped sans", r"Noto Sans, Noto Sans Mono", [
        ("core/native/vendor/fonts/NotoSans-Regular.ttf", None),
        ("core/native/vendor/fonts/NotoSansMono-Regular.ttf", None),
    ]),
    ("shipped serif", r"Liberation Serif", [("core/native/vendor/fonts/LiberationSerif-Regular.ttf", None)]),
    ("shipped scripts", r"Arabic and Hebrew", [
        ("core/native/vendor/fonts/NotoSansArabic-Regular.ttf", None),
        ("core/native/vendor/fonts/NotoSansHebrew-Regular.ttf", None),
    ]),
    ("font fetch check", r"SHA-256", [("lua/jupynvim/notebook/image_fonts.lua", r"sha256 = ")]),
    ("font folder", r'stdpath\("data"\)/jupynvim/fonts', [("lua/jupynvim/notebook/image_fonts.lua", r'stdpath\("data"\) \.\. "/jupynvim/fonts"')]),
    ("large rasters", r"64 million pixels", [("core/native/src/image/decode.rs", r"MAX_PIXELS: u64 = 64_000_000")]),
    ("stand-ins", r"nears a window", [
        ("lua/jupynvim/init.lua", r'stand_ins = true'),
        ("lua/jupynvim/notebook/image_fetch.lua", r"near"),
    ]),
    ("remembered scale", r'stdpath\("state"\)/jupynvim/cells\.json', [("lua/jupynvim/notebook/image.lua", r'stdpath\("state"\) \.\. "/jupynvim/cells\.json"')]),
    ("checkhealth", r":checkhealth jupynvim", [("lua/jupynvim/health.lua", r'h\.start\("jupynvim: images"\)')]),
    ("kitty in tmux", r"JUPYNVIM_FORCE_KITTY_IN_TMUX", [("lua/jupynvim/init.lua", r"JUPYNVIM_FORCE_KITTY_IN_TMUX")]),
    ("text mode on its own", r"chosen on its own on a terminal other than kitty and Ghostty", [
        ("lua/jupynvim/notebook/image_term.lua", r'l:find\("ghostty", 1, true\) or l:find\("kitty", 1, true\)'),
        ("lua/jupynvim/notebook/image.lua", r'if r ~= "text" and not M\.supported\(\) then return "text" end'),
    ]),
]

# D5: what the old pipeline made true and the new one does not
STALE = [
    (r"(?i)imagemagick|\bmagick\b", "names ImageMagick"),
    (r"frame extraction", "GIF frames are not extracted by a tool"),
    (r"(?i)ascii[- ]art fallback|static ASCII|ASCII output", "text mode draws half blocks in colour, not ASCII"),
    (r"Default 16x48", "image_rows and image_cols default to no cap"),
    (r"image_rows = 16|image_cols = 48", "image_rows and image_cols default to nil"),
    (r"re-transmitting frames|retransmit", "a GIF frame is uploaded once"),
    (r"decomposes animated", "the backend does not decompose GIFs"),
    (r"everything works as before", "without libjupynvim only PNG images show"),
    (r"Kitty graphics or bust", "a terminal without graphics gets text mode"),
    (r"(?i)terminals? without graphics|does not speak the Kitty", "text mode is chosen on any terminal other than kitty and Ghostty, WezTerm too"),
]

DASH_RE = re.compile("[\u2013\u2014]")


def read(root, rel):
    try:
        with open(os.path.join(root, rel), "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def doc_files(root):
    """The pages a user reads: the README, the two guides beside it, and docs/."""
    docs = os.path.join(root, "docs")
    pages = sorted(n for n in os.listdir(docs) if n.endswith(".md")) if os.path.isdir(docs) else []
    return [r for r in ["README.md", "CONTRIBUTING.md", "SECURITY.md"] + ["docs/" + n for n in pages]
            if os.path.isfile(os.path.join(root, r))]


def docs_text(root):
    return "\n\n".join(read(root, rel) or "" for rel in doc_files(root))


def doc_lines(root):
    """(file, line number, line) of every line of the docs."""
    for rel in doc_files(root):
        for n, line in enumerate((read(root, rel) or "").splitlines(), 1):
            yield rel, n, line


def ignored_dirs(root):
    """The plain folder names the root .gitignore lists (`name/` or `/name/`): untracked notes and build output."""
    names = set()
    txt = read(root, ".gitignore") or ""
    for line in txt.splitlines():
        line = line.strip()
        if line.endswith("/") and not re.search(r"[*?\[!#]", line):
            names.add(line.strip("/").split("/")[-1])
    return names


def text_files(root):
    out = []
    skip = SKIP_DIRS | ignored_dirs(root)
    for d, dirs, files in os.walk(root):
        dirs[:] = sorted(x for x in dirs if x not in skip)
        for n in sorted(files):
            if os.path.splitext(n)[1] in TEXT_EXT or n in ("Makefile",):
                out.append(os.path.relpath(os.path.join(d, n), root))
    return out


def rule_names(root):
    bad = []
    docs = doc_files(root)
    for rel in text_files(root):
        if rel in PROOF_FILES:
            continue
        txt = read(root, rel)
        if txt is None:
            continue
        allowed = [re.compile(r) for r in ALIAS_LINES.get(rel, [])]
        for n, line in enumerate(txt.splitlines(), 1):
            if NAME_RE.search(line) and not any(a.search(line) for a in allowed):
                if rel in docs:
                    continue  # the docs have their own rule below
                bad.append(f"D1 {rel}:{n}: names a tool the pipeline no longer uses: {line.strip()[:100]}")
    hits = [(rel, n, line) for rel, n, line in doc_lines(root) if NAME_RE.search(line)]
    for rel, n, line in hits:
        if re.search(r"(?i)imagemagick|\bmagick\b", line):
            bad.append(f"D1 {rel}:{n}: names ImageMagick or magick")
    if len(hits) != 1:
        where = ", ".join(f"{rel}:{n}" for rel, n, _ in hits) or "none"
        bad.append(f"D1 docs: chafa is named on {len(hits)} lines ({where}), once (as the old name of text) is the rule")
    elif not re.search(r"old name", hits[0][2]):
        bad.append(f"D1 {hits[0][0]}:{hits[0][1]}: the one mention of chafa must say it is the old name of the text renderer")
    for rel, pats in ALIAS_LINES.items():
        txt = read(root, rel)
        if txt is None:
            bad.append(f"D1 {rel}: missing")
            continue
        for p in pats:
            if not re.search(p, txt):
                bad.append(f"D1 {rel}: the alias line /{p}/ is gone, so the old name no longer works (change ALIAS_LINES with it)")
    return bad


def lua_default(init, name):
    m = re.search(r"^\s*%s\s*=\s*([^,\n]+?),\s*(?:--.*)?$" % re.escape(name), init, re.M)
    return m.group(1).strip() if m else None


def option_line(block, opt):
    m = re.search(r"^\s*%s\s*=\s*([^,\n]+?),\s*(?:--.*)?$" % re.escape(opt), block, re.M)
    return m.group(1).strip() if m else None


def rule_options(root):
    bad = []
    init = read(root, "lua/jupynvim/init.lua") or ""
    cmds = read(root, "lua/jupynvim/backend/commands.lua") or ""
    # the lua blocks that show defaults: the block of every option, and the README's short one
    blocks = [(rel, b) for rel in ("docs/configuration.md", "README.md")
              for b in re.findall(r"^```lua\n(.*?)\n```", read(root, rel) or "", re.M | re.S)]
    full_rel, full = next(((rel, b) for rel, b in blocks if option_line(b, "image_renderer")), ("docs/configuration.md", ""))
    for opt in IMAGE_OPTIONS:
        want = lua_default(init, opt)
        if want is None:
            bad.append(f"D2 lua/jupynvim/init.lua: no default for {opt}")
            continue
        if option_line(full, opt) is None:
            bad.append(f"D2 {full_rel}: the block of every option has no `{opt} = ...,` line")
        for rel, b in blocks:
            shown = option_line(b, opt)
            if shown is not None and shown != want:
                bad.append(f"D2 {rel}: `{opt} = {shown}` but init.lua defaults it to {want}")
    modes = re.search(r"complete = function\(\) return \{ ([^}]*) \} end", cmds)
    accepted = sorted(re.findall(r'"(\w+)"', modes.group(1))) if modes else []
    row = re.search(r"`:JupynvimImageMode \{([^}]*)\}`", docs_text(root))
    shown = sorted(x for x in re.split(r"\\?\|", row.group(1))) if row else []
    if not accepted:
        bad.append("D2 lua/jupynvim/backend/commands.lua: the modes :JupynvimImageMode completes are not found")
    elif shown != accepted:
        bad.append(f"D2 docs: :JupynvimImageMode lists {shown}, the command takes {accepted}")
    for mode in accepted:
        if not re.search(r'^\s*image_renderer.*$|"%s"' % re.escape(mode), full, re.M):
            bad.append(f"D2 {full_rel}: the block of every option does not describe the renderer {mode}")
    return bad


def rule_commands(root):
    bad = []
    made = set()
    for rel in text_files(root):
        if rel.startswith("lua/"):
            made.update(re.findall(r'nvim_create_user_command\(\s*"(\w+)"', read(root, rel) or ""))
    for name in sorted(set(re.findall(r"`:(Jupynvim\w+)", docs_text(root)))):
        if name not in made:
            bad.append(f"D3 docs: :{name} is named but no lua file creates it")
    for name in ("JupynvimImageMode", "JupynvimRenderStats", "JupynvimPauseAnimations"):
        if name not in made:
            bad.append(f"D3 lua: :{name} is not created")
        if f":{name}" not in docs_text(root):
            bad.append(f"D3 docs: :{name} is not documented")
    return bad


def rule_claims(root):
    bad = []
    readme = re.sub(r"\s+", " ", docs_text(root))  # a phrase may run over a line break
    for cid, doc_re, pairs in CLAIMS:
        if not re.search(doc_re, readme):
            bad.append(f"D4 docs: the claim '{cid}' (/{doc_re}/) is not stated")
            continue
        for rel, code_re in pairs:
            if code_re is None:
                if not os.path.exists(os.path.join(root, rel)):
                    bad.append(f"D4 {rel}: the docs' '{cid}' names a file that is not there")
                continue
            txt = read(root, rel)
            if txt is None or not re.search(code_re, txt):
                bad.append(f"D4 {rel}: the docs say '{cid}' but the code has no /{code_re}/")
    bad.extend(font_size_claim(root))
    return bad


# D4: the font packs and the way their fetch notice writes a size (image_fonts.lua's human())
FONTS_LUA = "lua/jupynvim/notebook/image_fonts.lua"
FONT_HUMAN = [
    r'if bytes >= 1048576 then return \("%\.0f MB"\):format\(bytes / 1048576\) end',
    r'return \("%\.0f KB"\):format\(bytes / 1024\)',
]


def font_size_text(n):
    return "%.0f MB" % (n / 1048576) if n >= 1048576 else "%.0f KB" % (n / 1024)


def font_size_claim(root):
    """The docs' size range of a fetched font runs from the smallest pack to the largest, each written
    as the fetch notice writes it, so a user who reads the notice finds its figure inside the range."""
    txt = read(root, FONTS_LUA)
    if txt is None:
        return [f"D4 {FONTS_LUA}: the docs state a font fetch size but the file is not there"]
    bad = [f"D4 {FONTS_LUA}: the fetch notice no longer writes a size as /{h}/" for h in FONT_HUMAN
           if not re.search(h, txt)]
    sizes = [int(s) for s in re.findall(r"\bsize = (\d+)", txt)]
    if not sizes:
        return bad + [f"D4 {FONTS_LUA}: no font pack gives its size"]
    want = f"{font_size_text(min(sizes))} to {font_size_text(max(sizes))}"
    if want not in re.sub(r"\s+", " ", docs_text(root)):
        bad.append(f"D4 docs: the claim 'font fetch size' ({want}, from the smallest and the largest pack"
                   f" of {FONTS_LUA}) is not stated")
    return bad


def rule_stale(root):
    bad = []
    for rel, n, line in doc_lines(root):
        for pat, why in STALE:
            if re.search(pat, line):
                bad.append(f"D5 {rel}:{n}: {why}: {line.strip()[:90]}")
    return bad


def rule_text(root):
    bad = []
    for rel, n, line in doc_lines(root):
        if DASH_RE.search(line):
            bad.append(f"D6 {rel}:{n}: an em or en dash")
    return bad


def rule_rpc(root):
    bad = []
    mod = read(root, "core/src/rpc/mod.rs") or ""
    backend = set(re.findall(r'"(kitty_\w+)"\s*=>', mod)) | set(re.findall(r'method == "(kitty_\w+)"', mod))
    called = set()
    for rel in text_files(root):
        if rel.startswith("lua/"):
            called.update(re.findall(r'(?:kitty_call_a?sync|call_sync|:call|\.call)\(\s*"(kitty_\w+)"', read(root, rel) or ""))
    for m in sorted(backend - called):
        bad.append(f"D7 core/src/rpc/mod.rs: the backend answers {m} and no Lua call asks it: dead code")
    for m in sorted(called - backend):
        bad.append(f"D7 lua: {m} is called and the backend has no handler")
    return bad


IMAGE_LUA = "lua/jupynvim/notebook/image.lua"
SHM_RS = "core/native/src/image/shm.rs"
QUOTE_RE = re.compile(r"`([^`]+)`")


def missing_line(root, mime):
    """The line image.lua shows in place of an image of `mime` without the library, built as the code builds it
    (its MISSING format, given the type with or without `image/` as the call that fills it says), or None."""
    txt = read(root, IMAGE_LUA) or ""
    fmt = re.search(r'^local MISSING = "([^"\n]*)"', txt, re.M)
    use = re.findall(r"MISSING:format\((.*)\)\s*$", txt, re.M)
    if not fmt or len(use) != 1 or fmt.group(1).count("%s") != 1 or "%" in fmt.group(1).replace("%s", ""):
        return None
    shown = re.sub(r"^image/", "", mime) if re.search(r'gsub\("\^image/", ""\)', use[0]) else mime
    return fmt.group(1).replace("%s", shown)


def image_types(root):
    """The types the pipeline knows (image.lua's MIME_CODE)."""
    txt = read(root, IMAGE_LUA) or ""
    m = re.search(r"MIME_CODE = \{(.*?)\}", txt, re.S)
    return set(re.findall(r'\["(image/[^"]+)"\]', m.group(1))) if m else set()


def object_names(root):
    """(object name, file name, hex) as shm.rs makes them, each number written as <its variable>, or None."""
    txt = read(root, SHM_RS) or ""
    obj = re.search(r'let name = format!\("(/jnv[^"]*)"\)', txt)
    mark = re.search(r'pub const FILE_MARK: &str = "([^"]*)"', txt)
    fil = re.search(r'format!\("\{dir\}/\{FILE_MARK\}([^"]*)"\)', txt)
    if not (obj and mark and fil):
        return None
    holes = re.findall(r"\{(\w+)(:x)?\}", obj.group(1) + fil.group(1))

    def doc(fmt):
        return re.sub(r"\{(\w+)(?::x)?\}", lambda m: "<%s>" % m.group(1), fmt)
    return doc(obj.group(1)), mark.group(1) + doc(fil.group(1)), bool(holes) and all(h[1] for h in holes)


# ---- D8's reading of Lua: which stdpath() paths the code builds ----
#
# A path is built in one expression (stdpath("k") .. "/a/b" .. name), or in steps: a folder kept in a local or
# a field and joined later (dir .. "/file"), a folder a function returns (M.dir() .. "/" .. f), the same through
# another module (require("x").root(), Chrome.root()), vim.fs.joinpath(stdpath("k"), "a", "b"), string.format
# and ("%s/a"):format(stdpath("k")), a name that holds a literal, an `or` between the env and the default, a
# chain over several lines. The reader below follows every one of them: it reads each operand chain of a Lua
# file and evaluates it, a name through its assignments
# (the nearest one before the use back to the `local` that declares it, every one when none comes before), a call
# through the returns of the function it names. A part it cannot know is one `*`, as a `<name>` of the docs.

LONG_OPEN = re.compile(r"\[(=*)\[")
NAME_AT = re.compile(r"[A-Za-z_]\w*")
LUA_KEYWORDS = {"and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in",
                "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"}
BLOCK_RE = re.compile(r"\b(function|if|do|repeat|end|until)\b")
STDPATH_CALL = re.compile(r"""(?:[A-Za-z_]\w*\s*\.\s*)*stdpath\s*\(\s*(["'])(\w+)\1\s*\)""")
FORMAT_SPEC = re.compile(r"%[-+ #0]*\d*(?:\.\d+)?[sdiqfgcxXoeEaA%]")
MAX_WAYS = 64


def _str_end(s, p):
    """The end of the short string that starts at s[p]."""
    q, j = s[p], p + 1
    while j < len(s) and s[j] != q and s[j] != "\n":
        j += 2 if s[j] == "\\" else 1
    return min(j + 1, len(s))


def _long_end(s, p):
    """The end of the long bracket ([[...]], [=[...]=]) that starts at s[p]."""
    m = LONG_OPEN.match(s, p)
    close = "]" + m.group(1) + "]"
    e = s.find(close, m.end())
    return len(s) if e < 0 else e + len(close)


def lua_text(txt):
    """(code, bare): the Lua text with every comment blanked, and the same with every string's content blanked
    too (quotes kept). Both keep every newline and the length, so a position means the same in all three."""
    code, bare = [], []
    i, n = 0, len(txt)
    while i < n:
        c = txt[i]
        if c in "\"'":
            e = _str_end(txt, i)
            code.append(txt[i:e])
            bare.append(c + re.sub(r"[^\n]", " ", txt[i + 1:e - 1]) + txt[e - 1:e] if e - i >= 2 else txt[i:e])
            i = e
        elif txt.startswith("--", i):
            if LONG_OPEN.match(txt, i + 2):
                e = _long_end(txt, i + 2)
            else:
                e = txt.find("\n", i)
                e = n if e < 0 else e
            blank = re.sub(r"[^\n]", " ", txt[i:e])
            code.append(blank)
            bare.append(blank)
            i = e
        elif c == "[" and LONG_OPEN.match(txt, i):
            e = _long_end(txt, i)
            code.append(txt[i:e])
            bare.append(re.sub(r"[^\n]", " ", txt[i:e]))
            i = e
        else:
            code.append(c)
            bare.append(c)
            i += 1
    return "".join(code), "".join(bare)


def _ws(s, p):
    while p < len(s) and s[p] in " \t\r\n":
        p += 1
    return p


def _bracket_end(s, p):
    """The end of the bracketed group that starts at s[p] ( (, [ or { ), strings skipped."""
    depth, j = 0, p
    while j < len(s):
        c = s[j]
        if c in "\"'":
            j = _str_end(s, j)
            continue
        if c == "[" and LONG_OPEN.match(s, j):
            j = _long_end(s, j)
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                return j + 1
        j += 1
    return len(s)


def read_atom(s, p):
    """(text, end) of the operand at p: a string, a bracketed group, or a name with its .field, :method, (call)
    and [index] suffixes; (None, p) when no operand starts there."""
    p = _ws(s, p)
    if p >= len(s):
        return None, p
    c = s[p]
    if c in "\"'":
        return s[p:_str_end(s, p)], _str_end(s, p)
    if c == "[" and LONG_OPEN.match(s, p):
        return s[p:_long_end(s, p)], _long_end(s, p)
    if c in "({":
        e = _bracket_end(s, p)
    else:
        m = NAME_AT.match(s, p)
        if not m or m.group(0) in LUA_KEYWORDS:
            return None, p
        e = m.end()
    while e < len(s):
        if s[e] in ".:" and not s.startswith("..", e):
            m = NAME_AT.match(s, _ws(s, e + 1))
            if not m:
                break
            e = m.end()
        elif s[e] == "(" or (s[e] == "[" and not LONG_OPEN.match(s, e)):
            e = _bracket_end(s, e)
        else:
            break
    return s[p:e], e


def read_chain(s, p):
    """(operands, end) of the `a .. b .. c` chain at p."""
    a, e = read_atom(s, p)
    if a is None:
        return [], p
    atoms = [a]
    while True:
        q = _ws(s, e)
        if not (s.startswith("..", q) and not s.startswith("...", q)):
            return atoms, e
        a, e2 = read_atom(s, q + 2)
        if a is None:
            return atoms, e
        atoms.append(a)
        e = e2


def read_expr(s, p):
    """The chains of the expression at p, its `or` and `and` alternatives each one chain."""
    chains = []
    while True:
        atoms, e = read_chain(s, p)
        if not atoms:
            return chains
        chains.append(atoms)
        m = re.compile(r"(?:or|and)\b").match(s, _ws(s, e))
        if not m:
            return chains
        p = m.end()


def split_args(inner):
    """The top-level comma-separated parts of a call's argument text."""
    out, depth, start, j = [], 0, 0, 0
    while j < len(inner):
        c = inner[j]
        if c in "\"'":
            j = _str_end(inner, j)
            continue
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "," and depth == 0:
            out.append(inner[start:j])
            start = j + 1
        j += 1
    out.append(inner[start:])
    return [a for a in out if a.strip()]


def _lit(atom):
    """The text of a string operand, or None."""
    if atom[:1] in "\"'" and len(atom) >= 2 and atom[-1] == atom[0]:
        return atom[1:-1]
    m = LONG_OPEN.match(atom)
    if m and atom.endswith("]" + m.group(1) + "]"):
        return atom[m.end():len(atom) - len(m.group(1)) - 2].lstrip("\n")
    return None


def _paths(*vals):
    out = set()
    for v in vals:
        if v and v[0] == "paths":
            out |= v[1]
    return ("paths", set(sorted(out)[:MAX_WAYS])) if out else None


class LuaFile:
    """One Lua file of the plugin: its assignments, functions and the modules it requires, by name."""

    def __init__(self, rel, txt, tree):
        self.rel, self.tree = rel, tree
        self.code, self.bare = lua_text(txt)
        self.memo = {}
        self.assigns = {}
        for m in re.finditer(r"(?<![\w.:])(local\s+)?([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*=(?!=)", self.bare):
            name = re.sub(r"\s+", "", m.group(2))
            if name.split(".")[0] in LUA_KEYWORDS:
                continue
            self.assigns.setdefault(name, []).append((m.start(2), bool(m.group(1)), m.end()))
        self.funcs = {}
        for m in re.finditer(r"(?<![\w.:])function\s+([A-Za-z_][\w.:]*)\s*\(", self.bare):
            self.funcs.setdefault(m.group(1).replace(":", "."), []).append(self.body(m.start()))
        for m in re.finditer(r"(?<![\w.:])([A-Za-z_][\w.]*)\s*=\s*function\s*\(", self.bare):
            self.funcs.setdefault(m.group(1), []).append(self.body(self.bare.index("function", m.end(1))))
        self.requires = {}
        for m in re.finditer(r"""(?<![\w.:])(?:local\s+)?([A-Za-z_]\w*)\s*=\s*require\s*\(?\s*["']([\w.]+)["']""", self.code):
            self.requires[m.group(1)] = m.group(2)
        tail = re.findall(r"(?m)^return\s+([A-Za-z_]\w*)\s*$", self.bare)
        self.table = tail[-1] if tail else "M"

    def body(self, at):
        """(start, end) of the function whose `function` keyword is at `at`."""
        depth = 0
        for m in BLOCK_RE.finditer(self.bare, at):
            depth += -1 if m.group(1) in ("end", "until") else 1
            if depth == 0:
                return at, m.end()
        return at, len(self.bare)

    def built(self):
        """Every stdpath() path a chain of this file builds, written stdpath("k")/a/*/b."""
        out = set()
        for m in NAME_AT.finditer(self.bare):
            p = m.start()
            if m.group(0) in LUA_KEYWORDS or (p and (self.bare[p - 1] in ".:" or self.bare[p - 1].isalnum() or self.bare[p - 1] == "_")):
                continue
            q = p - 1
            while q >= 0 and self.bare[q] in " \t\r\n":
                q -= 1
            if q >= 1 and self.bare[q - 1:q + 1] == ".." and self.bare[q - 2:q - 1] != ".":
                continue
            atoms, _ = read_chain(self.code, p)
            v = self.chain(atoms, p, frozenset()) if atoms else None
            if v and v[0] == "paths":
                out |= {t for t in v[1] if re.match(r'stdpath\("\w+"\)/', t)}
        return out

    def expr(self, p, seen):
        """The value of the expression at position p of this file."""
        key = ("expr", p)
        if key in self.memo:
            return self.memo[key]
        if key in seen:
            return None
        chains = read_expr(self.code, p)
        vals = [self.chain(c, p, seen | {key}) for c in chains]
        v = _paths(*vals) or (vals[0] if len(vals) == 1 and vals[0] and vals[0][0] == "lit" else None)
        self.memo[key] = v
        return v

    def chain(self, atoms, at, seen):
        """The value of an operand chain: ("paths", {templates}) when it starts with a stdpath() path,
        ("lit", text) when every part is a literal, else None."""
        vals = [self.atom(a, at, seen) for a in atoms]
        if len(vals) == 1:
            return vals[0]
        if vals[0] and vals[0][0] == "paths":
            out = set(vals[0][1])
            for v in vals[1:]:
                piece = v[1] if v and v[0] == "lit" else "*"
                out = {re.sub(r"\*+", "*", t + piece) for t in out}
            return ("paths", out)
        if all(v and v[0] == "lit" for v in vals):
            return ("lit", "".join(v[1] for v in vals))
        return None

    def atom(self, a, at, seen):
        a = a.strip()
        lit = _lit(a)
        if lit is not None:
            return ("lit", lit)
        m = STDPATH_CALL.fullmatch(a)
        if m:
            return ("paths", {f'stdpath("{m.group(2)}")'})
        if a.startswith("(") and _bracket_end(a, 0) == len(a):
            return self.inner(a[1:-1], at, seen)
        if a.startswith("("):
            e = _bracket_end(a, 0)
            fm = re.match(r"\s*:\s*format\s*\(", a[e:])
            if fm and _bracket_end(a, e + fm.end() - 1) == len(a):
                return self.format(a[1:e - 1], split_args(a[e + fm.end():-1]), at, seen)
            return None
        call = re.match(r"([A-Za-z_][\w.:]*)\s*\(", a)
        if call and _bracket_end(a, call.end() - 1) == len(a):
            name, args = re.sub(r"\s+", "", call.group(1)).replace(":", "."), split_args(a[call.end():-1])
            if name in ("vim.fs.joinpath", "vim.fs.normalize") and args:
                vals = [self.inner(x, at, seen) for x in (args if name == "vim.fs.joinpath" else args[:1])]
                if not (vals[0] and vals[0][0] == "paths"):
                    return None
                out = set(vals[0][1])
                for v in vals[1:]:
                    piece = "/" + (v[1].strip("/") if v and v[0] == "lit" else "*")
                    out = {re.sub(r"\*+", "*", t + piece) for t in out}
                return ("paths", out)
            if name == "string.format" and args:
                return self.format(args[0], args[1:], at, seen)
            return self.call(name, seen)
        m = re.fullmatch(r"""require\s*\(?\s*["']([\w.]+)["']\s*\)?\s*\.\s*([A-Za-z_]\w*)\s*(\(.*\))?""", a, re.S)
        if m:
            other = self.tree.module(m.group(1))
            if not other:
                return None
            name = other.table + "." + m.group(2)
            return other.call(name, seen) if m.group(3) else other.name(name, None, seen)
        if re.fullmatch(r"[A-Za-z_][\w.]*", a):
            return self.name(a, at, seen)
        return None

    def format(self, fmt, args, at, seen):
        """The value of string.format(fmt, args...): a path when fmt starts with the %s a stdpath() path fills."""
        f = _lit(fmt.strip())
        if f is None or not f.startswith("%s") or not args:
            return None
        first = self.inner(args[0], at, seen)
        if not (first and first[0] == "paths"):
            return None
        rest, k, text = f[2:], 1, ""
        for piece in re.split(r"(%s)" % FORMAT_SPEC.pattern, rest):
            if not FORMAT_SPEC.fullmatch(piece):
                text += piece
            elif piece == "%%":
                text += "%"
            else:
                v = self.inner(args[k], at, seen) if k < len(args) else None
                text += v[1] if v and v[0] == "lit" else "*"
                k += 1
        return ("paths", {re.sub(r"\*+", "*", t + text) for t in first[1]})

    def inner(self, text, at, seen):
        """The value of an expression written as text (a call's argument, a bracketed group)."""
        chains = read_expr(text, 0)
        vals = [self.chain(c, at, seen) for c in chains]
        return _paths(*vals) or (vals[0] if len(vals) == 1 and vals[0] and vals[0][0] == "lit" else None)

    def via(self, name):
        """(the module file, its name for the member) when `name` is a member of a required module."""
        head, _, rest = name.partition(".")
        if rest and head in self.requires:
            other = self.tree.module(self.requires[head])
            if other:
                return other, other.table + "." + rest
        return None, None

    def name(self, name, at, seen):
        """The value a name holds at position `at` (None: anywhere in the file)."""
        defs = self.assigns.get(name)
        if not defs:
            other, member = self.via(name)
            return other.name(member, None, seen) if other else None
        use = []
        if at is not None:
            for d in sorted((d for d in defs if d[0] < at), reverse=True):
                use.append(d)
                if d[1]:
                    break
        vals = [self.expr(d[2], seen) for d in (use or defs)]
        if all(v and v[0] == "lit" for v in vals) and len({v[1] for v in vals}) == 1:
            return vals[0]
        return _paths(*vals)

    def call(self, name, seen):
        """The value a call of the function `name` returns."""
        key = ("call", name)
        if key in self.memo:
            return self.memo[key]
        if key in seen:
            return None
        bodies = self.funcs.get(name)
        if not bodies:
            other, member = self.via(name)
            return other.call(member, seen) if other else None
        vals = []
        for start, end in bodies:
            for r in re.finditer(r"\breturn\b", self.bare[start:end]):
                vals.append(self.expr(start + r.end(), seen | {key}))
        v = _paths(*vals) or (vals[0] if len(vals) == 1 and vals[0] and vals[0][0] == "lit" else None)
        self.memo[key] = v
        return v


class LuaTree:
    """The plugin's Lua files (tests/ is not the plugin), by path and by module name."""

    def __init__(self, root):
        self.root, self.files, self.by_module = root, {}, {}
        for rel in text_files(root):
            if rel.endswith(".lua") and not rel.startswith("tests/"):
                self.by_module[self.module_name(rel)] = rel

    @staticmethod
    def module_name(rel):
        m = re.sub(r"^lua/", "", rel)[:-len(".lua")]
        return re.sub(r"/init$", "", m).replace("/", ".")

    def file(self, rel):
        if rel not in self.files:
            self.files[rel] = LuaFile(rel, read(self.root, rel) or "", self)
        return self.files[rel]

    def module(self, name):
        rel = self.by_module.get(name)
        return self.file(rel) if rel else None


def stdpath_paths(root):
    """Every path the plugin's Lua builds from stdpath(), written stdpath("kind")/literal/*: a part the code
    fills in (a variable, a call) is one *."""
    tree = LuaTree(root)
    out = set()
    for rel in sorted(tree.by_module.values()):
        if re.search(r"stdpath|require", read(root, rel) or ""):
            out |= tree.file(rel).built()
    return out


def lua_quote_path(q):
    """A quote of a path in the docs written as Lua (vim.fn.stdpath("k") .. "/a/b"), in the stdpath("k")/a/b form,
    a name or call in it one *; None for any other quote."""
    if not re.match(r"""(?:vim\.fn\.)?stdpath\(\s*["']\w+["']\s*\)\s*\.\.""", q):
        return None
    atoms, end = read_chain(q, 0)
    if _ws(q, end) != len(q):
        return None
    kind = STDPATH_CALL.fullmatch(atoms[0].strip())
    if not kind:
        return None
    text = "".join(_lit(a.strip()) if _lit(a.strip()) is not None else "*" for a in atoms[1:])
    return f'stdpath("{kind.group(2)}")' + re.sub(r"\*+", "*", text)


# D8's reading of the variables: the files of code (the docs and this audit, which plants made-up names, are not)
VAR_CODE_EXT = {".lua", ".rs", ".sh", ".py", ".c", ".h", ".js"}
AUDIT_SELF = "tests/audit/image_docs_audit.py"


def var_code(root):
    """The text of every file of code in the tree, its comments left out (Lua's, and a whole line of //
    or # elsewhere), so that a name only a comment holds is not read."""
    parts = []
    for rel in text_files(root):
        ext = os.path.splitext(rel)[1]
        if ext not in VAR_CODE_EXT or rel == AUDIT_SELF:
            continue
        txt = read(root, rel) or ""
        if ext == ".lua":
            txt = lua_text(txt)[0]
        elif ext in (".rs", ".c", ".h", ".js"):
            txt = re.sub(r"(?m)^[ \t]*//.*$", "", txt)
        else:
            txt = re.sub(r"(?m)^[ \t]*#.*$", "", txt)
        parts.append(txt)
    return "\n".join(parts)


def rule_quotes(root):
    bad = []
    raw = docs_text(root)
    # the inline quotes of the prose: fenced blocks go first (their backticks would pair with the prose's),
    # and a quote may run over a line break
    prose = re.sub(r"(?ms)^[ \t]*```.*?^[ \t]*```[^\n]*$", " ", raw)
    readme = re.sub(r"\s+", " ", prose)
    quotes = [(m.group(1), m.start()) for m in QUOTE_RE.finditer(readme)]
    known = image_types(root)
    # the line shown without the library: every quote of it is the code's line for the type it names
    seen = 0
    for q, _ in quotes:
        m = re.match(r"\[(\S+) image: ", q)
        if not m or "libjupynvim" not in q:
            continue
        seen += 1
        mime = m.group(1) if m.group(1).startswith("image/") else "image/" + m.group(1)
        want = missing_line(root, mime)
        if want is None:
            bad.append(f"D8 {IMAGE_LUA}: the line shown without libjupynvim (MISSING and its one format call) is not found")
        elif mime not in known:
            bad.append(f"D8 docs: quotes `{q}` for {mime}, a type the pipeline does not know")
        elif q != want:
            bad.append(f"D8 docs: quotes `{q}`, the code shows `{want}` for {mime}")
    if not seen:
        bad.append("D8 docs: does not quote the line shown in place of an image without libjupynvim")
    # the names of the shared-memory objects and files, and the base their numbers are written in
    names = object_names(root)
    shown = [(q, at) for q, at in quotes if q.startswith("/jnv") or "tty-graphics-protocol" in q]
    if names is None:
        bad.append(f"D8 {SHM_RS}: the object and file name formats are not found")
    elif not shown:
        bad.append("D8 docs: does not name the shared-memory objects and files")
    else:
        for q, at in shown:
            if q not in names[:2]:
                bad.append(f"D8 docs: quotes `{q}`, the code makes `{names[0]}` and `{names[1]}`")
            start = readme.rfind(". ", 0, at) + 1
            end = readme.find(". ", at)
            sentence = readme[start:end if end >= 0 else len(readme)]
            if names[2] and not re.search(r"\bhex\b", sentence):
                bad.append(f"D8 docs: `{q}` is named without saying its numbers are hex, as the code writes them")
            if not names[2] and re.search(r"\bhex\b", sentence):
                bad.append(f"D8 docs: `{q}` is said to be hex, the code writes it in decimal")
    # the stdpath() paths, written stdpath("k")/a/b or as the Lua vim.fn.stdpath("k") .. "/a/b": each is one the
    # plugin's Lua builds, in one expression or in steps, or a folder of one (a <name> in the quote is a part the
    # code fills in, a variable or a call)
    built = None
    for q, _ in quotes:
        path = q if re.fullmatch(r'stdpath\("\w+"\)/\S+', q) else lua_quote_path(q)
        if path is None:
            continue
        built = stdpath_paths(root) if built is None else built
        want = re.sub(r"\*+", "*", re.sub(r"<[^<>/]+>", "*", path))
        if not any(b == want or (b.startswith(want) and (want.endswith("/") or b[len(want)] == "/")) for b in built):
            bad.append(f"D8 docs: quotes `{q}`, a path no Lua file builds")
    # the variables, quoted or in a block: each is one a file of code reads (any crate, script or Lua file)
    code = var_code(root)
    for var in sorted(set(re.findall(r"\bJUPYNVIM_\w+", raw))):
        if not re.search(r"\b%s\b" % var, code):
            bad.append(f"D8 docs: names {var}, and no code reads it")
    return bad


RULES = [rule_names, rule_options, rule_commands, rule_claims, rule_stale, rule_text, rule_rpc, rule_quotes]


def run(root):
    bad = []
    for r in RULES:
        bad.extend(r(root))
    return bad


# ---- the rules on made-up trees: each must fire on its violation and stay quiet on the clean tree ----

CLEAN = {
    "README.md": (
        "## Configuration\n\n```lua\n  image_renderer = \"placeholder\",\n  image_rows = nil,\n  image_cols = nil,\n"
        "  image_scale = \"auto\",\n  image_memory_mb = nil,\n  fetch_fonts = true,\n```\n\n"
        "`:JupynvimImageMode {placeholder\\|kitty\\|text}` `:JupynvimRenderStats` `:JupynvimPauseAnimations`\n"
        "\"chafa\" is the old name of text.\n"
    ),
    "lua/jupynvim/init.lua": (
        "  image_renderer = \"placeholder\",\n  image_rows = nil,\n  image_cols = nil,\n  image_scale = \"auto\",\n"
        "  image_memory_mb = nil,\n  fetch_fonts = true,\n  -- (\"chafa\" is accepted as its old name)\n"
    ),
    "lua/jupynvim/backend/commands.lua": (
        'if mode == "chafa" then mode = "text" end\n'
        'nvim_create_user_command("JupynvimImageMode", f, { complete = function() return { "placeholder", "kitty", "text" } end })\n'
        'nvim_create_user_command("JupynvimRenderStats", f, {})\nnvim_create_user_command("JupynvimPauseAnimations", f, {})\n'
    ),
    "lua/jupynvim/notebook/image.lua": (
        'if r == "chafa" then r = "text" end\n(renderer == "chafa" and "text" or renderer)\nif rd == "chafa" then rd = "text" end\n'
        'kitty_call_async("kitty_transmit_only", {})\n'
    ),
    "core/src/rpc/mod.rs": '"kitty_transmit_only" => x,\n',
}

# D8's tree: the quotes as the code makes them
MISSING_JPEG = "[jpeg image: needs libjupynvim, see :checkhealth jupynvim]"
Q_CLEAN = {
    "README.md": (
        "```lua\n  -- `false` and `x` in a block, JUPYNVIM_NATIVE=off\n```\n\n"
        f"A JPEG shows one line,\n`{MISSING_JPEG}`, and an SVG\n"
        "`[svg+xml image: needs libjupynvim, see :checkhealth jupynvim]`.\n"
        "Objects are named `/jnv<pid>_<n>` and files `tty-graphics-protocol-jnv<pid>_<n>`, the process id and a\n"
        "counter in hex. The scale is kept in `stdpath(\"state\")/jupynvim/cells.json`, a release in\n"
        "`stdpath(\"cache\")/jupynvim/release/<tag>/`. Set\n"
        "`JUPYNVIM_FORCE_KITTY_IN_TMUX=1` to keep it.\n"
    ),
    IMAGE_LUA: (
        'local MISSING = "[%s image: needs libjupynvim, see :checkhealth jupynvim]"\n'
        '  img.missing_text = MISSING:format((tostring(mime or "image")):gsub("^image/", ""))\n'
        'local function cells_path() return vim.fn.stdpath("state") .. "/jupynvim/cells.json" end\n'
        'local MIME_CODE = { ["image/png"] = 1, ["image/jpeg"] = 2, ["image/gif"] = 3, ["image/webp"] = 4, ["image/bmp"] = 5,\n'
        '                    ["image/svg+xml"] = 6 }\n'
    ),
    "lua/jupynvim/init.lua": "if vim.env.JUPYNVIM_FORCE_KITTY_IN_TMUX then end\n",
    "lua/jupynvim/backend/connect.lua": 'return vim.fn.stdpath("cache") .. "/jupynvim/release/" .. tag .. "/" .. asset\n',

    "lua/jupynvim/native.lua": "local v = vim.env.JUPYNVIM_NATIVE\n",
    SHM_RS: (
        '            let name = format!("/jnv{pid:x}_{n:x}");\n'
        'pub const FILE_MARK: &str = "tty-graphics-protocol-jnv";\n'
        '        let path = format!("{dir}/{FILE_MARK}{pid:x}_{n:x}");\n'
    ),
}

# D8: the ways Lua builds a stdpath() path. Each maps to (a quote of a path the code builds, the code, a quote
# of a path it does not build)
PATH_WAYS = {
    "a folder in a field, joined later": (
        '`stdpath("cache")/jupynvim/web.log`',
        {"lua/jupynvim/web/init.lua": (
            "function M.config(c)\n"
            '  c.log_dir = vim.fn.stdpath("cache") .. "/jupynvim"\n'
            '  c.log = c.log_dir .. "/web.log"\n'
            "end\n")},
        '`stdpath("cache")/jupynvim/helper.log`',
    ),
    "a folder in a local, joined later": (
        '`stdpath("cache")/jupynvim/lua.log`',
        {"lua/jupynvim/log.lua": (
            'local cache = vim.fn.stdpath("cache") .. "/jupynvim"\n'
            "for _ = 0, 3 do\n  pcall(vim.fn.mkdir, cache, \"p\")\nend\n"
            'local path = cache .. "/lua.log"\n')},
        '`stdpath("state")/jupynvim/lua.log`',
    ),
    "the path quoted as Lua": (
        '`vim.fn.stdpath("cache") .. "/jupynvim/lua.log"`',
        {"lua/jupynvim/log.lua": (
            'local cache = vim.fn.stdpath("cache") .. "/jupynvim"\n'
            'local path = cache .. "/lua.log"\n')},
        '`vim.fn.stdpath("cache") .. "/jupynvim/core.log"`',
    ),
    "a folder a function returns, joined later": (
        '`stdpath("data")/jupynvim/fonts/<file>`',
        {"lua/jupynvim/notebook/image_fonts.lua": (
            'function M.dir() return vim.fn.stdpath("data") .. "/jupynvim/fonts" end\n'
            "local function have(f)\n"
            '  return vim.uv.fs_stat(M.dir() .. "/" .. f.file)\n'
            "end\n")},
        '`stdpath("data")/jupynvim/font/<file>`',
    ),
    "a function with an early return": (
        '`stdpath("state")/jupynvim/cursors.json`',
        {"lua/jupynvim/notebook/cursor_persist.lua": (
            "local function store_file()\n"
            "  local override = vim.env.JUPYNVIM_CURSOR_STORE\n"
            '  if override and override ~= "" then return override end\n'
            '  local dir = vim.fn.stdpath("state") .. "/jupynvim"\n'
            '  pcall(vim.fn.mkdir, dir, "p")\n'
            '  return dir .. "/cursors.json"\n'
            "end\n")},
        '`stdpath("state")/jupynvim/cursor.json`',
    ),
    "another module's function": (
        '`stdpath("data")/jupynvim/chrome-headless-shell/<version>/chrome`',
        {"lua/jupynvim/web/chrome.lua": (
            "local M = {}\n"
            'function M.root() return vim.fn.stdpath("data") .. "/jupynvim/chrome-headless-shell" end\n'
            "return M\n"),
         "lua/jupynvim/web/fetch.lua": (
            'local Chrome = require("jupynvim.web.chrome")\n'
            'local function exe(v) return Chrome.root() .. "/" .. v .. "/chrome" end\n')},
        '`stdpath("data")/jupynvim/chrome-headless-shell/<version>/chromium`',
    ),
    "vim.fs.joinpath": (
        '`stdpath("cache")/jupynvim/probes.json`',
        {"lua/jupynvim/backend/probes.lua": 'local p = vim.fs.joinpath(vim.fn.stdpath("cache"), "jupynvim", "probes.json")\n'},
        '`stdpath("cache")/jupynvim/probe.json`',
    ),
    "a module's function called through require()": (
        '`stdpath("data")/jupynvim/fonts/x.ttf`',
        {"lua/jupynvim/notebook/image_fonts.lua": (
            "local Fonts = {}\n"
            'function Fonts.dir() return vim.fn.stdpath("data") .. "/jupynvim/fonts" end\n'
            "return Fonts\n"),
         "lua/jupynvim/notebook/image.lua": (
            Q_CLEAN[IMAGE_LUA] + 'local f = require("jupynvim.notebook.image_fonts").dir() .. "/x.ttf"\n')},
        '`stdpath("data")/jupynvim/fonts/y.ttf`',
    ),
    "another module's field": (
        '`stdpath("state")/jupynvim/mod/f.json`',
        {"lua/jupynvim/mod.lua": 'local M = {}\nM.dir = vim.fn.stdpath("state") .. "/jupynvim/mod"\nreturn M\n',
         "lua/jupynvim/use.lua": 'local Mod = require("jupynvim.mod")\nlocal f = Mod.dir .. "/f.json"\n'},
        '`stdpath("state")/jupynvim/mod/g.json`',
    ),
    "a function assigned to a field": (
        '`stdpath("data")/jupynvim/d/f.bin`',
        {"lua/jupynvim/assigned.lua": (
            'M.dir = function() return vim.fn.stdpath("data") .. "/jupynvim/d" end\n'
            'local f = M.dir() .. "/f.bin"\n')},
        '`stdpath("data")/jupynvim/d/g.bin`',
    ),
    "an or between the env and the default": (
        '`stdpath("cache")/jupynvim/rt/x.sock`',
        {"lua/jupynvim/rt.lua": (
            'local root = vim.env.JUPYNVIM_RT or vim.fn.stdpath("cache") .. "/jupynvim/rt"\n'
            'local sock = root .. "/x.sock"\n')},
        '`stdpath("cache")/jupynvim/rt/y.sock`',
    ),
    "vim.fs.normalize": (
        '`stdpath("cache")/jupynvim/norm/z.json`',
        {"lua/jupynvim/norm.lua": (
            'local d = vim.fs.normalize(vim.fn.stdpath("cache") .. "/jupynvim/norm")\n'
            'local f = d .. "/z.json"\n')},
        '`stdpath("cache")/jupynvim/norm/w.json`',
    ),
    "a path quoted as Lua with a part the code fills in": (
        '`vim.fn.stdpath("state") .. "/jupynvim/undo/" .. name .. ".json"`',
        {"lua/jupynvim/undo.lua": 'local function undo_file(uf)\n  return vim.fn.stdpath("state") .. "/jupynvim/undo/" .. vim.fn.sha256(uf) .. ".json"\nend\n'},
        '`vim.fn.stdpath("state") .. "/jupynvim/undo/" .. name .. ".txt"`',
    ),
    "string.format and :format": (
        '`stdpath("state")/jupynvim/fmt.json`',
        {"lua/jupynvim/fmt.lua": (
            'local a = ("%s/jupynvim/fmt.json"):format(vim.fn.stdpath("state"))\n'
            'local b = string.format("%s/jupynvim/%s.log", vim.fn.stdpath("cache"), name)\n')},
        '`stdpath("cache")/jupynvim/fmt.json`',
    ),
    "string.format with a name": (
        '`stdpath("cache")/jupynvim/<name>.log`',
        {"lua/jupynvim/fmt.lua": 'local b = string.format("%s/jupynvim/%s.log", vim.fn.stdpath("cache"), name)\n'},
        '`stdpath("cache")/jupynvim/<name>.txt`',
    ),
    "stdpath through a local alias of vim.fn": (
        '`stdpath("data")/jupynvim/alias.bin`',
        {"lua/jupynvim/alias.lua": 'local fn = vim.fn\nlocal p = fn.stdpath("data") .. "/jupynvim/alias.bin"\n'},
        '`stdpath("data")/jupynvim/alias.dat`',
    ),
    "a chain over lines": (
        '`stdpath("cache")/jupynvim/deployed.json`',
        {"lua/jupynvim/backend/deploy.lua": (
            'local dir = vim.fn.stdpath("cache")\n  .. "/jupynvim"\n'
            'local f = dir\n  .. "/deployed.json"\n')},
        '`stdpath("cache")/deployed.json`',
    ),
    "a name that holds the file name": (
        '`stdpath("state")/jupynvim/recent.json`',
        {"lua/jupynvim/recent.lua": (
            'local NAME = "recent.json"\n'
            'local dir = vim.fn.stdpath("state") .. "/jupynvim"\n'
            'local f = dir .. "/" .. NAME\n')},
        '`stdpath("state")/jupynvim/recents.json`',
    ),
    "the nearest assignment of a name": (
        '`stdpath("state")/jupynvim/b.json`',
        {"lua/jupynvim/two.lua": (
            "local function a()\n"
            '  local dir = vim.fn.stdpath("cache") .. "/jupynvim"\n'
            '  return dir .. "/a.json"\n'
            "end\n"
            "local function b()\n"
            '  local dir = vim.fn.stdpath("state") .. "/jupynvim"\n'
            '  return dir .. "/b.json"\n'
            "end\n")},
        '`stdpath("cache")/jupynvim/b.json`',
    ),
    "a field set further down": (
        '`stdpath("state")/jupynvim/x.json`',
        {"lua/jupynvim/later.lua": (
            'function M.read() return io.open(M.dir .. "/x.json") end\n'
            'function M.setup() M.dir = vim.fn.stdpath("state") .. "/jupynvim" end\n')},
        '`stdpath("state")/jupynvim/y.json`',
    ),
    "built only in a comment, a string or a test": (
        '`stdpath("cache")/jupynvim/web.log`',
        {"lua/jupynvim/web/init.lua": 'local d = vim.fn.stdpath("cache") .. "/jupynvim"\nlocal f = d .. "/web.log"\n',
         "lua/jupynvim/web/old.lua": (
            '-- local f = vim.fn.stdpath("cache") .. "/jupynvim/old.log"\n'
            'local s = \'vim.fn.stdpath("cache") .. "/jupynvim/old.log"\'\n'
            'local t = [[vim.fn.stdpath("cache") .. "/jupynvim/old.log"]]\n'
            '--[[ local f = vim.fn.stdpath("cache") .. "/jupynvim/old.log" ]]\n'),
         "tests/spec/web/old_spec.lua": 'local f = vim.fn.stdpath("cache") .. "/jupynvim/old.log"\n'},
        '`stdpath("cache")/jupynvim/old.log`',
    ),
}
# D8: the files of code that read a variable: the docs name JUPYNVIM_WEB_LOG, and each tree reads it
VAR_WAYS = {
    "a variable read by another crate": {"core/web/src/log.rs": 'let level = std::env::var("JUPYNVIM_WEB_LOG");\n'},
    "a variable read by a script": {"tools/web.sh": 'level="${JUPYNVIM_WEB_LOG:-info}"\n'},
    "a variable read by a Python helper": {"examples/web.py": 'level = os.environ.get("JUPYNVIM_WEB_LOG")\n'},
}
# D8: each tree only names JUPYNVIM_WEB_LOG where no code reads it
VAR_NOT_READ = {
    "a variable named only in a doc": {"docs/web.md": "Set JUPYNVIM_WEB_LOG=debug.\n"},
    "a variable named only in comments": {
        "core/web/src/log.rs": "// JUPYNVIM_WEB_LOG was read here\n",
        "lua/jupynvim/web/init.lua": "-- JUPYNVIM_WEB_LOG\n--[[ JUPYNVIM_WEB_LOG ]]\n",
        "tools/web.sh": "# JUPYNVIM_WEB_LOG\n",
    },
    "a variable named only in this audit": {AUDIT_SELF: 'MADE_UP = "JUPYNVIM_WEB_LOG"\n'},
}


def self_test():
    made = []
    try:
        return _self_test(made)
    finally:
        for d in made:
            shutil.rmtree(d, ignore_errors=True)


def _self_test(made):
    failures = []

    def tree(files):
        d = tempfile.mkdtemp(prefix="imgdocs_audit_")
        made.append(d)
        for rel, txt in files.items():
            p = os.path.join(d, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "w", encoding="utf-8") as f:
                f.write(txt)
        return d

    def expect(name, files, rule, tag, fires):
        d = tree(files)
        got = [b for b in rule(d) if b.startswith(tag)]
        if fires and not got:
            failures.append(f"self-test {name}: {rule.__name__} stayed quiet on its violation")
        if not fires and got:
            failures.append(f"self-test {name}: {rule.__name__} fired on the clean tree: {got[0]}")

    # the clean tree has no names, options, commands or rpc faults (claims and stale need the real docs)
    for rule, tag in ((rule_names, "D1"), (rule_options, "D2"), (rule_commands, "D3"), (rule_rpc, "D7"), (rule_stale, "D5"), (rule_text, "D6")):
        got = [b for b in rule(tree(CLEAN)) if b.startswith(tag)]
        if got:
            failures.append(f"self-test clean: {rule.__name__}: {got[0]}")

    def with_(files, **over):
        out = dict(files)
        out.update(over)
        return out

    expect("README names ImageMagick", with_(CLEAN, **{"README.md": CLEAN["README.md"] + "needs ImageMagick 7\n"}), rule_names, "D1", True)
    expect("a second chafa line", with_(CLEAN, **{"README.md": CLEAN["README.md"] + "install chafa\n"}), rule_names, "D1", True)
    expect("a chafa line not an old name", with_(CLEAN, **{"README.md": "chafa is optional\n"}), rule_names, "D1", True)
    expect("a lua file names magick", with_(CLEAN, **{"lua/jupynvim/x.lua": "vim.fn.exepath('magick')\n"}), rule_names, "D1", True)
    expect("the alias is gone", with_(CLEAN, **{"lua/jupynvim/backend/commands.lua": "x\n"}), rule_names, "D1", True)
    expect("a folder the .gitignore lists is not read", with_(CLEAN, **{".gitignore": "notes/\n", "notes/x.md": "magick\n"}), rule_names, "D1", False)
    expect("a folder it does not list is", with_(CLEAN, **{"notes/x.md": "magick\n"}), rule_names, "D1", True)
    expect("an option default differs", with_(CLEAN, **{"README.md": CLEAN["README.md"].replace("image_rows = nil", "image_rows = 16")}), rule_options, "D2", True)
    expect("an option is missing", with_(CLEAN, **{"README.md": CLEAN["README.md"].replace("fetch_fonts = true,\n", "")}), rule_options, "D2", True)
    expect("a mode is not listed", with_(CLEAN, **{"README.md": CLEAN["README.md"].replace("placeholder\\|kitty\\|text", "placeholder\\|kitty")}), rule_options, "D2", True)
    expect("a command is not created", with_(CLEAN, **{"README.md": CLEAN["README.md"] + "`:JupynvimGhost`\n"}), rule_commands, "D3", True)
    expect("a stale sentence", with_(CLEAN, **{"README.md": CLEAN["README.md"] + "frame extraction\n"}), rule_stale, "D5", True)
    expect("text mode said to be for terminals without graphics", with_(CLEAN, **{"README.md": CLEAN["README.md"] + "A terminal without graphics gets half blocks.\n"}), rule_stale, "D5", True)
    expect("an em dash", with_(CLEAN, **{"README.md": CLEAN["README.md"] + "a \u2014 b\n"}), rule_text, "D6", True)
    page = {"README.md": "Short.\n", "docs/configuration.md": CLEAN["README.md"]}
    for rule, tag in ((rule_names, "D1"), (rule_options, "D2"), (rule_commands, "D3"), (rule_text, "D6")):
        expect(f"the detail in a page of docs/ ({tag})", with_(CLEAN, **page), rule, tag, False)
    expect("a page of docs/ with another default",
           with_(CLEAN, **{**page, "docs/configuration.md": CLEAN["README.md"].replace("image_rows = nil", "image_rows = 16")}), rule_options, "D2", True)
    expect("the README's short block with another default", with_(CLEAN, **{**page, "README.md": "```lua\n  image_rows = 16,\n```\n"}), rule_options, "D2", True)
    expect("a page of docs/ names a command nobody creates", with_(CLEAN, **{**page, "docs/x.md": "`:JupynvimGhost`\n"}), rule_commands, "D3", True)
    expect("a page of docs/ with an em dash", with_(CLEAN, **{**page, "docs/x.md": "a \u2014 b\n"}), rule_text, "D6", True)
    expect("a dead backend method", with_(CLEAN, **{"core/src/rpc/mod.rs": '"kitty_transmit_only" => x,\n"kitty_dead" => y,\n'}), rule_rpc, "D7", True)
    expect("a call nobody answers", with_(CLEAN, **{"core/src/rpc/mod.rs": "\n"}), rule_rpc, "D7", True)
    d = tree(with_(CLEAN))
    if not [b for b in rule_claims(d) if b.startswith("D4")]:
        failures.append("self-test claims: rule_claims stayed quiet on a README with no claims")
    # the font fetch size: from the smallest pack to the largest, as the fetch notice writes each
    fonts = (
        '  { name = "A", size = 20960 },\n  { name = "B", size = 18772 },\n  { name = "C", size = 16437364 },\n'
        "local function human(bytes)\n"
        '  if bytes >= 1048576 then return ("%.0f MB"):format(bytes / 1048576) end\n'
        '  return ("%.0f KB"):format(bytes / 1024)\nend\n'
    )
    def font_tree(readme, lua=fonts):
        return {"README.md": readme, FONTS_LUA: lua}
    expect("the font range of the smallest and the largest pack", font_tree("one file of 18 KB to\n16 MB,\n"), font_size_claim, "D4", False)
    expect("the font range from a pack that is not the smallest", font_tree("one file of 20 KB to 16 MB,\n"), font_size_claim, "D4", True)
    expect("a smaller pack than the README's range", font_tree("one file of 18 KB to 16 MB,\n", fonts + "  { size = 9000 },\n"), font_size_claim, "D4", True)
    expect("a larger pack than the README's range", font_tree("one file of 18 KB to 16 MB,\n", fonts + "  { size = 30000000 },\n"), font_size_claim, "D4", True)
    expect("the notice writes a size another way", font_tree("one file of 18 KB to 16 MB,\n", fonts.replace("%.0f KB", "%.1f KB")), font_size_claim, "D4", True)
    expect("no font packs", font_tree("one file of 18 KB to 16 MB,\n", "local x = 1\n"), font_size_claim, "D4", True)

    # D8: quiet on the quotes the code makes, and each way a quote can differ from it fires
    qr = Q_CLEAN["README.md"]
    expect("quotes as the code makes them", Q_CLEAN, rule_quotes, "D8", False)
    expect("the line with image/ kept", with_(Q_CLEAN, **{"README.md": qr.replace(MISSING_JPEG, "[image/jpeg image: needs libjupynvim, see :checkhealth jupynvim]")}), rule_quotes, "D8", True)
    expect("the code keeps image/ and the README drops it", with_(Q_CLEAN, **{IMAGE_LUA: Q_CLEAN[IMAGE_LUA].replace(':gsub("^image/", "")', "")}), rule_quotes, "D8", True)
    expect("the line's words differ", with_(Q_CLEAN, **{"README.md": qr.replace("see :checkhealth jupynvim]`, and", "see :checkhealth]`, and")}), rule_quotes, "D8", True)
    expect("a type the pipeline does not know", with_(Q_CLEAN, **{"README.md": qr.replace("[jpeg image:", "[jpg image:")}), rule_quotes, "D8", True)
    expect("the line is not quoted", with_(Q_CLEAN, **{"README.md": re.sub(r"`\[[^`]*\]`", "it", qr)}), rule_quotes, "D8", True)
    expect("the names without hex", with_(Q_CLEAN, **{"README.md": qr.replace(" in hex", "")}), rule_quotes, "D8", True)
    expect("an object name differs", with_(Q_CLEAN, **{"README.md": qr.replace("`/jnv<pid>_<n>`", "`/jnv<pid>-<n>`")}), rule_quotes, "D8", True)
    expect("the code writes decimal", with_(Q_CLEAN, **{SHM_RS: Q_CLEAN[SHM_RS].replace(":x}", "}")}), rule_quotes, "D8", True)
    expect("a stdpath kind differs", with_(Q_CLEAN, **{"README.md": qr.replace('stdpath("state")', 'stdpath("cache")')}), rule_quotes, "D8", True)
    expect("a folder no Lua file builds", with_(Q_CLEAN, **{"README.md": qr.replace("jupynvim/release/<tag>/", "jupynvim/releases/<tag>/")}), rule_quotes, "D8", True)
    expect("a part the code fills in is not literal text", with_(Q_CLEAN, **{"README.md": qr.replace("jupynvim/release/<tag>/", "jupynvim/release/v1/")}), rule_quotes, "D8", True)
    expect("a variable no code reads", with_(Q_CLEAN, **{"README.md": qr.replace("FORCE_KITTY_IN_TMUX=1", "FORCE_KITTY=1")}), rule_quotes, "D8", True)
    expect("a variable in a block no code reads", with_(Q_CLEAN, **{"README.md": qr.replace("JUPYNVIM_NATIVE=off", "JUPYNVIM_NATIVE_OFF=1")}), rule_quotes, "D8", True)

    # D8 follows every ordinary way Lua builds a stdpath() path and every file of code that reads a variable:
    # each PATH_WAYS case quotes a path its code builds and must stay quiet, its twin quotes one the code does
    # not build and must fire
    for name, (quote, files, wrong) in PATH_WAYS.items():
        q = qr + f"It is kept in {quote}.\n"
        expect(name, with_(Q_CLEAN, **{"README.md": q}, **files), rule_quotes, "D8", False)
        expect(name + ", another path", with_(Q_CLEAN, **{"README.md": q.replace(quote, wrong)}, **files), rule_quotes, "D8", True)
    for name, files in VAR_WAYS.items():
        q = qr + "Set `JUPYNVIM_WEB_LOG=debug` for more.\n"
        expect(name, with_(Q_CLEAN, **{"README.md": q}, **files), rule_quotes, "D8", False)
    for name, files in VAR_NOT_READ.items():
        q = qr + "Set `JUPYNVIM_WEB_LOG=debug` for more.\n"
        expect(name, with_(Q_CLEAN, **{"README.md": q}, **files), rule_quotes, "D8", True)
    return failures


def main(argv):
    if len(argv) > 2 or (len(argv) == 2 and argv[1].startswith("-") and argv[1] != "--self-test"):
        print(__doc__)
        return 2
    failures = self_test()
    for f in failures:
        print(f)
    if failures:
        print(f"{len(failures)} IMAGE DOCS AUDIT SELF-TEST FAILURES")
        return 1
    if len(argv) == 2 and argv[1] == "--self-test":
        print("ALL IMAGE DOCS AUDIT CHECKS PASSED (self-test only)")
        return 0
    root = os.path.abspath(argv[1]) if len(argv) == 2 else os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
    bad = run(root)
    for b in bad:
        print(b)
    if bad:
        print(f"{len(bad)} IMAGE DOCS AUDIT VIOLATIONS")
        return 1
    print("ALL IMAGE DOCS AUDIT CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
