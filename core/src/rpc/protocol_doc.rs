//! `docs/PROTOCOL.md` and the checks that keep it true.
//!
//! The doc is generated from the tables in `rpc/mod.rs` (`table`), and these
//! tests read the backend's own source at test time (from CARGO_MANIFEST_DIR,
//! with a small Rust tokenizer that drops every `#[cfg(test)]` item) to prove
//! the tables say everything the code does, both ways:
//!
//! - (a) the methods the dispatcher routes and the reader handles are the
//!   documented methods;
//! - (b) the params a handler reads (`p.get("k")`, `p["k"]`, `p.pointer("/k")`,
//!   `F(p, "k")`, and the bodies of the helpers it passes `p` on to) are the
//!   documented params, plus the `UNSCANNED` ones the scan cannot see;
//! - (c) each key of a handler's `Ok(json!({..}))` is a word of its result text;
//! - (d) the notifications sent are the documented ones, and a payload literal
//!   names only documented fields;
//! - (e) the `"kind": "x"` literals of the backend are the documented kinds;
//! - (f) `docs/PROTOCOL.md` is the render of the tables
//!   (`JUPYNVIM_WRITE_PROTOCOL=1` writes it);
//! - (g) `hello` answers the version the doc names;
//! - (i) every param, notification field, event kind and kind field of the
//!   tables has its own row in the rendered text, with its type and its
//!   meaning (the check reads the text, never the render's code).
//!
//! Every check is a function of made-up sources and tables too, and each has a
//! self-test that makes it fail on a planted gap.

use super::table::{self, Field, KindDoc, MethodDoc, NoteDoc};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

// ---------------------------------------------------------------------------
// Tokens
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
enum T {
    Id(String),
    Str(String),
    P(char),
    Num,
    Life,
    Chr,
}

#[derive(Debug, Clone)]
struct Tok {
    t: T,
    line: usize,
}

fn is_id_start(c: char) -> bool {
    c == '_' || c.is_alphabetic()
}

fn is_id_char(c: char) -> bool {
    c == '_' || c.is_alphanumeric()
}

fn is_p(t: Option<&Tok>, c: char) -> bool {
    matches!(t, Some(Tok { t: T::P(x), .. }) if *x == c)
}

fn is_id(t: Option<&Tok>, w: &str) -> bool {
    matches!(t, Some(Tok { t: T::Id(x), .. }) if x == w)
}

fn id_of(t: Option<&Tok>) -> Option<&str> {
    match t {
        Some(Tok { t: T::Id(x), .. }) => Some(x),
        _ => None,
    }
}

fn str_of(t: Option<&Tok>) -> Option<&str> {
    match t {
        Some(Tok { t: T::Str(x), .. }) => Some(x),
        _ => None,
    }
}

/// The token `back` places before `i`.
fn before(t: &[Tok], i: usize, back: usize) -> Option<&Tok> {
    i.checked_sub(back).and_then(|k| t.get(k))
}

/// Reads the string literal whose opening quote is at `c[i]`. Returns its
/// value, the index after the closing quote and the line there.
fn read_string(c: &[char], mut i: usize, mut line: usize) -> (String, usize, usize) {
    let n = c.len();
    let mut out = String::new();
    i += 1;
    while i < n && c[i] != '"' {
        if c[i] == '\\' && i + 1 < n {
            i += 1;
            match c[i] {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                'r' => out.push('\r'),
                '0' => out.push('\0'),
                '\n' => {
                    // a line continuation drops the whitespace that follows
                    line += 1;
                    while i + 1 < n && c[i + 1].is_whitespace() {
                        if c[i + 1] == '\n' {
                            line += 1;
                        }
                        i += 1;
                    }
                }
                'x' => {
                    let hex: String = c[i + 1..(i + 3).min(n)].iter().collect();
                    if let Some(ch) = u32::from_str_radix(&hex, 16).ok().and_then(char::from_u32) {
                        out.push(ch);
                    }
                    i += 2;
                }
                'u' => {
                    let mut j = i + 1;
                    let mut hex = String::new();
                    if j < n && c[j] == '{' {
                        j += 1;
                        while j < n && c[j] != '}' {
                            hex.push(c[j]);
                            j += 1;
                        }
                        i = j;
                    }
                    if let Some(ch) = u32::from_str_radix(&hex.replace('_', ""), 16).ok().and_then(char::from_u32) {
                        out.push(ch);
                    }
                }
                other => out.push(other),
            }
            i += 1;
            continue;
        }
        if c[i] == '\n' {
            line += 1;
        }
        out.push(c[i]);
        i += 1;
    }
    (out, (i + 1).min(n), line)
}

/// Rust source as tokens: identifiers, string literals (with escapes, raw and
/// byte strings), char literals told from lifetimes, numbers and single
/// punctuation characters. Comments are skipped.
fn tokenize(src: &str) -> Vec<Tok> {
    let c: Vec<char> = src.chars().collect();
    let n = c.len();
    let mut out: Vec<Tok> = Vec::new();
    let (mut i, mut line) = (0usize, 1usize);
    while i < n {
        let ch = c[i];
        if ch == '\n' {
            line += 1;
            i += 1;
            continue;
        }
        if ch.is_whitespace() {
            i += 1;
            continue;
        }
        if ch == '/' && i + 1 < n && c[i + 1] == '/' {
            while i < n && c[i] != '\n' {
                i += 1;
            }
            continue;
        }
        if ch == '/' && i + 1 < n && c[i + 1] == '*' {
            let mut depth = 1;
            i += 2;
            while i < n && depth > 0 {
                if c[i] == '/' && i + 1 < n && c[i + 1] == '*' {
                    depth += 1;
                    i += 2;
                } else if c[i] == '*' && i + 1 < n && c[i + 1] == '/' {
                    depth -= 1;
                    i += 2;
                } else {
                    if c[i] == '\n' {
                        line += 1;
                    }
                    i += 1;
                }
            }
            continue;
        }
        if is_id_start(ch) {
            let s = i;
            while i < n && is_id_char(c[i]) {
                i += 1;
            }
            let word: String = c[s..i].iter().collect();
            // r#name: a raw identifier
            if word == "r" && i + 1 < n && c[i] == '#' && is_id_start(c[i + 1]) {
                i += 1;
                let s2 = i;
                while i < n && is_id_char(c[i]) {
                    i += 1;
                }
                out.push(Tok { t: T::Id(c[s2..i].iter().collect()), line });
                continue;
            }
            // r"..", r#".."#, br"..", cr"..": no escapes, ends at the quote and the hashes
            if matches!(word.as_str(), "r" | "br" | "cr") && i < n && (c[i] == '"' || c[i] == '#') {
                let mut j = i;
                let mut hashes = 0;
                while j < n && c[j] == '#' {
                    hashes += 1;
                    j += 1;
                }
                if j < n && c[j] == '"' {
                    j += 1;
                    let start = j;
                    let start_line = line;
                    while j < n {
                        if c[j] == '"' && (0..hashes).all(|k| j + 1 + k < n && c[j + 1 + k] == '#') {
                            break;
                        }
                        if c[j] == '\n' {
                            line += 1;
                        }
                        j += 1;
                    }
                    out.push(Tok { t: T::Str(c[start..j.min(n)].iter().collect()), line: start_line });
                    i = (j + 1 + hashes).min(n);
                    continue;
                }
            }
            // b"..", c"..": a string with the usual escapes
            if matches!(word.as_str(), "b" | "c") && i < n && c[i] == '"' {
                let start_line = line;
                let (s, next, l) = read_string(&c, i, line);
                out.push(Tok { t: T::Str(s), line: start_line });
                i = next;
                line = l;
                continue;
            }
            // b'x': a byte char
            if word == "b" && i < n && c[i] == '\'' {
                i += 1;
                if i < n && c[i] == '\\' {
                    i += 1;
                }
                i += 1;
                while i < n && c[i] != '\'' {
                    i += 1;
                }
                i += 1;
                out.push(Tok { t: T::Chr, line });
                continue;
            }
            out.push(Tok { t: T::Id(word), line });
            continue;
        }
        if ch == '"' {
            let start_line = line;
            let (s, next, l) = read_string(&c, i, line);
            out.push(Tok { t: T::Str(s), line: start_line });
            i = next;
            line = l;
            continue;
        }
        if ch == '\'' {
            if i + 1 < n && c[i + 1] == '\\' {
                // '\n', '\'', '\u{1F600}'
                i += 3;
                while i < n && c[i] != '\'' {
                    i += 1;
                }
                i += 1;
                out.push(Tok { t: T::Chr, line });
            } else if i + 2 < n && c[i + 2] == '\'' {
                i += 3;
                out.push(Tok { t: T::Chr, line });
            } else {
                // a lifetime or a loop label
                i += 1;
                while i < n && is_id_char(c[i]) {
                    i += 1;
                }
                out.push(Tok { t: T::Life, line });
            }
            continue;
        }
        if ch.is_ascii_digit() {
            while i < n && (c[i].is_alphanumeric() || c[i] == '_') {
                i += 1;
            }
            if i + 1 < n && c[i] == '.' && c[i + 1].is_ascii_digit() {
                i += 1;
                while i < n && (c[i].is_alphanumeric() || c[i] == '_') {
                    i += 1;
                }
            }
            out.push(Tok { t: T::Num, line });
            continue;
        }
        out.push(Tok { t: T::P(ch), line });
        i += 1;
    }
    out
}

/// The index of the closer that matches the opener at `open` (any of `([{`).
fn close_of(t: &[Tok], open: usize) -> usize {
    let mut depth = 0i32;
    for k in open..t.len() {
        match &t[k].t {
            T::P('(' | '[' | '{') => depth += 1,
            T::P(')' | ']' | '}') => {
                depth -= 1;
                if depth == 0 {
                    return k;
                }
            }
            _ => {}
        }
    }
    t.len()
}

/// The index after the `<..>` group that opens at `i`. A `>` that follows a
/// `-` is an arrow.
fn skip_angles(t: &[Tok], mut i: usize) -> usize {
    let mut depth = 0i32;
    while i < t.len() {
        match &t[i].t {
            T::P('<') => depth += 1,
            T::P('>') if !is_p(before(t, i, 1), '-') => {
                depth -= 1;
                if depth == 0 {
                    return i + 1;
                }
            }
            _ => {}
        }
        i += 1;
    }
    i
}

// ---------------------------------------------------------------------------
// #[cfg(test)] items are not the backend
// ---------------------------------------------------------------------------

fn seq_at(t: &[Tok], i: usize, want: &[T]) -> bool {
    want.iter().enumerate().all(|(k, w)| t.get(i + k).is_some_and(|x| &x.t == w))
}

fn cfg_test_seq(inner: bool) -> Vec<T> {
    let mut v = vec![T::P('#')];
    if inner {
        v.push(T::P('!'));
    }
    v.extend([
        T::P('['),
        T::Id("cfg".into()),
        T::P('('),
        T::Id("test".into()),
        T::P(')'),
        T::P(']'),
    ]);
    v
}

/// The index after the attributes that start at `i`.
fn skip_attrs(t: &[Tok], mut i: usize) -> usize {
    while is_p(t.get(i), '#') && is_p(t.get(i + 1), '[') {
        i = close_of(t, i + 1) + 1;
    }
    i
}

/// The end (exclusive) of the item, statement or field that starts at `start`
/// (an attribute is behind it).
fn item_end(t: &[Tok], start: usize) -> usize {
    let n = t.len();
    let mut k = start;
    loop {
        match t.get(k).map(|x| &x.t) {
            Some(T::Id(w)) if w == "pub" => {
                k += 1;
                if is_p(t.get(k), '(') {
                    k = close_of(t, k) + 1;
                }
            }
            Some(T::Id(w)) if w == "unsafe" && is_p(t.get(k + 1), '{') => break,
            Some(T::Id(w)) if matches!(w.as_str(), "unsafe" | "async" | "default") => k += 1,
            Some(T::Id(w)) if w == "extern" => {
                k += 1;
                if str_of(t.get(k)).is_some() {
                    k += 1;
                }
            }
            _ => break,
        }
    }
    let kw = match t.get(k).map(|x| &x.t) {
        Some(T::Id(w)) => w.clone(),
        Some(T::P('{')) => "{".to_string(),
        _ => String::new(),
    };
    let next_kw = id_of(t.get(k + 1)).unwrap_or("");
    let semi_only = match kw.as_str() {
        "use" | "static" | "type" | "let" => true,
        "const" => !matches!(next_kw, "fn" | "unsafe" | "async" | "extern"),
        _ => false,
    };
    let macro_call = is_p(t.get(k + 1), '!');
    let block_like = !semi_only
        && (matches!(
            kw.as_str(),
            "fn" | "mod" | "impl" | "struct" | "enum" | "trait" | "union" | "extern" | "macro_rules" | "const" | "if" | "match" | "loop" | "while" | "for" | "unsafe" | "{"
        ) || macro_call);
    let mut depth = 0i32;
    let mut m = k;
    while m < n {
        match &t[m].t {
            T::P('(' | '[' | '{') => depth += 1,
            T::P(')' | ']') => {
                if depth == 0 {
                    return m;
                }
                depth -= 1;
            }
            T::P('}') => {
                if depth == 0 {
                    return m;
                }
                depth -= 1;
                if depth == 0 && block_like && !is_id(t.get(m + 1), "else") {
                    return m + 1;
                }
            }
            T::P(';') if depth == 0 => return m + 1,
            T::P(',') if depth == 0 && !block_like && !semi_only => return m + 1,
            _ => {}
        }
        m += 1;
    }
    n
}

/// The tokens without any item under `#[cfg(test)]` (a whole file when its
/// first token is `#![cfg(test)]`).
fn drop_cfg_test(t: Vec<Tok>) -> Vec<Tok> {
    if seq_at(&t, 0, &cfg_test_seq(true)) {
        return Vec::new();
    }
    let outer = cfg_test_seq(false);
    let mut gone = vec![false; t.len()];
    let mut i = 0;
    while i < t.len() {
        if seq_at(&t, i, &outer) {
            let after = i + outer.len();
            let end = item_end(&t, skip_attrs(&t, after)).max(after);
            for g in &mut gone[i..end] {
                *g = true;
            }
            i = end;
        } else {
            i += 1;
        }
    }
    t.into_iter().zip(gone).filter(|(_, g)| !g).map(|(x, _)| x).collect()
}

// ---------------------------------------------------------------------------
// Functions and sources
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct FnDef {
    name: String,
    /// The names of its parameters, the receiver left out.
    params: Vec<String>,
    /// The token range inside the braces of its body.
    body: (usize, usize),
}

fn param_name(piece: &[Tok]) -> Option<String> {
    for tk in piece {
        match &tk.t {
            T::P('&') | T::Life => continue,
            T::Id(w) if w == "mut" => continue,
            T::Id(w) if w == "self" => return None,
            T::Id(w) => return Some(w.clone()),
            _ => break,
        }
    }
    Some("_".to_string())
}

fn param_names(t: &[Tok]) -> Vec<String> {
    let mut out = Vec::new();
    let mut start = 0;
    let mut depth = 0i32;
    for i in 0..=t.len() {
        let end = i == t.len();
        if !end {
            match &t[i].t {
                T::P('(' | '[' | '{' | '<') => depth += 1,
                T::P(')' | ']' | '}') => depth -= 1,
                T::P('>') if !is_p(before(t, i, 1), '-') => depth -= 1,
                _ => {}
            }
        }
        if end || (is_p(t.get(i), ',') && depth == 0) {
            let piece = &t[start..i];
            if !piece.is_empty() {
                if let Some(name) = param_name(piece) {
                    out.push(name);
                }
            }
            start = i + 1;
        }
    }
    out
}

fn fn_defs(t: &[Tok]) -> Vec<FnDef> {
    let mut out = Vec::new();
    let mut i = 0;
    while i + 1 < t.len() {
        if is_id(t.get(i), "fn") {
            if let Some(name) = id_of(t.get(i + 1)) {
                let mut j = i + 2;
                if is_p(t.get(j), '<') {
                    j = skip_angles(t, j);
                }
                if is_p(t.get(j), '(') {
                    let close = close_of(t, j);
                    let params = param_names(&t[j + 1..close.min(t.len())]);
                    let mut k = close + 1;
                    let mut depth = 0i32;
                    let mut open = None;
                    while k < t.len() {
                        match &t[k].t {
                            T::P('(' | '[') => depth += 1,
                            T::P(')' | ']') => depth -= 1,
                            T::P('{') if depth <= 0 => {
                                open = Some(k);
                                break;
                            }
                            T::P(';') if depth <= 0 => break,
                            _ => {}
                        }
                        k += 1;
                    }
                    if let Some(open) = open {
                        let end = close_of(t, open);
                        out.push(FnDef { name: name.to_string(), params, body: (open + 1, end.min(t.len())) });
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }
    out
}

struct Src {
    name: String,
    toks: Vec<Tok>,
    defs: Vec<FnDef>,
}

fn parse(name: &str, text: &str) -> Src {
    let toks = drop_cfg_test(tokenize(text));
    let defs = fn_defs(&toks);
    Src { name: name.to_string(), toks, defs }
}

fn defs_named<'a>(rpc: &'a [Src], name: &str) -> Vec<(&'a Src, &'a FnDef)> {
    let mut out = Vec::new();
    for s in rpc {
        for d in &s.defs {
            if d.name == name {
                out.push((s, d));
            }
        }
    }
    out
}

fn body_of<'a>(s: &'a Src, d: &FnDef) -> &'a [Tok] {
    &s.toks[d.body.0..d.body.1]
}

// ---------------------------------------------------------------------------
// The dispatcher: methods and their handlers
// ---------------------------------------------------------------------------

struct Arm {
    names: Vec<String>,
    /// The fn of the arm's first `self.NAME(`, None when it calls none.
    handler: Option<String>,
    /// The arm's own tokens in its file: what it does with the params.
    body: (usize, usize),
}

/// The arms of the match whose braces hold `t`, which starts `offset` tokens into its file.
fn arms_in(t: &[Tok], offset: usize) -> Vec<Arm> {
    let mut arms = Vec::new();
    let mut i = 0;
    while i < t.len() {
        let mut j = i;
        let mut depth = 0i32;
        while j + 1 < t.len() && !(depth == 0 && is_p(t.get(j), '=') && is_p(t.get(j + 1), '>')) {
            match &t[j].t {
                T::P('(' | '[' | '{') => depth += 1,
                T::P(')' | ']' | '}') => depth -= 1,
                _ => {}
            }
            j += 1;
        }
        if j + 1 >= t.len() {
            break;
        }
        let pat = &t[i..j];
        let body_start = j + 2;
        let body_end;
        if is_p(t.get(body_start), '{') {
            let c = close_of(t, body_start);
            body_end = (c + 1).min(t.len());
            i = if is_p(t.get(body_end), ',') { body_end + 1 } else { body_end };
        } else {
            let mut k = body_start;
            let mut depth = 0i32;
            while k < t.len() {
                match &t[k].t {
                    T::P('(' | '[' | '{') => depth += 1,
                    T::P(')' | ']' | '}') => depth -= 1,
                    T::P(',') if depth == 0 => break,
                    _ => {}
                }
                k += 1;
            }
            body_end = k;
            i = k + 1;
        }
        let only_strings = !pat.is_empty() && pat.iter().all(|x| matches!(x.t, T::Str(_) | T::P('|')));
        let names: Vec<String> = if only_strings {
            pat.iter().filter_map(|x| str_of(Some(x)).map(str::to_string)).collect()
        } else {
            Vec::new()
        };
        let body = &t[body_start.min(t.len())..body_end.min(t.len())];
        let handler = (0..body.len().saturating_sub(3))
            .find(|&k| is_id(body.get(k), "self") && is_p(body.get(k + 1), '.') && is_p(body.get(k + 3), '('))
            .and_then(|k| id_of(body.get(k + 2)).map(str::to_string));
        if !names.is_empty() {
            arms.push(Arm { names, handler, body: (offset + body_start.min(t.len()), offset + body_end.min(t.len())) });
        }
    }
    arms
}

/// The `"name" =>` arms of `match method {` in `fn dispatch`, with the index
/// of the file that holds them.
fn dispatch_arms(rpc: &[Src]) -> Result<(usize, Vec<Arm>), String> {
    for (fi, s) in rpc.iter().enumerate() {
        for d in s.defs.iter().filter(|d| d.name == "dispatch") {
            let t = &s.toks[d.body.0..d.body.1];
            let at = (0..t.len().saturating_sub(2))
                .find(|&i| is_id(t.get(i), "match") && is_id(t.get(i + 1), "method") && is_p(t.get(i + 2), '{'));
            if let Some(at) = at {
                let open = at + 2;
                let close = close_of(t, open).min(t.len());
                return Ok((fi, arms_in(&t[open + 1..close], d.body.0 + open + 1)));
            }
        }
    }
    Err("no `match method {` in a fn dispatch of core/src/rpc".to_string())
}

/// The strings of `const READER_METHODS`.
fn reader_methods(rpc: &[Src]) -> Vec<String> {
    for s in rpc {
        let t = &s.toks;
        for i in 1..t.len() {
            if is_id(t.get(i), "READER_METHODS") && is_id(t.get(i - 1), "const") {
                let mut names = Vec::new();
                let mut j = i;
                while j < t.len() && !is_p(t.get(j), ';') {
                    if let T::Str(x) = &t[j].t {
                        names.push(x.clone());
                    }
                    j += 1;
                }
                return names;
            }
        }
    }
    Vec::new()
}

/// One method the backend answers.
struct Route {
    method: String,
    /// The fn that handles it (None: the arm calls no `self.NAME(`).
    handler: Option<String>,
    /// The arm of `dispatch` that routes it (file index and tokens); None for a reader method.
    arm: Option<(usize, (usize, usize))>,
}

/// The methods answered outside the arms of `dispatch`'s match, each with
/// its handler: the `"name" =>` arms of `match method {` in `fn answer` (the
/// methods whose answer is built as msgpack, routed before the JSON ones) and
/// each `if method == "name" {` of `fn dispatch` before its match. Their
/// params are read through the handler fn.
fn handler_routes(rpc: &[Src]) -> Vec<(String, Option<String>)> {
    let mut out = Vec::new();
    for s in rpc {
        for d in s.defs.iter().filter(|d| d.name == "answer") {
            let t = &s.toks[d.body.0..d.body.1];
            let at = (0..t.len().saturating_sub(2))
                .find(|&i| is_id(t.get(i), "match") && is_id(t.get(i + 1), "method") && is_p(t.get(i + 2), '{'));
            if let Some(at) = at {
                let open = at + 2;
                let close = close_of(t, open).min(t.len());
                for arm in arms_in(&t[open + 1..close], d.body.0 + open + 1) {
                    for n in arm.names {
                        out.push((n, arm.handler.clone()));
                    }
                }
            }
        }
        for d in s.defs.iter().filter(|d| d.name == "dispatch") {
            let t = &s.toks[d.body.0..d.body.1];
            for i in 0..t.len() {
                // `if method == "name" {`: the tokenizer gives `==` as two `=`
                let Some(name) = str_of(t.get(i + 4)) else { continue };
                if !(is_id(t.get(i), "if")
                    && is_id(t.get(i + 1), "method")
                    && is_p(t.get(i + 2), '=')
                    && is_p(t.get(i + 3), '=')
                    && is_p(t.get(i + 5), '{'))
                {
                    continue;
                }
                let open = i + 5;
                let close = close_of(t, open).min(t.len());
                let body = &t[open..close];
                let handler = (0..body.len().saturating_sub(3))
                    .find(|&k| is_id(body.get(k), "self") && is_p(body.get(k + 1), '.') && is_p(body.get(k + 3), '('))
                    .and_then(|k| id_of(body.get(k + 2)).map(str::to_string));
                out.push((name.to_string(), handler));
            }
        }
    }
    out
}

/// Every method the backend answers. A name answered twice is listed twice.
fn dispatched(rpc: &[Src]) -> Result<Vec<Route>, String> {
    let mut out = Vec::new();
    let (file, arms) = dispatch_arms(rpc)?;
    for arm in arms {
        for n in &arm.names {
            out.push(Route { method: n.clone(), handler: arm.handler.clone(), arm: Some((file, arm.body)) });
        }
    }
    for (method, handler) in handler_routes(rpc) {
        out.push(Route { method, handler, arm: None });
    }
    for m in reader_methods(rpc) {
        out.push(Route { method: m.clone(), handler: Some(m), arm: None });
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// What a handler reads of its params
// ---------------------------------------------------------------------------

#[derive(Default, Debug)]
struct Scan {
    keys: BTreeSet<String>,
    /// Uses of the params the scan cannot follow, each with its place.
    loose: Vec<String>,
}

struct Frame {
    callee: Option<String>,
    arg: usize,
}

const NOT_CALLEES: &[&str] = &[
    "if", "while", "match", "for", "in", "return", "let", "else", "loop", "as", "mut", "move", "ref", "await", "async", "unsafe",
    "where", "impl", "dyn", "fn", "break", "continue", "use", "pub", "struct", "enum", "type", "const", "static", "mod", "trait",
];

fn callee_before(t: &[Tok], open: usize) -> Option<String> {
    match before(t, open, 1) {
        Some(Tok { t: T::Id(w), .. }) if !NOT_CALLEES.contains(&w.as_str()) => Some(w.clone()),
        _ => None,
    }
}

fn closure_param(t: &[Tok], i: usize) -> bool {
    let (p1, p2, next) = (before(t, i, 1), before(t, i, 2), t.get(i + 1));
    (is_p(p1, '|') && (is_p(next, '|') || is_p(next, ',') || is_p(next, ':')))
        || (is_id(p1, "mut") && is_p(p2, '|'))
        || (is_p(p1, ',') && is_p(next, '|'))
}

/// The keys of `F(p, "k")`-style reads and of `p.get("k")`, `p["k"]` and
/// `p.pointer("/k")` in the body of `d`, following the calls that pass the
/// params on to a fn of core/src/rpc. `pname` is the name the params have in
/// `d`. A local that takes the name (`let p`, a closure or loop variable) hides
/// the params until its scope ends.
fn scan_fn(rpc: &[Src], file: &Src, d: &FnDef, pname: &str, seen: &mut HashSet<(String, usize)>, out: &mut Scan) {
    scan_tokens(rpc, &file.name, body_of(file, d), pname, seen, out);
}

/// `scan_fn` over any run of tokens of the file `file` (a fn body, or the body of a dispatch arm).
fn scan_tokens(rpc: &[Src], file: &str, t: &[Tok], pname: &str, seen: &mut HashSet<(String, usize)>, out: &mut Scan) {
    let mut stack: Vec<Frame> = Vec::new();
    // (the stack depth that ends it, whether a `;` at that depth ends it too)
    let mut shadow: Option<(usize, bool)> = None;
    for i in 0..t.len() {
        match &t[i].t {
            T::P(c @ ('(' | '[' | '{')) => {
                let callee = if *c == '(' { callee_before(t, i) } else { None };
                stack.push(Frame { callee, arg: 0 });
            }
            T::P(')' | ']' | '}') => {
                stack.pop();
                if let Some((lvl, _)) = shadow {
                    if stack.len() < lvl {
                        shadow = None;
                    }
                }
            }
            T::P(',') => {
                if let Some(f) = stack.last_mut() {
                    f.arg += 1;
                }
            }
            T::P(';') => {
                if let Some((lvl, true)) = shadow {
                    if stack.len() == lvl {
                        shadow = None;
                    }
                }
            }
            T::Id(w) if w == pname => {
                let (p1, p2, next) = (before(t, i, 1), before(t, i, 2), t.get(i + 1));
                if is_id(p1, "let") || (is_id(p1, "mut") && is_id(p2, "let")) {
                    shadow = Some((stack.len(), false));
                    continue;
                }
                if closure_param(t, i) {
                    shadow = Some((stack.len(), true));
                    continue;
                }
                if is_id(p1, "for") && is_id(next, "in") {
                    shadow = Some((stack.len() + 1, false));
                    continue;
                }
                if shadow.is_some() {
                    continue;
                }
                // a field, a path segment or a macro of that name is not the variable
                if is_p(p1, '.') || (is_p(p1, ':') && is_p(p2, ':')) || is_p(next, '!') {
                    continue;
                }
                let place = format!("{}:{}", file, t[i].line);
                if is_p(next, '.') && is_id(t.get(i + 2), "get") && is_p(t.get(i + 3), '(') {
                    match str_of(t.get(i + 4)) {
                        Some(k) if is_p(t.get(i + 5), ')') => {
                            out.keys.insert(k.to_string());
                        }
                        _ => out.loose.push(format!("{place}: `{pname}.get(..)` with a key that is not one string")),
                    }
                    continue;
                }
                if is_p(next, '.') && is_id(t.get(i + 2), "pointer") && is_p(t.get(i + 3), '(') {
                    match str_of(t.get(i + 4)) {
                        Some(k) if is_p(t.get(i + 5), ')') => {
                            let first = k.trim_start_matches('/').split('/').next().unwrap_or("");
                            out.keys.insert(first.to_string());
                        }
                        _ => out.loose.push(format!("{place}: `{pname}.pointer(..)` with a path that is not one string")),
                    }
                    continue;
                }
                if is_p(next, '[') {
                    match str_of(t.get(i + 2)) {
                        Some(k) if is_p(t.get(i + 3), ']') => {
                            out.keys.insert(k.to_string());
                        }
                        _ => out.loose.push(format!("{place}: `{pname}[..]` with a key that is not one string")),
                    }
                    continue;
                }
                // the whole of one argument of a call: `F(p ..)`, `F(&p ..)`, `F(p.clone() ..)`
                let mut start = i;
                if is_p(p1, '&') {
                    start = i - 1;
                } else if is_id(p1, "mut") && is_p(p2, '&') {
                    start = i - 2;
                }
                let mut end = i + 1;
                if is_p(t.get(end), '.') && is_id(t.get(end + 1), "clone") && is_p(t.get(end + 2), '(') && is_p(t.get(end + 3), ')') {
                    end += 4;
                }
                let (ahead, after) = (before(t, start, 1), t.get(end));
                let whole_arg = (is_p(ahead, '(') || is_p(ahead, ',')) && (is_p(after, ',') || is_p(after, ')'));
                let call = if whole_arg { stack.last().and_then(|f| f.callee.clone().map(|c| (c, f.arg))) } else { None };
                let Some((callee, idx)) = call else {
                    out.loose.push(format!("{place}: `{pname}` is used in a way the scan does not follow"));
                    continue;
                };
                // F(p, "k") reads the key "k"
                if idx == 0 && is_p(after, ',') {
                    if let Some(k) = str_of(t.get(end + 1)) {
                        if is_p(t.get(end + 2), ',') || is_p(t.get(end + 2), ')') {
                            out.keys.insert(k.to_string());
                            continue;
                        }
                    }
                }
                // else the callee reads what it reads, when it is a fn of core/src/rpc
                let defs = defs_named(rpc, &callee);
                if defs.is_empty() {
                    out.loose.push(format!("{place}: `{pname}` is passed to `{callee}`, which is no fn of core/src/rpc"));
                    continue;
                }
                let mut followed = false;
                for (src, def) in defs {
                    if let Some(name) = def.params.get(idx) {
                        followed = true;
                        if seen.insert((callee.clone(), idx)) {
                            scan_fn(rpc, src, def, &name.clone(), seen, out);
                        }
                    }
                }
                if !followed {
                    out.loose.push(format!("{place}: `{pname}` is argument {idx} of `{callee}`, which has no parameter there"));
                }
            }
            _ => {}
        }
    }
}

/// What the handler `fn_name` reads of its params, over every fn of that name.
fn scan_handler(rpc: &[Src], fn_name: &str) -> Result<Scan, String> {
    let defs = defs_named(rpc, fn_name);
    if defs.is_empty() {
        return Err(format!("the handler `{fn_name}` is no fn of core/src/rpc"));
    }
    let mut out = Scan::default();
    for (src, def) in defs {
        let mut seen = HashSet::new();
        if let Some(pname) = def.params.first() {
            seen.insert((fn_name.to_string(), 0));
            scan_fn(rpc, src, def, &pname.clone(), &mut seen, &mut out);
        }
    }
    Ok(out)
}

/// Every method with what it reads of its params: an arm of `dispatch` is
/// scanned as it stands (its own reads of `p`, and the calls that pass `p` on
/// to a handler), a reader method through its fn. A method with neither reads nothing.
fn scan_methods(rpc: &[Src]) -> Result<Vec<(String, Scan)>, String> {
    let mut out = Vec::new();
    for r in dispatched(rpc)? {
        let scan = match (&r.arm, &r.handler) {
            (Some((file, body)), _) => {
                let mut scan = Scan::default();
                let src = &rpc[*file];
                scan_tokens(rpc, &src.name, &src.toks[body.0..body.1], "p", &mut HashSet::new(), &mut scan);
                scan
            }
            (None, Some(h)) => scan_handler(rpc, h)?,
            (None, None) => Scan::default(),
        };
        out.push((r.method, scan));
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// What a handler answers, what the backend sends
// ---------------------------------------------------------------------------

/// The string keys at the top of the `{..}` that opens at `open`.
fn map_keys(t: &[Tok], open: usize) -> Vec<String> {
    let mut keys = Vec::new();
    let mut depth = 0i32;
    for m in open..t.len() {
        match &t[m].t {
            T::P('(' | '[' | '{') => depth += 1,
            T::P(')' | ']' | '}') => {
                depth -= 1;
                if depth == 0 {
                    break;
                }
            }
            T::Str(k) if depth == 1 && is_p(t.get(m + 1), ':') && (is_p(before(t, m, 1), '{') || is_p(before(t, m, 1), ',')) => {
                keys.push(k.clone());
            }
            _ => {}
        }
    }
    keys
}

/// The top-level keys of each `Ok(json!({..}))` in `t`.
fn ok_json_keys(t: &[Tok]) -> Vec<String> {
    let mut keys = Vec::new();
    for i in 0..t.len() {
        if is_id(t.get(i), "Ok")
            && is_p(t.get(i + 1), '(')
            && is_id(t.get(i + 2), "json")
            && is_p(t.get(i + 3), '!')
            && is_p(t.get(i + 4), '(')
            && is_p(t.get(i + 5), '{')
        {
            keys.extend(map_keys(t, i + 5));
        }
    }
    keys
}

fn has_word(text: &str, word: &str) -> bool {
    text.split(|c: char| !(c.is_alphanumeric() || c == '_')).any(|w| w == word)
}

struct Sent {
    /// Empty when the call names its notification with something other than one string literal.
    name: String,
    keys: Vec<String>,
    place: String,
}

/// Every `notify("name", ..)`, `notify_verbatim("name", ..)` and
/// `notify_now("name", ..)`, with the top-level keys of a `json!({..})` given
/// straight as the payload.
fn sent_notes(all: &[Src]) -> Vec<Sent> {
    let mut out = Vec::new();
    for s in all {
        let t = &s.toks;
        for i in 0..t.len() {
            if !(is_id(t.get(i), "notify") || is_id(t.get(i), "notify_now") || is_id(t.get(i), "notify_verbatim"))
                || !is_p(t.get(i + 1), '(')
            {
                continue;
            }
            let Some(name) = str_of(t.get(i + 2)) else {
                // a call whose name the scan cannot read (the definitions of notify and notify_now are no calls)
                if !is_id(before(t, i, 1), "fn") {
                    out.push(Sent { name: String::new(), keys: Vec::new(), place: format!("{}:{}", s.name, t[i].line) });
                }
                continue;
            };
            let literal = is_p(t.get(i + 3), ',')
                && is_id(t.get(i + 4), "json")
                && is_p(t.get(i + 5), '!')
                && is_p(t.get(i + 6), '(')
                && is_p(t.get(i + 7), '{');
            let keys = if literal { map_keys(t, i + 7) } else { Vec::new() };
            out.push(Sent { name: name.to_string(), keys, place: format!("{}:{}", s.name, t[i].line) });
        }
    }
    out
}

/// The x of every `"kind": "x"` pair, with a place.
fn kind_literals(all: &[Src]) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for s in all {
        let t = &s.toks;
        for i in 0..t.len() {
            if str_of(t.get(i)) == Some("kind") && is_p(t.get(i + 1), ':') {
                if let Some(k) = str_of(t.get(i + 2)) {
                    out.entry(k.to_string()).or_insert_with(|| format!("{}:{}", s.name, t[i].line));
                }
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// The tables, as the checks see them
// ---------------------------------------------------------------------------

type Unscanned = (&'static str, &'static str, &'static str);

struct Docs<'a> {
    methods: &'a [MethodDoc],
    notes: &'a [NoteDoc],
    unscanned: &'a [Unscanned],
    transport: &'a str,
}

impl Docs<'static> {
    fn real() -> Docs<'static> {
        Docs { methods: table::METHODS, notes: table::NOTIFICATIONS, unscanned: table::UNSCANNED, transport: table::TRANSPORT }
    }
}

const TYPES: &[&str] = &["string", "integer", "number", "boolean", "map", "array", "binary", "any"];

fn dupes<'a>(names: impl Iterator<Item = &'a str>) -> Vec<(&'a str, usize)> {
    let mut count: BTreeMap<&str, usize> = BTreeMap::new();
    for n in names {
        *count.entry(n).or_insert(0) += 1;
    }
    count.into_iter().filter(|(_, c)| *c > 1).collect()
}

fn check_field(owner: &str, f: &Field, out: &mut Vec<String>) {
    if f.name.is_empty() {
        out.push(format!("{owner} has a field with no name"));
    }
    if !TYPES.contains(&f.ty) {
        out.push(format!("{owner}: field `{}` has the type `{}`, which is none of {}", f.name, f.ty, TYPES.join(", ")));
    }
    if f.doc.trim().is_empty() {
        out.push(format!("{owner}: field `{}` has no doc", f.name));
    }
    if f.doc.contains('\n') {
        out.push(format!("{owner}: the doc of field `{}` has a line break (it is a table cell)", f.name));
    }
}

fn check_unique_fields(owner: &str, fields: &[Field], out: &mut Vec<String>) {
    for (name, n) in dupes(fields.iter().map(|f| f.name)) {
        out.push(format!("{owner} lists the field `{name}` {n} times"));
    }
}

/// The shape of the tables: every row complete, names once, known groups and
/// types, no line break in a table cell, no em or en dash anywhere.
fn check_tables(d: &Docs) -> Vec<String> {
    let mut out = Vec::new();
    for (name, n) in dupes(d.methods.iter().map(|m| m.name)) {
        out.push(format!("METHODS has `{name}` {n} times"));
    }
    for (name, n) in dupes(d.notes.iter().map(|m| m.name)) {
        out.push(format!("NOTIFICATIONS has `{name}` {n} times"));
    }
    for m in d.methods {
        let owner = format!("method `{}`", m.name);
        if !table::GROUPS.contains(&m.group) {
            out.push(format!("{owner} is in the group `{}`, which table::GROUPS does not list", m.group));
        }
        if m.doc.trim().is_empty() {
            out.push(format!("{owner} has no doc"));
        }
        if m.result.trim().is_empty() {
            out.push(format!("{owner} has no result text"));
        }
        for f in m.params {
            check_field(&owner, f, &mut out);
        }
        check_unique_fields(&owner, m.params, &mut out);
    }
    for n in d.notes {
        let owner = format!("notification `{}`", n.name);
        if n.doc.trim().is_empty() {
            out.push(format!("{owner} has no doc"));
        }
        if n.fields.is_empty() {
            out.push(format!("{owner} lists no field"));
        }
        for f in n.fields {
            check_field(&owner, f, &mut out);
        }
        check_unique_fields(&owner, n.fields, &mut out);
        for (kind, c) in dupes(n.kinds.iter().map(|k| k.kind)) {
            out.push(format!("{owner} lists the kind `{kind}` {c} times"));
        }
        for k in n.kinds {
            let owner = format!("{owner}, kind `{}`", k.kind);
            if k.doc.trim().is_empty() || k.doc.contains('\n') {
                out.push(format!("{owner} has no doc, or a doc with a line break (it is a table cell)"));
            }
            for f in k.fields {
                check_field(&owner, f, &mut out);
            }
            check_unique_fields(&owner, k.fields, &mut out);
        }
    }
    for (method, param, why) in d.unscanned {
        if why.trim().is_empty() {
            out.push(format!("UNSCANNED `{method}` `{param}` gives no reason"));
        }
    }
    if d.transport.trim().is_empty() {
        out.push("TRANSPORT is empty".to_string());
    }
    let text = render_with(d);
    if let Some(at) = text.find(['\u{2014}', '\u{2013}']) {
        let line = text[..at].matches('\n').count() + 1;
        out.push(format!("the doc has an em or en dash (line {line} of the render)"));
    }
    out
}

/// (a) The methods the backend answers are the documented ones.
fn check_methods(rpc: &[Src], d: &Docs) -> Vec<String> {
    let mut out = Vec::new();
    let found = match dispatched(rpc) {
        Ok(f) => f,
        Err(e) => return vec![e],
    };
    for (name, n) in dupes(found.iter().map(|r| r.method.as_str())) {
        out.push(format!("the method `{name}` is answered {n} times (dispatch arms and READER_METHODS)"));
    }
    let docs: BTreeSet<&str> = d.methods.iter().map(|m| m.name).collect();
    let code: BTreeSet<&str> = found.iter().map(|r| r.method.as_str()).collect();
    for m in code.difference(&docs) {
        out.push(format!("the method `{m}` is dispatched but METHODS has no row for it"));
    }
    for m in docs.difference(&code) {
        out.push(format!("METHODS documents `{m}`, which has no dispatch arm and is no reader method"));
    }
    for r in reader_methods(rpc) {
        if defs_named(rpc, &r).is_empty() {
            out.push(format!("READER_METHODS names `{r}`, which is no fn of core/src/rpc"));
        }
    }
    for w in reader_methods(rpc) {
        if !has_word(d.transport, &w) {
            out.push(format!("TRANSPORT does not name the reader method `{w}` (the methods answered in arrival order)"));
        }
    }
    out
}

/// (b) The params the handlers read are the documented ones.
fn check_params(rpc: &[Src], d: &Docs) -> Vec<String> {
    let mut out = Vec::new();
    let scans = match scan_methods(rpc) {
        Ok(s) => s,
        Err(e) => return vec![e],
    };
    let by_name: HashMap<&str, &MethodDoc> = d.methods.iter().map(|m| (m.name, m)).collect();
    for (method, param, _) in d.unscanned {
        match by_name.get(method) {
            None => out.push(format!("UNSCANNED names the method `{method}`, which METHODS does not document")),
            Some(m) => {
                if !m.params.iter().any(|f| f.name == *param) {
                    out.push(format!("UNSCANNED names `{param}` of `{method}`, which the row does not document as a param"));
                }
            }
        }
    }
    for (method, scan) in &scans {
        // a method with no row documents no param: every key it reads is undocumented
        let row = by_name.get(method.as_str());
        let documented: BTreeSet<&str> = row.map(|r| r.params.iter().map(|f| f.name).collect()).unwrap_or_default();
        let unscanned: BTreeSet<&str> = d.unscanned.iter().filter(|(m, _, _)| m == method).map(|(_, p, _)| *p).collect();
        for k in &scan.keys {
            if unscanned.contains(k.as_str()) {
                out.push(format!("`{method}`: the scan sees the param `{k}`, so its UNSCANNED entry is stale"));
            } else if !documented.contains(k.as_str()) {
                let why = if row.is_some() { "which its row does not document" } else { "and it has no row" };
                out.push(format!("`{method}` reads the param `{k}`, {why}"));
            }
        }
        for k in &documented {
            if !scan.keys.contains(*k) && !unscanned.contains(k) {
                out.push(format!("`{method}` documents the param `{k}`, which no handler reads (and UNSCANNED has no entry for it)"));
            }
        }
        if !scan.loose.is_empty() && unscanned.is_empty() {
            for l in &scan.loose {
                out.push(format!("`{method}` reads its params in a way the scan cannot follow, and UNSCANNED has no entry for it: {l}"));
            }
        }
    }
    out
}

/// (c) Each key of a handler's own `Ok(json!({..}))` is a word of the result text.
fn check_results(rpc: &[Src], d: &Docs) -> Vec<String> {
    let mut out = Vec::new();
    let found = match dispatched(rpc) {
        Ok(f) => f,
        Err(e) => return vec![e],
    };
    let by_name: HashMap<&str, &MethodDoc> = d.methods.iter().map(|m| (m.name, m)).collect();
    for Route { method, handler, .. } in found {
        let Some(h) = handler else { continue };
        // a method with no row has no result text: every key it answers is missing
        let result = by_name.get(method.as_str()).map(|r| r.result).unwrap_or("");
        for (src, def) in defs_named(rpc, &h) {
            for key in ok_json_keys(body_of(src, def)) {
                if !has_word(result, &key) {
                    out.push(format!("`{method}` answers a map with the key `{key}`, which its result text does not name"));
                }
            }
        }
    }
    out
}

/// (d) The notifications sent are the documented ones.
fn check_notes(all: &[Src], d: &Docs) -> Vec<String> {
    let mut out = Vec::new();
    let sent = sent_notes(all);
    let docs: BTreeMap<&str, &NoteDoc> = d.notes.iter().map(|n| (n.name, n)).collect();
    let mut names: BTreeSet<&str> = BTreeSet::new();
    for s in &sent {
        if s.name.is_empty() {
            out.push(format!("a notify call ({}) names its notification with something other than one string literal, so the scan cannot see which it sends", s.place));
            continue;
        }
        names.insert(s.name.as_str());
        let Some(row) = docs.get(s.name.as_str()) else { continue };
        for k in &s.keys {
            let known = row.fields.iter().any(|f| f.name == k) || row.kinds.iter().any(|kd| kd.fields.iter().any(|f| f.name == k));
            if !known {
                out.push(format!("`{}` sends the key `{k}` ({}), which its row does not list as a field", s.name, s.place));
            }
        }
    }
    for n in &names {
        if !docs.contains_key(n) {
            let place = sent.iter().find(|s| s.name == *n).map(|s| s.place.as_str()).unwrap_or("");
            out.push(format!("the notification `{n}` is sent ({place}) but NOTIFICATIONS has no row for it"));
        }
    }
    for n in docs.keys() {
        if !names.contains(n) {
            out.push(format!("NOTIFICATIONS documents `{n}`, which no notify or notify_now sends"));
        }
    }
    out
}

/// (e) The `"kind": "x"` literals of the backend are the documented kinds.
fn check_kinds(all: &[Src], d: &Docs) -> Vec<String> {
    let mut out = Vec::new();
    let code = kind_literals(all);
    let docs: BTreeSet<&str> = d.notes.iter().flat_map(|n| n.kinds.iter().map(|k| k.kind)).collect();
    for (k, place) in &code {
        if !docs.contains(k.as_str()) {
            out.push(format!("the event kind `{k}` ({place}) is in the code but no notification documents it"));
        }
    }
    for k in &docs {
        if !code.contains_key(*k) {
            out.push(format!("the event kind `{k}` is documented but no `\"kind\": \"{k}\"` is in the code"));
        }
    }
    out
}

// ---------------------------------------------------------------------------
// The render
// ---------------------------------------------------------------------------

fn cell(s: &str) -> String {
    s.replace('|', "\\|")
}

/// One row of a table in the doc: each cell between pipes with a space on both
/// sides, an empty cell one space.
fn table_row(cells: &[&str]) -> String {
    let mut s = String::from("|");
    for c in cells {
        s.push(' ');
        if !c.is_empty() {
            s.push_str(c);
            s.push(' ');
        }
        s.push('|');
    }
    s.push('\n');
    s
}

/// The text of `docs/PROTOCOL.md` for these tables. Deterministic.
fn render_with(d: &Docs) -> String {
    let mut s = String::new();
    s.push_str("# jupynvim-core protocol\n\n");
    s.push_str("This file is generated from `core/src/rpc/mod.rs` and is not edited by hand. Regenerate it with `cd core && JUPYNVIM_WRITE_PROTOCOL=1 cargo test --release -p jupynvim-core protocol_doc`.\n\n");
    s.push_str(&format!("Protocol version: {}\n\n", super::PROTOCOL_VERSION));
    s.push_str("## Transport\n\n");
    s.push_str(d.transport.trim_end());
    s.push_str("\n\n## Methods\n\n");
    for group in table::GROUPS {
        s.push_str(&format!("### {group}\n\n"));
        for m in d.methods.iter().filter(|m| m.group == *group) {
            s.push_str(&format!("#### `{}`\n\n{}\n\n", m.name, m.doc.trim_end()));
            if m.params.is_empty() {
                s.push_str("No params.\n\n");
            } else {
                s.push_str("| param | type | required | meaning |\n|---|---|---|---|\n");
                for f in m.params {
                    s.push_str(&format!(
                        "| `{}` | {} | {} | {} |\n",
                        f.name,
                        f.ty,
                        if f.required { "yes" } else { "no" },
                        cell(f.doc)
                    ));
                }
                s.push('\n');
            }
            s.push_str(&format!("Result: {}\n\n", m.result.trim_end()));
        }
    }
    s.push_str("## Notifications\n\n");
    for n in d.notes {
        s.push_str(&format!("#### `{}`\n\n{}\n\n", n.name, n.doc.trim_end()));
        s.push_str("| field | type | meaning |\n|---|---|---|\n");
        for f in n.fields {
            let ty = if f.required { f.ty.to_string() } else { format!("{}, optional", f.ty) };
            s.push_str(&format!("| `{}` | {} | {} |\n", f.name, ty, cell(f.doc)));
        }
        s.push('\n');
        if !n.kinds.is_empty() {
            s.push_str("| kind | field | type | meaning |\n|---|---|---|---|\n");
            for k in n.kinds {
                let name = format!("`{}`", k.kind);
                s.push_str(&table_row(&[&name, if k.fields.is_empty() { "none" } else { "" }, "", &cell(k.doc)]));
                for f in k.fields {
                    let name = format!("`{}`", f.name);
                    let ty = if f.required { f.ty.to_string() } else { format!("{}, optional", f.ty) };
                    s.push_str(&table_row(&["", &name, &ty, &cell(f.doc)]));
                }
            }
            s.push('\n');
        }
    }
    while s.ends_with("\n\n") {
        s.pop();
    }
    s
}

fn render() -> String {
    render_with(&Docs::real())
}

// ---------------------------------------------------------------------------
// (i) Every row of the tables is in the doc, with its meaning
// ---------------------------------------------------------------------------

/// One table of the rendered text: the header's cells joined by ` | `, and the
/// rows under it (the separator line is not a row).
struct DocTable {
    header: String,
    rows: Vec<Vec<String>>,
}

/// One `#### ` section of the rendered text and the part (`## Methods`,
/// `## Notifications`) it sits in.
struct DocSection {
    part: String,
    name: String,
    tables: Vec<DocTable>,
}

/// The cells of a table row: cut at every `|` not preceded by a backslash, the
/// piece before the first `|` and an empty piece after the last dropped, each
/// cell trimmed (an empty cell is a one-space cell in the doc).
fn row_cells(line: &str) -> Vec<String> {
    let mut pieces: Vec<String> = vec![String::new()];
    let mut prev = '\0';
    for c in line.chars() {
        if c == '|' && prev != '\\' {
            pieces.push(String::new());
        } else if let Some(last) = pieces.last_mut() {
            last.push(c);
        }
        prev = c;
    }
    pieces.remove(0);
    if pieces.last().is_some_and(|p| p.trim().is_empty()) {
        pieces.pop();
    }
    pieces.iter().map(|p| p.trim().to_string()).collect()
}

fn is_separator(cells: &[String]) -> bool {
    !cells.is_empty() && cells.iter().all(|c| !c.is_empty() && c.chars().all(|ch| ch == '-' || ch == ':'))
}

/// The sections of the text: one at each line starting `#### `, ending at the
/// next line starting `#### `, `### ` or `## `. The tables of a section are
/// its runs of lines starting `|`.
fn doc_sections(text: &str) -> Vec<DocSection> {
    let mut out: Vec<DocSection> = Vec::new();
    let mut part = String::new();
    let mut open = false;
    let mut in_table = false;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("#### ") {
            out.push(DocSection { part: part.clone(), name: rest.trim().trim_matches('`').to_string(), tables: Vec::new() });
            open = true;
            in_table = false;
            continue;
        }
        if line.starts_with("### ") || line.starts_with("## ") {
            if let Some(rest) = line.strip_prefix("## ") {
                part = rest.trim().to_string();
            }
            open = false;
            in_table = false;
            continue;
        }
        if !open {
            continue;
        }
        let Some(section) = out.last_mut() else { continue };
        if !line.starts_with('|') {
            in_table = false;
            continue;
        }
        let cells = row_cells(line);
        if !in_table {
            section.tables.push(DocTable { header: cells.join(" | "), rows: Vec::new() });
            in_table = true;
        } else if let Some(t) = section.tables.last_mut() {
            if t.rows.is_empty() && is_separator(&cells) {
                // the line under the header
            } else {
                t.rows.push(cells);
            }
        }
    }
    out
}

/// The cell text the render writes for a doc string, as `row_cells` reads it.
fn cell_text(s: &str) -> String {
    cell(s).trim().to_string()
}

fn ty_text(f: &Field) -> String {
    if f.required { f.ty.to_string() } else { format!("{}, optional", f.ty) }
}

fn quoted(name: &str) -> String {
    format!("`{name}`")
}

/// The name a row opens with, without its backticks.
fn row_name(cells: &[String], at: usize) -> String {
    cells.get(at).map(|c| c.trim_matches('`').to_string()).unwrap_or_default()
}

/// `have` against `want`, each row by all its cells. Returns the indexes of the
/// rows of `want` that `have` lacks and of the rows of `have` that `want` does
/// not call for. A row of `have` that carries a missing row's name (the cell at
/// `key`) is that row done wrong: only the gap is reported, not an extra row.
fn diff_rows(want: &[Vec<String>], have: &[Vec<String>], key: usize) -> (Vec<usize>, Vec<usize>) {
    let mut used = vec![false; have.len()];
    let mut missing = Vec::new();
    for (i, w) in want.iter().enumerate() {
        match (0..have.len()).find(|&j| !used[j] && have[j] == *w) {
            Some(j) => used[j] = true,
            None => missing.push(i),
        }
    }
    for &i in &missing {
        if let Some(j) = (0..have.len()).find(|&j| !used[j] && have[j].get(key) == want[i].get(key)) {
            used[j] = true;
        }
    }
    let extra = (0..have.len()).filter(|&j| !used[j]).collect();
    (missing, extra)
}

/// The sections of `part` called `name`: `None` (reported) when there is none,
/// the first when there are several (the others reported).
fn the_section<'a>(sections: &'a [DocSection], part: &str, what: &str, name: &str, out: &mut Vec<String>) -> Option<&'a DocSection> {
    let mut found = sections.iter().filter(|s| s.part == part && s.name == name);
    let first = found.next();
    match first {
        None => out.push(format!("`{name}`: the doc has no section for the {what}")),
        Some(_) => {
            let more = found.count();
            if more > 0 {
                out.push(format!("`{name}`: the doc has {} sections for the {what}", more + 1));
            }
        }
    }
    first
}

/// The rows of the tables of `s` that have the header `header`, in order.
fn rows_headed(s: &DocSection, header: &str) -> Vec<Vec<String>> {
    s.tables.iter().filter(|t| t.header == header).flat_map(|t| t.rows.iter().cloned()).collect()
}

fn check_flat_rows(owner: &str, what: &str, fields: &[Field], want: Vec<Vec<String>>, have: Vec<Vec<String>>, out: &mut Vec<String>) {
    let (missing, extra) = diff_rows(&want, &have, 0);
    for i in missing {
        out.push(format!("`{owner}`: the {what} `{}` has no row with its type and meaning in the doc", fields[i].name));
    }
    for j in extra {
        out.push(format!("`{owner}`: the doc has a row for the {what} `{}`, which the tables do not have", row_name(&have[j], 0)));
    }
}

/// The kinds table of one notification: a row with a first cell opens a kind,
/// a row with none is a field of the kind above it.
fn check_kind_rows(owner: &str, kinds: &[KindDoc], have: &[&DocTable], out: &mut Vec<String>) {
    let mut blocks: Vec<(String, Vec<String>, Vec<Vec<String>>)> = Vec::new();
    let mut orphans: Vec<Vec<String>> = Vec::new();
    for t in have {
        let mut cur: Option<usize> = None;
        for row in &t.rows {
            if row.first().is_some_and(|c| !c.is_empty()) {
                blocks.push((row[0].clone(), row.clone(), Vec::new()));
                cur = Some(blocks.len() - 1);
            } else if let Some(i) = cur {
                blocks[i].2.push(row.clone());
            } else {
                orphans.push(row.clone());
            }
        }
    }
    let mut missing_fields: Vec<(String, Vec<String>, String)> = Vec::new();
    let mut extra_fields: Vec<(String, Vec<String>)> = Vec::new();
    for k in kinds {
        let key = quoted(k.kind);
        let want_fields: Vec<Vec<String>> =
            k.fields.iter().map(|f| vec![String::new(), quoted(f.name), ty_text(f), cell_text(f.doc)]).collect();
        let Some(b) = blocks.iter().find(|b| b.0 == key) else {
            out.push(format!("`{owner}`, kind `{}`: the doc has no row for the kind", k.kind));
            for f in k.fields {
                out.push(format!("`{owner}`, kind `{}`: the field `{}` has no row with its type and meaning in the doc", k.kind, f.name));
            }
            continue;
        };
        let again = blocks.iter().filter(|b| b.0 == key).count() - 1;
        if again > 0 {
            out.push(format!("`{owner}`, kind `{}`: the doc has {} more rows for the kind", k.kind, again));
        }
        let none = if k.fields.is_empty() { "none" } else { "" };
        let want_row = vec![key.clone(), none.to_string(), String::new(), cell_text(k.doc)];
        if b.1.len() != 4 {
            out.push(format!(
                "`{owner}`, kind `{}`: the row of the kind has {} cells, not the 4 of `kind | field | type | meaning`, so its fields cannot be read from it",
                k.kind,
                b.1.len()
            ));
            continue;
        }
        if b.1 != want_row {
            out.push(format!(
                "`{owner}`, kind `{}`: the row of the kind does not have its meaning (and `none` in the field cell exactly when it has no field) in the doc",
                k.kind
            ));
        }
        let (missing, extra) = diff_rows(&want_fields, &b.2, 1);
        for i in missing {
            missing_fields.push((k.kind.to_string(), want_fields[i].clone(), k.fields[i].name.to_string()));
        }
        for j in extra {
            extra_fields.push((k.kind.to_string(), b.2[j].clone()));
        }
    }
    // a field whose row sits under another kind is one gap, named once
    for (kind, want, name) in missing_fields {
        if let Some(at) = extra_fields.iter().position(|(other, have)| *other != kind && *have == want) {
            let (other, _) = extra_fields.remove(at);
            out.push(format!("`{owner}`, kind `{kind}`: the field `{name}` has its row under the kind `{other}`, not under its own"));
        } else {
            out.push(format!("`{owner}`, kind `{kind}`: the field `{name}` has no row with its type and meaning in the doc"));
        }
    }
    for (kind, have) in extra_fields {
        out.push(format!("`{owner}`, kind `{kind}`: the doc has a row for the field `{}`, which the kind does not have", row_name(&have, 1)));
    }
    for b in &blocks {
        if !kinds.iter().any(|k| quoted(k.kind) == b.0) {
            out.push(format!("`{owner}`: the doc has a row for the kind `{}`, which the tables do not have", row_name(&b.1, 0)));
        }
    }
    for o in &orphans {
        out.push(format!("`{owner}`: the doc has a field row (`{}`) above any kind row", row_name(o, 1)));
    }
}

/// (i) Every param of a method, every field of a notification, every event kind
/// and every field of a kind has its own row in the text, with its type and its
/// meaning, and the text has no such row the tables lack. Reads the rendered
/// text only (its `#### ` sections and their tables), never the render's code,
/// so a render that drops a meaning, a type or a row fails.
fn check_field_rows(d: &Docs, text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let sections = doc_sections(text);
    for m in d.methods {
        let Some(s) = the_section(&sections, "Methods", "method", m.name, &mut out) else { continue };
        let want: Vec<Vec<String>> = m
            .params
            .iter()
            .map(|f| vec![quoted(f.name), f.ty.to_string(), (if f.required { "yes" } else { "no" }).to_string(), cell_text(f.doc)])
            .collect();
        check_flat_rows(m.name, "param", m.params, want, rows_headed(s, "param | type | required | meaning"), &mut out);
    }
    for n in d.notes {
        let Some(s) = the_section(&sections, "Notifications", "notification", n.name, &mut out) else { continue };
        let want: Vec<Vec<String>> = n.fields.iter().map(|f| vec![quoted(f.name), ty_text(f), cell_text(f.doc)]).collect();
        check_flat_rows(n.name, "field", n.fields, want, rows_headed(s, "field | type | meaning"), &mut out);
        let kind_tables: Vec<&DocTable> = s.tables.iter().filter(|t| t.header == "kind | field | type | meaning").collect();
        check_kind_rows(n.name, n.kinds, &kind_tables, &mut out);
    }
    for s in &sections {
        let known = match s.part.as_str() {
            "Methods" => d.methods.iter().any(|m| m.name == s.name),
            "Notifications" => d.notes.iter().any(|n| n.name == s.name),
            _ => true,
        };
        if !known {
            out.push(format!("`{}`: the doc has a section under `{}` that the tables do not have", s.name, s.part));
        }
    }
    out
}

/// Where `a` and `b` first differ, for a failure message.
fn first_difference(expected: &str, found: &str) -> String {
    let (e, f): (Vec<&str>, Vec<&str>) = (expected.lines().collect(), found.lines().collect());
    for i in 0..e.len().max(f.len()) {
        if e.get(i) != f.get(i) {
            return format!(
                "line {}:\n  generated: {}\n  file:      {}",
                i + 1,
                e.get(i).unwrap_or(&"(the end)"),
                f.get(i).unwrap_or(&"(the end)")
            );
        }
    }
    "the line breaks at the end".to_string()
}

// ---------------------------------------------------------------------------
// The real sources
// ---------------------------------------------------------------------------

fn manifest_dir() -> PathBuf {
    std::env::var_os("CARGO_MANIFEST_DIR").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(env!("CARGO_MANIFEST_DIR")))
}

fn rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
    entries.sort();
    for p in entries {
        if p.is_dir() {
            rs_files(&p, out);
        } else if p.extension().is_some_and(|x| x == "rs") {
            out.push(p);
        }
    }
}

struct Code {
    /// core/src/rpc/*.rs: the dispatcher and the handlers.
    rpc: Vec<Src>,
    /// Every .rs of core/src (this file left out), the rpc ones too.
    all: Vec<Src>,
}

fn code() -> &'static Code {
    static CODE: OnceLock<Code> = OnceLock::new();
    CODE.get_or_init(|| {
        let root = manifest_dir().join("src");
        let mut files = Vec::new();
        rs_files(&root, &mut files);
        let mut rpc = Vec::new();
        let mut all = Vec::new();
        for f in files {
            let rel = f.strip_prefix(&root).unwrap_or(&f).to_string_lossy().replace('\\', "/");
            if rel == "rpc/protocol_doc.rs" {
                continue;
            }
            let text = std::fs::read_to_string(&f).unwrap_or_else(|e| panic!("read {}: {e}", f.display()));
            if rel.starts_with("rpc/") && !rel[4..].contains('/') {
                rpc.push(parse(&rel, &text));
            }
            all.push(parse(&rel, &text));
        }
        assert!(rpc.iter().any(|s| s.name == "rpc/mod.rs"), "core/src/rpc/mod.rs was not found under {}", root.display());
        Code { rpc, all }
    })
}

fn doc_path() -> PathBuf {
    manifest_dir().join("..").join("docs").join("PROTOCOL.md")
}

fn writing() -> bool {
    std::env::var("JUPYNVIM_WRITE_PROTOCOL").is_ok_and(|v| v == "1")
}

fn none(problems: Vec<String>) {
    assert!(problems.is_empty(), "{} problem(s):\n{}", problems.len(), problems.join("\n"));
}

#[cfg(test)]
mod tests {
    use super::*;

    // ----- the real tables against the real source -----

    #[test]
    fn the_tables_are_well_formed() {
        none(check_tables(&Docs::real()));
    }

    #[test]
    fn every_dispatched_method_has_its_row_and_every_row_its_arm() {
        none(check_methods(&code().rpc, &Docs::real()));
    }

    #[test]
    fn every_param_a_handler_reads_is_documented_and_the_other_way() {
        let c = code();
        if std::env::var("JUPYNVIM_PROTOCOL_SCAN").is_ok() {
            for (m, scan) in scan_methods(&c.rpc).expect("the scan runs") {
                println!("scan {m}: {}{}", scan.keys.iter().cloned().collect::<Vec<_>>().join(", "), if scan.loose.is_empty() { "" } else { "  (+ loose uses)" });
            }
        }
        none(check_params(&c.rpc, &Docs::real()));
    }

    #[test]
    fn every_result_key_a_handler_answers_is_in_the_result_text() {
        none(check_results(&code().rpc, &Docs::real()));
    }

    #[test]
    fn every_notification_sent_has_its_row_and_every_row_is_sent() {
        none(check_notes(&code().all, &Docs::real()));
    }

    #[test]
    fn every_event_kind_in_the_code_is_documented_and_the_other_way() {
        none(check_kinds(&code().all, &Docs::real()));
    }

    #[test]
    fn docs_protocol_md_is_the_render_of_the_tables() {
        let want = render();
        let path = doc_path();
        if writing() {
            std::fs::create_dir_all(path.parent().expect("docs dir")).expect("create docs/");
            std::fs::write(&path, &want).expect("write docs/PROTOCOL.md");
        }
        let have = std::fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("docs/PROTOCOL.md cannot be read ({e}); regenerate it with JUPYNVIM_WRITE_PROTOCOL=1"));
        assert!(
            have == want,
            "docs/PROTOCOL.md is not the render of the tables in core/src/rpc/mod.rs; regenerate it with \
             `cd core && JUPYNVIM_WRITE_PROTOCOL=1 cargo test --release -p jupynvim-core protocol_doc`. First difference at {}",
            first_difference(&want, &have)
        );
    }

    #[test]
    fn every_field_and_kind_shows_its_meaning_in_the_doc() {
        none(check_field_rows(&Docs::real(), &render()));
    }

    /// The doc's `Protocol version: N` line.
    fn doc_version(text: &str) -> Option<u64> {
        text.lines().find_map(|l| l.strip_prefix("Protocol version: ")).and_then(|n| n.trim().parse().ok())
    }

    #[tokio::test]
    async fn hello_answers_the_protocol_version_the_doc_names() {
        let server = super::super::Server::new();
        let got = server
            .clone()
            .dispatch("hello", rmpv::Value::Array(vec![rmpv::Value::Map(vec![])]))
            .await
            .expect("hello answers");
        let asked = got["protocol"].as_u64().expect("hello gives the protocol version");
        assert_eq!(asked, u64::from(super::super::PROTOCOL_VERSION), "hello and PROTOCOL_VERSION differ");
        // the committed doc (or, when it is being written, the render that writes it)
        let text = if writing() { render() } else { std::fs::read_to_string(doc_path()).unwrap_or_default() };
        assert_eq!(doc_version(&text), Some(asked), "docs/PROTOCOL.md has no `Protocol version: {asked}` line");
    }

    // ----- the self-tests: each check fails on a gap planted in made-up sources -----

    const fn f(name: &'static str, ty: &'static str, required: bool, doc: &'static str) -> Field {
        Field { name, ty, required, doc }
    }

    const fn row(name: &'static str, params: &'static [Field], result: &'static str) -> MethodDoc {
        MethodDoc { name, group: "Connection", doc: "A made-up method.", params, result }
    }

    const HELLO_TRANSPORT: &str = "The reader handles widget_update and widget_custom in arrival order.";

    fn docs<'a>(methods: &'a [MethodDoc], notes: &'a [NoteDoc], unscanned: &'a [Unscanned]) -> Docs<'a> {
        Docs { methods, notes, unscanned, transport: HELLO_TRANSPORT }
    }

    const MOD: &str = r#"
        const READER_METHODS: &[&str] = &["widget_update"];
        impl Server {
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                let p = params_json(&params);
                match method {
                    "ping" => Ok(json!("pong")),
                    "alpha" => self.alpha(p).await,
                    "beta" | "gamma" => self.beta(p),
                    // "ghost" => self.ghost(p),
                    "delta" => {
                        self.delta(p)
                    }
                    // an arm that reads the params itself, with no handler fn
                    "epsilon" => match p.get("inline_key") {
                        Some(_) => Ok(json!({})),
                        None => Err(anyhow!("inline_key required")),
                    },
                    other => Err(anyhow!("unknown method '{other}'")),
                }
            }
        }
    "#;

    const HANDLERS: &str = r#"
        impl Server {
            async fn alpha(&self, p: Json) -> Result<Json> {
                let a = p.get("one").and_then(|v| v.as_str());
                let b = p["two"].as_u64();
                let c = p.pointer("/three/inner");
                Ok(json!({ "ok": true, "size": 1 }))
            }
            fn beta(&self, p: Json) -> Result<Json> { self.shared(&p); Ok(json!({})) }
            fn shared(&self, q: &Json) { let _ = q.get("four"); self.deeper(q); }
            fn deeper(&self, r: &Json) { let _ = r.get("five"); }
            fn delta(&self, p: Json) -> Result<Json> {
                let path = arg_path(&p, "six")?;
                let id = str_field(p, "seven")?;
                Ok(json!({ "kernel": 1 }))
            }
            fn widget_update(self: &Arc<Self>, p: Json, buffers: Vec<Bytes>) -> Result<Json> {
                let sid = str_field(&p, "session_id")?;
                Ok(json!({ "msg_id": 1 }))
            }
        }
        #[cfg(test)]
        mod tests {
            fn alpha(p: Json) { p.get("hidden_in_tests"); }
        }
    "#;

    fn rpc() -> Vec<Src> {
        vec![parse("rpc/mod.rs", MOD), parse("rpc/handlers.rs", HANDLERS)]
    }

    const ALPHA_PARAMS: &[Field] = &[
        f("one", "string", true, "x"),
        f("two", "integer", true, "x"),
        f("three", "map", false, "x"),
    ];
    const BETA_PARAMS: &[Field] = &[f("four", "string", true, "x"), f("five", "string", true, "x")];
    const DELTA_PARAMS: &[Field] = &[f("six", "string", true, "x"), f("seven", "string", true, "x")];
    const EPSILON_PARAMS: &[Field] = &[f("inline_key", "string", true, "x")];
    const WIDGET_PARAMS: &[Field] = &[f("session_id", "string", true, "x"), f("buffers", "array", false, "x")];

    /// Rows that match the made-up sources exactly.
    fn good_methods() -> Vec<MethodDoc> {
        vec![
            row("ping", &[], "pong"),
            row("alpha", ALPHA_PARAMS, "A map with ok and size."),
            row("beta", BETA_PARAMS, "An empty map."),
            row("gamma", BETA_PARAMS, "An empty map."),
            row("delta", DELTA_PARAMS, "A map with kernel."),
            row("epsilon", EPSILON_PARAMS, "An empty map."),
            row("widget_update", WIDGET_PARAMS, "A map with msg_id."),
        ]
    }

    const WIDGET_UNSCANNED: &[Unscanned] = &[("widget_update", "buffers", "taken out of the params by the reader")];

    fn with_methods<R>(methods: Vec<MethodDoc>, unscanned: &[Unscanned], run: impl FnOnce(&Docs) -> R) -> R {
        run(&docs(&methods, &[], unscanned))
    }

    fn any_mentions(problems: &[String], needle: &str) -> bool {
        problems.iter().any(|p| p.contains(needle))
    }

    #[test]
    fn selftest_made_up_sources_that_match_pass_every_method_check() {
        let rpc = rpc();
        with_methods(good_methods(), WIDGET_UNSCANNED, |d| {
            assert_eq!(check_methods(&rpc, d), Vec::<String>::new());
            assert_eq!(check_params(&rpc, d), Vec::<String>::new());
            assert_eq!(check_results(&rpc, d), Vec::<String>::new());
        });
    }

    #[test]
    fn selftest_a_an_arm_with_no_row_and_a_row_with_no_arm_fail() {
        let rpc = rpc();
        let mut methods = good_methods();
        methods.retain(|m| m.name != "gamma");
        methods.push(row("phantom", &[], "x"));
        let p = with_methods(methods, WIDGET_UNSCANNED, |d| check_methods(&rpc, d));
        assert!(any_mentions(&p, "`gamma` is dispatched but METHODS has no row"), "{p:?}");
        assert!(any_mentions(&p, "documents `phantom`, which has no dispatch arm"), "{p:?}");
    }

    #[test]
    fn selftest_a_method_named_twice_or_a_reader_method_with_no_fn_fails() {
        let mod_src = r#"
            const READER_METHODS: &[&str] = &["widget_update", "ghost_reader"];
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                match method { "alpha" => self.alpha(p), "alpha" => self.alpha(p), other => Err(e) }
            }
        "#;
        let rpc = vec![parse("rpc/mod.rs", mod_src), parse("rpc/handlers.rs", HANDLERS)];
        let p = with_methods(good_methods(), WIDGET_UNSCANNED, |d| check_methods(&rpc, d));
        assert!(any_mentions(&p, "`alpha` is answered 2 times"), "{p:?}");
        assert!(any_mentions(&p, "`ghost_reader`, which is no fn"), "{p:?}");
        assert!(any_mentions(&p, "does not name the reader method `ghost_reader`"), "{p:?}");
    }

    #[test]
    fn selftest_a_string_or_comment_with_an_arrow_is_no_arm() {
        // "ghost" is in a comment, and `"inside" => 1` is the text of a string
        let src = r##"
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                let _ = "inside\" => self.inside(p)";
                let _raw = r#"also "raw" => self.raw(p)"#;
                /* "block" => self.block(p), */
                match method {
                    "real" => self.real(p), // "tail" => self.tail(p),
                    other => Err(e),
                }
            }
        "##;
        let (_, arms) = dispatch_arms(&[parse("rpc/mod.rs", src)]).expect("an arm list");
        let names: Vec<&str> = arms.iter().flat_map(|a| a.names.iter().map(String::as_str)).collect();
        assert_eq!(names, vec!["real"]);
        assert_eq!(arms[0].handler.as_deref(), Some("real"));
    }

    #[test]
    fn selftest_b_a_key_read_directly_through_a_helper_arg_path_or_str_field_must_be_documented() {
        let rpc = rpc();
        let scans: BTreeMap<String, BTreeSet<String>> =
            scan_methods(&rpc).expect("a scan").into_iter().map(|(m, s)| (m, s.keys)).collect();
        let keys = |m: &str| scans[m].iter().map(String::as_str).collect::<Vec<_>>();
        assert_eq!(keys("alpha"), vec!["one", "three", "two"], "p.get, p[..] and p.pointer, and no read of a cfg(test) item");
        assert_eq!(keys("beta"), vec!["five", "four"], "a helper and the helper that one calls");
        assert_eq!(keys("delta"), vec!["seven", "six"], "arg_path(&p, ..) and str_field(p, ..)");
        assert_eq!(keys("epsilon"), vec!["inline_key"], "an arm that reads the params itself");
        // every one of them, dropped from the rows, is a failure
        for (method, key) in [("alpha", "one"), ("alpha", "two"), ("alpha", "three"), ("beta", "four"), ("beta", "five"), ("delta", "six"), ("delta", "seven"), ("epsilon", "inline_key")] {
            let mut methods = good_methods();
            let at = methods.iter().position(|m| m.name == method).expect("a row");
            let kept: Vec<Field> = methods[at]
                .params
                .iter()
                .filter(|x| x.name != key)
                .map(|x| f(x.name, x.ty, x.required, x.doc))
                .collect();
            methods[at].params = Box::leak(kept.into_boxed_slice());
            let p = with_methods(methods, WIDGET_UNSCANNED, |d| check_params(&rpc, d));
            assert!(any_mentions(&p, &format!("`{method}` reads the param `{key}`, which its row does not document")), "{method} {key}: {p:?}");
        }
    }

    #[test]
    fn selftest_b_a_documented_param_no_handler_reads_fails() {
        let rpc = rpc();
        const EXTRA: &[Field] = &[f("one", "string", true, "x"), f("two", "integer", true, "x"), f("three", "map", false, "x"), f("never", "string", false, "x")];
        let mut methods = good_methods();
        methods.iter_mut().find(|m| m.name == "alpha").expect("a row").params = EXTRA;
        let p = with_methods(methods, WIDGET_UNSCANNED, |d| check_params(&rpc, d));
        assert!(any_mentions(&p, "`alpha` documents the param `never`, which no handler reads"), "{p:?}");
    }

    #[test]
    fn selftest_b_a_stale_or_misplaced_unscanned_entry_fails() {
        let rpc = rpc();
        // `session_id` is read, so listing it is stale; `buffers` of a row without it, and a missing method, are misplaced
        const STALE: &[Unscanned] = &[
            ("widget_update", "buffers", "taken out by the reader"),
            ("widget_update", "session_id", "no reason is needed to be wrong"),
            ("alpha", "buffers", "alpha does not document it"),
            ("nobody", "x", "no such method"),
        ];
        let p = with_methods(good_methods(), STALE, |d| check_params(&rpc, d));
        assert!(any_mentions(&p, "`widget_update`: the scan sees the param `session_id`, so its UNSCANNED entry is stale"), "{p:?}");
        assert!(any_mentions(&p, "UNSCANNED names `buffers` of `alpha`"), "{p:?}");
        assert!(any_mentions(&p, "UNSCANNED names the method `nobody`"), "{p:?}");
        // and without its entry the unread `buffers` is a documented param no handler reads
        let p = with_methods(good_methods(), &[], |d| check_params(&rpc, d));
        assert!(any_mentions(&p, "`widget_update` documents the param `buffers`"), "{p:?}");
    }

    #[test]
    fn selftest_b_a_read_through_a_variable_needs_an_unscanned_entry() {
        let src = r#"
            impl Server {
                fn dynamic(&self, p: Json) -> Result<Json> { let k = "x"; let v = p.get(k); let all = p.as_object(); Ok(json!({})) }
                fn escapes(&self, p: Json) -> Result<Json> { other_crate::take(p); Ok(json!({})) }
            }
        "#;
        let mod_src = r#"
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                match method { "dynamic" => self.dynamic(p), "escapes" => self.escapes(p), other => Err(e) }
            }
        "#;
        let rpc = vec![parse("rpc/mod.rs", mod_src), parse("rpc/h.rs", src)];
        let methods = vec![row("dynamic", &[], "x"), row("escapes", &[], "x")];
        let p = check_params(&rpc, &docs(&methods, &[], &[]));
        assert!(any_mentions(&p, "`dynamic` reads its params in a way the scan cannot follow"), "{p:?}");
        assert!(any_mentions(&p, "`p.get(..)` with a key that is not one string"), "{p:?}");
        assert!(any_mentions(&p, "`p` is used in a way the scan does not follow"), "{p:?}");
        assert!(any_mentions(&p, "`escapes` reads its params in a way the scan cannot follow"), "{p:?}");
        assert!(any_mentions(&p, "passed to `take`, which is no fn of core/src/rpc"), "{p:?}");
        // an UNSCANNED entry for the method settles it
        const DYN: &[Field] = &[f("k", "string", false, "x")];
        let methods = vec![row("dynamic", DYN, "x"), row("escapes", &[], "x")];
        const LISTED: &[Unscanned] = &[("dynamic", "k", "the key is a variable")];
        let p = check_params(&rpc, &docs(&methods, &[], LISTED));
        assert!(!any_mentions(&p, "`dynamic`"), "{p:?}");
    }

    #[test]
    fn selftest_b_p_passed_where_the_callee_has_no_parameter_needs_an_entry() {
        let src = r#"
            impl Server {
                fn takes(&self, q: &Json) { let _ = q.get("hidden"); }
                fn misplaced(&self, p: Json) -> Result<Json> { self.takes(HashMap::<A, B>::new(), &p); Ok(json!({})) }
            }
        "#;
        let mod_src = r#"
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                match method { "misplaced" => self.misplaced(p), other => Err(e) }
            }
        "#;
        let rpc = vec![parse("rpc/mod.rs", mod_src), parse("rpc/h.rs", src)];
        let methods = vec![row("misplaced", &[], "x")];
        let p = check_params(&rpc, &docs(&methods, &[], &[]));
        assert!(any_mentions(&p, "is argument 2 of `takes`, which has no parameter there"), "{p:?}");
    }

    #[test]
    fn selftest_b_a_local_named_p_hides_the_params_until_its_scope_ends() {
        let src = r#"
            impl Server {
                fn shadows(&self, p: Json) -> Result<Json> {
                    let v: Vec<String> = items.iter().map(|p| p.to_string_lossy().to_string()).collect();
                    for p in more { p.push(1); }
                    { let mut p = lock(); p.push(2); }
                    let real = p.get("real");
                    Ok(json!({}))
                }
            }
        "#;
        let mod_src = r#"
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                match method { "shadows" => self.shadows(p), other => Err(e) }
            }
        "#;
        let rpc = vec![parse("rpc/mod.rs", mod_src), parse("rpc/h.rs", src)];
        let scans = scan_methods(&rpc).expect("a scan");
        let scan = &scans.iter().find(|(m, _)| m == "shadows").expect("a method").1;
        assert_eq!(scan.keys.iter().cloned().collect::<Vec<_>>(), vec!["real".to_string()]);
        assert!(scan.loose.is_empty(), "{:?}", scan.loose);
    }

    #[test]
    fn selftest_b_and_c_name_what_a_method_with_no_row_reads_and_answers() {
        let rpc = rpc();
        let mut methods = good_methods();
        methods.retain(|m| m.name != "alpha");
        let p = with_methods(methods.clone(), WIDGET_UNSCANNED, |d| check_params(&rpc, d));
        for key in ["one", "two", "three"] {
            assert!(any_mentions(&p, &format!("`alpha` reads the param `{key}`, and it has no row")), "{key}: {p:?}");
        }
        let p = with_methods(methods, WIDGET_UNSCANNED, |d| check_results(&rpc, d));
        assert!(any_mentions(&p, "`alpha` answers a map with the key `ok`"), "{p:?}");
        assert!(any_mentions(&p, "`alpha` answers a map with the key `size`"), "{p:?}");
    }

    #[test]
    fn selftest_c_a_result_key_missing_from_the_text_fails() {
        let rpc = rpc();
        let mut methods = good_methods();
        methods.iter_mut().find(|m| m.name == "alpha").expect("a row").result = "A map with ok.";
        let p = with_methods(methods, WIDGET_UNSCANNED, |d| check_results(&rpc, d));
        assert!(any_mentions(&p, "`alpha` answers a map with the key `size`"), "{p:?}");
        assert!(!any_mentions(&p, "`ok`"), "a word of the text is enough: {p:?}");
        // a key is a whole word: `sizes` does not name `size`
        let mut methods = good_methods();
        methods.iter_mut().find(|m| m.name == "alpha").expect("a row").result = "A map with ok and sizes.";
        let p = with_methods(methods, WIDGET_UNSCANNED, |d| check_results(&rpc, d));
        assert!(any_mentions(&p, "the key `size`"), "{p:?}");
    }

    const SENDER: &str = r#"
        impl Server {
            async fn go(&self) {
                self.notify("seen_event", json!({ "id": 1, "extra": 2 })).await;
                self.notify_now("also_seen", super::json_to_mp(&note));
                self.notify(name_var, json!({}));
                let kind = json!({ "kind": "alpha", "x": 1 });
                let nested = json!({ "event": { "kind": "beta" } });
            }
        }
        #[cfg(test)]
        mod tests { fn t() { s.notify_now("only_in_tests", x); let k = json!({ "kind": "gamma" }); } }
    "#;

    const FIELDS: &[Field] = &[f("id", "integer", true, "x"), f("event", "map", true, "x")];
    const ALPHA_KIND: &[KindDoc] = &[
        KindDoc { kind: "alpha", doc: "x", fields: &[f("x", "integer", true, "x")] },
        KindDoc { kind: "beta", doc: "x", fields: &[] },
    ];

    fn notes() -> Vec<NoteDoc> {
        vec![
            NoteDoc { name: "seen_event", doc: "x", fields: FIELDS, kinds: ALPHA_KIND },
            NoteDoc { name: "also_seen", doc: "x", fields: FIELDS, kinds: &[] },
        ]
    }

    #[test]
    fn selftest_d_an_unsent_an_undocumented_notification_and_a_stray_key_fail() {
        let all = vec![parse("rpc/send.rs", SENDER)];
        // the rows match, except the payload key `extra`
        let p = check_notes(&all, &docs(&[], &notes(), &[]));
        assert_eq!(p.len(), 2, "{p:?}");
        assert!(any_mentions(&p, "`seen_event` sends the key `extra`"), "{p:?}");
        // a notify whose name is not one literal cannot be seen: the definitions of notify are no calls
        assert!(any_mentions(&p, "names its notification with something other than one string literal"), "{p:?}");
        // an undocumented one (also_seen dropped) and an unsent one (phantom added)
        let mut rows = notes();
        rows.retain(|n| n.name != "also_seen");
        rows.push(NoteDoc { name: "phantom", doc: "x", fields: FIELDS, kinds: &[] });
        let p = check_notes(&all, &docs(&[], &rows, &[]));
        assert!(any_mentions(&p, "the notification `also_seen` is sent"), "{p:?}");
        assert!(any_mentions(&p, "documents `phantom`, which no notify or notify_now sends"), "{p:?}");
        // a notify of a cfg(test) item is not the backend's
        assert!(!any_mentions(&p, "only_in_tests"), "{p:?}");
    }

    #[test]
    fn selftest_d_a_notify_verbatim_is_a_notification_sent() {
        let src = r#"
            impl Server {
                async fn go(&self) {
                    self.notify_verbatim("verb_note", json!({ "id": 1, "stray": 2 })).await;
                }
                async fn notify_verbatim(&self, method: &str, params: Json) {
                    self.notify_mp(method, json_to_mp_verbatim(&params)).await;
                }
            }
        "#;
        let all = vec![parse("rpc/send.rs", src)];
        let rows = vec![NoteDoc { name: "verb_note", doc: "x", fields: FIELDS, kinds: &[] }];
        // documented: only its stray payload key is a problem, and its own definition is no call
        let p = check_notes(&all, &docs(&[], &rows, &[]));
        assert_eq!(p.len(), 1, "{p:?}");
        assert!(any_mentions(&p, "`verb_note` sends the key `stray`"), "{p:?}");
        // undocumented: it is sent and has no row
        let p = check_notes(&all, &docs(&[], &[], &[]));
        assert!(any_mentions(&p, "the notification `verb_note` is sent"), "{p:?}");
    }

    /// The methods whose answer is built as msgpack (`fn answer`'s arms) and a
    /// method `fn dispatch` takes by an `if method == "name"` are methods, read
    /// through their handler fns.
    const ROUTED: &str = r#"
        impl Server {
            async fn answer(self: Arc<Self>, method: &str, params: Mp) -> Result<Mp> {
                match method {
                    "opened" => self.opened(params_json(&params)).await,
                    _ => self.dispatch(method, params).await.map(|v| answer_to_mp(method, &v)),
                }
            }
            async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
                if method == "raw_write" {
                    return self.raw_write(&params).await;
                }
                let p = params_json(&params);
                match method {
                    "ping" => Ok(json!("pong")),
                    other => Err(anyhow!("unknown method '{other}'")),
                }
            }
            async fn opened(self: Arc<Self>, p: Json) -> Result<Mp> {
                self.open_more(p);
                Ok(Mp::Nil)
            }
            fn open_more(&self, q: Json) { let _ = q.get("where"); }
            async fn raw_write(&self, params: &Mp) -> Result<Json> { Ok(json!({ "bytes": 1 })) }
        }
    "#;

    #[test]
    fn selftest_a_answer_arms_and_if_routes_are_methods_read_through_their_handlers() {
        let rpc = vec![parse("rpc/mod.rs", ROUTED)];
        const WHERE: &[Field] = &[f("where", "string", true, "x")];
        const DATA: &[Field] = &[f("data", "binary", true, "x")];
        let good = || vec![row("ping", &[], "pong"), row("opened", WHERE, "nil"), row("raw_write", DATA, "A map with bytes.")];
        const RAW: &[Unscanned] = &[("raw_write", "data", "taken as msgpack")];
        with_methods(good(), RAW, |d| {
            assert_eq!(check_methods(&rpc, d), Vec::<String>::new());
            assert_eq!(check_params(&rpc, d), Vec::<String>::new());
            assert_eq!(check_results(&rpc, d), Vec::<String>::new());
        });
        // each route with no row, and a param of the answer's handler that its row does not name
        let mut methods = good();
        methods.retain(|m| m.name == "ping");
        let p = with_methods(methods, &[], |d| check_methods(&rpc, d));
        assert!(any_mentions(&p, "`opened` is dispatched but METHODS has no row"), "{p:?}");
        assert!(any_mentions(&p, "`raw_write` is dispatched but METHODS has no row"), "{p:?}");
        let mut methods = good();
        methods[1] = row("opened", &[], "nil");
        let p = with_methods(methods, RAW, |d| check_params(&rpc, d));
        assert!(any_mentions(&p, "`opened` reads the param `where`, which its row does not document"), "{p:?}");
        // the answer of the `if` route names a key its result text does not
        let mut methods = good();
        methods[2] = row("raw_write", DATA, "A map.");
        let p = with_methods(methods, RAW, |d| check_results(&rpc, d));
        assert!(any_mentions(&p, "`raw_write` answers a map with the key `bytes`"), "{p:?}");
    }

    #[test]
    fn selftest_e_an_undocumented_kind_and_a_documented_kind_never_in_the_code_fail() {
        let all = vec![parse("rpc/send.rs", SENDER)];
        let p = check_kinds(&all, &docs(&[], &notes(), &[]));
        assert_eq!(p, Vec::<String>::new(), "alpha and beta are in the code, gamma is under cfg(test)");
        let mut rows = notes();
        rows[0].kinds = &ALPHA_KIND[..1];
        let p = check_kinds(&all, &docs(&[], &rows, &[]));
        assert!(any_mentions(&p, "the event kind `beta`"), "{p:?}");
        const GHOST: &[KindDoc] = &[KindDoc { kind: "ghost", doc: "x", fields: &[] }];
        rows[1].kinds = GHOST;
        let p = check_kinds(&all, &docs(&[], &rows, &[]));
        assert!(any_mentions(&p, "the event kind `ghost` is documented but no"), "{p:?}");
    }

    #[test]
    fn selftest_f_the_render_is_deterministic_and_a_difference_is_found() {
        let methods = good_methods();
        let notes = notes();
        let d = docs(&methods, &notes, &[]);
        let one = render_with(&d);
        assert_eq!(one, render_with(&d));
        assert!(one.starts_with("# jupynvim-core protocol\n\n"), "{one}");
        assert!(one.contains(&format!("\nProtocol version: {}\n", super::super::PROTOCOL_VERSION)), "{one}");
        assert!(one.contains("### Connection\n\n#### `ping`\n\nA made-up method.\n\nNo params.\n\nResult: pong\n"), "{one}");
        assert!(one.contains("| param | type | required | meaning |\n|---|---|---|---|\n| `one` | string | yes | x |"), "{one}");
        assert!(
            one.contains(
                "| kind | field | type | meaning |\n|---|---|---|---|\n| `alpha` | | | x |\n| | `x` | integer | x |\n| `beta` | none | | x |\n\n#### `also_seen`"
            ),
            "{one}"
        );
        assert!(one.ends_with("|\n"), "one newline at the end");
        let other = one.replace("pong", "pang");
        assert!(first_difference(&one, &other).starts_with("line "), "a changed line is named");
        assert_ne!(one, other);
        // a pipe in a cell is escaped, a dash is caught
        const PIPE: &[Field] = &[f("a", "string", true, "x | y")];
        let rows = [row("p", PIPE, "r")];
        assert!(render_with(&docs(&rows, &[], &[])).contains("| x \\| y |"));
        const DASH: &[Field] = &[f("a", "string", true, "x \u{2014} y")];
        let rows = [row("p", DASH, "r")];
        assert!(any_mentions(&check_tables(&docs(&rows, &[], &[])), "em or en dash"));
    }

    #[test]
    fn selftest_g_the_doc_version_line_is_read() {
        assert_eq!(doc_version("a\nProtocol version: 7\nb"), Some(7));
        assert_eq!(doc_version("Protocol version: x"), None);
        assert_eq!(doc_version(&render_with(&docs(&[], &[], &[]))), Some(u64::from(super::super::PROTOCOL_VERSION)));
    }

    // ----- (i): a row missing from the text, or without its meaning, is found -----

    const I_PARAMS: &[Field] = &[f("count", "integer", true, "How many times, 1 or more."), f("tag", "string", false, "A label (a | b).")];
    const I_FIELDS: &[Field] = &[f("session_id", "string", true, "The session's id."), f("extra", "map", false, "Anything else.")];
    const I_PLAIN_FIELDS: &[Field] = &[f("note", "string", true, "The plain note.")];
    const I_KINDS: &[KindDoc] = &[
        KindDoc {
            kind: "alpha",
            doc: "The alpha meaning.",
            fields: &[f("x", "integer", true, "The x value."), f("y", "string", false, "The y value, when given.")],
        },
        KindDoc { kind: "beta", doc: "The beta meaning.", fields: &[] },
    ];

    fn i_methods() -> Vec<MethodDoc> {
        vec![row("mm", I_PARAMS, "r"), row("noparams", &[], "r")]
    }

    fn i_notes() -> Vec<NoteDoc> {
        vec![
            NoteDoc { name: "nn", doc: "A made-up notification.", fields: I_FIELDS, kinds: I_KINDS },
            NoteDoc { name: "plain", doc: "One with no kinds.", fields: I_PLAIN_FIELDS, kinds: &[] },
        ]
    }

    /// `text` with the one place `old` reads changed to `new`.
    fn plant(text: &str, old: &str, new: &str) -> String {
        assert_eq!(text.matches(old).count(), 1, "`{old}` is not once in the text:\n{text}");
        text.replacen(old, new, 1)
    }

    /// `text` without the `#### ` section called `name`.
    fn cut_section(text: &str, name: &str) -> String {
        let head = format!("#### `{name}`");
        let mut out = String::new();
        let mut cutting = false;
        for line in text.lines() {
            if line == head {
                cutting = true;
                continue;
            }
            if cutting && (line.starts_with("#### ") || line.starts_with("### ") || line.starts_with("## ")) {
                cutting = false;
            }
            if !cutting {
                out.push_str(line);
                out.push('\n');
            }
        }
        out
    }

    /// The check on `text` finds exactly one problem, and it names `needle`.
    fn one_gap(d: &Docs, text: &str, needle: &str) {
        let p = check_field_rows(d, text);
        assert_eq!(p.len(), 1, "{p:?}");
        assert!(p[0].contains(needle), "{p:?} does not name `{needle}`");
    }

    const ALPHA_ROWS: &str = "| `alpha` | | | The alpha meaning. |\n| | `x` | integer | The x value. |\n| | `y` | string, optional | The y value, when given. |\n";
    const X_ROW: &str = "| | `x` | integer | The x value. |\n";
    const BETA_ROW: &str = "| `beta` | none | | The beta meaning. |\n";
    const TAG_ROW: &str = "| `tag` | string | no | A label (a \\| b). |\n";
    const GHOST: &str = "| | `ghost` | string | Not a field. |\n";

    #[test]
    fn selftest_i_a_meaning_missing_from_the_doc_fails() {
        let (methods, notes) = (i_methods(), i_notes());
        let d = docs(&methods, &notes, &[]);
        let text = render_with(&d);
        assert_eq!(check_field_rows(&d, &text), Vec::<String>::new(), "the render of made-up tables passes:\n{text}");
        // the rows the render writes, in R2b's layout
        assert!(text.contains(ALPHA_ROWS) && text.contains(BETA_ROW) && text.contains(TAG_ROW), "{text}");

        // F5, event-kind fields: a kind field's meaning, type or optional mark missing
        one_gap(&d, &plant(&text, X_ROW, "| | `x` | integer | |\n"), "kind `alpha`: the field `x`");
        one_gap(&d, &plant(&text, X_ROW, "| | `x` | string | The x value. |\n"), "kind `alpha`: the field `x`");
        one_gap(&d, &plant(&text, "| | `y` | string, optional |", "| | `y` | string |"), "kind `alpha`: the field `y`");
        // T2's one row for the kind, in place of its R2b rows
        let t2_row = "| `alpha` | `x` (integer), `y` (string, optional) | The alpha meaning. |\n";
        one_gap(&d, &plant(&text, ALPHA_ROWS, t2_row), "kind `alpha`: the row of the kind has 3 cells");
        // the field row under another kind's row, a field row of a kind that has none, a field the kind lacks
        let moved = plant(&plant(&text, X_ROW, ""), BETA_ROW, &format!("{BETA_ROW}{X_ROW}"));
        one_gap(&d, &moved, "kind `alpha`: the field `x` has its row under the kind `beta`");
        one_gap(&d, &plant(&text, X_ROW, &format!("{X_ROW}{GHOST}")), "kind `alpha`: the doc has a row for the field `ghost`");
        one_gap(&d, &plant(&text, BETA_ROW, &format!("{BETA_ROW}{GHOST}")), "kind `beta`: the doc has a row for the field `ghost`");
        // the kind's own row: its meaning, the `none` mark both ways, no row, a row the tables lack, a second row
        one_gap(&d, &plant(&text, "| `alpha` | | | The alpha meaning. |", "| `alpha` | | | |"), "kind `alpha`: the row of the kind does not have its meaning");
        one_gap(&d, &plant(&text, BETA_ROW, "| `beta` | none | | |\n"), "kind `beta`: the row of the kind does not have its meaning");
        one_gap(&d, &plant(&text, BETA_ROW, "| `beta` | | | The beta meaning. |\n"), "kind `beta`: the row of the kind does not have its meaning");
        one_gap(&d, &plant(&text, "| `alpha` | | |", "| `alpha` | none | |"), "kind `alpha`: the row of the kind does not have its meaning");
        one_gap(&d, &plant(&text, BETA_ROW, ""), "kind `beta`: the doc has no row for the kind");
        one_gap(&d, &plant(&text, BETA_ROW, &format!("{BETA_ROW}| `gamma` | none | | Not a kind. |\n")), "the kind `gamma`, which the tables do not have");
        one_gap(&d, &plant(&text, BETA_ROW, &format!("{BETA_ROW}{BETA_ROW}")), "kind `beta`: the doc has 1 more rows for the kind");
        // the first kind's row gone: its row and its two fields are gaps, and its field rows are above any kind row
        let p = check_field_rows(&d, &plant(&text, "| `alpha` | | | The alpha meaning. |\n", ""));
        assert_eq!(p.len(), 5, "{p:?}");
        assert_eq!(p.iter().filter(|m| m.contains("above any kind row")).count(), 2, "{p:?}");
        assert!(p.iter().any(|m| m.contains("kind `alpha`: the doc has no row for the kind")), "{p:?}");
        // the whole table in T2's layout: each kind and each kind field is a gap
        let t2_table = "| kind | fields | meaning |\n|---|---|---|\n| `alpha` | `x` (integer), `y` (string, optional) | The alpha meaning. |\n| `beta` | none | The beta meaning. |\n";
        let r2b_table = format!("| kind | field | type | meaning |\n|---|---|---|---|\n{ALPHA_ROWS}{BETA_ROW}");
        let p = check_field_rows(&d, &plant(&text, &r2b_table, t2_table));
        assert_eq!(p.len(), 4, "{p:?}");
        for needle in ["kind `alpha`: the doc has no row", "field `x`", "field `y`", "kind `beta`: the doc has no row"] {
            assert!(p.iter().any(|m| m.contains(needle)), "{p:?} does not name `{needle}`");
        }

        // F5, method params: the meaning, the type, the required mark, no row, a row the method lacks
        one_gap(&d, &plant(&text, "| `count` | integer | yes | How many times, 1 or more. |", "| `count` | integer | yes | |"), "`mm`: the param `count`");
        one_gap(&d, &plant(&text, "| `count` | integer | yes |", "| `count` | string | yes |"), "`mm`: the param `count`");
        one_gap(&d, &plant(&text, "| `tag` | string | no |", "| `tag` | string | yes |"), "`mm`: the param `tag`");
        one_gap(&d, &plant(&text, TAG_ROW, ""), "`mm`: the param `tag` has no row");
        one_gap(&d, &plant(&text, TAG_ROW, &format!("{TAG_ROW}| `ghost` | string | no | Not a param. |\n")), "`mm`: the doc has a row for the param `ghost`");
        // a pipe in a meaning is escaped in the render; an unescaped one would split the cell
        one_gap(&d, &plant(&text, "(a \\| b)", "(a | b)"), "`mm`: the param `tag`");
        // a method with no param has no table, and a table it does not call for is reported
        let none_row = "#### `noparams`\n\nA made-up method.\n\nNo params.\n";
        assert!(text.contains(none_row), "{text}");
        let with_row = "#### `noparams`\n\nA made-up method.\n\n| param | type | required | meaning |\n|---|---|---|---|\n| `ghost` | string | yes | Not a param. |\n";
        one_gap(&d, &plant(&text, none_row, with_row), "`noparams`: the doc has a row for the param `ghost`");

        // F5, notification fields: the meaning, the type, the optional mark, no row, a row the note lacks
        one_gap(&d, &plant(&text, "| `session_id` | string | The session's id. |", "| `session_id` | string | |"), "`nn`: the field `session_id`");
        one_gap(&d, &plant(&text, "| `session_id` | string |", "| `session_id` | integer |"), "`nn`: the field `session_id`");
        one_gap(&d, &plant(&text, "| `extra` | map, optional |", "| `extra` | map |"), "`nn`: the field `extra`");
        one_gap(&d, &plant(&text, "| `note` | string | The plain note. |\n", ""), "`plain`: the field `note` has no row");
        one_gap(&d, &plant(&text, "| `note` | string | The plain note. |\n", "| `note` | string | The plain note. |\n| `ghost` | map | Not a field. |\n"), "`plain`: the doc has a row for the field `ghost`");

        // sections: a method's, a notification's, one the tables lack, one twice
        one_gap(&d, &cut_section(&text, "plain"), "`plain`: the doc has no section for the notification");
        one_gap(&d, &cut_section(&text, "mm"), "`mm`: the doc has no section for the method");
        one_gap(&d, &format!("{text}\n\n#### `ghost_note`\n\nNot a notification.\n"), "`ghost_note`: the doc has a section under `Notifications`");
        one_gap(&d, &plant(&text, "## Notifications", "#### `ghost_method`\n\nNot a method.\n\n## Notifications"), "`ghost_method`: the doc has a section under `Methods`");
        let again = format!("{text}\n\n#### `plain`\n\nAgain.\n\n| field | type | meaning |\n|---|---|---|\n| `note` | string | The plain note. |\n");
        one_gap(&d, &again, "`plain`: the doc has 2 sections for the notification");
        // a section outside the Notifications part is no notification's section
        let swapped = plant(&text, "## Notifications", "## Notes");
        let p = check_field_rows(&d, &swapped);
        assert!(p.iter().any(|m| m.contains("`nn`: the doc has no section for the notification")), "{p:?}");
    }

    #[test]
    fn selftest_i_the_real_doc_with_a_kind_field_meaning_dropped_fails() {
        // the real render, `code_event` `done`: its `status` row without the values
        let text = render();
        let want = "| | `status` | string | `ok`, `error` or `aborted`. |\n";
        let from = text.find("#### `code_event`").expect("code_event has a section");
        let at = from + text[from..].find(want).expect("done's status row is in code_event's section");
        let broken = format!("{}| | `status` | string | |\n{}", &text[..at], &text[at + want.len()..]);
        let p = check_field_rows(&Docs::real(), &broken);
        assert_eq!(p.len(), 1, "{p:?}");
        assert!(p[0].contains("`code_event`, kind `done`: the field `status` has no row with its type and meaning in the doc"), "{p:?}");
    }

    #[test]
    fn selftest_i_every_row_of_the_real_doc_needs_its_meaning() {
        // every param, notification field, kind and kind field of the real render: its meaning cell
        // emptied is exactly one problem, and the problem names the section and the row
        let text = render();
        let lines: Vec<&str> = text.lines().collect();
        let (mut section, mut rows) = (String::new(), 0);
        for (i, line) in lines.iter().enumerate() {
            if let Some(rest) = line.strip_prefix("#### ") {
                section = rest.trim().to_string();
                continue;
            }
            let is_header = lines.get(i + 1).is_some_and(|n| n.starts_with("|---"));
            if section.is_empty() || !line.starts_with("| ") || is_header {
                continue;
            }
            let cells = row_cells(line);
            let shown: Vec<&str> = cells.iter().map(String::as_str).collect();
            assert_eq!(table_row(&shown).trim_end(), *line, "the row is read and written back the same");
            let mut blank = shown.clone();
            *blank.last_mut().expect("a row has cells") = "";
            let broken = format!("{}\n", table_row(&blank).trim_end());
            let mut planted: Vec<&str> = lines.clone();
            planted[i] = broken.trim_end();
            let p = check_field_rows(&Docs::real(), &planted.join("\n"));
            let name = if cells[0].is_empty() { &cells[1] } else { &cells[0] };
            assert_eq!(p.len(), 1, "the row `{line}` with no meaning gives {p:?}");
            assert!(p[0].contains(&section) && p[0].contains(name.as_str()), "{p:?} names neither {section} nor {name}");
            rows += 1;
        }
        let d = Docs::real();
        let wanted = d.methods.iter().map(|m| m.params.len()).sum::<usize>()
            + d.notes.iter().map(|n| n.fields.len() + n.kinds.iter().map(|k| 1 + k.fields.len()).sum::<usize>()).sum::<usize>();
        assert_eq!(rows, wanted, "the walk met a row for each param, field, kind and kind field");
    }

    #[test]
    fn selftest_the_tables_check_catches_a_malformed_row() {
        const BAD_PARAMS: &[Field] = &[f("a", "text", true, "x"), f("a", "string", true, "")];
        let bad = MethodDoc { name: "m", group: "Nowhere", doc: "", params: BAD_PARAMS, result: "" };
        let rows = [bad, row("m", &[], "r")];
        let p = check_tables(&docs(&rows, &[], &[("m", "a", "")]));
        for needle in [
            "METHODS has `m` 2 times",
            "group `Nowhere`",
            "has no doc",
            "has no result text",
            "the type `text`",
            "lists the field `a` 2 times",
            "UNSCANNED `m` `a` gives no reason",
        ] {
            assert!(any_mentions(&p, needle), "{needle}: {p:?}");
        }
    }

    #[test]
    fn selftest_the_tokenizer_reads_strings_chars_lifetimes_and_comments() {
        let src = "fn f<'a>(x: &'a str) -> char { let c = '\"'; let d = '\\''; let e = b'x'; let s = \"a\\\"b\"; let r = r##\"q\"#r\"##; \
                   let bs = b\"by\"; /* \"no\" /* nested */ still */ // \"gone\"\n let n = 1.5e3 + 2; 'outer: loop {} } fn r#fn() {}";
        let toks = tokenize(src);
        let strs: Vec<&str> = toks.iter().filter_map(|t| str_of(Some(t))).collect();
        assert_eq!(strs, vec!["a\"b", "q\"#r", "by"], "{toks:?}");
        let ids: Vec<&str> = toks.iter().filter_map(|t| id_of(Some(t))).collect();
        assert!(ids.contains(&"outer") == false, "a label is a lifetime token, not an identifier");
        assert_eq!(ids.iter().filter(|w| **w == "fn").count(), 3, "two keywords and the identifier r#fn: {ids:?}");
        assert_eq!(toks.iter().filter(|t| t.t == T::Chr).count(), 3);
        assert_eq!(toks.iter().filter(|t| t.t == T::Life).count(), 3, "'a, 'a and 'outer");
        assert_eq!(toks.iter().filter(|t| t.t == T::Num).count(), 2);
        // line numbers follow strings that span lines
        let toks = tokenize("let a = \"x\ny\";\nlet b = 1;");
        assert_eq!(toks.iter().find(|t| t.t == T::Num).map(|t| t.line), Some(3));
    }

    #[test]
    fn selftest_cfg_test_items_are_dropped_wherever_they_sit() {
        let src = r#"
            #[cfg(test)] use foo::{a, b};
            #[cfg(test)] const X: Foo = Foo { a: 1 };
            fn keep_one() {}
            impl S {
                #[cfg(test)]
                pub fn gone(&self) -> usize { 1 }
                pub fn keep_two(&self) {
                    #[cfg(test)]
                    tests::hook(1, 2);
                    #[cfg(test)]
                    if x { y(); } else { z(); }
                    keep_three();
                }
                #[cfg(test)] #[allow(dead_code)] fn gone_too() where T: Fn(A) -> B { }
            }
            #[cfg(test)]
            thread_local! { static T: Cell<u8> = Cell::new(0); }
            #[cfg(test)]
            pub(crate) mod tests { fn inside() { gone_three(); } }
            #[cfg(not(test))] fn keep_four() {}
            struct W { #[cfg(test)] a: u8, b: u8 }
            fn keep_five() {}
        "#;
        let toks = drop_cfg_test(tokenize(src));
        let ids: Vec<&str> = toks.iter().filter_map(|t| id_of(Some(t))).collect();
        for kept in ["keep_one", "keep_two", "keep_three", "keep_four", "keep_five", "b"] {
            assert!(ids.contains(&kept), "{kept} was dropped: {ids:?}");
        }
        for gone in ["gone", "gone_too", "gone_three", "inside", "hook", "foo", "X", "z", "T", "a"] {
            assert!(!ids.contains(&gone), "{gone} was kept: {ids:?}");
        }
        assert!(drop_cfg_test(tokenize("#![cfg(test)]\nfn x() {}")).is_empty(), "an inner attribute drops the file");
    }

    #[test]
    fn selftest_fn_defs_read_params_and_bodies() {
        let toks = tokenize(
            "impl S { pub(super) async fn a(self: &Arc<Self>, p: Json, n: Vec<(u8, u8)>) -> Result<Json> { body_a(p) } \
             fn b<F>(&mut self, mut q: F, _z: &'a str) where F: FnOnce(&mut Store) -> Vec<Effect> + Send { body_b() } \
             fn decl(&self, p: Json); }",
        );
        let defs = fn_defs(&toks);
        let shapes: Vec<(String, Vec<String>)> = defs.iter().map(|d| (d.name.clone(), d.params.clone())).collect();
        assert_eq!(
            shapes,
            vec![
                ("a".to_string(), vec!["p".to_string(), "n".to_string()]),
                ("b".to_string(), vec!["q".to_string(), "_z".to_string()]),
            ]
        );
        let body = &toks[defs[0].body.0..defs[0].body.1];
        assert!(is_id(body.first(), "body_a"), "{body:?}");
    }
}
