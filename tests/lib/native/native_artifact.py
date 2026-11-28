#!/usr/bin/env python3
"""Check a built libjupynvim file (what Neovim will load) or the web engine's
helper executable (jupynvim-web, --exe), before it ships.

    python3 -I tests/lib/native/native_artifact.py LIB (--target TRIPLE | --host)
                                            [--header H] [--max-glibc X.Y]
    python3 -I tests/lib/native/native_artifact.py EXE --exe (--target TRIPLE | --host)
                                            [--max-glibc X.Y] [--max-size MIB]
    python3 -I tests/lib/native/native_artifact.py --self-test

Checks, each printed as `ok ...` or `FAIL ...`:
  format        ELF64 little endian ET_DYN with e_machine 62 (x86_64) or 183
                (aarch64), or a 64-bit Mach-O dylib with cputype 0x01000007
                (x86_64) or 0x0100000c (arm64), matching the target
                (--target TRIPLE, a Rust triple such as
                x86_64-unknown-linux-gnu.2.17, or --host for this machine)
  exports       the library's defined jnv_ exports equal the jnv_ functions
                declared between the JNV-CDEF markers of the header (default
                core/native/include/jupynvim.h of this repo). ELF: .dynsym,
                defined GLOBAL FUNC symbols; Mach-O: the external defined
                symbols of the symbol table (what nm -gU lists), without the
                leading underscore
  dependencies  ELF DT_NEEDED and Mach-O load commands name only system
                libraries (the lists below)
  identity      ELF DT_SONAME libjupynvim.so; Mach-O install name
                @rpath/libjupynvim.dylib
  nodelete      ELF only: DT_FLAGS_1 has DF_1_NODELETE, so no dlclose can
                unmap code a worker thread may still run
  glibc         with --max-glibc X.Y (ELF only): the highest GLIBC_x.y
                version the library needs (.gnu.version_r) is at most X.Y
It also prints the file size (no budget: the library grows on purpose).

With --exe the file is the helper, an executable that links only what every
system has (its browser engines are loaded at run time, never linked, and
none is bundled):
  format        ELF ET_EXEC, or ET_DYN with a PT_INTERP program header (a
                PIE), or a Mach-O MH_EXECUTE, of the target's machine
  dependencies  ELF DT_NEEDED only the C library set below; Mach-O only
                /usr/lib/{libSystem.B,libobjc.A,libc++.1,libiconv.2}.dylib
                and the system frameworks AppKit, WebKit, Foundation,
                CoreGraphics, CoreFoundation, QuartzCore, CoreServices,
                Security and ApplicationServices
  info plist    Mach-O only: an __info_plist section in __TEXT holding a
                property list (what keeps the helper a background process)
  glibc         as above
  size          with --max-size MIB: the file is at most MIB MiB
There is no export, identity or nodelete check for an executable.

The last line is `ALL ARTIFACT CHECKS PASSED` (exit 0) or `<n> ARTIFACT
CHECKS FAILED` (exit 1); a usage error exits 2.

--self-test runs the checks that need no built file on synthetic input: the
nodelete check on raw .dynamic entries (DT_FLAGS_1 = 0x9 must pass, 0x1 must
fail), the target, version and header parsers, and the whole --exe check on
ELF and Mach-O files it builds (formats, dependencies, the info plist, the
glibc limit and the size limit, each passing and failing). It exits non-zero
when a verdict is wrong.

The file is read directly (no nm, otool or readelf), so any host can check
any target's file and no tool on PATH can change the answer. Stdlib only.
"""
import os
import platform
import re
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_HEADER = os.path.join(HERE, "..", "..", "..", "core", "native", "include", "jupynvim.h")

ELF_MACHINE = {"x86_64": 62, "aarch64": 183}
MACHO_CPU = {"x86_64": 0x01000007, "aarch64": 0x0100000C}
ELF_DEPS = {"libc.so.6", "libm.so.6", "libpthread.so.0", "libdl.so.2", "librt.so.1",
            "libgcc_s.so.1", "ld-linux-x86-64.so.2", "ld-linux-aarch64.so.1"}
# (the display scale of image.display asks the window server: ApplicationServices, and the
# CoreFoundation and CoreGraphics it stands on, system frameworks present on every macOS)
_FW = "/System/Library/Frameworks/%s.framework/Versions/A/%s"
MACHO_DEPS = {"/usr/lib/libSystem.B.dylib", "/usr/lib/libiconv.2.dylib",
              "/usr/lib/libresolv.9.dylib",
              _FW % ("ApplicationServices", "ApplicationServices"), _FW % ("CoreFoundation", "CoreFoundation"),
              _FW % ("CoreGraphics", "CoreGraphics")}
ELF_SONAME = "libjupynvim.so"
MACHO_ID = "@rpath/libjupynvim.dylib"
# The helper (--exe): the system libraries and frameworks it may link.
MACHO_EXE_DEPS = {"/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib", "/usr/lib/libc++.1.dylib",
                  "/usr/lib/libiconv.2.dylib"}
MACHO_EXE_FRAMEWORKS = re.compile(
    r"/System/Library/Frameworks/(AppKit|WebKit|Foundation|CoreGraphics|CoreFoundation|QuartzCore|CoreServices"
    r"|Security|ApplicationServices)\.framework/(?:Versions/[A-Z]/)?\1")
MIB = 1048576

# ELF constants
ET_EXEC, ET_DYN = 2, 3
PT_INTERP = 3
SHT_STRTAB = 3
SHT_DYNAMIC, SHT_DYNSYM, SHT_GNU_VERNEED = 6, 11, 0x6FFFFFFE
DT_NULL, DT_NEEDED, DT_SONAME, DT_FLAGS_1 = 0, 1, 14, 0x6FFFFFFB
DF_1_NODELETE = 0x8
STB_GLOBAL, STT_FUNC, SHN_UNDEF = 1, 2, 0

# Mach-O constants
MH_MAGIC_64, FAT_MAGIC, MH_EXECUTE, MH_DYLIB = 0xFEEDFACF, 0xCAFEBABE, 2, 6
LC_SYMTAB, LC_DYSYMTAB, LC_ID_DYLIB, LC_SEGMENT_64 = 0x2, 0xB, 0xD, 0x19
LC_DEP = {0xC: "LC_LOAD_DYLIB", 0x80000018: "LC_LOAD_WEAK_DYLIB",
          0x8000001F: "LC_REEXPORT_DYLIB", 0x20: "LC_LAZY_LOAD_DYLIB",
          0x80000023: "LC_LOAD_UPWARD_DYLIB"}
N_STAB, N_TYPE, N_EXT, N_UNDF = 0xE0, 0x0E, 0x01, 0x0


class Report:
    """Each verdict as an `ok ...` or `FAIL ...` line: printed, or, with
    quiet (a list), kept there (the self-test's own checks)."""

    def __init__(self, quiet=None):
        self.failed = 0
        self.quiet = quiet

    def check(self, ok, what):
        line = ("ok " if ok else "FAIL ") + what
        if self.quiet is None:
            print(line)
        else:
            self.quiet.append(line)
        if not ok:
            self.failed += 1
        return ok


# ── pure helpers (the self-test covers these) ──────────────────────────────

def parse_target(triple):
    """(os, arch) of a Rust target triple: os is 'linux' or 'macos', arch
    'x86_64' or 'aarch64'. A cargo-zigbuild glibc suffix (.2.17) is ignored.
    Anything else raises ValueError."""
    t = re.sub(r"\.\d+(\.\d+)*$", "", triple)
    arch = t.split("-", 1)[0]
    arch = {"arm64": "aarch64"}.get(arch, arch)
    if arch not in ELF_MACHINE:
        raise ValueError("no library is built for the architecture of " + triple)
    if t.endswith("-apple-darwin"):
        return "macos", arch
    if "-linux-gnu" in t:
        return "linux", arch
    raise ValueError("no library is built for " + triple + " (only glibc Linux and macOS)")


def host_target():
    system = platform.system()
    machine = platform.machine().lower()
    arch = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64", "amd64": "x86_64"}.get(machine)
    osname = {"Darwin": "macos", "Linux": "linux"}.get(system)
    if not arch or not osname:
        raise ValueError("this host (%s %s) has no library target" % (system, machine))
    return osname, arch


def header_functions(text):
    """The jnv_ function names declared between the CDEF markers."""
    m = re.search(r"/\* JNV-CDEF-BEGIN \*/(.*?)/\* JNV-CDEF-END \*/", text, re.S)
    if not m:
        raise ValueError("no JNV-CDEF-BEGIN ... JNV-CDEF-END block")
    return set(re.findall(r"\b(jnv_\w+)\s*\(", m.group(1)))


def nodelete_verdict(dynamic):
    """The nodelete check over the raw bytes of an ELF64 LE .dynamic section:
    (ok, detail). Entries are (d_tag int64, d_val uint64) up to DT_NULL."""
    flags = None
    for off in range(0, len(dynamic) - 15, 16):
        tag, val = struct.unpack_from("<qQ", dynamic, off)
        if tag == DT_NULL:
            break
        if tag == DT_FLAGS_1:
            flags = val
    if flags is None:
        return False, "no DT_FLAGS_1 entry, so DF_1_NODELETE is not set"
    if flags & DF_1_NODELETE:
        return True, "DT_FLAGS_1 0x%x has DF_1_NODELETE" % flags
    return False, "DT_FLAGS_1 0x%x lacks DF_1_NODELETE (0x8)" % flags


def glibc_max(names):
    """The highest GLIBC_x.y[.z] among version names as a tuple (or None),
    and the GLIBC_ names that carry no number."""
    best, odd = None, []
    for n in names:
        if not n.startswith("GLIBC_"):
            continue
        m = re.fullmatch(r"GLIBC_(\d+(?:\.\d+)*)", n)
        if not m:
            odd.append(n)
            continue
        v = tuple(int(x) for x in m.group(1).split("."))
        if best is None or v > best:
            best = v
    return best, odd


def cstr(data, off):
    end = data.find(b"\0", off)
    if end < 0:
        raise ValueError("unterminated string at %d" % off)
    return data[off:end].decode("utf-8", "replace")


def verneed_names(data, off, count, strtab_off):
    """Version names of the Vernaux records of a .gnu.version_r section."""
    names = []
    for _ in range(count):
        _ver, cnt, _file, aux, nxt = struct.unpack_from("<HHIII", data, off)
        a = off + aux
        for _ in range(cnt):
            _hash, _flags, _other, name, anext = struct.unpack_from("<IHHII", data, a)
            names.append(cstr(data, strtab_off + name))
            if not anext:
                break
            a += anext
        if not nxt:
            break
        off += nxt
    return names


def vstr(v):
    return ".".join(str(x) for x in v)


# ── ELF ────────────────────────────────────────────────────────────────────

def elf_sections(data):
    (_ident, e_type, e_machine, _ver, _entry, _phoff, e_shoff, _flags, _ehsize, _phentsize,
     _phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from("<16sHHIQQQIHHHHHH", data, 0)
    secs = []
    if e_shoff:
        first = struct.unpack_from("<IIQQQQIIQQ", data, e_shoff)
        n = e_shnum or first[5]  # extended numbering keeps the count in section 0
        for i in range(n):
            secs.append(struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize))
    return e_type, e_machine, secs


def elf_has_interp(data):
    """Whether the program headers hold a PT_INTERP (a dynamic executable's
    loader; a shared library has none)."""
    e_phoff, = struct.unpack_from("<Q", data, 32)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    for i in range(e_phnum):
        p_type, = struct.unpack_from("<I", data, e_phoff + i * e_phentsize)
        if p_type == PT_INTERP:
            return True
    return False


def check_elf(data, rep, osname, arch, want_funcs, max_glibc, exe=False):
    if data[4] != 2 or data[5] != 1:
        rep.check(False, "format: ELF but not 64-bit little endian (class %d, data %d)" % (data[4], data[5]))
        return
    e_type, e_machine, secs = elf_sections(data)
    rev = {v: k for k, v in ELF_MACHINE.items()}
    if exe:
        interp = e_type == ET_DYN and elf_has_interp(data)
        kind = {ET_EXEC: "ET_EXEC"}.get(e_type) or ("ET_DYN with PT_INTERP (PIE)" if interp else
                                                   "ET_DYN without PT_INTERP (a shared object)" if e_type == ET_DYN
                                                   else "e_type %d" % e_type)
        rep.check((e_type == ET_EXEC or interp) and osname == "linux" and e_machine == ELF_MACHINE[arch],
                  "format: ELF64 LE %s, machine %d (%s); the target wants a %s %s executable" % (
                      kind, e_machine, rev.get(e_machine, "unknown"), osname, arch))
    else:
        rep.check(e_type == ET_DYN and osname == "linux" and e_machine == ELF_MACHINE[arch],
                  "format: ELF64 LE %s, machine %d (%s); the target wants a %s %s shared object" % (
                      "ET_DYN" if e_type == ET_DYN else "e_type %d (not ET_DYN)" % e_type,
                      e_machine, rev.get(e_machine, "unknown"), osname, arch))

    def find(kind):
        return [s for s in secs if s[1] == kind]

    # exports
    dynsym = find(SHT_DYNSYM)
    if exe:
        pass
    elif not dynsym:
        rep.check(False, "exports: no .dynsym section")
    else:
        s = dynsym[0]
        stroff = secs[s[6]][4]
        got = set()
        for off in range(s[4], s[4] + s[5], 24):
            st_name, st_info, _other, st_shndx, _value, _size = struct.unpack_from("<IBBHQQ", data, off)
            if st_shndx == SHN_UNDEF or st_info >> 4 != STB_GLOBAL or st_info & 0xF != STT_FUNC:
                continue
            name = cstr(data, stroff + st_name)
            if name.startswith("jnv_"):
                got.add(name)
        exports_verdict(rep, got, want_funcs)

    # the dynamic section: dependencies, soname, flags
    dyn = find(SHT_DYNAMIC)
    if not dyn:
        rep.check(False, "dependencies: no .dynamic section")
        if not exe:
            rep.check(False, "identity: no .dynamic section")
            rep.check(False, "nodelete: no .dynamic section")
    else:
        d = dyn[0]
        raw = data[d[4]:d[4] + d[5]]
        stroff = secs[d[6]][4]
        needed, soname = [], None
        for off in range(0, len(raw) - 15, 16):
            tag, val = struct.unpack_from("<qQ", raw, off)
            if tag == DT_NULL:
                break
            if tag == DT_NEEDED:
                needed.append(cstr(data, stroff + val))
            elif tag == DT_SONAME:
                soname = cstr(data, stroff + val)
        extra = [n for n in needed if n not in ELF_DEPS]
        rep.check(not extra, "dependencies: DT_NEEDED %s%s" % (
            ", ".join(needed) or "(none)", "; not allowed: " + ", ".join(extra) if extra else ""))
        if not exe:
            rep.check(soname == ELF_SONAME, "identity: DT_SONAME %s (want %s)" % (soname, ELF_SONAME))
            ok, detail = nodelete_verdict(raw)
            rep.check(ok, "nodelete: " + detail)

    if max_glibc is not None:
        vr = find(SHT_GNU_VERNEED)
        names = []
        if vr:
            s = vr[0]
            names = verneed_names(data, s[4], s[7], secs[s[6]][4])
        best, odd = glibc_max(names)
        ok = (best is None or best <= max_glibc) and not odd
        rep.check(ok, "glibc: highest version needed %s, at most %s allowed%s" % (
            "GLIBC_" + vstr(best) if best else "(none)", vstr(max_glibc),
            "; unversioned: " + ", ".join(odd) if odd else ""))


# ── Mach-O ─────────────────────────────────────────────────────────────────

def check_macho(data, rep, osname, arch, want_funcs, max_glibc, exe=False):
    _magic, cputype, _sub, filetype, ncmds, _sizeofcmds, _flags, _res = struct.unpack_from("<IiiIIIII", data, 0)
    cputype &= 0xFFFFFFFF
    rev = {v: k for k, v in MACHO_CPU.items()}
    want_type, want_name = (MH_EXECUTE, "executable") if exe else (MH_DYLIB, "dylib")
    rep.check(filetype == want_type and osname == "macos" and cputype == MACHO_CPU[arch],
              "format: Mach-O 64 %s, cputype 0x%08x (%s); the target wants a %s %s %s" % (
                  want_name if filetype == want_type else "filetype %d (not %s)" % (
                      filetype, "an executable" if exe else "a dylib"),
                  cputype, rev.get(cputype, "unknown"), osname, arch, want_name))
    off = 32
    ident, deps, symtab, dysymtab, plist = None, [], None, None, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        if cmd == LC_ID_DYLIB or cmd in LC_DEP:
            name = cstr(data, off + struct.unpack_from("<I", data, off + 8)[0])
            if cmd == LC_ID_DYLIB:
                ident = name
            else:
                deps.append(name)
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", data, off + 8)
        elif cmd == LC_DYSYMTAB:
            dysymtab = struct.unpack_from("<IIIIII", data, off + 8)
        elif cmd == LC_SEGMENT_64:
            nsects, = struct.unpack_from("<I", data, off + 64)
            for i in range(nsects):
                so = off + 72 + 80 * i
                sect = data[so:so + 16].rstrip(b"\0")
                seg = data[so + 16:so + 32].rstrip(b"\0")
                _addr, ssize, soff = struct.unpack_from("<QQI", data, so + 32)
                if sect == b"__info_plist" and seg == b"__TEXT":
                    plist = data[soff:soff + ssize]
        if size < 8:
            raise ValueError("load command of size %d" % size)
        off += size

    if exe:
        extra = [d for d in deps if d not in MACHO_EXE_DEPS and not MACHO_EXE_FRAMEWORKS.fullmatch(d)]
        rep.check(not extra, "dependencies: %s%s" % (", ".join(deps) or "(none)",
                                                     "; not allowed: " + ", ".join(extra) if extra else ""))
        rep.check(bool(plist) and b"<plist" in plist,
                  "info plist: " + ("__TEXT,__info_plist of %d bytes" % len(plist) if plist else
                                    "no __TEXT,__info_plist section") +
                  ("" if not plist or b"<plist" in plist else ", not a property list"))
        if max_glibc is not None:
            rep.check(False, "glibc: --max-glibc is for ELF (glibc) files, not Mach-O")
        return

    if symtab is None:
        rep.check(False, "exports: no LC_SYMTAB")
    else:
        symoff, nsyms, stroff, _strsize = symtab
        first, count = 0, nsyms
        if dysymtab is not None:
            first, count = dysymtab[2], dysymtab[3]  # iextdefsym, nextdefsym
        got = set()
        for i in range(first, first + count):
            n_strx, n_type, _sect, _desc, _value = struct.unpack_from("<IBBHQ", data, symoff + 16 * i)
            if n_type & N_STAB or not n_type & N_EXT or n_type & N_TYPE == N_UNDF:
                continue
            name = cstr(data, stroff + n_strx)
            if name.startswith("_jnv_"):
                got.add(name[1:])
        exports_verdict(rep, got, want_funcs)

    extra = [d for d in deps if d not in MACHO_DEPS]
    rep.check(not extra, "dependencies: %s%s" % (", ".join(deps) or "(none)",
                                                 "; not allowed: " + ", ".join(extra) if extra else ""))
    rep.check(ident == MACHO_ID, "identity: install name %s (want %s)" % (ident, MACHO_ID))
    if max_glibc is not None:
        rep.check(False, "glibc: --max-glibc is for ELF (glibc) files, not Mach-O")


def exports_verdict(rep, got, want):
    missing, extra = sorted(want - got), sorted(got - want)
    detail = "%d jnv_ exports, %d jnv_ functions in the header" % (len(got), len(want))
    if missing:
        detail += "; missing: " + ", ".join(missing)
    if extra:
        detail += "; not in the header: " + ", ".join(extra)
    rep.check(not missing and not extra and bool(want), "exports: " + detail)


# ── main ───────────────────────────────────────────────────────────────────

def check_file(path, target, header, max_glibc, exe=False, max_mib=None):
    rep = Report()
    print("native artifact: %s (target %s %s%s)" % (path, target[0], target[1], ", an executable" if exe else ""))
    want = set()
    if not exe:
        try:
            with open(header, "r", encoding="utf-8") as f:
                want = header_functions(f.read())
        except (OSError, ValueError) as e:
            rep.check(False, "header %s: %s" % (header, e))
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError as e:
        rep.check(False, "read %s: %s" % (path, e))
        return finish(rep)
    print("size %d bytes (%.1f KiB)" % (len(data), len(data) / 1024.0))
    check_data(data, rep, target, want, max_glibc, exe, max_mib)
    return finish(rep)


def check_data(data, rep, target, want, max_glibc, exe=False, max_mib=None):
    """Every check of one file's bytes into rep."""
    try:
        if data[:4] == b"\x7fELF":
            check_elf(data, rep, target[0], target[1], want, max_glibc, exe)
        elif len(data) >= 32 and struct.unpack_from("<I", data, 0)[0] == MH_MAGIC_64:
            check_macho(data, rep, target[0], target[1], want, max_glibc, exe)
        elif len(data) >= 4 and struct.unpack_from(">I", data, 0)[0] == FAT_MAGIC:
            rep.check(False, "format: a universal (fat) Mach-O; each target ships its own file")
        else:
            rep.check(False, "format: neither ELF nor 64-bit little-endian Mach-O (starts %r)" % data[:8])
    except (struct.error, ValueError, IndexError, UnicodeDecodeError) as e:
        rep.check(False, "the file is truncated or malformed: %s" % e)
    if max_mib is not None:
        rep.check(len(data) <= max_mib * MIB, "size: %d bytes (%.2f MiB), at most %g MiB allowed" % (
            len(data), len(data) / float(MIB), max_mib))


# ── synthetic files (the self-test) ────────────────────────────────────────

def synth_elf(e_type, machine, interp, needed, glibc=None):
    """A small ELF64 LE file: a PT_INTERP program header when interp, a
    .dynstr, a .dynamic naming `needed` and, with glibc (version names),
    a .gnu.version_r needing them from libc.so.6."""
    strtab = b"\0"
    names = {}

    def name(n):
        nonlocal strtab
        if n not in names:
            names[n] = len(strtab)
            strtab += n.encode() + b"\0"
        return names[n]

    dyn = b"".join(struct.pack("<qQ", DT_NEEDED, name(n)) for n in needed) + struct.pack("<qQ", DT_NULL, 0)
    verneed = b""
    if glibc:
        verneed = struct.pack("<HHIII", 1, len(glibc), name("libc.so.6"), 16, 0)
        for i, g in enumerate(glibc):
            verneed += struct.pack("<IHHII", 0, 0, 2 + i, name(g), 16 if i + 1 < len(glibc) else 0)
    interp_s = b"/lib/ld-linux-aarch64.so.1\0"
    phnum = 1 if interp else 0
    off = 64 + 56 * phnum
    interp_off = off
    off += len(interp_s) if interp else 0
    str_off = off
    off += len(strtab)
    dyn_off = off
    off += len(dyn)
    vr_off = off
    off += len(verneed)
    sections = [(0, 0, 0, 0, 0, 0), (SHT_STRTAB, str_off, len(strtab), 0, 0, 0),
                (SHT_DYNAMIC, dyn_off, len(dyn), 1, 0, 16)]
    if verneed:
        sections.append((SHT_GNU_VERNEED, vr_off, len(verneed), 1, 1, 0))
    shoff = off
    head = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01" + b"\0" * 9, e_type, machine, 1, 0,
                       64 if interp else 0, shoff, 0, 64, 56, phnum, 64, len(sections), 0)
    body = head
    if interp:
        body += struct.pack("<IIQQQQQQ", PT_INTERP, 4, interp_off, 0, 0, len(interp_s), len(interp_s), 1)
        body += interp_s
    body += strtab + dyn + verneed
    for typ, o, size, link, info, ent in sections:
        body += struct.pack("<IIQQQQIIQQ", 0, typ, 0, 0, o, size, link, info, 1, ent)
    return body


def synth_macho(filetype, cpu, deps, plist=True):
    """A small 64-bit Mach-O: an LC_LOAD_DYLIB per dep and, with plist, a
    __TEXT segment holding an __info_plist section."""
    text = b'<?xml version="1.0"?><plist version="1.0"><dict></dict></plist>'
    cmds = []
    for d in deps:
        raw = d.encode() + b"\0"
        size = (24 + len(raw) + 7) // 8 * 8
        cmds.append(struct.pack("<IIIIII", 0xC, size, 24, 0, 0, 0) + raw + b"\0" * (size - 24 - len(raw)))
    seg_at = None
    if plist:
        seg_at = len(cmds)
        cmds.append(None)  # placed below, once the plist's offset is known
    sizeofcmds = sum(len(c) for c in cmds if c is not None) + (72 + 80 if plist else 0)
    plist_off = 32 + sizeofcmds
    if plist:
        seg = struct.pack("<II16sQQQQiiII", LC_SEGMENT_64, 72 + 80, b"__TEXT", 0, 0, 0, 0, 5, 5, 1, 0)
        sect = struct.pack("<16s16sQQIIIIIIII", b"__info_plist", b"__TEXT", 0, len(text), plist_off, 0, 0, 0, 0, 0,
                           0, 0)
        cmds[seg_at] = seg + sect
    head = struct.pack("<IiiIIIII", MH_MAGIC_64, cpu, 0, filetype, len(cmds), sizeofcmds, 0, 0)
    return head + b"".join(cmds) + (text if plist else b"")


def finish(rep):
    if rep.failed:
        print("%d ARTIFACT CHECKS FAILED" % rep.failed)
        return 1
    print("ALL ARTIFACT CHECKS PASSED")
    return 0


def self_test():
    rep = Report()

    def dyn(*entries):
        return b"".join(struct.pack("<qQ", t, v) for t, v in entries) + struct.pack("<qQ", DT_NULL, 0)

    cases = [
        ("DT_FLAGS_1 = 0x9 (NOW | NODELETE) passes", dyn((DT_SONAME, 1), (DT_FLAGS_1, 0x9)), True),
        ("DT_FLAGS_1 = 0x1 (NOW only) fails", dyn((DT_SONAME, 1), (DT_FLAGS_1, 0x1)), False),
        ("no DT_FLAGS_1 fails", dyn((DT_SONAME, 1)), False),
        ("a DT_FLAGS_1 after DT_NULL is not read", dyn((DT_SONAME, 1)) + struct.pack("<qQ", DT_FLAGS_1, 0x9),
         False),
    ]
    for name, raw, want in cases:
        got, detail = nodelete_verdict(raw)
        rep.check(got == want, "self-test nodelete: %s (verdict %s: %s)" % (name, "ok" if got else "FAIL", detail))

    targets = [("x86_64-unknown-linux-gnu.2.17", ("linux", "x86_64")),
               ("aarch64-unknown-linux-gnu", ("linux", "aarch64")),
               ("aarch64-apple-darwin", ("macos", "aarch64")),
               ("x86_64-apple-darwin", ("macos", "x86_64"))]
    for triple, want in targets:
        rep.check(parse_target(triple) == want, "self-test target: %s is %s %s" % (triple, want[0], want[1]))
    for bad in ("x86_64-unknown-linux-musl", "riscv64gc-unknown-linux-gnu", "x86_64-pc-windows-msvc"):
        try:
            parse_target(bad)
            rep.check(False, "self-test target: %s is refused" % bad)
        except ValueError:
            rep.check(True, "self-test target: %s is refused" % bad)

    best, odd = glibc_max(["GLIBC_2.2.5", "GLIBC_2.17", "GLIBC_2.9", "GCC_3.0"])
    rep.check(best == (2, 17) and not odd, "self-test glibc: 2.17 is above 2.9 and 2.2.5 (got %s)" % (best,))
    best, odd = glibc_max(["GLIBC_2.17", "GLIBC_PRIVATE"])
    rep.check(odd == ["GLIBC_PRIVATE"], "self-test glibc: GLIBC_PRIVATE is reported")

    # a .gnu.version_r with two files, read through its string table
    strtab = b"\0libc.so.6\0GLIBC_2.17\0GLIBC_2.2.5\0libdl.so.2\0GLIBC_2.3\0"
    s = lambda w: strtab.index(w.encode() + b"\0")
    vn1 = struct.pack("<HHIII", 1, 2, s("libc.so.6"), 16, 48)
    a11 = struct.pack("<IHHII", 0, 0, 3, s("GLIBC_2.17"), 16)
    a12 = struct.pack("<IHHII", 0, 0, 2, s("GLIBC_2.2.5"), 0)
    vn2 = struct.pack("<HHIII", 1, 1, s("libdl.so.2"), 16, 0)
    a21 = struct.pack("<IHHII", 0, 0, 4, s("GLIBC_2.3"), 0)
    blob = vn1 + a11 + a12 + vn2 + a21
    names = verneed_names(blob + strtab, 0, 2, len(blob))
    rep.check(names == ["GLIBC_2.17", "GLIBC_2.2.5", "GLIBC_2.3"],
              "self-test glibc: version needs are read from .gnu.version_r (%s)" % names)

    hdr = "x /* JNV-CDEF-BEGIN */ typedef struct jnv_buf { int a; } jnv_buf;\n" \
          "uint32_t jnv_abi_version(void);\nvoid jnv_buf_free(jnv_buf *buf);\n/* JNV-CDEF-END */ jnv_out(void);"
    rep.check(header_functions(hdr) == {"jnv_abi_version", "jnv_buf_free"},
              "self-test header: only the functions inside the CDEF markers")

    exe_self_test(rep)
    if rep.failed:
        print("%d SELF-TEST VERDICTS WRONG" % rep.failed)
        return 1
    print("ALL SELF-TESTS PASSED")
    return 0


def exe_self_test(rep):
    """The --exe mode's verdicts on synthetic input: whole ELF and Mach-O
    files built here, each checked the way a real one is."""
    def elf(e_type, interp, needed, machine=183, glibc=None):
        return synth_elf(e_type, machine, interp, needed, glibc)

    def macho(filetype, deps, plist=True, cpu=MACHO_CPU["aarch64"]):
        return synth_macho(filetype, cpu, deps, plist)

    def verdict(data, target, max_glibc=None, max_mib=8):
        out = []
        r = Report(quiet=out)
        check_data(data, r, target, set(), max_glibc, exe=True, max_mib=max_mib)
        return r.failed == 0, out

    linux, mac = ("linux", "aarch64"), ("macos", "aarch64")
    libc = ["libc.so.6", "libm.so.6", "libdl.so.2", "libpthread.so.0", "librt.so.1", "libgcc_s.so.1",
            "ld-linux-aarch64.so.1"]
    system = ["/usr/lib/libSystem.B.dylib", "/usr/lib/libobjc.A.dylib", "/usr/lib/libc++.1.dylib",
              "/usr/lib/libiconv.2.dylib"] + ["/System/Library/Frameworks/%s.framework/Versions/%s/%s" % (f, v, f)
                                             for f, v in (("AppKit", "C"), ("WebKit", "A"), ("Foundation", "C"),
                                                          ("CoreGraphics", "A"), ("CoreFoundation", "A"),
                                                          ("QuartzCore", "A"), ("CoreServices", "A"),
                                                          ("Security", "A"), ("ApplicationServices", "A"))]
    cases = [
        ("an ELF ET_EXEC with the libc set passes", elf(2, False, libc), linux, None, 8, True),
        ("a PIE (ET_DYN with an interpreter) passes", elf(3, True, libc), linux, None, 8, True),
        ("a shared library (ET_DYN, no interpreter) fails", elf(3, False, libc), linux, None, 8, "format:"),
        ("an ELF of another machine fails", elf(2, False, libc, machine=62), linux, None, 8, "format:"),
        ("an ELF needing libwebkit2gtk-4.1.so.0 fails", elf(3, True, libc + ["libwebkit2gtk-4.1.so.0"]), linux,
         None, 8, "dependencies:"),
        ("an ELF needing libgtk-3.so.0 fails", elf(3, True, ["libc.so.6", "libgtk-3.so.0"]), linux, None, 8, "dependencies:"),
        ("an ELF at GLIBC_2.17 passes --max-glibc 2.17", elf(3, True, ["libc.so.6"], glibc=["GLIBC_2.17", "GLIBC_2.3"]),
         linux, (2, 17), 8, True),
        ("an ELF at GLIBC_2.34 fails --max-glibc 2.17", elf(3, True, ["libc.so.6"], glibc=["GLIBC_2.34"]), linux,
         (2, 17), 8, "glibc:"),
        ("a Mach-O MH_EXECUTE with the system set and an __info_plist passes", macho(MH_EXECUTE, system), mac, None,
         8, True),
        ("a Mach-O dylib fails", macho(MH_DYLIB, system), mac, None, 8, "format:"),
        ("a Mach-O without __info_plist fails", macho(MH_EXECUTE, system, plist=False), mac, None, 8, "info plist:"),
        ("a Mach-O linking Homebrew's libwebkit fails",
         macho(MH_EXECUTE, system + ["/opt/homebrew/lib/libwebkit2gtk-4.1.dylib"]), mac, None, 8, "dependencies:"),
        ("a Mach-O linking the Metal framework fails",
         macho(MH_EXECUTE, system + ["/System/Library/Frameworks/Metal.framework/Versions/A/Metal"]), mac, None, 8,
         "dependencies:"),
        ("a Mach-O linking @rpath/Chromium Framework fails",
         macho(MH_EXECUTE, system + ["@rpath/Chromium Framework.framework/Chromium Framework"]), mac, None, 8,
         "dependencies:"),
        ("a Mach-O of another CPU fails", macho(MH_EXECUTE, system, cpu=MACHO_CPU["x86_64"]), mac, None, 8, "format:"),
        ("--max-glibc on a Mach-O fails", macho(MH_EXECUTE, system), mac, (2, 17), 8, "glibc:"),
    ]
    # want: True (every check passes), or the one check that fails
    def right(got, out, want):
        fails = [o for o in out if o.startswith("FAIL ")]
        if want is True:
            return got and not fails
        return not got and fails != [] and all(o.startswith("FAIL " + want) for o in fails)

    for name, data, target, mg, mib, want in cases:
        got, out = verdict(data, target, mg, mib)
        ok = right(got, out, want)
        rep.check(ok, "self-test exe: %s (verdict %s%s)" % (
            name, "ok" if got else "FAIL", "" if ok else ": " + "; ".join(out)))
    big = elf(2, False, libc)
    big += b"\0" * (8 * 1048576 - len(big))
    got, out = verdict(big, linux, None, 8)
    rep.check(right(got, out, True), "self-test exe: a file of exactly 8 MiB passes --max-size 8")
    got, out = verdict(big + b"\0", linux, None, 8)
    rep.check(right(got, out, "size:"), "self-test exe: 8 MiB and one byte fails --max-size 8")


USAGE = ("usage: native_artifact.py LIB (--target TRIPLE | --host) [--header H] [--max-glibc X.Y]\n"
         "       native_artifact.py EXE --exe (--target TRIPLE | --host) [--max-glibc X.Y] [--max-size MIB]\n"
         "       native_artifact.py --self-test")


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    path, target, header, max_glibc, exe, max_mib = None, None, DEFAULT_HEADER, None, False, None
    i = 0
    try:
        while i < len(argv):
            a = argv[i]
            if a == "--exe":
                exe = True
                i += 1
            elif a == "--max-size":
                if not re.fullmatch(r"\d+(\.\d+)?", argv[i + 1]):
                    raise ValueError("--max-size wants MiB as a number, got " + argv[i + 1])
                max_mib = float(argv[i + 1])
                i += 2
            elif a == "--target":
                target = parse_target(argv[i + 1])
                i += 2
            elif a == "--host":
                target = host_target()
                i += 1
            elif a == "--header":
                header = argv[i + 1]
                i += 2
            elif a == "--max-glibc":
                m = re.fullmatch(r"(\d+)\.(\d+)", argv[i + 1])
                if not m:
                    raise ValueError("--max-glibc wants X.Y, got " + argv[i + 1])
                max_glibc = (int(m.group(1)), int(m.group(2)))
                i += 2
            elif a.startswith("-") or path is not None:
                raise ValueError("unexpected argument " + a)
            else:
                path = a
                i += 1
    except IndexError:
        print(USAGE, file=sys.stderr)
        return 2
    except ValueError as e:
        print("native_artifact.py: %s\n%s" % (e, USAGE), file=sys.stderr)
        return 2
    if path is None or target is None:
        print(USAGE, file=sys.stderr)
        return 2
    return check_file(path, target, header, max_glibc, exe, max_mib)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
