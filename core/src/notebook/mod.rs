// .ipynb v4 parser/writer.
// We use serde_json::Value for cells/metadata to round-trip unknown fields exactly.

pub(crate) mod fileform;

use anyhow::{anyhow, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::Path;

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
        // Treat a non-existent or empty file as a fresh notebook. Common
        // workflows like `touch foo.ipynb && nvim foo.ipynb` would otherwise
        // hit the json parser with zero bytes and fail with a confusing
        // "EOF while parsing" error.
        if !path.exists() {
            return Ok(Self::empty());
        }
        let raw = std::fs::read_to_string(path)
            .with_context(|| format!("read {}", path.display()))?;
        if raw.trim().is_empty() {
            return Ok(Self::empty());
        }
        Self::from_json(&raw)
    }

    /// Reads a notebook file. Cells are named by id in every call between the
    /// editor and the backend, and `replace_cells` treats an empty or `new_`
    /// id as a new cell, so the open gives every cell an id of its own: a cell
    /// whose id is missing, not a string, empty, starts with `new_` or repeats
    /// an earlier cell's id gets a fresh one (as nbformat's reader renames a
    /// repeated id), one that no cell of the file holds. Nothing else of a
    /// cell changes.
    pub fn from_json(raw: &str) -> Result<Self> {
        let v: Value = serde_json::from_str(raw)?;
        let obj = v.as_object().ok_or_else(|| anyhow!("not an object"))?;
        let nbformat = obj.get("nbformat").and_then(|v| v.as_i64()).unwrap_or(4);
        let nbformat_minor = obj.get("nbformat_minor").and_then(|v| v.as_i64()).unwrap_or(5);
        let metadata = obj.get("metadata").cloned().unwrap_or_else(|| json!({}));
        let cells_arr = obj
            .get("cells")
            .and_then(|v| v.as_array())
            .ok_or_else(|| anyhow!("missing cells array"))?;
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
            let mut cell = Cell::from_json(c)?;
            let usable = given.is_some_and(|g| !g.is_empty() && !g.starts_with("new_") && !seen.contains(g));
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
fn language_name(raw: &str) -> Option<String> {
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

    pub fn from_json(v: &Value) -> Result<Self> {
        let obj = v.as_object().ok_or_else(|| anyhow!("cell not object"))?;
        let cell_type = obj
            .get("cell_type")
            .and_then(|v| v.as_str())
            .map(CellType::from_str)
            .unwrap_or(CellType::Code);
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string())
            .unwrap_or_else(new_cell_id);
        let source = match obj.get("source") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Array(arr)) => arr
                .iter()
                .filter_map(|v| v.as_str())
                .collect::<Vec<&str>>()
                .join(""),
            _ => String::new(),
        };
        let execution_count = obj
            .get("execution_count")
            .and_then(|v| v.as_u64());
        let outputs = obj
            .get("outputs")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let metadata = obj.get("metadata").cloned().unwrap_or_else(|| json!({}));
        // Preserve any other fields verbatim
        let mut extra = Map::new();
        for (k, v) in obj {
            if !matches!(
                k.as_str(),
                "cell_type" | "id" | "source" | "execution_count" | "outputs" | "metadata"
            ) {
                extra.insert(k.clone(), v.clone());
            }
        }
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
}
