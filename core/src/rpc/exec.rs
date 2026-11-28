//! Kernel lifecycle and code execution RPCs.

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value as Json};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use super::Server;
use crate::kernel::{Kernel, KernelEvent};
use crate::kernel::kernelspec;
use crate::session::{Session, WidgetPre};
use crate::widgets::Effect;

/// The kernelspec for an interpreter handed over as `python_path`. Nothing is
/// registered for it: argv launches `python -m ipykernel_launcher` with the
/// usual `{connection_file}` substitution, the way `ipykernel install` writes
/// one. An interpreter under a `.pixi` directory belongs to a Pixi env and is
/// named so (`pixi-python`, shown as "Python (Pixi)"); any other is a venv
/// (`venv-python`, "Python (venv)"). `path` is the env root: the
/// interpreter's directory, or its parent when that is `bin` or `Scripts`
/// (Pixi puts `python.exe` at the root of the env on Windows).
fn python_path_spec(py: String) -> kernelspec::KernelSpec {
    let path_buf = std::path::PathBuf::from(&py);
    let dir = path_buf.parent();
    let in_bin = dir
        .and_then(|d| d.file_name())
        .map_or(false, |n| n == "bin" || n.to_string_lossy().eq_ignore_ascii_case("Scripts"));
    let root = if in_bin { dir.and_then(|d| d.parent()) } else { dir }
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| path_buf.clone());
    // Identify Pixi environments from the interpreter path.
    let is_pixi = path_buf
        .components()
        .any(|component| component.as_os_str() == ".pixi");
    let (name, display_name) = if is_pixi {
        ("pixi-python", "Python (Pixi)")
    } else {
        ("venv-python", "Python (venv)")
    };
    kernelspec::KernelSpec {
        name: name.to_string(),
        path: root,
        argv: vec![
            py,
            "-m".to_string(),
            "ipykernel_launcher".to_string(),
            "-f".to_string(),
            "{connection_file}".to_string(),
        ],
        display_name: display_name.to_string(),
        language: "python".to_string(),
        interrupt_mode: None,
        env: std::collections::HashMap::new(),
        metadata: serde_json::Value::Null,
    }
}

/// A test knob: `JUPYNVIM_TEST_PUMP_DELAY_US` makes each event pump sleep that
/// many microseconds after every event it takes, so a test can make the
/// pump slower than a kernel and keep events queued (read once per pump).
fn pump_delay() -> Option<Duration> {
    let us: u64 = std::env::var("JUPYNVIM_TEST_PUMP_DELAY_US").ok()?.trim().parse().ok()?;
    (us > 0).then(|| Duration::from_micros(us))
}

/// How long stream text waits for more of it before it goes out: 16 ms from
/// the first chunk of a batch.
const BATCH_WINDOW: Duration = Duration::from_millis(16);
/// A batch that reaches this many bytes goes out at once (a notification of
/// that size decodes in about a millisecond).
const BATCH_CAP: usize = 1 << 20;

/// Stream text of one parent and name that the pump holds back for the
/// window. `msg_id` is the first chunk's.
struct Batch {
    parent: String,
    name: String,
    msg_id: String,
    text: String,
    since: tokio::time::Instant,
}

impl Server {
    pub(super) fn list_kernels(&self, p: Json) -> Result<Json> {
        // Optional `dir` (a notebook's directory): include kernels from
        // project-local envs (.venv/venv/env and Pixi's default env, walking
        // up) in the listing.
        let dir = p
            .get("dir")
            .and_then(|v| v.as_str())
            .map(|s| {
                if let Some(rest) = s.strip_prefix("~/") {
                    dirs::home_dir().map(|h| h.join(rest)).unwrap_or_else(|| PathBuf::from(s))
                } else {
                    PathBuf::from(s)
                }
            });
        let specs = kernelspec::discover_for_dir(dir.as_deref());
        Ok(serde_json::to_value(specs)?)
    }

    pub(super) async fn start_kernel(self: Arc<Self>, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?
            .to_string();
        let session = self
            .sessions
            .get(&sid)
            .ok_or_else(|| anyhow!("session not found"))?
            .clone();

        // python_path bypasses kernelspec registry entirely. The frontend
        // uses this to point at a project-local .venv/bin/python (or a Pixi
        // env's python) without requiring
        // `python -m ipykernel install --user --name foo` first.
        // Constructed kernelspec mimics what `ipykernel install` would
        // produce: argv launches python -m ipykernel_launcher with the
        // standard {connection_file} substitution.
        let spec = if let Some(py) = p.get("python_path").and_then(|v| v.as_str()) {
            python_path_spec(py.to_string())
        } else {
            let explicit = p.get("kernel_name").and_then(|v| v.as_str());
            let nb_dir = session.path.parent().map(|d| d.to_path_buf());
            let language = session.notebook.read().kernel_language();
            // Auto-venv (backend side, so it works for REMOTE notebooks too):
            // with no explicitly chosen kernel and a python notebook, a
            // project-local env (.venv/venv/env, then Pixi's default env, in
            // each dir walking up from the notebook) takes priority, with the
            // same semantics as the frontend's local detection. Explicit
            // picker choices always win.
            let auto_venv = p.get("auto_venv").and_then(|v| v.as_bool()).unwrap_or(false);
            let is_python = language.as_deref().map_or(true, |l| l.eq_ignore_ascii_case("python"));
            let auto = if explicit.is_none() && auto_venv && is_python {
                nb_dir.as_deref().and_then(kernelspec::closest_project_python_kernel)
            } else {
                None
            };
            if let Some(spec) = auto {
                tracing::info!("auto_venv: using {}", spec.argv.first().map(|s| s.as_str()).unwrap_or("?"));
                spec
            } else {
                // Pick kernel: explicit > metadata > python3
                let name = explicit
                    .map(|s| s.to_string())
                    .or_else(|| session.notebook.read().kernel_name())
                    .unwrap_or_else(|| "python3".to_string());
                // Resolve with version-tolerant fallback so a notebook saved
                // with kernelspec name "julia" or "julia-1.10" still opens on
                // a machine with only julia-1.12. Resolution includes
                // project-venv kernels for this notebook's dir, so names
                // chosen in the picker (e.g. "python3-myproj-.venv") start.
                kernelspec::discover_with_fallback_in(&name, language.as_deref(), nb_dir.as_deref())
                    .ok_or_else(|| anyhow!("no kernelspec found for '{name}' (and no fallback by language)"))?
            }
        };

        // Synthesized env kernels (env listed without ipykernel): make sure
        // ipykernel is importable, installing it into the env on first use.
        // Zero-setup parity with VSCode's "install ipykernel?" flow, minus
        // the prompt. One-time per env; a normal start after that.
        if spec
            .metadata
            .pointer("/jupynvim/ensure_ipykernel")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
        {
            if let Some(py) = spec.argv.first().cloned() {
                let probe = crate::kernel::command(&py)
                    .args(["-c", "import ipykernel"])
                    .output()
                    .await;
                let have = matches!(probe, Ok(ref o) if o.status.success());
                if !have {
                    tracing::info!("installing ipykernel into {}", py);
                    self.notify("user_message", json!({
                        "level": "info",
                        "text": format!("installing ipykernel into this env (one-time, can take a minute)...\n  {py}"),
                    })).await;
                    let out = crate::kernel::command(&py)
                        .args(["-m", "pip", "install", "ipykernel"])
                        .output()
                        .await
                        .with_context(|| format!("running {py} -m pip install ipykernel"))?;
                    if !out.status.success() {
                        return Err(anyhow!(
                            "auto-install of ipykernel into this env failed:\n{}",
                            String::from_utf8_lossy(&out.stderr)
                        ));
                    }
                    self.notify("user_message", json!({
                        "level": "info",
                        "text": "ipykernel installed; starting kernel...",
                    })).await;
                }
            }
        }

        let cwd = session.path.parent().map(|p| p.to_path_buf());
        let kernel = Kernel::launch(spec, cwd).await?;
        // Taken before the kernel moves into its slot: the widget path sends
        // through this sender, never through the kernel.
        let comm_sender = kernel.comm_sender();
        let kernel_name = kernel.spec().name.clone();
        // What actually started, which after a picker switch or a language
        // fallback is not what the notebook's metadata says.
        let language = kernel.spec().language.clone();
        let argv = kernel.spec().argv.clone();
        let rx = kernel
            .take_events()
            .await
            .ok_or_else(|| anyhow!("kernel events already taken"))?;
        let kernel_session = kernel.session().to_string();

        let kgen = {
            let mut slot = session.kernel.write().await;
            // From here on only this kernel's events reach a cell: a kernel
            // this one replaces sends none, whatever it still had on its way.
            let kgen = session.retire_kernel();
            // Drop alone doesn't kill the child process; only Kernel::kill
            // does. Without explicit kill, re-calling start_kernel orphans
            // the previous ipykernel_launcher (process leak).
            if let Some(old) = slot.take() {
                let _ = old.kill().await;
            }
            *slot = Some(kernel);
            kgen
        };

        // close removes the session before it takes the kernel out. A kernel
        // stored after that close is invisible to it, so the session must be
        // checked here: a session that is no longer registered keeps no kernel.
        let registered = self
            .sessions
            .get(&sid)
            .is_some_and(|s| Arc::ptr_eq(s.value(), &session));
        if !registered {
            if let Some(k) = session.kernel.write().await.take() {
                let _ = k.kill().await;
            }
            return Err(anyhow!("session {sid} was closed while its kernel was starting"));
        }

        // Every model of the previous kernel is dead from here on, so a widget
        // request in between is refused rather than sent to a kernel that does
        // not know the comm. Then the new kernel's sender is installed.
        let reset = session.widgets_reset();
        self.run_widget_effects(&session, &sid, reset);
        *session.widgets.comm_tx.write() = Some(comm_sender);
        let gen = session.widgets.store.lock().gen();

        // Spawn event pump: kernel events → session → frontend notifications.
        // It also reports the kernel's exit, once the kernel's last output
        // has gone through it (a kernel that exits by itself, a crash, the
        // system out of memory, exit() in a cell, leaves the session with no
        // kernel).
        tokio::spawn(self.clone().run_pump(
            session.clone(),
            sid.clone(),
            gen,
            kgen,
            kernel_session,
            rx,
            pump_delay(),
        ));

        Ok(json!({ "kernel_name": kernel_name, "language": language, "argv": argv }))
    }

    /// The event pump of the kernel of generation `kgen` (`gen`: the widget
    /// store's generation it started with). It reads `rx` until the kernel's
    /// exit marker (or the channel's end) and sends stream text in batches:
    /// chunks of one parent and name join and go out as one event when
    /// BATCH_WINDOW has passed since the first of them, or at once when they
    /// reach BATCH_CAP. Every event that does not join the batch flushes it
    /// first, so the notebook model and the frontend see the order of the
    /// kernel exactly. The generation moving on (a stop, a restart, a new
    /// kernel) drops the batch at its flush, with the events behind it. The
    /// exit marker flushes the batch, reports the exit and ends the pump:
    /// every event the kernel left in the channel has gone out before the
    /// frontend hears of the exit.
    async fn run_pump(
        self: Arc<Self>,
        session: Arc<Session>,
        sid: String,
        gen: u64,
        kgen: u64,
        kernel_session: String,
        mut rx: tokio::sync::mpsc::UnboundedReceiver<KernelEvent>,
        delay: Option<Duration>,
    ) {
        let mut batch: Option<Batch> = None;
        // one timer for the whole pump, set when a batch opens
        let timer = tokio::time::sleep(BATCH_WINDOW);
        tokio::pin!(timer);
        loop {
            let ev = tokio::select! {
                // the channel first: the timer is checked after every event
                // below, so a flood that keeps the channel ready cannot starve it
                biased;
                ev = rx.recv() => ev,
                () = &mut timer, if batch.is_some() => {
                    self.flush_batch(&session, &sid, kgen, &mut batch).await;
                    continue;
                }
            };
            let Some(ev) = ev else { break };
            if matches!(ev, KernelEvent::Exited) {
                self.flush_batch(&session, &sid, kgen, &mut batch).await;
                self.kernel_exited(&session, &sid, kgen, &kernel_session).await;
                return;
            }
            if self.pump_take(&session, &sid, gen, kgen, ev, &mut batch).await {
                timer.as_mut().reset(batch.as_ref().map_or_else(tokio::time::Instant::now, |b| b.since) + BATCH_WINDOW);
            }
            if batch.as_ref().is_some_and(|b| b.since + BATCH_WINDOW <= tokio::time::Instant::now()) {
                self.flush_batch(&session, &sid, kgen, &mut batch).await;
            }
            if let Some(d) = delay {
                tokio::time::sleep(d).await;
            }
        }
        self.flush_batch(&session, &sid, kgen, &mut batch).await;
        tracing::info!("kernel events channel closed for session {sid}");
    }

    /// One event of the pump: a stream chunk joins `batch` (and opens it when
    /// none is open: returns true then, so the caller sets the timer); any
    /// other event flushes the batch and goes out as before. A chunk that
    /// the widget path takes or that no cell owns is not batched: it is such
    /// an event.
    async fn pump_take(
        self: &Arc<Self>,
        session: &Arc<Session>,
        sid: &str,
        gen: u64,
        kgen: u64,
        ev: KernelEvent,
        batch: &mut Option<Batch>,
    ) -> bool {
        if !matches!(ev, KernelEvent::Stream { .. }) {
            self.flush_batch(session, sid, kgen, batch).await;
            if let Some(note) = self.pump_event(session, sid, gen, kgen, &ev) {
                self.notify("kernel_event", note).await;
            }
            return false;
        }
        // the widget step runs in the order the events came; what it finds
        // decides whether the chunk joins
        let pre = session.widget_pre(&ev, gen);
        match ev {
            KernelEvent::Stream { msg_id, parent_msg_id: Some(parent), name, text }
                if !pre.consumed
                    && pre.effects.is_empty()
                    && (session.msg_to_cell.contains_key(&parent) || session.widgets.comm_cell.contains_key(&parent)) =>
            {
                if let Some(b) = batch.as_mut().filter(|b| b.parent == parent && b.name == name) {
                    b.text.push_str(&text);
                    if b.text.len() >= BATCH_CAP {
                        self.flush_batch(session, sid, kgen, batch).await;
                    }
                    return false;
                }
                self.flush_batch(session, sid, kgen, batch).await;
                let full = text.len() >= BATCH_CAP;
                *batch = Some(Batch { parent, name, msg_id, text, since: tokio::time::Instant::now() });
                if full {
                    self.flush_batch(session, sid, kgen, batch).await;
                }
                !full
            }
            ev => {
                self.flush_batch(session, sid, kgen, batch).await;
                if let Some(note) = self.finish_event(session, sid, kgen, &ev, pre) {
                    self.notify("kernel_event", note).await;
                }
                false
            }
        }
    }

    /// Sends the batch, if there is one, as one stream event.
    async fn flush_batch(self: &Arc<Self>, session: &Arc<Session>, sid: &str, kgen: u64, batch: &mut Option<Batch>) {
        let Some(b) = batch.take() else { return };
        let ev = KernelEvent::Stream { msg_id: b.msg_id, parent_msg_id: Some(b.parent), name: b.name, text: b.text };
        if let Some(note) = self.send_cell_event(session, sid, kgen, &ev) {
            self.notify("kernel_event", note).await;
        }
    }

    /// One event of the pump goes out now: the widget step first (comm
    /// traffic and our own messages' output end there, and a stale kernel's
    /// comm events are dropped), then the cell path. Returns the
    /// `kernel_event` note for an event no cell takes.
    fn pump_event(self: &Arc<Self>, session: &Arc<Session>, sid: &str, gen: u64, kgen: u64, ev: &KernelEvent) -> Option<Json> {
        let pre = session.widget_pre(ev, gen);
        self.finish_event(session, sid, kgen, ev, pre)
    }

    /// The rest of `pump_event` once the widget step has run: its effects,
    /// then, unless the widget path took the event, the cell path.
    fn finish_event(self: &Arc<Self>, session: &Arc<Session>, sid: &str, kgen: u64, ev: &KernelEvent, pre: WidgetPre) -> Option<Json> {
        self.run_widget_effects(session, sid, pre.effects);
        if pre.consumed {
            return None;
        }
        self.send_cell_event(session, sid, kgen, ev)
    }

    /// An event of the kernel of generation `kgen` goes to its cell: to the
    /// notebook model and to the frontend. A kernel that was stopped,
    /// replaced or found dead sends nothing more to a cell. That is checked
    /// and the cell event sent under the generation's lock, so a stop's answer
    /// (or the exit notice) follows every cell event sent before the
    /// generation moved on, and none comes after. Returns the `kernel_event`
    /// note for an event no cell takes.
    fn send_cell_event(self: &Arc<Self>, session: &Arc<Session>, sid: &str, kgen: u64, ev: &KernelEvent) -> Option<Json> {
        let current = session.kernel_gen.lock();
        if *current != kgen {
            return None;
        }
        match session.apply_event(ev) {
            Some((cell_id, payload)) => {
                let note = json!({ "session_id": sid, "cell_id": cell_id, "event": payload });
                self.notify_now("cell_event", super::json_to_mp(&note));
                None
            }
            None => Some(json!({
                "session_id": sid,
                "event": json!({ "kind": "global", "raw": format!("{ev:?}") }),
            })),
        }
    }

    /// The kernel of generation `kgen` exited. Unless a stop, a restart or a
    /// new kernel already moved the generation on (then the exit is theirs),
    /// the session's slot is emptied, so a run sent from now on is refused
    /// as "kernel not started" instead of waiting for a kernel that is gone,
    /// and the frontend is told with a `kernel_event` of kind "exited", which
    /// no event of that kernel follows. Its widget models stay, dead, as
    /// after a stop.
    async fn kernel_exited(&self, session: &Arc<crate::session::Session>, sid: &str, kgen: u64, kernel_session: &str) {
        let dead = {
            let mut slot = session.kernel.write().await;
            let mut current = session.kernel_gen.lock();
            if *current != kgen || slot.as_ref().map(|k| k.session()) != Some(kernel_session) {
                return;
            }
            *current += 1;
            let dead = slot.take();
            let note = json!({ "session_id": sid, "event": { "kind": "exited" } });
            self.notify_now("kernel_event", super::json_to_mp(&note));
            dead
        };
        tracing::warn!("kernel of session {sid} exited by itself");
        self.retire_widgets(session, sid);
        drop(dead);
    }

    /// No widget message goes to the session's kernel any more, and its
    /// models stay on screen, dead (a stop, a kernel that died).
    fn retire_widgets(&self, s: &crate::session::Session, sid: &str) {
        *s.widgets.comm_tx.write() = None;
        let reset = s.widgets_reset();
        debug_assert!(
            reset.iter().all(|e| matches!(e, Effect::Notify { .. })),
            "a widget reset sends no kernel message"
        );
        for effect in reset {
            if let Effect::Notify { event, buffers } = effect {
                self.notify_widget_event(sid, event, buffers);
            }
        }
    }

    pub(super) async fn stop_kernel(&self, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        // No widget message goes to a kernel that is being stopped.
        *s.widgets.comm_tx.write() = None;
        let k = {
            let mut slot = s.kernel.write().await;
            // None of its events reach a cell once this answers.
            s.retire_kernel();
            slot.take()
        };
        let killed = match k {
            Some(k) => k.kill().await,
            None => Ok(()),
        };
        // The models stay on screen, dead. This runs even when the kill failed.
        self.retire_widgets(&s, sid);
        killed?;
        Ok(json!({ "ok": true }))
    }

    pub(super) async fn interrupt_kernel(&self, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let guard = s.kernel.read().await;
        if let Some(k) = guard.as_ref() {
            k.interrupt().await?;
        }
        Ok(json!({ "ok": true }))
    }

    pub(super) async fn restart_kernel(self: Arc<Self>, p: Json) -> Result<Json> {
        self.stop_kernel(p.clone()).await.ok();
        self.start_kernel(p).await
    }

    pub(super) async fn execute(self: &Arc<Self>, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        let cell_id = p
            .get("cell_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("cell_id required"))?;
        let session = self
            .sessions
            .get(sid)
            .ok_or_else(|| anyhow!("no session"))?
            .clone();
        // Pull source from current cell state
        let source = {
            let nb = session.notebook.read();
            nb.cells
                .iter()
                .find(|c| c.id == cell_id)
                .map(|c| c.source.clone())
                .ok_or_else(|| anyhow!("cell not found"))?
        };
        let guard = session.kernel.read().await;
        let kernel = guard
            .as_ref()
            .ok_or_else(|| anyhow!("kernel not started"))?;
        // The captures of Output widgets that wait for the cadence reach the kernel
        // before the cell runs: the cell reads the outputs as they stand.
        let flushed = session.widgets.store.lock().flush_before_request();
        self.run_widget_effects(&session, sid, flushed);
        // Pre-generate msg_id and register routing BEFORE sending so iopub events
        // arriving immediately after will route to the correct cell.
        let msg_id = uuid::Uuid::new_v4().to_string();
        session.msg_to_cell.insert(msg_id.clone(), cell_id.to_string());
        kernel.execute_with_id(&source, msg_id.clone()).await?;
        Ok(json!({ "msg_id": msg_id }))
    }

    /// Run a code snippet on the kernel without binding to any cell. silent
    /// + store_history=false so the run does not increment the execution
    /// counter, doesn't broadcast iopub output, and stays out of the
    /// kernel's Out[N] cache. Used to inject things like the matplotlib
    /// inline magic at kernel start without polluting cell numbering.
    pub(super) async fn execute_silent(self: &Arc<Self>, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let code = p.get("code").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("code"))?;
        let session = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let guard = session.kernel.read().await;
        let kernel = guard.as_ref().ok_or_else(|| anyhow!("kernel not started"))?;
        // As in `execute`: the captures waiting for the cadence go out first.
        let flushed = session.widgets.store.lock().flush_before_request();
        self.run_widget_effects(&session, sid, flushed);
        let msg_id = uuid::Uuid::new_v4().to_string();
        kernel.execute_with_id_opts(code, msg_id.clone(), true, false).await?;
        Ok(json!({ "msg_id": msg_id }))
    }

    pub(super) async fn complete(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let code = p.get("code").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("code"))?;
        let cursor_pos = p
            .get("cursor_pos")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| anyhow!("cursor_pos"))? as usize;
        let session = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let guard = session.kernel.read().await;
        let kernel = guard.as_ref().ok_or_else(|| anyhow!("kernel not started"))?;
        let reply = kernel.complete(code, cursor_pos).await?;
        Ok(reply)
    }

    pub(super) async fn inspect(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id"))?;
        let code = p.get("code").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("code"))?;
        let cursor_pos = p
            .get("cursor_pos")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| anyhow!("cursor_pos"))? as usize;
        let detail_level = p.get("detail_level").and_then(|v| v.as_u64()).unwrap_or(0) as u8;
        let session = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let guard = session.kernel.read().await;
        let kernel = guard.as_ref().ok_or_else(|| anyhow!("kernel not started"))?;
        let reply = kernel.inspect(code, cursor_pos, detail_level).await?;
        Ok(reply)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    /// A server whose output channel the test reads, with one session whose
    /// only cell `c` owns the request "m1".
    fn pump_fixture() -> (Arc<Server>, Arc<crate::session::Session>, tokio::sync::mpsc::UnboundedReceiver<rmpv::Value>) {
        let server = Server::new();
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        // the awaited path (`notify`) leads to the same channel as `notify_now`
        *server.out_tx.try_lock().expect("a new server's output lock is free") = Some(tx.clone());
        let _ = server.out.set(tx);
        let session = crate::session::Session::open("s".into(), PathBuf::from("jupynvim-pump-test-no-such.ipynb"))
            .expect("an empty session opens");
        session.notebook.write().cells[0].id = "c".into();
        session.msg_to_cell.insert("m1".into(), "c".into());
        server.sessions.insert("s".into(), session.clone());
        (server, session, rx)
    }

    fn stream(text: &str) -> crate::kernel::KernelEvent {
        crate::kernel::KernelEvent::Stream {
            msg_id: "o".into(),
            parent_msg_id: Some("m1".into()),
            name: "stdout".into(),
            text: text.into(),
        }
    }

    fn cell_events(rx: &mut tokio::sync::mpsc::UnboundedReceiver<rmpv::Value>) -> usize {
        let mut n = 0;
        while let Ok(m) = rx.try_recv() {
            if let rmpv::Value::Array(a) = m {
                if a.get(1).and_then(|v| v.as_str()) == Some("cell_event") {
                    n += 1;
                }
            }
        }
        n
    }

    #[test]
    fn a_retired_kernel_sends_no_cell_event() {
        let (server, session, mut rx) = pump_fixture();
        let kgen = session.retire_kernel();
        let gen = session.widgets.store.lock().gen();
        assert!(server.pump_event(&session, "s", gen, kgen, &stream("one\n")).is_none());
        assert_eq!(cell_events(&mut rx), 1, "the current kernel's output reaches the frontend");
        assert_eq!(session.notebook.read().cells[0].outputs.len(), 1, "and the notebook");
        // a stop, a restart or the kernel's death moves the generation on
        session.retire_kernel();
        assert!(server.pump_event(&session, "s", gen, kgen, &stream("two\n")).is_none());
        assert_eq!(cell_events(&mut rx), 0, "an event of a retired kernel is not sent");
        let nb = session.notebook.read();
        assert_eq!(nb.cells[0].outputs.len(), 1, "nor applied to the notebook");
        assert_eq!(nb.cells[0].outputs[0]["text"], "one\n");
    }

    /// The stop's side: the generation moved on, then its answer sent. A pump
    /// running all the while on another thread never sends a cell event
    /// after that answer (the check and the send are one step under the
    /// lock). Each round races the two; the order holds in every one.
    #[test]
    fn no_cell_event_follows_the_answer_of_a_stop() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        for round in 0..200 {
            let (server, session, mut rx) = pump_fixture();
            let kgen = session.retire_kernel();
            let gen = session.widgets.store.lock().gen();
            let stop = Arc::new(AtomicBool::new(false));
            let sent = Arc::new(AtomicUsize::new(0));
            let (s2, sess2, stop2, sent2) = (server.clone(), session.clone(), stop.clone(), sent.clone());
            let pump = std::thread::spawn(move || {
                while !stop2.load(Ordering::Acquire) {
                    s2.pump_event(&sess2, "s", gen, kgen, &stream("x"));
                    sent2.fetch_add(1, Ordering::Release);
                }
            });
            while sent.load(Ordering::Acquire) < 3 {
                std::thread::yield_now();
            }
            session.retire_kernel();
            server.notify_now("answer", rmpv::Value::Nil);
            stop.store(true, Ordering::Release);
            pump.join().expect("the pump thread ends");
            let mut answered = false;
            while let Ok(m) = rx.try_recv() {
                if let rmpv::Value::Array(a) = m {
                    match a.get(1).and_then(|v| v.as_str()) {
                        Some("answer") => answered = true,
                        Some("cell_event") => assert!(!answered, "round {round}: a cell event came after the stop's answer"),
                        _ => {}
                    }
                }
            }
            assert!(answered);
        }
    }

    #[test]
    fn a_new_kernel_retires_the_one_it_replaces() {
        let (server, session, mut rx) = pump_fixture();
        let old = session.retire_kernel();
        let new = session.retire_kernel();
        let gen = session.widgets.store.lock().gen();
        server.pump_event(&session, "s", gen, old, &stream("late\n"));
        assert_eq!(cell_events(&mut rx), 0, "the replaced kernel's late event is dropped");
        server.pump_event(&session, "s", gen, new, &stream("now\n"));
        assert_eq!(cell_events(&mut rx), 1, "the new kernel's event is sent");
    }

    // ---- the pump's batches (v0.5.0 w2-coalesce) -------------------------
    //
    // Stream text is sent in batches: chunks of one parent and name join and
    // go out 16 ms after the first of them, and every event the batch does
    // not take flushes it first, so the notebook model and the frontend see
    // the order of the kernel. These tests run the pump task on a paused
    // clock.

    use serde_json::Value as J;
    use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender};

    /// The messages the server sent so far: method and params.
    fn drain_sent(rx: &mut UnboundedReceiver<rmpv::Value>) -> Vec<(String, J)> {
        let mut out = Vec::new();
        while let Ok(m) = rx.try_recv() {
            if let rmpv::Value::Array(a) = m {
                let method = a.get(1).and_then(|v| v.as_str()).unwrap_or("").to_string();
                let params = match a.get(2) {
                    Some(rmpv::Value::Array(p)) => p.first().map(super::super::mp_to_json).unwrap_or(J::Null),
                    _ => J::Null,
                };
                out.push((method, params));
            }
        }
        out
    }

    /// One line per message: a cell event as its kind (and text for a stream,
    /// its name first), a widget event as `widget:<kind>`, a note as
    /// `note:<kind>`.
    fn describe(msgs: &[(String, J)]) -> Vec<String> {
        msgs.iter()
            .map(|(method, p)| match method.as_str() {
                "cell_event" => {
                    let e = &p["event"];
                    match e["kind"].as_str().unwrap_or("?") {
                        "stream" => format!("stream:{}:{}", e["name"].as_str().unwrap_or("?"), e["text"].as_str().unwrap_or("?")),
                        k => k.to_string(),
                    }
                }
                "widget_event" => format!("widget:{}", p["event"]["kind"].as_str().unwrap_or("?")),
                "kernel_event" => format!("note:{}", p["event"]["kind"].as_str().unwrap_or("?")),
                m => m.to_string(),
            })
            .collect()
    }

    struct PumpRig {
        server: Arc<Server>,
        session: Arc<Session>,
        out: UnboundedReceiver<rmpv::Value>,
        tx: UnboundedSender<KernelEvent>,
        task: tokio::task::JoinHandle<()>,
        kgen: u64,
        gen: u64,
    }

    impl PumpRig {
        fn start(delay: Option<Duration>) -> PumpRig {
            let (server, session, out) = pump_fixture();
            let kgen = session.retire_kernel();
            let gen = session.widgets.store.lock().gen();
            let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
            let task = tokio::spawn(server.clone().run_pump(session.clone(), "s".into(), gen, kgen, "ks".into(), rx, delay));
            PumpRig { server, session, out, tx, task, kgen, gen }
        }

        fn send(&self, ev: KernelEvent) {
            self.tx.send(ev).expect("the pump still reads");
        }

        fn sent(&mut self) -> Vec<String> {
            describe(&drain_sent(&mut self.out))
        }

        /// The text of the cell's stream outputs, one string per output.
        fn model(&self) -> Vec<String> {
            self.session.notebook.read().cells[0]
                .outputs
                .iter()
                .map(|o| match o["output_type"].as_str() {
                    Some("stream") => format!("{}:{}", o["name"].as_str().unwrap_or("?"), o["text"].as_str().unwrap_or("?")),
                    Some(t) => t.to_string(),
                    None => "?".to_string(),
                })
                .collect()
        }
    }

    async fn ms(n: u64) {
        tokio::time::sleep(Duration::from_millis(n)).await;
    }

    fn named(parent: &str, name: &str, text: &str) -> KernelEvent {
        KernelEvent::Stream {
            msg_id: "o".into(),
            parent_msg_id: Some(parent.into()),
            name: name.into(),
            text: text.into(),
        }
    }

    /// Member 1 and 6: chunks of one parent and name join; they go out as one
    /// event 16 ms after the first, and not before.
    #[tokio::test(start_paused = true)]
    async fn chunks_of_one_stream_join_and_go_out_16_ms_after_the_first() {
        let mut rig = PumpRig::start(None);
        let mut joined = String::new();
        for i in 0..100 {
            let line = format!("line {i}\n");
            joined.push_str(&line);
            rig.send(stream(&line));
        }
        ms(15).await;
        assert!(rig.sent().is_empty(), "text went out before the 16 ms window ended");
        ms(2).await;
        assert_eq!(rig.sent(), vec![format!("stream:stdout:{joined}")], "100 chunks are not one event");
        assert_eq!(rig.model(), vec![format!("stdout:{joined}")]);
    }

    /// Member 6: the window counts from the first chunk of the batch, not from
    /// the last one, and the next chunk after a flush starts a new window.
    #[tokio::test(start_paused = true)]
    async fn the_window_counts_from_the_first_chunk() {
        let mut rig = PumpRig::start(None);
        rig.send(stream("a"));
        ms(10).await;
        rig.send(stream("b"));
        ms(7).await; // 17 ms after "a"
        assert_eq!(rig.sent(), vec!["stream:stdout:ab"], "the window did not end 16 ms after the first chunk");
        ms(3).await;
        rig.send(stream("c")); // 20 ms after "a", a new window
        ms(15).await;
        assert!(rig.sent().is_empty(), "a chunk after a flush went out before its own window ended");
        ms(2).await;
        assert_eq!(rig.sent(), vec!["stream:stdout:c"]);
    }

    /// Member 6: a flood never starves the deadline. The pump has an event
    /// ready at every turn here (each takes it 1 ms), so only the check after
    /// each event can end the window.
    #[tokio::test(start_paused = true)]
    async fn a_flood_does_not_starve_the_window() {
        let mut rig = PumpRig::start(Some(Duration::from_millis(1)));
        for _ in 0..200 {
            rig.send(stream("x"));
        }
        ms(40).await; // the pump has taken about 40 of the 200
        let first = rig.sent();
        assert!(!first.is_empty(), "no stream went out in 40 ms of a flood: the window starved");
        assert!(first.len() <= 3, "{} events in 40 ms: the window is shorter than 16 ms", first.len());
        ms(400).await;
        let rest = rig.sent();
        let total: usize = first.iter().chain(rest.iter()).map(|l| l.trim_start_matches("stream:stdout:").len()).sum();
        assert_eq!(total, 200, "text was lost or repeated");
        assert!(first.len() + rest.len() <= 14, "{} events for 200 ms of a flood: more than one per window", first.len() + rest.len());
    }

    /// Member 2: a stream of another name or another parent flushes the batch
    /// first, and starts the next one.
    #[tokio::test(start_paused = true)]
    async fn a_stream_of_another_name_or_parent_flushes_the_batch_first() {
        let mut rig = PumpRig::start(None);
        rig.session.msg_to_cell.insert("m2".into(), "c".into());
        rig.send(named("m1", "stdout", "a"));
        rig.send(named("m1", "stdout", "b"));
        rig.send(named("m1", "stderr", "c"));
        rig.send(named("m1", "stderr", "d"));
        rig.send(named("m2", "stderr", "e"));
        rig.send(named("m2", "stdout", "f"));
        ms(1).await;
        assert_eq!(
            rig.sent(),
            vec!["stream:stdout:ab", "stream:stderr:cd", "stream:stderr:e"],
            "each change of name or parent flushes what came before"
        );
        ms(17).await;
        assert_eq!(rig.sent(), vec!["stream:stdout:f"]);
        assert_eq!(rig.model(), vec!["stdout:ab", "stderr:cde", "stdout:f"], "the model holds them as the kernel wrote them");
    }

    fn display(id: Option<&str>) -> KernelEvent {
        KernelEvent::DisplayData {
            msg_id: "d".into(),
            parent_msg_id: Some("m1".into()),
            data: json!({ "text/plain": "x" }),
            metadata: json!({}),
            transient: id.map(|i| json!({ "display_id": i })).unwrap_or(json!({})),
        }
    }

    /// Member 3: every kind of cell event flushes the batch and keeps its
    /// place between the streams around it.
    #[tokio::test(start_paused = true)]
    async fn every_other_cell_event_flushes_the_batch_and_keeps_its_place() {
        let m1 = || Some("m1".to_string());
        let kinds: Vec<(&str, KernelEvent)> = vec![
            ("display_data", display(None)),
            (
                "execute_result",
                KernelEvent::ExecuteResult {
                    msg_id: "r".into(),
                    parent_msg_id: m1(),
                    execution_count: 3,
                    data: json!({ "text/plain": "3" }),
                    metadata: json!({}),
                },
            ),
            (
                "error",
                KernelEvent::Error {
                    msg_id: "e".into(),
                    parent_msg_id: m1(),
                    ename: "E".into(),
                    evalue: "v".into(),
                    traceback: vec![],
                },
            ),
            ("clear_output", KernelEvent::ClearOutput { parent_msg_id: m1(), wait: false }),
            ("clear_output", KernelEvent::ClearOutput { parent_msg_id: m1(), wait: true }),
            (
                "update_display_data",
                KernelEvent::UpdateDisplayData {
                    msg_id: "u".into(),
                    parent_msg_id: m1(),
                    data: json!({ "text/plain": "y" }),
                    metadata: json!({}),
                    transient: json!({ "display_id": "d1" }),
                },
            ),
            ("status", KernelEvent::Status { execution_state: "busy".into(), parent_msg_id: m1() }),
            ("status", KernelEvent::Status { execution_state: "idle".into(), parent_msg_id: m1() }),
            ("execute_input", KernelEvent::ExecuteInput { parent_msg_id: m1(), execution_count: 4, code: "1".into() }),
            ("execute_reply", KernelEvent::ExecuteReply { parent_msg_id: m1(), status: "ok".into(), execution_count: 4 }),
            ("kernel_info", KernelEvent::KernelInfo { parent_msg_id: m1(), info: json!({}) }),
        ];
        for (i, (kind, ev)) in kinds.into_iter().enumerate() {
            let mut rig = PumpRig::start(None);
            // a display with an id for update_display_data to find
            rig.send(display(Some("d1")));
            ms(1).await;
            assert_eq!(rig.sent(), vec!["display_data"]);
            rig.send(stream("a\n"));
            rig.send(ev);
            rig.send(stream("b\n"));
            ms(1).await;
            assert_eq!(
                rig.sent(),
                vec!["stream:stdout:a\n".to_string(), kind.to_string()],
                "case {i} ({kind}): the stream before it was not flushed, or it was held back"
            );
            ms(17).await;
            assert_eq!(rig.sent(), vec!["stream:stdout:b\n"], "case {i} ({kind}): the stream after it");
        }
    }

    /// The model sees the same order as the frontend: a stream, a display, a
    /// stream, and clear_output(wait=True) between two streams.
    #[tokio::test(start_paused = true)]
    async fn the_model_keeps_the_order_of_streams_and_other_outputs() {
        let mut rig = PumpRig::start(None);
        rig.send(stream("a\n"));
        rig.send(display(None));
        rig.send(stream("b\n"));
        rig.send(stream("c\n"));
        ms(20).await;
        assert_eq!(rig.model(), vec!["stdout:a\n", "display_data", "stdout:b\nc\n"]);
        rig.send(KernelEvent::ClearOutput { parent_msg_id: Some("m1".into()), wait: true });
        rig.send(stream("d\n"));
        rig.send(stream("e\n"));
        ms(20).await;
        assert_eq!(rig.model(), vec!["stdout:d\ne\n"], "the deferred clear_output replaces what was there with the new frame");
        let sent = drain_sent(&mut rig.out);
        let last = sent.last().expect("a cell event");
        assert_eq!(last.1["event"]["clear_first"], json!(true), "the frame after clear_output(wait=True) lost its clear_first");
    }

    fn comm_open(comm_id: &str, state: J) -> KernelEvent {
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

    /// Member 4: an event the widget path takes (comm traffic, the output an
    /// Output widget captures) flushes the batch first, and its effects follow
    /// the flushed stream.
    #[tokio::test(start_paused = true)]
    async fn events_of_the_widget_path_flush_the_batch_first() {
        let mut rig = PumpRig::start(None);
        rig.send(stream("a\n"));
        rig.send(comm_open("out1", json!({ "_model_name": "OutputModel", "msg_id": "cap1", "outputs": [] })));
        rig.send(stream("b\n"));
        // the Output widget captures what the kernel prints for "cap1"
        rig.send(named("cap1", "stdout", "inside\n"));
        rig.send(stream("c\n"));
        ms(1).await;
        let got = rig.sent();
        assert_eq!(
            got.iter().map(|l| if l.starts_with("widget:") { "widget" } else { l.as_str() }).collect::<Vec<_>>(),
            ["stream:stdout:a\n", "widget", "stream:stdout:b\n", "widget"],
            "the widget path overtook a stream before it: {got:?}"
        );
        assert_eq!(rig.model(), vec!["stdout:a\nb\n"], "the captured output reached the cell");
        ms(17).await;
        assert_eq!(rig.sent(), vec!["stream:stdout:c\n"]);
        assert_eq!(rig.model(), vec!["stdout:a\nb\nc\n"], "the captured text reached the cell, or a chunk was lost");
    }

    /// Member 5: a global note (an event no cell takes) flushes the batch
    /// first and follows it; a stream no cell owns is a note by itself, never
    /// joined.
    #[tokio::test(start_paused = true)]
    async fn a_global_note_flushes_the_batch_first() {
        let mut rig = PumpRig::start(None);
        rig.send(stream("a\n"));
        rig.send(KernelEvent::Status { execution_state: "idle".into(), parent_msg_id: Some("nobody".into()) });
        rig.send(named("nobody", "stdout", "x"));
        rig.send(named("nobody", "stdout", "y"));
        rig.send(KernelEvent::Stream { msg_id: "o".into(), parent_msg_id: None, name: "stderr".into(), text: "z".into() });
        ms(1).await;
        assert_eq!(
            rig.sent(),
            vec!["stream:stdout:a\n", "note:global", "note:global", "note:global", "note:global"],
            "a note overtook the stream before it, or text no cell owns was joined"
        );
    }

    /// Member 7: a batch that reaches 1 MiB goes out at once.
    #[tokio::test(start_paused = true)]
    async fn a_batch_of_1_mib_goes_out_at_once() {
        let mut rig = PumpRig::start(None);
        let big = "x".repeat(600 * 1024);
        rig.send(stream(&big));
        ms(1).await;
        assert!(rig.sent().is_empty(), "600 KiB went out before the window ended");
        rig.send(stream(&big));
        ms(1).await;
        let got = drain_sent(&mut rig.out);
        assert_eq!(got.len(), 1, "the batch that reached 1 MiB did not go out at once");
        assert_eq!(got[0].1["event"]["text"].as_str().map(str::len), Some(1200 * 1024), "the two chunks are not one event");
        rig.send(stream("tail"));
        ms(1).await;
        assert!(rig.sent().is_empty(), "the next chunk after the cap went out at once");
        ms(17).await;
        assert_eq!(rig.sent(), vec!["stream:stdout:tail"]);
        // a chunk of 1 MiB or more goes out at once with the batch it joins
        rig.send(stream("before"));
        rig.send(stream(&"y".repeat(2 << 20)));
        ms(1).await;
        let got = drain_sent(&mut rig.out);
        assert_eq!(got.len(), 1, "a chunk over the cap waited for the window");
        assert_eq!(got[0].1["event"]["text"].as_str().map(str::len), Some(6 + (2 << 20)), "the chunk over the cap did not take its batch with it");
    }

    /// Member 10: a stop, a restart or a new kernel moves the generation on:
    /// the batch is dropped with the events queued behind it, as before.
    #[tokio::test(start_paused = true)]
    async fn a_stop_drops_the_batch_and_the_events_behind_it() {
        let mut rig = PumpRig::start(None);
        rig.send(stream("held\n"));
        ms(2).await;
        session_retire(&rig);
        rig.send(stream("behind\n"));
        rig.send(display(None));
        ms(40).await;
        assert!(rig.sent().is_empty(), "text of a stopped kernel was sent");
        assert!(rig.model().is_empty(), "text of a stopped kernel reached the notebook: {:?}", rig.model());
        // the marker of the stopped kernel ends the pump and reports nothing
        let _ = (rig.kgen, rig.gen, &rig.server);
        rig.send(KernelEvent::Exited);
        ms(1).await;
        assert!(rig.task.is_finished(), "the pump did not end at the exit marker");
        assert!(rig.sent().is_empty(), "the exit of a kernel we stopped was reported");
    }

    fn session_retire(rig: &PumpRig) {
        rig.session.retire_kernel();
    }

    /// Member 9: the channel closes: what is held goes out and the pump ends.
    #[tokio::test(start_paused = true)]
    async fn a_closed_channel_flushes_the_batch_and_ends_the_pump() {
        let rig = PumpRig::start(None);
        rig.send(stream("last\n"));
        ms(1).await;
        let PumpRig { mut out, tx, task, .. } = rig;
        drop(tx);
        ms(1).await;
        assert!(task.is_finished(), "the pump did not end with its channel");
        assert_eq!(describe(&drain_sent(&mut out)), vec!["stream:stdout:last\n"]);
    }

    /// A kernel in the session's slot, as `start_kernel` leaves it; returns
    /// what removes its dir.
    fn put_kernel(session: &Arc<Session>, ksession: &str, label: &str) -> (PathBuf, crate::kernel::connfile::BackendDir) {
        let root = std::env::temp_dir().join(format!("jvtest-pump-{}-{label}", std::process::id()));
        crate::kernel::connfile::remove_tree(&root);
        crate::kernel::connfile::mkdir_private(&root).unwrap();
        let backend = crate::kernel::connfile::BackendDir::create(&root, label).unwrap();
        let kdir = backend.new_kernel_dir().unwrap();
        *session.kernel.try_write().expect("the slot is free") = Some(Kernel::stub(ksession, kdir));
        (root, backend)
    }

    /// Member 8: the exit marker comes behind every event the kernel left in
    /// the channel (5,000 of them, the pump slow), and the exit is reported
    /// once, after the last of them, and the pump ends.
    #[tokio::test(start_paused = true)]
    async fn the_exit_marker_follows_every_queued_event() {
        let mut rig = PumpRig::start(Some(Duration::from_micros(300)));
        let (root, backend) = put_kernel(&rig.session, "ks", "exit");
        let mut want = String::new();
        let mut err = String::new();
        for i in 0..5000 {
            let line = format!("{i:05} ........................\n");
            if i % 7 == 3 {
                err.push_str(&line);
                rig.send(named("m1", "stderr", &line));
            } else {
                want.push_str(&line);
                rig.send(named("m1", "stdout", &line));
            }
        }
        rig.send(KernelEvent::Exited);
        ms(60_000).await;
        let msgs = drain_sent(&mut rig.out);
        let lines = describe(&msgs);
        let exited_at: Vec<usize> = lines.iter().enumerate().filter(|(_, l)| *l == "note:exited").map(|(i, _)| i).collect();
        assert_eq!(exited_at.len(), 1, "the exit was not reported exactly once: {} messages", lines.len());
        let last_cell = msgs.iter().rposition(|(m, _)| m == "cell_event").expect("cell events");
        assert!(last_cell < exited_at[0], "a cell event came after the exit notice");
        assert!(rig.task.is_finished(), "the pump did not end at the marker");
        // every line arrived, each stream in its order
        let mut stdout = String::new();
        let mut stderr = String::new();
        for (method, p) in &msgs {
            if method == "cell_event" && p["event"]["kind"] == "stream" {
                let t = p["event"]["text"].as_str().unwrap();
                if p["event"]["name"] == "stdout" { stdout.push_str(t) } else { stderr.push_str(t) }
            }
        }
        assert_eq!(stdout, want, "stdout lost or reordered");
        assert_eq!(stderr, err, "stderr lost or reordered");
        let total: usize = rig.session.notebook.read().cells[0].outputs.iter().map(|o| o["text"].as_str().unwrap().len()).sum();
        assert_eq!(total, want.len() + err.len(), "the model lost text");
        assert!(rig.session.kernel.read().await.is_none(), "the dead kernel's slot was not emptied");
        backend.remove();
        crate::kernel::connfile::remove_tree(&root);
    }

    #[test]
    fn python_path_spec_names_a_pixi_env() {
        let py = "/p/proj/.pixi/envs/default/bin/python";
        let spec = python_path_spec(py.to_string());
        assert_eq!(spec.name, "pixi-python");
        assert_eq!(spec.display_name, "Python (Pixi)");
        assert_eq!(spec.argv[0], py);
        assert_eq!(&spec.argv[1..], ["-m", "ipykernel_launcher", "-f", "{connection_file}"]);
        assert_eq!(spec.path, Path::new("/p/proj/.pixi/envs/default"), "path is the env root");
        assert_eq!(spec.language, "python");
        assert!(spec.metadata.is_null(), "no ipykernel install is asked for");
    }

    #[test]
    fn python_path_spec_names_a_venv() {
        let py = "/p/proj/.venv/bin/python";
        let spec = python_path_spec(py.to_string());
        assert_eq!(spec.name, "venv-python");
        assert_eq!(spec.display_name, "Python (venv)");
        assert_eq!(spec.argv[0], py);
        assert_eq!(spec.path, Path::new("/p/proj/.venv"));
    }

    #[test]
    fn python_path_spec_is_pixi_only_for_a_dot_pixi_dir() {
        // a dir that merely ends in .pixi is not Pixi's .pixi
        let spec = python_path_spec("/p/x.pixi/bin/python".to_string());
        assert_eq!(spec.name, "venv-python");
        assert_eq!(spec.display_name, "Python (venv)");
        let spec = python_path_spec("/p/pixi/envs/default/bin/python".to_string());
        assert_eq!(spec.name, "venv-python");
    }

    #[test]
    fn python_path_spec_env_root_for_python_exe_at_the_root() {
        // Pixi on Windows puts python.exe at the env root, not in bin or Scripts
        let spec = python_path_spec("/p/proj/.pixi/envs/default/python.exe".to_string());
        assert_eq!(spec.name, "pixi-python");
        assert_eq!(spec.path, Path::new("/p/proj/.pixi/envs/default"));
    }
}
