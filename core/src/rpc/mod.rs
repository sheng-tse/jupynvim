// msgpack-rpc over stdio.
// Frame layout (Neovim style):
//   Request:      [0, msgid, method, params]
//   Response:     [1, msgid, error|nil, result|nil]
//   Notification: [2, method, params]

use anyhow::{anyhow, Result};
use bytes::Bytes;
use dashmap::DashMap;
use rmpv::Value as Mp;
use serde_json::{json, Value as Json};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Mutex, Notify};

use crate::kitty::KittyMode;
use crate::session::Session;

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

    pub async fn run_stdio(self: Arc<Self>) -> Result<()> {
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

        // Reader loop on stdin: <u32 BE length><payload>
        let server = self.clone();
        let reader = tokio::spawn(async move {
            let mut stdin = tokio::io::stdin();
            let mut buf = vec![0u8; 64 * 1024];
            let mut frames = FrameReader::new();
            loop {
                let n = match stdin.read(&mut buf).await {
                    Ok(0) => {
                        tracing::info!("stdin EOF");
                        break;
                    }
                    Ok(n) => n,
                    Err(e) => {
                        tracing::error!("stdin read: {e}");
                        break;
                    }
                };
                frames.push(&buf[..n]);
                while let Some(payload) = frames.next() {
                    let mut cursor = std::io::Cursor::new(&payload[..]);
                    match rmpv::decode::read_value(&mut cursor) {
                        Ok(val) => {
                            // Widget messages are handled here, in arrival order, before
                            // the next message is decoded. Everything else gets its own
                            // task, as before.
                            if let Err(val) = server.try_widget_request(val) {
                                let server2 = server.clone();
                                tokio::spawn(async move {
                                    if let Err(e) = server2.handle_message(val).await {
                                        tracing::warn!("handle_message: {e:?}");
                                    }
                                });
                            }
                        }
                        Err(e) => {
                            tracing::warn!("decode rpc payload: {e}");
                        }
                    }
                }
            }
        });

        // Wake on any of: explicit shutdown, the frontend disconnecting (stdin
        // EOF ends the reader), the writer dying, or a termination signal.
        // Closing a terminal sends SIGHUP; `kill` sends SIGTERM. Without these
        // handlers the default action kills core instantly, no destructors run,
        // and the kernel is orphaned (it lingers as a PPID-1 ipykernel proc).
        let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
        let mut sighup = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())?;
        tokio::select! {
            _ = self.shutdown.notified() => tracing::info!("shutdown requested"),
            _ = reader => tracing::info!("frontend disconnected (stdin closed)"),
            _ = writer => tracing::info!("writer task ended"),
            _ = sigterm.recv() => tracing::info!("received SIGTERM"),
            _ = sighup.recv() => tracing::info!("received SIGHUP"),
        }

        // Kill every kernel now, while the runtime is alive. Doing it here is
        // deterministic; Child::kill_on_drop during runtime teardown is not.
        self.shutdown_kernels().await;
        // Then this backend's runtime dir (its kernels' dirs are in it).
        crate::kernel::connfile::shutdown();
        Ok(())
    }

    /// Kill every session's kernel so none is left orphaned when core exits.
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
        let result = if method == "widget_update" {
            self.widget_update(p, buffers)
        } else {
            self.widget_custom(p, buffers)
        };
        match msgid {
            Some(id) => {
                let resp = match result {
                    Ok(v) => Mp::Array(vec![Mp::from(1u32), Mp::from(id), Mp::Nil, json_to_mp(&v)]),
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

    async fn handle_message(self: Arc<Self>, val: Mp) -> Result<()> {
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
                tokio::spawn(async move {
                    let server2 = server.clone();
                    let result = server.dispatch(&method, params).await;
                    let resp = match result {
                        Ok(v) => Mp::Array(vec![
                            Mp::from(1u32),
                            Mp::from(msgid),
                            Mp::Nil,
                            json_to_mp(&v),
                        ]),
                        Err(e) => Mp::Array(vec![
                            Mp::from(1u32),
                            Mp::from(msgid),
                            Mp::String(format!("{e:#}").into()),
                            Mp::Nil,
                        ]),
                    };
                    server2.send(resp).await;
                });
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
                    if let Err(e) = server.dispatch(&method, params).await {
                        tracing::warn!("notify {} error: {e:?}", method);
                    }
                });
            }
            1 => { /* responses ignored: we don't make requests from core */ }
            _ => return Err(anyhow!("unknown rpc kind {kind}")),
        }
        Ok(())
    }

    async fn dispatch(self: Arc<Self>, method: &str, params: Mp) -> Result<Json> {
        // msgpack-rpc params is always Array. If length == 1, unwrap so handlers
        // can treat it as a single named-args object.
        let p = params_json(&params);
        match method {
            "ping" => Ok(json!("pong")),
            "hello" => self.hello(),
            "list_kernels" => self.list_kernels(p),
            "kernel_open" => self.kernel_open(p),
            "kernel_status" => self.kernel_status(p).await,
            "open" => self.open(p).await,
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
        let msg = Mp::Array(vec![
            Mp::from(2u32),
            Mp::String(method.to_string().into()),
            Mp::Array(vec![json_to_mp(&params)]),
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

pub fn json_to_mp(v: &Json) -> Mp {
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
        Json::Array(a) => Mp::Array(a.iter().map(json_to_mp).collect()),
        Json::Object(o) => Mp::Map(o.iter().map(|(k, v)| (Mp::String(k.clone().into()), json_to_mp(v))).collect()),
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
- The params are one map of named params in a one-item array. A method with no params takes an empty map. A binary value in the params reaches the handler as a base64 string, except the `buffers` of `widget_update` and `widget_custom`, which stay binary. Results and notification payloads are maps, arrays, strings, numbers, booleans and nil; binary data in them is base64 text (fields such as `content_b64`, `data_b64` and `escape_b64`, and the `data` of a widget model's `buffers`), except the `buffers` of `widget_event`.
- Requests run concurrently and may be answered in any order. The exception is `widget_update` and `widget_custom`: the reader handles them itself, in arrival order, before it decodes the next message, so the kernel gets a frontend's widget messages in the order they were sent.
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
            &[req("path", "string", "The notebook file (a leading `~/` is the backend user's home).")],
            "A map with `session_id` (string, the id every other notebook, kernel and widget method takes) and `snapshot` (map, the session as it stands): `id` (the session id), `path` (string), `cells` (array of maps with `id`, `cell_type` (`code`, `markdown` or `raw`), `source`, `execution_count` (integer or nil), `outputs` (array of nbformat output maps) and `metadata`), `kernel_name` (string or nil, the notebook's kernelspec name), `metadata` (the notebook's metadata map) and `widgets` (array of widget models: `model_id`, `model_name`, `model_module`, `model_module_version`, `state` (map), `buffers` (array of maps with `encoding` (`base64`), `path` and `data`) and `live` (true while the session's current kernel owns the model))."),
        method("Notebooks", "close",
            "Closes a session: its kernel, if any, is killed (no `kernel_event` tells of that exit) and the session is forgotten. No widget message reaches the kernel from now on. A session that is not open is not an error.",
            &[SESSION],
            OK),
        method("Notebooks", "snapshot",
            "The session as it stands now: the same map `open` returns as `snapshot`. Error: `session not found`.",
            &[SESSION],
            "The snapshot map described under `open` (`id`, `path`, `cells`, `kernel_name`, `metadata`, `widgets`)."),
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
            "An array of kernelspec maps: `name`, `path` (the kernelspec's directory), `argv` (array of strings, with a `{connection_file}` placeholder), `display_name`, `language`, `interrupt_mode` (string or nil), `env` (map of strings) and `metadata` (map, or nil when the kernelspec has none)."),
        method("Kernels", "kernel_open",
            "Opens a session that is only a kernel, with no notebook and no file, running in a directory: the kernel of a script. `start_kernel` gives it a kernel with the `language` or `kernel_name` of the request. Errors: `cwd required` and `no such directory: <path>`.",
            &[req("cwd", "string", "The directory the kernel runs in (a leading `~/` is the backend user's home).")],
            "A map with `session_id` (string)."),
        method("Kernels", "start_kernel",
            "Starts a kernel for the session and tells it with a `started` kernel_event before any event of the new kernel. A kernel the session already has is killed and replaced. The kernelspec is `python_path` when it is given; else a project environment of the notebook's directory when `auto_venv` is true, a kernel name is not given and the language is Python; else `kernel_name`, else the notebook's own kernelspec name, else the language's usual kernel (`python3`, `julia`, `ir`). A name that no kernelspec has exactly is tried as the start of a longer name (`julia` finds `julia-1.12`), then by language (the first kernelspec of that language). An environment with no ipykernel gets it installed first, and `user_message` notes tell of that. The kernel runs in the notebook's directory, or in the `cwd` of a `kernel_open` session. The widget models of the previous kernel become dead (a `reset` widget_event). Error: `no kernelspec found for '<name>' (and no fallback by language)`.",
            &[
                SESSION,
                opt("python_path", "string", "A Python interpreter to run `ipykernel_launcher` with; no kernelspec is needed. A path under a `.pixi` directory is named `pixi-python`, any other `venv-python`."),
                opt("kernel_name", "string", "The kernelspec name to start."),
                opt("language", "string", "The language to start when the session's notebook has none (a `kernel_open` session has none): `python`, `julia`, `r` or any language a kernelspec declares."),
                opt("auto_venv", "boolean", "Prefer the project environment closest to the notebook's directory when no kernel name is given. Default false."),
            ],
            "A map with `kernel_name` (string, the kernelspec that started), `language` (string) and `argv` (array of strings, the launch command)."),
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
            ],
            "As `start_kernel`: a map with `kernel_name`, `language` and `argv`."),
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
            "Asks the kernel for completions at a cursor position. Errors: `kernel not started`, and `complete_request timed out` after 2 seconds.",
            &[
                SESSION,
                req("code", "string", "The text before and after the cursor."),
                req("cursor_pos", "integer", "The cursor's offset in `code`, in characters (the Jupyter `cursor_pos`)."),
            ],
            "The kernel's `complete_reply`: a map with `status`, `matches` (array of strings), `cursor_start`, `cursor_end` and `metadata`."),
        method("Execution", "inspect",
            "Asks the kernel for the documentation of the object at a cursor position. Errors: `kernel not started`, and `inspect_request timed out` after 2 seconds.",
            &[
                SESSION,
                req("code", "string", "The text before and after the cursor."),
                req("cursor_pos", "integer", "The cursor's offset in `code`, in characters (the Jupyter `cursor_pos`)."),
                opt("detail_level", "integer", "0 (the default) for a short answer, 1 for the full one."),
            ],
            "The kernel's `inspect_reply`: a map with `status`, `found` (boolean), `data` (map of MIME type to text) and `metadata`."),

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
    /// cannot see. Empty unless a handler reads a key through a variable.
    pub const UNSCANNED: &[(&str, &str, &str)] = &[
        ("widget_update", "buffers", "The reader takes `buffers` out of the params (split_buffers) before the handler runs, so no handler reads it."),
        ("widget_custom", "buffers", "The reader takes `buffers` out of the params (split_buffers) before the handler runs, so no handler reads it."),
    ];
}

#[cfg(test)]
mod tests {
    use super::FrameReader;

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
}
