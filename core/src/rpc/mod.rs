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

        // Writer task — owns stdout. Frame each message as <u32 BE length><payload>.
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
            1 => { /* responses ignored — we don't make requests from core */ }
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
            "list_kernels" => self.list_kernels(p),
            "open" => self.open(p).await,
            "close" => self.close(p).await,
            "snapshot" => self.snapshot(p),
            "start_kernel" => self.start_kernel(p).await,
            "stop_kernel" => self.stop_kernel(p).await,
            "interrupt_kernel" => self.interrupt_kernel(p).await,
            "restart_kernel" => self.restart_kernel(p).await,
            "execute" => self.execute(p).await,
            "execute_silent" => self.execute_silent(p).await,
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
    matches!(method, "widget_update" | "widget_custom").then_some((msgid, method))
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
