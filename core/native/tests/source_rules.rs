//! Rules about the library's source that keep the C boundary honest:
//! nothing prints, every export runs inside the panic guard, and the
//! exports and constants match the header's declaration block, which is
//! also what `native.lua` hands to LuaJIT's `ffi.cdef`.

use std::fs;
use std::path::{Path, PathBuf};

use jupynvim::runtime::abi::C_CONSTANTS;

const BEGIN: &str = "/* JNV-CDEF-BEGIN */";
const END: &str = "/* JNV-CDEF-END */";

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

fn read(rel: &str) -> String {
    let p = root().join(rel);
    fs::read_to_string(&p).unwrap_or_else(|e| panic!("reading {}: {e}", p.display()))
}

/// The declarations between the two markers of the header.
fn cdef() -> String {
    let h = read("include/jupynvim.h");
    assert_eq!(h.matches(BEGIN).count(), 1, "exactly one {BEGIN}");
    assert_eq!(h.matches(END).count(), 1, "exactly one {END}");
    let a = h.find(BEGIN).unwrap() + BEGIN.len();
    let b = h.find(END).unwrap();
    assert!(a <= b, "{BEGIN} comes before {END}");
    h[a..b].to_string()
}

fn is_ident(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

/// Names `jnv_...` directly followed (after blanks) by `(`: the functions a
/// block of C declarations declares.
fn c_function_names(src: &str) -> Vec<String> {
    let mut names = Vec::new();
    let mut rest = src;
    while let Some(i) = rest.find("jnv_") {
        let before = rest[..i].chars().last();
        let tail = &rest[i..];
        let len = tail.find(|c: char| !is_ident(c)).unwrap_or(tail.len());
        let name = &tail[..len];
        let after = tail[len..].trim_start();
        if !before.is_some_and(is_ident) && after.starts_with('(') {
            names.push(name.to_string());
        }
        rest = &tail[len..];
    }
    names
}

/// An exported function of lib.rs: its name and its source from the
/// signature to the closing brace (rustfmt puts it alone at column 0).
struct Export {
    name: String,
    body: String,
    no_mangle: bool,
}

fn exports(src: &str) -> Vec<Export> {
    let lines: Vec<&str> = src.lines().collect();
    let mut out = Vec::new();
    for (i, line) in lines.iter().enumerate() {
        let sig = line
            .strip_prefix("pub extern \"C\" fn ")
            .or_else(|| line.strip_prefix("pub unsafe extern \"C\" fn "));
        let Some(sig) = sig else { continue };
        let name: String = sig.chars().take_while(|&c| is_ident(c)).collect();
        let end = (i..lines.len())
            .find(|&j| lines[j] == "}")
            .unwrap_or_else(|| panic!("no closing brace for {name}"));
        // The next export must not start before this one ends.
        let body = lines[i..=end].join("\n");
        let no_mangle = i > 0 && lines[i - 1].trim() == "#[no_mangle]";
        out.push(Export { name, body, no_mangle });
    }
    out
}

fn rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
    for e in fs::read_dir(dir).unwrap() {
        let p = e.unwrap().path();
        if p.is_dir() {
            rust_files(&p, out);
        } else if p.extension().is_some_and(|x| x == "rs") {
            out.push(p);
        }
    }
}

#[test]
fn nothing_in_the_library_prints() {
    let mut files = Vec::new();
    rust_files(&root().join("src"), &mut files);
    assert!(files.len() >= 6, "found {files:?}");
    let banned = [
        "print!(", "println!(", "eprint!(", "eprintln!(", "dbg!(",
        "io::stdout", "io::stderr", "stdout()", "stderr()",
    ];
    let mut hits = Vec::new();
    for f in &files {
        let text = fs::read_to_string(f).unwrap();
        for (n, line) in text.lines().enumerate() {
            for b in banned {
                if line.contains(b) {
                    hits.push(format!("{}:{}: {}", f.display(), n + 1, line.trim()));
                }
            }
        }
    }
    assert!(hits.is_empty(), "the library must never print:\n{}", hits.join("\n"));
}

#[test]
fn every_export_runs_inside_the_guard() {
    let src = read("src/lib.rs");
    let ex = exports(&src);
    assert_eq!(ex.len(), 27, "exports: {:?}", ex.iter().map(|e| &e.name).collect::<Vec<_>>());
    for e in &ex {
        assert!(e.no_mangle, "{} is not #[no_mangle]", e.name);
        assert!(e.body.contains("guard("), "{} does not run inside guard(", e.name);
        // One export per body: the next signature is outside this one.
        assert_eq!(e.body.matches("extern \"C\" fn ").count(), 1, "{} body runs into the next export", e.name);
    }
    assert_eq!(src.matches("#[no_mangle]").count(), ex.len(), "every #[no_mangle] is an export");
    assert_eq!(src.matches("extern \"C\" fn ").count(), ex.len(), "every extern fn is a recognized export");
}

#[test]
fn the_exports_are_the_header_functions() {
    let mut header = c_function_names(&cdef());
    header.sort();
    let mut lib: Vec<String> = exports(&read("src/lib.rs")).into_iter().map(|e| e.name).collect();
    lib.sort();
    assert_eq!(header.len(), 27, "{header:?}");
    assert_eq!(lib, header);
    // In header order.
    let in_order: Vec<String> = exports(&read("src/lib.rs")).into_iter().map(|e| e.name).collect();
    assert_eq!(in_order, c_function_names(&cdef()), "lib.rs exports in header order");
}

#[test]
fn the_fake_libraries_match_the_header() {
    let mut header = c_function_names(&cdef());
    header.sort();
    let mut fake: Vec<String> = exports(&read("examples/jnv_fake.rs")).into_iter().map(|e| e.name).collect();
    fake.sort();
    assert_eq!(fake, header, "jnv_fake exports every header function");
    let mut nosym: Vec<String> =
        exports(&read("examples/jnv_fake_nosym.rs")).into_iter().map(|e| e.name).collect();
    nosym.sort();
    assert_eq!(nosym, ["jnv_abi_version", "jnv_version"]);
    // Standalone: the fakes never link the real library.
    for f in ["examples/jnv_fake.rs", "examples/jnv_fake_nosym.rs"] {
        let s = read(f);
        assert!(!s.contains("jupynvim::") && !s.contains("use jupynvim"), "{f} uses the library");
    }
}

#[test]
fn the_cdef_block_holds_declarations_only() {
    let block = cdef();
    assert!(!block.contains('#'), "no preprocessor lines inside the markers");
    assert!(!block.contains("/*") && !block.contains("*/") && !block.contains("//"), "no comments inside the markers");
    assert!(block.contains("typedef struct jnv_ctx jnv_ctx;"));
}

/// The source of the function declared by the first line of `src` that
/// contains `decl`, up to the closing brace at that line's indentation.
fn fn_source(src: &str, decl: &str) -> String {
    let lines: Vec<&str> = src.lines().collect();
    let start = lines
        .iter()
        .position(|l| l.contains(decl))
        .unwrap_or_else(|| panic!("no line declares {decl}"));
    let indent = lines[start].len() - lines[start].trim_start().len();
    let close = format!("{}}}", " ".repeat(indent));
    let end = (start + 1..lines.len())
        .find(|&j| lines[j] == close)
        .unwrap_or_else(|| panic!("no closing brace for {decl}"));
    lines[start..=end].join("\n")
}

/// Where `needle` occurs in `hay`, which it must do exactly once.
fn once(hay: &str, needle: &str, what: &str) -> usize {
    let n = hay.matches(needle).count();
    assert_eq!(n, 1, "{what}: `{needle}` occurs {n} times, not once");
    hay.find(needle).unwrap()
}

/// A lost wake is a job that never runs, and the pool's lock-free submit
/// rests on one pair of sequentially consistent operations: a submit pushes
/// its job and only then reads `parked`; a worker raises `parked` and only
/// then looks at the inbox once more before it waits. Either the worker
/// sees the job or the submit sees the worker. The gate tests catch either
/// half reversed when the code still compiles the same way, but neither a
/// read moved in between nor an ordering relaxed to Release/Acquire shows
/// in a test: x86_64 makes every read-modify-write a full barrier, and the
/// gates serialize through their own flags. So the order and the strength
/// are checked here, in the text.
#[test]
fn the_pools_seqcst_pair_keeps_its_order_and_strength() {
    let src = read("src/runtime/pool.rs");

    let submit = fn_source(&src, "pub unsafe fn submit(");
    let push = once(&submit, "sh.inbox.compare_exchange_weak(head, node, Ordering::SeqCst", "submit's push");
    let parked = once(&submit, "sh.parked.load(Ordering::SeqCst)", "submit's read of parked");
    let waking = once(&submit, "sh.waking.load(Ordering::SeqCst)", "submit's read of waking");
    assert!(push < parked, "submit reads parked before its push");
    assert!(push < waking, "submit reads waking before its push");
    for (op, all) in [("parked.load(", "parked.load(Ordering::SeqCst)"), ("waking.load(", "waking.load(Ordering::SeqCst)")] {
        assert_eq!(submit.matches(op).count(), submit.matches(all).count(), "submit has a {op}) that is not SeqCst");
    }
    assert_eq!(submit.matches("compare_exchange").count(), 1, "submit pushes with one compare_exchange");

    let worker = fn_source(&src, "fn worker_loop(");
    let a = once(&worker, "q.idle += 1;", "worker_loop's count of idle workers");
    let b = a + once(&worker[a..], "sh.cv.wait(q)", "worker_loop's wait");
    let park = &worker[a..b];
    let raise = once(park, "sh.parked.fetch_add(1, Ordering::SeqCst)", "the worker's raise of parked");
    let look = once(park, "sh.inbox.load(Ordering::SeqCst)", "the worker's last look at the inbox");
    assert!(raise < look, "the worker looks at the inbox before it counts itself parked");
    assert_eq!(park.matches("parked.fetch_add(").count(), 1, "one raise of parked before the wait");
    assert_eq!(park.matches("inbox.load(").count(), 1, "one look at the inbox before the wait");

    let take = fn_source(&src, "fn take_inbox(");
    once(&take, "sh.inbox.swap(ptr::null_mut(), Ordering::SeqCst)", "take_inbox's swap");
    assert_eq!(take.matches(".swap(").count(), 1, "take_inbox empties the inbox with one swap");
}

#[test]
fn the_cdef_constants_equal_abi_c_constants() {
    let block = cdef();
    // Every `NAME = number` inside the block, in order.
    let mut found: Vec<(String, i64)> = Vec::new();
    let toks: Vec<&str> = block
        .split(|c: char| c.is_whitespace() || c == ',' || c == '{' || c == '}' || c == ';')
        .filter(|t| !t.is_empty())
        .collect();
    let mut i = 0;
    while i < toks.len() {
        if toks[i] == "=" && i > 0 && i + 1 < toks.len() {
            let name = toks[i - 1].to_string();
            let value: i64 = toks[i + 1].parse().unwrap_or_else(|_| panic!("{name} = {}", toks[i + 1]));
            found.push((name, value));
            i += 2;
        } else {
            assert!(!toks[i].contains('='), "write NAME = value with blanks around =: {}", toks[i]);
            i += 1;
        }
    }
    let expected: Vec<(String, i64)> = C_CONSTANTS.iter().map(|(n, v)| (n.to_string(), *v)).collect();
    assert_eq!(found, expected, "header constants vs abi::C_CONSTANTS");
}

/// `text` with every comment and every string, byte string, raw string
/// and character literal blanked out (newlines kept, one char for one
/// char), so braces, brackets and attributes can be found by plain search
/// and its lines line up with the source's.
fn code_only(text: &str) -> String {
    let c: Vec<char> = text.chars().collect();
    let blank = |ch: char| if ch == '\n' { '\n' } else { ' ' };
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    // The rest of a quoted literal up to `close`, escapes skipped.
    let quoted = |out: &mut String, i: &mut usize, close: char| {
        while *i < c.len() {
            if c[*i] == '\\' {
                out.push(' ');
                *i += 1;
                if *i < c.len() {
                    out.push(blank(c[*i]));
                    *i += 1;
                }
                continue;
            }
            if c[*i] == close {
                out.push(close);
                *i += 1;
                return;
            }
            out.push(blank(c[*i]));
            *i += 1;
        }
    };
    while i < c.len() {
        let ch = c[i];
        let after_ident = i > 0 && is_ident(c[i - 1]);
        if ch == '/' && c.get(i + 1) == Some(&'/') {
            while i < c.len() && c[i] != '\n' {
                out.push(' ');
                i += 1;
            }
        } else if ch == '/' && c.get(i + 1) == Some(&'*') {
            let mut depth = 0;
            while i < c.len() {
                if c[i] == '/' && c.get(i + 1) == Some(&'*') {
                    depth += 1;
                    out.push_str("  ");
                    i += 2;
                } else if c[i] == '*' && c.get(i + 1) == Some(&'/') {
                    depth -= 1;
                    out.push_str("  ");
                    i += 2;
                    if depth == 0 {
                        break;
                    }
                } else {
                    out.push(blank(c[i]));
                    i += 1;
                }
            }
        } else if !after_ident && (ch == 'r' || (ch == 'b' && c.get(i + 1) == Some(&'r'))) {
            let mut j = i + if ch == 'b' { 2 } else { 1 };
            let mut hashes = 0;
            while c.get(j) == Some(&'#') {
                hashes += 1;
                j += 1;
            }
            if c.get(j) != Some(&'"') {
                out.push(ch);
                i += 1;
                continue;
            }
            out.extend(&c[i..=j]);
            i = j + 1;
            while i < c.len() {
                if c[i] == '"' && (0..hashes).all(|h| c.get(i + 1 + h) == Some(&'#')) {
                    out.extend(&c[i..=i + hashes]);
                    i += 1 + hashes;
                    break;
                }
                out.push(blank(c[i]));
                i += 1;
            }
        } else if ch == '"' {
            out.push('"');
            i += 1;
            quoted(&mut out, &mut i, '"');
        } else if ch == '\'' && c.get(i + 1) == Some(&'\\') {
            out.push('\'');
            i += 1;
            quoted(&mut out, &mut i, '\'');
        } else if ch == '\'' && c.get(i + 2) == Some(&'\'') {
            out.push('\'');
            out.push(blank(c[i + 1]));
            out.push('\'');
            i += 3;
        } else {
            // Code, or the quote of a lifetime or a label.
            out.push(ch);
            i += 1;
        }
    }
    out
}

/// The index just past the bracket that closes the one at `open`.
fn closing(c: &[char], open: usize) -> usize {
    let (o, x) = (c[open], if c[open] == '[' { ']' } else { '}' });
    let mut depth = 0;
    for (i, &ch) in c.iter().enumerate().skip(open) {
        if ch == o {
            depth += 1;
        } else if ch == x {
            depth -= 1;
            if depth == 0 {
                return i + 1;
            }
        }
    }
    c.len()
}

/// Whether an attribute's content (between `#[` and `]`) marks test-only
/// code: `test` (or a `...::test`), or a `cfg` whose predicate names `test`
/// outside a `not(...)`.
fn marks_test(attr: &str) -> bool {
    let a: String = attr.chars().filter(|c| !c.is_whitespace()).collect();
    if a == "test" || a.ends_with("::test") {
        return true;
    }
    let Some(pred) = a.strip_prefix("cfg(") else { return false };
    let mut kept = String::new();
    let mut rest = pred;
    while let Some(at) = rest.find("not(") {
        let before_ident = rest[..at].chars().last().is_some_and(is_ident);
        kept.push_str(&rest[..at]);
        if before_ident {
            kept.push_str("not(");
            rest = &rest[at + 4..];
            continue;
        }
        let mut depth = 0;
        let mut end = rest.len();
        for (i, ch) in rest[at + 3..].char_indices() {
            match ch {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if depth == 0 {
                        end = at + 3 + i + 1;
                        break;
                    }
                }
                _ => {}
            }
        }
        rest = &rest[end..];
    }
    kept.push_str(rest);
    kept.match_indices("test")
        .any(|(i, _)| !kept[..i].chars().last().is_some_and(is_ident) && !kept[i + 4..].chars().next().is_some_and(is_ident))
}

/// One test-only part of a source file.
#[derive(Debug, PartialEq)]
struct TestPart {
    /// First and last line, from 1.
    lines: (usize, usize),
    /// The item is a module.
    module: bool,
    /// `mod name;`: the module's own file is test-only as a whole.
    file_module: Option<String>,
    /// An inner attribute (`#![cfg(test)]`): the whole file.
    whole: bool,
}

/// Every test-only part of `text`: each item under an attribute that
/// [`marks_test`], from the attribute to the item's end (its body's
/// closing brace, or its `;`), whatever its name or layout. Comments and
/// literals never count.
fn test_parts(text: &str) -> Vec<TestPart> {
    let code: Vec<char> = code_only(text).chars().collect();
    let line_of = |i: usize| code[..i.min(code.len())].iter().filter(|&&ch| ch == '\n').count() + 1;
    let mut parts = Vec::new();
    let mut i = 0;
    while i + 1 < code.len() {
        let inner = code[i] == '#' && code[i + 1] == '!' && code.get(i + 2) == Some(&'[');
        if !(code[i] == '#' && (code[i + 1] == '[' || inner)) {
            i += 1;
            continue;
        }
        let open = if inner { i + 2 } else { i + 1 };
        let close = closing(&code, open);
        let attr: String = code[open + 1..close.saturating_sub(1)].iter().collect();
        if !marks_test(&attr) {
            i = close;
            continue;
        }
        if inner {
            parts.push(TestPart { lines: (1, line_of(code.len())), module: false, file_module: None, whole: true });
            i = close;
            continue;
        }
        // The item: past blanks and further attributes, to its end.
        let mut j = close;
        loop {
            while j < code.len() && code[j].is_whitespace() {
                j += 1;
            }
            if code.get(j) == Some(&'#') && code.get(j + 1) == Some(&'[') {
                j = closing(&code, j + 1);
            } else {
                break;
            }
        }
        let item = j;
        let mut depth = 0i32;
        let mut end = code.len();
        while j < code.len() {
            match code[j] {
                '(' | '[' => depth += 1,
                ')' | ']' => depth -= 1,
                '{' if depth == 0 => {
                    end = closing(&code, j);
                    break;
                }
                ';' if depth == 0 => {
                    end = j + 1;
                    break;
                }
                _ => {}
            }
            j += 1;
        }
        let head: String = code[item..end].iter().collect();
        let words: Vec<&str> = head.split(|ch: char| !is_ident(ch)).filter(|w| !w.is_empty()).collect();
        let module = words
            .iter()
            .position(|&w| w == "mod")
            .filter(|&k| words[..k].iter().all(|&w| w == "pub" || w == "crate" || w == "super" || w == "in" || w == "self"));
        let file_module = match module {
            Some(k) if head.trim_end().ends_with(';') && !head.contains('{') => words.get(k + 1).map(|w| w.to_string()),
            _ => None,
        };
        parts.push(TestPart { lines: (line_of(i), line_of(end.saturating_sub(1))), module: module.is_some(), file_module, whole: false });
        // Nested test items lie inside this one: their lines are covered.
        i = end;
    }
    parts
}

/// The names of the `mod name;` declarations in `code` (see [`code_only`]).
fn file_modules(code: &str) -> Vec<String> {
    let c: Vec<char> = code.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i + 3 <= c.len() {
        let word = c[i..i + 3] == ['m', 'o', 'd'];
        let bounded = (i == 0 || !is_ident(c[i - 1])) && c.get(i + 3).is_some_and(|ch| ch.is_whitespace());
        if !(word && bounded) {
            i += 1;
            continue;
        }
        let mut j = i + 3;
        while j < c.len() && c[j].is_whitespace() {
            j += 1;
        }
        let name: String = c[j..].iter().take_while(|&&ch| is_ident(ch)).collect();
        j += name.chars().count();
        while j < c.len() && c[j].is_whitespace() {
            j += 1;
        }
        if !name.is_empty() && c.get(j) == Some(&';') {
            out.push(name);
        }
        i = j.max(i + 1);
    }
    out
}

/// The file of `mod name;` declared in `file`: the one its `#[path = "..."]`
/// names (taken from `file`'s directory, as rustc takes it), else `name.rs`
/// or `name/mod.rs` beside it.
fn module_file(file: &Path, name: &str) -> PathBuf {
    if let Some(p) = path_attribute(file, name) {
        assert!(p.exists(), "{}: mod {name}; has #[path] {}, which is missing", file.display(), p.display());
        return p;
    }
    let stem = file.file_stem().unwrap().to_string_lossy();
    let dir = if ["mod", "lib", "main"].contains(&stem.as_ref()) { file.parent().unwrap().to_path_buf() } else { file.with_extension("") };
    let a = dir.join(format!("{name}.rs"));
    let b = dir.join(name).join("mod.rs");
    if a.exists() {
        a
    } else {
        assert!(b.exists(), "{}: mod {name}; has no file ({} nor {})", file.display(), a.display(), b.display());
        b
    }
}

/// The `#[path = "..."]` of the declaration `mod name;` in `file`, from
/// `file`'s directory, when one of the attribute lines right above the
/// declaration has it (rustfmt puts each attribute on a line of its own).
fn path_attribute(file: &Path, name: &str) -> Option<PathBuf> {
    let text = fs::read_to_string(file).unwrap();
    let code = code_only(&text);
    let raw: Vec<&str> = text.lines().collect();
    let declares = |line: &str| {
        let words: Vec<&str> = line.split_whitespace().collect();
        let semi = format!("{name};");
        words.windows(2).enumerate().any(|(i, w)| {
            w[0] == "mod" && (w[1] == semi || (w[1] == name && words.get(i + 2) == Some(&";")))
        })
    };
    let decl = code.lines().position(declares)?;
    let mut k = decl;
    while k > 0 {
        k -= 1;
        let t = raw[k].trim();
        if !t.starts_with("#[") {
            break;
        }
        if let Some(rest) = t.strip_prefix("#[path") {
            let q = rest.trim_start().strip_prefix('=')?.trim_start().strip_prefix('"')?;
            return Some(file.parent().unwrap().join(&q[..q.find('"')?]));
        }
    }
    None
}

/// The test-only lines of `file` (all of them when `whole`), as (file,
/// line, code of the line), following test-only module files; counts the
/// test-only modules in `modules`.
fn test_lines(file: &Path, whole: bool, out: &mut Vec<(PathBuf, usize, String)>, modules: &mut usize) {
    let text = fs::read_to_string(file).unwrap();
    let code = code_only(&text);
    let lines: Vec<&str> = code.lines().collect();
    let mut ranges = Vec::new();
    let parts = if whole { Vec::new() } else { test_parts(&text) };
    let whole = whole || parts.iter().any(|p| p.whole);
    if whole {
        ranges.push((1, lines.len()));
        // Every module file a test-only file declares is test-only too.
        for m in file_modules(&code) {
            test_lines(&module_file(file, &m), true, out, modules);
        }
    }
    for p in &parts {
        if p.module {
            *modules += 1;
        }
        if let Some(m) = &p.file_module {
            test_lines(&module_file(file, m), true, out, modules);
        }
        ranges.push(p.lines);
    }
    for (a, b) in ranges {
        for n in a..=b.min(lines.len()) {
            out.push((file.to_path_buf(), n, lines[n - 1].to_string()));
        }
    }
}

/// The finder of test-only code sees every form a test module or test
/// item takes, and nothing in comments, literals or `cfg(not(test))`.
#[test]
fn test_parts_finds_every_test_item() {
    let text = r####"fn real() { spawn_a(); }
#[cfg(test)]
mod tests { fn a() { let s = "}"; let c = '}'; let r = r#"} {"#; } }
#[cfg(test)] mod other_name {
    fn b<'a>(x: &'a str) -> [u8; 2] { [0; 2] }
}
#[cfg(all(test, unix))]
#[allow(dead_code)]
pub(crate) mod helpers {
    // } a brace in a comment
    /* nested /* } */ comment */
}
#[cfg(not(test))]
mod not_tests { fn c() {} }
// #[cfg(test)] mod in_a_comment { }
const S: &str = "#[cfg(test)] mod in_a_string { }";
#[test]
fn loose_test() {
    let x = 1;
}
#[cfg(test)]
mod file_tests;
#[cfg(any(test, feature = "testing"))]
static X: [u8; 3] = [1, 2, 3];
fn after() {}
"####;
    let parts = test_parts(text);
    let want = vec![
        TestPart { lines: (2, 3), module: true, file_module: None, whole: false },
        TestPart { lines: (4, 6), module: true, file_module: None, whole: false },
        TestPart { lines: (7, 12), module: true, file_module: None, whole: false },
        TestPart { lines: (17, 20), module: false, file_module: None, whole: false },
        TestPart { lines: (21, 22), module: true, file_module: Some("file_tests".into()), whole: false },
        TestPart { lines: (23, 24), module: false, file_module: None, whole: false },
    ];
    assert_eq!(parts, want);
    assert_eq!(test_parts("#![cfg(test)]\nfn a() {}\n"), vec![TestPart { lines: (1, 3), module: false, file_module: None, whole: true }]);
    assert!(test_parts("#[cfg(feature = \"test\")]\nmod m {}\n#[cfg_attr(test, derive(Debug))]\nstruct S;\n").is_empty());
    let code = code_only("pub mod a;\nmod b { }\nmod  c ;\n// mod d;\nlet s = \"mod e;\";\nfn a_mod() {}\npub(crate) mod f;\n");
    assert_eq!(file_modules(&code), ["a", "c", "f"]);
}

/// No unit test of the web module starts a process: the web client's tests
/// that start one live in the web package's tests (`core/web/tests/client.rs`),
/// and its unit tests stand a socket pair in for a helper. Every test-only
/// item counts, whatever its name or layout ([`test_parts`]). The library's
/// other unit tests may start processes (the SVG isolate forks its jobs, the
/// font search asks fontconfig): the one test that a process started beside
/// it breaks runs in a binary of its own
/// ([`the_closed_peer_test_runs_in_a_binary_of_its_own`]).
#[test]
fn no_unit_test_of_the_web_module_starts_a_process() {
    let mut files = Vec::new();
    rust_files(&root().join("src"), &mut files);
    let banned = [
        "spawn::spawn", "spawn_helper(", "spawn_env(", "spawn_fds(", "spawn(&[", "posix_spawn",
        "Command::new", "fork(",
    ];
    let web = root().join("src").join("web");
    let mut modules = 0;
    let mut lines = Vec::new();
    for f in &files {
        test_lines(f, false, &mut lines, &mut modules);
    }
    let mut hits: Vec<String> = lines
        .iter()
        .filter(|(f, _, code)| f.starts_with(&web) && banned.iter().any(|b| code.contains(b)))
        .map(|(f, n, _)| {
            let line = fs::read_to_string(f).unwrap().lines().nth(n - 1).unwrap_or("").trim().to_string();
            format!("{}:{n}: {line}", f.display())
        })
        .collect();
    hits.sort();
    hits.dedup();
    assert!(modules >= 8, "found {modules} unit test modules");
    assert!(lines.iter().any(|(f, _, _)| f.starts_with(&web)), "the rule read the web module's tests");
    assert!(hits.is_empty(), "a unit test of the web module starts a process:\n{}", hits.join("\n"));
    // The spawning module has no unit tests of its own.
    assert!(!read("src/web/spawn.rs").contains("#[test]"), "web/spawn.rs's tests start processes");
}

/// The closed-peer test of the web protocol (a send to a socket whose peer
/// is gone fails EPIPE and raises no SIGPIPE) runs in `tests/web_epipe.rs`,
/// a binary with no other test. On macOS a process being started holds a
/// copy of each of its parent's descriptors until its exec (close-on-exec
/// ones too), so a peer that a test's fork or spawn copied stays open for a
/// moment and the send succeeds (4 runs of the library's unit tests in 100
/// failed so beside one spawning test); and that test puts SIGPIPE back to
/// its default action for the whole process while it runs, which ends the
/// binary if another test then writes to a closed pipe. So no unit test of
/// the library sets SIGPIPE's action or counts on a send to a closed peer
/// failing at once.
#[test]
fn the_closed_peer_test_runs_in_a_binary_of_its_own() {
    let own = read("tests/web_epipe.rs");
    assert_eq!(own.matches("#[test]").count(), 1, "tests/web_epipe.rs holds one test");
    assert!(own.contains("fn send_to_closed_peer_is_epipe_without_sigpipe()"), "tests/web_epipe.rs holds the closed-peer test");
    let mut files = Vec::new();
    rust_files(&root().join("src"), &mut files);
    let mut modules = 0;
    let mut lines = Vec::new();
    for f in &files {
        test_lines(f, false, &mut lines, &mut modules);
    }
    let banned = ["SIG_DFL", "libc::EPIPE", "send_to_closed_peer"];
    let mut hits: Vec<String> = lines
        .iter()
        .filter(|(_, _, code)| banned.iter().any(|b| code.contains(b)))
        .map(|(f, n, _)| {
            let line = fs::read_to_string(f).unwrap().lines().nth(n - 1).unwrap_or("").trim().to_string();
            format!("{}:{n}: {line}", f.display())
        })
        .collect();
    hits.sort();
    hits.dedup();
    assert!(modules >= 8, "found {modules} unit test modules");
    assert!(hits.is_empty(), "a unit test of the library sets SIGPIPE's action or counts on a closed peer's EPIPE:\n{}", hits.join("\n"));
}

/// The source of `text` with its `#[cfg(test)]` items taken out (a module, a function, a statement or
/// a declaration of a module kept in a file of its own) and its `//` comments blanked. The files that
/// hold only test code are named in `skip`.
fn without_tests(text: &str, dir: &Path, skip: &mut Vec<PathBuf>) -> String {
    let lines: Vec<&str> = text.lines().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < lines.len() {
        if lines[i].trim() != "#[cfg(test)]" {
            let line = lines[i];
            out.push_str(line.find("//").map_or(line, |at| &line[..at]));
            out.push('\n');
            i += 1;
            continue;
        }
        // the item the attribute is on: after any more attributes, up to a line that ends the
        // statement (`;`) or opens a block, which is then skipped to its closing brace
        let indent = lines[i].len() - lines[i].trim_start().len();
        i += 1;
        while i < lines.len() && lines[i].trim_start().starts_with("#[") {
            if let Some(path) = lines[i].trim().strip_prefix("#[path = \"").and_then(|r| r.strip_suffix("\"]")) {
                skip.push(dir.join(path));
            }
            i += 1;
        }
        let first = i;
        while i < lines.len() && !lines[i].trim_end().ends_with(';') && !lines[i].trim_end().ends_with('{') {
            i += 1;
        }
        if i >= lines.len() {
            break;
        }
        let head = lines[i].trim_end();
        if head.ends_with(';') {
            // `mod name;` is a file that is all test code
            let decl = lines[first].trim();
            if let Some(name) = decl.split("mod ").nth(1).and_then(|r| r.strip_suffix(';')) {
                skip.push(dir.join(format!("{name}.rs")));
                skip.push(dir.join(name).join("mod.rs"));
            }
            i += 1;
        } else {
            let close = format!("{}}}", " ".repeat(indent));
            i += 1;
            while i < lines.len() && !lines[i].starts_with(&close) {
                i += 1;
            }
            i += 1;
        }
    }
    out
}

/// A function's source taken out of `text`, to be left out of the search: the exceptions of a rule are
/// named, and each must still be there.
fn cut_function(text: &str, decl: &str) -> (String, bool) {
    let lines: Vec<&str> = text.lines().collect();
    let Some(start) = lines.iter().position(|l| l.trim_start().starts_with(decl)) else {
        return (text.to_string(), false);
    };
    let indent = lines[start].len() - lines[start].trim_start().len();
    let close = format!("{}}}", " ".repeat(indent));
    let end = (start + 1..lines.len()).find(|&j| lines[j] == close).unwrap_or_else(|| panic!("no closing brace for {decl}"));
    let kept: Vec<&str> = lines[..start].iter().chain(&lines[end + 1..]).copied().collect();
    (kept.join("\n"), true)
}

/// Where `word` is in `line` and the next character is not part of a name: `load_system_fonts` is
/// found, `load_system_fonts_with` is not.
fn names_item(line: &str, word: &str) -> bool {
    let mut from = 0;
    while let Some(at) = line[from..].find(word) {
        let end = from + at + word.len();
        let before = line[..from + at].chars().last();
        if !line[end..].chars().next().is_some_and(is_ident) && !before.is_some_and(is_ident) {
            return true;
        }
        from = end;
    }
    false
}

/// Library code that runs on a pool worker never reads the process environment: not `getenv` (std's
/// `env::var`, a dependency's, the C library's own), not a walk over `environ` (`env::vars_os`, a
/// `Command` that changes its child's environment and does not clear it). `setenv` is the editor's, on
/// its main thread, at any moment, and C does not allow a `getenv` to meet it: glibc's takes no lock and
/// `setenv` can move the array under it. So what a job needs of the environment is read on the thread
/// that submits it and handed over (`shm::JobTemp`, `fonts::FontEnv`), and the font libraries take the
/// variables from a lookup the caller gives (`load_system_fonts_with`, `merge_config_with`,
/// `calculate_path_with`). A run of the pool finds a read that happens (`worker_env`); this finds
/// one in code no run reaches.
#[test]
fn the_library_reads_the_environment_only_where_the_caller_runs() {
    let mut files = Vec::new();
    rust_files(&root().join("src"), &mut files);
    files.sort();
    let mut skip: Vec<PathBuf> = Vec::new();
    let mut texts: Vec<(PathBuf, String)> = Vec::new();
    for f in &files {
        let text = fs::read_to_string(f).unwrap();
        texts.push((f.clone(), without_tests(&text, f.parent().unwrap(), &mut skip)));
    }
    // the reads that are allowed, each in a function of its own that runs on the caller's thread (the web
    // client's copy of the environment for its helper is read by `jnv_web_config`, in `Config::parse`)
    let allowed: [(&str, &str); 4] = [
        ("image/shm.rs", "pub fn read() -> JobTemp"),
        ("image/shm.rs", "pub fn temp_dir() -> Option<String>"),
        ("image/fonts.rs", "pub fn read() -> FontEnv"),
        ("web/spawn.rs", "pub fn environment() -> Vec<CString>"),
    ];
    let banned = ["env::var", "env::vars", "env::temp_dir", "env::home_dir", "home_dir(", "getenv"];
    // a `Command` that changes its child's environment copies `environ` first (on the worker); one that
    // clears it first copies nothing, which the questions to fc-match do
    let changes_child = ["env_remove(", ".env(", ".envs("];
    // a thread made without a stack size makes std read RUST_MIN_STACK, so every thread the library starts
    // has one given (the pool's workers, the web client's writer and reader): a `Builder::new(` whose chain
    // sets `.stack_size(` before its `.spawn(`
    let threads = ["thread::spawn(", "thread::scope(", "Builder::new("];
    let sized = |body: &str, n: usize| -> bool {
        let rest = body.lines().skip(n).collect::<Vec<_>>().join("\n");
        let Some(at) = rest.find("Builder::new(") else { return false };
        let chain = &rest[at..];
        let chain = &chain[..chain.find(".spawn(").unwrap_or(chain.len())];
        chain.contains(".stack_size(")
    };
    let bare = ["load_system_fonts", "merge_config", "calculate_path"];
    let mut hits = Vec::new();
    let mut missing = Vec::new();
    for (f, text) in &texts {
        if skip.iter().any(|s| s == f) {
            continue;
        }
        let rel = f.strip_prefix(root().join("src")).unwrap().to_string_lossy().replace('\\', "/");
        let mut body = text.clone();
        for (file, decl) in allowed.iter().filter(|(file, _)| *file == rel) {
            let (rest, found) = cut_function(&body, decl);
            if !found {
                missing.push(format!("{file}: {decl}"));
            }
            body = rest;
        }
        for (n, line) in body.lines().enumerate() {
            for b in banned {
                if line.contains(b) {
                    hits.push(format!("src/{rel}:{}: {} (reads the environment: {b})", n + 1, line.trim()));
                }
            }
            for b in threads {
                if line.contains(b) && !(b == "Builder::new(" && sized(&body, n)) {
                    hits.push(format!("src/{rel}:{}: {} (a thread made with no stack size reads RUST_MIN_STACK: {b})", n + 1, line.trim()));
                }
            }
            let cleared = rel == "image/fonts.rs" && body.contains(".env_clear()");
            for b in changes_child {
                if line.contains(b) && !cleared {
                    hits.push(format!("src/{rel}:{}: {} (a command that changes the environment it copies: {b})", n + 1, line.trim()));
                }
            }
            for b in bare {
                if names_item(line, b) {
                    hits.push(format!("src/{rel}:{}: {} (the form of {b} that reads the process environment)", n + 1, line.trim()));
                }
            }
        }
    }
    // the two font libraries, which are copies with their reads routed through the lookup the caller gives
    // (vendor/README.md): the only reads left are the old entry points, which read the process's own
    let reads_in = |dir: &str| -> Vec<String> {
        let mut files = Vec::new();
        rust_files(&root().join(dir), &mut files);
        files.sort();
        let mut found = Vec::new();
        for f in files {
            for (n, line) in without_tests(&fs::read_to_string(&f).unwrap(), f.parent().unwrap(), &mut Vec::new()).lines().enumerate() {
                if line.contains("env::") {
                    found.push(format!("{}:{}: {}", f.strip_prefix(root()).unwrap().display(), n + 1, line.trim()));
                }
            }
        }
        found
    };
    let fontdb = reads_in("vendor/fontdb/src");
    assert_eq!(fontdb.len(), 1, "fontdb reads the environment only in load_system_fonts: {fontdb:?}");
    assert!(fontdb[0].contains("load_system_fonts_with(&|name| std::env::var(name).ok())"), "{fontdb:?}");
    let parser = reads_in("vendor/fontconfig-parser/src");
    assert_eq!(parser.len(), 2, "fontconfig-parser reads the environment only in calculate_path and merge_config: {parser:?}");
    assert!(parser.iter().all(|l| l.contains("std::env::var(name).ok()")), "{parser:?}");
    assert!(hits.is_empty(), "the library reads the environment where a worker can run:\n{}", hits.join("\n"));
    assert!(missing.is_empty(), "a function this rule allows to read the environment is gone, so the rule is stale:\n{}", missing.join("\n"));
    assert!(files.len() >= 20 && texts.iter().any(|(f, t)| f.ends_with("image/fonts.rs") && t.contains("FontEnv")), "the rule read the library's sources");
}

/// What a job needs of the environment is read by the thread that submits it, before the job can be
/// seen by a worker: a worker that took the job first would find nothing handed over (the temp folder
/// it writes to, the variables the font search takes, which are found once for the process), and a
/// worker never reads the environment itself. So `Pool::submit` reads both before its push, and the
/// font search only for the kinds that start it.
#[test]
fn a_submit_reads_what_its_job_needs_before_the_job_is_queued() {
    let src = read("src/runtime/pool.rs");
    let submit = fn_source(&src, "pub unsafe fn submit(");
    let push = once(&submit, "sh.inbox.compare_exchange_weak(head, node, Ordering::SeqCst", "submit's push");
    let temp = once(&submit, "shm::JobTemp::read()", "submit's read of the temp folder");
    let gate = once(&submit, "if jobs::reads_fonts(kind) {", "submit's test for the kinds that start the font search");
    let fonts = once(&submit, "fonts::note_env()", "submit's read of the environment of the font search");
    assert!(temp < push, "the temp folder is read after the job is queued");
    assert!(gate < fonts && fonts < push, "the environment of the font search is read after the job is queued");
    assert!(submit[gate..fonts].matches('\n').count() <= 1, "only the kinds that start the search read it: the call follows its test directly");
    // a worker takes the temp folder it was handed, and never the process's
    let worker = fn_source(&src, "fn worker_loop(");
    once(&worker, "shm::enter_job(std::mem::replace(&mut job.temp, shm::JobTemp::Unread))", "the worker's entry into the job it takes");
}
