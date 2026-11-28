// msgpack-rpc over stdio.
// Frame layout (Neovim style):
//   Request:      [0, msgid, method, params]
//   Response:     [1, msgid, error|nil, result|nil]
//   Notification: [2, method, params]

use anyhow::{anyhow, Result};
use bytes::Bytes;
use dashmap::DashMap;
use futures::FutureExt;
use rmpv::Value as Mp;
use serde_json::{json, Value as Json};
use std::panic::AssertUnwindSafe;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::AsyncWriteExt;
use tokio::sync::{Mutex, Notify};

use crate::kitty::KittyMode;
use crate::notebook::lazy::{is_stand_in, raster_to_mp, RASTER_MIMES};
use crate::session::Session;
use tokio::signal::unix::SignalKind;

/// Why `run_stdio` returned. A handled termination signal ends the process
/// with the shell's convention, 128 + signo, so the frontend can name the
/// signal; every other end (stdin closed, shutdown, a dead writer) is clean.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExitReason {
    Clean,
    Signal(i32),
}

impl ExitReason {
    pub fn exit_code(self) -> i32 {
        match self {
            ExitReason::Clean => 0,
            ExitReason::Signal(n) => 128 + n,
        }
    }
}

/// Reads `<u32 BE length><payload>` frames from `input` until it ends, sending
/// each decoded message to `out`. Returns at end of input, on a read error, or
/// once the receiver is gone. Runs on the stdin reader thread.
fn read_frames(mut input: impl std::io::Read, out: tokio::sync::mpsc::UnboundedSender<Mp>) {
    let mut buf = vec![0u8; 64 * 1024];
    let mut frames = FrameReader::new();
    loop {
        let n = match input.read(&mut buf) {
            Ok(0) => {
                tracing::info!("stdin EOF");
                return;
            }
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => {
                tracing::error!("stdin read: {e}");
                return;
            }
        };
        frames.push(&buf[..n]);
        while let Some(payload) = frames.next() {
            match rmpv::decode::read_value(&mut std::io::Cursor::new(&payload[..])) {
                Ok(val) => {
                    if out.send(val).is_err() {
                        return;
                    }
                }
                Err(e) => tracing::warn!("decode rpc payload: {e}"),
            }
        }
    }
}

/// The version of this protocol: the methods, their params and results, and
/// the notifications and their kinds that `docs/PROTOCOL.md` lists. One more
/// in the first release whose methods or notifications differ from the
/// previous release's; a frontend asks with `hello`.
pub const PROTOCOL_VERSION: u32 = 1;

/// The methods the reader handles itself, in arrival order, before it decodes
/// the next message (see `try_widget_request`).
const READER_METHODS: &[&str] = &["widget_update", "widget_custom"];

pub struct Server {
    sessions: DashMap<String, Arc<Session>>,
    out_tx: Mutex<Option<tokio::sync::mpsc::UnboundedSender<Mp>>>,
    /// The same output channel, for the reader's synchronous widget path
    /// (send_now, notify_now). Set once by run_stdio; empty in unit tests.
    out: std::sync::OnceLock<tokio::sync::mpsc::UnboundedSender<Mp>>,
    shutdown: Arc<Notify>,
    /// How kitty escape bytes reach the user's terminal. None until the
    /// frontend has called kitty_attach (local TTY or remote-bytes-via-RPC).
    kitty: Mutex<Option<KittyMode>>,
    /// Active proc_spawn'd PTY processes, keyed by our virtual pid.
    procs: DashMap<u32, Arc<ProcessEntry>>,
    next_proc_id: std::sync::atomic::AtomicU32,
    /// Active fs_watch watchers, keyed by virtual watcher_id.
    watchers: DashMap<u32, notify::RecommendedWatcher>,
    next_watcher_id: std::sync::atomic::AtomicU32,
    /// Active relayed LSP servers, keyed by virtual lsp_id.
    lsps: DashMap<u32, Arc<LspEntry>>,
    next_lsp_id: std::sync::atomic::AtomicU32,
    /// Bumped per search request; in-flight walks quit when superseded
    /// (live grep types faster than a big NFS walk finishes).
    search_epoch: Arc<std::sync::atomic::AtomicU64>,
    /// At most ONE filesystem walk at a time. Overlapping walks (rapid live
    /// grep keystrokes) saturate the NFS client's request slots and make
    /// everything crawl; the epoch pre-cancels the old walk, this makes the
    /// new one wait for the old one's threads to actually drain.
    search_lock: Arc<tokio::sync::Semaphore>,
}

/// One relayed language server: its child + a writer to its stdin. The reader
/// thread parses LSP Content-Length framing and forwards each JSON message to
/// the frontend as an `lsp_message` notification. The frontend (Lua) speaks
/// plain JSON-RPC tables; the backend owns the framing.
struct LspEntry {
    child: parking_lot::Mutex<tokio::process::Child>,
    stdin: tokio::sync::Mutex<tokio::process::ChildStdin>,
}

/// One PTY-backed remote process. PTY master stays open here; the slave
/// is consumed by the spawned child. A blocking reader task pumps stdout
/// from the master into proc_event notifications.
struct ProcessEntry {
    pty: parking_lot::Mutex<Box<dyn portable_pty::MasterPty + Send>>,
    writer: parking_lot::Mutex<Box<dyn std::io::Write + Send>>,
    child: parking_lot::Mutex<Option<Box<dyn portable_pty::Child + Send + Sync>>>,
}

/// Reassembles the `<u32 BE length><payload>` frames of the stdin pipe from
/// reads of any size: `push` takes a read, `next` gives the next whole frame's
/// payload, or None until more bytes have been pushed.
///
/// Consumed bytes stay in `buf` until they are more than half of it, then one
/// `copy_within` drops them all. What that moves is less than what was consumed
/// since the last drop, so a byte is moved at most once however the reads are
/// cut (draining after each frame moved the rest of the read once per frame).
pub(crate) struct FrameReader {
    buf: Vec<u8>,
    /// Where the next frame's header starts in `buf`.
    start: usize,
    /// Bytes moved inside `buf` to drop what was consumed.
    moved: usize,
}

impl FrameReader {
    pub(crate) fn new() -> Self {
        Self { buf: Vec::with_capacity(64 * 1024), start: 0, moved: 0 }
    }

    pub(crate) fn push(&mut self, chunk: &[u8]) {
        self.buf.extend_from_slice(chunk);
    }

    #[allow(clippy::should_implement_trait)]
    pub(crate) fn next(&mut self) -> Option<Vec<u8>> {
        let rest = &self.buf[self.start..];
        if rest.len() < 4 {
            return None;
        }
        let len = u32::from_be_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
        let end = 4usize.checked_add(len)?;
        if rest.len() < end {
            return None;
        }
        let payload = rest[4..end].to_vec();
        self.start += end;
        if self.start > self.buf.len() / 2 {
            let kept = self.buf.len() - self.start;
            self.buf.copy_within(self.start.., 0);
            self.buf.truncate(kept);
            self.start = 0;
            self.moved += kept;
        }
        Some(payload)
    }

    #[cfg(test)]
    pub(crate) fn moved(&self) -> usize {
        self.moved
    }

    /// Bytes held, consumed ones included.
    #[cfg(test)]
    pub(crate) fn held(&self) -> usize {
        self.buf.len()
    }
}

mod exec;
mod fs;
mod graphics;
mod lsp;
mod notebook;
mod proc;
#[cfg(test)]
mod protocol_doc;
mod search;
mod widget;

impl Server {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            sessions: DashMap::new(),
            out_tx: Mutex::new(None),
            out: std::sync::OnceLock::new(),
            shutdown: Arc::new(Notify::new()),
            kitty: Mutex::new(None),
            procs: DashMap::new(),
            next_proc_id: std::sync::atomic::AtomicU32::new(1),
            watchers: DashMap::new(),
            next_watcher_id: std::sync::atomic::AtomicU32::new(1),
            lsps: DashMap::new(),
            next_lsp_id: std::sync::atomic::AtomicU32::new(1),
            search_epoch: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            search_lock: Arc::new(tokio::sync::Semaphore::new(1)),
        })
    }

    pub async fn run_stdio(self: Arc<Self>) -> Result<ExitReason> {
        // Signal handlers go in before anything else is spawned. backend_info,
        // the first frame, tells the frontend the backend is up, so a signal
        // sent after it must reach a handler. Closing a terminal sends SIGHUP;
        // `kill` sends SIGTERM. Without these handlers the default action kills
        // core instantly, no destructors run, and the kernel is orphaned (it
        // lingers as a PPID-1 ipykernel proc).
        let mut sigterm = tokio::signal::unix::signal(SignalKind::terminate())?;
        let mut sighup = tokio::signal::unix::signal(SignalKind::hangup())?;

        // Remove what earlier backends that did not exit cleanly left in the
        // runtime dirs, off the RPC path (never awaited).
        crate::kernel::connfile::spawn_sweep_at_start();

        let (out_tx, mut out_rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
        *self.out_tx.lock().await = Some(out_tx.clone());
        let _ = self.out.set(out_tx);

        // Writer task: owns stdout. Frame each message as <u32 BE length><payload>.
        let writer = tokio::spawn(async move {
            let mut out = tokio::io::stdout();
            while let Some(msg) = out_rx.recv().await {
                let mut buf = Vec::with_capacity(256);
                if let Err(e) = rmpv::encode::write_value(&mut buf, &msg) {
                    tracing::error!("encode rpc: {e}");
                    continue;
                }
                let len = buf.len() as u32;
                let header = len.to_be_bytes();
                if let Err(e) = out.write_all(&header).await {
                    tracing::error!("stdout write hdr: {e}");
                    break;
                }
                if let Err(e) = out.write_all(&buf).await {
                    tracing::error!("stdout write: {e}");
                    break;
                }
                if let Err(e) = out.flush().await {
                    tracing::error!("stdout flush: {e}");
                    break;
                }
            }
        });

        // First frame: who this process is and where its log is, so the
        // frontend can name both before anything else. Queued before the reader
        // starts, so no response can overtake it on the wire.
        self.notify(
            "backend_info",
            json!({
                "pid": std::process::id(),
                "version": env!("CARGO_PKG_VERSION"),
                "log": crate::log_file().map(|p| p.to_string_lossy().into_owned()),
            }),
        )
        .await;

        // Reader: a plain thread decodes stdin into messages, and this task
        // dispatches them. The read is not a task on the runtime: a read blocked
        // on stdin would hold up the runtime's teardown for as long as the
        // frontend keeps its end of the pipe open. The reader task ends when the
        // thread does (stdin EOF or a read error).
        let (frames_tx, mut frames_rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
        std::thread::Builder::new()
            .name("stdin-reader".into())
            .spawn(move || read_frames(std::io::stdin().lock(), frames_tx))
            .map_err(|e| anyhow!("start the stdin reader: {e}"))?;
        let server = self.clone();
        let reader = tokio::spawn(async move {
            while let Some(val) = frames_rx.recv().await {
                server.take_frame(val);
            }
        });

        // Wake on any of: explicit shutdown, the frontend disconnecting (stdin
        // EOF ends the reader), the writer dying, or a termination signal.
        let reason = tokio::select! {
            _ = self.shutdown.notified() => {
                tracing::info!("shutdown requested");
                ExitReason::Clean
            }
            _ = reader => {
                tracing::info!("frontend disconnected (stdin closed)");
                ExitReason::Clean
            }
            _ = writer => {
                tracing::info!("writer task ended");
                ExitReason::Clean
            }
            _ = sigterm.recv() => {
                tracing::info!("received SIGTERM");
                ExitReason::Signal(SignalKind::terminate().as_raw_value())
            }
            _ = sighup.recv() => {
                tracing::info!("received SIGHUP");
                ExitReason::Signal(SignalKind::hangup().as_raw_value())
            }
        };

        // Stop the kernels and language servers now, awaited, while the runtime
        // is alive. What is still starting is dropped by the teardown in main,
        // which kills it through kill_on_drop.
        self.shutdown_kernels().await;
        self.shutdown_lsps();
        // Then this backend's runtime dir (its kernels' dirs are in it).
        crate::kernel::connfile::shutdown();
        Ok(reason)
    }

    /// Kill the kernels of every open session, so none outlives core. A kernel
    /// whose session is closed while it starts is stopped by start_kernel.
    async fn shutdown_kernels(&self) {
        // Snapshot the session handles first so we don't hold DashMap shard
        // guards across .await.
        let sessions: Vec<Arc<Session>> =
            self.sessions.iter().map(|e| e.value().clone()).collect();
        let mut killed = 0;
        for s in sessions {
            let guard = s.kernel.read().await;
            // these exits are ours: no kernel_event tells of them
            s.retire_kernel();
            if let Some(k) = guard.as_ref() {
                if let Err(e) = k.kill().await {
                    tracing::warn!("kill kernel on shutdown: {e}");
                } else {
                    killed += 1;
                }
            }
        }
        if killed > 0 {
            tracing::info!("killed {killed} kernel(s) on shutdown");
        }
    }

    /// Kill every relayed language server. Each child also has kill_on_drop,
    /// but that runs only when its owner is dropped, so the kill is explicit.
    fn shutdown_lsps(&self) {
        for entry in self.lsps.iter() {
            let _ = entry.value().child.lock().start_kill();
        }
    }

    async fn send(&self, msg: Mp) {
        let g = self.out_tx.lock().await;
        if let Some(tx) = g.as_ref() {
            let _ = tx.send(msg);
        }
    }

    /// Sends a message without awaiting it. The output channel is unbounded,
    /// so this never blocks: the reader's synchronous widget path uses it.
    fn send_now(&self, msg: Mp) {
        if let Some(tx) = self.out.get() {
            let _ = tx.send(msg);
        }
    }

    /// A notification `[2, method, [params]]`, sent without awaiting.
    fn notify_now(&self, method: &str, params: Mp) {
        self.send_now(Mp::Array(vec![
            Mp::from(2u32),
            Mp::String(method.to_string().into()),
            Mp::Array(vec![params]),
        ]));
    }

    /// One message from the editor. Widget messages are handled here, in
    /// arrival order, before the next message is taken. Everything else gets
    /// its own task, and a call of a session's lines (see `turn_of`) takes its
    /// place in that line here, on the reader, before the task is spawned:
    /// the places are in arrival order, so the tasks, which start in any
    /// order, run the line's calls in that order. A widget handler that
    /// panics still gets its answer, and the reader goes on: a reader that
    /// ended would look like a closed stdin and exit the backend. The panic
    /// hook has logged it.
    fn take_frame(self: &Arc<Self>, mut val: Mp) {
        // A kernel start is numbered here, in arrival order (see
        // exec::number_start).
        exec::number_start(&self.sessions, &mut val);
        let call = widget_call(&val).map(|(id, m)| (id, m.to_string()));
        match std::panic::catch_unwind(AssertUnwindSafe(|| self.try_widget_request(val))) {
            Ok(Ok(())) => {}
            Ok(Err(val)) => {
                let turn = self.turn_of(&val);
                let server = self.clone();
                tokio::spawn(async move {
                    if let Err(e) = server.handle_message(val, turn).await {
                        tracing::warn!("handle_message: {e:?}");
                    }
                });
            }
            Err(p) => {
                if let Some((Some(id), m)) = call {
                    self.send_now(Mp::Array(vec![
                        Mp::from(1u32),
                        Mp::from(id),
                        Mp::String(format!("internal error in {m}: {}; see core.log", crate::panic_message(&*p)).into()),
                        Mp::Nil,
                    ]));
                }
            }
        }
    }

    /// Handles a widget_update or widget_custom message (a request or a
    /// notification) on the reader itself, in arrival order: the store is
    /// updated and the kernel gets the frames before the reader decodes the
    /// next message. Any other message comes back untouched.
    fn try_widget_request(self: &Arc<Self>, val: Mp) -> Result<(), Mp> {
        let Some((msgid, method)) = widget_call(&val).map(|(id, m)| (id, m.to_string())) else {
            return Err(val);
        };
        let mut arr = match val {
            Mp::Array(arr) => arr,
            other => return Err(other),
        };
        let params = arr.pop().unwrap_or(Mp::Nil);
        let (params, buffers) = split_buffers(params);
        let p = params_json(&params);
        // Lets a test make a widget handler panic (see a_panicking_widget_request_gets_an_error_reply).
        #[cfg(test)]
        if p.get("__test_panic").is_some() {
            panic!("boom-widget-test");
        }
        let result = if method == "widget_update" {
            self.widget_update(p, buffers)
        } else {
            self.widget_custom(p, buffers)
        };
        match msgid {
            Some(id) => {
                let resp = match result {
                    Ok(v) => Mp::Array(vec![Mp::from(1u32), Mp::from(id), Mp::Nil, answer_to_mp(&method, &v)]),
                    Err(e) => Mp::Array(vec![
                        Mp::from(1u32),
                        Mp::from(id),
                        Mp::String(format!("{e:#}").into()),
                        Mp::Nil,
                    ]),
                };
                self.send_now(resp);
            }
            None => {
                if let Err(e) = result {
                    tracing::warn!("notify {method} error: {e:#}");
                }
            }
        }
        Ok(())
    }

    /// The place a request takes in its session's line, None for a message
    /// that is not a request, a frame whose message id is not a number (it
    /// never gets a task, and a place given up at once would let the next call
    /// past the one ahead of it), a call outside the lines, or a session that
    /// is not open (the handler answers `no session`).
    ///
    /// The document line holds the handlers that change or save the notebook
    /// and have no wait in them, each done in its reply: update_cell_source,
    /// set_cell_type, insert_cell, delete_cell, move_cell, replace_cells,
    /// clear_outputs, clear_cell_output, save, save_as. The run line holds
    /// execute, execute_silent and execute_code, each done when its message
    /// is handed to the shell channel and its reply is queued. Two lines, because an
    /// execute waits on the session's kernel while a kernel is replaced, and
    /// a save must never wait behind that. Everything else stays outside:
    /// interrupt_kernel and stop_kernel must never wait, complete and inspect
    /// wait for the kernel. A new per-session call that must keep its order
    /// joins a line here.
    fn turn_of(&self, val: &Mp) -> Option<crate::session::Turn> {
        let arr = val.as_array()?;
        if arr.len() != 4 || arr[0].as_u64() != Some(0) {
            return None;
        }
        arr[1].as_u64()?;
        let run = match arr[2].as_str()? {
            "execute" | "execute_silent" | "execute_code" => true,
            "update_cell_source" | "set_cell_type" | "insert_cell" | "delete_cell" | "move_cell"
            | "replace_cells" | "clear_outputs" | "clear_cell_output" | "save" | "save_as" => false,
            _ => return None,
        };
        // The params of a request are one object (a one-item array holds it).
        let params = match &arr[3] {
            Mp::Array(a) if a.len() == 1 => &a[0],
            other => other,
        };
        let sid = params
            .as_map()?
            .iter()
            .find(|(k, _)| k.as_str() == Some("session_id"))?
            .1
            .as_str()?;
        let session = self.sessions.get(sid)?;
        Some(if run { session.run_line.take() } else { session.doc_line.take() })
    }

    async fn handle_message(self: Arc<Self>, val: Mp, turn: Option<crate::session::Turn>) -> Result<()> {
        let arr = val.as_array().ok_or_else(|| anyhow!("rpc msg not array"))?;
        if arr.is_empty() {
            return Err(anyhow!("empty rpc msg"));
        }
        let kind = arr[0].as_u64().ok_or_else(|| anyhow!("bad kind"))?;
        match kind {
            0 => {
                // request
                if arr.len() < 4 {
                    return Err(anyhow!("bad request"));
                }
                let msgid = arr[1].as_u64().ok_or_else(|| anyhow!("bad msgid"))?;
                let method = arr[2].as_str().ok_or_else(|| anyhow!("bad method"))?.to_string();
                let params = arr[3].clone();
                let server = self.clone();
                if method == "open" {
                    // The open answers through `send_now` from inside its own
                    // call, so that the model's write lock, held until its
                    // fill is done, never crosses an await. It takes no place
                    // in a line (see `turn_of`). A panic still gets an answer
                    // when none went yet, as every other call's does.
                    drop(turn);
                    tokio::spawn(async move {
                        let sender = server.clone();
                        let answered = std::cell::Cell::new(false);
                        let run = std::panic::catch_unwind(AssertUnwindSafe(|| {
                            server.open_now(params_json(&params), |r| {
                                answered.set(true);
                                sender.send_now(response(msgid, r));
                            })
                        }));
                        if let Err(p) = run {
                            if !answered.get() {
                                let e = anyhow!("internal error in open: {}; see core.log", crate::panic_message(&*p));
                                sender.send_now(response(msgid, Err(e)));
                            }
                        }
                    });
                } else {
                    tokio::spawn(async move {
                        // The call ahead in the line is done before this one starts.
                        let mut turn = turn;
                        if let Some(t) = turn.as_mut() {
                            t.arrive().await;
                        }
                        let server2 = server.clone();
                        // A handler that panics still gets an answer: a call has
                        // no timeout on the frontend, so no reply would leave it
                        // waiting forever. The panic hook has logged the panic.
                        let result = AssertUnwindSafe(server.answer(&method, params))
                            .catch_unwind()
                            .await
                            .unwrap_or_else(|p| {
                                Err(anyhow!(
                                    "internal error in {method}: {}; see core.log",
                                    crate::panic_message(&*p)
                                ))
                            });
                        server2.send(response(msgid, result)).await;
                        // The reply is queued before the next call of the line
                        // starts, so the replies keep the order too.
                        drop(turn);
                    });
                }
            }
            2 => {
                // notification
                if arr.len() < 3 {
                    return Err(anyhow!("bad notification"));
                }
                let method = arr[1].as_str().ok_or_else(|| anyhow!("bad method"))?.to_string();
                let params = arr[2].clone();
                let server = self.clone();
                tokio::spawn(async move {
                    if let Err(e) = server.answer(&method, params).await {
                        tracing::warn!("notify {} error: {e:?}", method);
                    }
                });
            }
            1 => { /* responses ignored: we don't make requests from core */ }
            _ => return Err(anyhow!("unknown rpc kind {kind}")),
        }
        Ok(())
    }

    /// The answer to a request, as msgpack. `open` and `output_bytes` build
    /// theirs as msgpack (the bytes `output_bytes` answers are bin, which JSON
    /// has no form for); every other method answers JSON (`dispatch`), sent
    /// by [`answer_to_mp`].
    async fn answer(self: Arc<Self>, method: &str, params: Mp) -> Result<Mp> {
        match method {
            "open" => self.open(params_json(&params)).await,
            "output_bytes" => self.output_bytes(params_json(&params)),
            _ => self.dispatch(method, params).await.map(|v| answer_to_mp(method, &v)),
        }
    }

    async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
        #[cfg(test)]
        {
            // Lets a test make a request's handler panic (see a_panicking_request_gets_an_error_reply).
            if method == "__test_panic" {
                panic!("boom-dispatch-test");
            }
        }
        if method == "kitty_write" {
            return self.kitty_write(&params).await;
        }
        // msgpack-rpc params is always Array. If length == 1, unwrap so handlers
        // can treat it as a single named-args object.
        let p = params_json(&params);
        // Lets a test make a handler panic after its call took a place in a line.
        #[cfg(test)]
        if p.get("__test_panic").is_some() {
            panic!("boom-dispatch-test");
        }
        match method {
            "ping" => Ok(json!("pong")),
            "hello" => self.hello(),
            "list_kernels" => self.list_kernels(p),
            "kernel_open" => self.kernel_open(p),
            "kernel_status" => self.kernel_status(p).await,
            "restore_session" => self.restore_session(p).await,
            "close" => self.close(p).await,
            "snapshot" => self.snapshot(p),
            "start_kernel" => self.start_kernel(p).await,
            "stop_kernel" => self.stop_kernel_noted(p).await,
            "interrupt_kernel" => self.interrupt_kernel(p).await,
            "restart_kernel" => self.restart_kernel(p).await,
            "execute" => self.execute(p).await,
            "execute_silent" => self.execute_silent(p).await,
            "execute_code" => self.execute_code(p).await,
            "complete" => self.complete(p).await,
            "inspect" => self.inspect(p).await,
            "update_cell_source" => self.update_cell_source(p).await,
            "set_cell_type" => self.set_cell_type(p).await,
            "insert_cell" => self.insert_cell(p).await,
            "delete_cell" => self.delete_cell(p).await,
            "move_cell" => self.move_cell(p).await,
            "clear_outputs" => self.clear_outputs(p).await,
            "clear_cell_output" => self.clear_cell_output(p).await,
            "save" => self.save(p).await,
            "save_as" => self.save_as(p).await,
            "replace_cells" => self.replace_cells(p).await,
            "kitty_attach" => self.kitty_attach(p).await,
            "kitty_transmit_only" => self.kitty_transmit_only(p).await,
            "kitty_transmit_virtual" => self.kitty_transmit_virtual(p).await,
            "kitty_place_virtual" => self.kitty_place_virtual(p).await,
            "kitty_place" => self.kitty_place(p).await,
            "kitty_clear_image" => self.kitty_clear_image(p).await,
            "kitty_clear_visible" => self.kitty_clear_visible(p).await,
            "kitty_clear_all" => self.kitty_clear_all(p).await,
            "fs_list" => self.fs_list(p).await,
            "fs_stat" => self.fs_stat(p).await,
            "fs_read" => self.fs_read(p).await,
            "fs_write" => self.fs_write(p).await,
            "fs_mkdir" => self.fs_mkdir(p).await,
            "fs_rm" => self.fs_rm(p).await,
            "fs_rename" => self.fs_rename(p).await,
            "fs_realpath" => self.fs_realpath(p).await,
            "proc_spawn" => self.proc_spawn(p).await,
            "proc_stdin" => self.proc_stdin(p).await,
            "proc_resize" => self.proc_resize(p).await,
            "proc_kill" => self.proc_kill(p).await,
            "search" => self.search(p).await,
            "search_stream" => self.search_stream(p).await,
            "find_files" => self.find_files(p).await,
            "fs_watch" => self.fs_watch(p).await,
            "fs_unwatch" => self.fs_unwatch(p).await,
            "run" => self.run_cmd(p).await,
            "lsp_start" => self.lsp_start(p).await,
            "lsp_send" => self.lsp_send(p).await,
            "lsp_stop" => self.lsp_stop(p).await,
            // widget_update and widget_custom never get here: the reader handles them (try_widget_request).
            "widget_state" => self.widget_state(p),
            other => Err(anyhow!("unknown method '{other}'")),
        }
    }

    // ---- handlers ----

    /// The protocol version and the backend's own (the crate's) version.
    fn hello(&self) -> Result<Json> {
        Ok(json!({ "protocol": PROTOCOL_VERSION, "version": env!("CARGO_PKG_VERSION") }))
    }

    async fn notify(&self, method: &str, params: Json) {
        self.notify_mp(method, json_to_mp(&params)).await;
    }

    /// As `notify`, with every value of `params` as it is (json_to_mp_verbatim).
    async fn notify_verbatim(&self, method: &str, params: Json) {
        self.notify_mp(method, json_to_mp_verbatim(&params)).await;
    }

    async fn notify_mp(&self, method: &str, params: Mp) {
        let msg = Mp::Array(vec![
            Mp::from(2u32),
            Mp::String(method.to_string().into()),
            Mp::Array(vec![params]),
        ]);
        self.send(msg).await;
    }
}


// rmpv <-> serde_json conversion
pub fn mp_to_json(v: &Mp) -> Json {
    match v {
        Mp::Nil => Json::Null,
        Mp::Boolean(b) => Json::Bool(*b),
        Mp::Integer(i) => i
            .as_i64()
            .map(Json::from)
            .or_else(|| i.as_u64().map(Json::from))
            .or_else(|| i.as_f64().and_then(serde_json::Number::from_f64).map(Json::Number))
            .unwrap_or(Json::Null),
        Mp::F32(f) => serde_json::Number::from_f64(*f as f64)
            .map(Json::Number)
            .unwrap_or(Json::Null),
        Mp::F64(f) => serde_json::Number::from_f64(*f)
            .map(Json::Number)
            .unwrap_or(Json::Null),
        Mp::String(s) => Json::String(s.as_str().unwrap_or("").to_string()),
        Mp::Binary(b) => Json::String(base64::Engine::encode(&base64::engine::general_purpose::STANDARD, b)),
        Mp::Array(a) => Json::Array(a.iter().map(mp_to_json).collect()),
        Mp::Map(m) => {
            let mut out = serde_json::Map::with_capacity(m.len());
            for (k, v) in m {
                let key = match k {
                    Mp::String(s) => s.as_str().unwrap_or("").to_string(),
                    other => format!("{other:?}"),
                };
                out.insert(key, mp_to_json(v));
            }
            Json::Object(out)
        }
        Mp::Ext(_, _) => Json::Null,
    }
}

/// The response `[1, msgid, error, result]` to request `msgid`.
fn response(msgid: u64, result: Result<Mp>) -> Mp {
    match result {
        Ok(v) => Mp::Array(vec![Mp::from(1u32), Mp::from(msgid), Mp::Nil, v]),
        Err(e) => Mp::Array(vec![Mp::from(1u32), Mp::from(msgid), Mp::String(format!("{e:#}").into()), Mp::Nil]),
    }
}

/// The params of a request as one JSON value. msgpack-rpc params are an array;
/// a single named-args map is unwrapped so the handler sees the map itself.
fn params_json(params: &Mp) -> Json {
    match params {
        Mp::Array(arr) if arr.len() == 1 => mp_to_json(&arr[0]),
        _ => mp_to_json(params),
    }
}

/// The msg id (requests only) and method of a widget message: a request
/// `[0, msgid, method, params]` or a notification `[2, method, params]`, with
/// method widget_update or widget_custom. None for any other message.
fn widget_call(val: &Mp) -> Option<(Option<u64>, &str)> {
    let arr = val.as_array()?;
    let (msgid, method) = match (arr.first()?.as_u64()?, arr.len()) {
        (0, 4) => (Some(arr[1].as_u64()?), arr[2].as_str()?),
        (2, 3) => (None, arr[1].as_str()?),
        _ => return None,
    };
    READER_METHODS.contains(&method).then_some((msgid, method))
}

/// Takes the `buffers` entry out of a request's params (a single map, possibly
/// inside a one-item array). A binary item moves into a Bytes without a copy;
/// a string item (Lua sends bytes as strings) gives its raw bytes.
fn split_buffers(mut params: Mp) -> (Mp, Vec<Bytes>) {
    let mut buffers = Vec::new();
    let map = match &mut params {
        Mp::Array(arr) if arr.len() == 1 => &mut arr[0],
        other => other,
    };
    if let Mp::Map(pairs) = map {
        if let Some(at) = pairs.iter().position(|(k, _)| k.as_str() == Some("buffers")) {
            if let (_, Mp::Array(items)) = pairs.remove(at) {
                buffers = items
                    .into_iter()
                    .map(|item| match item {
                        Mp::Binary(b) => Bytes::from(b),
                        Mp::String(s) => Bytes::from(s.into_bytes()),
                        _ => Bytes::new(),
                    })
                    .collect();
            }
        }
    }
    (params, buffers)
}

/// Extract a path field from RPC params, expanding `~/` to $HOME on the
/// server side. Lets clients send `~/foo` without worrying about the home
/// path of the remote user.
pub(super) fn arg_path(p: &Json, key: &str) -> Result<PathBuf> {
    let s = p.get(key).and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("{key} required"))?;
    // Accept ~/foo, ~ , /~/foo (the URI parser may leave a leading /). All
    // resolve to the server-process's home dir.
    let stripped = s.strip_prefix("/~/").or_else(|| s.strip_prefix("~/"));
    if let Some(rest) = stripped {
        if let Some(home) = dirs::home_dir() {
            return Ok(home.join(rest));
        }
    } else if s == "~" || s == "/~" {
        if let Some(home) = dirs::home_dir() {
            return Ok(home);
        }
    }
    Ok(PathBuf::from(s))
}

/// Build a gitignore matcher for `dir`: find the nearest enclosing git repo
/// (walk up for a `.git`), then add every `.gitignore` from the repo root down
/// to `dir`. Returns None if `dir` isn't inside a git repo. Used by fs_list to
/// flag ignored entries so the explorer can hide them by default.
pub(super) fn build_gitignore_matcher(dir: &std::path::Path) -> Option<ignore::gitignore::Gitignore> {
    // Locate repo root (nearest ancestor containing .git).
    let mut root = None;
    let mut cur = Some(dir);
    while let Some(d) = cur {
        if d.join(".git").exists() {
            root = Some(d.to_path_buf());
            break;
        }
        cur = d.parent();
    }
    let root = root?;
    // Collect ancestor dirs from root → dir (so deeper .gitignores win).
    let mut chain = Vec::new();
    let mut c = Some(dir);
    while let Some(d) = c {
        chain.push(d.to_path_buf());
        if d == root { break; }
        c = d.parent();
    }
    chain.reverse();
    let mut builder = ignore::gitignore::GitignoreBuilder::new(&root);
    for d in &chain {
        let gi = d.join(".gitignore");
        if gi.exists() {
            let _ = builder.add(gi);
        }
    }
    // Always ignore the .git dir itself.
    let _ = builder.add_line(None, ".git/");
    builder.build().ok()
}

/// Find the first index of `needle` in `hay` (for LSP Content-Length framing).
pub(super) fn find_subslice(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() { return None; }
    hay.windows(needle.len()).position(|w| w == needle)
}

fn scalar_to_mp(v: &Json) -> Mp {
    match v {
        Json::Null => Mp::Nil,
        Json::Bool(b) => Mp::Boolean(*b),
        Json::Number(n) => {
            if let Some(i) = n.as_i64() {
                Mp::from(i)
            } else if let Some(u) = n.as_u64() {
                Mp::from(u)
            } else if let Some(f) = n.as_f64() {
                Mp::F64(f)
            } else {
                Mp::Nil
            }
        }
        Json::String(s) => Mp::String(s.clone().into()),
        Json::Array(_) | Json::Object(_) => Mp::Nil,
    }
}

/// JSON to msgpack for what the core sends the editor. A raster image
/// (`image/png`, `jpeg`, `gif`, `webp`, `bmp`) of a map named `data`, at any
/// depth, that is the standard base64 of an image goes as msgpack bin, so the
/// editor holds the image bytes themselves (a quarter fewer bytes on the wire,
/// and nothing to decode before the image library reads them). That is an
/// output's data, an update's data, the outputs of an Output widget in a
/// widget's state, and a map named `data` inside metadata alike; a member of
/// `metadata` itself, or of any map with another name, is never converted.
/// Any other value of such a member goes as the file has it, so the editor's
/// `Image.b64_of` gives the file's text back for every member
/// (`lazy::raster_to_mp`), and the editor's `Image.file_form` gives back every
/// place converted here: `tests/fixtures/images/transport_places.json` lists
/// the places, and both sides are held to it. A stand-in of the open
/// (notebook/lazy.rs) in place of a raster image goes as a map whose `inline`
/// text follows the same rule.
pub fn json_to_mp(v: &Json) -> Mp {
    to_mp(v, false)
}

/// `in_data`: `v` is the value of a member named `data`.
fn to_mp(v: &Json, in_data: bool) -> Mp {
    match v {
        Json::Array(a) => Mp::Array(a.iter().map(|x| to_mp(x, false)).collect()),
        Json::Object(o) => Mp::Map(
            o.iter()
                .map(|(k, x)| {
                    let raster = in_data && RASTER_MIMES.contains(&k.as_str());
                    let v = if !raster {
                        to_mp(x, k == "data")
                    } else if is_stand_in(x) {
                        stand_in_to_mp(x)
                    } else {
                        raster_to_mp(x)
                    };
                    (Mp::String(k.clone().into()), v)
                })
                .collect(),
        ),
        other => scalar_to_mp(other),
    }
}

/// A raster image's stand-in: its members as they are, `inline` as the
/// member itself goes (bin when it is the base64 of an image).
fn stand_in_to_mp(x: &Json) -> Mp {
    match x {
        Json::Object(o) => Mp::Map(
            o.iter()
                .map(|(k, v)| {
                    let mp = if k == "inline" { raster_to_mp(v) } else { json_to_mp_verbatim(v) };
                    (Mp::String(k.clone().into()), mp)
                })
                .collect(),
        ),
        other => json_to_mp_verbatim(other),
    }
}

/// The methods whose answer is the kernel's own reply, sent exactly as the
/// kernel gave it: the `data` of an `inspect` reply keeps its base64 text
/// (with the kernel's line end), as every caller of these reads it.
pub(crate) const VERBATIM_ANSWERS: [&str; 2] = ["complete", "inspect"];

/// A JSON answer of `method` as msgpack: [`json_to_mp_verbatim`] for
/// [`VERBATIM_ANSWERS`], [`json_to_mp`] for every other method.
pub(crate) fn answer_to_mp(method: &str, v: &Json) -> Mp {
    if VERBATIM_ANSWERS.contains(&method) {
        json_to_mp_verbatim(v)
    } else {
        json_to_mp(v)
    }
}

/// JSON to msgpack with every value as it is: what a language server wrote
/// (`lsp_message`) reaches the editor unchanged, even where it has a `data`
/// member with image types in it.
pub fn json_to_mp_verbatim(v: &Json) -> Mp {
    match v {
        Json::Array(a) => Mp::Array(a.iter().map(json_to_mp_verbatim).collect()),
        Json::Object(o) => Mp::Map(o.iter().map(|(k, x)| (Mp::String(k.clone().into()), json_to_mp_verbatim(x))).collect()),
        other => scalar_to_mp(other),
    }
}

/// The image transport, the open with stand-ins and the binary writes.
#[cfg(test)]
mod image_tests {
    use super::*;
    use base64::Engine as _;

    const B64: base64::engine::GeneralPurpose = base64::engine::general_purpose::STANDARD;
    const RASTER: [&str; 5] = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp"];

    /// Bytes that start like a PNG and hold every byte value twice.
    fn png() -> Vec<u8> {
        let mut v = b"\x89PNG\r\n\x1a\n".to_vec();
        v.extend(0..=255u8);
        v.extend(0..=255u8);
        v
    }

    fn lines76(s: &str) -> String {
        s.as_bytes().chunks(76).map(|c| std::str::from_utf8(c).unwrap()).collect::<Vec<_>>().join("\n")
    }

    /// The value at a path of map keys and array indexes.
    fn at<'a>(v: &'a Mp, path: &[&str]) -> &'a Mp {
        let mut cur = v;
        for k in path {
            cur = match cur {
                Mp::Map(m) => &m.iter().find(|(key, _)| key.as_str() == Some(k)).unwrap_or_else(|| panic!("no key {k}")).1,
                Mp::Array(a) => &a[k.parse::<usize>().unwrap()],
                other => panic!("cannot step into {other:?} at {k}"),
            };
        }
        cur
    }

    fn is_bin(v: &Mp, want: &[u8]) -> bool {
        matches!(v, Mp::Binary(b) if b == want)
    }

    fn is_str(v: &Mp, want: &str) -> bool {
        matches!(v, Mp::String(s) if s.as_str() == Some(want))
    }

    fn output(mime: &str, value: Json) -> Json {
        json!({ "output_type": "display_data", "data": { mime: value, "text/plain": "<Figure>" }, "metadata": {} })
    }

    #[test]
    fn every_raster_member_of_data_goes_as_bin() {
        let raw = png();
        for mime in RASTER {
            let mp = json_to_mp(&output(mime, json!(B64.encode(&raw))));
            let v = at(&mp, &["data", mime]);
            assert!(is_bin(v, &raw), "{mime} is {v:?}");
            assert!(is_str(at(&mp, &["data", "text/plain"]), "<Figure>"), "text/plain stays a string");
        }
    }

    #[test]
    fn base64_in_76_char_lines_goes_as_bin() {
        let raw = png();
        let text = lines76(&B64.encode(&raw));
        assert!(text.contains('\n'));
        let mp = json_to_mp(&output("image/png", json!(text)));
        assert!(is_bin(at(&mp, &["data", "image/png"]), &raw));
        let crlf = lines76(&B64.encode(&raw)).replace('\n', "\r\n") + "\r\n";
        let mp = json_to_mp(&output("image/png", json!(crlf)));
        assert!(is_bin(at(&mp, &["data", "image/png"]), &raw), "CRLF lines and a trailing CRLF");
    }

    #[test]
    fn whitespace_inside_base64_goes_as_bin() {
        let raw = png();
        let clean = B64.encode(&raw);
        let mut noisy = String::new();
        for (i, c) in clean.chars().enumerate() {
            noisy.push(c);
            match i % 23 {
                3 => noisy.push(' '),
                7 => noisy.push('\t'),
                11 => noisy.push('\n'),
                13 => noisy.push_str("\r\n"),
                _ => {}
            }
        }
        let noisy = format!("  {noisy}\n");
        let mp = json_to_mp(&output("image/png", json!(noisy)));
        assert!(is_bin(at(&mp, &["data", "image/png"]), &raw));
    }

    #[test]
    fn a_list_of_base64_lines_goes_as_bin() {
        let raw = png();
        let text = B64.encode(&raw);
        let lines: Vec<String> = text.as_bytes().chunks(76).map(|c| format!("{}\n", std::str::from_utf8(c).unwrap())).collect();
        let mp = json_to_mp(&output("image/gif", json!(lines)));
        assert!(is_bin(at(&mp, &["data", "image/gif"]), &raw));
    }

    /// Base64 the editor's `Image.b64_of` would not write back as it is (its
    /// padding cut, a stray bit in its last character) goes as the file's
    /// text: bin would come back padded, or with that character changed.
    #[test]
    fn base64_that_is_not_canonical_goes_as_its_text() {
        let raw = b"\x89PNG\r\n\x1a\nabcde";
        let text = B64.encode(raw);
        assert!(text.ends_with('='));
        let unpadded = text.trim_end_matches('=').to_string();
        let mp = json_to_mp(&output("image/png", json!(unpadded)));
        assert!(is_str(at(&mp, &["data", "image/png"]), &unpadded), "{:?}", at(&mp, &["data", "image/png"]));
        // 14 bytes: the last character carries 4 bits of data and 2 stray ones
        let mut stray = text.clone().into_bytes();
        let i = text.trim_end_matches('=').len() - 1;
        let alphabet = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let at_i = alphabet.iter().position(|&c| c == stray[i]).unwrap();
        stray[i] = alphabet[at_i | 1];
        let stray = String::from_utf8(stray).unwrap();
        assert_ne!(stray, text);
        assert_eq!(crate::notebook::lazy::decode_notebook_b64(&[&stray]).as_deref(), Some(&raw[..]), "the same bytes");
        let mp = json_to_mp(&output("image/png", json!(stray)));
        assert!(is_str(at(&mp, &["data", "image/png"]), &stray));
        // the canonical text of the same bytes, in lines or not, is bin
        let mp = json_to_mp(&output("image/png", json!(format!("{text}\n"))));
        assert!(is_bin(at(&mp, &["data", "image/png"]), raw));
    }

    /// A raster member whose base64 decodes to bytes that are no image (a
    /// damaged image whose header is gone) goes as the file's text: the
    /// editor's `Image.b64_of` gives back only image bytes as base64, so bin
    /// of such bytes would come back as the bytes themselves.
    #[test]
    fn base64_of_bytes_that_are_no_image_goes_as_its_text() {
        for text in ["aGVsbG8=", "AAEC/w==", "aGVsbG8=\n", "PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciLz4="] {
            for mime in RASTER {
                let mp = json_to_mp(&output(mime, json!(text)));
                assert!(is_str(at(&mp, &["data", mime]), text), "{mime} {text:?} is {:?}", at(&mp, &["data", mime]));
            }
        }
        let lines = json!(["aGVs\n", "bG8=\n"]);
        let mp = json_to_mp(&output("image/png", lines.clone()));
        assert_eq!(mp_to_json(at(&mp, &["data", "image/png"])), lines, "a list stays the list");
        // each image signature on its own is enough for bin
        let heads: [&[u8]; 6] = [
            b"\x89PNG\r\n\x1a\n",
            b"\xff\xd8\xff",
            b"GIF87a",
            b"GIF89a",
            b"RIFF\x04\x00\x00\x00WEBP",
            b"BM\x1a\x00\x00\x00\x00\x00\x00\x00\x1a\x00\x00\x00\x0c\x00\x00\x00",
        ];
        for h in heads {
            let mp = json_to_mp(&output("image/png", json!(B64.encode(h))));
            assert!(is_bin(at(&mp, &["data", "image/png"]), h), "{h:?}");
        }
    }

    /// Text that itself starts with an image signature (no base64) would read
    /// as image bytes in the editor, and `Image.b64_of` would encode it: it
    /// goes as nbformat's list form, which the editor holds as the file's
    /// text. A list that starts so goes as the list it is.
    #[test]
    fn text_that_starts_like_image_bytes_goes_as_a_list_of_itself() {
        let bmp_like = "BM\u{1a}\0\0\0\0\0\0\0\u{1a}\0\0\0\u{c}\0\0\0 and text";
        // "GIF87aAA" and "RIFFAAAAWEBP" are canonical base64 too, of bytes that are no image
        for text in ["GIF89a, not base64", "GIF87aAA", "RIFFAAAAWEBP", "RIFF1234WEBPVP8 x", bmp_like] {
            for mime in RASTER {
                let mp = json_to_mp(&output(mime, json!(text)));
                let got = at(&mp, &["data", mime]);
                assert_eq!(mp_to_json(got), json!([text]), "{mime} {text:?} is {got:?}");
            }
        }
        let list = json!(["GIF8", "9a, not base64"]);
        let mp = json_to_mp(&output("image/gif", list.clone()));
        assert_eq!(mp_to_json(at(&mp, &["data", "image/gif"])), list);
        // only the raster types: an SVG or a text member is never touched
        let mp = json_to_mp(&output("image/svg+xml", json!("GIF89a")));
        assert!(is_str(at(&mp, &["data", "image/svg+xml"]), "GIF89a"));
        let mp = json_to_mp(&output("text/markdown", json!("GIF89a")));
        assert!(is_str(at(&mp, &["data", "text/markdown"]), "GIF89a"));
    }

    /// The kernel's replies to `complete` and `inspect` go exactly as the
    /// kernel sent them: a script that reads an `inspect` reply's `data` gets
    /// base64 text with its line end, as the protocol and the kernel API say.
    /// Every other answer converts its raster members.
    #[test]
    fn complete_and_inspect_answers_go_as_the_kernel_sent_them() {
        let text = format!("{}\n", B64.encode(png()));
        let reply = json!({ "status": "ok", "found": true, "data": { "image/png": text, "text/plain": "x" }, "metadata": {} });
        for m in ["inspect", "complete"] {
            let mp = answer_to_mp(m, &reply);
            assert!(is_str(at(&mp, &["data", "image/png"]), &text), "{m}: {:?}", at(&mp, &["data", "image/png"]));
            assert_eq!(mp_to_json(&mp), reply, "{m}");
        }
        for m in ["snapshot", "widget_state"] {
            let mp = answer_to_mp(m, &reply);
            assert!(is_bin(at(&mp, &["data", "image/png"]), &png()), "{m}");
        }
    }

    #[test]
    fn invalid_base64_stays_a_string() {
        for bad in ["not base64 at all!", "iVBORw0K$$$$", "iVBORw0KG", "=iVBOR", "é\u{1f600}"] {
            let mp = json_to_mp(&output("image/png", json!(bad)));
            assert!(is_str(at(&mp, &["data", "image/png"]), bad), "{bad:?} must stay as it is");
        }
        let list = json!(["iVBORw0KGgo=\n", 7]);
        let mp = json_to_mp(&output("image/png", list.clone()));
        assert_eq!(mp_to_json(at(&mp, &["data", "image/png"])), list, "a list with a non-string stays a list");
        let mp = json_to_mp(&output("image/png", json!({ "a": "QUJD" })));
        assert!(matches!(at(&mp, &["data", "image/png"]), Mp::Map(_)), "an object stays an object");
    }

    #[test]
    fn an_empty_value_stays_a_string() {
        let mp = json_to_mp(&output("image/png", json!("")));
        assert!(is_str(at(&mp, &["data", "image/png"]), ""));
    }

    #[test]
    fn metadata_and_other_members_are_untouched() {
        let png_b64 = B64.encode(png());
        let v = json!({
            "image/png": png_b64,
            "data": { "image/png": png_b64, "image/tiff": "QUJD", "application/json": "QUJD" },
            "metadata": { "image/png": { "width": 7 }, "image/jpeg": "QUJD", "data": { "image/png": "QUJD" } },
            "other": { "image/png": "QUJD" },
        });
        let mp = json_to_mp(&v);
        assert!(is_bin(at(&mp, &["data", "image/png"]), &png()));
        assert!(is_str(at(&mp, &["data", "image/tiff"]), "QUJD"), "only the five raster types");
        assert!(is_str(at(&mp, &["data", "application/json"]), "QUJD"));
        assert_eq!(mp_to_json(at(&mp, &["metadata", "image/png"])), json!({ "width": 7 }));
        assert!(is_str(at(&mp, &["metadata", "image/jpeg"]), "QUJD"), "metadata is never converted");
        assert!(is_str(at(&mp, &["image/png"]), &png_b64), "a member outside any data stays a string");
        assert!(is_str(at(&mp, &["other", "image/png"]), "QUJD"));
    }

    #[test]
    fn svg_stays_a_string() {
        let mp = json_to_mp(&output("image/svg+xml", json!("<svg xmlns=\"http://www.w3.org/2000/svg\"/>")));
        assert!(is_str(at(&mp, &["data", "image/svg+xml"]), "<svg xmlns=\"http://www.w3.org/2000/svg\"/>"));
        let mp = json_to_mp(&output("image/svg+xml", json!(["<svg>", "</svg>"])));
        assert!(matches!(at(&mp, &["data", "image/svg+xml"]), Mp::Array(_)), "a list of svg text stays a list");
    }

    #[test]
    fn a_nested_output_widget_goes_as_bin() {
        let raw = png();
        let v = json!({
            "session_id": "s", "event": {
                "kind": "state", "model_id": "m1",
                "state": { "outputs": [ output("image/png", json!(B64.encode(&raw))) ] },
            },
        });
        let mp = json_to_mp(&v);
        assert!(is_bin(at(&mp, &["event", "state", "outputs", "0", "data", "image/png"]), &raw));
        assert!(is_str(at(&mp, &["event", "state", "outputs", "0", "data", "text/plain"]), "<Figure>"));
    }

    /// The places the transport sends as bin are exactly those of the list
    /// the editor's `Image.file_form` is held to as well
    /// (`tests/fixtures/images/transport_places.json`, image_model_spec): an
    /// output's data, an update's, an Output widget's outputs in a widget
    /// state, a map named `data` inside metadata or inside another such map;
    /// nothing outside a map named `data`, nothing inside a list or an object
    /// that is itself the image member. Every other value comes back as it was.
    #[test]
    fn the_places_sent_as_bin_are_the_shared_list() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../tests/fixtures/images");
        let fixture: Json = serde_json::from_str(&std::fs::read_to_string(dir.join("transport_places.json")).unwrap()).unwrap();
        let image = std::fs::read(dir.join(fixture["image"].as_str().unwrap())).unwrap();
        let text = B64.encode(&image);
        fn subst(v: &Json, text: &str) -> Json {
            match v {
                Json::String(s) if s == "@PNG" => Json::String(text.to_string()),
                Json::Array(a) => Json::Array(a.iter().map(|x| subst(x, text)).collect()),
                Json::Object(o) => Json::Object(o.iter().map(|(k, x)| (k.clone(), subst(x, text))).collect()),
                other => other.clone(),
            }
        }
        fn paths(list: &Json) -> std::collections::BTreeSet<Vec<String>> {
            let key = |k: &Json| k.as_str().map(str::to_string).unwrap_or_else(|| k.to_string());
            list.as_array().unwrap().iter().map(|p| p.as_array().unwrap().iter().map(key).collect()).collect()
        }
        fn bins(v: &Mp, path: &mut Vec<String>, out: &mut Vec<(Vec<String>, Vec<u8>)>) {
            match v {
                Mp::Binary(b) => out.push((path.clone(), b.clone())),
                Mp::Array(a) => {
                    for (i, x) in a.iter().enumerate() {
                        path.push(i.to_string());
                        bins(x, path, out);
                        path.pop();
                    }
                }
                Mp::Map(m) => {
                    for (k, x) in m {
                        path.push(k.as_str().unwrap().to_string());
                        bins(x, path, out);
                        path.pop();
                    }
                }
                _ => {}
            }
        }
        let value = subst(&fixture["value"], &text);
        let mp = json_to_mp(&value);
        let mut got = Vec::new();
        bins(&mp, &mut Vec::new(), &mut got);
        let want = paths(&fixture["bin"]);
        assert!(want.len() >= 6, "{} places", want.len());
        assert_eq!(got.iter().map(|(p, _)| p.clone()).collect::<std::collections::BTreeSet<_>>(), want);
        for (p, b) in &got {
            assert_eq!(b, &image, "{p:?} holds the image's bytes");
        }
        // back to JSON: bin is the canonical base64 again, so only the list
        // places differ from the value, each a list of its one string
        let mut back = mp_to_json(&mp);
        let lists = paths(&fixture["list"]);
        assert!(!lists.is_empty());
        for p in &lists {
            let ptr: String = p.iter().map(|k| format!("/{}", k.replace('~', "~0").replace('/', "~1"))).collect();
            let slot = back.pointer_mut(&ptr).unwrap();
            let one = slot.as_array().unwrap_or_else(|| panic!("{ptr} is {slot}"));
            assert_eq!(one.len(), 1, "{ptr}");
            *slot = one[0].clone();
        }
        assert_eq!(back, value);
    }

    #[test]
    fn verbatim_keeps_every_value_a_string() {
        let text = B64.encode(png());
        let v = json!({ "event": { "state": { "outputs": [ output("image/png", json!(text)) ] } } });
        let mp = json_to_mp_verbatim(&v);
        assert!(is_str(at(&mp, &["event", "state", "outputs", "0", "data", "image/png"]), &text));
        assert_eq!(mp_to_json(&mp), v);
    }

    /// A server whose output channel the test reads.
    async fn server_with_out() -> (Arc<Server>, tokio::sync::mpsc::UnboundedReceiver<Mp>) {
        let server = Server::new();
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
        *server.out_tx.lock().await = Some(tx);
        (server, rx)
    }

    #[tokio::test]
    async fn a_response_and_a_notification_send_raster_data_as_bin() {
        let raw = png();
        let v = json!({ "cells": [ { "outputs": [ output("image/png", json!(B64.encode(&raw))) ] } ] });
        let (server, mut rx) = server_with_out().await;
        server.notify("snapshot_event", v).await;
        let msg = rx.recv().await.unwrap();
        assert!(is_bin(at(&msg, &["2", "0", "cells", "0", "outputs", "0", "data", "image/png"]), &raw), "{msg:?}");
    }

    /// The text of an lsp_message that carries `data` with an image member, as a
    /// language server writes it.
    fn lsp_body(text: &str) -> String {
        json!({ "jsonrpc": "2.0", "method": "x/show", "params": { "data": { "image/png": text } } }).to_string()
    }

    #[tokio::test]
    async fn lsp_message_sends_what_the_server_wrote_verbatim() {
        let text = B64.encode(png());
        let body = lsp_body(&text);
        let dir = std::env::temp_dir().join(format!("jnv-lsp-bin-{}-{}", std::process::id(), line!()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("frame");
        std::fs::write(&file, format!("Content-Length: {}\r\n\r\n{}", body.len(), body)).unwrap();
        let (server, mut rx) = server_with_out().await;
        let r = server.clone().lsp_start(json!({ "cmd": ["sh", "-c", "cat \"$0\"", file.to_str().unwrap()] })).await.unwrap();
        assert!(r.get("lsp_id").is_some());
        let msg = tokio::time::timeout(std::time::Duration::from_secs(10), rx.recv()).await.expect("an lsp_message").unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(is_str(at(&msg, &["1"]), "lsp_message"), "{msg:?}");
        let v = at(&msg, &["2", "0", "message", "params", "data", "image/png"]);
        assert!(is_str(v, &text), "an lsp message keeps its strings: {v:?}");
    }

    fn write_params(data: Mp) -> Mp {
        Mp::Array(vec![Mp::Map(vec![(Mp::from("data"), data)])])
    }

    /// A new, empty file in the temp dir standing in for a tty.
    fn temp_tty(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("jnv-kitty-write-{}-{}", std::process::id(), tag));
        std::fs::write(&p, b"").unwrap();
        p
    }

    #[tokio::test]
    async fn kitty_write_in_local_mode_writes_the_bytes_to_the_tty() {
        let tty = temp_tty("local");
        let server = Server::new();
        // inside tmux, where a write of the core's own escapes would be wrapped
        *server.kitty.lock().await = Some(KittyMode::Local(crate::kitty::LocalTty::open_with(Some(tty.clone()), true).unwrap()));
        let esc = b"\x1b_Gi=7,q=2;QUJD\x1b\\\x1bPtmux;\x1b\x1b_Ga=q\x1b\x1b\\\x1b\\\0tail".to_vec();
        let r = server.kitty_write(&write_params(Mp::Binary(esc.clone()))).await.unwrap();
        let got = std::fs::read(&tty).unwrap();
        let _ = std::fs::remove_file(&tty);
        assert_eq!(got, esc, "the library's escapes arrive as they are, tmux wrapping included");
        assert_eq!(r.get("bytes").and_then(|v| v.as_u64()), Some(esc.len() as u64));
    }

    #[tokio::test]
    async fn kitty_write_takes_a_string_too() {
        let tty = temp_tty("string");
        let server = Server::new();
        server.kitty_attach(json!({ "tty": tty.to_str().unwrap() })).await.unwrap();
        server.kitty_write(&write_params(Mp::String("\x1b_Gi=1;AAAA\x1b\\".into()))).await.unwrap();
        // a string that is not UTF-8 (msgpack str holds any bytes from a Lua string)
        let tty2 = temp_tty("string2");
        server.kitty_attach(json!({ "tty": tty2.to_str().unwrap() })).await.unwrap();
        // [{"data": <fixstr of 5 bytes>}] as it arrives off the wire
        let wire = [&[0x91, 0x81, 0xa4][..], b"data", &[0xa5, 0x1b, b'_', 0xff, 0xfe, b'x']].concat();
        let odd = rmpv::decode::read_value(&mut &wire[..]).unwrap();
        server.kitty_write(&odd).await.unwrap();
        let (a, b) = (std::fs::read(&tty).unwrap(), std::fs::read(&tty2).unwrap());
        let _ = std::fs::remove_file(&tty);
        let _ = std::fs::remove_file(&tty2);
        assert_eq!(a, b"\x1b_Gi=1;AAAA\x1b\\");
        assert_eq!(b, vec![0x1b, b'_', 0xff, 0xfe, b'x']);
    }

    #[tokio::test]
    async fn kitty_write_needs_an_attach_and_data() {
        let server = Server::new();
        let e = server.kitty_write(&write_params(Mp::Binary(vec![1]))).await.unwrap_err();
        assert!(format!("{e}").contains("kitty_attach not called"), "{e}");
        let tty = temp_tty("nodata");
        server.kitty_attach(json!({ "tty": tty.to_str().unwrap() })).await.unwrap();
        let e = server.kitty_write(&Mp::Array(vec![Mp::Map(vec![])])).await.unwrap_err();
        let e2 = server.kitty_write(&write_params(Mp::from(5))).await.unwrap_err();
        let _ = std::fs::remove_file(&tty);
        assert!(format!("{e}").contains("data required"), "{e}");
        assert!(format!("{e2}").contains("data required"), "{e2}");
    }

    #[tokio::test]
    async fn kitty_write_in_remote_mode_hands_the_bytes_back() {
        let server = Server::new();
        server.kitty_attach(json!({ "remote": true })).await.unwrap();
        let r = server.kitty_write(&write_params(Mp::Binary(b"\x1b_Gx\x1b\\".to_vec()))).await.unwrap();
        let back = B64.decode(r["escape_b64"].as_str().unwrap()).unwrap();
        assert_eq!(back, b"\x1b_Gx\x1b\\");
    }

    /// A notebook of one cell: a plot (image/png), a 4 x 4 PNG and an SVG, as text.
    fn nb_of_images(big: &[u8], small: &[u8], svg: &str) -> String {
        json!({ "cells": [ { "cell_type": "code", "id": "c1", "metadata": {}, "source": "", "execution_count": 1,
                             "outputs": [ output("image/png", json!(B64.encode(big))),
                                          output("image/png", json!(B64.encode(small))),
                                          output("image/svg+xml", json!(svg)) ] } ],
                "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }).to_string()
    }

    fn fixture_image(name: &str) -> Vec<u8> {
        std::fs::read(format!("{}/../tests/fixtures/images/{name}", env!("CARGO_MANIFEST_DIR"))).unwrap()
    }

    #[tokio::test]
    async fn an_open_with_stand_ins_answers_them_and_one_without_as_before() {
        // a plot, and a PNG small enough to go inline
        let (big, small) = (fixture_image("plot.png"), fixture_image("pal.png"));
        assert!(B64.encode(&small).len() <= 4096);
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"><rect width=\"4\" height=\"4\"/></svg>";
        let path = std::env::temp_dir().join(format!("jnv-rpc-open-{}.ipynb", std::process::id()));
        std::fs::write(&path, nb_of_images(&big, &small, svg)).unwrap();
        let server = Server::new();
        // without the flag: every image as before
        let eager = server.clone().answer("open", json_to_mp(&json!([{ "path": path }]))).await.unwrap();
        let outs = ["snapshot", "cells", "0", "outputs"];
        let o = |a: &Mp, i: &str, mime: &str| at(a, &[outs[0], outs[1], outs[2], outs[3], i, "data", mime]).clone();
        assert!(is_bin(&o(&eager, "0", "image/png"), &big));
        assert!(is_bin(&o(&eager, "1", "image/png"), &small));
        assert!(is_str(&o(&eager, "2", "image/svg+xml"), svg));
        // with it: stand-ins, the small ones inline (raster as bin, SVG as text)
        let lazy = server.clone().answer("open", json_to_mp(&json!([{ "path": path, "stand_ins": true }]))).await.unwrap();
        let st = o(&lazy, "0", "image/png");
        assert_eq!(at(&st, &["w"]).as_u64(), Some(640));
        assert_eq!(at(&st, &["h"]).as_u64(), Some(480));
        assert_eq!(at(&st, &["format"]).as_u64(), Some(1));
        assert_eq!(at(&st, &["bytes"]).as_u64(), Some(big.len() as u64));
        assert!(st.as_map().unwrap().iter().all(|(k, _)| k.as_str() != Some("inline")));
        assert!(is_bin(at(&o(&lazy, "1", "image/png"), &["inline"]), &small));
        assert!(is_str(at(&o(&lazy, "2", "image/svg+xml"), &["inline"]), svg));
        // output_bytes: the bytes the eager open sent, by place and by jnv_ref
        let sid = at(&lazy, &["session_id"]).as_str().unwrap().to_string();
        let jref = mp_to_json(at(&st, &["jnv_ref"]));
        let req = json!([{ "session_id": sid, "refs": [ ["c1", 1, "image/png"], jref, ["c1", 3, "image/svg+xml"], ["c1", 4, "image/png"] ] }]);
        let got = server.clone().answer("output_bytes", json_to_mp(&req)).await.unwrap();
        let items = at(&got, &["items"]).as_array().unwrap().clone();
        assert_eq!(items.len(), 4);
        assert!(is_bin(&items[0], &big) && is_bin(&items[1], &big));
        assert!(is_str(&items[2], svg));
        assert_eq!(items[3], Mp::Nil);
        // an unknown session is an error
        let err = server.clone().answer("output_bytes", json_to_mp(&json!([{ "session_id": "nope", "refs": [] }]))).await;
        assert!(format!("{:#}", err.unwrap_err()).contains("session not found"));
        // snapshot stays eager
        let snap = server.clone().dispatch("snapshot", json_to_mp(&json!([{ "session_id": sid }]))).await.unwrap();
        assert_eq!(snap["cells"][0]["outputs"][0]["data"]["image/png"], json!(B64.encode(&big)));
        let _ = std::fs::remove_file(path);
    }

    /// The plot fixture with a tEXt chunk of `pad` bytes after its header: a picture of its own, `pad` bytes bigger.
    fn big_png(tag: &str, pad: usize) -> Vec<u8> {
        let png = fixture_image("plot.png");
        let at = 8 + 8 + 13 + 4;
        let mut body = format!("Comment\0{tag}").into_bytes();
        body.resize(pad, b'x');
        let mut out = png[..at].to_vec();
        out.extend_from_slice(&(body.len() as u32).to_be_bytes());
        out.extend_from_slice(b"tEXt");
        out.extend_from_slice(&body);
        out.extend_from_slice(&[0, 0, 0, 0]);
        out.extend_from_slice(&png[at..]);
        out
    }

    /// A notebook of three cells of one PNG each: a display_data, one whose text ends in an escaped newline,
    /// an execute_result. The strings are the ones the notebook holds.
    fn nb_of_three_pngs(pngs: &[Vec<u8>]) -> (String, Vec<String>) {
        let texts = vec![B64.encode(&pngs[0]), B64.encode(&pngs[1]) + "\n", B64.encode(&pngs[2])];
        let out = |kind: &str, t: &str| match kind {
            "execute_result" => json!({ "output_type": "execute_result", "execution_count": 3, "metadata": {}, "data": { "image/png": t } }),
            _ => json!({ "output_type": "display_data", "metadata": {}, "data": { "image/png": t, "text/plain": "<F>" } }),
        };
        let cells: Vec<Json> = ["display_data", "display_data", "execute_result"]
            .iter()
            .enumerate()
            .map(|(i, k)| json!({ "cell_type": "code", "id": format!("c{}", i + 1), "metadata": {}, "source": "",
                                  "execution_count": i + 1, "outputs": [out(k, &texts[i])] }))
            .collect();
        (json!({ "cells": cells, "metadata": {}, "nbformat": 4, "nbformat_minor": 5 }).to_string(), texts)
    }

    /// Every image string of the model's first output of each cell.
    fn model_images(s: &Session) -> Vec<String> {
        let nb = s.notebook.read();
        nb.cells.iter().map(|c| c.outputs[0]["data"]["image/png"].as_str().unwrap().to_string()).collect()
    }

    fn request(msgid: u64, method: &str, params: Json) -> Mp {
        Mp::Array(vec![Mp::from(0u32), Mp::from(msgid), Mp::String(method.to_string().into()), Mp::Array(vec![json_to_mp_verbatim(&params)])])
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn the_open_answers_before_its_fill_and_no_reader_sees_a_token() {
        // three pictures of 3 MB or more of base64 each, so that the fill has something to copy
        let pngs: Vec<Vec<u8>> = (0..3).map(|i| big_png(&format!("p{i}"), 3_000_000 + i)).collect();
        let (text, texts) = nb_of_three_pngs(&pngs);
        assert!(texts.iter().all(|t| t.len() > 4_000_000));
        let path = std::env::temp_dir().join(format!("jnv-rpc-skim-{}.ipynb", std::process::id()));
        std::fs::write(&path, &text).unwrap();
        let server = Server::new();

        // open_now: the answer is delivered while the model is locked and still holds its tokens (the fill
        // runs after it), a reader that starts then waits for the fill and sees every string as the file has it
        let mut reader = None;
        let mut delivered = false;
        server.open_now(json!({ "path": path, "stand_ins": true }), |r| {
            let mp = r.expect("the open");
            delivered = true;
            let sid = at(&mp, &["session_id"]).as_str().unwrap().to_string();
            let s = server.sessions.get(&sid).expect("the session is visible when the answer goes").clone();
            assert!(s.notebook.try_read().is_none(), "the write lock is held until the fill ends");
            // the fill has not run: the first cell still holds its token (read through the lock's pointer: the
            // lock is held by this very call, so nothing else touches the model)
            // SAFETY: the write guard is held by open_now, on this thread, below this call; nothing writes meanwhile.
            let model = unsafe { &*s.notebook.data_ptr() };
            let tok = model.cells[0].outputs[0]["data"]["image/png"].as_str().unwrap();
            assert!(tok.starts_with('\u{0}') && tok.len() < 100, "the answer is delivered before the fill: {:.40}", tok);
            // the answer holds the three stand-ins and none of the bytes
            for (i, png) in pngs.iter().enumerate() {
                let st = at(&mp, &["snapshot", "cells", &i.to_string(), "outputs", "0", "data", "image/png"]);
                assert_eq!(at(st, &["w"]).as_u64(), Some(640));
                assert_eq!(at(st, &["h"]).as_u64(), Some(480));
                assert_eq!(at(st, &["jnv_ref", "cell_id"]).as_str(), Some(format!("c{}", i + 1).as_str()));
                assert!(at(st, &["bytes"]).as_u64().unwrap() >= png.len() as u64 - 2);
                assert!(st.as_map().unwrap().iter().all(|(k, _)| k.as_str() != Some("inline")));
            }
            let s2 = s.clone();
            reader = Some(std::thread::spawn(move || model_images(&s2)));
        });
        assert!(delivered, "the answer was delivered");
        assert_eq!(reader.unwrap().join().unwrap(), texts, "a reader after the answer sees the file's strings, no token");

        // through handle_message: an open request, and as soon as its response is read every kind of request
        // for the session, sent at once (each may arrive while the fill runs): output_bytes, snapshot, save,
        // save_as, a cell edit and a replace of the cells; each answers as it would long after the fill
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
        *server.out_tx.lock().await = Some(tx.clone());
        server.out.set(tx).unwrap();
        let refs = json!([["c1", 1, "image/png"], ["c2", 1, "image/png"], ["c3", 1, "image/png"]]);
        // what the file saves as, from a session of the whole parse
        let want_saved = std::env::temp_dir().join(format!("jnv-rpc-skim-want-{}.ipynb", std::process::id()));
        Session::open("w".into(), path.clone()).unwrap().save_to(&want_saved).unwrap();
        let want_saved = std::fs::read(&want_saved).unwrap();
        let saved_as = std::env::temp_dir().join(format!("jnv-rpc-skim-as-{}.ipynb", std::process::id()));
        for round in 0..12u64 {
            let (o, b, sn, sv, sa, ed, rp) = (100 + round, 200 + round, 300 + round, 400 + round, 500 + round, 600 + round, 700 + round);
            server.clone().handle_message(request(o, "open", json!({ "path": path, "stand_ins": true })), None).await.unwrap();
            let resp = rx.recv().await.unwrap();
            assert_eq!(at(&resp, &["1"]).as_u64(), Some(o));
            assert!(at(&resp, &["2"]).is_nil(), "{:?}", at(&resp, &["2"]));
            let sid = at(&resp, &["3", "session_id"]).as_str().unwrap().to_string();
            let sidj = json!(sid);
            let _ = std::fs::remove_file(&saved_as);
            for (id, method, params) in [
                (b, "output_bytes", json!({ "session_id": sidj, "refs": refs })),
                (sn, "snapshot", json!({ "session_id": sidj })),
                (sv, "save", json!({ "session_id": sidj })),
                (sa, "save_as", json!({ "session_id": sidj, "path": saved_as })),
                (ed, "update_cell_source", json!({ "session_id": sidj, "cell_id": "c1", "source": "" })),
                (rp, "replace_cells", json!({ "session_id": sidj, "cells": [
                    { "id": "c1", "cell_type": "code", "source": "" }, { "id": "c2", "cell_type": "code", "source": "" },
                    { "id": "c3", "cell_type": "code", "source": "" } ] })),
            ] {
                server.clone().handle_message(request(id, method, params), None).await.unwrap();
            }
            let mut got = std::collections::HashMap::new();
            while got.len() < 6 {
                let r = rx.recv().await.unwrap();
                got.insert(at(&r, &["1"]).as_u64().unwrap(), r);
            }
            for r in got.values() {
                assert!(at(r, &["2"]).is_nil(), "round {round}: {r:?}");
            }
            let items = at(&got[&b], &["3", "items"]).as_array().unwrap();
            assert_eq!(items.len(), 3);
            for (i, png) in pngs.iter().enumerate() {
                assert!(is_bin(&items[i], png), "round {round}: item {i} is the picture's bytes");
            }
            // the eager snapshot holds the file's strings (as bin, as every raster image goes)
            for (i, png) in pngs.iter().enumerate() {
                let m = at(&got[&sn], &["3", "cells", &i.to_string(), "outputs", "0", "data", "image/png"]);
                assert!(is_bin(m, png), "round {round}: the snapshot's picture {i}");
            }
            // a save, and a save as, write what the whole parse writes (the second's text with its newline kept)
            assert!(std::fs::read(&saved_as).unwrap() == want_saved, "round {round}: save_as");
            // and the model, once every request is done, holds the file's strings
            let s = server.sessions.get(&sid).unwrap().clone();
            assert_eq!(model_images(&s), texts, "round {round}");
        }
        let _ = std::fs::remove_file(&saved_as);
        // a failing open is the response's error, with the file named
        let bad = std::env::temp_dir().join(format!("jnv-rpc-skim-bad-{}.ipynb", std::process::id()));
        std::fs::write(&bad, b"{\"cells\": [ ").unwrap();
        server.clone().handle_message(request(900, "open", json!({ "path": bad, "stand_ins": true })), None).await.unwrap();
        let resp = rx.recv().await.unwrap();
        assert_eq!(at(&resp, &["1"]).as_u64(), Some(900));
        assert!(at(&resp, &["2"]).as_str().unwrap().contains("parse "), "{resp:?}");
        assert!(at(&resp, &["3"]).is_nil());
        let _ = std::fs::remove_file(bad);
        let _ = std::fs::remove_file(path);
    }

    #[tokio::test]
    async fn dispatch_reaches_kitty_write() {
        let tty = temp_tty("dispatch");
        let server = Server::new();
        server.clone().dispatch("kitty_attach", Mp::Array(vec![Mp::Map(vec![(Mp::from("tty"), Mp::from(tty.to_str().unwrap()))])])).await.unwrap();
        let r = server.clone().dispatch("kitty_write", write_params(Mp::Binary(b"hello".to_vec()))).await.unwrap();
        let got = std::fs::read(&tty).unwrap();
        let _ = std::fs::remove_file(&tty);
        assert_eq!(got, b"hello");
        assert_eq!(r["bytes"], json!(5));
    }

    // ------------------------------------------------- the restore meets the stand-ins (F36)

    /// A PNG of about 200 KiB: plot.png with a big tEXt chunk after its header (a picture of its own).
    fn png_200k() -> Vec<u8> {
        let plot = fixture_image("plot.png");
        let at = 8 + 8 + 13 + 4;
        let mut body = b"Comment\0".to_vec();
        body.extend((0..160 * 1024).map(|i| b'a' + (i % 26) as u8));
        let mut chunk = (body.len() as u32).to_be_bytes().to_vec();
        chunk.extend(b"tEXt");
        chunk.extend(&body);
        chunk.extend([0, 0, 0, 0]);
        let mut out = plot[..at].to_vec();
        out.extend(chunk);
        out.extend(&plot[at..]);
        out
    }

    const SVG4: &str = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"30\"><rect width=\"40\" height=\"30\" fill=\"#336699\"/></svg>";

    fn display_of(mime: &str, v: Json) -> Json {
        json!({ "output_type": "display_data", "metadata": {}, "data": { mime: v, "text/plain": "<F>" } })
    }

    /// The file of the cargo rounds: four code cells, a 200 KiB PNG, a PNG under 4096 bytes, an SVG and a
    /// PNG in list form (lines of 76 with their line ends), in the backend's own layout.
    fn f36_file() -> Json {
        let lines: Vec<Json> = B64
            .encode(fixture_image("plot.png"))
            .as_bytes()
            .chunks(76)
            .map(|c| Json::String(String::from_utf8(c.to_vec()).unwrap() + "\n"))
            .collect();
        let members = [
            display_of("image/png", json!(B64.encode(png_200k()) + "\n")),
            display_of("image/png", json!(B64.encode(fixture_image("pal.png")))),
            display_of("image/svg+xml", json!(SVG4)),
            display_of("image/png", Json::Array(lines)),
        ];
        let cells: Vec<Json> = members
            .into_iter()
            .enumerate()
            .map(|(i, o)| {
                json!({ "cell_type": "code", "id": format!("c{}", i + 1), "metadata": {}, "source": format!("show({i})"),
                        "execution_count": i + 1, "outputs": [o] })
            })
            .collect();
        json!({ "cells": cells, "metadata": { "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "python" } },
                "nbformat": 4, "nbformat_minor": 5 })
    }

    /// The file's text as the backend writes it.
    fn backend_text(v: &Json) -> String {
        let nb = crate::notebook::Notebook::from_value(v.clone()).unwrap();
        nb.to_json_pretty_with(nb.metadata.clone()).unwrap()
    }

    /// The editor's copy of a stand-in open of `file`: each image member as its stand-in (the small ones with
    /// `inline`), `file_index` the place each cell had. With `plain_small`, the small members as the editor
    /// holds them (no stand-in: the member's own text, as `Notebook:to_model` gives it to the backend).
    fn editor_model(path: &std::path::Path, file: &Json, plain_small: bool) -> Json {
        let cells: Vec<Json> = file["cells"]
            .as_array()
            .unwrap()
            .iter()
            .enumerate()
            .map(|(i, c)| {
                let id = c["id"].as_str().unwrap();
                let outs = c["outputs"].as_array().unwrap();
                let mut lazy = crate::notebook::lazy::lazy_outputs(id, outs);
                if plain_small {
                    for (o, f) in lazy.iter_mut().zip(outs) {
                        for (k, v) in o["data"].as_object_mut().unwrap().iter_mut() {
                            if v.get("inline").is_some() {
                                *v = f["data"][k].clone();
                            }
                        }
                    }
                }
                json!({ "id": id, "cell_type": "code", "source": c["source"], "execution_count": c["execution_count"],
                        "metadata": {}, "outputs": lazy, "file_index": i })
            })
            .collect();
        json!({ "path": path.to_string_lossy(), "nbformat": 4, "nbformat_minor": 5, "metadata": file["metadata"], "cells": cells })
    }

    /// The image member `mime` of every output of the session's cells, in order.
    fn session_members(server: &Server, sid: &str) -> Vec<Option<Json>> {
        let s = server.sessions.get(sid).unwrap().clone();
        let nb = s.notebook.read();
        nb.cells
            .iter()
            .flat_map(|c| c.outputs.iter())
            .map(|o| {
                let d = o.get("data")?;
                ["image/png", "image/svg+xml"].iter().find_map(|m| d.get(*m).cloned())
            })
            .collect()
    }

    fn file_members(file: &Json) -> Vec<Option<Json>> {
        file["cells"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|c| c["outputs"].as_array().cloned().unwrap_or_default())
            .map(|o| {
                let d = o.get("data")?.clone();
                ["image/png", "image/svg+xml"].iter().find_map(|m| d.get(*m).cloned())
            })
            .collect()
    }

    #[tokio::test]
    async fn restore_session_resolves_stand_ins_from_the_file() {
        let dir = std::env::temp_dir().join(format!("jnv-f36-{}-{}", std::process::id(), uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = f36_file();
        let path = dir.join("nb.ipynb");
        let text = backend_text(&file);
        std::fs::write(&path, &text).unwrap();
        let server = Server::new();
        let saved = |sid: &str, name: &str| -> String {
            let out = dir.join(name);
            server.sessions.get(sid).unwrap().clone().save_to(&out).unwrap();
            std::fs::read_to_string(&out).unwrap()
        };

        // (a) the file as opened: every member from the file (the small ones from inline, or as the editor
        // holds them), nothing unresolved, and the save is the file byte for byte
        for plain_small in [false, true] {
            let model = editor_model(&path, &file, plain_small);
            assert!(model.to_string().contains("jnv_ref"), "the model holds stand-ins");
            let res = server.restore_session(model).await.expect("restore_session takes stand-ins");
            let sid = res["session_id"].as_str().unwrap().to_string();
            assert!(res.get("unresolved").is_none(), "(a) {plain_small}: {res}");
            assert_eq!(session_members(&server, &sid), file_members(&file), "(a) {plain_small}: the members");
            assert!(saved(&sid, "a.ipynb") == text, "(a) {plain_small}: the save is not the file");
        }

        // (b) the file saved after a cell was inserted above, nbformat 4.4 with no ids: every member found by its sum
        let mut moved = file.clone();
        moved["nbformat_minor"] = json!(4);
        let cells = moved["cells"].as_array_mut().unwrap();
        for c in cells.iter_mut() {
            c.as_object_mut().unwrap().remove("id");
        }
        cells.insert(0, json!({ "cell_type": "code", "metadata": {}, "source": "new", "execution_count": null, "outputs": [] }));
        let moved_text = serde_json::to_string_pretty(&moved).unwrap() + "\n";
        std::fs::write(&path, &moved_text).unwrap();
        let res = server.restore_session(editor_model(&path, &file, false)).await.unwrap();
        let sid = res["session_id"].as_str().unwrap().to_string();
        assert!(res.get("unresolved").is_none(), "(b): {res}");
        // (the inserted cell has no outputs: the file's members are the four of the old cells)
        let want: Vec<Option<Json>> = file_members(&moved);
        assert_eq!(want.len(), 4, "(b): the moved file's members");
        let got = session_members(&server, &sid);
        for (i, (g, w)) in got.iter().zip(&want).enumerate() {
            let same = match (g, w) {
                (Some(g), Some(w)) => crate::notebook::lazy::text_parts(g).map(|p| p.concat()) == crate::notebook::lazy::text_parts(w).map(|p| p.concat()),
                _ => false,
            };
            assert!(same, "(b) member {i}: {g:?}");
        }

        // (c) the 200 KiB PNG's output gone from the file: its place unresolved, its member gone from the
        // session; the small one from inline; the rest from the file
        let mut gone = file.clone();
        gone["cells"][0]["outputs"] = json!([]);
        let gone_text = backend_text(&gone);
        std::fs::write(&path, &gone_text).unwrap();
        let res = server.restore_session(editor_model(&path, &file, false)).await.unwrap();
        let sid = res["session_id"].as_str().unwrap().to_string();
        assert_eq!(res["unresolved"], json!([{ "cell_id": "c1", "index": 1, "mime": "image/png" }]), "(c): {res}");
        let got = session_members(&server, &sid);
        let want = file_members(&file);
        assert_eq!(got[0], None, "(c): the unresolved member is removed");
        assert_eq!(&got[1..], &want[1..], "(c): the others");

        // (d) a pasted copy of cell 1's outputs in a cell of its own: resolved from cell 1's place
        std::fs::write(&path, &text).unwrap();
        let mut model = editor_model(&path, &file, false);
        let copy = model["cells"][0].clone();
        let mut paste = copy.clone();
        paste["id"] = json!("p1");
        paste.as_object_mut().unwrap().remove("file_index");
        model["cells"].as_array_mut().unwrap().push(paste);
        let res = server.restore_session(model).await.unwrap();
        let sid = res["session_id"].as_str().unwrap().to_string();
        assert!(res.get("unresolved").is_none(), "(d): {res}");
        let got = session_members(&server, &sid);
        assert_eq!(got.last().unwrap(), &file_members(&file)[0], "(d): the pasted copy's member");
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    /// Deterministic bytes from a small generator, so a frame cut or shifted
    /// anywhere reads wrong.
    fn bytes(seed: u32, n: usize) -> Vec<u8> {
        let mut x = seed.wrapping_mul(2_654_435_761).wrapping_add(1);
        (0..n)
            .map(|_| {
                x = x.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                (x >> 24) as u8
            })
            .collect()
    }

    fn framed(payloads: &[Vec<u8>]) -> Vec<u8> {
        let mut out = Vec::new();
        for p in payloads {
            out.extend_from_slice(&(p.len() as u32).to_be_bytes());
            out.extend_from_slice(p);
        }
        out
    }

    /// The payloads a new reader gives when `stream` is pushed in pieces cut at
    /// `cuts` (ascending offsets), draining after every piece as the stdin
    /// loop does. Panics when bytes are left over.
    fn read_cut(stream: &[u8], cuts: &[usize]) -> Vec<Vec<u8>> {
        let mut r = FrameReader::new();
        let mut got = Vec::new();
        let mut at = 0;
        for &cut in cuts.iter().chain(std::iter::once(&stream.len())) {
            r.push(&stream[at..cut]);
            at = cut;
            while let Some(p) = r.next() {
                got.push(p);
            }
        }
        assert!(r.next().is_none(), "a frame out of nothing");
        got
    }

    fn read_chunks(stream: &[u8], chunk: usize) -> Vec<Vec<u8>> {
        let mut r = FrameReader::new();
        let mut got = Vec::new();
        for piece in stream.chunks(chunk) {
            r.push(piece);
            while let Some(p) = r.next() {
                got.push(p);
            }
        }
        assert!(r.next().is_none(), "a frame out of nothing");
        got
    }

    fn payloads() -> Vec<Vec<u8>> {
        // empty, one byte, a typical message, a big output, a notebook-sized frame
        [0usize, 1, 120, 70 * 1024, 3 << 20]
            .iter()
            .enumerate()
            .map(|(i, &n)| bytes(i as u32, n))
            .collect()
    }

    #[test]
    fn frame_reader_reads_any_chunking() {
        let want = payloads();
        let stream = framed(&want);
        for chunk in [1usize, 4096, 64 * 1024, 1 << 20] {
            assert_eq!(read_chunks(&stream, chunk), want, "chunk of {chunk} B");
        }
        // The big frame first, then the small ones: the buffer it grew is
        // reused for frames that are a few bytes.
        let mut big_first = want.clone();
        big_first.reverse();
        let reversed = framed(&big_first);
        for chunk in [1usize, 4096, 64 * 1024, 1 << 20] {
            assert_eq!(read_chunks(&reversed, chunk), big_first, "reversed, chunk of {chunk} B");
        }
        // Every cut at and around each frame's header (before it, inside its
        // four bytes, just after it), so a header split across two reads is
        // met with frames already consumed in the same buffer.
        let mut boundary = 0;
        let mut starts = vec![0usize];
        for p in &want {
            boundary += 4 + p.len();
            starts.push(boundary);
        }
        for &b in &starts {
            for cut in b.saturating_sub(1)..=b + 5 {
                if cut == 0 || cut >= stream.len() {
                    continue;
                }
                assert_eq!(read_cut(&stream, &[cut]), want, "one cut at {cut} (header at {b})");
            }
        }
        // Frames of one message pushed whole, back to back, and a frame whose
        // header arrives with the tail of the one before.
        let small: Vec<Vec<u8>> = (0..50u32).map(|i| bytes(100 + i, (i % 7) as usize * 40)).collect();
        let s = framed(&small);
        assert_eq!(read_cut(&s, &[]), small);
        let cuts: Vec<usize> = (1..s.len()).step_by(13).collect();
        assert_eq!(read_cut(&s, &cuts), small);
    }

    /// The payload of frame `i` of `len` bytes: its index, then a fill.
    fn numbered(i: usize, len: usize) -> Vec<u8> {
        let mut p = vec![(i % 251) as u8; len];
        let head = len.min(4);
        p[..head].copy_from_slice(&(i as u32).to_le_bytes()[..head]);
        p
    }

    /// Pushes `count` frames of `len` bytes in reads of `chunk` bytes and
    /// checks every payload, that no more than twice the bytes read were moved
    /// inside the reader and that what was consumed does not pile up.
    fn check_moved(len: usize, count: usize, chunk: usize) {
        let mut stream = Vec::with_capacity(count * (len + 4));
        for i in 0..count {
            stream.extend_from_slice(&(len as u32).to_be_bytes());
            stream.extend_from_slice(&numbered(i, len));
        }
        let mut r = FrameReader::new();
        let mut frames = 0usize;
        let mut fed = 0usize;
        for piece in stream.chunks(chunk) {
            r.push(piece);
            fed += piece.len();
            while let Some(p) = r.next() {
                assert!(p == numbered(frames, len), "frame {frames} of {len} B differs");
                frames += 1;
            }
            // what was consumed is dropped once it passes half of what is held
            let waiting = fed - frames * (len + 4);
            assert!(
                r.held() <= 2 * waiting,
                "{count} frames of {len} B in reads of {chunk} B: {} B held for {waiting} B waiting",
                r.held()
            );
            assert!(
                r.moved() <= 2 * fed,
                "{count} frames of {len} B in reads of {chunk} B: {} B moved for {fed} B read",
                r.moved()
            );
        }
        assert_eq!(frames, count, "{count} frames of {len} B in reads of {chunk} B");
        assert!(r.next().is_none());
    }

    #[test]
    fn frame_reader_moves_each_byte_at_most_twice() {
        // The plan's case: a long run of small frames, as a burst of widget
        // updates or cell sources is, in reads of 64 KiB and 1 MiB.
        for chunk in [64 * 1024, 1 << 20] {
            check_moved(120, 100_000, chunk);
        }
        // Frames of every other size in reads smaller, equal and larger.
        for (len, count) in [(1usize, 50_000usize), (120, 100_000), (70 * 1024, 200), (3 << 20, 4)] {
            for chunk in [4096, 64 * 1024, 1 << 20] {
                check_moved(len, count, chunk);
            }
        }
    }

    fn request(msgid: u64, method: &str) -> Mp {
        Mp::Array(vec![
            Mp::from(0u32),
            Mp::from(msgid),
            Mp::String(method.into()),
            Mp::Array(vec![]),
        ])
    }

    /// A request with one params object, as the editor sends it.
    fn request_with(msgid: u64, method: &str, params: Json) -> Mp {
        Mp::Array(vec![
            Mp::from(0u32),
            Mp::from(msgid),
            Mp::String(method.into()),
            Mp::Array(vec![json_to_mp(&params)]),
        ])
    }

    /// Waits up to one second for the next frame the server sends.
    async fn next_frame(rx: &mut tokio::sync::mpsc::UnboundedReceiver<Mp>) -> Mp {
        tokio::time::timeout(Duration::from_secs(1), rx.recv())
            .await
            .expect("no reply within 1 s")
            .expect("the reply channel closed")
    }

    /// A server whose replies the test reads, with one session per name, each
    /// made by Session::open on a path that does not exist (one empty code cell).
    async fn line_server(
        names: &[&str],
    ) -> (Arc<Server>, tokio::sync::mpsc::UnboundedReceiver<Mp>, Vec<Arc<Session>>) {
        let server = Server::new();
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
        *server.out_tx.lock().await = Some(tx.clone());
        let _ = server.out.set(tx);
        let mut sessions = Vec::new();
        for name in names {
            let s = Session::open((*name).into(), PathBuf::from(format!("jupynvim-line-test-{name}-no-such.ipynb")))
                .expect("a session opens on a path that does not exist");
            server.sessions.insert((*name).to_string(), s.clone());
            sessions.push(s);
        }
        (server, rx, sessions)
    }

    fn reply_id(reply: &Mp) -> u64 {
        reply.as_array().expect("a reply array")[1].as_u64().expect("a reply id")
    }

    /// The error text of a reply, None for a good one.
    fn reply_error(reply: &Mp) -> Option<String> {
        reply.as_array().expect("a reply array")[2].as_str().map(|s| s.to_string())
    }

    /// True when no frame comes within `ms` milliseconds.
    async fn quiet_for(rx: &mut tokio::sync::mpsc::UnboundedReceiver<Mp>, ms: u64) -> bool {
        tokio::time::timeout(Duration::from_millis(ms), rx.recv()).await.is_err()
    }

    fn update(msgid: u64, sid: &str, cell: &str, source: &str) -> Mp {
        request_with(msgid, "update_cell_source", json!({ "session_id": sid, "cell_id": cell, "source": source }))
    }

    /// The calls of one session are taken in the order they arrive. The
    /// backend gives each request its own task, so without the session's line
    /// a batch of calls written in order is applied and answered in any order.
    #[test]
    fn doc_calls_of_a_session_keep_their_order() {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let (server, mut rx, sessions) = line_server(&["s"]).await;
                let session = sessions[0].clone();
                let cell = session.notebook.read().cells[0].id.clone();
                let n = 2000u64;
                // The output channel's gate is held while the frames are taken,
                // so no reply can be queued. The first call is applied and then
                // waits at the gate with its place; the next call starts only
                // when the reply of the one before it is queued, so nothing
                // after the first is applied while the gate is shut.
                let gate = server.out_tx.lock().await;
                let t0 = std::time::Instant::now();
                let reader_server = server.clone();
                let reader_cell = cell.clone();
                // The reader takes every place at once: it never waits for a call.
                let reader = tokio::task::spawn_blocking(move || {
                    for i in 1..=n {
                        reader_server.take_frame(update(i, "s", &reader_cell, &i.to_string()));
                    }
                    t0.elapsed()
                });
                let took = tokio::time::timeout(Duration::from_secs(5), reader)
                    .await
                    .expect("the reader waited for a call while it took its places")
                    .unwrap();
                assert!(took < Duration::from_millis(500), "taking {n} places took {took:?}");
                let waited = std::time::Instant::now();
                while session.notebook.read().cells[0].source.is_empty() && waited.elapsed() < Duration::from_secs(5) {
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
                let applied = session.notebook.read().cells[0].source.clone();
                assert_eq!(
                    applied, "1",
                    "a call started before the reply of the call ahead of it was queued (its place was given away early)"
                );
                drop(gate);
                let opened = std::time::Instant::now();
                let mut got = Vec::new();
                for _ in 1..=n {
                    let reply = next_frame(&mut rx).await;
                    assert_eq!(reply_error(&reply), None, "{reply:?}");
                    got.push(reply_id(&reply));
                }
                let elapsed = opened.elapsed();
                let first_swap = got.windows(2).position(|w| w[1] < w[0]);
                assert_eq!(first_swap, None, "reply ids went down at {first_swap:?}: {:?}", &got[..20.min(got.len())]);
                let src = session.notebook.read().cells[0].source.clone();
                assert_eq!(src, n.to_string(), "the last call's source did not stay");
                // Taking a place is one lookup and one channel on the reader.
                println!("{n} places taken by the reader in {took:?}; {n} ordered calls answered in {elapsed:?} once the gate opened");
                assert!(elapsed < Duration::from_millis(1000), "{n} ordered calls took {elapsed:?}");
            });
    }

    /// A call waits for the calls ahead of it in its own line, and nothing
    /// else waits: not another session, not a call outside the lines.
    #[test]
    fn a_call_waits_for_its_turn_and_no_other_call_does() {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let (server, mut rx, sessions) = line_server(&["a", "b"]).await;
                let cell_a = sessions[0].notebook.read().cells[0].id.clone();
                let cell_b = sessions[1].notebook.read().cells[0].id.clone();
                // Session a's document line is busy with an earlier call.
                let held = sessions[0].doc_line.take();
                server.take_frame(update(1, "a", &cell_a, "waits"));
                server.take_frame(update(2, "b", &cell_b, "free"));
                server.take_frame(request_with(3, "interrupt_kernel", json!({ "session_id": "a" })));
                server.take_frame(request(4, "ping"));
                let mut ids = Vec::new();
                for _ in 0..3 {
                    ids.push(reply_id(&next_frame(&mut rx).await));
                }
                ids.sort();
                assert_eq!(ids, vec![2, 3, 4], "another session and the calls outside the lines wait for nothing");
                assert!(quiet_for(&mut rx, 100).await, "the call behind the held turn was answered");
                assert_eq!(sessions[0].notebook.read().cells[0].source, "", "the call behind the held turn was applied");
                drop(held);
                let reply = next_frame(&mut rx).await;
                assert_eq!(reply_id(&reply), 1, "{reply:?}");
                assert_eq!(reply_error(&reply), None, "{reply:?}");
                assert_eq!(sessions[0].notebook.read().cells[0].source, "waits");
            });
    }

    /// A handler that panics is answered with its error and gives its turn to
    /// the next call of the line: the place is released however the call ends.
    #[test]
    fn a_call_that_panics_gives_its_turn_to_the_next() {
        // The panic hook is process-wide: take the lock the hook tests use.
        let _lock = crate::TEST_PANIC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let (server, mut rx, sessions) = line_server(&["s"]).await;
                let cell = sessions[0].notebook.read().cells[0].id.clone();
                server.take_frame(request_with(
                    1,
                    "update_cell_source",
                    json!({ "session_id": "s", "cell_id": cell, "source": "never", "__test_panic": true }),
                ));
                server.take_frame(update(2, "s", &cell, "after the panic"));
                let first = next_frame(&mut rx).await;
                assert_eq!(reply_id(&first), 1, "{first:?}");
                let err = reply_error(&first).expect("the call that panicked is answered with an error");
                assert!(err.contains("internal error in update_cell_source"), "{err}");
                let second = next_frame(&mut rx).await;
                assert_eq!(reply_id(&second), 2, "{second:?}");
                assert_eq!(reply_error(&second), None, "{second:?}");
                assert_eq!(sessions[0].notebook.read().cells[0].source, "after the panic");
            });
    }

    /// A frame with no usable message id gets no task: handle_message refuses
    /// it. It must take no place either, since a place given up at once lets
    /// the next call of the line past the call ahead of it.
    #[test]
    fn a_frame_without_a_message_id_takes_no_place() {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let (server, mut rx, sessions) = line_server(&["s"]).await;
                let cell = sessions[0].notebook.read().cells[0].id.clone();
                // The call ahead is still running.
                let held = sessions[0].doc_line.take();
                let mut bad = update(1, "s", &cell, "never");
                if let Mp::Array(frame) = &mut bad {
                    frame[1] = Mp::String("not a number".into());
                }
                server.take_frame(bad);
                server.take_frame(update(2, "s", &cell, "waits"));
                assert!(quiet_for(&mut rx, 100).await, "a call went past the call ahead of it");
                assert_eq!(sessions[0].notebook.read().cells[0].source, "", "a call went past the call ahead of it");
                drop(held);
                let reply = next_frame(&mut rx).await;
                assert_eq!(reply_id(&reply), 2, "{reply:?}");
                assert_eq!(reply_error(&reply), None, "{reply:?}");
                assert_eq!(sessions[0].notebook.read().cells[0].source, "waits");
            });
    }

    /// An execute waits on the session's kernel while a kernel is replaced (up
    /// to 5 s in Kernel::kill). Runs are their own line, so a save or an edit
    /// of the same session never waits behind that; the runs keep their order.
    #[test]
    fn an_execute_waiting_for_the_kernel_leaves_the_document_line_free() {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let (server, mut rx, sessions) = line_server(&["s"]).await;
                let session = sessions[0].clone();
                let cell = session.notebook.read().cells[0].id.clone();
                let guard = session.kernel.write().await;
                let run = |id: u64| request_with(id, "execute", json!({ "session_id": "s", "cell_id": cell }));
                server.take_frame(run(1));
                server.take_frame(run(2));
                server.take_frame(update(3, "s", &cell, "edited while the kernel is busy"));
                let reply = next_frame(&mut rx).await;
                assert_eq!(reply_id(&reply), 3, "the document line waited for the kernel: {reply:?}");
                assert_eq!(reply_error(&reply), None, "{reply:?}");
                assert!(quiet_for(&mut rx, 100).await, "an execute was answered while the kernel was held");
                drop(guard);
                for want in [1u64, 2] {
                    let reply = next_frame(&mut rx).await;
                    assert_eq!(reply_id(&reply), want, "the runs went out of order: {reply:?}");
                    assert_eq!(reply_error(&reply).as_deref(), Some("kernel not started"), "{reply:?}");
                }
            });
    }

    /// A script's run (execute_code) keeps its place among the session's
    /// runs: it waits for the execute ahead of it, as a cell's run does, and
    /// never for the document line.
    #[test]
    fn a_script_run_takes_its_place_in_the_run_line() {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let (server, _rx, _sessions) = line_server(&["s"]).await;
                let first = server
                    .turn_of(&request_with(1, "execute", json!({ "session_id": "s", "cell_id": "c" })))
                    .expect("an execute takes a place in the run line");
                let mut script = server
                    .turn_of(&request_with(2, "execute_code", json!({ "session_id": "s", "code": "1", "exec_id": "e" })))
                    .expect("a script's run takes no place in the run line");
                let mut edit = server.turn_of(&update(3, "s", "c", "x")).expect("an edit takes a place in the document line");
                tokio::time::timeout(Duration::from_millis(500), edit.arrive())
                    .await
                    .expect("the document line waited for a run");
                assert!(
                    tokio::time::timeout(Duration::from_millis(100), script.arrive()).await.is_err(),
                    "the script's run started before the execute ahead of it was done"
                );
                drop(first);
                tokio::time::timeout(Duration::from_secs(1), script.arrive())
                    .await
                    .expect("the script's run did not start once the execute ahead of it was done");
            });
    }

    #[test]
    fn a_panicking_request_gets_an_error_reply() {
        // The panic hook is process-wide: take the lock the hook tests use.
        let _lock = crate::TEST_PANIC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let server = Server::new();
                let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
                *server.out_tx.lock().await = Some(tx);

                server.clone().handle_message(request(7, "__test_panic"), None).await.unwrap();
                let reply = next_frame(&mut rx).await;
                let arr = reply.as_array().expect("a reply array").clone();
                assert_eq!(arr.len(), 4, "{arr:?}");
                assert_eq!(arr[0].as_u64(), Some(1), "{arr:?}");
                assert_eq!(arr[1].as_u64(), Some(7), "{arr:?}");
                assert!(arr[3].is_nil(), "{arr:?}");
                let err = arr[2].as_str().expect("an error string");
                assert!(err.contains("internal error in __test_panic"), "{err}");
                assert!(err.contains("boom-dispatch-test"), "{err}");
                assert!(err.contains("core.log"), "{err}");

                // The server keeps serving after the panic.
                server.clone().handle_message(request(8, "ping"), None).await.unwrap();
                let reply = next_frame(&mut rx).await;
                let arr = reply.as_array().expect("a reply array").clone();
                assert_eq!(arr[1].as_u64(), Some(8), "{arr:?}");
                assert!(arr[2].is_nil(), "{arr:?}");
                assert_eq!(arr[3].as_str(), Some("pong"), "{arr:?}");
            });
    }

    /// The reader's own step: a widget handler that panics gets its error
    /// reply, and the next frames are served, the widget path and the task path.
    #[test]
    fn a_panicking_widget_request_gets_an_error_reply() {
        // The panic hook is process-wide: take the lock the hook tests use.
        let _lock = crate::TEST_PANIC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let server = Server::new();
                let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
                *server.out_tx.lock().await = Some(tx.clone());
                let _ = server.out.set(tx);

                server.take_frame(request_with(7, "widget_update", json!({ "__test_panic": true })));
                let reply = next_frame(&mut rx).await;
                let arr = reply.as_array().expect("a reply array").clone();
                assert_eq!(arr.len(), 4, "{arr:?}");
                assert_eq!(arr[0].as_u64(), Some(1), "{arr:?}");
                assert_eq!(arr[1].as_u64(), Some(7), "{arr:?}");
                assert!(arr[3].is_nil(), "{arr:?}");
                let err = arr[2].as_str().expect("an error string");
                assert!(err.contains("internal error in widget_update"), "{err}");
                assert!(err.contains("boom-widget-test"), "{err}");
                assert!(err.contains("core.log"), "{err}");

                // the same for the other widget method, by its own name
                server.take_frame(request_with(8, "widget_custom", json!({ "__test_panic": true })));
                let reply = next_frame(&mut rx).await;
                let arr = reply.as_array().expect("a reply array").clone();
                assert_eq!(arr[1].as_u64(), Some(8), "{arr:?}");
                let err = arr[2].as_str().expect("an error string");
                assert!(err.contains("internal error in widget_custom"), "{err}");

                // a notification has no reply, and takes nothing down either
                server.take_frame(Mp::Array(vec![
                    Mp::from(2u32),
                    Mp::String("widget_update".into()),
                    Mp::Array(vec![json_to_mp(&json!({ "__test_panic": true }))]),
                ]));

                // The next frames are served: one on the task path, one on the
                // widget path, which answers that the session is unknown.
                server.take_frame(request(9, "ping"));
                let reply = next_frame(&mut rx).await;
                let arr = reply.as_array().expect("a reply array").clone();
                assert_eq!(arr[1].as_u64(), Some(9), "{arr:?}");
                assert!(arr[2].is_nil(), "{arr:?}");
                assert_eq!(arr[3].as_str(), Some("pong"), "{arr:?}");
                server.take_frame(request_with(10, "widget_update", json!({ "session_id": "none" })));
                let reply = next_frame(&mut rx).await;
                let arr = reply.as_array().expect("a reply array").clone();
                assert_eq!(arr[1].as_u64(), Some(10), "{arr:?}");
                assert!(!arr[2].is_nil(), "{arr:?}");
            });
    }

    /// restore_session builds the session from the editor's cells,
    /// outputs and notebook metadata, not from the file at the same path. The
    /// file is not touched by the restore; the snapshot and the save hold the
    /// editor's cell and metadata values and nothing of the file's: a key only
    /// the editor has is there, a key both have holds the editor's value, a key
    /// only the file has is gone.
    #[test]
    fn restore_session_rpc_takes_the_editors_cells_over_the_file() {
        let path = std::env::temp_dir().join(format!(
            "jupynvim-restore-rpc-{}-{}.ipynb",
            std::process::id(),
            uuid::Uuid::new_v4()
        ));
        let on_disk = r#"{"cells":[{"cell_type":"code","id":"disk","metadata":{},"source":"from the disk","execution_count":1,"outputs":[{"output_type":"stream","name":"stdout","text":"disk out\n"}]}],"metadata":{"language_info":{"name":"python","version":"3.11.4"},"origin":"disk","disk_only":true},"nbformat":4,"nbformat_minor":5}"#;
        std::fs::write(&path, on_disk).unwrap();
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap()
                .block_on(async {
                    let server = Server::new();
                    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Mp>();
                    *server.out_tx.lock().await = Some(tx);

                    // A reply as (error, result) for the request just sent.
                    async fn reply_of(
                        rx: &mut tokio::sync::mpsc::UnboundedReceiver<Mp>,
                        msgid: u64,
                    ) -> (Json, Json) {
                        let reply = next_frame(rx).await;
                        let arr = reply.as_array().expect("a reply array").clone();
                        assert_eq!(arr.len(), 4, "{arr:?}");
                        assert_eq!(arr[0].as_u64(), Some(1), "{arr:?}");
                        assert_eq!(arr[1].as_u64(), Some(msgid), "{arr:?}");
                        (mp_to_json(&arr[2]), mp_to_json(&arr[3]))
                    }

                    // the editor's notebook metadata: one value changed from
                    // the file's (nested and top level), one key added, the
                    // file's disk_only key removed
                    let editor_meta = json!({
                        "language_info": {"name": "python", "version": "3.12.1"},
                        "origin": "editor",
                        "editor_only": "set in the editor",
                    });
                    let payload = json!({
                        "path": path.to_string_lossy(),
                        "nbformat": 4,
                        "nbformat_minor": 5,
                        "metadata": editor_meta.clone(),
                        "cells": [{
                            "id": "editor",
                            "cell_type": "code",
                            "source": "from the editor",
                            "metadata": {},
                            "execution_count": 1,
                            "outputs": [{"output_type": "stream", "name": "stdout", "text": "editor out\n"}],
                        }],
                    });
                    server.clone().handle_message(request_with(1, "restore_session", payload), None).await.unwrap();
                    let (err, res) = reply_of(&mut rx, 1).await;
                    assert!(err.is_null(), "restore_session failed: {err}");
                    let sid = res["session_id"].as_str().expect("a session_id").to_string();
                    assert!(!sid.is_empty(), "{res}");
                    assert_eq!(res["ids"], json!(["editor"]), "{res}");
                    assert_eq!(
                        std::fs::read_to_string(&path).unwrap(),
                        on_disk,
                        "the restore changed the file"
                    );

                    server
                        .clone()
                        .handle_message(request_with(2, "snapshot", json!({ "session_id": sid })), None)
                        .await
                        .unwrap();
                    let (err, snap) = reply_of(&mut rx, 2).await;
                    assert!(err.is_null(), "snapshot failed: {err}");
                    let cells = snap["cells"].as_array().expect("cells");
                    assert_eq!(cells.len(), 1, "{snap}");
                    assert_eq!(cells[0]["id"], "editor", "{snap}");
                    assert_eq!(cells[0]["source"], "from the editor", "{snap}");
                    assert_eq!(cells[0]["outputs"][0]["text"], "editor out\n", "{snap}");
                    let snapshot_text = snap.to_string();
                    assert!(!snapshot_text.contains("from the disk"), "{snapshot_text}");
                    assert!(!snapshot_text.contains("disk out"), "{snapshot_text}");
                    let meta = &snap["metadata"];
                    assert_eq!(meta["language_info"]["version"], "3.12.1", "{snap}");
                    assert_eq!(meta["origin"], "editor", "{snap}");
                    assert_eq!(meta["editor_only"], "set in the editor", "{snap}");
                    assert!(meta.get("disk_only").is_none(), "{snap}");
                    assert_eq!(meta, &editor_meta, "the snapshot's metadata is not the editor's");

                    server
                        .clone()
                        .handle_message(request_with(3, "save", json!({ "session_id": sid })), None)
                        .await
                        .unwrap();
                    let (err, _) = reply_of(&mut rx, 3).await;
                    assert!(err.is_null(), "save failed: {err}");
                    let saved = std::fs::read_to_string(&path).unwrap();
                    let doc: Json = serde_json::from_str(&saved).unwrap();
                    let cells = doc["cells"].as_array().expect("cells in the saved file");
                    assert_eq!(cells.len(), 1, "{saved}");
                    assert_eq!(cells[0]["id"], "editor", "{saved}");
                    // the file holds a source as a list of lines
                    assert_eq!(cells[0]["source"], json!(["from the editor"]), "{saved}");
                    assert!(saved.contains("editor out"), "{saved}");
                    assert!(!saved.contains("from the disk"), "{saved}");
                    assert!(!saved.contains("disk out"), "{saved}");
                    let meta = &doc["metadata"];
                    assert_eq!(meta["language_info"]["version"], "3.12.1", "{saved}");
                    assert_eq!(meta["origin"], "editor", "{saved}");
                    assert_eq!(meta["editor_only"], "set in the editor", "{saved}");
                    assert!(meta.get("disk_only").is_none(), "{saved}");
                    assert_eq!(meta, &editor_meta, "the saved metadata is not the editor's");
                });
        }));
        let _ = std::fs::remove_file(&path);
        if let Err(e) = outcome {
            std::panic::resume_unwind(e);
        }
    }
}

/// The text of `docs/PROTOCOL.md`: one row per method, notification and event
/// kind, each written from the code that serves it. `protocol_doc.rs` renders
/// the tables into the doc and checks them against this file's dispatcher, the
/// handlers and every `notify` of the backend, so a method, a param, a
/// notification or a kind added without its row fails `cargo test`. Test-only:
/// none of it is in the binary.
#[cfg(test)]
pub(crate) mod table {
    /// One param of a method, or one field of a notification or an event kind.
    /// `ty` is one of string, integer, number, boolean, map, array, binary, any.
    #[derive(Clone, Copy)]
    pub struct Field {
        pub name: &'static str,
        pub ty: &'static str,
        pub required: bool,
        pub doc: &'static str,
    }

    #[derive(Clone, Copy)]
    pub struct MethodDoc {
        pub name: &'static str,
        pub group: &'static str,
        pub doc: &'static str,
        pub params: &'static [Field],
        pub result: &'static str,
    }

    /// One value of the `kind` of a notification's event.
    #[derive(Clone, Copy)]
    pub struct KindDoc {
        pub kind: &'static str,
        pub doc: &'static str,
        pub fields: &'static [Field],
    }

    #[derive(Clone, Copy)]
    pub struct NoteDoc {
        pub name: &'static str,
        pub doc: &'static str,
        pub fields: &'static [Field],
        pub kinds: &'static [KindDoc],
    }

    /// The groups of the doc, in the order it lists them.
    pub const GROUPS: &[&str] = &[
        "Connection",
        "Notebooks",
        "Kernels",
        "Execution",
        "Widgets",
        "Graphics",
        "Files",
        "Processes",
        "Search",
        "Language servers",
    ];

    const fn req(name: &'static str, ty: &'static str, doc: &'static str) -> Field {
        Field { name, ty, required: true, doc }
    }

    const fn opt(name: &'static str, ty: &'static str, doc: &'static str) -> Field {
        Field { name, ty, required: false, doc }
    }

    const fn method(group: &'static str, name: &'static str, doc: &'static str, params: &'static [Field], result: &'static str) -> MethodDoc {
        MethodDoc { name, group, doc, params, result }
    }

    const fn kind(kind: &'static str, doc: &'static str, fields: &'static [Field]) -> KindDoc {
        KindDoc { kind, doc, fields }
    }

    const SESSION: Field = req("session_id", "string", "The session: the `session_id` that `open` or `kernel_open` returned.");
    const CELL: Field = req("cell_id", "string", "The cell's id, as in the snapshot's `cells`.");
    const OK: &str = "A map with `ok` (true).";
    const PIDF: Field = req("pid", "integer", "The process: the `pid` that `proc_spawn` returned (the backend's own number, not the operating system's).");
    const IMAGE: Field = req("image_id", "integer", "The terminal image id, chosen by the frontend.");
    const COLS: Field = req("cols", "integer", "Width in terminal cells.");
    const ROWS: Field = req("rows", "integer", "Height in terminal cells.");
    const PNG: Field = req("png_b64", "string", "The PNG file, base64.");
    const KITTY_RESULT: &str = "A map. In local mode the escape sequence has been written to the terminal and the map holds `image_id` for the two transmit methods and nothing for the others. In remote mode the map also holds `escape_b64` (string): the escape sequence, base64, for the frontend to write to its own terminal. The error `kitty_attach not called` answers a call made before `kitty_attach`.";
    const SEARCH_ARGS: &[Field] = &[
        req("path", "string", "The directory to search (a leading `~/` is the backend user's home)."),
        req("pattern", "string", "The regular expression (Rust `regex` syntax), matched against each line. An invalid one is the error `bad regex: ...`."),
        opt("max", "integer", "Stop after this many matches. Default 2000 for `search`, 1000 for `search_stream`."),
        opt("case_sensitive", "boolean", "Match case. Default false."),
        opt("fixed_string", "boolean", "Take `pattern` as plain text, not a regular expression. Default false."),
        opt("hidden", "boolean", "Also search hidden files and directories. Default false."),
        opt("excludes", "array", "File and directory names (strings) to skip wherever they occur."),
    ];
    const STREAM_ARGS: &[Field] = &[
        req("path", "string", "The directory to search (a leading `~/` is the backend user's home)."),
        opt("sid", "integer", "The search's id, chosen by the frontend and echoed in every `search_event`. Default 0."),
        req("pattern", "string", "The regular expression (Rust `regex` syntax), matched against each line. An invalid one is the error `bad regex: ...`."),
        opt("max", "integer", "Stop after this many matches. Default 1000."),
        opt("case_sensitive", "boolean", "Match case. Default false."),
        opt("fixed_string", "boolean", "Take `pattern` as plain text, not a regular expression. Default false."),
        opt("hidden", "boolean", "Also search hidden files and directories. Default false."),
        opt("excludes", "array", "File and directory names (strings) to skip wherever they occur."),
    ];

    pub const TRANSPORT: &str = "`jupynvim-core` speaks msgpack-RPC on its standard input and output. A frontend starts the process and exchanges messages with it on those two streams; for a remote backend the same bytes travel through the ssh session. Nothing else is written to stdout: the backend's log goes to `core.log`.

- Framing: each message is a 4-byte big-endian length, then one msgpack value of that many bytes.
- A request is `[0, msgid, method, [params]]` and its response is `[1, msgid, error, result]`: `error` is a string when the request failed (`result` is then nil) and nil when it succeeded.
- A notification is `[2, method, [params]]`. The backend sends the notifications listed below and never sends a request. A frontend may send any method as a notification too: the method runs and its answer is dropped.
- The params are one map of named params in a one-item array. A method with no params takes an empty map. A binary value in the params reaches the handler as a base64 string, except the `buffers` of `widget_update` and `widget_custom`, which stay binary. Results and notification payloads are maps, arrays, strings, numbers, booleans and nil; binary data in them is base64 text (fields such as `content_b64`, `data_b64` and `escape_b64`, and the `data` of a widget model's `buffers`), with two exceptions: the `buffers` of `widget_event`, and raster images in a map named `data`. A member `image/png`, `image/jpeg`, `image/gif`, `image/webp` or `image/bmp` of a map named `data`, at any depth (an output's data, an update's data, the outputs of an Output widget in a widget's state, a map named `data` inside metadata), is msgpack bin of the image's bytes when its text, white space aside, is standard base64 with its padding and no stray bits, of bytes that start with an image signature (PNG, JPEG, GIF87a or GIF89a, RIFF....WEBP, a BMP file header); any other value of such a member comes as the notebook has it, except a string that itself starts with such a signature, which comes as a list of that one string (nbformat's form of a text in lines), so that a frontend that writes the member back as base64 of bytes and as text otherwise gets the notebook's text again. What a script's kernel answers is never converted: `code_event` and the results of `complete` and `inspect` carry the kernel's values exactly as it sent them, base64 text with its line end.
- Requests run concurrently and may be answered in any order, with two exceptions. The calls of one session that change or save its notebook (`update_cell_source`, `set_cell_type`, `insert_cell`, `delete_cell`, `move_cell`, `replace_cells`, `clear_outputs`, `clear_cell_output`, `save` and `save_as`) take turns in the order they arrive, and so do its runs (`execute`, `execute_silent` and `execute_code`), a line apart: each call starts once the one ahead of it in its line has queued its answer, so they are answered in that order too. `widget_update` and `widget_custom` are handled by the reader itself, in arrival order, before it decodes the next message, so the kernel gets a frontend's widget messages in the order they were sent. A session's kernel starts (`start_kernel`, `restart_kernel` and the `start_kernel` an `open` carries) are numbered in the order they arrive, and the latest one wins: an earlier one that has not put its kernel in yet stops that kernel and fails.
- Most path params accept a leading `~/`, which is the home directory of the user the backend runs as, so a frontend need not know it for a remote backend. The rows say which do; the `cwd` of `proc_spawn` does not.
- The version of this protocol is the number above (`PROTOCOL_VERSION` in the backend). It is one more in the first release whose methods, params, results, notifications or event kinds differ from the previous release's. Call `hello` first: it returns this number as `protocol`, and a frontend that does not know it should send nothing else.";

    pub static METHODS: &[MethodDoc] = &[
        // ---- Connection ----
        method("Connection", "hello",
            "The protocol version of this backend and the backend's own release. Call it first.",
            &[],
            "A map with `protocol` (integer, the version this document describes) and `version` (string, the backend's release, such as `0.5.0`)."),
        method("Connection", "ping",
            "Checks that the backend answers.",
            &[],
            "The string `pong`."),

        // ---- Notebooks ----
        method("Notebooks", "open",
            "Opens a notebook file as a session. A path with no file is an empty notebook, which the first `save` creates. The saved widget state in the notebook's metadata becomes the session's widget models, dead until a kernel starts. A file that is not a notebook is an error. The session lives until `close` or until the backend exits.",
            &[
                req("path", "string", "The notebook file (a leading `~/` is the backend user's home)."),
                opt("start_kernel", "map", "Starts the session's kernel with the open: a map of the `start_kernel` params `kernel_name`, `python_path`, `language` and `auto_venv`. The reply does not wait for the start: `kernel_starting` tells which kernelspec starts, `kernel_start_done` how the start ended (the result or the error `start_kernel` would give) and `kernel_ready` when the kernel is idle. A start requested after the open is the newer one."),
                opt("stand_ins", "boolean", "true: each image member of a `display_data` or `execute_result` output (`image/png`, `image/jpeg`, `image/gif`, `image/webp`, `image/bmp`, `image/svg+xml`) comes in the snapshot as a stand-in, a map, in place of its bytes (below), and `output_bytes` gives the bytes when the frontend wants them. Absent or false: the snapshot is as it was before stand-ins, every member whole, a raster one as msgpack bin. A backend that predates the flag ignores it and sends the bytes, so a frontend takes both."),
            ],
            "A map with `session_id` (string, the id every other notebook, kernel and widget method takes), `snapshot` (map, the session as it stands): `id` (the session id), `path` (string), `cells` (array of maps with `id`, `cell_type` (`code`, `markdown` or `raw`), `source`, `execution_count` (integer or nil), `outputs` (array of nbformat output maps) and `metadata`), `kernel_name` (string or nil, the notebook's kernelspec name), `metadata` (the notebook's metadata map) and `widgets` (array of widget models: `model_id`, `model_name`, `model_module`, `model_module_version`, `state` (map), `buffers` (array of maps with `encoding` (`base64`), `path` and `data`) and `live` (true while the session's current kernel owns the model)), and `kernel_start` (the string `started`, only when the params carried a `start_kernel`). With `stand_ins`, an image member of an output in `snapshot.cells[].outputs[].data` is `{ jnv_ref = { cell_id, index, mime }, format, w, h, bytes, sum [, inline] }`: `jnv_ref` names the member for `output_bytes` (`cell_id` the cell's id, `index` the output's place in the cell's outputs from 1, `mime` the member's type), `format` is the type as a number (1 PNG, 2 JPEG, 3 GIF, 4 WebP, 5 BMP, 6 SVG), `w` and `h` the size in pixels as the image shows (the orientation of a JPEG applied; an SVG's from its root element; a member whose size cannot be read stays whole), `bytes` the size of the member's data (a raster's decoded size, counted from its base64 text without decoding it, an upper bound when the text holds white space inside a line; an SVG's text length), `sum` 16 hex digits that name the member's text (xxh3-64 of its length, its first 4096 and its last 4096 bytes), and `inline` the member's text itself when it is at most 4096 bytes. The model and `save` never hold a stand-in: it exists only in this answer."),
        method("Notebooks", "restore_session",
            "Makes a session from the frontend's own copy of a notebook, so its unsaved edits and outputs survive a backend that was replaced: every value is the frontend's, and no kernel is started. The file at `path` is read once, only to keep its form for what the copy did not change (key order, `1.0` against `1`, the line breaks and list form of image data): a cell pairs with the file's cell of the same id, else with the one its `file_index` names. A missing or blank file, one that is not a JSON object, and anything that is not a regular file at the path (a pipe, a device) are not used, and the read never waits. The file is written only by a later `save`. Errors name what is wrong: `cells array required`, `cell <i>: cell_type must be code, markdown or raw`, `cell <i>: ...` for a field of the wrong type, `metadata must be an object` and `int_patches <j>: ...`.",
            &[
                req("path", "string", "The notebook file the session saves to (a leading `~/` is the backend user's home)."),
                req("cells", "array", "The cells in order: maps with `cell_type` (`code`, `markdown` or `raw`), `id` (string; an empty one, one that starts with `new_` or one that repeats an earlier cell's gets a fresh id), `source` (string, or array of strings that are joined), `execution_count` (integer or nil), `outputs` (array of nbformat output maps, kept for code cells only; a key that starts with `_` is dropped, and an empty array for `data`, `metadata` or `transient` is an empty map), `metadata` (map), `extra` (map, the cell's other nbformat fields, such as `attachments`) and `file_index` (integer, the place the cell had in the file the frontend read, carried through its inserts, deletes and moves). An empty list is one new empty code cell."),
                opt("metadata", "map", "The notebook's metadata (an empty array is an empty map)."),
                opt("nbformat", "integer", "Default 4."),
                opt("nbformat_minor", "integer", "Default 5."),
                opt("int_patches", "array", "Numbers to put back exactly, for those a msgpack encoder writes as other numbers: pairs of a path (an array that starts with `metadata` or `cells`, then keys (strings) and positions (integers)) and the number's decimal text. The number at the path is replaced by the text's value (an integer, else a finite float)."),
            ],
            "A map with `session_id` (string, as `open` gives it), `ids` (array of strings, the cell ids in order, a fresh one where the cell's own was replaced) and `unresolved` (only when not empty: an array of `{ cell_id, index, mime }`, each a place of the model whose image member was a stand-in the file no longer holds; the member is left out of the session). An image member that is a stand-in (an `open` with `stand_ins`) is read back from the file: its `inline`, else the member at the place its `jnv_ref` names whose text has its `sum`, else the first member of that type with that `sum`."),
        method("Notebooks", "close",
            "Closes a session: its kernel, if any, is killed (no `kernel_event` tells of that exit) and the session is forgotten. No widget message reaches the kernel from now on. A session that is not open is not an error.",
            &[SESSION],
            OK),
        method("Notebooks", "snapshot",
            "The session as it stands now: the same map `open` returns as `snapshot`. Error: `session not found`.",
            &[SESSION],
            "The snapshot map described under `open` (`id`, `path`, `cells`, `kernel_name`, `metadata`, `widgets`)."),
        method("Notebooks", "output_bytes",
            "The bytes of image members that `open` with `stand_ins` answered as stand-ins, read under the notebook's read lock, so each item is the member at that moment. Error: `session not found`, `refs required`.",
            &[
                SESSION,
                req("refs", "array", "The members, each the `jnv_ref` of a stand-in (`{ cell_id, index, mime }`) or the array `[cell_id, index, mime]`."),
            ],
            "A map with `items` (array, one per ref and in the same order): a raster member exactly as an open without `stand_ins` sends it (msgpack bin of its bytes, or its text by the rule of the introduction), an SVG's text as a string, or nil for a member that is no longer there (its output cleared, its cell deleted or run again, an index past the end, a ref that is not understood)."),
        method("Notebooks", "update_cell_source",
            "Replaces a cell's source. Error: `cell <id> not found`.",
            &[SESSION, CELL, req("source", "string", "The new source text, whole.")],
            OK),
        method("Notebooks", "set_cell_type",
            "Changes a cell's type. A cell that becomes markdown or raw loses its outputs and execution count.",
            &[SESSION, CELL, req("cell_type", "string", "`code`, `markdown` or `raw`. Any other text is `code`.")],
            OK),
        method("Notebooks", "insert_cell",
            "Inserts an empty cell.",
            &[
                SESSION,
                opt("after_index", "integer", "The index of the cell to insert after (from 0). Absent: the new cell goes first. At or past the last index: it goes last."),
                opt("cell_type", "string", "`code` (the default), `markdown` or `raw`."),
            ],
            "A map with `cell_id` (string, the new cell's id)."),
        method("Notebooks", "delete_cell",
            "Removes a cell. A notebook is never empty: removing the last cell leaves one new empty code cell.",
            &[SESSION, CELL],
            OK),
        method("Notebooks", "move_cell",
            "Moves a cell down (positive `delta`) or up (negative). The move stops at the first or last place.",
            &[SESSION, CELL, opt("delta", "integer", "How many places to move. Default 0.")],
            "A map with `new_index` (integer, the cell's index after the move)."),
        method("Notebooks", "replace_cells",
            "Replaces the whole cell list from the frontend's buffer. A cell whose `id` is known keeps its outputs and execution count (a changed type clears them). A cell whose `id` is empty or starts with `new_` is created with a fresh id. A cell whose `id` is unknown is created with that id. A cell missing from the list is dropped. An empty list leaves one new empty code cell.",
            &[
                SESSION,
                req("cells", "array", "The cells in their new order: maps with `id` (string), `cell_type` (string, default `code`) and `source` (string, default empty)."),
            ],
            "A map with `ids` (array of strings, the cell ids in the new order)."),
        method("Notebooks", "clear_outputs",
            "Clears the outputs, the execution count and the execution timing of every cell.",
            &[SESSION],
            OK),
        method("Notebooks", "clear_cell_output",
            "Clears the outputs, the execution count and the execution timing of one cell. An unknown id does nothing.",
            &[SESSION, CELL],
            OK),
        method("Notebooks", "save",
            "Writes the notebook to the path it was opened from, with the widget state its views reach. Refused while the backend is exiting, and for a session that has no file (a `kernel_open` session): the error says so and nothing is written.",
            &[SESSION],
            OK),
        method("Notebooks", "save_as",
            "Writes the notebook to another file. The session keeps its own path: a later `save` writes the original file.",
            &[SESSION, req("path", "string", "The file to write (a leading `~/` is the backend user's home).")],
            OK),

        // ---- Kernels ----
        method("Kernels", "list_kernels",
            "Lists the kernelspecs of the machine: the usual Jupyter kernelspec directories, the conda environments, and, with `dir`, the project environments found walking up from that directory (`.venv`, `venv`, `env` and Pixi's default environment). Sorted by display name.",
            &[opt("dir", "string", "A notebook's directory (a leading `~/` is the backend user's home).")],
            "An array of kernelspec maps: `name`, `path` (the kernelspec's directory), `argv` (array of strings, with a `{connection_file}` placeholder), `display_name`, `language`, `interrupt_mode` (string or nil), `env` (map of strings), `metadata` (map, or nil when the kernelspec has none) and, for a kernelspec whose interpreter cannot be found, `broken` (map with `path`, the interpreter as argv names it, and `reason`, `missing` or `not on PATH`)."),
        method("Kernels", "kernel_open",
            "Opens a session that is only a kernel, with no notebook and no file, running in a directory: the kernel of a script. `start_kernel` gives it a kernel with the `language` or `kernel_name` of the request. Errors: `cwd required` and `no such directory: <path>`.",
            &[req("cwd", "string", "The directory the kernel runs in (a leading `~/` is the backend user's home).")],
            "A map with `session_id` (string)."),
        method("Kernels", "start_kernel",
            "Starts a kernel for the session and tells it with a `started` kernel_event before any event of the new kernel. A kernel the session already has is killed and replaced. The kernelspec is `python_path` when it is given; else a project environment of the notebook's directory when `auto_venv` is true, a kernel name is not given and the language is Python; else `kernel_name`, else the notebook's own kernelspec name, else the language's usual kernel (`python3`, `julia`, `ir`). A name that no kernelspec has exactly is tried as the start of a longer name (`julia` finds `julia-1.12`), then by language (the first kernelspec of that language). An environment with no ipykernel gets it installed first, and `user_message` notes tell of that. The kernel runs in the notebook's directory, or in the `cwd` of a `kernel_open` session. The widget models of the previous kernel become dead (a `reset` widget_event). A kernelspec whose interpreter cannot be found never starts: one that was asked for (`kernel_name`, `python_path`) fails with `kernel '<name>' cannot start: <path> is missing` (or `<name> was not found on PATH`), and one chosen by default is passed over for the next one that works (the result's `replaced` names it), or the start fails with `no working kernel for '<name>': '<n>' <path> is <reason>` (one such part for each, joined by `; `). A start that a newer start of the session overtook, or whose session was closed, stops its kernel and fails with `a newer kernel start replaced this one` (or `the notebook was closed while its kernel started`). `kernel_ready` follows when the kernel is idle. Error: `no kernelspec found for '<name>' (and no fallback by language)`.",
            &[
                SESSION,
                opt("python_path", "string", "A Python interpreter to run `ipykernel_launcher` with; no kernelspec is needed. A path under a `.pixi` directory is named `pixi-python`, any other `venv-python`."),
                opt("kernel_name", "string", "The kernelspec name to start."),
                opt("language", "string", "The language to start when the session's notebook has none (a `kernel_open` session has none): `python`, `julia`, `r` or any language a kernelspec declares."),
                opt("auto_venv", "boolean", "Prefer the project environment closest to the notebook's directory when no kernel name is given. Default false."),
                opt("start_gen", "integer", "Not sent by a frontend: the backend's reader sets it when the request arrives, to the number of this start among the session's starts (a value sent is replaced). Starts are numbered in arrival order, so the one sent last wins."),
            ],
            "A map with `kernel_name` (string, the kernelspec that started), `language` (string), `argv` (array of strings, the launch command), `kernel_id` (string, the kernel's id, which `kernel_ready` names) and, when a default choice passed over a kernelspec that cannot start, `replaced` (map with `kernel_name`, `path` and `reason`, as `broken` in `list_kernels`)."),
        method("Kernels", "stop_kernel",
            "Kills the session's kernel and tells it with a `stopped` kernel_event. None of the kernel's events reach a cell afterwards. Script runs still pending get no `done`: the `stopped` note ends them. The widget models stay, dead. A session with no kernel is not an error.",
            &[SESSION],
            OK),
        method("Kernels", "interrupt_kernel",
            "Sends the kernel an interrupt request. The answer only says that it was sent: the interrupted run ends with its own events. A session with no kernel does nothing.",
            &[SESSION],
            OK),
        method("Kernels", "restart_kernel",
            "Stops the session's kernel (an error of the stop is ignored) and starts a new one with the same params as `start_kernel`. It tells `started` and no `stopped`. Script runs still pending get no `done`: the `started` note ends them.",
            &[
                SESSION,
                opt("python_path", "string", "As in `start_kernel`."),
                opt("kernel_name", "string", "As in `start_kernel`."),
                opt("language", "string", "As in `start_kernel`."),
                opt("auto_venv", "boolean", "As in `start_kernel`."),
                opt("start_gen", "integer", "As in `start_kernel`. A restart that a newer start overtook before its stop ran stops nothing and fails with `a newer kernel start replaced this one`."),
            ],
            "As `start_kernel`: a map with `kernel_name`, `language`, `argv`, `kernel_id` and, when it applies, `replaced`."),
        method("Kernels", "kernel_status",
            "The session's kernel, if it has one, and what it is doing. The `state` is the last one a `kernel_event` told.",
            &[SESSION],
            "A map. With a kernel: `running` (true), `kernel_name`, `display_name`, `language` and `state` (`idle` or `busy`). Without one: `running` (false) and `state` (`none`)."),

        // ---- Execution ----
        method("Execution", "execute",
            "Runs a cell's current source on the session's kernel. The run's events come as `cell_event` notifications for that cell, and the notebook keeps its outputs. Errors: `kernel not started` and `cell not found`. A kernel gets one run at a time: the backend writes this run to the kernel once the kernel's run before it is over (its idle status, or its reply and then one second when no idle status comes); the answer does not wait for that.",
            &[SESSION, CELL],
            "A map with `msg_id` (string, the id of the execute request)."),
        method("Execution", "execute_silent",
            "Runs code on the kernel with no cell, silent and out of the history: no output, no execution count, no Out cache. For setup code. The kernel's `status` changes still come as `kernel_event` notes, and the reply as a `global` one. Error: `kernel not started`. A kernel gets one run at a time: the backend writes this run to the kernel once the kernel's run before it is over (its idle status, or its reply and then one second when no idle status comes); the answer does not wait for that.",
            &[SESSION, req("code", "string", "The code to run.")],
            "A map with `msg_id` (string)."),
        method("Execution", "execute_code",
            "Runs code for a script: `execute` with no cell. The run is named by `exec_id`, which the frontend picks before the request so that an event that beats the answer is not lost. Its events come as `code_event` notifications, in order, ending with one `done`. The notebook is never touched. Errors: `kernel not started`, `exec_id required` and `code required`. A kernel gets one run at a time: the backend writes this run to the kernel once the kernel's run before it is over (its idle status, or its reply and then one second when no idle status comes); the answer does not wait for that.",
            &[
                SESSION,
                req("code", "string", "The code to run."),
                req("exec_id", "string", "The run's id, chosen by the frontend and echoed in every `code_event` of the run."),
                opt("store_history", "boolean", "Count the run in the kernel's history and give it an execution count. Default true."),
                opt("silent", "boolean", "Ask the kernel to broadcast no output. Default false."),
            ],
            "A map with `msg_id` (string, the id of the execute request)."),
        method("Execution", "complete",
            "Asks the kernel for completions at a cursor position. With `if_idle`, answers `{status: \"busy\"}` at once while a run is in flight on the kernel, asking it nothing: the kernel reads its shell socket only between runs, so a request made during a run waits for the run. Errors: `kernel not started`, and `complete_request timed out` after 2 seconds.",
            &[
                SESSION,
                req("code", "string", "The text before and after the cursor."),
                req("cursor_pos", "integer", "The cursor's offset in `code`, in characters (the Jupyter `cursor_pos`)."),
                opt("if_idle", "boolean", "Answer `{status: \"busy\"}` at once, without a request to the kernel, while a run is in flight on it (a run the backend gave the kernel whose idle status and reply have not both come). Default false: the request is made whatever the kernel is doing."),
            ],
            "The kernel's `complete_reply`: a map with `status`, `matches` (array of strings), `cursor_start`, `cursor_end` and `metadata`; or, with `if_idle` while a run is in flight, a map with `status` \"busy\" alone."),
        method("Execution", "inspect",
            "Asks the kernel for the documentation of the object at a cursor position. With `if_idle`, answers `{status: \"busy\"}` at once while a run is in flight on the kernel, asking it nothing: the kernel reads its shell socket only between runs, so a request made during a run waits for the run. Errors: `kernel not started`, and `inspect_request timed out` after 2 seconds.",
            &[
                SESSION,
                req("code", "string", "The text before and after the cursor."),
                req("cursor_pos", "integer", "The cursor's offset in `code`, in characters (the Jupyter `cursor_pos`)."),
                opt("detail_level", "integer", "0 (the default) for a short answer, 1 for the full one."),
                opt("if_idle", "boolean", "Answer `{status: \"busy\"}` at once, without a request to the kernel, while a run is in flight on it (a run the backend gave the kernel whose idle status and reply have not both come). Default false: the request is made whatever the kernel is doing."),
            ],
            "The kernel's `inspect_reply`: a map with `status`, `found` (boolean), `data` (map of MIME type to text) and `metadata`; or, with `if_idle` while a run is in flight, a map with `status` \"busy\" alone."),

        // ---- Widgets ----
        method("Widgets", "widget_update",
            "A change of a widget by the frontend (a slider drag, a text edit), with the binary buffers that go with it. It is applied to the session's model at once and sent to the kernel as a comm update, or, while an update is in flight, held: the held changes are merged and sent as one update when the one in flight is done (the kernel went idle for it, or it is too old to wait for). The links the model is a source of (`jslink`, `jsdlink`) are followed: their changes come as `update` widget_events. A message handled by the reader, in arrival order. Errors: `no session`, `kernel not started` (the session has no kernel to send to), `unknown widget model <id>` and `widget <id> is not connected to a kernel`.",
            &[
                SESSION,
                req("model_id", "string", "The widget model's id (the comm id)."),
                opt("state", "map", "The changed state keys. An empty map, or an empty Lua table, which arrives as an empty array, counts as no state."),
                opt("buffer_paths", "array", "One path (an array of keys and indexes into `state`) for each of `buffers`, in order."),
                opt("cell_id", "string", "The cell that shows the widget: where the output of the kernel's callback goes."),
                opt("buffers", "array", "The binary buffers (msgpack binary; a string is taken as its bytes), one for each of `buffer_paths`."),
            ],
            "A map with `msg_id` (string or nil: the id of the comm message sent to the kernel, nil when nothing was sent now) and `queued` (boolean: true when the update waits behind the update in flight; false when it was sent, and also when it had nothing to apply)."),
        method("Widgets", "widget_custom",
            "A custom message from the frontend to a widget (a button click), with its buffers. It is never merged into the model's state. Handled by the reader like `widget_update`, with the same errors.",
            &[
                SESSION,
                req("model_id", "string", "The widget model's id (the comm id)."),
                opt("content", "any", "The message body. Default nil."),
                opt("cell_id", "string", "The cell that shows the widget: where the output of the kernel's callback goes."),
                opt("buffers", "array", "The binary buffers of the message (msgpack binary; a string is taken as its bytes)."),
            ],
            "A map with `msg_id` (string, the id of the comm message sent to the kernel)."),
        method("Widgets", "widget_state",
            "Every widget model of the session, in the shape of the snapshot's `widgets`.",
            &[SESSION],
            "A map with `models` (array of widget models sorted by `model_id`: `model_id`, `model_name`, `model_module`, `model_module_version`, `state`, `buffers` and `live`, as under `open`)."),

        // ---- Graphics ----
        method("Graphics", "kitty_attach",
            "Tells the backend how Kitty graphics escape sequences reach the user's terminal. Local mode writes them to a tty of the backend's machine. Remote mode returns them in the answers, for the frontend to write to its own terminal. A frontend calls it once, before any other `kitty_` method.",
            &[
                opt("remote", "boolean", "Remote mode. Default false."),
                opt("tty", "string", "The tty to write to in local mode. Default `/dev/tty`. Error: `cannot open tty <path>`."),
            ],
            "A map with `ok` (true) and `remote` (boolean, the mode now in force)."),
        method("Graphics", "kitty_write",
            "Writes escape bytes the frontend made (libjupynvim encodes the image escapes) as they are: to the tty of local mode, or back to the frontend in remote mode, which writes them to its own terminal. Errors: `data required`, `kitty_attach not called`.",
            &[req("data", "binary", "The bytes to write, msgpack bin (a string is taken as its bytes).")],
            "A map with `ok` (true) and `bytes` (integer, how many bytes there were), and in remote mode `escape_b64` (string, the bytes as base64, for the frontend to write)."),
        method("Graphics", "kitty_transmit_only",
            "Transmits a PNG with no placement (`a=t`), for the direct-placement renderer and for GIF frames.",
            &[IMAGE, PNG],
            KITTY_RESULT),
        method("Graphics", "kitty_transmit_virtual",
            "Transmits a PNG and registers it for Unicode-placeholder placement (`a=T, U=1`).",
            &[IMAGE, PNG, COLS, ROWS],
            KITTY_RESULT),
        method("Graphics", "kitty_place_virtual",
            "Asserts the one explicit virtual placement of an image already transmitted (`a=d,d=i`, then `a=p,U=1,p=1`). No image data moves. Heals placements lost to deletes.",
            &[IMAGE, COLS, ROWS],
            KITTY_RESULT),
        method("Graphics", "kitty_place",
            "Places an image already transmitted (`a=p`). With both `screen_row` and `screen_col` the cursor is saved, moved, the image placed and the cursor restored in one write.",
            &[
                IMAGE,
                req("placement_id", "integer", "The placement's id, chosen by the frontend."),
                COLS,
                ROWS,
                opt("screen_row", "integer", "The terminal row to place at."),
                opt("screen_col", "integer", "The terminal column to place at."),
            ],
            KITTY_RESULT),
        method("Graphics", "kitty_clear_image",
            "Deletes an image and its placements (`a=d, d=I`), or, with `placement_id`, only that placement.",
            &[IMAGE, opt("placement_id", "integer", "The one placement to delete; the image data stays.")],
            KITTY_RESULT),
        method("Graphics", "kitty_clear_visible",
            "Clears the visible placements and keeps the image data (`a=d, d=a`).",
            &[],
            KITTY_RESULT),
        method("Graphics", "kitty_clear_all",
            "Deletes every image and placement (`a=d, d=A`).",
            &[],
            KITTY_RESULT),

        // ---- Files ----
        method("Files", "fs_list",
            "Lists a directory: directories first, then by name. Entries ignored by the `.gitignore` files of the enclosing git repository are marked, not left out.",
            &[req("path", "string", "The directory (a leading `~/` is the backend user's home).")],
            "A map with `path` (string, as the backend spells it) and `entries` (array of maps with `name`, `kind` (`dir`, `file`, or `link` for a symlink that does not lead to a directory, a broken one included; a symlink to a directory is `dir`) and `ignored` (boolean))."),
        method("Files", "fs_stat",
            "Describes a path without following a final symlink.",
            &[req("path", "string", "The path (a leading `~/` is the backend user's home).")],
            "A map with `kind` (`dir`, `link` or `file`), `size` (integer, bytes), `mode` (integer, the permission bits), `mtime` (integer, seconds since the epoch) and `path` (string, as the backend spells it: a leading `~` is the backend user's home, so `~/x` and `/home/u/x` are one name)."),
        method("Files", "fs_read",
            "Reads a whole file.",
            &[req("path", "string", "The file (a leading `~/` is the backend user's home).")],
            "A map with `content_b64` (string, the file's bytes, base64) and `size` (integer, bytes)."),
        method("Files", "fs_write",
            "Writes a whole file, creating missing parent directories. Refused while the backend is exiting, and then nothing changes.",
            &[
                req("path", "string", "The file (a leading `~/` is the backend user's home)."),
                req("content_b64", "string", "The file's bytes, base64."),
            ],
            "A map with `ok` (true) and `size` (integer, bytes written)."),
        method("Files", "fs_mkdir",
            "Creates a directory. Refused while the backend is exiting.",
            &[
                req("path", "string", "The directory (a leading `~/` is the backend user's home)."),
                opt("parents", "boolean", "Create the missing parents too. Default true; false fails when the parent is missing."),
            ],
            OK),
        method("Files", "fs_rm",
            "Removes a file, a symlink or a directory. A symlink to a directory is removed as a link. Refused while the backend is exiting.",
            &[
                req("path", "string", "The path (a leading `~/` is the backend user's home)."),
                opt("recursive", "boolean", "Remove a directory with what is in it. Default false: a directory with files in it fails."),
            ],
            OK),
        method("Files", "fs_rename",
            "Renames or moves a file or directory. Refused while the backend is exiting.",
            &[
                req("src", "string", "The path to move (a leading `~/` is the backend user's home)."),
                req("dst", "string", "Where it goes (a leading `~/` is the backend user's home)."),
            ],
            OK),
        method("Files", "fs_realpath",
            "Resolves a path to its canonical absolute form. Error: the path does not exist.",
            &[req("path", "string", "The path (a leading `~/` is the backend user's home).")],
            "A map with `path` (string, the canonical path)."),
        method("Files", "fs_watch",
            "Watches a path with the operating system's file events. Changes come as `fs_event` notifications until `fs_unwatch`.",
            &[
                req("path", "string", "The file or directory (a leading `~/` is the backend user's home)."),
                opt("recursive", "boolean", "Watch the directories below too. Default true."),
            ],
            "A map with `watcher_id` (integer, for `fs_unwatch` and every `fs_event`) and `path` (string)."),
        method("Files", "fs_unwatch",
            "Stops a watch. An id that is not watching is not an error.",
            &[req("watcher_id", "integer", "The `watcher_id` that `fs_watch` returned.")],
            OK),

        // ---- Processes ----
        method("Processes", "proc_spawn",
            "Runs a command on a pseudo-terminal, for a terminal or a tool on the backend's machine. Its output comes as `proc_event` `stdout` notifications and its end as one `exit`. The child inherits the backend's environment.",
            &[
                req("cmd", "string", "The program to run."),
                opt("args", "array", "Its arguments (strings)."),
                opt("cwd", "string", "The working directory. Default the backend user's home."),
                opt("cols", "integer", "Terminal width. Default 80."),
                opt("rows", "integer", "Terminal height. Default 24."),
                opt("env", "map", "Environment variables (strings) added to the inherited ones, replacing the same names."),
            ],
            "A map with `pid` (integer, the backend's own number for the process: it is not the operating system's), `cols` and `rows`."),
        method("Processes", "proc_stdin",
            "Sends bytes to a process's terminal, as typed input. Error: `no process <pid>`.",
            &[PIDF, req("data_b64", "string", "The bytes, base64.")],
            OK),
        method("Processes", "proc_resize",
            "Resizes a process's terminal. Error: `no process <pid>`.",
            &[
                PIDF,
                opt("cols", "integer", "Terminal width. Default 80."),
                opt("rows", "integer", "Terminal height. Default 24."),
            ],
            OK),
        method("Processes", "proc_kill",
            "Kills a process. Its `exit` proc_event follows. Error: `no process <pid>`.",
            &[PIDF],
            OK),
        method("Processes", "run",
            "Runs a command to its end, with no terminal and no input, and answers with its output. For short checks such as `command -v`. The backend's environment is inherited. Error: the command cannot be started.",
            &[
                req("argv", "array", "The program and its arguments (strings); not empty."),
                opt("cwd", "string", "The working directory (a leading `~/` is the backend user's home). Ignored when it does not exist."),
            ],
            "A map with `code` (integer, the exit code, -1 when a signal ended it), `stdout` (string) and `stderr` (string); bytes that are not UTF-8 are replaced."),

        // ---- Search ----
        method("Search", "search",
            "Searches the lines of the files below a directory, like ripgrep: in parallel, honoring the `.gitignore` files of a git repository, following symlinks, skipping files over 2,000,000 bytes and files whose first 1,024 bytes hold a NUL. A newer `search` or `search_stream` makes an older walk stop early, and the older one then answers with what it had.",
            SEARCH_ARGS,
            "A map with `matches` (array of maps with `path` (string), `line` (integer, from 1), `col` (integer, the byte offset of the match in the line, from 1) and `text` (string, the line)) and `truncated` (boolean, true when `max` was reached)."),
        method("Search", "search_stream",
            "`search` that answers at once and sends the matches as `search_event` notifications while the walk runs, in batches of at most 100 (a batch that is not full is sent after 60 ms with no new match), then one note with `done`. A newer search makes this walk stop early; its `done` still comes.",
            STREAM_ARGS,
            "A map with `started` (true) and `sid` (integer, echoed). The matches follow as `search_event` notes."),
        method("Search", "find_files",
            "Lists the files below a directory, for a file picker, honoring `.gitignore`, `.ignore` and the repository's exclude file. Directories named in `excludes` are not entered, and are reported in `pruned_dirs`.",
            &[
                req("path", "string", "The directory (a leading `~/` is the backend user's home)."),
                opt("max", "integer", "Stop after this many files. Default 20000."),
                opt("hidden", "boolean", "Include hidden files and directories. Default false."),
                opt("excludes", "array", "File and directory names (strings) to skip."),
            ],
            "A map with `root` (string, the directory as the backend spells it), `files` (array of strings, paths relative to `root`), `pruned_dirs` (array of strings, the relative paths of the directories skipped because their names were in `excludes`; at most 5000) and `truncated` (boolean, true when `max` was reached)."),

        // ---- Language servers ----
        method("Language servers", "lsp_start",
            "Starts a language server on the backend's machine and relays its messages: the backend owns the `Content-Length` framing, and the frontend sends and receives plain JSON-RPC maps. Each message of the server comes as an `lsp_message`; its stderr goes to the backend's log. `lsp_stop` kills it. Error: the command cannot be started.",
            &[
                req("cmd", "array", "The server's argv (strings); not empty."),
                opt("cwd", "string", "The working directory (a leading `~/` is the backend user's home). Ignored when it does not exist."),
                opt("env", "map", "Environment variables (strings) added to the inherited ones."),
            ],
            "A map with `lsp_id` (integer, the server's handle)."),
        method("Language servers", "lsp_send",
            "Sends one JSON-RPC message to a language server. Error: `no lsp <id>`.",
            &[
                req("lsp_id", "integer", "The `lsp_id` that `lsp_start` returned."),
                req("message", "any", "The JSON-RPC request, response or notification, as a map."),
            ],
            OK),
        method("Language servers", "lsp_stop",
            "Kills a language server. Its last `lsp_message` carries `exit`. An id that is not running is not an error.",
            &[req("lsp_id", "integer", "The `lsp_id` that `lsp_start` returned.")],
            OK),
    ];

    const EVENT_STREAM: &[Field] = &[
        req("name", "string", "`stdout` or `stderr`."),
        req("text", "string", "The text, as the kernel sent it."),
    ];
    const EVENT_DISPLAY: &[Field] = &[
        req("data", "map", "MIME type to content."),
        req("metadata", "map", "The output's metadata."),
        req("transient", "map", "Transient data: `display_id` when the output has a display handle."),
    ];
    const EVENT_ERROR: &[Field] = &[
        req("ename", "string", "The exception's name."),
        req("evalue", "string", "The exception's value, as text."),
        req("traceback", "array", "The traceback lines (strings, with ANSI colors)."),
    ];
    const EVENT_CLEAR: &[Field] = &[req("wait", "boolean", "True: the outputs are cleared when the next output comes, not now.")];
    const EVENT_UPDATE_DISPLAY: &[Field] = &[
        req("display_id", "string", "The display handle to update."),
        req("data", "map", "MIME type to content."),
        req("metadata", "map", "The output's metadata."),
    ];

    pub static NOTIFICATIONS: &[NoteDoc] = &[
        NoteDoc {
            name: "backend_info",
            doc: "The backend's first frame, written before it reads any request, so nothing comes before it on the wire: who the process is and where it logs.",
            fields: &[
                req("pid", "integer", "The backend's process id."),
                req("version", "string", "The backend's release, as `hello` gives it."),
                req("log", "string", "The path of the backend's log file, or nil when it writes none."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "cell_event",
            doc: "An event of a cell's run (`execute`, or the callback of a widget the cell shows). The notebook already holds the event when it is sent. For `stream`, `display_data`, `execute_result` and `error`, `clear_first` (true) is added when the outputs were cleared first because a `clear_output` with `wait` came before.",
            fields: &[
                req("session_id", "string", "The session."),
                req("cell_id", "string", "The cell the event belongs to."),
                req("event", "map", "A map with `kind` (see the table) and that kind's fields."),
            ],
            kinds: &[
                kind("stream", "Text on stdout or stderr. Consecutive streams of one name join in the cell's outputs.", EVENT_STREAM),
                kind("display_data", "A display output.", EVENT_DISPLAY),
                kind("execute_result", "The value of the cell's last expression.", &[
                    req("execution_count", "integer", "The cell's execution count."),
                    req("data", "map", "MIME type to content."),
                ]),
                kind("error", "An exception that ended the run.", EVENT_ERROR),
                kind("execute_input", "The kernel took the cell: its previous outputs are gone and the execution count is set.", &[
                    req("execution_count", "integer", "The cell's new execution count."),
                ]),
                kind("status", "The kernel's state around this request.", &[
                    req("state", "string", "`busy`, `idle` or `starting`."),
                ]),
                kind("execute_reply", "The kernel's reply to the request.", &[
                    req("status", "string", "`ok`, `error` or `aborted` (a kernel of the older protocol writes `abort`)."),
                    req("execution_count", "integer", "The reply's execution count."),
                ]),
                kind("clear_output", "The kernel asked to clear the cell's outputs.", EVENT_CLEAR),
                kind("kernel_info", "The kernel's `kernel_info_reply` to a request of a cell. The backend makes no such request, so none is sent today.", &[
                    req("info", "map", "The reply's content."),
                ]),
                kind("update_display_data", "An update of a display handle, which may show in any cell.", &[
                    req("display_id", "string", "The display handle."),
                    req("data", "map", "MIME type to content."),
                    req("metadata", "map", "The output's metadata."),
                    req("cells", "array", "The ids (strings) of every cell whose outputs it changed."),
                ]),
            ],
        },
        NoteDoc {
            name: "code_event",
            doc: "An event of a script run (`execute_code`), in order, ending with one `done`. `execute_input`, the busy and idle statuses and the reply are not events of the run: they only decide `done`, which comes when both the reply and the idle status are in (an aborted reply ends the run at once). A run whose kernel is stopped, restarted or gone gets no `done`: the `kernel_event` that tells of that ends it.",
            fields: &[
                req("session_id", "string", "The session."),
                req("exec_id", "string", "The run's id, as `execute_code` was given it."),
                req("event", "map", "A map with `kind` (see the table) and that kind's fields."),
            ],
            kinds: &[
                kind("stream", "Text on stdout or stderr.", EVENT_STREAM),
                kind("display_data", "A display output.", EVENT_DISPLAY),
                kind("execute_result", "The value of the code's last expression.", &[
                    req("execution_count", "integer", "The run's execution count."),
                    req("data", "map", "MIME type to content."),
                    req("metadata", "map", "The output's metadata."),
                ]),
                kind("error", "An exception that ended the run.", EVENT_ERROR),
                kind("clear_output", "The kernel asked to clear the run's outputs.", EVENT_CLEAR),
                kind("update_display_data", "An update of a display handle. Not sent when it names no display.", EVENT_UPDATE_DISPLAY),
                kind("done", "The run is over.", &[
                    req("status", "string", "`ok`, `error` or `aborted`."),
                    req("execution_count", "integer", "The run's execution count (nil when it has none)."),
                ]),
            ],
        },
        NoteDoc {
            name: "kernel_event",
            doc: "A change of a session's kernel, or an event of the kernel that no cell and no run takes. `status` is sent only when the state changes (at most two for a run: busy, then idle). The state is `none` until a kernel is in.",
            fields: &[
                req("session_id", "string", "The session."),
                req("event", "map", "A map with `kind` (see the table) and that kind's fields."),
            ],
            kinds: &[
                kind("started", "A kernel is in the session (`start_kernel`, `restart_kernel`). It comes before any event of that kernel, and the state is `idle`.", &[
                    req("kernel_name", "string", "The kernelspec that started."),
                    req("display_name", "string", "Its display name."),
                    req("language", "string", "Its language."),
                ]),
                kind("status", "The kernel's state changed.", &[
                    req("state", "string", "`busy` or `idle`."),
                ]),
                kind("stopped", "The kernel was stopped by `stop_kernel`; the session has none. The state is `none`.", &[]),
                kind("exited", "The kernel ended by itself (a crash, the system out of memory, `exit()` in a cell); the session has none. The state is `none`. No event of that kernel follows.", &[]),
                kind("global", "An event with no cell or run to take it, such as the reply of `execute_silent`.", &[
                    req("raw", "string", "The backend's debug text of the event; not a stable format."),
                ]),
            ],
        },
        NoteDoc {
            name: "kernel_starting",
            doc: "A kernel start that `open` carried has its kernelspec, and the kernel is about to be spawned.",
            fields: &[
                req("session_id", "string", "The session."),
                req("kernel_name", "string", "The kernelspec that starts."),
                req("display_name", "string", "Its display name."),
                req("language", "string", "Its language."),
                req("argv", "array", "Its launch command (strings, with the `{connection_file}` placeholder)."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "kernel_start_done",
            doc: "A kernel start that `open` carried ended: sent once for each such start, with what the `start_kernel` request would have answered. It comes before that kernel's `kernel_ready`.",
            fields: &[
                req("session_id", "string", "The session."),
                opt("result", "map", "The start's result, as `start_kernel` gives it, when the kernel started."),
                opt("error", "string", "Why the start failed, as `start_kernel`'s error, when it did."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "kernel_ready",
            doc: "A kernel that a start (`start_kernel`, `restart_kernel` or an `open` with `start_kernel`) put in the session answered a `kernel_info_request`: it is idle and runs code sent from now on at once. Sent once for each kernel; none for one that exits before it answers or does not answer within 300 s.",
            fields: &[
                req("session_id", "string", "The session."),
                req("kernel_id", "string", "The kernel's id, as the start's result gives it."),
                req("idle_ms", "integer", "Milliseconds from the kernel's spawn to its answer."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "widget_event",
            doc: "A change of a widget model, for the frontend's mirror of it. The binary buffers that belong to the event travel in `buffers` (msgpack binary, never base64). The events come in the order the changes happened, and each carries the whole of what it changes.",
            fields: &[
                req("session_id", "string", "The session."),
                req("event", "map", "A map with `kind` (see the table) and that kind's fields."),
                req("buffers", "array", "The binary buffers of the event (msgpack binary), one for each path of the event's `buffer_paths`. Empty for an event without any."),
            ],
            kinds: &[
                kind("open", "A model came into being (the kernel opened a comm, or the same model reopened).", &[
                    req("model_id", "string", "The model's id."),
                    req("model_name", "string", "The model's name, such as `IntSliderModel`."),
                    req("model_module", "string", "The model's module."),
                    req("model_module_version", "string", "The module's version."),
                    req("state", "map", "The model's state."),
                    req("buffer_paths", "array", "One path into `state` for each buffer."),
                    req("live", "boolean", "True: a kernel owns the model."),
                ]),
                kind("update", "A change of state, by the kernel, by a link or by an echo of the frontend's own change.", &[
                    req("model_id", "string", "The model's id."),
                    req("state", "map", "The keys that changed, with their new values."),
                    req("buffer_paths", "array", "One path into `state` for each buffer."),
                ]),
                kind("custom", "A custom message from the kernel (a binary one arrives without its buffers).", &[
                    req("model_id", "string", "The model's id."),
                    req("content", "any", "The message body."),
                ]),
                kind("close", "The kernel closed the model.", &[
                    req("model_id", "string", "The model's id."),
                ]),
                kind("reset", "The kernel was stopped or replaced: every model is dead (its state stays) except those no code cell's view reaches, which are dropped.", &[
                    req("pruned", "array", "The ids (strings) of the models dropped, sorted."),
                ]),
                kind("output", "Output captured by an Output widget, in the order it was captured.", &[
                    req("model_id", "string", "The Output widget's id."),
                    req("event", "map", "The captured event: `kind` is `stream`, `display_data`, `execute_result`, `error`, `clear_output` or `update_display_data`, with the fields those kinds have in a `cell_event`; `clear_first` (true) means the outputs were cleared first."),
                ]),
            ],
        },
        NoteDoc {
            name: "user_message",
            doc: "A message for the user from the backend, such as the progress of installing ipykernel into an environment.",
            fields: &[
                req("level", "string", "`info`."),
                req("text", "string", "The message."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "fs_event",
            doc: "A change under a path watched with `fs_watch`. The kind is coarse: a frontend mostly needs to know that something changed.",
            fields: &[
                req("watcher_id", "integer", "The watch."),
                req("kind", "string", "`create`, `modify`, `remove` or `other`."),
                req("paths", "array", "The paths (strings) the event names."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "proc_event",
            doc: "Output or the end of a process started with `proc_spawn`. The `exit` is the last event of a process.",
            fields: &[
                req("pid", "integer", "The process, as `proc_spawn` named it."),
                req("kind", "string", "`stdout` or `exit`."),
            ],
            kinds: &[
                kind("stdout", "Bytes from the process's terminal (its output and its error together), at most 8192 at a time.", &[
                    req("data_b64", "string", "The bytes, base64."),
                ]),
                kind("exit", "The process ended.", &[
                    req("code", "integer", "The exit code (-1 when it is not known)."),
                ]),
            ],
        },
        NoteDoc {
            name: "search_event",
            doc: "Results of a `search_stream`: batches of matches, then one note with `done`.",
            fields: &[
                req("sid", "integer", "The search, as `search_stream` was given it."),
                opt("matches", "array", "A batch of matches: maps of `path`, `line`, `col` and `text`, as in the result of `search`."),
                opt("done", "boolean", "True in the last note of the search."),
            ],
            kinds: &[],
        },
        NoteDoc {
            name: "lsp_message",
            doc: "A message from a language server started with `lsp_start`, or the end of the server.",
            fields: &[
                req("lsp_id", "integer", "The server."),
                opt("message", "map", "One JSON-RPC message of the server."),
                opt("exit", "boolean", "True in the last note of the server: its output closed."),
            ],
            kinds: &[],
        },
    ];

    /// (method, param, why): a param a handler takes in a way the source scan
    /// cannot see: one the reader takes out first, or one another module
    /// reads from the whole params.
    pub const UNSCANNED: &[(&str, &str, &str)] = &[
        ("widget_update", "buffers", "The reader takes `buffers` out of the params (split_buffers) before the handler runs, so no handler reads it."),
        ("widget_custom", "buffers", "The reader takes `buffers` out of the params (split_buffers) before the handler runs, so no handler reads it."),
        ("restore_session", "cells", "The handler passes the whole params to Notebook::from_model and fileform::file_indexes (core/src/notebook), which read the model."),
        ("restore_session", "metadata", "Read by Notebook::from_model (core/src/notebook), which takes the whole params."),
        ("restore_session", "nbformat", "Read by Notebook::from_model (core/src/notebook), which takes the whole params."),
        ("restore_session", "nbformat_minor", "Read by Notebook::from_model (core/src/notebook), which takes the whole params."),
        ("restore_session", "int_patches", "Read by Notebook::from_model (core/src/notebook), which takes the whole params."),
        ("kitty_write", "data", "The handler takes the params as msgpack (write_data in graphics.rs), so the bytes stay bin, and the scan reads JSON params only."),
    ];
}
