// .ipynb v4 parser/writer.
// We use serde_json::Value for cells/metadata to round-trip unknown fields exactly.

pub(crate) mod fileform;

use anyhow::{anyhow, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::Path;

pub mod lazy;
pub mod skim;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CellType {
    Code,
    Markdown,
    Raw,
}

impl CellType {
    pub fn as_str(&self) -> &'static str {
        match self {
            CellType::Code => "code",
            CellType::Markdown => "markdown",
            CellType::Raw => "raw",
        }
    }
    pub fn from_str(s: &str) -> Self {
        match s {
            "markdown" => CellType::Markdown,
            "raw" => CellType::Raw,
            _ => CellType::Code,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Notebook {
    pub nbformat: i64,
    pub nbformat_minor: i64,
    pub metadata: Value, // arbitrary JSON object preserved verbatim
    pub cells: Vec<Cell>,
}

#[derive(Debug, Clone)]
pub struct Cell {
    pub id: String,
    pub cell_type: CellType,
    pub source: String, // joined from source array
    pub execution_count: Option<u64>,
    pub outputs: Vec<Value>, // verbatim output objects
    pub metadata: Value,
    pub extra: Map<String, Value>, // any unknown fields preserved
}

impl Notebook {
    pub fn empty() -> Self {
        Self {
            nbformat: 4,
            nbformat_minor: 5,
            metadata: json!({
                "kernelspec": { "display_name": "Python 3", "language": "python", "name": "python3" },
                "language_info": { "name": "python" }
            }),
            cells: vec![Cell::new_code()],
        }
    }

    pub fn read(path: &Path) -> Result<Self> {
        match Self::read_raw(path)? {
            None => Ok(Self::empty()),
            Some(raw) => Self::parse_whole(raw, path),
        }
    }

    /// The bytes of the file at `path`, as they are (no UTF-8 pass of their
    /// own: the parse checks every string). None for a notebook that is not
    /// there to read: a non-existent or empty file is a fresh notebook, so
    /// common workflows like `touch foo.ipynb && nvim foo.ipynb` would not
    /// hit the json parser with zero bytes and fail with a confusing "EOF
    /// while parsing" error.
    fn read_raw(path: &Path) -> Result<Option<Vec<u8>>> {
        if !path.exists() {
            return Ok(None);
        }
        let raw = std::fs::read(path).with_context(|| format!("read {}", path.display()))?;
        Ok((!is_blank(&raw)).then_some(raw))
    }

    /// The notebook the whole text of `raw` is: one parse, and the parsed
    /// value moved into the cells, so no string of the file is copied again.
    /// The text is freed as soon as it is parsed.
    fn parse_whole(raw: Vec<u8>, path: &Path) -> Result<Self> {
        let v: Value = match serde_json::from_slice(&raw) {
            Ok(v) => v,
            // what a file that is not UTF-8 was told before (read_to_string)
            Err(_) if std::str::from_utf8(&raw).is_err() => {
                return Err(anyhow!("read {}: stream did not contain valid UTF-8", path.display()));
            }
            Err(e) => return Err(anyhow::Error::new(e).context(format!("parse {}", path.display()))),
        };
        drop(raw);
        Self::from_value(v).with_context(|| format!("read {}", path.display()))
    }

    /// `read` for an open that answers with stand-ins (D34): the file is read
    /// once, the image strings of 16 KiB or more are found in it without being
    /// parsed or copied (skim.rs), and only the rest is parsed. A string the
    /// answer does not need as text is copied into the model before it is
    /// built; each that the stand-ins stand for is left a token, listed in the
    /// `pending` that [`Pending::fill`] copies in after the answer. Whatever
    /// the scan does not model, the file that is not a notebook, a text serde
    /// refuses: the whole parse of `read`, so every result and every error is
    /// what `read` gives.
    pub fn read_lazy(path: &Path) -> Result<LazyRead> {
        let Some(raw) = Self::read_raw(path)? else {
            return Ok(LazyRead { nb: Self::empty(), pending: None, skimmed: 0 });
        };
        let whole = |raw: Vec<u8>| Self::parse_whole(raw, path).map(|nb| LazyRead { nb, pending: None, skimmed: 0 });
        let Some(sk) = skim::skim(&raw) else {
            return whole(raw);
        };
        let skim::Skimmed { reduced, bigs, nonce } = sk;
        let parsed = serde_json::from_slice::<Value>(&reduced);
        drop(reduced);
        let Ok(mut v) = parsed else {
            return whole(raw);
        };
        let Some(kept) = Walk::resolve(&mut v, &raw, &bigs, &nonce) else {
            return whole(raw);
        };
        let Ok(nb) = Self::from_value(v) else {
            return whole(raw);
        };
        let skimmed = bigs.len();
        let pending = (!kept.is_empty()).then(|| {
            let mut by_k = vec![None; bigs.len()];
            for (i, k) in kept.iter().enumerate() {
                by_k[k.k] = Some(i);
            }
            Pending { raw, bigs, nonce, kept, by_k }
        });
        Ok(LazyRead { nb, pending, skimmed })
    }

    /// A notebook from its JSON text (tests use it).
    #[cfg(test)]
    pub fn from_json(raw: &str) -> Result<Self> {
        Self::from_value(serde_json::from_str(raw)?)
    }

    /// A notebook from its parsed JSON, whose cells are moved, not copied.
    /// Cells are named by id in every call between the editor and the
    /// backend, and `replace_cells` treats an empty or `new_` id as a new
    /// cell, so the open gives every cell an id of its own: a cell whose id
    /// is missing, not a string, empty, starts with `new_` or repeats an
    /// earlier cell's id gets a fresh one (as nbformat's reader renames a
    /// repeated id), one that no cell of the file holds. Nothing else of a
    /// cell changes.
    pub fn from_value(v: Value) -> Result<Self> {
        let Value::Object(mut obj) = v else {
            return Err(anyhow!("not an object"));
        };
        let nbformat = obj.get("nbformat").and_then(|v| v.as_i64()).unwrap_or(4);
        let nbformat_minor = obj.get("nbformat_minor").and_then(|v| v.as_i64()).unwrap_or(5);
        let metadata = obj.remove("metadata").unwrap_or_else(|| json!({}));
        let Some(Value::Array(cells_arr)) = obj.remove("cells") else {
            return Err(anyhow!("missing cells array"));
        };
        // Every string id the file's cells hold: a fresh id never takes one.
        let mut taken: HashSet<String> = cells_arr
            .iter()
            .filter_map(|c| c.get("id").and_then(Value::as_str).map(str::to_string))
            .collect();
        // The ids the cells read so far have (kept or given).
        let mut seen: HashSet<String> = HashSet::with_capacity(cells_arr.len());
        let mut cells = Vec::with_capacity(cells_arr.len());
        for c in cells_arr {
            let given = c.get("id").and_then(Value::as_str);
            let usable = given.is_some_and(|g| !g.is_empty() && !g.starts_with("new_") && !seen.contains(g));
            let mut cell = Cell::from_json(c)?;
            if !usable {
                let mut fresh = new_cell_id();
                while taken.contains(&fresh) {
                    fresh = new_cell_id();
                }
                taken.insert(fresh.clone());
                cell.id = fresh;
            }
            seen.insert(cell.id.clone());
            cells.push(cell);
        }
        Ok(Self {
            nbformat,
            nbformat_minor,
            metadata,
            cells,
        })
    }

    /// The editor's copy of a notebook (restore_session). The model arrives
    /// as JSON and is consumed: outputs move into the notebook, never cloned.
    /// Returns the notebook and its cell ids in order. An id that is empty,
    /// starts with "new_" or repeats an earlier cell gets a fresh one, which
    /// the reply hands back so the editor can remap its cells. The numbers
    /// listed in `int_patches` are put back first (see apply_int_patches).
    /// Objects are in sorted order here; restore_session gives the file's
    /// order back to what did not change (see fileform.rs).
    pub fn from_model(mut m: Value) -> Result<(Notebook, Vec<String>)> {
        apply_int_patches(&mut m)?;
        let Value::Object(mut root) = m else {
            return Err(anyhow!("model must be an object"));
        };
        let nbformat = root.get("nbformat").and_then(|v| v.as_i64()).unwrap_or(4);
        let nbformat_minor = root.get("nbformat_minor").and_then(|v| v.as_i64()).unwrap_or(5);
        let mut metadata = object_or_empty(root.remove("metadata"), "metadata")?;
        canonical(&mut metadata);
        let cells_arr = match root.remove("cells") {
            Some(Value::Array(a)) => a,
            _ => return Err(anyhow!("cells array required")),
        };
        let mut seen: HashSet<String> = HashSet::with_capacity(cells_arr.len());
        let mut cells = Vec::with_capacity(cells_arr.len().max(1));
        for (i, cv) in cells_arr.into_iter().enumerate() {
            cells.push(cell_from_model(i, cv, &mut seen)?);
        }
        if cells.is_empty() {
            cells.push(Cell::new_code());
        }
        let ids = cells.iter().map(|c| c.id.clone()).collect();
        Ok((Notebook { nbformat, nbformat_minor, metadata, cells }, ids))
    }

    /// The notebook as JSON text, with its own metadata (tests use it).
    #[cfg(test)]
    pub fn to_json_pretty(&self) -> Result<String> {
        self.to_json_pretty_with(self.metadata.clone())
    }

    /// The notebook as JSON text, with `metadata` in place of the notebook's
    /// own. The notebook is not changed.
    pub fn to_json_pretty_with(&self, metadata: Value) -> Result<String> {
        let mut root = Map::new();
        let cells: Vec<Value> = self.cells.iter().map(|c| c.to_json()).collect();
        root.insert("cells".to_string(), Value::Array(cells));
        root.insert("metadata".to_string(), metadata);
        root.insert("nbformat".to_string(), json!(self.nbformat));
        root.insert("nbformat_minor".to_string(), json!(self.nbformat_minor));
        let v = Value::Object(root);
        Ok(serde_json::to_string_pretty(&v)? + "\n")
    }

    /// Writes the notebook with `metadata` in place of its own. The notebook
    /// keeps its metadata: a save never changes what is in memory.
    pub fn write_with_metadata(&self, path: &Path, metadata: Value) -> Result<()> {
        let s = self.to_json_pretty_with(metadata)?;
        std::fs::write(path, s).with_context(|| format!("write {}", path.display()))?;
        Ok(())
    }

    pub fn kernel_name(&self) -> Option<String> {
        self.metadata
            .get("kernelspec")
            .and_then(|k| k.get("name"))
            .and_then(|v| v.as_str())
            .map(|s| s.to_string())
    }

    /// The notebook's language, read the way the editor reads it for the
    /// buffer's filetype (`language_filetype` in lua/jupynvim/init.lua), so
    /// a decision made here for a notebook matches the one the editor makes
    /// for it: kernelspec.language first, then language_info.name, each
    /// trimmed and in lower case. Every spelling of Python (`python3`,
    /// `Python 3`, `ipython`) is `python`; a name that means no language yet
    /// (`plaintext`, which VS Code saves before a kernel is picked, `text`,
    /// or empty) is passed over. None: no language at all, which the editor
    /// takes for Python. Used for the project env a start takes (Python
    /// only) and to find a kernel of the same language when the one named by
    /// kernelspec.name is not installed.
    pub fn kernel_language(&self) -> Option<String> {
        let field = |obj: &str, key: &str| {
            self.metadata
                .get(obj)
                .and_then(|o| o.get(key))
                .and_then(|v| v.as_str())
                .and_then(language_name)
        };
        field("kernelspec", "language").or_else(|| field("language_info", "name"))
    }
}

/// The whitespace Lua's `%s` matches, which the editor's reading trims.
fn lua_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\x0b' | '\x0c' | '\r')
}

/// One language field as the editor reads it (`norm` in
/// `language_filetype`): trimmed and in lower case, `python` for every
/// spelling of Python (`i?python`, then optional space, then digits and
/// dots), None for a name that means no language.
pub(crate) fn language_name(raw: &str) -> Option<String> {
    let v = raw.trim_matches(lua_space).to_ascii_lowercase();
    if matches!(v.as_str(), "" | "plaintext" | "text") {
        return None;
    }
    let rest = v.strip_prefix('i').unwrap_or(&v);
    if let Some(version) = rest.strip_prefix("python") {
        let version = version.trim_start_matches(lua_space);
        if version.chars().all(|c| c == '.' || c.is_ascii_digit()) {
            return Some("python".to_string());
        }
    }
    Some(v)
}

impl Cell {
    pub fn new_code() -> Self {
        Self {
            id: new_cell_id(),
            cell_type: CellType::Code,
            source: String::new(),
            execution_count: None,
            outputs: Vec::new(),
            metadata: json!({}),
            extra: Map::new(),
        }
    }

    pub fn new_markdown(source: impl Into<String>) -> Self {
        Self {
            id: new_cell_id(),
            cell_type: CellType::Markdown,
            source: source.into(),
            execution_count: None,
            outputs: Vec::new(),
            metadata: json!({}),
            extra: Map::new(),
        }
    }

    /// A cell from its JSON, whose values are moved, not copied. Members
    /// not named here stay in `extra`, in the order the file has them.
    pub fn from_json(v: Value) -> Result<Self> {
        let Value::Object(obj) = v else {
            return Err(anyhow!("cell not object"));
        };
        let (mut cell_type, mut id, mut source, mut execution_count, mut outputs, mut metadata) =
            (None, None, None, None, None, None);
        let mut extra = Map::new();
        for (k, v) in obj {
            match k.as_str() {
                "cell_type" => cell_type = Some(v),
                "id" => id = Some(v),
                "source" => source = Some(v),
                "execution_count" => execution_count = Some(v),
                "outputs" => outputs = Some(v),
                "metadata" => metadata = Some(v),
                // Preserve any other fields verbatim
                _ => {
                    extra.insert(k, v);
                }
            }
        }
        let cell_type = cell_type
            .as_ref()
            .and_then(|v| v.as_str())
            .map(CellType::from_str)
            .unwrap_or(CellType::Code);
        let id = match id {
            Some(Value::String(s)) => s,
            _ => new_cell_id(),
        };
        let source = match source {
            Some(Value::String(s)) => s,
            Some(Value::Array(arr)) => arr
                .iter()
                .filter_map(|v| v.as_str())
                .collect::<Vec<&str>>()
                .join(""),
            _ => String::new(),
        };
        let execution_count = execution_count.and_then(|v| v.as_u64());
        let outputs = match outputs {
            Some(Value::Array(a)) => a,
            _ => Vec::new(),
        };
        let metadata = metadata.unwrap_or_else(|| json!({}));
        Ok(Self {
            id,
            cell_type,
            source,
            execution_count,
            outputs,
            metadata,
            extra,
        })
    }

    pub fn to_json(&self) -> Value {
        let mut obj = Map::new();
        obj.insert("cell_type".to_string(), json!(self.cell_type.as_str()));
        obj.insert("id".to_string(), json!(self.id));
        obj.insert("metadata".to_string(), self.metadata.clone());
        // source as array of lines (Jupyter convention): keep trailing \n on all but last
        obj.insert("source".to_string(), source_to_array(&self.source));
        if matches!(self.cell_type, CellType::Code) {
            obj.insert(
                "execution_count".to_string(),
                self.execution_count
                    .map(|n| json!(n))
                    .unwrap_or(Value::Null),
            );
            // "transient" only lives in memory, so update_display_data can
            // find its target. It is not part of nbformat and never saved.
            let outputs = self.outputs.iter().map(|o| {
                let mut o = o.clone();
                if let Some(m) = o.as_object_mut() {
                    m.remove("transient");
                }
                o
            }).collect();
            obj.insert("outputs".to_string(), Value::Array(outputs));
        }
        for (k, v) in &self.extra {
            obj.insert(k.clone(), v.clone());
        }
        Value::Object(obj)
    }
}

/// A string of the model that is still a token: the open's skim took its text
/// out of the file's, and the stand-in made from the file's bytes stands for it.
#[derive(Debug)]
pub struct Kept {
    /// The cell, in the file's order.
    pub cell: usize,
    /// The output, 0-based, in the cell.
    pub output: usize,
    /// The image type, the key of the member in the output's `data`.
    pub mime: String,
    /// The body, in file order.
    pub k: usize,
    /// What the stand-in says of it.
    pub head: lazy::Head,
}

/// What an open that skimmed the file has left to do after its answer: the
/// file's bytes and the tokens of the model they replace.
#[derive(Debug)]
pub struct Pending {
    raw: Vec<u8>,
    bigs: Vec<skim::Big>,
    nonce: String,
    kept: Vec<Kept>,
    /// For each body, its place in `kept`.
    by_k: Vec<Option<usize>>,
}

impl Pending {
    /// The number of strings [`fill`](Self::fill) copies in.
    pub fn len(&self) -> usize {
        self.kept.len()
    }

    /// What the stand-in of `v` says, when `v` is a token of this open that
    /// stands for a kept string.
    pub fn head(&self, v: &Value) -> Option<&lazy::Head> {
        let k = skim::token_index(v.as_str()?, &self.nonce, self.bigs.len())?;
        self.by_k[k].map(|i| &self.kept[i].head)
    }

    /// Copies each kept string into `nb`, in place of its token; returns the
    /// number copied. A slot that no longer holds the token is left as it is
    /// (the notebook's write lock is held from before the session is visible
    /// until this ends, so none is).
    pub fn fill(self, nb: &mut Notebook) -> usize {
        let mut n = 0;
        for kp in &self.kept {
            let slot = nb
                .cells
                .get_mut(kp.cell)
                .and_then(|c| c.outputs.get_mut(kp.output))
                .and_then(|o| o.get_mut("data"))
                .and_then(|d| d.get_mut(kp.mime.as_str()));
            let Some(slot) = slot else { continue };
            if slot.as_str().and_then(|s| skim::token_index(s, &self.nonce, self.bigs.len())) != Some(kp.k) {
                continue;
            }
            *slot = Value::String(skim::joined(&skim::parts(&self.raw, &self.bigs[kp.k])));
            n += 1;
        }
        n
    }
}

/// A notebook read for an open that answers with stand-ins.
#[derive(Debug)]
pub struct LazyRead {
    pub nb: Notebook,
    /// The strings the model holds as tokens until the answer is out; None
    /// when it holds none.
    pub pending: Option<Pending>,
    /// The bodies the skim took out of the text (0: the whole parse ran).
    pub skimmed: usize,
}

/// The walk that makes the model of a skimmed file: every token of the parsed
/// tree becomes its string, except where a stand-in is made, which stays a
/// token (with its head) for [`Pending`].
struct Walk<'a> {
    raw: &'a [u8],
    bigs: &'a [skim::Big],
    nonce: &'a str,
    seen: Vec<bool>,
    kept: Vec<Kept>,
}

impl<'a> Walk<'a> {
    /// The tokens left in `v` (a notebook's tree), or None when it is not a
    /// tree the skim made (a token seen twice): the whole parse then decides.
    fn resolve(v: &mut Value, raw: &'a [u8], bigs: &'a [skim::Big], nonce: &'a str) -> Option<Vec<Kept>> {
        let mut w = Walk { raw, bigs, nonce, seen: vec![false; bigs.len()], kept: Vec::new() };
        w.root(v).ok()?;
        Some(w.kept)
    }

    /// The body `s` is the token of, once.
    fn token(&mut self, s: &str) -> Result<Option<usize>, ()> {
        if !s.starts_with(skim::TOKEN_HEAD) {
            return Ok(None);
        }
        let Some(k) = skim::token_index(s, self.nonce, self.bigs.len()) else {
            return Ok(None);
        };
        if std::mem::replace(&mut self.seen[k], true) {
            return Err(());
        }
        Ok(Some(k))
    }

    /// Any value: a token in it is its string.
    fn other(&mut self, v: &mut Value) -> Result<(), ()> {
        match v {
            Value::String(s) => {
                if let Some(k) = self.token(s)? {
                    *v = Value::String(skim::joined(&skim::parts(self.raw, &self.bigs[k])));
                }
            }
            Value::Array(a) => {
                for x in a {
                    self.other(x)?;
                }
            }
            Value::Object(m) => {
                for (_, x) in m.iter_mut() {
                    self.other(x)?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// The notebook: `cells` is where stand-ins are.
    fn root(&mut self, v: &mut Value) -> Result<(), ()> {
        let Value::Object(m) = v else { return self.other(v) };
        for (k, x) in m.iter_mut() {
            match x {
                Value::Array(cells) if k == "cells" => {
                    for (i, c) in cells.iter_mut().enumerate() {
                        self.cell(i, c)?;
                    }
                }
                _ => self.other(x)?,
            }
        }
        Ok(())
    }

    fn cell(&mut self, i: usize, v: &mut Value) -> Result<(), ()> {
        let Value::Object(m) = v else { return self.other(v) };
        for (k, x) in m.iter_mut() {
            match x {
                Value::Array(outputs) if k == "outputs" => {
                    for (j, o) in outputs.iter_mut().enumerate() {
                        self.output(i, j, o)?;
                    }
                }
                _ => self.other(x)?,
            }
        }
        Ok(())
    }

    fn output(&mut self, i: usize, j: usize, v: &mut Value) -> Result<(), ()> {
        let Value::Object(m) = v else { return self.other(v) };
        // a stand-in is made in the data of these two types of output (lazy.rs shows_data)
        let shows = matches!(m.get("output_type").and_then(Value::as_str), Some("display_data" | "execute_result"));
        for (k, x) in m.iter_mut() {
            match x {
                Value::Object(data) if shows && k == "data" => {
                    for (mime, member) in data.iter_mut() {
                        self.member(i, j, mime, member)?;
                    }
                }
                _ => self.other(x)?,
            }
        }
        Ok(())
    }

    /// A member of the `data` of the output `j` of cell `i`: a token of an
    /// image type stays one when its stand-in can be made from the file's
    /// bytes, else it is its string.
    fn member(&mut self, i: usize, j: usize, mime: &str, v: &mut Value) -> Result<(), ()> {
        let image = mime == lazy::SVG_MIME || lazy::RASTER_MIMES.contains(&mime);
        let Some(k) = (match v {
            Value::String(s) if image => self.token(s)?,
            _ => None,
        }) else {
            return self.other(v);
        };
        let parts = skim::parts(self.raw, &self.bigs[k]);
        match lazy::head_of(mime, &parts, false) {
            Some(head) => self.kept.push(Kept { cell: i, output: j, mime: mime.to_string(), k, head }),
            None => *v = Value::String(skim::joined(&parts)),
        }
        Ok(())
    }
}

/// A file of nothing but white space (as `str::trim` takes it) holds no
/// notebook. Read only as far as the first other character, so a notebook
/// costs a byte or two.
fn is_blank(raw: &[u8]) -> bool {
    // ASCII's white space as `char::is_whitespace` has it: tab to carriage return, space
    match raw.iter().find(|&&c| !matches!(c, b'\t'..=b'\r' | b' ')) {
        None => true,
        Some(c) if c.is_ascii() => false,
        // white space beyond ASCII (U+00A0, U+3000 ...) is rare: the whole
        // text decides, as it did when the file was read as a string
        Some(_) => std::str::from_utf8(raw).is_ok_and(|s| s.trim().is_empty()),
    }
}

fn source_to_array(src: &str) -> Value {
    if src.is_empty() {
        return Value::Array(vec![]);
    }
    let mut lines: Vec<String> = src.split_inclusive('\n').map(|s| s.to_string()).collect();
    if lines.is_empty() {
        lines.push(src.to_string());
    }
    Value::Array(lines.into_iter().map(Value::String).collect())
}

pub(crate) fn new_cell_id() -> String {
    // Jupyter cell ids are short opaque strings; use first 8 hex of UUID
    let u = uuid::Uuid::new_v4();
    let s = u.simple().to_string();
    s[..8].to_string()
}

/// Sorts every object's keys, recursively. nbformat's writer (Jupyter and
/// VS Code) writes sorted keys, so a value of a restored notebook that has no
/// counterpart in the notebook's file saves in that layout. restore_session
/// then gives every value the editor did not change the form it has in the
/// file (fileform.rs).
pub fn canonical(v: &mut Value) {
    match v {
        Value::Object(m) => {
            m.sort_keys();
            for child in m.values_mut() {
                canonical(child);
            }
        }
        Value::Array(a) => {
            for child in a.iter_mut() {
                canonical(child);
            }
        }
        _ => {}
    }
}

/// An object field of the model. Missing, null and an empty array (what an
/// empty Lua table becomes) are an empty object; any other non-object is an
/// error that names the field.
fn object_or_empty(v: Option<Value>, what: &str) -> Result<Value> {
    match v {
        None | Some(Value::Null) => Ok(json!({})),
        Some(Value::Array(a)) if a.is_empty() => Ok(json!({})),
        Some(o @ Value::Object(_)) => Ok(o),
        Some(_) => Err(anyhow!("{what} must be an object")),
    }
}

/// One step of an int_patches path: an object key or an array position.
enum PatchStep {
    Key(String),
    Index(usize),
}

/// Puts back the numbers the editor's msgpack encoder writes wrong (its
/// decoder is right, but its encoder writes -4294967297 as -1, for example).
/// The editor sends `int_patches`: a list of `[path, text]`. Each path starts
/// at `metadata` or `cells` and walks object keys and 0-based array positions
/// to a number, and each text is that number in decimal. The text is parsed
/// as i64, else u64, else a finite f64, and replaces the number before
/// anything else reads the model. The key is removed from the model; a
/// missing or null key means no patches. Errors name the patch index.
fn apply_int_patches(m: &mut Value) -> Result<()> {
    let patches = match m.as_object_mut().and_then(|o| o.remove("int_patches")) {
        None | Some(Value::Null) => return Ok(()),
        Some(Value::Array(list)) => list,
        Some(_) => return Err(anyhow!("int_patches must be an array")),
    };
    for (j, item) in patches.into_iter().enumerate() {
        let (path, text) = patch_parts(j, item)?;
        let mut target: &mut Value = &mut *m;
        for step in &path {
            target = step_into(target, step).ok_or_else(|| anyhow!("int_patches {j}: path not found"))?;
        }
        if !target.is_number() {
            return Err(anyhow!("int_patches {j}: target is not a number"));
        }
        *target = patch_number(&text).ok_or_else(|| anyhow!("int_patches {j}: bad number"))?;
    }
    Ok(())
}

/// The path and the text of one patch, or an error naming the patch index.
fn patch_parts(j: usize, item: Value) -> Result<(Vec<PatchStep>, String)> {
    let malformed = || anyhow!("int_patches {j}: malformed");
    let Value::Array(pair) = item else {
        return Err(malformed());
    };
    let [path, text]: [Value; 2] = pair.try_into().map_err(|_| malformed())?;
    let Value::String(text) = text else {
        return Err(malformed());
    };
    let Value::Array(steps) = path else {
        return Err(malformed());
    };
    let mut path = Vec::with_capacity(steps.len());
    for (i, step) in steps.into_iter().enumerate() {
        path.push(match step {
            Value::String(k) if i == 0 => {
                if k != "metadata" && k != "cells" {
                    return Err(malformed());
                }
                PatchStep::Key(k)
            }
            Value::String(k) => PatchStep::Key(k),
            Value::Number(n) if i > 0 => match n.as_u64() {
                Some(u) => PatchStep::Index(u as usize),
                None => return Err(malformed()),
            },
            _ => return Err(malformed()),
        });
    }
    if path.is_empty() {
        return Err(malformed());
    }
    Ok((path, text))
}

/// The child of `v` that a patch step names, or nothing when there is none.
fn step_into<'a>(v: &'a mut Value, step: &PatchStep) -> Option<&'a mut Value> {
    match (v, step) {
        (Value::Object(o), PatchStep::Key(k)) => o.get_mut(k.as_str()),
        (Value::Array(a), PatchStep::Index(i)) => a.get_mut(*i),
        _ => None,
    }
}

/// The number a patch text names: i64, else u64, else a finite f64.
fn patch_number(text: &str) -> Option<Value> {
    if let Ok(i) = text.parse::<i64>() {
        return Some(Value::from(i));
    }
    if let Ok(u) = text.parse::<u64>() {
        return Some(Value::from(u));
    }
    text.parse::<f64>().ok().filter(|f| f.is_finite()).map(Value::from)
}

/// One cell of a restore_session model. Errors name the cell index.
fn cell_from_model(i: usize, v: Value, seen: &mut HashSet<String>) -> Result<Cell> {
    let Value::Object(mut co) = v else {
        return Err(anyhow!("cell {i}: not an object"));
    };
    let cell_type = match co.remove("cell_type") {
        Some(Value::String(s)) if s == "code" => CellType::Code,
        Some(Value::String(s)) if s == "markdown" => CellType::Markdown,
        Some(Value::String(s)) if s == "raw" => CellType::Raw,
        _ => return Err(anyhow!("cell {i}: cell_type must be code, markdown or raw")),
    };
    let given = match co.remove("id") {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => s,
        Some(_) => return Err(anyhow!("cell {i}: id must be a string")),
    };
    let id = if given.is_empty() || given.starts_with("new_") || seen.contains(&given) {
        let mut fresh = new_cell_id();
        while seen.contains(&fresh) {
            fresh = new_cell_id();
        }
        fresh
    } else {
        given
    };
    seen.insert(id.clone());
    let source = match co.remove("source") {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => s,
        Some(Value::Array(lines)) => {
            let mut s = String::new();
            for (j, line) in lines.iter().enumerate() {
                match line {
                    Value::String(t) => s.push_str(t),
                    _ => return Err(anyhow!("cell {i}: source line {j} is not a string")),
                }
            }
            s
        }
        Some(_) => return Err(anyhow!("cell {i}: source must be a string or an array of strings")),
    };
    let execution_count = co.remove("execution_count").and_then(|v| v.as_u64());
    let outputs_val = co.remove("outputs");
    // Only code cells keep outputs, as Cell::to_json writes them.
    let outputs = if matches!(cell_type, CellType::Code) {
        outputs_from_model(i, outputs_val)?
    } else {
        Vec::new()
    };
    let metadata = {
        let mut m = object_or_empty(co.remove("metadata"), &format!("cell {i}: metadata"))?;
        canonical(&mut m);
        m
    };
    let extra = {
        let mut e = object_or_empty(co.remove("extra"), &format!("cell {i}: extra"))?;
        if let Value::Object(m) = &mut e {
            for key in ["cell_type", "id", "source", "execution_count", "outputs", "metadata"] {
                m.remove(key);
            }
        }
        canonical(&mut e);
        match e {
            Value::Object(m) => m,
            _ => Map::new(),
        }
    };
    Ok(Cell {
        id,
        cell_type,
        source,
        execution_count,
        outputs,
        metadata,
        extra,
    })
}

/// The outputs of one code cell. Keys starting with "_" are the editor's
/// private fields and are dropped. An empty array where an object belongs
/// (data, metadata, transient) becomes an empty object.
fn outputs_from_model(i: usize, v: Option<Value>) -> Result<Vec<Value>> {
    let list = match v {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(Value::Array(list)) => list,
        Some(_) => return Err(anyhow!("cell {i}: outputs must be an array")),
    };
    let mut out = Vec::with_capacity(list.len());
    for (j, ov) in list.into_iter().enumerate() {
        let Value::Object(mut om) = ov else {
            return Err(anyhow!("cell {i}: output {j} is not an object"));
        };
        om.retain(|k, _| !k.starts_with('_'));
        for key in ["data", "metadata", "transient"] {
            if matches!(om.get(key), Some(Value::Array(a)) if a.is_empty()) {
                om.insert(key.to_string(), json!({}));
            }
        }
        let mut o = Value::Object(om);
        canonical(&mut o);
        out.push(o);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_roundtrip() {
        let nb = Notebook::empty();
        let j = nb.to_json_pretty().unwrap();
        let parsed = Notebook::from_json(&j).unwrap();
        assert_eq!(parsed.cells.len(), 1);
    }

    #[test]
    fn parse_minimal_ipynb() {
        let raw = r#"{
            "cells": [
                {"cell_type":"code","id":"abc","metadata":{},"source":["print('hi')\n","print('again')"],"execution_count":1,"outputs":[]}
            ],
            "metadata":{},
            "nbformat":4,"nbformat_minor":5
        }"#;
        let nb = Notebook::from_json(raw).unwrap();
        assert_eq!(nb.cells[0].source, "print('hi')\nprint('again')");
        assert_eq!(nb.cells[0].execution_count, Some(1));
    }

    #[test]
    fn source_array_roundtrip() {
        let nb = Notebook::from_json(
            r#"{"cells":[{"cell_type":"code","id":"x","metadata":{},"source":"a\nb\nc","execution_count":null,"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#,
        ).unwrap();
        let js = nb.to_json_pretty().unwrap();
        assert!(js.contains("\"a\\n\""));
        assert!(js.contains("\"b\\n\""));
        assert!(js.contains("\"c\""));
    }

    #[test]
    fn execution_metadata_survives_save_load() {
        // The execution-timing display persists across save+reopen by riding
        // in cell metadata.execution (the same keys JupyterLab records). The
        // save path must NOT drop it.
        let src = r#"{"cells":[{"cell_type":"code","id":"x","metadata":{"execution":{"iopub.execute_input":"2026-06-13T00:00:00.100Z","shell.execute_reply":"2026-06-13T00:00:00.450Z"}},"source":"x=1","execution_count":4,"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#;
        let nb = Notebook::from_json(src).unwrap();
        let js = nb.to_json_pretty().unwrap();
        assert!(js.contains("iopub.execute_input"), "execute_input stamp lost on save");
        assert!(js.contains("shell.execute_reply"), "execute_reply stamp lost on save");
        // and a second round-trip is stable
        let js2 = Notebook::from_json(&js).unwrap().to_json_pretty().unwrap();
        assert!(js2.contains("shell.execute_reply"));
    }

    fn is_fresh(id: &str) -> bool {
        id.len() == 8 && id.chars().all(|c| c.is_ascii_digit() || ('a'..='f').contains(&c))
    }

    fn err_of(m: Value) -> String {
        match Notebook::from_model(m) {
            Ok(_) => panic!("a malformed model was accepted"),
            Err(e) => format!("{e:#}"),
        }
    }

    #[test]
    fn from_model_keeps_everything_the_editor_sends() {
        // Input keys are deliberately out of order: the saved file has sorted
        // nested keys, the way nbformat's own writer lays them out.
        let m = json!({
            "path": "nb.ipynb",
            "nbformat_minor": 4,
            "nbformat": 4,
            "metadata": {
                "kernelspec": { "name": "python3", "language": "python", "display_name": "Python 3" },
                "custom": { "b": 2, "a": [1, { "z": 1, "y": "é" }] }
            },
            "cells": [
                {
                    "source": "# Title\n\n![d](data:image/png;base64,AAAA)",
                    "id": "md1",
                    "cell_type": "markdown",
                    "metadata": { "tags": ["intro"] },
                    "extra": {
                        "zeta": 1,
                        "attachments": {
                            "z.png": { "image/png": "ZZZZ" },
                            "a.png": { "video/mp4": "BBBB", "image/png": "AAAA" }
                        }
                    }
                },
                {
                    "cell_type": "code",
                    "id": "c1",
                    "source": ["x = 1\n", "print(x)"],
                    "execution_count": 3,
                    "metadata": {
                        "execution": {
                            "shell.execute_reply": "2026-01-01T00:00:00.250Z",
                            "iopub.execute_input": "2026-01-01T00:00:00.000Z"
                        },
                        "b": 1,
                        "a": 2
                    },
                    "outputs": [ { "text": "1\n", "output_type": "stream", "name": "stdout" } ]
                }
            ]
        });
        let (nb, ids) = Notebook::from_model(m).unwrap();
        assert_eq!(nb.nbformat_minor, 4);
        assert_eq!(ids, vec!["md1".to_string(), "c1".to_string()]);
        let expected = r##"{
  "cells": [
    {
      "cell_type": "markdown",
      "id": "md1",
      "metadata": {
        "tags": [
          "intro"
        ]
      },
      "source": [
        "# Title\n",
        "\n",
        "![d](data:image/png;base64,AAAA)"
      ],
      "attachments": {
        "a.png": {
          "image/png": "AAAA",
          "video/mp4": "BBBB"
        },
        "z.png": {
          "image/png": "ZZZZ"
        }
      },
      "zeta": 1
    },
    {
      "cell_type": "code",
      "id": "c1",
      "metadata": {
        "a": 2,
        "b": 1,
        "execution": {
          "iopub.execute_input": "2026-01-01T00:00:00.000Z",
          "shell.execute_reply": "2026-01-01T00:00:00.250Z"
        }
      },
      "source": [
        "x = 1\n",
        "print(x)"
      ],
      "execution_count": 3,
      "outputs": [
        {
          "name": "stdout",
          "output_type": "stream",
          "text": "1\n"
        }
      ]
    }
  ],
  "metadata": {
    "custom": {
      "a": [
        1,
        {
          "y": "é",
          "z": 1
        }
      ],
      "b": 2
    },
    "kernelspec": {
      "display_name": "Python 3",
      "language": "python",
      "name": "python3"
    }
  },
  "nbformat": 4,
  "nbformat_minor": 4
}
"##;
        assert_eq!(nb.to_json_pretty().unwrap(), expected);
    }

    #[test]
    fn from_model_gives_fresh_ids_to_new_empty_and_duplicate_ids() {
        let m = json!({ "cells": [
            { "cell_type": "code", "id": "", "source": "a" },
            { "cell_type": "code", "id": "new_1", "source": "b" },
            { "cell_type": "code", "id": "dup", "source": "c" },
            { "cell_type": "code", "id": "dup", "source": "d" },
            { "cell_type": "code", "id": "keep", "source": "e" }
        ]});
        let (nb, ids) = Notebook::from_model(m).unwrap();
        assert_eq!(ids.len(), 5);
        assert!(is_fresh(&ids[0]), "empty id not replaced: {}", ids[0]);
        assert!(is_fresh(&ids[1]), "new_ id not replaced: {}", ids[1]);
        assert_eq!(ids[2], "dup");
        assert!(is_fresh(&ids[3]), "duplicate id not replaced: {}", ids[3]);
        assert_eq!(ids[4], "keep");
        let distinct: std::collections::HashSet<&String> = ids.iter().collect();
        assert_eq!(distinct.len(), 5, "ids not distinct: {ids:?}");
        let cell_ids: Vec<String> = nb.cells.iter().map(|c| c.id.clone()).collect();
        assert_eq!(cell_ids, ids);
    }

    #[test]
    fn from_json_gives_fresh_ids_to_unusable_and_repeated_ids() {
        // Every cell of a session is named by its id in each call between the
        // editor and the backend, so the open gives a cell whose id is missing,
        // not a string, empty, a "new_" placeholder or one an earlier cell has
        // an id of its own. The ids the file uses well stay, and nothing else
        // of a cell changes.
        let raw = r#"{"cells": [
            {"cell_type": "code", "id": "", "metadata": {}, "source": "a", "execution_count": null, "outputs": []},
            {"cell_type": "code", "id": "new_1", "metadata": {}, "source": "b", "execution_count": null, "outputs": []},
            {"cell_type": "code", "id": "dup", "metadata": {}, "source": "c", "execution_count": null, "outputs": []},
            {"cell_type": "code", "id": "dup", "metadata": {"z": 2}, "source": "d", "execution_count": 3,
             "outputs": [{"output_type": "stream", "name": "stdout", "text": ["out\n"]}], "tags_extra": [1]},
            {"cell_type": "code", "id": "keep", "metadata": {}, "source": "e", "execution_count": null, "outputs": []},
            {"cell_type": "code", "metadata": {}, "source": "f", "execution_count": null, "outputs": []},
            {"cell_type": "code", "id": "abc12345", "metadata": {}, "source": "g", "execution_count": null, "outputs": []},
            {"cell_type": "markdown", "id": 7, "metadata": {}, "source": "h"}
        ], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#;
        let nb = Notebook::from_json(raw).unwrap();
        let ids: Vec<&str> = nb.cells.iter().map(|c| c.id.as_str()).collect();
        for k in [0, 1, 3, 5, 7] {
            assert!(is_fresh(ids[k]), "cell {k}: not replaced: {ids:?}");
        }
        assert_eq!(ids[2], "dup");
        assert_eq!(ids[4], "keep");
        assert_eq!(ids[6], "abc12345");
        let distinct: HashSet<&str> = ids.iter().copied().collect();
        assert_eq!(distinct.len(), 8, "ids not distinct: {ids:?}");
        // Nothing else of the renamed cell changed.
        let c = &nb.cells[3];
        assert_eq!(c.metadata, json!({"z": 2}));
        assert_eq!(c.source, "d");
        assert_eq!(c.execution_count, Some(3));
        assert_eq!(c.outputs.len(), 1);
        assert_eq!(c.outputs[0]["name"], "stdout");
        assert_eq!(c.extra["tags_extra"], json!([1]));
        // A file whose ids are all fine is read as it was: the ids stay, in order.
        let nb = Notebook::from_json(
            r#"{"cells":[{"cell_type":"code","id":"a","metadata":{},"source":"","execution_count":null,"outputs":[]},
                          {"cell_type":"code","id":"b","metadata":{},"source":"","execution_count":null,"outputs":[]}],
                "metadata":{},"nbformat":4,"nbformat_minor":5}"#,
        )
        .unwrap();
        assert_eq!(nb.cells.iter().map(|c| c.id.as_str()).collect::<Vec<_>>(), ["a", "b"]);
    }

    #[test]
    fn from_json_ids_budget() {
        // 10,000 cells that all claim the id x: every one gets its own id.
        let cell = r#"{"cell_type":"code","id":"x","metadata":{},"source":"","execution_count":null,"outputs":[]}"#;
        let raw = format!(
            r#"{{"cells":[{}],"metadata":{{}},"nbformat":4,"nbformat_minor":5}}"#,
            vec![cell; 10_000].join(",")
        );
        let t0 = std::time::Instant::now();
        let nb = Notebook::from_json(&raw).unwrap();
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        println!("{ms:.1} ms (from_json of 10,000 cells with one id; asserted 1000 ms)");
        let distinct: HashSet<&str> = nb.cells.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(nb.cells.len(), 10_000);
        assert_eq!(distinct.len(), 10_000, "ids not distinct");
        assert_eq!(nb.cells[0].id, "x", "the first cell keeps its id");
        assert!(ms < 1000.0, "{ms:.1} ms");
    }

    #[test]
    fn from_model_turns_empty_arrays_into_objects() {
        let m = json!({
            "metadata": [],
            "cells": [{
                "cell_type": "code",
                "id": "c1",
                "source": "1",
                "execution_count": null,
                "metadata": [],
                "outputs": [{
                    "output_type": "execute_result",
                    "execution_count": 1,
                    "data": [],
                    "metadata": [],
                    "transient": []
                }]
            }]
        });
        let (nb, _) = Notebook::from_model(m).unwrap();
        assert_eq!(nb.metadata, json!({}));
        assert_eq!(nb.cells[0].metadata, json!({}));
        let o = &nb.cells[0].outputs[0];
        assert_eq!(o["data"], json!({}));
        assert_eq!(o["metadata"], json!({}));
        assert_eq!(o["transient"], json!({}));
        let saved: Value = serde_json::from_str(&nb.to_json_pretty().unwrap()).unwrap();
        assert_eq!(saved["metadata"], json!({}));
        assert_eq!(saved["cells"][0]["metadata"], json!({}));
        assert_eq!(saved["cells"][0]["outputs"][0]["data"], json!({}));
        assert_eq!(saved["cells"][0]["outputs"][0]["metadata"], json!({}));
        assert!(saved["cells"][0]["outputs"][0].get("transient").is_none());
    }

    #[test]
    fn from_model_drops_private_output_keys() {
        // _rev is the editor's private revision counter: it never reaches the
        // file. transient is kept in memory (update_display_data finds its
        // target through it) and is left out of the saved file, as always.
        let m = json!({ "cells": [{
            "cell_type": "code",
            "id": "c1",
            "source": "",
            "outputs": [{
                "output_type": "display_data",
                "data": { "text/plain": "x" },
                "metadata": {},
                "transient": { "display_id": "h" },
                "_rev": 7
            }]
        }]});
        let (nb, _) = Notebook::from_model(m).unwrap();
        let o = &nb.cells[0].outputs[0];
        assert!(o.get("_rev").is_none(), "_rev kept in memory");
        assert_eq!(o["transient"]["display_id"], json!("h"), "transient not kept in memory");
        let saved = nb.to_json_pretty().unwrap();
        assert!(!saved.contains("_rev"), "_rev saved: {saved}");
        assert!(!saved.contains("transient"), "transient saved: {saved}");
    }

    #[test]
    fn from_model_rejects_malformed_models() {
        let e = err_of(json!({ "nope": [] }));
        assert!(e.contains("cells array required"), "no cells: {e}");
        let e = err_of(json!({ "cells": [{ "cell_type": "x", "id": "a", "source": "" }] }));
        assert!(e.contains("cell 0") && e.contains("cell_type"), "bad cell_type: {e}");
        let e = err_of(json!({ "cells": [{ "cell_type": "code", "id": "a", "source": "", "outputs": ["text"] }] }));
        assert!(e.contains("cell 0: output 0"), "output not an object: {e}");
        let e = err_of(json!({ "cells": [], "metadata": "oops" }));
        assert!(e.contains("metadata must be an object"), "notebook metadata: {e}");
        let e = err_of(json!({ "cells": [{ "cell_type": "code", "id": "a", "source": "", "metadata": "x" }] }));
        assert!(e.contains("cell 0") && e.contains("metadata"), "cell metadata: {e}");
    }

    #[test]
    fn from_model_keeps_the_cell_fields_over_extra() {
        // extra never holds a field the cell has: the reserved keys are dropped,
        // so the saved cell has the model's own source and outputs, once each.
        let m = json!({ "cells": [{
            "cell_type": "code",
            "id": "c1",
            "source": "real",
            "execution_count": 2,
            "outputs": [{ "output_type": "stream", "name": "stdout", "text": "real\n" }],
            "metadata": {},
            "extra": {
                "source": "stale",
                "outputs": [],
                "id": "wrong",
                "cell_type": "raw",
                "execution_count": 9,
                "metadata": { "stale": true },
                "keep": 1
            }
        }]});
        let (nb, ids) = Notebook::from_model(m).unwrap();
        assert_eq!(ids, vec!["c1".to_string()]);
        assert_eq!(nb.cells[0].extra.len(), 1, "reserved keys kept in extra: {:?}", nb.cells[0].extra);
        assert_eq!(nb.cells[0].extra["keep"], json!(1));
        let saved = nb.to_json_pretty().unwrap();
        assert_eq!(saved.matches("\"source\"").count(), 1, "source written twice: {saved}");
        let v: Value = serde_json::from_str(&saved).unwrap();
        let cell = &v["cells"][0];
        assert_eq!(cell["id"], json!("c1"));
        assert_eq!(cell["cell_type"], json!("code"));
        assert_eq!(cell["source"], json!(["real"]));
        assert_eq!(cell["execution_count"], json!(2));
        assert_eq!(cell["metadata"], json!({}));
        assert_eq!(cell["outputs"][0]["text"], json!("real\n"));
        assert_eq!(cell["keep"], json!(1));
    }

    #[test]
    fn from_model_empty_cell_list_gets_one_code_cell() {
        let (nb, ids) = Notebook::from_model(json!({ "cells": [] })).unwrap();
        assert_eq!(nb.cells.len(), 1);
        assert!(matches!(nb.cells[0].cell_type, CellType::Code));
        assert_eq!(ids, vec![nb.cells[0].id.clone()]);
        assert!(is_fresh(&ids[0]), "fresh id expected: {}", ids[0]);
    }

    #[test]
    fn int_patches_put_back_numbers() {
        // The editor's msgpack encoder writes some numbers as others. Each
        // patch carries the decimal text of the number at its path; the
        // backend puts it back before the session is built, and the key
        // itself is never kept.
        let m = json!({
            "metadata": { "n": [-1, 2] },
            "cells": [{
                "cell_type": "code", "id": "c1", "source": "", "execution_count": 1,
                "metadata": { "v": -1 },
                "outputs": [{
                    "output_type": "execute_result", "execution_count": 1,
                    "data": { "application/json": [0, -1] }, "metadata": {}
                }]
            }],
            "int_patches": [
                [["metadata", "n", 0], "-4294967297"],
                [["cells", 0, "metadata", "v"], "-129"],
                [["cells", 0, "outputs", 0, "data", "application/json", 1], "18446744073709551616"]
            ]
        });
        let (nb, _) = Notebook::from_model(m).unwrap();
        let saved = nb.to_json_pretty().unwrap();
        assert!(!saved.contains("int_patches"), "the patches key was kept: {saved}");
        let v: Value = serde_json::from_str(&saved).unwrap();
        assert_eq!(v["metadata"]["n"], json!([-4294967297i64, 2]), "metadata number: {saved}");
        assert_eq!(v["cells"][0]["metadata"]["v"], json!(-129), "cell metadata number: {saved}");
        let out = &v["cells"][0]["outputs"][0]["data"]["application/json"][1];
        assert_eq!(out.as_f64(), Some(18446744073709551616.0), "output number: {saved}");
        // as_f64 also holds for the integer u64::MAX (it rounds to 2^64), so
        // the value must be a float, and its text must be the float text.
        assert!(out.is_f64(), "2^64 was put back as an integer: {saved}");
        assert!(saved.contains("1.8446744073709552e+19"), "the 2^64 float text is missing: {saved}");
        assert!(!saved.contains("18446744073709551615"), "2^64 was saturated to u64::MAX: {saved}");
    }

    #[test]
    fn int_patches_null_means_none() {
        // A null `int_patches` is the same as none: nothing to put back, the
        // model opens, the key is not kept and the numbers are as sent.
        let m = json!({
            "metadata": { "n": [-4294967297i64, 2] },
            "cells": [{
                "cell_type": "code", "id": "c1", "source": "", "execution_count": 1,
                "metadata": { "v": -129 },
                "outputs": []
            }],
            "int_patches": null
        });
        let (nb, _) = Notebook::from_model(m).expect("a null int_patches is no patches");
        let saved = nb.to_json_pretty().unwrap();
        assert!(!saved.contains("int_patches"), "the patches key was kept: {saved}");
        let v: Value = serde_json::from_str(&saved).unwrap();
        assert_eq!(v["metadata"]["n"], json!([-4294967297i64, 2]), "metadata number: {saved}");
        assert_eq!(v["cells"][0]["metadata"]["v"], json!(-129), "cell metadata number: {saved}");
    }

    #[test]
    fn int_patches_reject_bad_patches() {
        // One model per fault. Each is refused, and the error names the
        // patches and the fault.
        let cell = json!({ "cell_type": "code", "id": "c1", "source": "", "metadata": {} });
        let with_patches = |patches: Value| {
            let mut m = json!({ "metadata": { "n": -1, "s": "x" }, "cells": [cell.clone()] });
            m["int_patches"] = patches;
            err_of(m)
        };
        let e = with_patches(json!([[["cells", 5, "metadata"], "1"]]));
        assert!(e.contains("int_patches") && e.contains("path not found"), "unresolved path: {e}");
        let e = with_patches(json!([[["metadata", "s"], "1"]]));
        assert!(e.contains("int_patches") && e.contains("not a number"), "target is a string: {e}");
        let e = with_patches(json!([[["metadata", "n"], "abc"]]));
        assert!(e.contains("int_patches") && e.contains("bad number"), "text is not a number: {e}");
        let e = with_patches(json!([[["path", "n"], "1"]]));
        assert!(e.contains("int_patches") && e.contains("malformed"), "first step is not metadata or cells: {e}");
        let e = with_patches(json!([[["metadata", "n"]]]));
        assert!(e.contains("int_patches") && e.contains("malformed"), "item with one element: {e}");
        let e = err_of(json!({ "metadata": {}, "cells": [], "int_patches": {} }));
        assert!(e.contains("int_patches") && e.contains("must be an array"), "patches as an object: {e}");
    }

    fn with_metadata(metadata: Value) -> Notebook {
        let mut nb = Notebook::empty();
        nb.metadata = metadata;
        nb
    }

    /// The notebook's language is read the way the editor reads it for the
    /// buffer's filetype (language_filetype in lua/jupynvim/init.lua): every
    /// spelling of Python is python, and a name that means no language yet
    /// (VS Code saves plaintext before a kernel is picked) is passed over
    /// for language_info, then for none at all.
    #[test]
    fn kernel_language_reads_the_language_as_the_editor_does() {
        let cases: &[(Value, Option<&str>)] = &[
            (json!({ "kernelspec": { "language": "python" } }), Some("python")),
            (json!({ "kernelspec": { "language": "python3" } }), Some("python")),
            (json!({ "kernelspec": { "language": "Python 3" } }), Some("python")),
            (json!({ "kernelspec": { "language": "Python3.11" } }), Some("python")),
            (json!({ "kernelspec": { "language": " python\t" } }), Some("python")),
            (json!({ "language_info": { "name": "ipython" } }), Some("python")),
            (json!({ "language_info": { "name": "IPython3" } }), Some("python")),
            (json!({ "kernelspec": { "language": "" }, "language_info": { "name": "python" } }), Some("python")),
            (json!({ "kernelspec": { "language": "" }, "language_info": { "name": "julia" } }), Some("julia")),
            (json!({ "kernelspec": { "language": "plaintext" }, "language_info": { "name": "R" } }), Some("r")),
            (json!({ "kernelspec": { "language": 3 }, "language_info": { "name": "python3" } }), Some("python")),
            (json!({ "language_info": { "name": "plaintext" } }), None),
            (json!({ "language_info": { "name": "text" } }), None),
            (json!({ "kernelspec": { "language": " " }, "language_info": { "name": "Plaintext" } }), None),
            (json!({}), None),
            (json!({ "kernelspec": { "language": "Julia" } }), Some("julia")),
            (json!({ "kernelspec": { "language": "R" } }), Some("r")),
            (json!({ "kernelspec": { "language": "julia" }, "language_info": { "name": "python" } }), Some("julia")),
            (json!({ "kernelspec": { "language": "pythonic" } }), Some("pythonic")),
            (json!({ "kernelspec": { "language": "cpython" } }), Some("cpython")),
            (json!({ "kernelspec": { "language": "python3.x" } }), Some("python3.x")),
        ];
        for (meta, want) in cases {
            let got = with_metadata(meta.clone()).kernel_language();
            assert_eq!(got.as_deref(), *want, "metadata {meta}");
        }
    }
}

/// The skim before the parse (D34): `read_lazy` gives, for every file, what `read` gives.
#[cfg(test)]
mod skim_tests {
    use super::*;
    use crate::session::Session;
    use base64::engine::general_purpose::STANDARD;
    use base64::Engine as _;
    use std::path::PathBuf;

    // ------------------------------------------------------------ helpers

    fn fixtures() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/fixtures")
    }

    fn image(name: &str) -> Vec<u8> {
        let p = fixtures().join("images").join(name);
        std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
    }

    fn b64(bytes: &[u8]) -> String {
        STANDARD.encode(bytes)
    }

    /// A private file for one member (the suite points the temp dir at its own folder).
    fn tmp(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("jnv-skim-{}-{}.ipynb", std::process::id(), tag.replace('/', "_")))
    }

    /// The plot fixture with a tEXt chunk after its header naming `tag`: a picture of its own, 51 KiB.
    fn plot(tag: &str) -> Vec<u8> {
        let png = image("plot.png");
        let at = 8 + 8 + 13 + 4;
        let body = format!("Comment\0{tag}");
        let mut out = png[..at].to_vec();
        out.extend_from_slice(&(body.len() as u32).to_be_bytes());
        out.extend_from_slice(b"tEXt");
        out.extend_from_slice(body.as_bytes());
        out.extend_from_slice(&[0, 0, 0, 0]);
        out.extend_from_slice(&png[at..]);
        out
    }

    /// The text as Jupyter writes a notebook: indent 1, a final newline.
    fn jupyter_text(v: &Value) -> String {
        let mut out = Vec::new();
        let f = serde_json::ser::PrettyFormatter::with_indent(b" ");
        let mut ser = serde_json::Serializer::with_formatter(&mut out, f);
        v.serialize(&mut ser).unwrap();
        out.push(b'\n');
        String::from_utf8(out).unwrap()
    }

    fn code(id: &str, outputs: Value) -> Value {
        json!({ "cell_type": "code", "id": id, "metadata": {}, "source": format!("show({id})"),
                "execution_count": 1, "outputs": outputs })
    }

    fn display(data: Value) -> Value {
        json!({ "output_type": "display_data", "metadata": {}, "data": data })
    }

    fn notebook(cells: Vec<Value>) -> Value {
        json!({ "cells": cells, "nbformat": 4, "nbformat_minor": 5,
                "metadata": { "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "python" } } })
    }

    /// What image_measure.py's `nb-open N plots` writes: N code cells with a plot each.
    fn plots(n: usize) -> Value {
        notebook(
            (1..=n)
                .map(|i| {
                    code(
                        &format!("c{i}"),
                        json!([display(json!({ "image/png": b64(&plot(&format!("plot {i} a"))), "text/plain": format!("<Figure {i}>") }))]),
                    )
                })
                .collect(),
        )
    }

    /// The same as Jupyter writes it: every multiline text a list of lines.
    fn as_jupyter(mut nb: Value) -> String {
        fn lines(s: &str) -> Value {
            Value::Array(s.split_inclusive('\n').map(|l| Value::String(l.to_string())).collect())
        }
        for c in nb["cells"].as_array_mut().unwrap() {
            let src = c["source"].as_str().unwrap().to_string();
            c["source"] = lines(&src);
            for o in c["outputs"].as_array_mut().unwrap() {
                if let Some(t) = o.get("text").and_then(Value::as_str).map(str::to_string) {
                    o["text"] = lines(&t);
                }
                if let Some(d) = o.get_mut("data").and_then(Value::as_object_mut) {
                    for (m, v) in d.iter_mut() {
                        if m.starts_with("text/") {
                            let t = v.as_str().unwrap().to_string();
                            *v = lines(&t);
                        }
                    }
                }
            }
        }
        jupyter_text(&nb)
    }

    /// The same with an escaped newline after every image string (older IPython).
    fn with_newlines(mut nb: Value) -> String {
        for c in nb["cells"].as_array_mut().unwrap() {
            for o in c["outputs"].as_array_mut().unwrap() {
                if let Some(v) = o["data"].get_mut("image/png") {
                    let s = v.as_str().unwrap().to_string() + "\n";
                    *v = Value::String(s);
                }
            }
        }
        jupyter_text(&nb)
    }

    /// An ASCII SVG of about 20 KB as one string: quotes and newlines to escape.
    fn svg_text() -> String {
        let mut s = String::from("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"640\" height=\"480\" viewBox=\"0 0 640 480\">\n");
        for i in 0..400 {
            s.push_str(&format!("  <rect x=\"{}\" y=\"{}\" width=\"3\" height=\"3\" fill=\"#336699\"/>\n", i % 600, i % 400));
        }
        s.push_str("</svg>\n");
        assert!(s.len() > 20_000 && s.is_ascii());
        s
    }

    /// A WebP with an unknown chunk of `pad` bytes after its pictures, the RIFF size kept right.
    fn webp_padded(pad: usize) -> Vec<u8> {
        let mut out = image("anim.webp");
        out.extend_from_slice(b"JNVX");
        out.extend_from_slice(&(pad as u32).to_le_bytes());
        out.extend(std::iter::repeat_n(0u8, pad + (pad & 1)));
        let riff = (out.len() - 8) as u32;
        out[4..8].copy_from_slice(&riff.to_le_bytes());
        out
    }

    /// Base64 of `n` characters that is not an image (a stand-in cannot read it).
    fn not_an_image(n: usize) -> String {
        (0..n).map(|i| b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"[(i * 7 + i / 64) % 64] as char).collect()
    }

    /// Anything serde can write, as text.
    mod erased_ser {
        pub trait Ser {
            fn text(&self) -> String;
        }
        impl<T: serde::Serialize> Ser for T {
            fn text(&self) -> String {
                serde_json::to_string(self).unwrap()
            }
        }
    }

    // ----------------------------------------------------------- the check

    /// Every token of this open's nonce in the model, by where it sits: the cells' stand-in positions
    /// (the `data` of a `display_data` or `execute_result`), and everywhere else.
    fn tokens(nb: &Notebook, pending: &Pending) -> (usize, usize) {
        let needle = format!("jnv-{}-", pending.nonce);
        let mut at_stand_ins = 0;
        for c in &nb.cells {
            for o in &c.outputs {
                if !matches!(o.get("output_type").and_then(Value::as_str), Some("display_data" | "execute_result")) {
                    continue;
                }
                if let Some(d) = o.get("data").and_then(Value::as_object) {
                    at_stand_ins += d.values().filter(|v| v.as_str().is_some_and(|s| s.contains(&needle))).count();
                }
            }
        }
        // everywhere in the model: the notebook's metadata, each cell's outputs, metadata and other members
        let count = |v: &dyn erased_ser::Ser| v.text().matches(&needle).count();
        let mut all = count(&nb.metadata);
        for c in &nb.cells {
            all += count(&c.outputs) + count(&c.metadata) + count(&c.extra) + c.source.matches(&needle).count();
        }
        (at_stand_ins, all)
    }

    /// `read_lazy` and `read` of the file `bytes` give the same notebook, ids, widget store, answer, saved
    /// file and error; the path is the one the member names: `Some((bodies, kept))` for a file that opens
    /// (the bodies the skim took out of the text, the strings left to fill after the answer) or None for a
    /// file that does not.
    fn check(name: &str, bytes: &[u8], want: Option<(usize, usize)>) {
        let p = tmp(name);
        std::fs::write(&p, bytes).unwrap();
        let whole = Notebook::read(&p);
        let lazy = Notebook::read_lazy(&p);
        match (whole, lazy, want) {
            (Err(a), Err(b), None) => {
                assert_eq!(format!("{a:#}"), format!("{b:#}"), "{name}: the error");
                assert!(format!("{b:#}").contains(&p.display().to_string()), "{name}: the file is named");
            }
            (Ok(w), Ok(l), Some((bodies, kept))) if is_blank(bytes) => {
                // the empty notebook: one code cell, an id of its own each time
                assert_eq!((l.skimmed, kept, bodies), (0, 0, 0), "{name}");
                assert!(l.pending.is_none(), "{name}");
                assert_eq!((w.cells.len(), l.nb.cells.len()), (1, 1), "{name}");
                assert_eq!(w.metadata, l.nb.metadata, "{name}");
            }
            (Ok(w), Ok(l), Some((bodies, kept))) => {
                assert_eq!(l.skimmed, bodies, "{name}: bodies taken out of the text");
                assert_eq!(l.pending.as_ref().map_or(0, Pending::len), kept, "{name}: strings left to fill");
                let want_text = w.to_json_pretty_with(w.metadata.clone()).unwrap();
                let before = l.nb.to_json_pretty_with(l.nb.metadata.clone()).unwrap();
                match &l.pending {
                    // a token only where a stand-in is made, one for each string left to fill
                    Some(pd) => assert_eq!(tokens(&l.nb, pd), (kept, kept), "{name}: tokens before the fill"),
                    None => assert_eq!(before, want_text, "{name}: no pending, no token"),
                }
                assert_eq!(l.nb.cells.iter().map(|c| c.id.clone()).collect::<Vec<_>>(), w.cells.iter().map(|c| c.id.clone()).collect::<Vec<_>>());
                // the session: the same widget store and the same answer (before the fill), then the same model
                let s1 = Session::open("s".into(), p.clone()).unwrap();
                let (answer1, n1) = s1.snapshot_lazy();
                let s2 = Session::open_with("s".into(), p.clone(), l.nb).unwrap();
                assert_eq!(s1.widgets.store.lock().models_json(), s2.widgets.store.lock().models_json(), "{name}: the widget store");
                let mut nb = s2.notebook.write();
                let widgets = s2.widgets.store.lock().models_json();
                let (answer2, n2) = s2.snapshot_lazy_of(&nb, widgets, l.pending.as_ref());
                assert_eq!(n1, n2, "{name}: stand-ins");
                assert!(answer1 == answer2, "{name}: the answer differs");
                let filled = l.pending.map_or(0, |pd| pd.fill(&mut nb));
                assert_eq!(filled, kept, "{name}: strings filled");
                drop(nb);
                {
                    let (g1, g2) = (s1.notebook.read(), s2.notebook.read());
                    assert!(g1.to_json_pretty_with(g1.metadata.clone()).unwrap() == g2.to_json_pretty_with(g2.metadata.clone()).unwrap(), "{name}: the model");
                }
                assert_eq!(serde_json::to_string(&s1.snapshot()).unwrap(), serde_json::to_string(&s2.snapshot()).unwrap(), "{name}: the eager answer");
                let (o1, o2) = (tmp(&format!("{name}-save1")), tmp(&format!("{name}-save2")));
                s1.save_to(&o1).unwrap();
                s2.save_to(&o2).unwrap();
                assert!(std::fs::read(&o1).unwrap() == std::fs::read(&o2).unwrap(), "{name}: the saved file");
                let _ = std::fs::remove_file(o1);
                let _ = std::fs::remove_file(o2);
            }
            (a, b, w) => panic!("{name}: read {:?}, read_lazy {:?}, expected {w:?}", a.map(|_| ()).map_err(|e| format!("{e:#}")), b.map(|_| ()).map_err(|e| format!("{e:#}"))),
        }
        let _ = std::fs::remove_file(p);
    }

    /// `cells[0].outputs[0]` of `nb` replaced by `o`.
    fn one_output(o: Value) -> Value {
        notebook(vec![code("c1", json!([o]))])
    }

    // ----------------------------------------------------------- the corpus

    #[test]
    fn read_lazy_equals_read() {
        let png = |t: &str| b64(&plot(t));
        let big = png("big");
        assert!(big.len() > 16384);

        // skimmed, ordinary use reaches each
        let p40 = plots(40);
        check("nb-open-40-plots", p40.to_string().as_bytes(), Some((40, 40)));
        check("nb-open-40-plots-jupyter", as_jupyter(p40.clone()).as_bytes(), Some((40, 40)));
        check("nb-open-40-plots-newline", with_newlines(p40.clone()).as_bytes(), Some((40, 40)));
        check("nb-open-160-plots", plots(160).to_string().as_bytes(), Some((160, 160)));
        check(
            "execute_result",
            one_output(json!({ "output_type": "execute_result", "execution_count": 1, "metadata": {}, "data": { "image/png": big, "text/plain": "<F>" } })).to_string().as_bytes(),
            Some((1, 1)),
        );
        // base64.encodebytes: an escaped newline every 76 characters in one string
        let lines: String = big.as_bytes().chunks(76).map(|c| String::from_utf8(c.to_vec()).unwrap() + "\n").collect();
        check("encodebytes", one_output(display(json!({ "image/png": lines }))).to_string().as_bytes(), Some((1, 1)));
        // an ASCII SVG as one string, with escaped quotes and newlines; and as a list of lines (not skimmed)
        let svg = svg_text();
        let svg_lines: Vec<&str> = svg.split_inclusive('\n').collect();
        check("svg-one-string", one_output(display(json!({ "image/svg+xml": svg }))).to_string().as_bytes(), Some((1, 1)));
        check("svg-list", one_output(display(json!({ "image/svg+xml": svg_lines }))).to_string().as_bytes(), Some((0, 0)));
        let mpl = std::fs::read_to_string(fixtures().join("images/mpl_scatter.svg")).unwrap();
        check("svg-matplotlib", one_output(display(json!({ "image/svg+xml": mpl }))).to_string().as_bytes(), Some((usize::from(mpl.is_ascii()), usize::from(mpl.is_ascii()))));
        // a big image a stand-in cannot read: sent as a string, filled at once (the skim ran, nothing is left)
        check("bad-base64", one_output(display(json!({ "image/png": "!".repeat(20_000) }))).to_string().as_bytes(), Some((1, 0)));
        check("not-an-image", one_output(display(json!({ "image/png": not_an_image(20_000) }))).to_string().as_bytes(), Some((1, 0)));
        check("not-an-image-svg", one_output(display(json!({ "image/svg+xml": "x".repeat(20_000) }))).to_string().as_bytes(), Some((1, 0)));
        // one of each of the six keys
        let six = one_output(display(json!({
            "image/png": big, "image/jpeg": b64(&image("photo.jpg")), "image/gif": b64(&image("anim.gif")),
            "image/webp": b64(&webp_padded(14_000)), "image/bmp": b64(&image("bmp24.bmp")),
            "image/svg+xml": svg_text(), "text/html": "h".repeat(30_000) })));
        check("six-keys", six.to_string().as_bytes(), Some((6, 6)));
        // a bundle with a big and a small image, and a big text: only the big image is skimmed
        let small = b64(&image("pal.png"));
        check(
            "mixed-bundle",
            one_output(display(json!({ "image/png": big, "image/jpeg": small, "text/html": "h".repeat(30_000), "text/plain": "<F>" }))).to_string().as_bytes(),
            Some((1, 1)),
        );
        // the key order: output_type after data; data first in the cell
        let reversed = r#"{"cells": [{"outputs": [{"data": {"image/png": "@@"}, "metadata": {}, "output_type": "display_data"}],
            "id": "c1", "cell_type": "code", "metadata": {}, "source": "", "execution_count": 1}], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#
            .replace("@@", &big);
        check("output_type-after-data", reversed.as_bytes(), Some((1, 1)));
        // an output of another type, a cell of another type, and an image anywhere else: filled before the model is built
        let at = |nb: Value| nb.to_string();
        check("update_display_data", at(one_output(json!({ "output_type": "update_display_data", "metadata": {}, "data": { "image/png": big } }))).as_bytes(), Some((1, 0)));
        check("stream-with-data", at(one_output(json!({ "output_type": "stream", "name": "stdout", "text": "x", "data": { "image/png": big } }))).as_bytes(), Some((1, 0)));
        check("error-with-data", at(one_output(json!({ "output_type": "error", "ename": "E", "evalue": "v", "traceback": [], "data": { "image/png": big } }))).as_bytes(), Some((1, 0)));
        check("output-metadata", at(one_output(json!({ "output_type": "display_data", "metadata": { "image/png": big }, "data": { "text/plain": "x" } }))).as_bytes(), Some((1, 0)));
        let mut md = notebook(vec![
            json!({ "cell_type": "markdown", "id": "m1", "metadata": {}, "source": "![a](attachment:a.png)\n",
                    "attachments": { "a.png": { "image/png": big } } }),
            code("c1", json!([])),
        ]);
        check("markdown-attachment", md.to_string().as_bytes(), Some((1, 0)));
        md["cells"][1]["metadata"] = json!({ "any": { "image/jpeg": big } });
        check("cell-metadata-and-attachment", md.to_string().as_bytes(), Some((2, 0)));
        md["cells"][1]["extra_field"] = json!({ "image/gif": big });
        md["metadata"]["image/png"] = json!(big);
        check("cell-extra-and-notebook-metadata", md.to_string().as_bytes(), Some((4, 0)));
        // a cell of any type with outputs gets stand-ins as T12's snapshot gives them
        let mut mdout = notebook(vec![json!({ "cell_type": "markdown", "id": "m1", "metadata": {}, "source": "x",
                                              "outputs": [display(json!({ "image/png": big }))] })]);
        check("markdown-cell-with-outputs", mdout.to_string().as_bytes(), Some((1, 1)));
        mdout["cells"][0]["cell_type"] = json!("raw");
        check("raw-cell-with-outputs", mdout.to_string().as_bytes(), Some((1, 1)));
        // a saved Output widget's image (metadata.widgets), at 16 KiB or more: the fixture's, grown
        let saved = std::fs::read_to_string(fixtures().join("widgets/widgets_gallery_saved.ipynb")).unwrap();
        let mut v: Value = serde_json::from_str(&saved).unwrap();
        fn grow(v: &mut Value, with: &str) -> usize {
            match v {
                Value::Object(m) => {
                    let mut n = 0;
                    for (k, x) in m.iter_mut() {
                        if k == "image/png" && x.is_string() {
                            *x = Value::String(with.to_string());
                            n += 1;
                        } else {
                            n += grow(x, with);
                        }
                    }
                    n
                }
                Value::Array(a) => a.iter_mut().map(|x| grow(x, with)).sum(),
                _ => 0,
            }
        }
        let n = grow(&mut v["metadata"], &big);
        assert!(n >= 1, "the fixture keeps a PNG in a saved widget state");
        check("saved-widget-image", v.to_string().as_bytes(), Some((n, 0)));
        let mut v: Value = serde_json::from_str(&saved).unwrap();
        grow(&mut v["metadata"], &big);
        check("saved-widget-image-jupyter", jupyter_text(&v).as_bytes(), Some((n, 0)));
        // every .ipynb of tests/fixtures
        for (name, bodies, kept) in [
            ("ansi/ansi_demo.ipynb", 0, 0),
            ("fast_open/first_frame.ipynb", 0, 0),
            ("fast_open/nb.ipynb", 0, 0),
            ("lsp/notebooks/cells_jl.ipynb", 0, 0),
            ("lsp/notebooks/cells_py.ipynb", 0, 0),
            ("lsp/notebooks/cells_r.ipynb", 0, 0),
            ("lsp/notebooks/no_import.ipynb", 0, 0),
            ("markdown/gauss.ipynb", 0, 0),
            ("markdown/hero.ipynb", 0, 0),
            ("markdown/md-fixture.ipynb", 0, 0),
            ("restart/forms.ipynb", 0, 0),
            ("widgets/widgets_gallery.ipynb", 0, 0),
            ("widgets/widgets_gallery_saved.ipynb", 0, 0),
        ] {
            check(&format!("fixture-{name}"), &std::fs::read(fixtures().join(name)).unwrap(), Some((bodies, kept)));
        }
        fn walk(dir: &Path, root: &Path, out: &mut Vec<String>) {
            for e in std::fs::read_dir(dir).unwrap() {
                let p = e.unwrap().path();
                if p.is_dir() {
                    walk(&p, root, out);
                } else if p.extension().is_some_and(|x| x == "ipynb") {
                    out.push(p.strip_prefix(root).unwrap().to_string_lossy().to_string());
                }
            }
        }
        let mut all = Vec::new();
        walk(&fixtures(), &fixtures(), &mut all);
        for n in &all {
            assert!(
                [
                    "ansi/ansi_demo.ipynb", "fast_open/first_frame.ipynb", "fast_open/nb.ipynb",
                    "lsp/notebooks/cells_jl.ipynb", "lsp/notebooks/cells_py.ipynb", "lsp/notebooks/cells_r.ipynb",
                    "lsp/notebooks/no_import.ipynb", "markdown/gauss.ipynb", "markdown/hero.ipynb", "markdown/md-fixture.ipynb", "restart/forms.ipynb",
                    "widgets/widgets_gallery.ipynb", "widgets/widgets_gallery_saved.ipynb"
                ]
                .contains(&n.as_str()),
                "{n}: a fixture notebook the skim test does not name (add it with its path)"
            );
        }

        // skimmed, not met in ordinary use but each a data-loss class: duplicate keys, both orders (the last wins)
        let dup = |first: &str, second: &str| {
            format!(r#"{{"cells": [{{"cell_type": "code", "id": "c1", "metadata": {{}}, "source": "", "execution_count": 1, "outputs": [{{"output_type": "display_data", "metadata": {{}}, "data": {{"image/png": "{first}", "image/png": "{second}"}}}}]}}], "metadata": {{}}, "nbformat": 4, "nbformat_minor": 5}}"#)
        };
        let other = png("other");
        check("duplicate-big-then-big", dup(&big, &other).as_bytes(), Some((2, 1)));
        check("duplicate-big-then-small", dup(&big, "AAAA").as_bytes(), Some((1, 0)));
        check("duplicate-small-then-big", dup("AAAA", &big).as_bytes(), Some((1, 1)));
        // a string shaped like a token of another open stays content, in the text and in the image's place
        let lookalike = "\u{0}jnv-0123456789abcdef0123456789abcdef-0";
        check(
            "token-lookalike",
            one_output(display(json!({ "image/png": big, "text/plain": lookalike, "image/jpeg": lookalike }))).to_string().as_bytes(),
            Some((1, 1)),
        );
        check("token-lookalike-in-metadata", {
            let mut nb = plots(2);
            nb["metadata"]["x"] = json!(lookalike);
            nb["cells"][0]["metadata"] = json!({ "y": [lookalike] });
            nb.to_string()
        }.as_bytes(), Some((2, 2)));

        // parsed whole (the bodies stay in the text serde parses, or the whole file is parsed)
        let esc_u = big.clone() + "\\u0041";
        let with_tail = |body: &str| format!(r#"{{"cells": [{{"cell_type": "code", "id": "c1", "metadata": {{}}, "source": "", "execution_count": 1, "outputs": [{{"output_type": "display_data", "metadata": {{}}, "data": {{"image/png": "{body}"}}}}]}}], "metadata": {{}}, "nbformat": 4, "nbformat_minor": 5}}"#);
        check("u-escape-in-body", with_tail(&esc_u).as_bytes(), Some((0, 0)));
        let both = format!(r#"{{"cells": [{{"cell_type": "code", "id": "c1", "metadata": {{}}, "source": "", "execution_count": 1, "outputs": [{{"output_type": "display_data", "metadata": {{}}, "data": {{"image/png": "{big}", "image/jpeg": "{esc_u}"}}}}]}}], "metadata": {{}}, "nbformat": 4, "nbformat_minor": 5}}"#);
        check("u-escape-beside-a-skimmed-body", both.as_bytes(), Some((1, 1)));
        // the same bodies broken: invalid UTF-8, a control byte, an invalid escape, a raw tab or newline,
        // alone and after a skimmed body
        let data_file = |members: &[(&str, &[u8])]| -> Vec<u8> {
            let mut out = br#"{"cells": [{"cell_type": "code", "id": "c1", "metadata": {}, "source": "", "execution_count": 1, "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"#.to_vec();
            for (i, (k, v)) in members.iter().enumerate() {
                if i > 0 {
                    out.extend_from_slice(b", ");
                }
                out.extend_from_slice(format!("\"{k}\": \"").as_bytes());
                out.extend_from_slice(v);
                out.push(b'"');
            }
            out.extend_from_slice(br#"}}]}], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#);
            out
        };
        for (what, bad) in [("utf8", &b"\xff\xfe"[..]), ("control", b"\x01"), ("escape", b"\\q"), ("tab", b"\t"), ("newline", b"\n")] {
            let mut broken = big.clone().into_bytes();
            broken.splice(5000..5000, bad.iter().copied());
            check(&format!("bad-body-{what}"), &data_file(&[("image/png", &broken)]), None);
            check(&format!("bad-body-after-a-skimmed-one-{what}"), &data_file(&[("image/png", big.as_bytes()), ("image/jpeg", &broken)]), None);
            check(&format!("bad-body-before-a-skimmed-one-{what}"), &data_file(&[("image/jpeg", &broken), ("image/png", big.as_bytes())]), None);
        }
        // a body JSON allows and the skim does not take (a byte of 0x7f, non-ASCII text): in the text serde
        // parses, so it opens, alone and beside a skimmed body
        for (what, text) in [("del", "\u{7f}"), ("latin", "\u{e9}"), ("cjk", "\u{4e2d}\u{6587}"), ("emoji", "\u{1f600}")] {
            let mut odd = big.clone().into_bytes();
            odd.splice(5000..5000, text.bytes());
            check(&format!("body-with-{what}"), &data_file(&[("image/png", &odd)]), Some((0, 0)));
            check(&format!("body-with-{what}-after-a-skimmed-one"), &data_file(&[("image/png", big.as_bytes()), ("image/jpeg", &odd)]), Some((1, 1)));
            check(&format!("body-with-{what}-before-a-skimmed-one"), &data_file(&[("image/jpeg", &odd), ("image/png", big.as_bytes())]), Some((1, 1)));
        }
        // an unterminated body, and a file cut inside a body (a good one first, then a bad one)
        let good = with_tail(&big);
        check("unterminated", format!("{{\"image/png\": \"{big}").as_bytes(), None);
        check("cut-in-body", &good.as_bytes()[..good.len() - 4000], None);
        let two_images = plots(2).to_string();
        let cut = two_images.len() - 20_000;
        check("cut-in-the-second-body", &two_images.as_bytes()[..cut], None);
        check("cut-at-a-backslash", format!("{two_images}\\").as_bytes(), None);
        // a closing quote after an escaped backslash, then image/png and a body (not JSON)
        check(
            "closing-quote-then-key",
            format!("{{\"cells\": [], \"metadata\": {{\"a\": \"x\\\\\"image/png\": \"{big}\"}}, \"nbformat\": 4}}").as_bytes(),
            None,
        );
        // nesting deeper than serde allows, beside a skimmed body and alone
        let deep = format!("{}{}", "[".repeat(300), "]".repeat(300));
        check(
            "nesting-too-deep",
            format!("{{\"cells\": [], \"metadata\": {{\"d\": {deep}, \"image/png\": \"{big}\"}}}}").as_bytes(),
            None,
        );
        check("nesting-too-deep-alone", format!("{{\"cells\": [], \"metadata\": {{\"d\": {deep}}}}}").as_bytes(), None);
        // a body of a cell that is not a cell, a root that is not an object, no cells
        check("cell-not-an-object", format!("{{\"cells\": [5], \"metadata\": {{\"image/png\": \"{big}\"}}}}").as_bytes(), None);
        check("cells-not-a-list", format!("{{\"cells\": \"x\", \"metadata\": {{\"image/png\": \"{big}\"}}}}").as_bytes(), None);
        check("not-an-object", format!("[\"{big}\"]").as_bytes(), None);
        check("no-cells", format!("{{\"metadata\": {{\"image/png\": \"{big}\"}}}}").as_bytes(), None);
        // an empty file, a blank one, one that is not UTF-8, not JSON, nothing like a notebook
        check("empty", b"", Some((0, 0)));
        check("blank", b" \n\t\r\x0b\x0c \n", Some((0, 0)));
        check("nbsp", "\u{a0} \u{3000}".as_bytes(), Some((0, 0)));
        check("not-utf8", b"\xff{}", None);
        check("not-utf8-in-a-string", b"{\"cells\": [], \"metadata\": {\"x\": \"\xff\xfe\"}}", None);
        check("not-json", b"hello", None);
        check("half-an-object", b"{\"cells\": [ ", None);
        check("not-an-object-2", b"[1, 2]", None);
        check("no-cells-2", b"{\"metadata\": {}}", None);
        check("a-plain-notebook", plots(3).to_string().replace("image/png", "image/x-png").as_bytes(), Some((0, 0)));
        // a file that does not exist is the empty notebook, as read has it
        let p = tmp("missing");
        let _ = std::fs::remove_file(&p);
        let (w, l) = (Notebook::read(&p).unwrap(), Notebook::read_lazy(&p).unwrap());
        assert!(l.pending.is_none() && l.skimmed == 0);
        assert_eq!(w.to_json_pretty_with(w.metadata.clone()).unwrap().len(), l.nb.to_json_pretty_with(l.nb.metadata.clone()).unwrap().len());
        assert_eq!(l.nb.cells.len(), 1);
    }

    #[test]
    fn a_slot_that_holds_something_else_is_left_alone_by_the_fill() {
        let p = tmp("fill-slot");
        std::fs::write(&p, plots(3).to_string()).unwrap();
        let mut l = Notebook::read_lazy(&p).unwrap();
        let _ = std::fs::remove_file(&p);
        let pd = l.pending.take().unwrap();
        assert_eq!(pd.len(), 3);
        // a token of a place is found by `head`, anything else is not
        let tok = l.nb.cells[1].outputs[0]["data"]["image/png"].clone();
        assert!(pd.head(&tok).is_some());
        assert!(pd.head(&json!("AAAA")).is_none());
        assert!(pd.head(&json!(5)).is_none());
        assert!(pd.head(&json!(format!("\u{0}jnv-{}-9", pd.nonce))).is_none(), "a number past the last body");
        assert!(pd.head(&json!(format!("\u{0}jnv-{}-01", pd.nonce))).is_none(), "not a canonical number");
        // the second slot no longer holds its token (a model changed under the fill): it stays as it is, uncounted
        l.nb.cells[1].outputs[0]["data"]["image/png"] = json!("changed");
        let filled = pd.fill(&mut l.nb);
        assert_eq!(filled, 2);
        assert_eq!(l.nb.cells[1].outputs[0]["data"]["image/png"], json!("changed"));
        for i in [0, 2] {
            let s = l.nb.cells[i].outputs[0]["data"]["image/png"].as_str().unwrap();
            assert_eq!(STANDARD.decode(s).unwrap(), plot(&format!("plot {} a", i + 1)));
        }
    }
}
