//! Notebook document RPCs: open/save and cell edits.

use std::time::Instant;

use anyhow::{anyhow, Result};
use rmpv::Value as Mp;
use serde_json::{json, Value as Json};
use uuid::Uuid;

use std::sync::atomic::Ordering;
use std::sync::Arc;

use super::exec::start_params;
use super::{arg_path, json_to_mp, Server};
use crate::notebook::fileform;
use crate::notebook::{CellType, LazyRead, Notebook, Pending};
use crate::session::Session;

/// The write lock of a model whose image strings are tokens until they are
/// copied in. The guard fills them when it is dropped too (a return, a panic
/// that unwinds), so a session that other requests can reach never keeps a
/// token, whatever happens between the lock and the fill.
struct Filling<'a> {
    nb: parking_lot::RwLockWriteGuard<'a, Notebook>,
    pending: Option<Pending>,
}

impl Filling<'_> {
    /// Copies the strings in; the number copied.
    fn finish(&mut self) -> usize {
        self.pending.take().map_or(0, |p| p.fill(&mut self.nb))
    }
}

impl Drop for Filling<'_> {
    fn drop(&mut self) {
        self.finish();
    }
}

impl Server {
    /// Opens a notebook (`open_now`) for a caller that waits for the answer:
    /// the notification path and the tests. The model is filled before this
    /// returns.
    pub(super) async fn open(self: Arc<Self>, p: Json) -> Result<Mp> {
        let mut out = None;
        self.open_now(p, |r| out = Some(r));
        out.expect("open_now delivers its answer")
    }

    /// Opens a notebook. With `stand_ins = true` each image member of an
    /// output goes as its stand-in (notebook/lazy.rs) and its bytes only when
    /// `output_bytes` asks; without it, the answer is as it always was, so an
    /// editor and a backend of different versions still meet. The answer is
    /// built here as msgpack, and the time from the request to it is logged.
    ///
    /// With stand-ins the file is skimmed (notebook/skim.rs): the image
    /// strings of 16 KiB or more are neither parsed nor copied before the
    /// answer, which is made from the file's own bytes and handed to
    /// `deliver` at once; only then are the strings copied into the model.
    /// The model's write lock is taken before the session is visible and held
    /// until that is done, so no request can read a model that holds a token,
    /// and the lock is never held across an await (this function is
    /// synchronous: `deliver` must not wait).
    ///
    /// With a `start_kernel` object among the params (`kernel_name`,
    /// `python_path`, `auto_venv`, as the `start_kernel` request takes them)
    /// the kernel start is carried by the open, with or without stand-ins:
    /// the answer goes at once with `kernel_start: "started"`, and the start
    /// goes on in a task that sends `kernel_starting`, `kernel_start_done`
    /// and `kernel_ready` (see exec.rs). The start is numbered before the
    /// answer goes, so a start requested after this open is always the newer
    /// one, and its task is spawned once the model is filled, so it never
    /// meets a token or waits for the model's lock.
    pub(super) fn open_now(self: &Arc<Self>, p: Json, deliver: impl FnOnce(Result<Mp>)) {
        let t0 = Instant::now();
        // arg_path expands `~/`, `~`, `/~/...` to the server-process's $HOME
        // so frontends can send tilde-prefixed paths without local expansion.
        let path = match arg_path(&p, "path") {
            Ok(path) => path,
            Err(e) => return deliver(Err(e)),
        };
        let stand_ins = p.get("stand_ins").and_then(Json::as_bool).unwrap_or(false);
        let start = p.get("start_kernel").filter(|v| v.is_object()).map(start_params);
        if !stand_ins {
            let (session, id, mp) = match self.open_eager(path, t0, start.is_some()) {
                Ok(opened) => opened,
                Err(e) => return deliver(Err(e)),
            };
            let gen = start.as_ref().map(|_| session.next_start());
            deliver(Ok(mp));
            if let (Some(params), Some(gen)) = (start, gen) {
                tokio::spawn(self.clone().carried_start(session, id, params, gen));
            }
            return;
        }
        let LazyRead { nb, pending, skimmed } = match Notebook::read_lazy(&path) {
            Ok(l) => l,
            Err(e) => return deliver(Err(e)),
        };
        tracing::debug!("skim {}: {skimmed} bodies, {} left to fill", path.display(), pending.as_ref().map_or(0, Pending::len));
        let id = Uuid::new_v4().to_string();
        let session = match Session::open_with(id.clone(), path.clone(), nb) {
            Ok(s) => s,
            Err(e) => return deliver(Err(e)),
        };
        let widgets = session.widgets.store.lock().models_json();
        // From here the model holds tokens (when the file had images to skim),
        // so the lock is taken first and the guard fills them however this ends.
        let mut model = Filling { nb: session.notebook.write(), pending };
        self.sessions.insert(id.clone(), session.clone());
        let (snap, n) = session.snapshot_lazy_of(&model.nb, widgets, model.pending.as_ref());
        let cells = snap.get("cells").and_then(Json::as_array).map_or(0, Vec::len);
        let mut answer = serde_json::Map::new();
        answer.insert("session_id".into(), Json::String(id.clone()));
        answer.insert("snapshot".into(), snap);
        if start.is_some() {
            answer.insert("kernel_start".into(), json!("started"));
        }
        let mp = json_to_mp(&Json::Object(answer));
        let gen = start.as_ref().map(|_| session.next_start());
        tracing::info!("open {}: {cells} cells, {n} stand-ins in {:.2} ms", path.display(), t0.elapsed().as_secs_f64() * 1000.0);
        deliver(Ok(mp));
        if model.pending.is_some() {
            let t1 = Instant::now();
            let k = model.finish();
            tracing::info!("fill {}: {k} strings in {:.2} ms", path.display(), t1.elapsed().as_secs_f64() * 1000.0);
        }
        drop(model);
        if let (Some(params), Some(gen)) = (start, gen) {
            tokio::spawn(self.clone().carried_start(session, id, params, gen));
        }
    }

    /// The open without stand-ins: the snapshot as it always was, with
    /// `kernel_start: "started"` when the open carries a kernel start.
    fn open_eager(&self, path: std::path::PathBuf, t0: Instant, carried: bool) -> Result<(Arc<Session>, String, Mp)> {
        let id = Uuid::new_v4().to_string();
        let session = Session::open(id.clone(), path.clone())?;
        self.sessions.insert(id.clone(), session.clone());
        let snap = serde_json::to_value(session.snapshot())?;
        let cells = snap.get("cells").and_then(Json::as_array).map_or(0, Vec::len);
        let mut answer = serde_json::Map::new();
        answer.insert("session_id".into(), Json::String(id.clone()));
        answer.insert("snapshot".into(), snap);
        if carried {
            answer.insert("kernel_start".into(), json!("started"));
        }
        let mp = json_to_mp(&Json::Object(answer));
        tracing::info!("open {}: {cells} cells, 0 stand-ins in {:.2} ms", path.display(), t0.elapsed().as_secs_f64() * 1000.0);
        Ok((session, id, mp))
    }

    /// Recreate a session from the editor's copy of a notebook, so unsaved
    /// edits and outputs survive a backend restart. Every value is the
    /// editor's. The file at the path is read once, only to keep its form for
    /// what the editor did not change (key order, 1.0 against 1, the line
    /// breaks and list form of image data; see fileform.rs). The cells pair
    /// with the file's by id, else by the `file_index` the editor sends for
    /// each cell (the place it had in the file it read, carried through the
    /// user's inserts, deletes and moves). A missing or blank file, or one
    /// that is not a JSON object, is not used, and the log line says which.
    /// Only a regular file is read, and the read never waits (a pipe or a
    /// device at the path is not used). The file is written by the next save,
    /// as with any session. An image member the editor still holds as a
    /// stand-in (an open with `stand_ins`) is read back from the file
    /// (`fileform::resolve_stand_ins`); the places none could be read for are
    /// the answer's `unresolved`.
    pub(super) async fn restore_session(&self, p: Json) -> Result<Json> {
        let started = std::time::Instant::now();
        let path = arg_path(&p, "path")?;
        let file_index = fileform::file_indexes(&p);
        let (mut nb, ids) = Notebook::from_model(p)?;
        let cells = nb.cells.len();
        let form_started = std::time::Instant::now();
        // the file, when it is one: Ok(None) for none, Err(why) when it is not used
        let file: Result<Option<Json>, String> = match fileform::read_regular_file(&path).await {
            Ok(None) => Ok(None),
            Err(why) => Err(format!("not used ({why})")),
            Ok(Some(bytes)) if bytes.iter().all(u8::is_ascii_whitespace) => Ok(None),
            Ok(Some(bytes)) => match serde_json::from_slice::<Json>(&bytes) {
                Err(e) => Err(format!("not used ({e})")),
                Ok(v) if !v.is_object() => Err("not used (not a JSON object)".to_string()),
                Ok(v) => Ok(Some(v)),
            },
        };
        // the image members the editor holds as stand-ins come from the file (F36), before its form is kept
        let unresolved =
            fileform::resolve_stand_ins(&mut nb, file.as_ref().ok().and_then(Option::as_ref), file_index.as_deref());
        let form = match file {
            Ok(None) => "none".to_string(),
            Err(why) => why,
            Ok(Some(v)) => format!("kept for {} cells", fileform::keep_file_form(&mut nb, v, file_index.as_deref())),
        };
        let form_ms = form_started.elapsed().as_secs_f64() * 1000.0;
        let id = Uuid::new_v4().to_string();
        let session = Session::restore(id.clone(), path.clone(), nb);
        self.sessions.insert(id.clone(), session);
        tracing::info!(
            "restore_session {}: {cells} cells in {:.1} ms; file form: {form} in {form_ms:.1} ms; {} images not read back",
            path.display(),
            started.elapsed().as_secs_f64() * 1000.0,
            unresolved.len()
        );
        if unresolved.is_empty() {
            Ok(json!({ "session_id": id, "ids": ids }))
        } else {
            Ok(json!({ "session_id": id, "ids": ids, "unresolved": unresolved }))
        }
    }

    /// The bytes of image members a stand-in stood for: `refs` is a list of
    /// `[cell_id, index, mime]` (or of the stand-ins' `jnv_ref`); `items`
    /// holds, in order, a raster member's bytes as bin, an SVG's text, or nil
    /// for a member no longer at that place. Read under the notebook's read
    /// lock, so every item is the member at that moment.
    pub(super) fn output_bytes(&self, p: Json) -> Result<Mp> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        let refs = p.get("refs").and_then(Json::as_array).ok_or_else(|| anyhow!("refs required"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("session not found"))?.clone();
        let items = {
            let nb = s.notebook.read();
            crate::notebook::lazy::output_items(&nb, refs)
        };
        Ok(Mp::Map(vec![(Mp::String("items".into()), Mp::Array(items))]))
    }

    pub(super) async fn close(&self, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        if let Some((_, s)) = self.sessions.remove(sid) {
            // first of all: a kernel start in flight stops its kernel
            // instead of installing it (see launch_into)
            s.closed.store(true, Ordering::SeqCst);
            // No widget message goes to a kernel that is being closed.
            *s.widgets.comm_tx.write() = None;
            let kernel = {
                let mut slot = s.kernel.write().await;
                // its exit is ours: nothing is told about it
                s.retire_kernel();
                slot.take()
            };
            if let Some(k) = kernel {
                let _ = k.kill().await;
            }
        }
        Ok(json!({ "ok": true }))
    }

    pub(super) fn snapshot(&self, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        let s = self
            .sessions
            .get(sid)
            .ok_or_else(|| anyhow!("session not found"))?;
        Ok(serde_json::to_value(s.snapshot())?)
    }

    pub(super) async fn update_cell_source(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let cell_id = p.get("cell_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("cell_id"))?;
        let source = p.get("source").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("source"))?.to_string();
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        s.update_cell_source(cell_id, source)?;
        Ok(json!({ "ok": true }))
    }

    pub(super) async fn set_cell_type(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let cell_id = p.get("cell_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("cell_id"))?;
        let cell_type = p.get("cell_type").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("cell_type"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        s.set_cell_type(cell_id, CellType::from_str(cell_type))?;
        Ok(json!({ "ok": true }))
    }

    pub(super) async fn insert_cell(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let after_index = p.get("after_index").and_then(|v| v.as_i64()).map(|i| i as usize);
        let cell_type = p.get("cell_type").and_then(|v| v.as_str()).unwrap_or("code");
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        let id = s.insert_cell(after_index, CellType::from_str(cell_type))?;
        Ok(json!({ "cell_id": id }))
    }

    pub(super) async fn delete_cell(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let cell_id = p.get("cell_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("cell_id"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        s.delete_cell(cell_id)?;
        Ok(json!({ "ok": true }))
    }

    pub(super) async fn move_cell(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let cell_id = p.get("cell_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("cell_id"))?;
        let delta = p.get("delta").and_then(|v| v.as_i64()).unwrap_or(0);
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        let new_idx = s.move_cell(cell_id, delta)?;
        Ok(json!({ "new_index": new_idx }))
    }

    /// Replace the entire cell list of a session. Frontend sends an ordered
    /// array of {id, cell_type, source}; backend preserves outputs by id and
    /// drops cells absent from the list. Returns the new ordered id list.
    pub(super) async fn replace_cells(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let cells = p.get("cells").and_then(|v| v.as_array()).ok_or_else(|| anyhow!("cells array"))?;
        let mut incoming: Vec<(String, String, String)> = Vec::with_capacity(cells.len());
        for c in cells {
            let id = c.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let ct = c.get("cell_type").and_then(|v| v.as_str()).unwrap_or("code").to_string();
            let src = c.get("source").and_then(|v| v.as_str()).unwrap_or("").to_string();
            incoming.push((id, ct, src));
        }
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let new_ids = s.replace_cells(incoming)?;
        Ok(json!({ "ids": new_ids }))
    }

    pub(super) async fn save(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        // the exit waits for a save in progress
        let _writing = crate::writes::hold().ok_or_else(|| anyhow!("the backend is exiting; not saved"))?;
        s.save()?;
        Ok(json!({ "ok": true }))
    }

    /// Clear outputs and execution_count for every cell in the session.
    /// Mirrors `jupyter nbconvert --clear-output` semantics.
    pub(super) async fn clear_outputs(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        s.clear_outputs();
        Ok(json!({ "ok": true }))
    }

    /// Clear outputs and execution_count of a single cell by id.
    pub(super) async fn clear_cell_output(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let cell_id = p.get("cell_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("cell_id"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        s.clear_cell_output(cell_id);
        Ok(json!({ "ok": true }))
    }

    pub(super) async fn save_as(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let path = arg_path(&p, "path")?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?;
        // the exit waits for a save in progress
        let _writing = crate::writes::hold().ok_or_else(|| anyhow!("the backend is exiting; not saved"))?;
        s.save_to(&path)?;
        Ok(json!({ "ok": true }))
    }
}
