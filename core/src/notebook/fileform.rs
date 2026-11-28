//! The file's own form for what a recovery did not change.
//!
//! The editor's copy of a notebook (restore_session) cannot hold the key
//! order of an object, the difference between the integer 1 and the float
//! 1.0, or the line breaks and the list form of image data: the editor sorts
//! keys, reads every number as a double and cleans image base64 once when it
//! reads an output. A notebook rebuilt from that copy alone would write every
//! restored output and metadata object in one canonical layout, a diff the
//! user never made. So the restore reads the notebook's file once and, for
//! every value that is the same content as the file's value at the same
//! place, takes the file's value. Everything else stays the editor's value.
//! No value ever changes; only its form does.
//!
//! The Lua writer (lua/jupynvim/notebook/ipynb.lua) follows the same rules,
//! so the bytes it writes with no backend equal the backend's.

use crate::notebook::lazy::{is_stand_in, member_by_sum, member_in_cells, RASTER_MIMES};
use crate::notebook::{CellType, Notebook};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::path::Path;

/// The image types of an output's data whose base64 text keeps the file's
/// form when it is the same data (its line breaks, its list form): the raster
/// types, one list with the stand-ins' (`lazy::RASTER_MIMES`). The editor's
/// writer takes the same set (`B64_IMAGE` in lua/jupynvim/notebook/ipynb.lua,
/// the raster types of `Image.MIMES`).
const B64_IMAGE: [&str; 5] = RASTER_MIMES;

/// Every stand-in (an image member the open sent as its box, notebook/lazy.rs)
/// in the data of an output of `nb` gets its member back, so no stand-in
/// leaves the editor's copy as one (F36). The first step that gives a value
/// wins:
/// 1. `inline`, when the stand-in carries it: the member's own text.
/// 2. its place: the file cell whose `id` is `jnv_ref.cell_id`, else the file
///    cell the model cell with that id pairs with (`pair_cells`); its output
///    at `jnv_ref.index`, member `jnv_ref.mime`, when its text has the
///    stand-in's `sum`.
/// 3. the first member of that type in the file, in file order, in an output
///    that shows images, whose text has `sum` (a save since the open moved
///    it, a notebook with no cell ids).
/// 4. none: the member is removed from that output's data, and the place it
///    sat at in the model (`{ cell_id, index, mime }`) is in the list
///    returned.
/// `file` is the notebook's file as JSON, read by reference (a member found
/// there is cloned once; `keep_file_form` then gives it the file's form).
pub fn resolve_stand_ins(nb: &mut Notebook, file: Option<&Value>, file_index: Option<&[Option<usize>]>) -> Vec<Value> {
    let any = nb.cells.iter().any(|c| {
        c.outputs.iter().any(|o| o.get("data").and_then(Value::as_object).is_some_and(|d| d.values().any(is_stand_in)))
    });
    let mut unresolved = Vec::new();
    if !any {
        return unresolved;
    }
    let empty = Vec::new();
    let fcells = file.and_then(|f| f.get("cells")).and_then(Value::as_array).unwrap_or(&empty);
    // a file cell by its id, when exactly one file cell holds it
    let mut by_id: HashMap<&str, Option<usize>> = HashMap::with_capacity(fcells.len());
    for (j, fc) in fcells.iter().enumerate() {
        if let Some(id) = fc.get("id").and_then(Value::as_str) {
            by_id.entry(id).and_modify(|e| *e = None).or_insert(Some(j));
        }
    }
    // the file cell each model cell pairs with, by the model cell's id
    let pairs = pair_cells(nb, fcells, file_index);
    let paired: HashMap<String, usize> =
        nb.cells.iter().zip(&pairs).filter_map(|(c, p)| p.map(|j| (c.id.clone(), j))).collect();
    for cell in nb.cells.iter_mut() {
        for (o_at, o) in cell.outputs.iter_mut().enumerate() {
            let Some(data) = o.get_mut("data").and_then(Value::as_object_mut) else { continue };
            let found: Vec<(String, Option<Value>)> = data
                .iter()
                .filter(|(_, v)| is_stand_in(v))
                .map(|(mime, st)| {
                    if let Some(inline) = st.get("inline").filter(|v| v.is_string() || v.is_array()) {
                        return (mime.clone(), Some(inline.clone()));
                    }
                    let sum = st.get("sum").and_then(Value::as_str).unwrap_or("");
                    let r = &st["jnv_ref"];
                    let at = r.get("cell_id").and_then(Value::as_str).and_then(|id| {
                        by_id.get(id).copied().flatten().or_else(|| paired.get(id).copied())
                    });
                    let index = r.get("index").and_then(Value::as_u64).unwrap_or(0) as usize;
                    let ref_mime = r.get("mime").and_then(Value::as_str).unwrap_or(mime);
                    let v = at
                        .and_then(|j| member_in_cells(fcells, j, index, ref_mime, sum))
                        .or_else(|| member_by_sum(fcells, mime, sum))
                        .cloned();
                    (mime.clone(), v)
                })
                .collect();
            for (mime, v) in found {
                match v {
                    Some(v) => {
                        data.insert(mime, v);
                    }
                    None => {
                        data.shift_remove(&mime);
                        unresolved.push(json!({ "cell_id": cell.id, "index": o_at + 1, "mime": mime }));
                    }
                }
            }
        }
    }
    unresolved
}

/// The bytes of the file at `path`, to keep its form: `Ok(None)` when there
/// is no file, `Err(why)` when something is there that is not a readable
/// regular file. Only a regular file is read, and nothing waits on the path:
/// it is opened with `O_NONBLOCK`, so a pipe nobody writes to, a device or a
/// terminal line opens at once and is refused by the type of the opened
/// handle itself (no look at the path first, so nothing can be swapped in
/// between). At most the length the handle reports is read.
pub async fn read_regular_file(path: &Path) -> Result<Option<Vec<u8>>, String> {
    use tokio::io::AsyncReadExt;
    let mut opts = tokio::fs::OpenOptions::new();
    opts.read(true).custom_flags(libc::O_NONBLOCK);
    let file = match opts.open(path).await {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.to_string()),
    };
    let meta = file.metadata().await.map_err(|e| e.to_string())?;
    if !meta.is_file() {
        return Err("not a regular file".to_string());
    }
    let len = meta.len();
    let mut bytes = Vec::with_capacity(len.min(1 << 28) as usize);
    file.take(len).read_to_end(&mut bytes).await.map_err(|e| e.to_string())?;
    Ok(Some(bytes))
}

/// The cell fields that are never the file's: the editor's own values.
const OWN_FIELDS: [&str; 6] = ["cell_type", "id", "source", "execution_count", "outputs", "metadata"];

/// Where a value sits, which decides how two values are compared.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Ctx {
    /// Everywhere by default.
    Plain,
    /// The `data` object of an output (an object with a string `output_type`).
    Data,
    /// An image value inside `Data`: whitespace and the list form do not count.
    B64,
}

/// The key of a model cell by which the editor says where the cell stood in
/// the file it was read from.
const FILE_INDEX: &str = "file_index";

/// Where each cell of an editor model says it stood in the file (0-based, the
/// cell's place in the file's `cells` array), or `None` when no cell says. The
/// editor sets it when it reads a notebook and carries it through inserts,
/// deletes and moves; a cell it made itself has none. It is the place in the
/// file the notebook was read from and is never refreshed: it matters only
/// for a cell whose id names no single file cell (a notebook without cell
/// ids, or before the first save of a file whose cells repeated one). Call it before
/// `Notebook::from_model` consumes the model: the notebook's cells follow the
/// model's cells one for one.
pub fn file_indexes(model: &Value) -> Option<Vec<Option<usize>>> {
    let cells = model.get("cells")?.as_array()?;
    let hints: Vec<Option<usize>> = cells
        .iter()
        .map(|c| c.get(FILE_INDEX).and_then(Value::as_u64).map(|n| n as usize))
        .collect();
    hints.iter().any(Option::is_some).then_some(hints)
}

/// Gives the notebook the file's form for every value that did not change.
/// Cells are paired with the file's cells (see `pair_cells`), then each
/// pair's metadata, outputs and extra fields, and the notebook's metadata,
/// are merged with the file's. Returns the number of cells paired. `file` is
/// consumed. Cells with no pair keep their canonical form. `file_index` is
/// `file_indexes` of the model the notebook was built from.
pub fn keep_file_form(nb: &mut Notebook, file: Value, file_index: Option<&[Option<usize>]>) -> usize {
    let Value::Object(mut root) = file else {
        return 0;
    };
    if let Some(fm) = root.remove("metadata") {
        let m = std::mem::take(&mut nb.metadata);
        nb.metadata = merge(m, fm, Ctx::Plain).0;
    }
    let Some(Value::Array(mut fcells)) = root.remove("cells") else {
        return 0;
    };
    let pairs = pair_cells(nb, &fcells, file_index);
    let mut paired = 0;
    for (i, pair) in pairs.into_iter().enumerate() {
        let Some(j) = pair else { continue };
        let Value::Object(mut fo) = std::mem::take(&mut fcells[j]) else {
            continue;
        };
        let cell = &mut nb.cells[i];
        if let Some(fm) = fo.shift_remove("metadata") {
            let m = std::mem::take(&mut cell.metadata);
            cell.metadata = merge(m, fm, Ctx::Plain).0;
        }
        let fouts = fo.shift_remove("outputs");
        if let (CellType::Code, Some(Value::Array(fa))) = (&cell.cell_type, fouts) {
            cell.outputs = merge_array(std::mem::take(&mut cell.outputs), fa).0;
        }
        for key in OWN_FIELDS {
            fo.shift_remove(key);
        }
        cell.extra = merge_object(std::mem::take(&mut cell.extra), fo, Ctx::Plain).0;
        paired += 1;
    }
    paired
}

/// For each cell of the notebook, the index of the file cell it pairs with.
/// A pair never changes a value (the editor's value is written wherever the
/// two differ), so a wrong pair costs only the file's form, never content.
/// A file cell is paired once. The cell types must be equal only for the
/// position rule (a file cell without one is a code cell): an id or a
/// `file_index` names the cell whatever its type is now, since a type change
/// keeps the cell's metadata and extra fields. In two passes over the cells:
/// 1. A cell pairs with the file cell that has its string `id`, when that id
///    is held by exactly one file cell (an id several cells hold names none).
/// 2. A cell still unpaired pairs by the place the editor says it had in the
///    file (`file_index`): the file cell at that index when it is an object
///    and unused. Once any cell carries such an index the others are the
///    editor's own new cells and stay unpaired. A model that carries none
///    (an editor that does not track them) pairs by position instead: the file
///    cell at the cell's own index, when it has no string `id`, the cell's id
///    names no file cell, it is unused and its type equals the cell's.
fn pair_cells(nb: &Notebook, fcells: &[Value], file_index: Option<&[Option<usize>]>) -> Vec<Option<usize>> {
    let mut by_id: HashMap<&str, Option<usize>> = HashMap::with_capacity(fcells.len());
    for (j, fc) in fcells.iter().enumerate() {
        if let Some(id) = fc.get("id").and_then(Value::as_str) {
            by_id.entry(id).and_modify(|e| *e = None).or_insert(Some(j));
        }
    }
    let compatible = |i: usize, j: usize| match fcells[j].get("cell_type") {
        None => nb.cells[i].cell_type.as_str() == "code",
        Some(Value::String(t)) => t == nb.cells[i].cell_type.as_str(),
        Some(_) => false,
    };
    let mut used = vec![false; fcells.len()];
    let mut pairs: Vec<Option<usize>> = vec![None; nb.cells.len()];
    for (i, cell) in nb.cells.iter().enumerate() {
        if let Some(&Some(j)) = by_id.get(cell.id.as_str()) {
            if !used[j] {
                used[j] = true;
                pairs[i] = Some(j);
            }
        }
    }
    for (i, cell) in nb.cells.iter().enumerate() {
        if pairs[i].is_some() {
            continue;
        }
        let found = match file_index {
            Some(hints) => hints
                .get(i)
                .copied()
                .flatten()
                .filter(|&j| j < fcells.len() && fcells[j].is_object() && !used[j]),
            None => Some(i).filter(|&j| {
                j < fcells.len()
                    && fcells[j].is_object()
                    && !fcells[j].get("id").is_some_and(Value::is_string)
                    && !by_id.contains_key(cell.id.as_str())
                    && !used[j]
                    && compatible(i, j)
            }),
        };
        if let Some(j) = found {
            used[j] = true;
            pairs[i] = Some(j);
        }
    }
    pairs
}

/// The editor's value `m` against the file's value `f` at the same place.
/// Returns the value to write and whether it is the file's value in full.
/// 1. In context B64, a string or a list of strings on each side: the file's
///    when both are the same text with ASCII whitespace removed, else the
///    editor's.
/// 2. An empty array or object on each side (in any mix; the editor's empty
///    table has no type): the file's.
/// 3. Two objects: the file's keys in the file's order, each merged with the
///    editor's value; a key the editor lacks is dropped; the editor's other
///    keys follow, sorted.
/// 4. Two arrays of the same length: element by element.
/// 5. Equal leaves (numbers as doubles): the file's.
/// 6. Anything else: the editor's.
fn merge(m: Value, f: Value, ctx: Ctx) -> (Value, bool) {
    if ctx == Ctx::B64 {
        if let Some(same) = b64_same(&m, &f) {
            return if same { (f, true) } else { (m, false) };
        }
    }
    if is_empty_container(&m) && is_empty_container(&f) {
        return (f, true);
    }
    match (m, f) {
        (Value::Object(mo), Value::Object(fo)) => {
            let (o, same) = merge_object(mo, fo, ctx);
            (Value::Object(o), same)
        }
        (Value::Array(ma), Value::Array(fa)) if ma.len() == fa.len() => {
            let (a, same) = merge_array(ma, fa);
            (Value::Array(a), same)
        }
        (m, f) => {
            if same_leaf(&m, &f) {
                (f, true)
            } else {
                (m, false)
            }
        }
    }
}

/// Rule 3. The editor's keys are taken out one by one as the file's keys are
/// walked; what is left of them is sorted and appended.
fn merge_object(mut m: Map<String, Value>, f: Map<String, Value>, ctx: Ctx) -> (Map<String, Value>, bool) {
    let in_output = matches!(f.get("output_type"), Some(Value::String(_)));
    let mut all = true;
    let mut out = Map::with_capacity(f.len() + m.len());
    for (k, fv) in f {
        match m.remove(&k) {
            Some(mv) => {
                let (v, same) = merge(mv, fv, child_ctx(ctx, in_output, &k));
                all &= same;
                out.insert(k, v);
            }
            None => all = false,
        }
    }
    if !m.is_empty() {
        all = false;
        m.sort_keys();
        for (k, v) in m {
            out.insert(k, v);
        }
    }
    (out, all)
}

/// Rule 4 for two arrays of the same length (the elements are compared in
/// the Plain context); any other length is the editor's array.
fn merge_array(m: Vec<Value>, f: Vec<Value>) -> (Vec<Value>, bool) {
    if m.is_empty() && f.is_empty() {
        return (f, true);
    }
    if m.len() != f.len() {
        return (m, false);
    }
    let mut all = true;
    let mut out = Vec::with_capacity(f.len());
    for (mv, fv) in m.into_iter().zip(f) {
        let (v, same) = merge(mv, fv, Ctx::Plain);
        all &= same;
        out.push(v);
    }
    (out, all)
}

/// The context of the child `key` of an object in `ctx`; `in_output` says the
/// object (the file's) has a string `output_type`.
fn child_ctx(ctx: Ctx, in_output: bool, key: &str) -> Ctx {
    match ctx {
        Ctx::Plain if in_output && key == "data" => Ctx::Data,
        Ctx::Data if B64_IMAGE.contains(&key) => Ctx::B64,
        _ => Ctx::Plain,
    }
}

/// Rule 5: null and null, equal booleans, numbers equal as doubles (the
/// editor holds every number as a double, so 1 and 1.0 are the same and so
/// are an integer above 2^53 and the double it rounds to), equal strings.
fn same_leaf(m: &Value, f: &Value) -> bool {
    match (m, f) {
        (Value::Null, Value::Null) => true,
        (Value::Bool(a), Value::Bool(b)) => a == b,
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        (Value::String(a), Value::String(b)) => a == b,
        _ => false,
    }
}

fn is_empty_container(v: &Value) -> bool {
    match v {
        Value::Array(a) => a.is_empty(),
        Value::Object(o) => o.is_empty(),
        _ => false,
    }
}

/// ASCII whitespace as Lua's `%s` matches it: space, tab, line feed, vertical
/// tab, form feed, carriage return. Image base64 may hold these anywhere.
fn is_b64_blank(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | 0x0b | 0x0c | b'\r')
}

/// The bytes of a string, or of a list of strings joined, minus the blanks.
struct NonBlank<'a> {
    rest: &'a [Value],
    cur: &'a [u8],
}

impl<'a> NonBlank<'a> {
    fn new(v: &'a Value) -> Option<Self> {
        match v {
            Value::String(s) => Some(Self { rest: &[], cur: s.as_bytes() }),
            Value::Array(a) if a.iter().all(Value::is_string) => Some(Self { rest: a, cur: &[] }),
            _ => None,
        }
    }

    fn next_byte(&mut self) -> Option<u8> {
        loop {
            while let Some((&b, tail)) = self.cur.split_first() {
                self.cur = tail;
                if !is_b64_blank(b) {
                    return Some(b);
                }
            }
            let (first, rest) = self.rest.split_first()?;
            self.rest = rest;
            self.cur = first.as_str().map_or(&[][..], str::as_bytes);
        }
    }
}

/// Whether two image values are the same data: `None` unless each is a
/// string or a list of strings. Compares byte streams with the blanks
/// skipped and allocates nothing.
fn b64_same(m: &Value, f: &Value) -> Option<bool> {
    if let (Value::String(a), Value::String(b)) = (m, f) {
        if a == b {
            return Some(true);
        }
    }
    let mut a = NonBlank::new(m)?;
    let mut b = NonBlank::new(f)?;
    loop {
        match (a.next_byte(), b.next_byte()) {
            (None, None) => return Some(true),
            (x, y) if x == y => {}
            _ => return Some(false),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn parse(s: &str) -> Value {
        serde_json::from_str(s).unwrap()
    }

    fn text(v: &Value) -> String {
        serde_json::to_string(v).unwrap()
    }

    /// A folder of its own under the temp dir, removed at the end by its Drop.
    struct TestDir(std::path::PathBuf);

    impl TestDir {
        fn new(name: &str) -> TestDir {
            let p = std::env::temp_dir().join(format!("jnv-fileform-{}-{name}", std::process::id()));
            let _ = std::fs::remove_dir_all(&p);
            std::fs::create_dir_all(&p).unwrap();
            TestDir(p)
        }
        fn path(&self, name: &str) -> std::path::PathBuf {
            self.0.join(name)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// `read_regular_file` on a runtime of its own with a deadline. A read
    /// that waits for ever gives None (the runtime is dropped without waiting
    /// for the stuck thread), so a regression fails the test instead of
    /// hanging it.
    fn read_with_deadline(path: &Path) -> Option<Result<Option<Vec<u8>>, String>> {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let path = path.to_path_buf();
        let out = rt.block_on(async move {
            tokio::time::timeout(std::time::Duration::from_secs(5), read_regular_file(&path)).await.ok()
        });
        rt.shutdown_background();
        out
    }

    #[test]
    fn read_regular_file_reads_a_regular_file_and_a_link_to_one() {
        let d = TestDir::new("regular");
        std::fs::write(d.path("a.ipynb"), b"{\"cells\": []}\n").unwrap();
        std::fs::write(d.path("empty.ipynb"), b"").unwrap();
        std::os::unix::fs::symlink(d.path("a.ipynb"), d.path("link.ipynb")).unwrap();
        assert_eq!(read_with_deadline(&d.path("a.ipynb")), Some(Ok(Some(b"{\"cells\": []}\n".to_vec()))));
        assert_eq!(read_with_deadline(&d.path("link.ipynb")), Some(Ok(Some(b"{\"cells\": []}\n".to_vec()))));
        assert_eq!(read_with_deadline(&d.path("empty.ipynb")), Some(Ok(Some(Vec::new()))));
    }

    #[test]
    fn read_regular_file_says_none_for_a_missing_file() {
        let d = TestDir::new("missing");
        assert_eq!(read_with_deadline(&d.path("nope.ipynb")), Some(Ok(None)));
        assert_eq!(read_with_deadline(&d.path("no/such/dir/nope.ipynb")), Some(Ok(None)));
    }

    #[test]
    fn read_regular_file_never_waits_on_a_pipe_and_reads_no_device_or_directory() {
        let d = TestDir::new("special");
        // A pipe that nobody will ever write to: a blocking open would wait for ever.
        let pipe = std::ffi::CString::new(d.path("pipe.ipynb").to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(pipe.as_ptr(), 0o600) }, 0);
        std::os::unix::fs::symlink("/dev/null", d.path("null.ipynb")).unwrap();
        std::fs::create_dir(d.path("dir.ipynb")).unwrap();
        let refused = Some(Err("not a regular file".to_string()));
        assert_eq!(read_with_deadline(&d.path("pipe.ipynb")), refused, "a pipe");
        assert_eq!(read_with_deadline(&d.path("null.ipynb")), refused, "a link to a device");
        assert_eq!(read_with_deadline(&d.path("dir.ipynb")), refused, "a directory");
    }

    #[test]
    fn same_numbers_compare_as_doubles() {
        assert!(same_leaf(&parse("1"), &parse("1.0")));
        assert!(same_leaf(&parse("1.0"), &parse("1")));
        assert!(same_leaf(&parse("9007199254740992"), &parse("9007199254740993")));
        assert!(same_leaf(&parse("9007199254740993"), &parse("9007199254740992.0")));
        assert!(same_leaf(&parse("-0.0"), &parse("0")));
        assert!(same_leaf(&parse("0"), &parse("-0.0")));
        assert!(!same_leaf(&parse("1"), &parse("2")));
        assert!(!same_leaf(&parse("1"), &parse("1.5")));
        assert!(!same_leaf(&parse("1"), &parse("\"1\"")));
        assert!(same_leaf(&Value::Null, &Value::Null));
        assert!(!same_leaf(&Value::Null, &json!(false)));
        assert!(same_leaf(&json!(true), &json!(true)));
        assert!(!same_leaf(&json!(true), &json!(false)));
        assert!(!same_leaf(&json!("a"), &json!("a\n")));
    }

    #[test]
    fn merge_keeps_the_file_order_and_appends_new_keys() {
        let f = parse(r#"{"b":1,"a":2,"c":3}"#);
        let m = parse(r#"{"a":2,"b":1,"d":4}"#);
        let (v, same) = merge(m, f, Ctx::Plain);
        assert_eq!(text(&v), r#"{"b":1,"a":2,"d":4}"#);
        assert!(!same, "a dropped and an added key are not the same");
        // Several new keys are appended sorted bytewise.
        let (v, same) = merge(parse(r#"{"z":1,"a":1,"m":1,"b":1}"#), parse(r#"{"b":1}"#), Ctx::Plain);
        assert_eq!(text(&v), r#"{"b":1,"a":1,"m":1,"z":1}"#);
        assert!(!same);
        // A changed value is the editor's, in the file's place.
        let (v, same) = merge(parse(r#"{"a":9,"b":1}"#), parse(r#"{"b":1.0,"a":2}"#), Ctx::Plain);
        assert_eq!(text(&v), r#"{"b":1.0,"a":9}"#);
        assert!(!same);
    }

    #[test]
    fn merge_gives_the_file_form_when_all_is_the_same() {
        let f = parse(r#"{"z":1.0,"a":[1,2.0]}"#);
        let m = parse(r#"{"a":[1,2],"z":1}"#);
        let (v, same) = merge(m, f, Ctx::Plain);
        assert_eq!(text(&v), r#"{"z":1.0,"a":[1,2.0]}"#);
        assert!(same);
    }

    #[test]
    fn merge_image_data_ignores_whitespace_and_lists() {
        let out_f = json!({
            "output_type": "display_data",
            "data": {"image/png": "AAAA\n", "image/jpeg": ["AA\n", "AA"], "text/plain": "x\n"},
            "metadata": {}
        });
        let out_m = json!({
            "output_type": "display_data",
            "data": {"image/png": "AAAA", "image/jpeg": "AAAA", "text/plain": "x"},
            "metadata": {}
        });
        let (v, same) = merge(out_m, out_f, Ctx::Plain);
        assert!(!same, "text/plain differs, so the output is not the file's in full");
        assert_eq!(v["data"]["image/png"], json!("AAAA\n"), "the file's png");
        assert_eq!(v["data"]["image/jpeg"], json!(["AA\n", "AA"]), "the file's jpeg list");
        assert_eq!(v["data"]["text/plain"], json!("x"), "text is compared as it is");
        // Different data is the editor's.
        let (v, same) = merge(
            json!({"output_type": "display_data", "data": {"image/gif": "AAAB"}, "metadata": {}}),
            json!({"output_type": "display_data", "data": {"image/gif": "AAAA\n"}, "metadata": {}}),
            Ctx::Plain,
        );
        assert!(!same);
        assert_eq!(v["data"]["image/gif"], json!("AAAB"));
        // Every blank byte counts as blank, in a list as well.
        let (v, same) = merge(
            json!({"output_type": "display_data", "data": {"image/png": "ABCD"}}),
            json!({"output_type": "display_data", "data": {"image/png": [" A\t", "B\u{b}\u{c}", "\r\nC", "D "]}}),
            Ctx::Plain,
        );
        assert!(same);
        assert_eq!(v["data"]["image/png"], json!([" A\t", "B\u{b}\u{c}", "\r\nC", "D "]));
        // An image under attachments is not output data: compared as it is.
        let (v, same) = merge(
            json!({"a.png": {"image/png": "AAAA"}}),
            json!({"a.png": {"image/png": "AAAA\n"}}),
            Ctx::Plain,
        );
        assert!(!same);
        assert_eq!(v["a.png"]["image/png"], json!("AAAA"), "the editor's png");
        // An object without a string output_type has no Data context either.
        let (v, same) = merge(
            json!({"output_type": 3, "data": {"image/png": "AAAA"}}),
            json!({"output_type": 3, "data": {"image/png": "AAAA\n"}}),
            Ctx::Plain,
        );
        assert!(!same);
        assert_eq!(v["data"]["image/png"], json!("AAAA"));
        // An image that is not a string or a list of strings is compared as any value.
        let (v, same) = merge(
            json!({"output_type": "display_data", "data": {"image/png": 5}}),
            json!({"output_type": "display_data", "data": {"image/png": 5.0}}),
            Ctx::Plain,
        );
        assert!(same);
        assert_eq!(text(&v["data"]["image/png"]), "5.0");
    }

    #[test]
    fn merge_arrays_of_another_length_keep_the_editors() {
        let (v, same) = merge(parse("[1,2,3]"), parse("[1.0,2.0]"), Ctx::Plain);
        assert_eq!(text(&v), "[1,2,3]");
        assert!(!same);
        let (v, same) = merge(parse("[]"), parse("[1.0]"), Ctx::Plain);
        assert_eq!(text(&v), "[]");
        assert!(!same);
        let (v, same) = merge(parse("[1,2]"), parse("[1.0,3.0]"), Ctx::Plain);
        assert_eq!(text(&v), "[1.0,2]", "same length: element by element");
        assert!(!same);
        let (v, same) = merge(parse(r#"{"t":["a","b"]}"#), parse(r#"{"t":["a\n","b\n"]}"#), Ctx::Plain);
        assert_eq!(text(&v), r#"{"t":["a","b"]}"#);
        assert!(!same);
    }

    #[test]
    fn merge_array_elements_are_compared_as_plain_values() {
        // An image value that is not a list of strings in the file is not
        // image data: its strings are compared as they are.
        let (v, same) = merge(parse(r#"["AA\n", 1]"#), parse(r#"["AA", 1.0]"#), Ctx::B64);
        assert_eq!(text(&v), r#"["AA\n",1.0]"#);
        assert!(!same);
    }

    #[test]
    fn merge_empty_array_and_object_are_the_same() {
        for (m, f) in [("[]", "{}"), ("{}", "[]"), ("[]", "[]"), ("{}", "{}")] {
            let (v, same) = merge(parse(m), parse(f), Ctx::Plain);
            assert_eq!(text(&v), f, "{m} against {f} gives the file's");
            assert!(same);
        }
        // An empty container against a full one is not the same.
        let (v, same) = merge(parse("{}"), parse(r#"{"a":1}"#), Ctx::Plain);
        assert_eq!(text(&v), "{}");
        assert!(!same);
        let (v, same) = merge(parse("[]"), parse("{}"), Ctx::B64);
        assert_eq!(text(&v), "{}");
        assert!(same);
        // Inside an object, a file key the editor lacks makes it not the same.
        let (_, same) = merge(parse(r#"{"a":[]}"#), parse(r#"{"a":{},"b":1}"#), Ctx::Plain);
        assert!(!same);
    }

    /// A notebook as restore_session builds it from the editor's model.
    fn editor(cells: Value) -> Notebook {
        let model = json!({"nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": cells});
        Notebook::from_model(model).unwrap().0
    }

    fn code(id: &str, src: &str, meta: Value) -> Value {
        json!({"cell_type": "code", "id": id, "source": src, "execution_count": null,
               "outputs": [], "metadata": meta})
    }

    fn written(nb: &Notebook) -> Value {
        serde_json::from_str(&nb.to_json_pretty().unwrap()).unwrap()
    }

    #[test]
    fn keep_file_form_pairs_by_id_then_by_position() {
        // Ids first: the file lists its cells in another order.
        let mut nb = editor(json!([
            code("a", "1", json!({"x": 1, "y": 2})),
            code("b", "2", json!({"x": 1, "y": 2})),
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "id": "b", "metadata": {"y": 2.0, "x": 1.0}, "outputs": [], "source": []},
            {"cell_type": "code", "id": "a", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ], "metadata": {}});
        assert_eq!(keep_file_form(&mut nb, file, None), 2);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"y":2,"x":1}"#, "a is paired with the file's a");
        assert_eq!(text(&nb.cells[1].metadata), r#"{"y":2.0,"x":1.0}"#, "b is paired with the file's b");

        // File cells without ids pair by index; a cell with another id does not.
        let mut nb = editor(json!([
            code("n1", "1", json!({"x": 1, "y": 2})),
            code("n2", "2", json!({"x": 1, "y": 2})),
            code("n3", "3", json!({"x": 1, "y": 2})),
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
            {"cell_type": "code", "id": "other", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
            "not a cell",
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"y":2,"x":1}"#, "position 0: no id in the file");
        assert_eq!(text(&nb.cells[1].metadata), r#"{"x":1,"y":2}"#, "position 1: the file cell has another id");
        assert_eq!(text(&nb.cells[2].metadata), r#"{"x":1,"y":2}"#, "position 2: not an object");

        // A file cell whose id another restored cell has is never taken by position.
        let mut nb = editor(json!([
            code("zz", "1", json!({"x": 1, "y": 2})),
            code("a", "2", json!({"x": 1, "y": 2})),
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "id": "a", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
            {"cell_type": "code", "id": "q", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"x":1,"y":2}"#, "zz must not take the cell of a");
        assert_eq!(text(&nb.cells[1].metadata), r#"{"y":2,"x":1}"#);

        // An id pairs across cell types; a missing file type is code.
        let mut nb = editor(json!([
            {"cell_type": "markdown", "id": "a", "source": "t", "metadata": {"x": 1, "y": 2}},
            code("b", "2", json!({"x": 1, "y": 2})),
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "id": "a", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
            {"id": "b", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 2);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"y":2,"x":1}"#, "an id pairs across cell types");
        assert_eq!(text(&nb.cells[1].metadata), r#"{"y":2,"x":1}"#, "no cell_type in the file means code");

        // The position rule needs equal cell types (an id names a cell, a place does not).
        let mut nb = editor(json!([
            {"cell_type": "markdown", "id": "a", "source": "t", "metadata": {"x": 1, "y": 2}},
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 0);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"x":1,"y":2}"#, "the position rule needs equal cell types");
        // ... and a file cell with no cell_type is a code cell there too.
        let mut nb = editor(json!([
            {"cell_type": "markdown", "id": "a", "source": "t", "metadata": {"x": 1, "y": 2}},
            code("b", "2", json!({"x": 1, "y": 2})),
        ]));
        let file = json!({"cells": [
            {"metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
            {"metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"x":1,"y":2}"#, "markdown against a file cell without a type");
        assert_eq!(text(&nb.cells[1].metadata), r#"{"y":2,"x":1}"#, "code against a file cell without a type");

        // The file's extra fields keep the file's order; id, source and execution_count stay the editor's.
        let mut nb = editor(json!([
            {"cell_type": "markdown", "id": "m", "source": "# new", "metadata": {},
             "extra": {"attachments": {"b": 1, "a": 2}, "zeta": 1}},
        ]));
        let file = json!({"cells": [
            {"cell_type": "markdown", "id": "m", "metadata": {}, "source": ["# old"],
             "zeta": 1.0, "attachments": {"a": 2, "b": 1}},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        let keys: Vec<&String> = nb.cells[0].extra.keys().collect();
        assert_eq!(keys, ["zeta", "attachments"], "the file's order");
        assert_eq!(text(&nb.cells[0].extra["zeta"]), "1.0");
        assert_eq!(text(&nb.cells[0].extra["attachments"]), r#"{"a":2,"b":1}"#);
        assert_eq!(nb.cells[0].source, "# new");
    }

    #[test]
    fn keep_file_form_pairs_only_once() {
        // Two restored cells cannot take the same file cell, by id or by position.
        let mut nb = editor(json!([
            code("a", "1", json!({"x": 1, "y": 2})),
            code("b", "2", json!({"x": 1, "y": 2})),
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "id": "a", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"y":2,"x":1}"#);
        assert_eq!(text(&nb.cells[1].metadata), r#"{"x":1,"y":2}"#);
    }

    /// A code cell for the pairing tests: its metadata keys sorted (the
    /// editor's copy) and its source its id, so no two cells are alike.
    fn sorted_cell(id: &str) -> Value {
        code(id, id, json!({"x": 1, "y": 2}))
    }

    /// A file cell whose metadata is in the file's order (y before x), with an
    /// id when given.
    fn file_cell(id: Option<&str>) -> Value {
        let mut c = json!({"cell_type": "code", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []});
        if let Some(id) = id {
            c["id"] = json!(id);
        }
        c
    }

    /// The cells of `nb` whose metadata has the file's order (y first).
    fn in_file_order(nb: &Notebook) -> Vec<&str> {
        nb.cells
            .iter()
            .filter(|c| text(&c.metadata) == r#"{"y":2,"x":1}"#)
            .map(|c| c.id.as_str())
            .collect()
    }

    #[test]
    fn file_indexes_reads_what_the_editor_sends() {
        let model = json!({"cells": [
            {"id": "a", "file_index": 0}, {"id": "b"}, {"id": "c", "file_index": 7},
            {"id": "d", "file_index": -1}, {"id": "e", "file_index": 1.5}, {"id": "f", "file_index": "2"},
        ]});
        assert_eq!(
            file_indexes(&model),
            Some(vec![Some(0), None, Some(7), None, None, None]),
            "a negative, a fractional and a text index are no index"
        );
        // No cell says: the editor does not track them, the model has no index at all.
        assert_eq!(file_indexes(&json!({"cells": [{"id": "a"}, {"id": "b"}]})), None);
        assert_eq!(file_indexes(&json!({"cells": [{"id": "a", "file_index": -3}]})), None);
        assert_eq!(file_indexes(&json!({"cells": []})), None);
        assert_eq!(file_indexes(&json!({})), None);
        assert_eq!(file_indexes(&json!({"cells": "no"})), None);
    }

    #[test]
    fn keep_file_form_pairs_by_the_index_the_editor_sends() {
        // Cells with no id in the file; the user deleted the first one, added a
        // new one at the top and moved the last to the front of the rest: the
        // cells pair by the place they had in the file, not by where they are.
        let mut nb = editor(json!([sorted_cell("new"), sorted_cell("c"), sorted_cell("b")]));
        let file = json!({"cells": [file_cell(None), file_cell(None), file_cell(None)]});
        let hints = [None, Some(2), Some(1)];
        assert_eq!(keep_file_form(&mut nb, file, Some(&hints)), 2);
        assert_eq!(in_file_order(&nb), ["c", "b"], "new is the editor's own");
    }

    #[test]
    fn keep_file_form_pairs_ids_first_and_then_by_index() {
        // Ids before indexes; an index that disagrees with the ids is not followed.
        let mut nb = editor(json!([sorted_cell("a"), sorted_cell("b")]));
        let file = json!({"cells": [file_cell(Some("a")), file_cell(Some("b"))]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(1), Some(0)])), 2);
        assert_eq!(in_file_order(&nb), ["a", "b"]);

        // An index at a file cell another cell has the id of: that cell is taken.
        let mut nb = editor(json!([sorted_cell("z"), sorted_cell("b")]));
        let file = json!({"cells": [file_cell(Some("a")), file_cell(Some("b"))]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(1), Some(1)])), 1);
        assert_eq!(in_file_order(&nb), ["b"]);

        // An index at a file cell with another id that nothing else holds: paired.
        let mut nb = editor(json!([sorted_cell("z")]));
        let file = json!({"cells": [file_cell(Some("a"))]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(0)])), 1);
        assert_eq!(in_file_order(&nb), ["z"]);

        // An id the file repeats names no cell; the indexes tell the two apart.
        let mut nb = editor(json!([
            code("d", "d", json!({"x": 1, "y": 2})),
            code("e", "e", json!({"p": 1, "q": 2})),
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "id": "d", "metadata": {"q": 2, "p": 1}, "outputs": [], "source": []},
            {"cell_type": "code", "id": "d", "metadata": {"y": 2, "x": 1}, "outputs": [], "source": []},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(1), Some(0)])), 2);
        assert_eq!(text(&nb.cells[0].metadata), r#"{"y":2,"x":1}"#, "d is the second file cell");
        assert_eq!(text(&nb.cells[1].metadata), r#"{"q":2,"p":1}"#, "e is the first file cell");

        // The first of two cells that share an id was deleted: the one left is paired by its index.
        let mut nb = editor(json!([code("d", "d", json!({"x": 1, "y": 2}))]));
        let file = json!({"cells": [file_cell(Some("d")), file_cell(Some("d"))]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(1)])), 1);
        assert_eq!(in_file_order(&nb), ["d"]);
    }

    #[test]
    fn keep_file_form_pairs_a_cell_whose_type_changed() {
        // The user changed a cell's type in the editor: its id and its place in
        // the file still name the file's cell, and the type change keeps the
        // cell's metadata and extra fields, so the pair keeps the file's form.
        let md = |id: &str| json!({"cell_type": "markdown", "id": id, "source": id, "metadata": {"x": 1, "y": 2}});
        let file_md = |id: Option<&str>| {
            let mut c = json!({"cell_type": "markdown", "metadata": {"y": 2, "x": 1}, "source": []});
            if let Some(id) = id {
                c["id"] = json!(id);
            }
            c
        };
        // By id: a code cell that is markdown now, and a markdown cell that is code now.
        let mut nb = editor(json!([md("a")]));
        assert_eq!(keep_file_form(&mut nb, json!({"cells": [file_cell(Some("a"))]}), None), 1);
        assert_eq!(in_file_order(&nb), ["a"], "code to markdown, by id");
        let mut nb = editor(json!([sorted_cell("a")]));
        assert_eq!(keep_file_form(&mut nb, json!({"cells": [file_md(Some("a"))]}), None), 1);
        assert_eq!(in_file_order(&nb), ["a"], "markdown to code, by id");
        // By the index the editor sends (cells whose ids the file does not hold).
        let mut nb = editor(json!([md("z")]));
        assert_eq!(keep_file_form(&mut nb, json!({"cells": [file_cell(None)]}), Some(&[Some(0)])), 1);
        assert_eq!(in_file_order(&nb), ["z"], "code to markdown, by file_index");
        let mut nb = editor(json!([sorted_cell("z")]));
        assert_eq!(keep_file_form(&mut nb, json!({"cells": [file_md(None)]}), Some(&[Some(0)])), 1);
        assert_eq!(in_file_order(&nb), ["z"], "markdown to code, by file_index");
        // Both at once, among cells that did not change type.
        let mut nb = editor(json!([md("a"), sorted_cell("b"), sorted_cell("c")]));
        let file = json!({"cells": [file_cell(Some("a")), file_md(Some("b")), file_cell(Some("c"))]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(0), Some(1), Some(2)])), 3);
        assert_eq!(in_file_order(&nb), ["a", "b", "c"]);
        // The extra fields keep the file's form too, and the type, source and id stay the editor's.
        let mut nb = editor(json!([
            {"cell_type": "markdown", "id": "a", "source": "now text", "metadata": {}, "extra": {"zeta": 1}},
        ]));
        let file = json!({"cells": [
            {"cell_type": "code", "id": "a", "metadata": {}, "outputs": [], "source": ["x"], "zeta": 1.0},
        ]});
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        assert_eq!(text(&nb.cells[0].extra["zeta"]), "1.0");
        assert_eq!(nb.cells[0].source, "now text");
        assert_eq!(nb.cells[0].cell_type.as_str(), "markdown");
        // The position rule is the one place the types must be equal: with no
        // index and no id to name the cell, a place does not.
        let mut nb = editor(json!([md("z")]));
        assert_eq!(keep_file_form(&mut nb, json!({"cells": [file_cell(None)]}), None), 0);
        assert!(in_file_order(&nb).is_empty(), "code to markdown, by position");
        let mut nb = editor(json!([sorted_cell("z")]));
        assert_eq!(keep_file_form(&mut nb, json!({"cells": [file_md(None)]}), None), 0);
        assert!(in_file_order(&nb).is_empty(), "markdown to code, by position");
    }

    #[test]
    fn keep_file_form_ignores_an_index_that_names_no_usable_file_cell() {
        // At a value that is not a cell, used twice, past the end.
        let mut nb = editor(json!([sorted_cell("a"), sorted_cell("b"), sorted_cell("c")]));
        let file = json!({"cells": [file_cell(None), "not a cell", file_cell(None)]});
        let hints = [Some(0), Some(1), Some(0)];
        assert_eq!(keep_file_form(&mut nb, file, Some(&hints)), 1);
        assert_eq!(in_file_order(&nb), ["a"], "b: not a cell; c: taken");
        let mut nb = editor(json!([sorted_cell("a")]));
        let file = json!({"cells": [file_cell(None)]});
        assert_eq!(keep_file_form(&mut nb, file, Some(&[Some(99)])), 0);
        assert!(in_file_order(&nb).is_empty());
    }

    #[test]
    fn keep_file_form_without_indexes_pairs_cells_with_no_id_by_position() {
        // The model of an editor that does not send file_index: the old rule.
        // A new cell paired this way (the empty model's one cell) takes the first file cell.
        let mut nb = editor(json!([]));
        let file = json!({"cells": [
            {"cell_type": "code", "execution_count": null, "metadata": [], "outputs": [], "source": []},
        ]});
        assert_eq!(nb.cells.len(), 1, "from_model gives an empty notebook one new cell");
        assert_eq!(keep_file_form(&mut nb, file, None), 1);
        assert_eq!(text(&nb.cells[0].metadata), "[]", "the file's list-valued metadata comes back");
        // ... but not a file cell that has an id.
        let mut nb = editor(json!([]));
        let file = json!({"cells": [{"cell_type": "code", "id": "q", "metadata": [], "outputs": [], "source": []}]});
        assert_eq!(keep_file_form(&mut nb, file, None), 0);
    }

    #[test]
    fn keep_file_form_without_a_usable_file_changes_nothing() {
        let cells = json!([code("a", "1", json!({"x": 1, "y": 2}))]);
        for file in [json!([]), json!("s"), json!(null), json!({}), json!({"cells": "no"})] {
            let mut nb = editor(cells.clone());
            let before = text(&written(&nb));
            assert_eq!(keep_file_form(&mut nb, file, None), 0);
            assert_eq!(text(&written(&nb)), before);
        }
    }

    /// The editor's copy of a value: keys sorted, integral floats as integers,
    /// big integers as the double they round to, and an output's image data
    /// as one string without blanks (what the editor's copy cannot keep).
    fn as_editor(v: &Value, in_data: bool) -> Value {
        match v {
            Value::Object(o) => {
                let is_output = matches!(o.get("output_type"), Some(Value::String(_)));
                let mut out = Map::new();
                for (k, c) in o {
                    let child = if in_data && B64_IMAGE.contains(&k.as_str()) {
                        let joined: String = match c {
                            Value::String(s) => s.clone(),
                            Value::Array(a) => a.iter().filter_map(Value::as_str).collect(),
                            _ => String::new(),
                        };
                        Value::String(joined.chars().filter(|ch| !ch.is_ascii_whitespace() && *ch != '\u{b}').collect())
                    } else {
                        as_editor(c, is_output && k == "data")
                    };
                    out.insert(k.clone(), child);
                }
                out.sort_keys();
                Value::Object(out)
            }
            Value::Array(a) => Value::Array(a.iter().map(|c| as_editor(c, false)).collect()),
            Value::Number(n) => {
                let f = n.as_f64().unwrap();
                if f == f.floor() && f.abs() < 9.2e18 {
                    Value::from(f as i64)
                } else {
                    Value::from(f)
                }
            }
            other => other.clone(),
        }
    }

    /// Sorted keys, numbers as doubles, an output's image data without blanks
    /// and as one string: equal for two values that differ only in form.
    fn norm(v: &Value, in_data: bool) -> Value {
        match v {
            Value::Object(o) => {
                let is_output = matches!(o.get("output_type"), Some(Value::String(_)));
                let mut out = Map::new();
                for (k, c) in o {
                    let child = if in_data && B64_IMAGE.contains(&k.as_str()) {
                        let joined: String = match c {
                            Value::String(s) => s.clone(),
                            Value::Array(a) => a.iter().filter_map(Value::as_str).collect(),
                            _ => String::new(),
                        };
                        Value::String(joined.chars().filter(|ch| !ch.is_ascii_whitespace() && *ch != '\u{b}').collect())
                    } else {
                        norm(c, is_output && k == "data")
                    };
                    out.insert(k.clone(), child);
                }
                out.sort_keys();
                Value::Object(out)
            }
            Value::Array(a) => Value::Array(a.iter().map(|c| norm(c, false)).collect()),
            Value::Number(n) => Value::from(n.as_f64().unwrap()),
            other => other.clone(),
        }
    }

    /// The editor's model for a file: what the editor holds after it reads
    /// the file (every form the editor cannot keep is gone).
    fn model_of_file(file: &Value) -> Value {
        let cells: Vec<Value> = file["cells"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| {
                let mut extra = Map::new();
                for (k, v) in c.as_object().unwrap() {
                    if !OWN_FIELDS.contains(&k.as_str()) {
                        extra.insert(k.clone(), v.clone());
                    }
                }
                let src = match &c["source"] {
                    Value::Array(a) => a.iter().filter_map(Value::as_str).collect::<String>(),
                    Value::String(s) => s.clone(),
                    _ => String::new(),
                };
                json!({
                    "id": c["id"], "cell_type": c["cell_type"], "source": src,
                    "execution_count": c["execution_count"],
                    "outputs": c.get("outputs").cloned().unwrap_or(json!([])),
                    "metadata": c["metadata"], "extra": Value::Object(extra),
                })
            })
            .collect();
        as_editor(
            &json!({"nbformat": file["nbformat"], "nbformat_minor": file["nbformat_minor"],
                    "metadata": file["metadata"], "cells": cells}),
            false,
        )
    }

    const FORMS: &str = include_str!("../../../tests/fixtures/restart/forms.ipynb");

    #[test]
    fn keep_file_form_never_changes_a_value() {
        let file: Value = serde_json::from_str(FORMS).unwrap();
        let (mut nb, _) = Notebook::from_model(model_of_file(&file)).unwrap();
        // The editor's copy has lost every form: sorted keys, integers, clean images.
        let before = nb.to_json_pretty().unwrap();
        assert!(!before.contains(r#""w": 2.0"#), "the editor's copy holds no 2.0");

        // The changes of the Python driver's part 2: f1's outputs and metadata, f5's source.
        nb.cells[0].outputs = vec![json!({"name": "stdout", "output_type": "stream", "text": "new\n"})];
        let mut meta = nb.cells[0].metadata.as_object().unwrap().clone();
        meta.insert("execution".into(), json!({"iopub.execute_input": "2026-02-02T00:00:00.000Z"}));
        nb.cells[0].metadata = Value::Object(meta);
        nb.cells[5].source = "y = 3".into();
        let editor_text = nb.to_json_pretty().unwrap();
        let editor_value: Value = serde_json::from_str(&editor_text).unwrap();

        let kept = keep_file_form(&mut nb, file.clone(), None);
        assert_eq!(kept, 6, "every cell pairs by id");
        let after_text = nb.to_json_pretty().unwrap();
        let after: Value = serde_json::from_str(&after_text).unwrap();
        assert_eq!(norm(&after, false), norm(&editor_value, false), "no value changed");

        // And the form came back where nothing changed.
        let f = |i: usize| &after["cells"][i];
        assert_eq!(text(&f(1)["outputs"]), text(&file["cells"][1]["outputs"]), "f2 is the file's, png newline included");
        assert_eq!(text(&f(2)["outputs"]), text(&file["cells"][2]["outputs"]), "f3 is the file's: 2.0, the jpeg list, 9007199254740993");
        assert_eq!(text(f(3)), text(&file["cells"][3]), "m1 is the file's, attachments and png newline included");
        assert_eq!(text(&after["metadata"]), text(&file["metadata"]), "notebook metadata is the file's");
        // f1: the file's key order, then the new key. The new output has the
        // file's key order too (rule 3 holds for a changed output), with the
        // editor's text.
        let keys: Vec<&String> = f(0)["metadata"].as_object().unwrap().keys().collect();
        assert_eq!(keys, ["tags", "scrolled", "collapsed", "execution"]);
        assert_eq!(text(&f(0)["outputs"]), r#"[{"output_type":"stream","name":"stdout","text":"new\n"}]"#);
        assert_eq!(text(&f(5)["source"]), r#"["y = 3"]"#);
        // The pretty text of the unchanged cells is byte for byte the file's.
        assert!(after_text.contains(r#""w": 2.0"#));
        assert!(after_text.contains(r#""big": 9007199254740993"#));
        assert!(after_text.contains(r#""tiny": 1e-7"#));
    }

    #[test]
    fn keep_file_form_5mb_budget() {
        // A 4 MB png that ends in a newline in the file, and 2,000 stream
        // outputs whose keys start with output_type (not sorted).
        let png: String = "iVBORw0KGgo".chars().cycle().take(4 * 1024 * 1024).collect();
        let mut outputs = vec![json!({
            "output_type": "display_data",
            "data": {"text/plain": ["<Figure>"], "image/png": format!("{png}\n")},
            "metadata": {"needs_background": "light"},
        })];
        for i in 0..2000 {
            outputs.push(json!({"output_type": "stream", "name": "stdout", "text": [format!("line {i} {}\n", "x".repeat(300))]}));
        }
        let file = json!({
            "cells": [{"cell_type": "code", "execution_count": 1, "id": "big", "metadata": {"tags": [], "scrolled": true},
                       "outputs": outputs, "source": ["plot()"]}],
            "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3"}},
            "nbformat": 4, "nbformat_minor": 5,
        });
        let raw = serde_json::to_vec_pretty(&file).unwrap();
        assert!(raw.len() > 4_800_000 && raw.len() < 5_800_000, "{} bytes", raw.len());
        let (mut nb, _) = Notebook::from_model(model_of_file(&serde_json::from_slice(&raw).unwrap())).unwrap();

        let t0 = std::time::Instant::now();
        let parsed: Value = serde_json::from_slice(&raw).unwrap();
        let kept = keep_file_form(&mut nb, parsed, None);
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        println!("P4c {ms:.1} ms (parse + keep_file_form, {} bytes; plan target 60 ms, asserted 1000 ms)", raw.len());
        assert_eq!(kept, 1);
        assert!(ms < 1000.0, "{ms:.1} ms");
        // The newline of the png and the key order of the streams are the file's.
        let out = nb.cells[0].outputs[0]["data"]["image/png"].as_str().unwrap();
        assert!(out.ends_with('\n'));
        let keys: Vec<&String> = nb.cells[0].outputs[1].as_object().unwrap().keys().collect();
        assert_eq!(keys, ["output_type", "name", "text"]);
    }
}
