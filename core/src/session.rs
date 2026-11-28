// Session = one open notebook + its kernel + its cell↔msg_id state.
//
// We track which msg_id belongs to which cell so iopub events can be routed
// back to the correct cell on the frontend.

use anyhow::{anyhow, Result};
use dashmap::DashMap;
use parking_lot::RwLock;
use serde::Serialize;
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use tokio::sync::RwLock as AsyncRwLock;

use crate::kernel::{Kernel, KernelEvent};
use crate::notebook::{Cell, CellType, Notebook};
use crate::widgets::{
    apply_widget_metadata, remove_state_entry, view_ids, view_ids_in_cells, Effect, Store, Widgets,
};

/// Record the Jupyter end-of-execution time (`shell.execute_reply`) on a cell.
/// Only stamps when the start (`iopub.execute_input`) is already present and the
/// end isn't yet, so it is idempotent: the iopub status:idle path and the shell
/// execute_reply path can both call it and whichever runs first wins. Requiring
/// the start to exist is what makes this race-proof: status:idle is always
/// applied after execute_input on the shared iopub stream.
/// Returns the stamp it wrote, or None when it wrote nothing. The event that
/// carries the stamp puts that same string in its payload, so the editor
/// records exactly what the backend recorded.
fn stamp_end(cell: &mut Cell) -> Option<String> {
    let exec = cell.metadata.get_mut("execution")?.as_object_mut()?;
    if exec.contains_key("iopub.execute_input") && !exec.contains_key("shell.execute_reply") {
        let stamp = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
        exec.insert("shell.execute_reply".into(), json!(&stamp));
        return Some(stamp);
    }
    None
}

#[derive(Debug, Clone, Serialize)]
pub struct CellSnapshot {
    pub id: String,
    pub cell_type: String,
    pub source: String,
    pub execution_count: Option<u64>,
    pub outputs: Vec<Value>,
    pub metadata: Value,
    /// Fields the editor did not name (nbformat's attachments and the rest).
    /// Left out of the snapshot when there are none.
    #[serde(skip_serializing_if = "Map::is_empty")]
    pub extra: Map<String, Value>,
}

impl From<&Cell> for CellSnapshot {
    fn from(c: &Cell) -> Self {
        Self {
            id: c.id.clone(),
            cell_type: c.cell_type.as_str().to_string(),
            source: c.source.clone(),
            execution_count: c.execution_count,
            outputs: c.outputs.clone(),
            metadata: c.metadata.clone(),
            extra: c.extra.clone(),
        }
    }
}

/// Where the output of one script run goes (`execute_code`): the run's id
/// on the frontend and what is known of its end. See `Session::exec_event`.
#[derive(Debug, Clone, PartialEq)]
pub struct ExecRoute {
    pub exec_id: String,
    /// The execution count, from execute_input, execute_result or the reply.
    pub count: Option<u64>,
    /// The status of the shell reply (`ok`, `error`, `aborted`) once it came.
    pub reply: Option<String>,
    /// iopub `status: idle` of the request came.
    pub idle: bool,
}

pub struct Session {
    pub id: String,
    /// The notebook's file, or for a kernel-only session the directory its
    /// kernel runs in (see `dir`).
    pub path: PathBuf,
    /// A session that is only a kernel: no notebook file to read or save, no
    /// cell ever runs on it. Its runs are routed by `msg_to_exec`.
    pub kernel_only: bool,
    pub notebook: RwLock<Notebook>,
    pub kernel: AsyncRwLock<Option<Kernel>>,
    /// Map msg_id → cell_id, so iopub events route to a cell
    pub msg_to_cell: DashMap<String, String>,
    /// Map msg_id → script run (`execute_code`): the events of such a request
    /// reach the frontend as `code_event`s and never touch the notebook. An
    /// entry goes when its run is done and when the kernel is retired.
    pub msg_to_exec: DashMap<String, ExecRoute>,
    /// What the kernel is doing as the frontend was last told (`busy`,
    /// `idle`), or `none` while the session has no kernel. Changed only under
    /// the `kernel_gen` lock or the kernel slot's write lock, so the notes
    /// of a change reach the frontend in the order of the changes.
    pub kernel_state: parking_lot::Mutex<String>,
    /// Cells with a clear_output(wait=True) not applied yet. Per the Jupyter
    /// messaging spec the clear happens when the next output arrives, which
    /// is what lets a live-updating loop replace its frame instead of
    /// stacking one per iteration.
    pub clear_pending: DashMap<String, ()>,
    /// The widget models of the current kernel (see widgets.rs).
    pub widgets: crate::widgets::Widgets,
    /// Set by `close` before it takes the kernel: a kernel start still in
    /// flight stops its kernel instead of installing it (see launch_into).
    pub closed: AtomicBool,
    /// The number of the newest kernel start of this session. A start whose
    /// number is no longer the newest stops its kernel instead of installing
    /// it, so two starts in flight leave one kernel, never an orphan.
    pub start_gen: AtomicU64,
    /// The generation of the session's kernel: one more for every kernel
    /// that goes in and for every stop. An event pump sends cell events only
    /// while its kernel's generation is the current one, checked and sent
    /// under this lock, so once a stop, a restart or a kernel's exit has
    /// moved it on (and answered or told the frontend), no event of the old
    /// kernel follows.
    pub kernel_gen: parking_lot::Mutex<u64>,
    /// The line of the calls that change or save the document: update_cell_source,
    /// set_cell_type, insert_cell, delete_cell, move_cell, replace_cells,
    /// clear_outputs, clear_cell_output, save and save_as. Each is done in its
    /// reply and waits for nothing but the call ahead of it, so a save never
    /// waits behind a run. See `Server::turn_of`.
    pub doc_line: Line,
    /// The line of the calls that run code: execute, execute_silent and
    /// execute_code (a script's run on the session's kernel). Each
    /// is done when its message is handed to the shell channel and the reply
    /// is queued; it may wait on `kernel` while a kernel is replaced (up to
    /// 5 s in Kernel::kill), which is why runs are a line apart from the
    /// document's. Order across the two lines needs nothing: a run sends its
    /// execute from the reply of its update_cell_source.
    pub run_line: Line,
}

/// A line of calls of one session. Taking a place never waits, so the reader
/// takes them in arrival order.
#[derive(Default)]
pub struct Line(parking_lot::Mutex<Option<tokio::sync::oneshot::Receiver<()>>>);

/// A place in a Line. Dropped, however the call ended, it lets the next one go.
pub struct Turn {
    ahead: Option<tokio::sync::oneshot::Receiver<()>>,
    _done: tokio::sync::oneshot::Sender<()>,
}

impl Line {
    /// The next place in the line: it comes after every place taken before it.
    pub fn take(&self) -> Turn {
        let (done, next) = tokio::sync::oneshot::channel();
        let ahead = self.0.lock().replace(next);
        Turn { ahead, _done: done }
    }
}

impl Turn {
    /// Waits until the call ahead in the line is done (its Turn dropped).
    pub async fn arrive(&mut self) {
        if let Some(ahead) = self.ahead.take() {
            let _ = ahead.await;
        }
    }
}

/// What the event pump does with a kernel event before the cell path: the
/// effects to run, and whether the event is fully handled by the widget path.
pub struct WidgetPre {
    pub effects: Vec<crate::widgets::Effect>,
    pub consumed: bool,
}

impl Session {
    /// Every session, opened from disk or restored from the editor's copy, is
    /// made here. The saved widget state becomes the store's (dead) models; the
    /// store is the only copy from here on, and save writes what the views
    /// reach, so a restored session loads the state the editor sends exactly as
    /// an open loads the file's.
    fn build(id: String, path: PathBuf, mut nb: Notebook) -> Arc<Self> {
        let widgets = Widgets::default();
        take_saved_widgets(&mut nb, &mut widgets.store.lock());
        Arc::new(Self {
            id,
            path,
            kernel_only: false,
            notebook: RwLock::new(nb),
            kernel: AsyncRwLock::new(None),
            msg_to_cell: DashMap::new(),
            msg_to_exec: DashMap::new(),
            kernel_state: parking_lot::Mutex::new("none".into()),
            clear_pending: DashMap::new(),
            widgets,
            closed: AtomicBool::new(false),
            start_gen: AtomicU64::new(0),
            kernel_gen: parking_lot::Mutex::new(0),
            doc_line: Line::default(),
            run_line: Line::default(),
        })
    }

    pub fn open(id: String, path: PathBuf) -> Result<Arc<Self>> {
        let nb = if path.exists() {
            Notebook::read(&path)?
        } else {
            Notebook::empty()
        };
        Self::open_with(id, path, nb)
    }

    /// A session of the notebook `nb`, which `path` holds (or will): what
    /// `open` does once the notebook is read. The open that skims the file
    /// (`Notebook::read_lazy`) comes here with a model whose stand-in images
    /// are tokens; nothing here reads those.
    pub fn open_with(id: String, path: PathBuf, nb: Notebook) -> Result<Arc<Self>> {
        Ok(Self::build(id, path, nb))
    }

    /// A session whose notebook is the editor's copy (restore_session). Nothing
    /// is read from `path`, and the file is written only by a later save.
    pub fn restore(id: String, path: PathBuf, nb: Notebook) -> Arc<Self> {
        Self::build(id, path, nb)
    }

    /// A session that is only a kernel, for scripts: it runs code in `dir`
    /// and has no notebook file. The notebook it holds is empty and has no
    /// metadata, so the kernel's language and name come from the start
    /// request, never from a notebook's.
    pub fn kernel_only(id: String, dir: PathBuf) -> Arc<Self> {
        let mut nb = Notebook::empty();
        nb.metadata = json!({});
        Arc::new(Self {
            id,
            path: dir,
            kernel_only: true,
            notebook: RwLock::new(nb),
            kernel: AsyncRwLock::new(None),
            msg_to_cell: DashMap::new(),
            msg_to_exec: DashMap::new(),
            kernel_state: parking_lot::Mutex::new("none".into()),
            clear_pending: DashMap::new(),
            widgets: Widgets::default(),
            closed: AtomicBool::new(false),
            start_gen: AtomicU64::new(0),
            kernel_gen: parking_lot::Mutex::new(0),
            doc_line: Line::default(),
            run_line: Line::default(),
        })
    }

    /// The directory the session's kernel runs in and its project is looked
    /// up from: a notebook's own directory, or the one a kernel-only session
    /// was opened on.
    pub fn dir(&self) -> Option<&Path> {
        if self.kernel_only {
            Some(&self.path)
        } else {
            self.path.parent()
        }
    }

    /// Begins a kernel start: its number, which is the newest from now on.
    pub fn next_start(&self) -> u64 {
        self.start_gen.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// The number of the newest kernel start (0: none began).
    pub fn current_start(&self) -> u64 {
        self.start_gen.load(Ordering::SeqCst)
    }

    /// Moves the kernel generation on (see `kernel_gen`) and returns the new
    /// one: the kernel being stopped, replaced or found dead sends no more
    /// cell events.
    pub fn retire_kernel(&self) -> u64 {
        let mut g = self.kernel_gen.lock();
        self.retire_locked(&mut g);
        *g
    }

    /// `retire_kernel`'s step for a caller that holds the generation lock
    /// already. The script runs of the kernel go with it: its late events are
    /// not routed to a run any more.
    pub fn retire_locked(&self, generation: &mut u64) {
        *generation += 1;
        self.msg_to_exec.clear();
    }

    /// The event pump's widget step, run before the cell path for every kernel
    /// event. `gen` is the kernel generation the pump was started with (see
    /// Store::gen): once the kernel was restarted or stopped, its late comm
    /// events are consumed with no effect, so they never bring a model back.
    /// Comm events go to the store. The output of a callback (comm_cell) or of
    /// an Output widget's capture is routed here; everything else passes on.
    pub fn widget_pre(&self, ev: &KernelEvent, gen: u64) -> WidgetPre {
        let (pre, finished) = {
            let mut store = self.widgets.store.lock();
            widget_pre_locked(&mut store, ev, gen)
        };
        if let Some(msg_id) = finished {
            self.widgets.comm_cell.remove(&msg_id);
        }
        pre
    }

    /// The first code cell, in notebook order, that shows the widget `model_id` (see
    /// Store::first_cell_reaching). The callback output of a comm message (an update,
    /// a custom message or an outputs flush) that names no cell goes there. The
    /// notebook is read and released before the store is taken.
    pub fn cell_showing(&self, model_id: &str) -> Option<String> {
        let cells: Vec<(String, Vec<String>)> = {
            let nb = self.notebook.read();
            nb.cells
                .iter()
                .filter(|c| matches!(c.cell_type, CellType::Code))
                .map(|c| (c.id.clone(), view_ids(&c.outputs)))
                .filter(|(_, views)| !views.is_empty())
                .collect()
        };
        self.widgets.store.lock().first_cell_reaching(&cells, model_id)
    }

    /// A kernel stopped or restarted: no callback output is routed any more,
    /// and every model is dead (kept, not connected). Returns the effects.
    pub fn widgets_reset(&self) -> Vec<Effect> {
        self.widgets.comm_cell.clear();
        // The models the cells show stay; the store drops the other dead ones.
        let roots = view_ids_in_cells(&self.notebook.read().cells);
        self.widgets.store.lock().reset(&roots)
    }

    pub fn snapshot(&self) -> SessionSnapshot {
        // The store is read and released before the notebook is taken.
        let widgets = self.widgets.store.lock().models_json();
        let nb = self.notebook.read();
        SessionSnapshot {
            id: self.id.clone(),
            path: self.path.to_string_lossy().to_string(),
            cells: nb.cells.iter().map(CellSnapshot::from).collect(),
            kernel_name: nb.kernel_name(),
            metadata: nb.metadata.clone(),
            nbformat: nb.nbformat,
            nbformat_minor: nb.nbformat_minor,
            widgets,
        }
    }

    /// The snapshot an `open` with stand-ins answers (D31): `snapshot`'s
    /// members in its order, as JSON built here by reference, with each image
    /// member of an output as its stand-in (notebook/lazy.rs). No image
    /// string is copied; every other string once. Returns the number of
    /// stand-ins too. The open itself takes the model's lock first and calls
    /// `snapshot_lazy_of`; this one, over a model that holds no token, is what
    /// the tests compare it with.
    #[cfg(test)]
    pub fn snapshot_lazy(&self) -> (Value, usize) {
        // The store is read and released before the notebook is taken.
        let widgets = self.widgets.store.lock().models_json();
        let nb = self.notebook.read();
        self.snapshot_lazy_of(&nb, widgets, None)
    }

    /// `snapshot_lazy` of the notebook `nb` (the session's, held by the
    /// caller) and the store's `widgets`. `pending`: the model's tokens of an
    /// open that skimmed the file, each made a stand-in from its head.
    pub fn snapshot_lazy_of(&self, nb: &Notebook, widgets: Vec<Value>, pending: Option<&crate::notebook::Pending>) -> (Value, usize) {
        let mut n = 0;
        let cells = nb
            .cells
            .iter()
            .map(|c| {
                let mut m = serde_json::Map::new();
                m.insert("id".into(), Value::String(c.id.clone()));
                m.insert("cell_type".into(), Value::String(c.cell_type.as_str().to_string()));
                m.insert("source".into(), Value::String(c.source.clone()));
                m.insert("execution_count".into(), c.execution_count.map_or(Value::Null, Value::from));
                let outputs = crate::notebook::lazy::lazy_outputs_with(&c.id, &c.outputs, pending);
                n += crate::notebook::lazy::count_stand_ins(&outputs);
                m.insert("outputs".into(), Value::Array(outputs));
                m.insert("metadata".into(), c.metadata.clone());
                // as CellSnapshot: the fields the editor did not name, only when there are some
                if !c.extra.is_empty() {
                    m.insert("extra".into(), Value::Object(c.extra.clone()));
                }
                Value::Object(m)
            })
            .collect();
        let mut snap = serde_json::Map::new();
        snap.insert("id".into(), Value::String(self.id.clone()));
        snap.insert("path".into(), Value::String(self.path.to_string_lossy().to_string()));
        snap.insert("cells".into(), Value::Array(cells));
        snap.insert("kernel_name".into(), nb.kernel_name().map_or(Value::Null, Value::String));
        snap.insert("metadata".into(), nb.metadata.clone());
        snap.insert("nbformat".into(), Value::from(nb.nbformat));
        snap.insert("nbformat_minor".into(), Value::from(nb.nbformat_minor));
        snap.insert("widgets".into(), Value::Array(widgets));
        (Value::Object(snap), n)
    }

    pub fn cell_index(&self, cell_id: &str) -> Option<usize> {
        let nb = self.notebook.read();
        nb.cells.iter().position(|c| c.id == cell_id)
    }

    pub fn update_cell_source(&self, cell_id: &str, source: String) -> Result<()> {
        let mut nb = self.notebook.write();
        let c = nb
            .cells
            .iter_mut()
            .find(|c| c.id == cell_id)
            .ok_or_else(|| anyhow!("cell {cell_id} not found"))?;
        c.source = source;
        Ok(())
    }

    pub fn set_cell_type(&self, cell_id: &str, ct: CellType) -> Result<()> {
        let mut nb = self.notebook.write();
        let c = nb
            .cells
            .iter_mut()
            .find(|c| c.id == cell_id)
            .ok_or_else(|| anyhow!("cell not found"))?;
        // Switching to non-code clears execution state
        if !matches!(ct, CellType::Code) {
            c.execution_count = None;
            c.outputs.clear();
        }
        c.cell_type = ct;
        Ok(())
    }

    pub fn insert_cell(&self, after_index: Option<usize>, cell_type: CellType) -> Result<String> {
        let mut nb = self.notebook.write();
        let new_cell = match cell_type {
            CellType::Code => Cell::new_code(),
            CellType::Markdown => Cell::new_markdown(""),
            CellType::Raw => {
                let mut c = Cell::new_code();
                c.cell_type = CellType::Raw;
                c
            }
        };
        let id = new_cell.id.clone();
        let idx = match after_index {
            Some(i) => (i + 1).min(nb.cells.len()),
            None => 0,
        };
        nb.cells.insert(idx, new_cell);
        Ok(id)
    }

    pub fn delete_cell(&self, cell_id: &str) -> Result<()> {
        let mut nb = self.notebook.write();
        let idx = nb
            .cells
            .iter()
            .position(|c| c.id == cell_id)
            .ok_or_else(|| anyhow!("cell not found"))?;
        nb.cells.remove(idx);
        if nb.cells.is_empty() {
            nb.cells.push(Cell::new_code());
        }
        Ok(())
    }

    pub fn move_cell(&self, cell_id: &str, delta: i64) -> Result<usize> {
        let mut nb = self.notebook.write();
        let idx = nb
            .cells
            .iter()
            .position(|c| c.id == cell_id)
            .ok_or_else(|| anyhow!("cell not found"))?;
        let new_idx = ((idx as i64 + delta).max(0) as usize).min(nb.cells.len() - 1);
        if new_idx == idx {
            return Ok(idx);
        }
        let cell = nb.cells.remove(idx);
        nb.cells.insert(new_idx, cell);
        Ok(new_idx)
    }

    pub fn save(&self) -> Result<()> {
        self.write_to(&self.path)
    }

    /// Writes the notebook with the widget state its views reach (see
    /// widgets.rs export_saved). The cells, the store and the metadata are read
    /// one lock at a time: the store is taken and released before the notebook,
    /// never both at once. A view that appears between the reads sends the
    /// round again; after the last round the state of that round is written.
    /// The written metadata is a copy: the notebook keeps what it loaded, and
    /// the store stays the only copy of the widget state.
    fn write_to(&self, path: &Path) -> Result<()> {
        if self.kernel_only {
            return Err(anyhow!("a kernel session has no notebook file"));
        }
        const ROUNDS: usize = 3;
        let mut round = 0;
        loop {
            round += 1;
            let roots = view_ids_in_cells(&self.notebook.read().cells);
            let (exported, foreign) = {
                let store = self.widgets.store.lock();
                (store.export_saved(&roots), store.foreign_saved)
            };
            let nb = self.notebook.read();
            if round < ROUNDS && view_ids_in_cells(&nb.cells) != roots {
                continue;
            }
            let mut metadata = nb.metadata.clone();
            apply_widget_metadata(&mut metadata, exported, foreign);
            return nb.write_with_metadata(path, metadata);
        }
    }

    /// Wipe outputs and execution_count from every cell in the session.
    pub fn clear_outputs(&self) {
        let mut nb = self.notebook.write();
        for cell in nb.cells.iter_mut() {
            cell.outputs.clear();
            cell.execution_count = None;
            // drop the execution-timing stamp too, so it isn't re-saved and the
            // frontend can't rebuild the "✓ 1.6s" badge from it after a clear
            if let Some(obj) = cell.metadata.as_object_mut() {
                obj.remove("execution");
            }
        }
    }

    /// Wipe outputs, execution_count and timing for a single cell by id.
    pub fn clear_cell_output(&self, cell_id: &str) {
        let mut nb = self.notebook.write();
        if let Some(cell) = nb.cells.iter_mut().find(|c| c.id == cell_id) {
            cell.outputs.clear();
            cell.execution_count = None;
            if let Some(obj) = cell.metadata.as_object_mut() {
                obj.remove("execution");
            }
        }
    }

    /// Replace the cell list wholesale from a frontend snapshot.
    /// Outputs/exec_count are preserved for cells whose id is in the new list.
    /// Cells absent from `incoming` are dropped (this is how the buffer drives
    /// deletion). Cells with id starting "new_" get a fresh id.
    pub fn replace_cells(&self, incoming: Vec<(String, String, String)>) -> Result<Vec<String>> {
        let mut nb = self.notebook.write();
        // Index existing cells by id for output preservation
        let mut existing: std::collections::HashMap<String, Cell> = std::collections::HashMap::new();
        for c in nb.cells.drain(..) {
            existing.insert(c.id.clone(), c);
        }
        let mut new_ids = Vec::with_capacity(incoming.len());
        let mut new_cells = Vec::with_capacity(incoming.len());
        for (id, ctype, source) in incoming {
            let cell_type = CellType::from_str(&ctype);
            let final_id = if id.starts_with("new_") || id.is_empty() {
                let mut c = match cell_type {
                    CellType::Code => Cell::new_code(),
                    CellType::Markdown => Cell::new_markdown(""),
                    CellType::Raw => {
                        let mut c = Cell::new_code();
                        c.cell_type = CellType::Raw;
                        c
                    }
                };
                c.source = source;
                let id = c.id.clone();
                new_cells.push(c);
                id
            } else if let Some(mut prev) = existing.remove(&id) {
                // Cell type change clears outputs
                if std::mem::discriminant(&prev.cell_type) != std::mem::discriminant(&cell_type) {
                    prev.outputs.clear();
                    prev.execution_count = None;
                }
                prev.cell_type = cell_type;
                prev.source = source;
                new_cells.push(prev);
                id
            } else {
                // ID claimed but doesn't exist; create fresh with that id
                let mut c = Cell::new_code();
                c.id = id.clone();
                c.cell_type = cell_type;
                c.source = source;
                new_cells.push(c);
                id
            };
            new_ids.push(final_id);
        }
        nb.cells = new_cells;
        if nb.cells.is_empty() {
            nb.cells.push(Cell::new_code());
            new_ids.push(nb.cells[0].id.clone());
        }
        Ok(new_ids)
    }

    pub fn save_to(&self, path: &PathBuf) -> Result<()> {
        self.write_to(path)
    }

    /// The kernel event of a script run (see `msg_to_exec`): None unless its
    /// parent request is routed to a run, else the run's id and what the
    /// frontend is told, in order. Shaped as `apply_event`'s payloads:
    /// stream, display_data, execute_result, error, clear_output and
    /// update_display_data. execute_input, a status and the reply tell
    /// nothing by themselves; they build up the run's end. With the reply in
    /// and the iopub idle too (in either order), or an aborted reply (no idle
    /// is waited for), the run is over: its route goes and a `done` payload
    /// (`status` of the reply, `execution_count`) comes last. The notebook is
    /// never touched, and neither is a cell's run (those parents are not
    /// routed here). A routed event always gives Some, so the caller knows
    /// the run took it even when nothing is to be sent.
    pub fn exec_event(&self, ev: &KernelEvent) -> Option<(String, Vec<Value>)> {
        let parent = match ev {
            // Widget comm traffic belongs to the widget store, and the exit
            // marker to the event pump.
            KernelEvent::CommOpen { .. } | KernelEvent::CommMsg { .. } | KernelEvent::CommClose { .. } | KernelEvent::Exited => {
                return None
            }
            KernelEvent::Stream { parent_msg_id, .. }
            | KernelEvent::DisplayData { parent_msg_id, .. }
            | KernelEvent::ExecuteResult { parent_msg_id, .. }
            | KernelEvent::Error { parent_msg_id, .. }
            | KernelEvent::Status { parent_msg_id, .. }
            | KernelEvent::ExecuteInput { parent_msg_id, .. }
            | KernelEvent::ExecuteReply { parent_msg_id, .. }
            | KernelEvent::UpdateDisplayData { parent_msg_id, .. }
            | KernelEvent::ClearOutput { parent_msg_id, .. }
            | KernelEvent::KernelInfo { parent_msg_id, .. } => parent_msg_id.as_deref()?,
        };
        let mut route = self.msg_to_exec.get_mut(parent)?;
        let mut out = Vec::new();
        match ev {
            KernelEvent::Stream { name, text, .. } => {
                out.push(json!({ "kind": "stream", "name": name, "text": text }));
            }
            KernelEvent::DisplayData { data, metadata, transient, .. } => {
                out.push(json!({ "kind": "display_data", "data": data, "metadata": metadata,
                                 "transient": transient }));
            }
            KernelEvent::ExecuteResult { execution_count, data, metadata, .. } => {
                route.count = Some(*execution_count);
                out.push(json!({ "kind": "execute_result", "execution_count": execution_count,
                                 "data": data, "metadata": metadata }));
            }
            KernelEvent::Error { ename, evalue, traceback, .. } => {
                out.push(json!({ "kind": "error", "ename": ename, "evalue": evalue,
                                 "traceback": traceback }));
            }
            KernelEvent::ClearOutput { wait, .. } => {
                out.push(json!({ "kind": "clear_output", "wait": wait }));
            }
            KernelEvent::UpdateDisplayData { data, metadata, transient, .. } => {
                // An update with no display id can reach no output (as in
                // apply_event): nothing is told.
                if let Some(display_id) = transient.get("display_id").and_then(|v| v.as_str()) {
                    out.push(json!({ "kind": "update_display_data", "display_id": display_id,
                                     "data": data, "metadata": metadata }));
                }
            }
            KernelEvent::ExecuteInput { execution_count, .. } => {
                route.count = Some(*execution_count);
            }
            KernelEvent::Status { execution_state, .. } => {
                if execution_state == "idle" {
                    route.idle = true;
                }
            }
            KernelEvent::ExecuteReply { status, execution_count, .. } => {
                // Older kernels say `abort` where the protocol says `aborted`.
                route.reply = Some(if status == "abort" { "aborted".to_string() } else { status.clone() });
                if *execution_count > 0 {
                    route.count = Some(*execution_count);
                }
            }
            // never sent with an execute request as its parent; taken, not told
            KernelEvent::KernelInfo { .. } => {}
            KernelEvent::CommOpen { .. } | KernelEvent::CommMsg { .. } | KernelEvent::CommClose { .. } | KernelEvent::Exited => {
                return None
            }
        }
        let exec_id = route.exec_id.clone();
        let finished = match route.reply.as_deref() {
            Some("aborted") => true,
            Some(_) => route.idle,
            None => false,
        };
        if finished {
            let done = json!({ "kind": "done", "status": route.reply, "execution_count": route.count });
            drop(route);
            self.msg_to_exec.remove(parent);
            out.push(done);
        }
        Some((exec_id, out))
    }

    /// Apply a kernel event to notebook state (mutate cell outputs, exec count).
    /// Returns (cell_id, augmented event payload to send to frontend).
    pub fn apply_event(&self, ev: &KernelEvent) -> Option<(String, Value)> {
        let parent = match ev {
            // Widget comm traffic belongs to the widget store, never to a cell.
            KernelEvent::CommOpen { .. } | KernelEvent::CommMsg { .. } | KernelEvent::CommClose { .. } => {
                return None
            }
            // The kernel's exit is the pump's business, never a cell's.
            KernelEvent::Exited => return None,
            KernelEvent::Stream { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::DisplayData { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::ExecuteResult { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::Error { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::Status { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::ExecuteInput { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::ExecuteReply { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::UpdateDisplayData { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::ClearOutput { parent_msg_id, .. } => parent_msg_id.clone(),
            KernelEvent::KernelInfo { parent_msg_id, .. } => parent_msg_id.clone(),
        }?;
        // The output of a widget callback (comm_cell) belongs to the widget's
        // cell. Every other event of an execution maps through msg_to_cell.
        let cell_id = match self.msg_to_cell.get(&parent) {
            Some(cell) => cell.clone(),
            None => {
                // A display handle updated by a callback (dh.update) belongs to
                // the callback's cell too, as in the classic notebook.
                let output = matches!(
                    ev,
                    KernelEvent::Stream { .. }
                        | KernelEvent::DisplayData { .. }
                        | KernelEvent::ExecuteResult { .. }
                        | KernelEvent::Error { .. }
                        | KernelEvent::ClearOutput { .. }
                        | KernelEvent::UpdateDisplayData { .. }
                );
                if !output {
                    return None;
                }
                self.widgets.comm_cell.get(&parent)?.clone()
            }
        };

        let mut nb = self.notebook.write();

        // A display handle's update can target outputs in any cell, so it is
        // resolved against the whole notebook before one cell is borrowed.
        if let KernelEvent::UpdateDisplayData { data, metadata, transient, .. } = ev {
            let display_id = transient.get("display_id").and_then(|v| v.as_str())?;
            let mut cells = Vec::new();
            for c in nb.cells.iter_mut() {
                let mut hit = false;
                for o in c.outputs.iter_mut() {
                    if output_display_id(o) == Some(display_id) {
                        o["data"] = data.clone();
                        o["metadata"] = metadata.clone();
                        hit = true;
                    }
                }
                if hit {
                    cells.push(c.id.clone());
                }
            }
            return Some((cell_id, json!({
                "kind": "update_display_data", "display_id": display_id,
                "data": data, "metadata": metadata, "cells": cells,
            })));
        }

        let cell = nb.cells.iter_mut().find(|c| c.id == cell_id)?;

        // The deferred half of clear_output(wait=True): the first output after
        // it replaces what was there. The payload says so, so the frontend
        // clears at the same point instead of tracking it separately.
        let is_output = matches!(ev,
            KernelEvent::Stream { .. } | KernelEvent::DisplayData { .. }
            | KernelEvent::ExecuteResult { .. } | KernelEvent::Error { .. });
        let clear_first = is_output && self.clear_pending.remove(&cell_id).is_some();
        if clear_first {
            cell.outputs.clear();
        }

        let mut payload = match ev {
            // Unreachable here (the parent match returns first); kept so the
            // match stays exhaustive without a panic path in the event pump.
            KernelEvent::CommOpen { .. } | KernelEvent::CommMsg { .. } | KernelEvent::CommClose { .. } | KernelEvent::Exited => {
                return None
            }
            KernelEvent::Stream { name, text, .. } => {
                // Coalesce consecutive streams of same name, appending in
                // place: the text of a long run is never copied per event.
                let coalesced = match cell.outputs.last_mut() {
                    Some(last)
                        if last.get("output_type").and_then(|v| v.as_str()) == Some("stream")
                            && last.get("name").and_then(|v| v.as_str()) == Some(name.as_str()) =>
                    {
                        append_stream_text(last, text);
                        true
                    }
                    _ => false,
                };
                if !coalesced {
                    cell.outputs.push(json!({
                        "output_type": "stream",
                        "name": name,
                        "text": text,
                    }));
                }
                json!({ "kind": "stream", "name": name, "text": text })
            }
            KernelEvent::DisplayData { data, metadata, transient, .. } => {
                let mut out = json!({
                    "output_type": "display_data",
                    "data": data,
                    "metadata": metadata,
                });
                // Kept in memory so update_display_data can find this output.
                // Not part of nbformat: Cell::to_json drops it on save.
                if transient.get("display_id").is_some() {
                    out["transient"] = transient.clone();
                }
                cell.outputs.push(out);
                json!({ "kind": "display_data", "data": data, "metadata": metadata,
                        "transient": transient })
            }
            KernelEvent::UpdateDisplayData { .. } => unreachable!("handled above"),
            KernelEvent::ExecuteResult {
                execution_count,
                data,
                metadata,
                ..
            } => {
                cell.execution_count = Some(*execution_count);
                let out = json!({
                    "output_type": "execute_result",
                    "execution_count": execution_count,
                    "data": data,
                    "metadata": metadata,
                });
                cell.outputs.push(out.clone());
                // The metadata goes to the editor too (an Image's width, a
                // JSON's expanded flag, a retina figure), so its copy of the
                // output equals the stored one and a save from that copy
                // loses nothing. Same as display_data above.
                json!({ "kind": "execute_result", "execution_count": execution_count,
                        "data": data, "metadata": metadata })
            }
            KernelEvent::Error {
                ename,
                evalue,
                traceback,
                ..
            } => {
                let out = json!({
                    "output_type": "error",
                    "ename": ename,
                    "evalue": evalue,
                    "traceback": traceback,
                });
                cell.outputs.push(out.clone());
                json!({ "kind": "error", "ename": ename, "evalue": evalue, "traceback": traceback })
            }
            KernelEvent::ExecuteInput { execution_count, .. } => {
                cell.execution_count = Some(*execution_count);
                cell.outputs.clear(); // clear previous outputs at start of new execution
                self.clear_pending.remove(&cell_id);
                // Record Jupyter-standard timing metadata (the same keys
                // JupyterLab's "record timing" writes and VSCode reads), so
                // the execution duration survives save + reopen.
                if !cell.metadata.is_object() {
                    cell.metadata = json!({});
                }
                // The start stamp goes to the editor in the payload too, so
                // its metadata mirrors the file exactly.
                let started = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
                cell.metadata["execution"] = json!({ "iopub.execute_input": &started });
                json!({ "kind": "execute_input", "execution_count": execution_count, "started": started })
            }
            KernelEvent::Status { execution_state, .. } => {
                // Stamp the end-of-execution time here, on the iopub
                // status:idle event, rather than relying solely on the shell
                // execute_reply. execute_input (iopub) and execute_reply
                // (shell) arrive on two sockets drained by two tasks into one
                // channel, so execute_reply can be applied BEFORE the
                // execute_input that creates metadata.execution, and the end
                // stamp is then dropped, so the duration vanishes after
                // save+reopen. status:idle rides the same iopub stream as
                // execute_input, so it is always applied after it. We write
                // the JupyterLab/VSCode key shell.execute_reply so the timing
                // round-trips for those tools too. stamp_end is idempotent, so
                // this and the execute_reply arm below cooperate: whichever
                // runs first records the end and the other is a no-op.
                let ended = if execution_state == "idle" { stamp_end(cell) } else { None };
                let mut p = json!({ "kind": "status", "state": execution_state });
                if let Some(e) = ended {
                    p["ended"] = json!(e);
                }
                p
            }
            KernelEvent::ExecuteReply {
                status,
                execution_count,
                ..
            } => {
                let ended = stamp_end(cell); // fallback; status:idle above is the primary path
                // A run whose cell was cleared while it ran ends with its count,
                // as JupyterLab sets it from the reply (an aborted reply has none).
                if cell.execution_count.is_none() && *execution_count > 0 {
                    cell.execution_count = Some(*execution_count);
                }
                let mut p = json!({ "kind": "execute_reply", "status": status, "execution_count": execution_count });
                if let Some(e) = ended {
                    p["ended"] = json!(e);
                }
                p
            }
            KernelEvent::ClearOutput { wait, .. } => {
                if *wait {
                    self.clear_pending.insert(cell_id.clone(), ());
                } else {
                    cell.outputs.clear();
                }
                json!({ "kind": "clear_output", "wait": wait })
            }
            KernelEvent::KernelInfo { info, .. } => {
                json!({ "kind": "kernel_info", "info": info })
            }
        };
        if clear_first {
            payload["clear_first"] = json!(true);
        }
        Some((cell_id, payload))
    }
}

/// widget_pre under the store lock. The second value is the msg_id of one of
/// our messages whose idle just arrived: its comm_cell entry ends (the caller
/// removes it after the lock is released).
fn widget_pre_locked(store: &mut Store, ev: &KernelEvent, gen: u64) -> (WidgetPre, Option<String>) {
    if gen != store.gen() {
        // A pump of a kernel that was restarted or stopped: its comm events are
        // consumed with no effect; the rest is the cell path's, as before.
        return (WidgetPre { effects: Vec::new(), consumed: ev.is_comm() }, None);
    }
    let none = |effects: Vec<Effect>, consumed: bool| {
        (WidgetPre { effects, consumed }, None)
    };
    match ev {
        KernelEvent::CommOpen { comm_id, target_name, data, metadata, buffers, .. } => {
            none(store.comm_open(comm_id, target_name, data, metadata, buffers), true)
        }
        KernelEvent::CommMsg { comm_id, data, buffers, parent_msg_id, .. } => {
            none(store.comm_msg(comm_id, data, buffers, parent_msg_id.as_deref()), true)
        }
        KernelEvent::CommClose { comm_id, .. } => none(store.comm_close(comm_id), true),
        KernelEvent::Status { execution_state, parent_msg_id: Some(parent), .. } => {
            let idle = execution_state == "idle";
            // Read before on_idle, which ends the message (it is no longer ours).
            let ours = store.is_ours(parent);
            // An idle always reaches the store: it ends an update in flight of
            // ours, and is a no-op for any other parent.
            let effects = if idle { store.on_idle(parent) } else { Vec::new() };
            if ours {
                // Our busy and idle are not kernel events: no notification to Lua.
                let finished = if idle { Some(parent.clone()) } else { None };
                (WidgetPre { effects, consumed: true }, finished)
            } else {
                (WidgetPre { effects, consumed: false }, None)
            }
        }
        KernelEvent::Stream { parent_msg_id: Some(parent), .. }
        | KernelEvent::DisplayData { parent_msg_id: Some(parent), .. }
        | KernelEvent::ExecuteResult { parent_msg_id: Some(parent), .. }
        | KernelEvent::Error { parent_msg_id: Some(parent), .. }
        | KernelEvent::ClearOutput { parent_msg_id: Some(parent), .. } => {
            match store.route_output(parent, ev) {
                Some(effects) => none(effects, true),
                None => none(Vec::new(), false),
            }
        }
        KernelEvent::UpdateDisplayData { data, metadata, transient, .. } => {
            // Every Output widget showing the display is updated; the cell's
            // own outputs are still updated by the cell path.
            match transient.get("display_id").and_then(Value::as_str) {
                Some(display_id) => none(store.update_display(display_id, data, metadata), false),
                None => none(Vec::new(), false),
            }
        }
        _ => none(Vec::new(), false),
    }
}

/// Appends `text` to the `text` of a stream output, in place. A saved output
/// keeps its text as a list of lines (nbformat): it is joined once and from
/// then on is a string, so the lines are kept and a long run stays linear.
fn append_stream_text(out: &mut Value, text: &str) {
    match out.get_mut("text") {
        Some(Value::String(s)) => s.push_str(text),
        Some(slot) => {
            let mut joined = match slot {
                Value::Array(lines) => lines.iter().filter_map(Value::as_str).collect::<String>(),
                _ => String::new(),
            };
            joined.push_str(text);
            *slot = Value::String(joined);
        }
        None => out["text"] = Value::String(text.to_string()),
    }
}

/// The display_id an output was created with, if it has one.
fn output_display_id(o: &Value) -> Option<&str> {
    o.get("transient")?.get("display_id")?.as_str()
}

/// Moves the state entry of `metadata.widgets` out of the notebook into the
/// store (as dead models). Only that entry leaves: a key next to it stays in
/// the notebook, and the widgets object goes with the last of its keys. A
/// block that cannot be read stays where it is and the store records it, so
/// save writes it back unchanged unless reachable state replaces it.
fn take_saved_widgets(nb: &mut Notebook, store: &mut Store) {
    let Some(block) = nb.metadata.get("widgets") else {
        return;
    };
    match store.load_saved(block) {
        Ok(loaded) => {
            tracing::debug!(models = loaded, "saved widget state moved into the store");
            remove_state_entry(&mut nb.metadata);
        }
        Err(e) => {
            tracing::warn!("metadata.widgets kept as it is: {e}");
            store.foreign_saved = true;
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct SessionSnapshot {
    pub id: String,
    pub path: String,
    pub cells: Vec<CellSnapshot>,
    pub kernel_name: Option<String>,
    pub metadata: Value,
    pub nbformat: i64,
    pub nbformat_minor: i64,
    /// The widget models of the store, in the saved-state shape (see
    /// widgets.rs models_json), buffers base64, `live` set for the current kernel.
    pub widgets: Vec<Value>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kernel::KernelEvent;
    use crate::widgets::STATE_MIME;
    use bytes::Bytes;

    fn session_with_one_code_cell() -> (Session, String) {
        let nb = Notebook::empty(); // one empty code cell
        let cell_id = nb.cells[0].id.clone();
        let s = Session {
            id: "s1".into(),
            path: std::env::temp_dir().join("jupynvim-test.ipynb"),
            kernel_only: false,
            notebook: RwLock::new(nb),
            kernel: AsyncRwLock::new(None),
            msg_to_cell: DashMap::new(),
            msg_to_exec: DashMap::new(),
            kernel_state: parking_lot::Mutex::new("none".into()),
            clear_pending: DashMap::new(),
            widgets: Default::default(),
            closed: AtomicBool::new(false),
            start_gen: AtomicU64::new(0),
            kernel_gen: parking_lot::Mutex::new(0),
            doc_line: Line::default(),
            run_line: Line::default(),
        };
        s.msg_to_cell.insert("msg1".into(), cell_id.clone());
        (s, cell_id)
    }

    #[test]
    fn kernel_starts_are_numbered_and_only_the_newest_is_current() {
        let (s, _) = session_with_one_code_cell();
        assert_eq!(s.current_start(), 0);
        let first = s.next_start();
        assert_eq!((first, s.current_start()), (1, 1));
        let second = s.next_start();
        assert_eq!((second, s.current_start()), (2, 2));
        assert_ne!(first, s.current_start(), "the first start is no longer the newest");
        assert!(!s.closed.load(Ordering::SeqCst));
    }

    fn execution(s: &Session, cell_id: &str) -> Value {
        let nb = s.notebook.read();
        nb.cells
            .iter()
            .find(|c| c.id == cell_id)
            .unwrap()
            .metadata
            .get("execution")
            .cloned()
            .unwrap_or(json!(null))
    }

    fn outputs(s: &Session, cell_id: &str) -> Vec<Value> {
        let nb = s.notebook.read();
        nb.cells.iter().find(|c| c.id == cell_id).unwrap().outputs.clone()
    }

    fn display(png: &str, display_id: Option<&str>) -> KernelEvent {
        KernelEvent::DisplayData {
            msg_id: "d".into(),
            parent_msg_id: Some("msg1".into()),
            data: json!({ "image/png": png }),
            metadata: json!({}),
            transient: display_id.map(|d| json!({ "display_id": d })).unwrap_or(json!({})),
        }
    }

    #[test]
    fn clear_output_wait_replaces_on_the_next_output() {
        // A live plot loop: display, clear_output(wait=True), display, ...
        // Each clear must land when the next frame arrives, leaving one frame,
        // not one per iteration (JupyterLab keeps 1; this used to keep all).
        let (s, cid) = session_with_one_code_cell();
        for frame in ["F1", "F2", "F3"] {
            s.apply_event(&KernelEvent::ClearOutput { parent_msg_id: Some("msg1".into()), wait: true });
            let (_, payload) = s.apply_event(&display(frame, None)).unwrap();
            if frame != "F1" {
                assert_eq!(payload["clear_first"], json!(true), "frontend not told to clear");
            }
        }
        let outs = outputs(&s, &cid);
        assert_eq!(outs.len(), 1, "frames stacked: {outs:?}");
        assert_eq!(outs[0]["data"]["image/png"], json!("F3"));
    }

    #[test]
    fn clear_output_wait_does_not_clear_early() {
        // Until the next output arrives the old one stays, so there is no
        // blank flash between frames.
        let (s, cid) = session_with_one_code_cell();
        s.apply_event(&display("F1", None));
        s.apply_event(&KernelEvent::ClearOutput { parent_msg_id: Some("msg1".into()), wait: true });
        assert_eq!(outputs(&s, &cid).len(), 1);
        s.apply_event(&KernelEvent::ClearOutput { parent_msg_id: Some("msg1".into()), wait: false });
        assert_eq!(outputs(&s, &cid).len(), 0, "clear_output(wait=False) is immediate");
    }

    #[test]
    fn update_display_data_replaces_the_displayed_output() {
        // h = display(fig, display_id=True); h.update(fig2) must show and save
        // fig2. The update used to be forwarded and then dropped.
        let (s, cid) = session_with_one_code_cell();
        s.apply_event(&display("OLD", Some("h1")));
        s.apply_event(&display("OTHER", Some("h2")));
        let (_, payload) = s.apply_event(&KernelEvent::UpdateDisplayData {
            msg_id: "u".into(),
            parent_msg_id: Some("msg1".into()),
            data: json!({ "image/png": "NEW" }),
            metadata: json!({}),
            transient: json!({ "display_id": "h1" }),
        }).unwrap();
        let outs = outputs(&s, &cid);
        assert_eq!(outs[0]["data"]["image/png"], json!("NEW"));
        assert_eq!(outs[1]["data"]["image/png"], json!("OTHER"), "wrong display updated");
        assert_eq!(payload["cells"], json!([cid.clone()]));

        // transient is how the update found its target; it is not nbformat
        let saved = s.notebook.read().cells[0].to_json();
        assert!(saved["outputs"][0].get("transient").is_none(), "transient leaked into the .ipynb");
        assert_eq!(saved["outputs"][0]["data"]["image/png"], json!("NEW"));
    }

    #[test]
    fn clear_outputs_drops_execution_metadata() {
        // Clearing a cell's output must also drop metadata.execution, else the
        // frontend's saved_duration_ns rebuilds the "✓ 1.6s" badge from it.
        let (s, cid) = session_with_one_code_cell();
        {
            let mut nb = s.notebook.write();
            let cell = nb.cells.iter_mut().find(|c| c.id == cid).unwrap();
            cell.execution_count = Some(4);
            cell.metadata["execution"] = json!({
                "iopub.execute_input": "2026-06-13T00:00:00.100Z",
                "shell.execute_reply": "2026-06-13T00:00:00.450Z",
            });
        }
        assert!(execution(&s, &cid) != json!(null), "setup: timing should be set");
        s.clear_outputs();
        let nb = s.notebook.read();
        let cell = nb.cells.iter().find(|c| c.id == cid).unwrap();
        assert!(cell.execution_count.is_none(), "execution_count not cleared");
        assert!(
            cell.metadata.get("execution").is_none(),
            "timing metadata not cleared by clear_outputs"
        );
    }

    #[test]
    fn a_run_cleared_while_it_ran_ends_with_its_count() {
        // A clear during a run drops the count execute_input set; the reply
        // gives it back, as JupyterLab does. An aborted reply carries none
        // (0), and a cell that has a count keeps it.
        let (s, cell_id) = session_with_one_code_cell();
        let count = |s: &Session| s.notebook.read().cells.iter().find(|c| c.id == cell_id).unwrap().execution_count;
        s.apply_event(&KernelEvent::ExecuteInput { parent_msg_id: Some("msg1".into()), execution_count: 7, code: "x".into() });
        s.clear_outputs();
        assert_eq!(count(&s), None);
        s.apply_event(&KernelEvent::ExecuteReply { parent_msg_id: Some("msg1".into()), status: "abort".into(), execution_count: 0 });
        assert_eq!(count(&s), None, "an aborted reply has no count to give");
        s.apply_event(&KernelEvent::ExecuteReply { parent_msg_id: Some("msg1".into()), status: "ok".into(), execution_count: 7 });
        assert_eq!(count(&s), Some(7), "the reply gives the cleared run its count");
        s.apply_event(&KernelEvent::ExecuteReply { parent_msg_id: Some("msg1".into()), status: "ok".into(), execution_count: 9 });
        assert_eq!(count(&s), Some(7), "a cell with a count keeps it");
    }

    #[test]
    fn end_stamp_survives_reply_before_input_race() {
        // The bug: shell execute_reply (its own socket/task) gets applied
        // BEFORE the iopub execute_input that creates metadata.execution, so
        // the old code dropped the end stamp and the duration vanished after
        // save+reopen. status:idle (same iopub stream as execute_input, always
        // applied after it) must still record the end.
        let (s, cell_id) = session_with_one_code_cell();
        s.apply_event(&KernelEvent::ExecuteReply {
            parent_msg_id: Some("msg1".into()),
            status: "ok".into(),
            execution_count: 4,
        });
        s.apply_event(&KernelEvent::ExecuteInput {
            parent_msg_id: Some("msg1".into()),
            execution_count: 4,
            code: "x = 1".into(),
        });
        s.apply_event(&KernelEvent::Status {
            parent_msg_id: Some("msg1".into()),
            execution_state: "idle".into(),
        });
        let exec = execution(&s, &cell_id);
        assert!(exec.get("iopub.execute_input").is_some(), "start missing");
        assert!(
            exec.get("shell.execute_reply").is_some(),
            "end stamp lost to the reply-before-input race"
        );
    }

    #[test]
    fn end_stamp_normal_order() {
        let (s, cell_id) = session_with_one_code_cell();
        s.apply_event(&KernelEvent::ExecuteInput {
            parent_msg_id: Some("msg1".into()),
            execution_count: 1,
            code: "x = 1".into(),
        });
        s.apply_event(&KernelEvent::ExecuteReply {
            parent_msg_id: Some("msg1".into()),
            status: "ok".into(),
            execution_count: 1,
        });
        let exec = execution(&s, &cell_id);
        assert!(exec.get("shell.execute_reply").is_some(), "end missing");
    }

    #[test]
    fn execute_result_event_carries_metadata() {
        // What the event tells the editor is what the backend stores in the
        // output, so the editor's copy of an execute_result (a retina figure's
        // image/png entry, an Image(width=...), a JSON's expanded flag) equals
        // the backend's and a recovery or a save from that copy drops nothing.
        let (s, cell_id) = session_with_one_code_cell();
        s.apply_event(&KernelEvent::ExecuteInput {
            parent_msg_id: Some("msg1".into()),
            execution_count: 1,
            code: "Image(...)".into(),
        });
        let meta = json!({ "image/png": { "width": 7 } });
        let (_, payload) = s
            .apply_event(&KernelEvent::ExecuteResult {
                msg_id: "r".into(),
                parent_msg_id: Some("msg1".into()),
                execution_count: 1,
                data: json!({ "image/png": "AAAA", "text/plain": "<IPython.core.display.Image object>" }),
                metadata: meta.clone(),
            })
            .unwrap();
        assert_eq!(payload["kind"], json!("execute_result"));
        assert_eq!(payload["metadata"], meta, "the event dropped the output's metadata");
        let outs = outputs(&s, &cell_id);
        assert_eq!(outs.len(), 1);
        assert_eq!(outs[0]["metadata"], meta);
        assert_eq!(payload["metadata"], outs[0]["metadata"], "the event and the stored output differ");
        assert_eq!(payload["data"], outs[0]["data"]);
        assert_eq!(payload["execution_count"], outs[0]["execution_count"]);
    }

    #[test]
    fn status_idle_without_execution_is_noop() {
        // A bare status:idle (e.g. from kernel startup, no execute_input) must
        // not invent an execution object.
        let (s, cell_id) = session_with_one_code_cell();
        s.apply_event(&KernelEvent::Status {
            parent_msg_id: Some("msg1".into()),
            execution_state: "idle".into(),
        });
        assert!(execution(&s, &cell_id).is_null(), "idle fabricated execution metadata");
    }

    #[test]
    fn snapshot_carries_nbformat_and_extra() {
        let nb = Notebook::from_json(
            r#"{"cells":[{"cell_type":"markdown","id":"m","metadata":{},"source":"hi","attachments":{"a.png":{"image/png":"AAAA"}}},{"cell_type":"code","id":"c","metadata":{},"source":"x","execution_count":null,"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":4}"#,
        )
        .unwrap();
        let path = std::env::temp_dir().join(format!(
            "jupynvim-snapshot-test-{}-{}.ipynb",
            std::process::id(),
            uuid::Uuid::new_v4()
        ));
        let s = Session::restore("s1".into(), path, nb);
        let snap = s.snapshot();
        assert_eq!(snap.nbformat, 4);
        assert_eq!(snap.nbformat_minor, 4);
        assert_eq!(snap.cells[0].extra["attachments"]["a.png"]["image/png"], json!("AAAA"));
        assert!(snap.cells[1].extra.is_empty());
        let v = serde_json::to_value(&snap).unwrap();
        assert_eq!(v["nbformat"], json!(4));
        assert_eq!(v["nbformat_minor"], json!(4));
        assert_eq!(v["cells"][0]["extra"]["attachments"]["a.png"]["image/png"], json!("AAAA"));
        assert!(v["cells"][1].get("extra").is_none(), "an empty extra must not be serialized");
    }

    #[test]
    fn execute_input_payload_carries_the_start_stamp() {
        let (s, cell_id) = session_with_one_code_cell();
        let (_, payload) = s
            .apply_event(&KernelEvent::ExecuteInput {
                parent_msg_id: Some("msg1".into()),
                execution_count: 1,
                code: "x = 1".into(),
            })
            .unwrap();
        let started = payload["started"].as_str().expect("execute_input carries no start stamp").to_string();
        assert_eq!(execution(&s, &cell_id)["iopub.execute_input"], json!(started));
    }

    #[test]
    fn end_stamp_rides_on_the_event_that_wrote_it() {
        // Idle first: the status event carries the end stamp, a later idle and
        // the execute_reply after it carry none.
        let (s, cell_id) = session_with_one_code_cell();
        s.apply_event(&KernelEvent::ExecuteInput {
            parent_msg_id: Some("msg1".into()),
            execution_count: 1,
            code: "x = 1".into(),
        });
        let (_, idle1) = s
            .apply_event(&KernelEvent::Status {
                parent_msg_id: Some("msg1".into()),
                execution_state: "idle".into(),
            })
            .unwrap();
        let ended = idle1["ended"].as_str().expect("the idle that wrote the end carries no stamp").to_string();
        assert_eq!(execution(&s, &cell_id)["shell.execute_reply"], json!(ended));
        let (_, idle2) = s
            .apply_event(&KernelEvent::Status {
                parent_msg_id: Some("msg1".into()),
                execution_state: "idle".into(),
            })
            .unwrap();
        assert!(idle2.get("ended").is_none(), "a second idle re-stamped the end");
        let (_, reply) = s
            .apply_event(&KernelEvent::ExecuteReply {
                parent_msg_id: Some("msg1".into()),
                status: "ok".into(),
                execution_count: 1,
            })
            .unwrap();
        assert!(reply.get("ended").is_none(), "execute_reply after idle re-stamped the end");
        assert_eq!(execution(&s, &cell_id)["shell.execute_reply"], json!(ended));

        // Reply first (the race the iopub path guards against): the reply
        // event carries the end stamp, the idle that follows carries none.
        let (s2, cell2) = session_with_one_code_cell();
        s2.apply_event(&KernelEvent::ExecuteInput {
            parent_msg_id: Some("msg1".into()),
            execution_count: 2,
            code: "x = 2".into(),
        });
        let (_, reply2) = s2
            .apply_event(&KernelEvent::ExecuteReply {
                parent_msg_id: Some("msg1".into()),
                status: "ok".into(),
                execution_count: 2,
            })
            .unwrap();
        let ended2 = reply2["ended"].as_str().expect("the reply that wrote the end carries no stamp").to_string();
        assert_eq!(execution(&s2, &cell2)["shell.execute_reply"], json!(ended2));
        let (_, idle3) = s2
            .apply_event(&KernelEvent::Status {
                parent_msg_id: Some("msg1".into()),
                execution_state: "idle".into(),
            })
            .unwrap();
        assert!(idle3.get("ended").is_none(), "idle after the reply re-stamped the end");
    }

    #[test]
    fn restore_over_an_existing_file_keeps_the_editors_copy() {
        // The editor's copy wins over a file at the same path: restore reads
        // nothing from it, and a save writes the editor's bytes.
        let path = std::env::temp_dir().join(format!(
            "jupynvim-restore-over-{}-{}.ipynb",
            std::process::id(),
            uuid::Uuid::new_v4()
        ));
        let on_disk = r#"{"cells":[{"cell_type":"code","id":"disk","metadata":{},"source":"from the disk","execution_count":null,"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#;
        std::fs::write(&path, on_disk).unwrap();
        let model = Notebook::from_json(
            r#"{"cells":[{"cell_type":"code","id":"editor","metadata":{},"source":"from the editor","execution_count":null,"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#,
        )
        .unwrap();
        let want = model.to_json_pretty().unwrap();
        let s = Session::restore("s3".into(), path.clone(), model);
        let snap = s.snapshot();
        assert_eq!(snap.cells.len(), 1);
        assert_eq!(snap.cells[0].id, "editor");
        assert_eq!(snap.cells[0].source, "from the editor");
        let after_restore = std::fs::read_to_string(&path).unwrap();
        s.save().unwrap();
        let saved = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        assert_eq!(after_restore, on_disk, "restore changed the file");
        assert_eq!(saved, want, "save did not write the editor's copy");
    }

    #[test]
    fn restore_reads_nothing_from_disk() {
        let path = std::env::temp_dir().join(format!(
            "jupynvim-restore-test-{}-{}.ipynb",
            std::process::id(),
            uuid::Uuid::new_v4()
        ));
        assert!(!path.exists(), "setup: the test path exists");
        let nb = Notebook::from_json(
            r#"{"cells":[{"cell_type":"code","id":"only","metadata":{},"source":"z = 9","execution_count":null,"outputs":[]}],"metadata":{"kernelspec":{"name":"python3"}},"nbformat":4,"nbformat_minor":5}"#,
        )
        .unwrap();
        let s = Session::restore("s2".into(), path.clone(), nb);
        let snap = s.snapshot();
        assert_eq!(snap.cells.len(), 1);
        assert_eq!(snap.cells[0].id, "only");
        assert_eq!(snap.cells[0].source, "z = 9");
        assert_eq!(snap.metadata, json!({"kernelspec":{"name":"python3"}}));
        assert!(!path.exists(), "restore wrote or created the file");
    }

    #[test]
    fn widget_comm_events_never_reach_a_cell() {
        // Comm traffic is routed to the widget store, so even with a parent
        // that maps to a cell it must not add outputs or send a cell event.
        let (s, cid) = session_with_one_code_cell();
        let comm = [
            KernelEvent::CommOpen {
                msg_id: "c".into(),
                parent_msg_id: Some("msg1".into()),
                comm_id: "w1".into(),
                target_name: "jupyter.widget".into(),
                data: json!({}),
                metadata: json!({}),
                buffers: Vec::new(),
            },
            KernelEvent::CommMsg {
                msg_id: "m".into(),
                parent_msg_id: Some("msg1".into()),
                comm_id: "w1".into(),
                data: json!({ "method": "update" }),
                buffers: Vec::new(),
            },
            KernelEvent::CommClose {
                parent_msg_id: Some("msg1".into()),
                comm_id: "w1".into(),
                data: json!({}),
            },
        ];
        for ev in &comm {
            assert!(s.apply_event(ev).is_none(), "comm event produced a cell event: {ev:?}");
        }
        assert!(outputs(&s, &cid).is_empty(), "comm event added an output");
    }

    fn comm_open_event(comm_id: &str, state: Value) -> KernelEvent {
        KernelEvent::CommOpen {
            msg_id: format!("open-{comm_id}"),
            parent_msg_id: None,
            comm_id: comm_id.into(),
            target_name: "jupyter.widget".into(),
            data: json!({ "state": state }),
            metadata: json!({}),
            buffers: Vec::new(),
        }
    }

    fn comm_msg_event(comm_id: &str, data: Value, buffers: Vec<Bytes>) -> KernelEvent {
        KernelEvent::CommMsg {
            msg_id: format!("msg-{comm_id}"),
            parent_msg_id: Some("k1".into()),
            comm_id: comm_id.into(),
            data,
            buffers,
        }
    }

    fn comm_close_event(comm_id: &str) -> KernelEvent {
        KernelEvent::CommClose {
            parent_msg_id: Some("k1".into()),
            comm_id: comm_id.into(),
            data: json!({}),
        }
    }

    fn stream_event(parent: &str, text: &str) -> KernelEvent {
        KernelEvent::Stream {
            msg_id: format!("stream-{parent}"),
            parent_msg_id: Some(parent.into()),
            name: "stdout".into(),
            text: text.into(),
        }
    }

    #[test]
    fn callback_output_routes_to_the_widget_cell() {
        // A widget callback's output lands in the cell that shows the widget:
        // the core maps the callback's msg_id to that cell (comm_cell). A
        // status of the same msg_id is not a cell event.
        let (s, cid) = session_with_one_code_cell();
        s.widgets.comm_cell.insert("m1".into(), cid.clone());
        let (cell, payload) = s
            .apply_event(&stream_event("m1", "clicked\n"))
            .expect("the callback's output has no cell");
        assert_eq!(cell, cid);
        assert_eq!(payload["kind"], json!("stream"));
        assert_eq!(outputs(&s, &cid)[0]["text"], json!("clicked\n"));
        let busy = KernelEvent::Status {
            parent_msg_id: Some("m1".into()),
            execution_state: "busy".into(),
        };
        assert!(s.apply_event(&busy).is_none(), "a callback's status reached the cell");
    }

    #[test]
    fn widget_pre_consumes_comm_and_captured_output() {
        // A comm open, message and close are consumed by the store, and each
        // reaches Lua: the update with its buffer, the close with the model
        // removed. An output for a parent no Output widget captures is not
        // consumed. An output for a captured parent is consumed, goes to that
        // widget, and never reaches the cell.
        let (s, cid) = session_with_one_code_cell();
        let gen = s.widgets.store.lock().gen();
        let open = comm_open_event(
            "out1",
            json!({ "_model_name": "OutputModel", "msg_id": "cap1", "outputs": [] }),
        );
        let pre = s.widget_pre(&open, gen);
        assert!(pre.consumed, "a comm_open was not consumed");
        assert!(s.widgets.store.lock().get("out1").is_some(), "the model was not stored");

        let other = s.widget_pre(&stream_event("uncaptured", "x"), gen);
        assert!(!other.consumed, "an output nobody captures was consumed");
        assert!(other.effects.is_empty());

        let captured = s.widget_pre(&stream_event("cap1", "inside\n"), gen);
        assert!(captured.consumed, "a captured output was not consumed");
        assert!(
            matches!(captured.effects.first(), Some(Effect::Notify { .. })),
            "the captured output was not sent to Lua: {:?}",
            captured.effects
        );
        assert!(outputs(&s, &cid).is_empty(), "a captured output reached the cell");

        // A kernel-side update with a binary buffer, then a close of the same
        // model: both consumed, both reach Lua, and the close removes the model.
        let update = comm_msg_event(
            "out1",
            json!({ "method": "update", "state": {}, "buffer_paths": [["value"]] }),
            vec![Bytes::from_static(b"\x01\x02")],
        );
        let pre = s.widget_pre(&update, gen);
        assert!(pre.consumed, "a kernel comm_msg was not consumed");
        assert!(
            pre.effects.iter().any(
                |e| matches!(e, Effect::Notify { event, .. } if event["kind"] == json!("update"))
            ),
            "the kernel update was not sent to Lua: {:?}",
            pre.effects
        );
        let pre = s.widget_pre(&comm_close_event("out1"), gen);
        assert!(pre.consumed, "a kernel comm_close was not consumed");
        assert!(
            pre.effects.iter().any(
                |e| matches!(e, Effect::Notify { event, .. } if event["kind"] == json!("close"))
            ),
            "the kernel close was not sent to Lua: {:?}",
            pre.effects
        );
        assert!(
            s.widgets.store.lock().get("out1").is_none(),
            "the closed model is still stored"
        );
    }

    #[test]
    fn widget_pre_drops_events_of_an_older_kernel() {
        // After a restart the old kernel's events may still be queued in its
        // channel. Events of the old generation are consumed and open nothing;
        // the current generation opens its models.
        let (s, _) = session_with_one_code_cell();
        let old_gen = s.widgets.store.lock().gen();
        let _ = s.widgets_reset();
        let new_gen = s.widgets.store.lock().gen();
        assert!(new_gen > old_gen, "a reset did not move the generation on");

        let late = s.widget_pre(&comm_open_event("old", json!({ "_model_name": "ButtonModel" })), old_gen);
        assert!(late.consumed, "a late event of the old kernel was not consumed");
        assert!(late.effects.is_empty(), "a late event of the old kernel reached Lua");
        assert!(s.widgets.store.lock().get("old").is_none(), "a dead kernel's model came back");

        let fresh = s.widget_pre(&comm_open_event("new", json!({ "_model_name": "ButtonModel" })), new_gen);
        assert!(fresh.consumed);
        assert!(s.widgets.store.lock().get("new").is_some(), "the current kernel's model is missing");
    }

    #[test]
    fn widget_pre_consumes_status_of_our_messages() {
        // The busy and idle of a message the core sent are consumed: they do
        // not become kernel events. The idle ends the message (it is no longer
        // ours). A status of someone else's parent is not consumed.
        let (s, _) = session_with_one_code_cell();
        let gen = s.widgets.store.lock().gen();
        s.widget_pre(&comm_open_event("b", json!({ "_model_name": "ButtonModel" })), gen);
        let (_, msg_id) = s
            .widgets
            .store
            .lock()
            .frontend_custom("b", json!({ "event": "click" }), Vec::new(), None)
            .expect("the button is live");
        assert!(s.widgets.store.lock().is_ours(&msg_id), "setup: the click is not ours");

        let busy = KernelEvent::Status {
            parent_msg_id: Some(msg_id.clone()),
            execution_state: "busy".into(),
        };
        assert!(s.widget_pre(&busy, gen).consumed, "busy of our message was not consumed");
        let idle = KernelEvent::Status {
            parent_msg_id: Some(msg_id.clone()),
            execution_state: "idle".into(),
        };
        assert!(s.widget_pre(&idle, gen).consumed, "idle of our message was not consumed");
        assert!(!s.widgets.store.lock().is_ours(&msg_id), "the idle did not end our message");

        let unrelated = KernelEvent::Status {
            parent_msg_id: Some("unrelated".into()),
            execution_state: "idle".into(),
        };
        assert!(!s.widget_pre(&unrelated, gen).consumed, "an unrelated idle was consumed");
    }

    /// A notebook JSON: one code cell showing the widget views `shown`, and
    /// `metadata.widgets` holding the models `saved` (a version 2 block).
    fn widget_notebook(shown: &[&str], saved: &[&str]) -> Value {
        let mut state = serde_json::Map::new();
        for id in saved {
            state.insert(
                id.to_string(),
                json!({
                    "model_name": "IntSliderModel",
                    "model_module": "@jupyter-widgets/controls",
                    "model_module_version": "2.0.0",
                    "state": {"_model_name": "IntSliderModel", "value": 3},
                }),
            );
        }
        let outputs: Vec<Value> = shown
            .iter()
            .map(|id| {
                json!({
                    "output_type": "display_data",
                    "data": {
                        "application/vnd.jupyter.widget-view+json":
                            {"version_major": 2, "version_minor": 0, "model_id": id},
                        "text/plain": "IntSlider(value=3)",
                    },
                    "metadata": {},
                })
            })
            .collect();
        json!({
            "cells": [{
                "cell_type": "code", "id": "c1", "metadata": {}, "source": "w",
                "execution_count": 1, "outputs": outputs,
            }],
            "metadata": {
                "kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"},
                "widgets": {"application/vnd.jupyter.widget-state+json":
                    {"version_major": 2, "version_minor": 0, "state": state}},
            },
            "nbformat": 4,
            "nbformat_minor": 5,
        })
    }

    /// A notebook file in the temp dir, written from JSON and removed on drop.
    struct TempNb(PathBuf);

    impl TempNb {
        fn new(nb: &Value) -> Self {
            let path = std::env::temp_dir().join(format!(
                "jupynvim-widgets-{}-{}.ipynb",
                std::process::id(),
                uuid::Uuid::new_v4()
            ));
            std::fs::write(&path, nb.to_string()).expect("write the test notebook");
            Self(path)
        }

        fn read(&self) -> Value {
            let raw = std::fs::read_to_string(&self.0).expect("read the saved notebook");
            serde_json::from_str(&raw).expect("the saved notebook is JSON")
        }
    }

    impl Drop for TempNb {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    #[test]
    fn callback_update_display_reaches_the_cells() {
        // dh.update(...) inside a widget callback: the update reaches the cell
        // that holds the display, which is the callback's cell (comm_cell).
        let (s, cid) = session_with_one_code_cell();
        s.apply_event(&display("F1", Some("d1")));
        s.widgets.comm_cell.insert("m1".into(), cid.clone());
        let update = KernelEvent::UpdateDisplayData {
            msg_id: "u".into(),
            parent_msg_id: Some("m1".into()),
            data: json!({ "text/plain": "updated" }),
            metadata: json!({}),
            transient: json!({ "display_id": "d1" }),
        };
        let (cell, payload) = s
            .apply_event(&update)
            .expect("the callback's display update has no cell");
        assert_eq!(cell, cid);
        assert_eq!(payload["kind"], json!("update_display_data"));
        assert_eq!(payload["cells"], json!([cid]));
        assert_eq!(outputs(&s, &cid)[0]["data"], json!({ "text/plain": "updated" }));
    }

    #[test]
    fn a_restart_keeps_the_models_a_cell_shows() {
        // The roots of a reset are the views of the cells: the saved model a cell
        // shows stays dead, and the one no cell shows is dropped with the restart.
        let file = TempNb::new(&widget_notebook(&["a"], &["a", "b"]));
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        let fx = s.widgets_reset();
        let pruned = match fx.first() {
            Some(crate::widgets::Effect::Notify { event, .. }) => event["pruned"].clone(),
            other => panic!("no reset event: {other:?}"),
        };
        assert_eq!(
            pruned,
            json!(["b"]),
            "only the model no cell shows is dropped"
        );
        let store = s.widgets.store.lock();
        assert!(store.get("a").is_some(), "the model the cell shows stays");
        assert!(store.get("b").is_none(), "the model nothing shows is gone");
    }

    #[test]
    fn a_restart_keeps_the_saved_link_between_shown_models_in_the_file() {
        // The notebook's saved state holds a jslink between the two sliders its cell
        // shows. A kernel start (every open runs one) and a save leave the link in the
        // file: the restart keeps it dead and the export writes it.
        let mut nb = widget_notebook(&["a", "b"], &["a", "b"]);
        nb["metadata"]["widgets"][STATE_MIME]["state"]["l"] = json!({
            "model_name": "LinkModel",
            "model_module": "@jupyter-widgets/controls",
            "model_module_version": "2.0.0",
            "state": {
                "_model_name": "LinkModel",
                "source": ["IPY_MODEL_a", "value"],
                "target": ["IPY_MODEL_b", "value"],
            },
        });
        let file = TempNb::new(&nb);
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        let _ = s.widgets_reset();
        s.save().expect("the notebook saves");
        let saved = file.read();
        let state = &saved["metadata"]["widgets"][STATE_MIME]["state"];
        assert!(
            state.get("l").is_some(),
            "the link between the shown sliders was dropped from the file"
        );
        assert_eq!(state["l"]["state"]["target"], json!(["IPY_MODEL_b", "value"]));
    }

    #[test]
    fn an_output_widget_wins_over_the_callback_cell() {
        // interact runs its callback inside `with out:` on the update's msg_id. The
        // core maps that msg_id to the cell that shows the widget (comm_cell), and
        // the Output widget captures the same msg_id. The capture wins: the print
        // goes to the Output widget, and the cell gets nothing.
        let (s, cid) = session_with_one_code_cell();
        let gen = s.widgets.store.lock().gen();
        s.widgets.comm_cell.insert("m1".into(), cid.clone());
        let open = comm_open_event(
            "out2",
            json!({ "_model_name": "OutputModel", "msg_id": "m1", "outputs": [] }),
        );
        assert!(
            s.widget_pre(&open, gen).consumed,
            "the Output model was not opened"
        );

        // The pump's order: the widget step first, then the cell path for an
        // event the step did not consume.
        let ev = stream_event("m1", "value 7\n");
        let pre = s.widget_pre(&ev, gen);
        if !pre.consumed {
            let _ = s.apply_event(&ev);
        }
        assert!(
            outputs(&s, &cid).is_empty(),
            "the callback's print reached the cell"
        );
        assert!(
            pre.consumed,
            "the callback's print was not captured by the Output widget"
        );
        let shown = s
            .widgets
            .store
            .lock()
            .get("out2")
            .expect("the Output model is stored")
            .state["outputs"]
            .clone();
        assert_eq!(
            shown,
            json!([{ "output_type": "stream", "name": "stdout", "text": "value 7\n" }]),
            "the Output widget holds the print"
        );
    }

    #[test]
    fn open_moves_saved_widgets_into_the_store() {
        // The saved block leaves the notebook: its models become dead models
        // of the store, and the snapshot lists them for the frontend.
        let file = TempNb::new(&widget_notebook(&["a"], &["a", "b"]));
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        assert!(
            s.notebook.read().metadata.get("widgets").is_none(),
            "metadata.widgets was kept in the notebook"
        );
        {
            let store = s.widgets.store.lock();
            assert_eq!(store.len(), 2, "the saved models did not reach the store");
            for id in ["a", "b"] {
                let m = store.get(id).expect("a saved model is missing from the store");
                assert!(!m.live, "a saved model is live before any kernel");
            }
        }
        let snap = serde_json::to_value(s.snapshot()).unwrap();
        let models = snap["widgets"].as_array().expect("the snapshot has no widgets");
        assert_eq!(models.len(), 2, "snapshot widgets: {models:?}");
        assert!(
            models.iter().all(|m| m["live"] == json!(false)),
            "a saved model is live in the snapshot"
        );
    }

    #[test]
    fn save_writes_reachable_widget_state() {
        // Only the models the cells show, and what they reach, are saved: b is
        // in the block, but no view shows it, so it is not written back.
        let file = TempNb::new(&widget_notebook(&["a"], &["a", "b"]));
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        s.save().unwrap();
        let saved = file.read();
        let block = &saved["metadata"]["widgets"]["application/vnd.jupyter.widget-state+json"];
        let state = block["state"].as_object().cloned().unwrap_or_default();
        let ids: Vec<String> = state.keys().cloned().collect();
        assert_eq!(ids, vec!["a".to_string()], "saved models: {ids:?}");
        assert_eq!(block["state"]["a"]["state"]["value"], json!(3));
    }

    #[test]
    fn save_keeps_a_foreign_widgets_block() {
        // A block this version cannot read (format 3) is flagged, and is
        // written back exactly as it was saved.
        let foreign = json!({"application/vnd.jupyter.widget-state+json": {
            "version_major": 3, "version_minor": 0, "state": {"x": {"future": true}},
        }});
        let mut nb = widget_notebook(&[], &[]);
        nb["metadata"]["widgets"] = foreign.clone();
        let file = TempNb::new(&nb);
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        assert!(s.widgets.store.lock().foreign_saved, "the unreadable block was not flagged");
        s.save().unwrap();
        assert_eq!(
            file.read()["metadata"]["widgets"],
            foreign,
            "the foreign block was not written back as it was"
        );
    }

    #[test]
    fn save_drops_widgets_when_no_view_is_left() {
        // Clearing the outputs leaves no view, so nothing is reachable and the
        // saved state goes with them.
        let file = TempNb::new(&widget_notebook(&["a"], &["a"]));
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        s.clear_outputs();
        s.save().unwrap();
        assert!(
            file.read()["metadata"].get("widgets").is_none(),
            "the saved state outlived its views"
        );
    }

    /// The Colab shape: the state entries sit straight under the state mime,
    /// with no version_major, so the block cannot be read.
    fn colab_shaped_block() -> Value {
        json!({"application/vnd.jupyter.widget-state+json": {
            "old": {"model_name": "IntSliderModel", "model_module": "@jupyter-widgets/controls",
                    "state": {"value": 1}},
        }})
    }

    /// A foreign block is replaced by the state a live view reaches; once the
    /// outputs are cleared nothing is reachable, so the save writes the
    /// foreign block back as it was loaded, never the state of the earlier save.
    fn foreign_block_replaced_then_cleared(foreign: Value) {
        let mut nb = widget_notebook(&[], &[]);
        nb["metadata"]["widgets"] = foreign.clone();
        let file = TempNb::new(&nb);
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        {
            let mut store = s.widgets.store.lock();
            let _ = store.comm_open(
                "k",
                "jupyter.widget",
                &json!({"state": {"_model_name": "IntSliderModel", "value": 1}}),
                &json!({}),
                &[],
            );
        }
        s.notebook.write().cells[0].outputs = vec![json!({
            "output_type": "display_data", "metadata": {},
            "data": {"application/vnd.jupyter.widget-view+json":
                {"version_major": 2, "version_minor": 0, "model_id": "k"}},
        })];
        s.save().unwrap();
        let first = file.read()["metadata"]["widgets"].clone();
        assert_eq!(
            first[STATE_MIME]["version_major"],
            json!(2),
            "setup: the reachable state did not replace the foreign block"
        );
        s.clear_outputs();
        s.save().unwrap();
        assert_eq!(
            file.read()["metadata"]["widgets"],
            foreign,
            "the save after the outputs were cleared did not write the foreign block back"
        );
    }

    #[test]
    fn foreign_v3_block_replaced_then_cleared_writes_the_original() {
        foreign_block_replaced_then_cleared(json!({"application/vnd.jupyter.widget-state+json": {
            "version_major": 3, "version_minor": 0, "state": {"x": {"future": true}},
        }}));
    }

    #[test]
    fn colab_block_replaced_then_cleared_writes_the_original() {
        foreign_block_replaced_then_cleared(colab_shaped_block());
    }

    #[test]
    fn save_does_not_keep_the_written_block_in_memory() {
        // The file gets the written block; the notebook keeps none, because the
        // store is the only copy of the widget state.
        let file = TempNb::new(&widget_notebook(&["a"], &["a"]));
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        s.save().unwrap();
        assert!(
            file.read()["metadata"].get("widgets").is_some(),
            "setup: nothing was written"
        );
        assert!(
            s.snapshot().metadata.get("widgets").is_none(),
            "the written block stayed in the notebook metadata"
        );
    }

    #[test]
    fn widgets_siblings_survive_open_and_save() {
        // Only the state entry belongs to the store: a key next to it stays in
        // the notebook, is written back with the state, and is written alone
        // when no view is left.
        let mut nb = widget_notebook(&["a"], &["a"]);
        nb["metadata"]["widgets"]["sibling"] = json!({"x": 1});
        let file = TempNb::new(&nb);
        let s = Session::open("s".into(), file.0.clone()).unwrap();
        assert_eq!(
            s.snapshot().metadata["widgets"],
            json!({"sibling": {"x": 1}}),
            "open took more than the state entry"
        );
        s.save().unwrap();
        let saved = file.read();
        assert_eq!(
            saved["metadata"]["widgets"]["sibling"],
            json!({"x": 1}),
            "the sibling was lost on save"
        );
        assert_eq!(
            saved["metadata"]["widgets"][STATE_MIME]["state"]["a"]["state"]["value"],
            json!(3),
            "the reachable state was not written"
        );
        s.clear_outputs();
        s.save().unwrap();
        assert_eq!(
            file.read()["metadata"]["widgets"],
            json!({"sibling": {"x": 1}}),
            "the state entry outlived its views, or the sibling went with it"
        );
    }

    /// The 1-minute load average, or None where the platform has none.
    fn load_one() -> Option<f64> {
        let mut avg = [0f64; 3];
        // SAFETY: getloadavg fills at most three doubles of a buffer of three.
        (unsafe { libc::getloadavg(avg.as_mut_ptr(), 3) } >= 1).then_some(avg[0])
    }

    /// Time of `n` stream events of 50 B into one cell; the cell's text is checked
    /// against the joined chunks.
    fn time_stream_events(n: usize) -> std::time::Duration {
        let (s, cid) = session_with_one_code_cell();
        let chunks: Vec<String> = (0..n).map(|i| format!("{:049}\n", i)).collect();
        let events: Vec<KernelEvent> = chunks.iter().map(|c| stream_event("msg1", c)).collect();
        let t = std::time::Instant::now();
        for ev in &events {
            assert!(s.apply_event(ev).is_some());
        }
        let took = t.elapsed();
        let outs = outputs(&s, &cid);
        assert_eq!(outs.len(), 1, "one stream output: {}", outs.len());
        assert_eq!(outs[0]["text"], json!(chunks.concat()), "the model text is the joined text");
        took
    }

    #[test]
    fn stream_append_is_linear() {
        // B7: 40,000 stream events of 50 B into one cell take at most 2.5 times
        // as long as 20,000. Appending as `old + new` copied the whole text per
        // event, so doubling the events took four times as long. The timing is
        // decided by the load rule: a miss counts only when the 1-minute load
        // average, before and after, was at most the CPU count; otherwise the
        // check retries (3 tries) and then passes as UNDECIDED, unless
        // JNV_COALESCE_DECIDE=1 makes that a failure.
        let cpus = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1) as f64;
        let decide = std::env::var("JNV_COALESCE_DECIDE").is_ok_and(|v| v == "1");
        let mut last = String::new();
        for _ in 0..3 {
            let before = load_one();
            // best of up to 3 of each size; a run far over the linear cost
            // (a quarter second for 20,000 events) ends the repeats
            let best = |n: usize| {
                let mut best = std::time::Duration::MAX;
                for _ in 0..3 {
                    let took = time_stream_events(n);
                    best = best.min(took);
                    if took > std::time::Duration::from_millis(250) {
                        break;
                    }
                }
                best
            };
            let t20 = best(20_000);
            let t40 = best(40_000);
            let after = load_one();
            let ratio = t40.as_secs_f64() / t20.as_secs_f64().max(1e-9);
            last = format!("{t40:?} for 40,000 events, {t20:?} for 20,000: {ratio:.2}x (load {before:?} then {after:?} on {cpus} CPUs)");
            eprintln!("B7 stream append: {last}");
            if ratio <= 2.5 {
                return;
            }
            if matches!((before, after), (Some(b), Some(a)) if b <= cpus && a <= cpus) {
                panic!("stream append is not linear: {last}");
            }
        }
        assert!(!decide, "UNDECIDED, and JNV_COALESCE_DECIDE=1: {last}");
        eprintln!("UNDECIDED (load too high to decide): {last}");
    }

    fn stream_named(name: &str, text: &str) -> KernelEvent {
        KernelEvent::Stream {
            msg_id: "o".into(),
            parent_msg_id: Some("msg1".into()),
            name: name.into(),
            text: text.into(),
        }
    }

    #[test]
    fn stream_text_joins_a_saved_list_of_lines() {
        // A saved notebook keeps a stream's text as a list of lines. A widget
        // callback that prints into such a cell appends to that output: the
        // lines stay, joined once, and the text is a string from then on.
        let (s, cid) = session_with_one_code_cell();
        s.notebook.write().cells[0].outputs = vec![json!({
            "output_type": "stream", "name": "stdout", "text": ["a\n", "b\n"],
        })];
        let (_, payload) = s.apply_event(&stream_named("stdout", "c\n")).unwrap();
        assert_eq!(payload["text"], json!("c\n"), "the payload carries the chunk only");
        s.apply_event(&stream_named("stdout", "d\n"));
        let outs = outputs(&s, &cid);
        assert_eq!(outs.len(), 1, "{outs:?}");
        assert_eq!(outs[0]["text"], json!("a\nb\nc\nd\n"));
        // an output with no text at all takes the chunk
        s.notebook.write().cells[0].outputs = vec![json!({ "output_type": "stream", "name": "stdout" })];
        s.apply_event(&stream_named("stdout", "x"));
        assert_eq!(outputs(&s, &cid)[0]["text"], json!("x"));
    }

    #[test]
    fn stream_text_coalesces_only_the_same_name_after_a_stream() {
        let (s, cid) = session_with_one_code_cell();
        for (name, text) in [
            ("stdout", "a"), ("stdout", "b"), ("stderr", "E1"), ("stderr", "E2"), ("stdout", "c"),
        ] {
            s.apply_event(&stream_named(name, text));
        }
        s.apply_event(&display("IMG", None));
        s.apply_event(&stream_named("stdout", "d"));
        s.apply_event(&stream_named("stdout", "e"));
        let outs = outputs(&s, &cid);
        let kinds: Vec<(String, String)> = outs
            .iter()
            .map(|o| {
                let name = o.get("name").and_then(|v| v.as_str()).unwrap_or("-").to_string();
                let text = o.get("text").and_then(|v| v.as_str()).unwrap_or("-").to_string();
                (name, text)
            })
            .collect();
        assert_eq!(
            kinds,
            [("stdout", "ab"), ("stderr", "E1E2"), ("stdout", "c"), ("-", "-"), ("stdout", "de")]
                .map(|(a, b)| (a.to_string(), b.to_string())),
            "{outs:?}"
        );
        // after clear_output(wait=True) the next stream starts the output
        // afresh, even though the last output is a stdout stream
        s.apply_event(&KernelEvent::ClearOutput { parent_msg_id: Some("msg1".into()), wait: true });
        let (_, payload) = s.apply_event(&stream_named("stdout", "z")).unwrap();
        assert_eq!(payload["clear_first"], json!(true));
        let outs = outputs(&s, &cid);
        assert_eq!(outs.len(), 1, "{outs:?}");
        assert_eq!(outs[0]["text"], json!("z"));
    }

    // ---- kernel-only sessions and script runs (exec_event) ----

    /// A fresh run routed from "r1" to the frontend's "e1" on a session with a
    /// cell run of its own ("msg1").
    fn session_with_a_run() -> (Session, String) {
        let (s, cell_id) = session_with_one_code_cell();
        s.msg_to_exec.insert(
            "r1".into(),
            ExecRoute { exec_id: "e1".into(), count: None, reply: None, idle: false },
        );
        (s, cell_id)
    }

    fn route_of(s: &Session, parent: &str) -> Option<ExecRoute> {
        s.msg_to_exec.get(parent).map(|r| r.clone())
    }

    fn run_stream(text: &str) -> KernelEvent {
        stream_event("r1", text)
    }

    fn run_status(state: &str) -> KernelEvent {
        KernelEvent::Status { parent_msg_id: Some("r1".into()), execution_state: state.into() }
    }

    fn run_reply(status: &str, count: u64) -> KernelEvent {
        KernelEvent::ExecuteReply {
            parent_msg_id: Some("r1".into()),
            status: status.into(),
            execution_count: count,
        }
    }

    fn run_input(count: u64) -> KernelEvent {
        KernelEvent::ExecuteInput { parent_msg_id: Some("r1".into()), execution_count: count, code: "x".into() }
    }

    #[test]
    fn dir_is_the_notebooks_directory_or_the_kernel_sessions_own() {
        let nb = Session::open("n".into(), PathBuf::from("/proj/sub/a.ipynb")).unwrap();
        assert_eq!(nb.dir(), Some(Path::new("/proj/sub")), "a notebook runs next to its file");
        assert!(!nb.kernel_only);
        let k = Session::kernel_only("k".into(), PathBuf::from("/proj/sub"));
        assert_eq!(k.dir(), Some(Path::new("/proj/sub")), "a kernel session runs in its directory");
        assert!(k.kernel_only);
        assert_eq!(k.path, Path::new("/proj/sub"));
        assert_eq!(k.kernel_state.lock().as_str(), "none", "no kernel is in yet");
        assert_eq!(nb.kernel_state.lock().as_str(), "none");
    }

    #[test]
    fn a_kernel_session_holds_no_notebook_metadata() {
        // so the language of a start request, not a notebook's python, picks the kernel
        let k = Session::kernel_only("k".into(), PathBuf::from("/proj"));
        let nb = k.notebook.read();
        assert_eq!(nb.kernel_language(), None);
        assert_eq!(nb.kernel_name(), None);
    }

    #[test]
    fn a_kernel_session_has_no_notebook_file_to_save() {
        let dir = std::env::temp_dir().join(format!("jupynvim-kernel-session-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&dir).unwrap();
        let k = Session::kernel_only("k".into(), dir.clone());
        let err = k.save().expect_err("save of a kernel session must refuse").to_string();
        assert_eq!(err, "a kernel session has no notebook file");
        let target = dir.join("x.ipynb");
        let err = k.save_to(&target).expect_err("save_to of a kernel session must refuse").to_string();
        assert_eq!(err, "a kernel session has no notebook file");
        assert!(!target.exists(), "save_to wrote a file");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0, "something was written into the directory");
        assert!(dir.is_dir(), "the directory itself was replaced by a file");
        std::fs::remove_dir(&dir).unwrap();
    }

    #[test]
    fn retire_kernel_ends_the_script_runs() {
        let (s, _) = session_with_a_run();
        s.msg_to_exec.insert(
            "r2".into(),
            ExecRoute { exec_id: "e2".into(), count: None, reply: None, idle: false },
        );
        let before = *s.kernel_gen.lock();
        let gen = s.retire_kernel();
        assert_eq!(gen, before + 1);
        assert!(s.msg_to_exec.is_empty(), "a run of the retired kernel is still routed");
        assert!(s.exec_event(&run_stream("late\n")).is_none(), "a late event of a retired kernel found its run");
        assert!(s.msg_to_cell.contains_key("msg1"), "a cell's route is not the runs' to clear");
    }

    /// F1: what each kind of kernel event does on a run's route: the payloads
    /// the frontend is told and what the route keeps.
    #[test]
    fn exec_event_tells_each_kind_of_event_of_a_run() {
        let route = |count: Option<u64>, reply: Option<&str>, idle: bool| {
            Some(ExecRoute { exec_id: "e1".into(), count, reply: reply.map(String::from), idle })
        };
        let mime = json!({ "text/plain": "<Fig>", "image/png": "AAAA" });
        let transient = json!({ "display_id": "d1" });
        let cases: Vec<(&str, KernelEvent, Vec<Value>, Option<ExecRoute>)> = vec![
            ("stream", run_stream("hi\n"),
             vec![json!({"kind": "stream", "name": "stdout", "text": "hi\n"})],
             route(None, None, false)),
            ("display_data", KernelEvent::DisplayData {
                msg_id: "d".into(), parent_msg_id: Some("r1".into()),
                data: mime.clone(), metadata: json!({"a": 1}), transient: transient.clone(),
            }, vec![json!({"kind": "display_data", "data": mime, "metadata": {"a": 1}, "transient": transient})],
             route(None, None, false)),
            ("display_data without a handle", KernelEvent::DisplayData {
                msg_id: "d".into(), parent_msg_id: Some("r1".into()),
                data: json!({"text/plain": "x"}), metadata: json!({}), transient: json!({}),
            }, vec![json!({"kind": "display_data", "data": {"text/plain": "x"}, "metadata": {}, "transient": {}})],
             route(None, None, false)),
            ("execute_result", KernelEvent::ExecuteResult {
                msg_id: "x".into(), parent_msg_id: Some("r1".into()), execution_count: 7,
                data: json!({"text/plain": "2"}), metadata: json!({}),
            }, vec![json!({"kind": "execute_result", "execution_count": 7,
                           "data": {"text/plain": "2"}, "metadata": {}})],
             route(Some(7), None, false)),
            ("error", KernelEvent::Error {
                msg_id: "x".into(), parent_msg_id: Some("r1".into()), ename: "ZeroDivisionError".into(),
                evalue: "division by zero".into(), traceback: vec!["tb1".into(), "tb2".into()],
            }, vec![json!({"kind": "error", "ename": "ZeroDivisionError", "evalue": "division by zero",
                           "traceback": ["tb1", "tb2"]})],
             route(None, None, false)),
            ("clear_output wait true", KernelEvent::ClearOutput { parent_msg_id: Some("r1".into()), wait: true },
             vec![json!({"kind": "clear_output", "wait": true})], route(None, None, false)),
            ("clear_output wait false", KernelEvent::ClearOutput { parent_msg_id: Some("r1".into()), wait: false },
             vec![json!({"kind": "clear_output", "wait": false})], route(None, None, false)),
            ("update_display_data", KernelEvent::UpdateDisplayData {
                msg_id: "u".into(), parent_msg_id: Some("r1".into()),
                data: json!({"text/plain": "new"}), metadata: json!({"m": 2}), transient: json!({"display_id": "d1"}),
            }, vec![json!({"kind": "update_display_data", "display_id": "d1",
                           "data": {"text/plain": "new"}, "metadata": {"m": 2}})],
             route(None, None, false)),
            ("update_display_data without an id", KernelEvent::UpdateDisplayData {
                msg_id: "u".into(), parent_msg_id: Some("r1".into()),
                data: json!({}), metadata: json!({}), transient: json!({}),
            }, vec![], route(None, None, false)),
            ("execute_input", run_input(3), vec![], route(Some(3), None, false)),
            ("status busy", run_status("busy"), vec![], route(None, None, false)),
            ("status starting", run_status("starting"), vec![], route(None, None, false)),
            ("status idle", run_status("idle"), vec![], route(None, None, true)),
            ("reply ok", run_reply("ok", 3), vec![], route(Some(3), Some("ok"), false)),
            ("reply error", run_reply("error", 3), vec![], route(Some(3), Some("error"), false)),
            ("reply ok without a count", run_reply("ok", 0), vec![], route(None, Some("ok"), false)),
            ("kernel_info", KernelEvent::KernelInfo { parent_msg_id: Some("r1".into()), info: json!({}) },
             vec![], route(None, None, false)),
        ];
        for (name, ev, want, after) in cases {
            let (s, _) = session_with_a_run();
            let got = s.exec_event(&ev).unwrap_or_else(|| panic!("{name}: the run did not take its event"));
            assert_eq!(got.0, "e1", "{name}: wrong run");
            assert_eq!(got.1, want, "{name}: wrong payloads");
            assert_eq!(route_of(&s, "r1"), after, "{name}: wrong route afterwards");
        }
    }

    /// F1: the replies that end a run by themselves, and the comm and
    /// unrouted events a run never takes.
    #[test]
    fn exec_event_ends_a_run_at_an_aborted_reply_and_ignores_what_is_not_its_own() {
        for status in ["aborted", "abort"] {
            let (s, _) = session_with_a_run();
            let (id, out) = s.exec_event(&run_reply(status, 0)).expect("the run takes its reply");
            assert_eq!(id, "e1");
            assert_eq!(
                out,
                vec![json!({"kind": "done", "status": "aborted", "execution_count": null})],
                "{status}: an aborted run is done at its reply, with no idle and no count"
            );
            assert!(route_of(&s, "r1").is_none(), "{status}: the route outlived the run");
        }
        // an aborted reply after the idle, and after an input
        let (s, _) = session_with_a_run();
        s.exec_event(&run_status("idle")).unwrap();
        let (_, out) = s.exec_event(&run_reply("aborted", 0)).unwrap();
        assert_eq!(out, vec![json!({"kind": "done", "status": "aborted", "execution_count": null})]);

        let (s, _) = session_with_a_run();
        let comm = [
            KernelEvent::CommOpen {
                msg_id: "c".into(), parent_msg_id: Some("r1".into()), comm_id: "w".into(),
                target_name: "jupyter.widget".into(), data: json!({}), metadata: json!({}), buffers: vec![],
            },
            KernelEvent::CommMsg {
                msg_id: "c".into(), parent_msg_id: Some("r1".into()), comm_id: "w".into(),
                data: json!({}), buffers: vec![],
            },
            KernelEvent::CommClose { parent_msg_id: Some("r1".into()), comm_id: "w".into(), data: json!({}) },
        ];
        for ev in &comm {
            assert!(s.exec_event(ev).is_none(), "a comm event belongs to the widget store, not a run");
        }
        assert_eq!(route_of(&s, "r1").unwrap().reply, None, "a comm event changed the run");
        // an event of another parent, and one with no parent at all
        assert!(s.exec_event(&stream_event("unrouted", "x")).is_none());
        let orphan = KernelEvent::Stream { msg_id: "o".into(), parent_msg_id: None, name: "stdout".into(), text: "x".into() };
        assert!(s.exec_event(&orphan).is_none());
        let status = KernelEvent::Status { parent_msg_id: None, execution_state: "idle".into() };
        assert!(s.exec_event(&status).is_none());
        assert_eq!(route_of(&s, "r1"), Some(ExecRoute { exec_id: "e1".into(), count: None, reply: None, idle: false }));
    }

    /// F1: the Jupyter completion rule, in both orders of the two messages
    /// that end a request, and where the count comes from.
    #[test]
    fn a_run_is_done_when_both_its_reply_and_its_idle_came() {
        let done = |status: &str, count: Value| json!({"kind": "done", "status": status, "execution_count": count});
        // reply, then idle: done at the idle
        let (s, _) = session_with_a_run();
        s.exec_event(&run_status("busy")).unwrap();
        s.exec_event(&run_input(4)).unwrap();
        s.exec_event(&run_stream("a\n")).unwrap();
        let (_, out) = s.exec_event(&run_reply("ok", 4)).unwrap();
        assert!(out.is_empty(), "done before the idle came: {out:?}");
        assert!(route_of(&s, "r1").is_some());
        let (id, out) = s.exec_event(&run_status("idle")).unwrap();
        assert_eq!((id.as_str(), out), ("e1", vec![done("ok", json!(4))]), "reply then idle");
        assert!(route_of(&s, "r1").is_none(), "the route outlived the run");
        assert!(s.exec_event(&run_stream("late\n")).is_none(), "an event after done found the run");
        assert!(s.exec_event(&run_status("idle")).is_none(), "a second idle found the run");

        // idle, then reply: done at the reply
        let (s, _) = session_with_a_run();
        s.exec_event(&run_input(5)).unwrap();
        let (_, out) = s.exec_event(&run_status("idle")).unwrap();
        assert!(out.is_empty(), "done before the reply came: {out:?}");
        let (_, out) = s.exec_event(&run_reply("ok", 5)).unwrap();
        assert_eq!(out, vec![done("ok", json!(5))], "idle then reply");
        assert!(route_of(&s, "r1").is_none());

        // the count: from the reply alone (no input), from the result alone,
        // from the input when the reply has none, and none at all
        let (s, _) = session_with_a_run();
        s.exec_event(&run_status("idle")).unwrap();
        let (_, out) = s.exec_event(&run_reply("ok", 9)).unwrap();
        assert_eq!(out, vec![done("ok", json!(9))], "count from the reply");

        let (s, _) = session_with_a_run();
        s.exec_event(&KernelEvent::ExecuteResult {
            msg_id: "x".into(), parent_msg_id: Some("r1".into()), execution_count: 12,
            data: json!({}), metadata: json!({}),
        }).unwrap();
        s.exec_event(&run_status("idle")).unwrap();
        let (_, out) = s.exec_event(&run_reply("ok", 0)).unwrap();
        assert_eq!(out, vec![done("ok", json!(12))], "count from the result");

        let (s, _) = session_with_a_run();
        s.exec_event(&run_input(6)).unwrap();
        s.exec_event(&run_status("idle")).unwrap();
        let (_, out) = s.exec_event(&run_reply("error", 0)).unwrap();
        assert_eq!(out, vec![done("error", json!(6))], "an error reply keeps the input's count");

        let (s, _) = session_with_a_run();
        s.exec_event(&run_status("idle")).unwrap();
        let (_, out) = s.exec_event(&run_reply("ok", 0)).unwrap();
        assert_eq!(out, vec![done("ok", Value::Null)], "a silent run has no count");

        // a run whose last output comes with the idle's batch: the output is
        // told before done, since done is always last
        let (s, _) = session_with_a_run();
        s.exec_event(&run_reply("ok", 2)).unwrap();
        s.exec_event(&run_stream("last\n")).unwrap();
        let (_, out) = s.exec_event(&run_status("idle")).unwrap();
        assert_eq!(out, vec![done("ok", json!(2))]);
    }

    #[test]
    fn the_runs_are_independent_and_never_touch_the_notebook() {
        let (s, cell_id) = session_with_a_run();
        s.msg_to_exec.insert(
            "r2".into(),
            ExecRoute { exec_id: "e2".into(), count: None, reply: None, idle: false },
        );
        let before = serde_json::to_value(s.snapshot()).unwrap();
        let events = [
            run_input(1), run_stream("a\n"), run_status("busy"),
            KernelEvent::DisplayData {
                msg_id: "d".into(), parent_msg_id: Some("r1".into()), data: json!({"image/png": "AAAA"}),
                metadata: json!({}), transient: json!({"display_id": "d1"}),
            },
            KernelEvent::UpdateDisplayData {
                msg_id: "u".into(), parent_msg_id: Some("r1".into()), data: json!({"image/png": "BBBB"}),
                metadata: json!({}), transient: json!({"display_id": "d1"}),
            },
            KernelEvent::ClearOutput { parent_msg_id: Some("r1".into()), wait: false },
            KernelEvent::ClearOutput { parent_msg_id: Some("r1".into()), wait: true },
            run_reply("ok", 1), run_status("idle"),
        ];
        for ev in &events {
            assert!(s.exec_event(ev).is_some(), "a routed event was not taken: {ev:?}");
            assert!(s.apply_event(ev).is_none(), "a run's event reached the notebook path: {ev:?}");
        }
        assert_eq!(serde_json::to_value(s.snapshot()).unwrap(), before, "a run changed the notebook");
        assert!(s.clear_pending.is_empty(), "a run's clear_output(wait) set a cell's pending clear");
        assert_eq!(route_of(&s, "r2").unwrap().exec_id, "e2", "another run's route changed");
        assert!(route_of(&s, "r1").is_none());
        let _ = cell_id;
    }

    #[test]
    fn a_cells_request_is_the_notebooks_and_not_a_runs() {
        let (s, cell_id) = session_with_a_run();
        let ev = stream_event("msg1", "cell out\n");
        assert!(s.exec_event(&ev).is_none(), "a cell's output was taken by the run path");
        let (id, payload) = s.apply_event(&ev).expect("the cell takes its own output");
        assert_eq!(id, cell_id);
        assert_eq!(payload["kind"], "stream");
        assert_eq!(outputs(&s, &cell_id)[0]["text"], "cell out\n");
        assert_eq!(route_of(&s, "r1"), Some(ExecRoute { exec_id: "e1".into(), count: None, reply: None, idle: false }));
    }
}
