//! Kernel lifecycle and code execution RPCs.

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value as Json};
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::oneshot;

use super::Server;
use crate::kernel::{Kernel, KernelEvent};
use crate::kernel::kernelspec::{self, Broken, Choice, KernelSpec};
use crate::session::{Session, WidgetPre};
use crate::widgets::Effect;

/// What a kernel start is asked for: the `start_kernel` RPC's params, or the
/// `start_kernel` object `open` carries.
pub(super) struct StartParams {
    kernel_name: Option<String>,
    python_path: Option<String>,
    /// the language to start when the session's notebook names none (a
    /// `kernel_open` session)
    language: Option<String>,
    auto_venv: bool,
}

/// Why the start numbered `start_gen` must not install its kernel: the
/// session was closed, or a newer start began.
fn stale_start(session: &Session, start_gen: u64) -> Option<&'static str> {
    if session.closed.load(Ordering::SeqCst) {
        Some("the notebook was closed while its kernel started")
    } else if start_gen != session.current_start() {
        Some("a newer kernel start replaced this one")
    } else {
        None
    }
}

/// The params key under which the reader hands a `start_kernel` or
/// `restart_kernel` request the number of its start (see `number_start`).
const START_GEN: &str = "start_gen";

/// Gives a `start_kernel` or `restart_kernel` request (`[0, msgid, method,
/// params]`) the number of its start, in the order the requests arrive, which
/// is the order the frontend sent them: the reader calls this before the
/// request gets a task of its own. Taken in the task, the numbers would follow
/// the order the tasks happen to run in, and a restart takes its start only
/// after its stop, so a start sent right after a restart was found older than
/// it and failed as replaced while the restart's kernel stayed. The number
/// goes into the params as `start_gen`, over any value sent there. Any other
/// message, or one for no open session, is left as it was.
pub(super) fn number_start(sessions: &dashmap::DashMap<String, Arc<Session>>, val: &mut rmpv::Value) {
    use rmpv::Value as Mp;
    let Mp::Array(arr) = val else { return };
    if arr.len() != 4 || arr[0].as_u64() != Some(0) {
        return;
    }
    if !matches!(arr[2].as_str(), Some("start_kernel" | "restart_kernel")) {
        return;
    }
    let params = match &mut arr[3] {
        Mp::Array(a) if a.len() == 1 => &mut a[0],
        other => other,
    };
    let Mp::Map(pairs) = params else { return };
    let session = pairs
        .iter()
        .find(|(k, _)| k.as_str() == Some("session_id"))
        .and_then(|(_, v)| v.as_str())
        .and_then(|sid| sessions.get(sid).map(|s| s.clone()));
    let Some(session) = session else { return };
    let gen = session.next_start();
    pairs.retain(|(k, _)| k.as_str() != Some(START_GEN));
    pairs.push((Mp::from(START_GEN), Mp::from(gen)));
}

/// The number of the start a request asks for: the one the reader gave it
/// (under the key START_GEN, written out here so the protocol doc's scan
/// reads it), else (a call made in-process) the next one.
fn start_gen_of(session: &Session, p: &Json) -> u64 {
    p.get("start_gen").and_then(|v| v.as_u64()).unwrap_or_else(|| session.next_start())
}

/// The start params of a `start_kernel` request or of `open`'s `start_kernel`.
/// Each key is read as one string, so the protocol doc's scan sees it.
pub(super) fn start_params(p: &Json) -> StartParams {
    let text = |v: Option<&Json>| v.and_then(|v| v.as_str()).map(str::to_string);
    StartParams {
        kernel_name: text(p.get("kernel_name")),
        python_path: text(p.get("python_path")),
        language: text(p.get("language")),
        auto_venv: p.get("auto_venv").and_then(|v| v.as_bool()).unwrap_or(false),
    }
}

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
        broken: None,
    }
}

/// The spec a start runs, and the notebook's own spec when that one cannot
/// start and this one took its place (its name and why).
pub(super) struct Resolved {
    spec: KernelSpec,
    replaced: Option<(String, Broken)>,
}

impl Resolved {
    fn new(spec: KernelSpec) -> Self {
        Resolved { spec, replaced: None }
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

/// The kernelspec name tried first for a kernel of `language` when nothing
/// names one: the usual spec name of the language's kernel (python3, julia,
/// ir), else the language itself. Resolution falls back by language, so a
/// machine whose spec is `julia-1.10` still starts it.
fn default_kernel_name(language: Option<&str>) -> String {
    match language.map(|l| l.to_lowercase()).as_deref() {
        None | Some("python") => "python3".to_string(),
        Some("julia") => "julia".to_string(),
        Some("r") => "ir".to_string(),
        Some(other) => other.to_string(),
    }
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

    /// Starts a kernel for the session and installs it in the session's
    /// slot; the reply is what started (see launch_into), with the kernel's
    /// id, and `kernel_ready` follows when the kernel is idle.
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
        let params = start_params(&p);
        let gen = start_gen_of(&session, &p);
        let Resolved { spec, replaced } = self.resolve_spec(&session, &params)?;
        self.ensure_ipykernel(&spec).await?;
        self.launch_into(session, sid, spec, replaced, gen, None).await
    }

    /// A kernel start that `open` began (its `start_kernel` param): the
    /// outcome is told by notifications, since the open's reply was sent
    /// long before. `kernel_starting` follows the resolved spec (the
    /// frontend learns the interpreter before it is spawned), and
    /// `kernel_start_done` ends the start exactly once, with the result or
    /// the error. `gen` is the start's number from `Session::next_start`,
    /// taken by `open` so a start that begins after it is always the newer.
    pub(super) async fn carried_start(
        self: Arc<Self>,
        session: Arc<Session>,
        sid: String,
        params: StartParams,
        gen: u64,
    ) {
        let Resolved { spec, replaced } = match self.resolve_spec(&session, &params) {
            Ok(resolved) => resolved,
            Err(e) => {
                self.start_done(&sid, Err(e)).await;
                return;
            }
        };
        self.notify(
            "kernel_starting",
            json!({
                "session_id": sid,
                "kernel_name": spec.name,
                "display_name": spec.display_name,
                "language": spec.language,
                "argv": spec.argv,
            }),
        )
        .await;
        // kernel_ready is held back until kernel_start_done is queued, so
        // the frontend sees the two in this order whatever the timing.
        let (announced, held) = oneshot::channel();
        let outcome = match self.ensure_ipykernel(&spec).await {
            Ok(()) => self.launch_into(session, sid.clone(), spec, replaced, gen, Some(held)).await,
            Err(e) => Err(e),
        };
        self.start_done(&sid, outcome).await;
        let _ = announced.send(());
    }

    /// Tells the frontend how a carried start ended.
    async fn start_done(&self, sid: &str, outcome: Result<Json>) {
        let note = match outcome {
            Ok(result) => json!({ "session_id": sid, "result": result }),
            Err(e) => {
                tracing::warn!("kernel start for session {sid} failed: {e:#}");
                json!({ "session_id": sid, "error": format!("{e:#}") })
            }
        };
        self.notify("kernel_start_done", note).await;
    }

    /// The kernelspec a start runs: `python_path` (a kernelspec made for
    /// that interpreter), else the explicit `kernel_name`, a project-local
    /// venv (`auto_venv`), the notebook's own kernelspec, or the usual
    /// kernelspec of the notebook's language (of the request's `language` for
    /// a `kernel_open` session; python3 when there is none).
    ///
    /// A spec whose interpreter cannot be found never starts. An explicit
    /// choice (`python_path` or `kernel_name`) that names one fails with one
    /// line that names the kernel and the path, and is never swapped for
    /// another. A default choice skips it: the project env is passed over, and
    /// the notebook's own spec is replaced by the next one that works (the
    /// result says which spec it replaced), or the start fails when none does.
    fn resolve_spec(&self, session: &Session, params: &StartParams) -> Result<Resolved> {
        // python_path bypasses kernelspec registry entirely. The frontend
        // uses this to point at a project-local .venv/bin/python (or a Pixi
        // env's python) without requiring
        // `python -m ipykernel install --user --name foo` first.
        // Constructed kernelspec mimics what `ipykernel install` would
        // produce: argv launches python -m ipykernel_launcher with the
        // standard {connection_file} substitution.
        if let Some(py) = params.python_path.as_deref() {
            let spec = python_path_spec(py.to_string());
            if let Some(b) = kernelspec::interpreter_problem(&spec) {
                return Err(kernelspec::start_error(&spec.name, &b));
            }
            return Ok(Resolved::new(spec));
        }
        let explicit = params.kernel_name.as_deref();
        let nb_dir = session.dir().map(|d| d.to_path_buf());
        // The notebook's language, else the request's (a kernel-only session
        // has no notebook metadata), read the same way.
        let language = session
            .notebook
            .read()
            .kernel_language()
            .or_else(|| params.language.as_deref().and_then(crate::notebook::language_name));
        // Auto-venv (the backend's, for a local and a remote notebook alike):
        // with no explicitly chosen kernel and a python notebook, a
        // project-local env (.venv/venv/env, then Pixi's default env, in
        // each dir walking up from the notebook) takes priority. Python is
        // what the editor's filetype reads as Python (see kernel_language):
        // any spelling of it, and a notebook with no language at all.
        // Explicit picker choices always win.
        let is_python = language.as_deref().map_or(true, |l| l == "python");
        let auto = if explicit.is_none() && params.auto_venv && is_python {
            nb_dir.as_deref().and_then(kernelspec::closest_project_python_kernel)
        } else {
            None
        };
        if let Some(spec) = auto {
            tracing::info!("auto_venv: using {}", spec.argv.first().map(|s| s.as_str()).unwrap_or("?"));
            return Ok(Resolved::new(spec));
        }
        // Pick kernel: explicit > metadata > the language's usual one
        let name = explicit
            .map(|s| s.to_string())
            .or_else(|| session.notebook.read().kernel_name())
            .unwrap_or_else(|| default_kernel_name(language.as_deref()));
        // Resolve with version-tolerant fallback so a notebook saved
        // with kernelspec name "julia" or "julia-1.10" still opens on
        // a machine with only julia-1.12. Resolution includes
        // project-venv kernels for this notebook's dir, so names
        // chosen in the picker (e.g. "python3-myproj-.venv") start.
        let all = kernelspec::discover_for_dir(nb_dir.as_deref());
        match (kernelspec::choose_default(&all, &name, language.as_deref()), explicit.is_some()) {
            (Choice::Found { spec, replaced: None }, _) => Ok(Resolved::new(spec)),
            (Choice::Found { spec, replaced }, false) => {
                if let Some((from, b)) = &replaced {
                    tracing::warn!("kernel '{from}' cannot start ({} is {}); starting '{}' instead", b.path, b.reason, spec.name);
                }
                Ok(Resolved { spec, replaced })
            }
            // an explicit choice is never swapped
            (Choice::Found { replaced: Some((from, b)), .. }, true) => Err(kernelspec::start_error(&from, &b)),
            (Choice::NoneWorking { broken, .. }, true) => {
                let (from, b) = &broken[0];
                Err(kernelspec::start_error(from, b))
            }
            (Choice::NoneWorking { name, broken }, false) => Err(kernelspec::no_working_error(&name, &broken)),
            (Choice::NoMatch, _) => {
                Err(anyhow!("no kernelspec found for '{name}' (and no fallback by language)"))
            }
        }
    }

    /// Synthesized env kernels (env listed without ipykernel): make sure
    /// ipykernel is importable, installing it into the env on first use.
    /// Zero-setup parity with VSCode's "install ipykernel?" flow, minus
    /// the prompt. One-time per env; a normal start after that.
    async fn ensure_ipykernel(&self, spec: &KernelSpec) -> Result<()> {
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
        Ok(())
    }

    /// Launches `spec`'s kernel and installs it in the session's slot,
    /// unless the session was closed or a newer start began meanwhile (`gen`
    /// is this start's number): then the new kernel is stopped and the
    /// start fails, so no kernel is left running that nothing owns. The
    /// check is made under the slot's write lock, which `close` takes after
    /// it set `closed`, so a close cannot slip in between the check and the
    /// install. With a kernel installed, the widget models are reset, the
    /// event pump runs, and a task waits for the kernel to be idle and
    /// notifies `kernel_ready` (after `hold`, when given, resolves or is
    /// dropped). `replaced` (see `Resolved`) goes into the result.
    async fn launch_into(
        self: &Arc<Self>,
        session: Arc<Session>,
        sid: String,
        spec: KernelSpec,
        replaced: Option<(String, Broken)>,
        start_gen: u64,
        hold: Option<oneshot::Receiver<()>>,
    ) -> Result<Json> {
        // a start that is stale before it spawns anything spawns nothing
        if let Some(why) = stale_start(&session, start_gen) {
            return Err(anyhow!(why));
        }
        let cwd = session.dir().map(|p| p.to_path_buf());
        let kernel = Kernel::launch(spec, cwd).await?;
        // Taken before the kernel moves into its slot: the widget path sends
        // through this sender, never through the kernel.
        let comm_sender = kernel.comm_sender();
        let kernel_name = kernel.spec().name.clone();
        let display_name = kernel.spec().display_name.clone();
        // What actually started, which after a picker switch or a language
        // fallback is not what the notebook's metadata says.
        let language = kernel.spec().language.clone();
        let argv = kernel.spec().argv.clone();
        let kernel_id = kernel.session().to_string();
        let ready = kernel.ready_probe();
        let rx = kernel
            .take_events()
            .await
            .ok_or_else(|| anyhow!("kernel events already taken"))?;
        let kernel_session = kernel.session().to_string();

        let kgen = {
            let mut slot = session.kernel.write().await;
            if let Some(why) = stale_start(&session, start_gen) {
                drop(slot);
                let _ = kernel.kill().await;
                return Err(anyhow!(why));
            }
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
            // The kernel is idle until a status of a run says otherwise: its
            // first request is the ready probe's kernel_info, whose busy and
            // idle are no run and are not noted (send_cell_event). Told
            // before its pump runs, so no event of the new kernel comes ahead
            // of this note.
            *session.kernel_state.lock() = "idle".to_string();
            let note = json!({ "session_id": sid, "event": {
                "kind": "started", "kernel_name": kernel_name,
                "display_name": display_name, "language": language,
            } });
            self.notify_now("kernel_event", super::json_to_mp(&note));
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

        // The ready task: the kernel is idle when it answers a
        // kernel_info_request, and the frontend is told.
        let server = self.clone();
        let (sid_ready, id_ready) = (sid.clone(), kernel_id.clone());
        tokio::spawn(async move {
            match ready.await {
                Ok(since_spawn) => {
                    let idle_ms = since_spawn.as_millis() as u64;
                    tracing::info!("kernel idle {idle_ms} ms after spawn");
                    if let Some(hold) = hold {
                        // resolves when the start's result was queued, or
                        // when its sender is gone
                        let _ = hold.await;
                    }
                    server
                        .notify(
                            "kernel_ready",
                            json!({ "session_id": sid_ready, "kernel_id": id_ready, "idle_ms": idle_ms }),
                        )
                        .await;
                }
                Err(e) => tracing::info!("kernel {id_ready} was not ready: {e:#}"),
            }
        });

        let mut result = json!({ "kernel_name": kernel_name, "language": language, "argv": argv, "kernel_id": kernel_id });
        if let Some((from, b)) = replaced {
            result["replaced"] = json!({ "kernel_name": from, "path": b.path, "reason": b.reason });
        }
        Ok(result)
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
    /// other event flushes the batch and goes out as before. A script run's
    /// chunks (`execute_code`) join as a cell's do and reach its
    /// `code_event` as one. A chunk that the widget path takes or that no
    /// cell and no script run owns is not batched: it is such an event.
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
                    && (session.msg_to_cell.contains_key(&parent)
                        || session.widgets.comm_cell.contains_key(&parent)
                        || session.msg_to_exec.contains_key(&parent)) =>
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
    /// generation moved on, and none comes after. Under the same lock a
    /// status first becomes a note of the kernel's state (see `note_state`),
    /// then an event of a script run goes to its `code_event` and ends there
    /// (no cell, no notebook). Returns the `kernel_event` note for an event
    /// no cell takes; a status is none (the state note told of it).
    fn send_cell_event(self: &Arc<Self>, session: &Arc<Session>, sid: &str, kgen: u64, ev: &KernelEvent) -> Option<Json> {
        let current = session.kernel_gen.lock();
        if *current != kgen {
            return None;
        }
        let is_status = matches!(ev, crate::kernel::KernelEvent::Status { .. });
        if let crate::kernel::KernelEvent::Status { execution_state, parent_msg_id } = ev {
            // the ready probe's kernel_info is no run: its busy and idle are
            // not the kernel's state (a handle would read busy with no run)
            if !parent_msg_id.as_deref().is_some_and(crate::kernel::is_ready_probe) {
                self.note_state(session, sid, execution_state);
            }
        }
        if let Some((exec_id, events)) = session.exec_event(ev) {
            for event in events {
                let note = json!({ "session_id": sid, "exec_id": exec_id, "event": event });
                // a script's outputs are the kernel's, base64 for the binary
                // ones (docs/api.md): no image member goes as bin here
                self.notify_now("code_event", super::json_to_mp_verbatim(&note));
            }
            return None;
        }
        match session.apply_event(ev) {
            Some((cell_id, payload)) => {
                let note = json!({ "session_id": sid, "cell_id": cell_id, "event": payload });
                self.notify_now("cell_event", super::json_to_mp(&note));
                None
            }
            None if is_status => None,
            None => Some(json!({
                "session_id": sid,
                "event": json!({ "kind": "global", "raw": format!("{ev:?}") }),
            })),
        }
    }

    /// A status of the kernel's iopub, told to the frontend as a
    /// `kernel_event` of kind `status` only when it changes what the frontend
    /// was last told (so a run sends at most two: busy, then idle). Only
    /// `busy` and `idle` are states; `starting` says nothing once the kernel
    /// is in its slot, and the statuses of the ready probe's kernel_info are
    /// not noted (`send_cell_event`). Called under the
    /// `kernel_gen` lock, with the state changes of `start_kernel`,
    /// `kernel_exited` and `stop_kernel_noted`.
    fn note_state(&self, session: &crate::session::Session, sid: &str, state: &str) {
        if state != "busy" && state != "idle" {
            return;
        }
        {
            let mut known = session.kernel_state.lock();
            if *known == state {
                return;
            }
            *known = state.to_string();
        }
        let note = json!({ "session_id": sid, "event": { "kind": "status", "state": state } });
        self.notify_now("kernel_event", super::json_to_mp(&note));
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
            session.retire_locked(&mut current);
            *session.kernel_state.lock() = "none".to_string();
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

    /// `stop_kernel` as a frontend asks for it: the stop, then the state
    /// `none` and a `kernel_event` of kind `stopped`. A restart stops through
    /// `stop_kernel` itself and tells only of the kernel that starts. The note
    /// is sent with the kernel slot held, and only while it is empty: a start
    /// that got a kernel in meanwhile has told of it already (`started`).
    pub(super) async fn stop_kernel_noted(&self, p: Json) -> Result<Json> {
        let out = self.stop_kernel(p.clone()).await?;
        let sid = p.get("session_id").and_then(|v| v.as_str()).unwrap_or_default();
        if let Some(s) = self.sessions.get(sid).map(|s| s.clone()) {
            let slot = s.kernel.read().await;
            if slot.is_none() {
                *s.kernel_state.lock() = "none".to_string();
                let note = json!({ "session_id": sid, "event": { "kind": "stopped" } });
                self.notify_now("kernel_event", super::json_to_mp(&note));
            }
        }
        Ok(out)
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

    /// A stop, then a start with the number the request was given on
    /// arrival. A restart that a newer start replaced before its stop ran
    /// stops nothing: the newer start's kernel may already be in the slot.
    pub(super) async fn restart_kernel(self: Arc<Self>, p: Json) -> Result<Json> {
        let sid = p
            .get("session_id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow!("session_id required"))?;
        let session = self.sessions.get(sid).ok_or_else(|| anyhow!("session not found"))?.clone();
        if let Some(why) = stale_start(&session, start_gen_of(&session, &p)) {
            return Err(anyhow!(why));
        }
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

    /// Runs code for a script: `execute` without a cell. The run is routed by
    /// the request's msg_id to the frontend's `exec_id` (chosen before the
    /// request, so a result that beats this answer is not lost), and its
    /// events come as `code_event` notes ending with `done`. Nothing of it
    /// reaches a notebook.
    pub(super) async fn execute_code(self: &Arc<Self>, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id required"))?;
        let code = p.get("code").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("code required"))?;
        let exec_id = p.get("exec_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("exec_id required"))?;
        let store_history = p.get("store_history").and_then(|v| v.as_bool()).unwrap_or(true);
        let silent = p.get("silent").and_then(|v| v.as_bool()).unwrap_or(false);
        let session = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let guard = session.kernel.read().await;
        let kernel = guard.as_ref().ok_or_else(|| anyhow!("kernel not started"))?;
        // As in `execute`: the captures waiting for the cadence go out first.
        let flushed = session.widgets.store.lock().flush_before_request();
        self.run_widget_effects(&session, sid, flushed);
        // Routed BEFORE the send, so an event that follows at once finds its run.
        let msg_id = uuid::Uuid::new_v4().to_string();
        session.msg_to_exec.insert(
            msg_id.clone(),
            crate::session::ExecRoute { exec_id: exec_id.to_string(), count: None, reply: None, idle: false },
        );
        if let Err(e) = kernel.execute_with_id_opts(code, msg_id.clone(), silent, store_history).await {
            session.msg_to_exec.remove(&msg_id);
            return Err(e);
        }
        Ok(json!({ "msg_id": msg_id }))
    }

    /// A session that is only a kernel, in the directory `cwd` (`~` is the
    /// backend user's home): the kernel of a script. `start_kernel` gives it one.
    pub(super) fn kernel_open(&self, p: Json) -> Result<Json> {
        let cwd = super::arg_path(&p, "cwd")?;
        if !cwd.is_dir() {
            return Err(anyhow!("no such directory: {}", cwd.display()));
        }
        let id = uuid::Uuid::new_v4().to_string();
        self.sessions.insert(id.clone(), crate::session::Session::kernel_only(id.clone(), cwd));
        Ok(json!({ "session_id": id }))
    }

    /// The session's kernel, if it has one, and what it is doing.
    pub(super) async fn kernel_status(&self, p: Json) -> Result<Json> {
        let sid = p.get("session_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("session_id required"))?;
        let s = self.sessions.get(sid).ok_or_else(|| anyhow!("no session"))?.clone();
        let slot = s.kernel.read().await;
        Ok(match slot.as_ref() {
            Some(k) => json!({
                "running": true,
                "kernel_name": k.spec().name,
                "display_name": k.spec().display_name,
                "language": k.spec().language,
                "state": *s.kernel_state.lock(),
            }),
            None => json!({ "running": false, "state": "none" }),
        })
    }

    // `complete` and `inspect` take `if_idle`: while a run is in flight on the
    // kernel (`Kernel::running`, the run gate of kernel/gate.rs) they answer
    // `{status: "busy"}` at once and write nothing to the kernel. ipykernel
    // reads its shell socket only between runs, so a request written during a
    // run waits for it (and piles up in the kernel's queue); an editor's hover
    // or completion would rather have no answer than that one. Without
    // `if_idle` (the API) the request is written as it always was.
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
        if if_idle(&p) && kernel.running() {
            return Ok(json!({ "status": "busy" }));
        }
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
        if if_idle(&p) && kernel.running() {
            return Ok(json!({ "status": "busy" }));
        }
        let reply = kernel.inspect(code, cursor_pos, detail_level).await?;
        Ok(reply)
    }
}

/// The `if_idle` param of `complete` and `inspect`: true only for the boolean true.
fn if_idle(p: &Json) -> bool {
    p.get("if_idle").and_then(|v| v.as_bool()) == Some(true)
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

    /// A script run's stream (execute_code) is batched as a cell's is: its
    /// chunks reach its code_event as one, 16 ms after the first, and the end
    /// of the run comes after the text it holds.
    #[tokio::test(start_paused = true)]
    async fn chunks_of_a_script_run_join_into_one_code_event() {
        let mut rig = PumpRig::start(None);
        route(&rig.session, "r1", "e1");
        let mut joined = String::new();
        for i in 0..100 {
            let line = format!("line {i}\n");
            joined.push_str(&line);
            rig.send(named("r1", "stdout", &line));
        }
        ms(15).await;
        assert!(notes(&mut rig.out).is_empty(), "text went out before the 16 ms window ended");
        ms(2).await;
        let sent = notes(&mut rig.out);
        assert_eq!(sent.len(), 1, "100 chunks of a script run are not one event: {sent:?}");
        assert_eq!(sent[0].0, "code_event");
        assert_eq!(
            sent[0].1,
            json!({ "session_id": "s", "exec_id": "e1", "event": { "kind": "stream", "name": "stdout", "text": joined } })
        );
        rig.send(named("r1", "stdout", "tail\n"));
        rig.send(KernelEvent::ExecuteReply { parent_msg_id: Some("r1".into()), status: "ok".into(), execution_count: 1 });
        rig.send(status(Some("r1"), "idle"));
        ms(1).await;
        let run: Vec<String> = notes(&mut rig.out)
            .iter()
            .filter(|(m, _)| m == "code_event")
            .map(|(_, p)| match p["event"]["kind"].as_str().unwrap_or("?") {
                "stream" => format!("stream:{}", p["event"]["text"].as_str().unwrap_or("?")),
                k => k.to_string(),
            })
            .collect();
        assert_eq!(run, ["stream:tail\n", "done"], "the end of the run passed the text before it");
        assert!(rig.model().is_empty(), "a script run's text reached the notebook");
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
            // a status is first a note of the kernel's state (here a change
            // each time: every case has a fresh session), then the cell's
            let want: Vec<String> = if kind == "status" {
                vec!["stream:stdout:a\n".to_string(), "note:status".to_string(), kind.to_string()]
            } else {
                vec!["stream:stdout:a\n".to_string(), kind.to_string()]
            };
            assert_eq!(rig.sent(), want, "case {i} ({kind}): the stream before it was not flushed, or it was held back");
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
    /// first and follows it, and so does the note of the kernel's state a
    /// status becomes (never a global note); a stream no cell owns is a note
    /// by itself, never joined.
    #[tokio::test(start_paused = true)]
    async fn a_global_note_flushes_the_batch_first() {
        let mut rig = PumpRig::start(None);
        rig.send(stream("a\n"));
        rig.send(named("nobody", "stdout", "x"));
        rig.send(stream("b\n"));
        rig.send(KernelEvent::Status { execution_state: "idle".into(), parent_msg_id: Some("nobody".into()) });
        rig.send(named("nobody", "stdout", "y"));
        rig.send(KernelEvent::Stream { msg_id: "o".into(), parent_msg_id: None, name: "stderr".into(), text: "z".into() });
        ms(1).await;
        assert_eq!(
            rig.sent(),
            vec!["stream:stdout:a\n", "note:global", "stream:stdout:b\n", "note:status", "note:global", "note:global"],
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

    // ---- script runs, kernel notes and the new methods ----

    /// Every note sent so far: (method, its params as JSON).
    fn notes(rx: &mut tokio::sync::mpsc::UnboundedReceiver<rmpv::Value>) -> Vec<(String, Json)> {
        let mut out = Vec::new();
        while let Ok(m) = rx.try_recv() {
            if let rmpv::Value::Array(a) = m {
                if a.first().and_then(|v| v.as_u64()) == Some(2) {
                    let method = a[1].as_str().unwrap_or_default().to_string();
                    let params = match a.get(2) {
                        Some(rmpv::Value::Array(p)) if p.len() == 1 => super::super::mp_to_json(&p[0]),
                        _ => Json::Null,
                    };
                    out.push((method, params));
                }
            }
        }
        out
    }

    fn kernel_notes(notes: &[(String, Json)]) -> Vec<Json> {
        notes.iter().filter(|(m, _)| m == "kernel_event").map(|(_, p)| p["event"].clone()).collect()
    }

    fn route(session: &crate::session::Session, parent: &str, exec_id: &str) {
        session.msg_to_exec.insert(
            parent.into(),
            crate::session::ExecRoute { exec_id: exec_id.into(), count: None, reply: None, idle: false },
        );
    }

    fn status(parent: Option<&str>, state: &str) -> crate::kernel::KernelEvent {
        crate::kernel::KernelEvent::Status {
            parent_msg_id: parent.map(String::from),
            execution_state: state.into(),
        }
    }

    /// A request through the dispatcher, as the reader would run it.
    async fn call(server: &Arc<Server>, method: &str, p: Json) -> Result<Json> {
        server.clone().dispatch(method, rmpv::Value::Array(vec![super::super::json_to_mp(&p)])).await
    }

    #[test]
    fn a_routed_stream_is_a_code_event_and_nothing_else() {
        let (server, session, mut rx) = pump_fixture();
        let kgen = session.retire_kernel();
        route(&session, "r1", "e1");
        let gen = session.widgets.store.lock().gen();
        let before = serde_json::to_value(session.snapshot()).unwrap();
        let ev = crate::kernel::KernelEvent::Stream {
            msg_id: "o".into(), parent_msg_id: Some("r1".into()), name: "stdout".into(), text: "hi\n".into(),
        };
        assert!(server.pump_event(&session, "s", gen, kgen, &ev).is_none(), "no global note for a routed event");
        let sent = notes(&mut rx);
        assert_eq!(sent.len(), 1, "one note for one event: {sent:?}");
        assert_eq!(sent[0].0, "code_event");
        assert_eq!(
            sent[0].1,
            json!({ "session_id": "s", "exec_id": "e1",
                    "event": { "kind": "stream", "name": "stdout", "text": "hi\n" } })
        );
        assert_eq!(serde_json::to_value(session.snapshot()).unwrap(), before, "the notebook was touched");
    }

    /// F1 on the wire: a whole run, the notes it sends in order, ending with
    /// done, and nothing sent after it for the same request but the usual note
    /// for an event no cell and no run takes.
    #[test]
    fn a_run_sends_its_events_in_order_and_ends_with_done() {
        let (server, session, mut rx) = pump_fixture();
        let kgen = session.retire_kernel();
        route(&session, "r1", "e1");
        let gen = session.widgets.store.lock().gen();
        use crate::kernel::KernelEvent as K;
        let events = vec![
            status(Some("r1"), "busy"),
            K::ExecuteInput { parent_msg_id: Some("r1".into()), execution_count: 2, code: "1+1".into() },
            K::ExecuteResult {
                msg_id: "x".into(), parent_msg_id: Some("r1".into()), execution_count: 2,
                data: json!({"text/plain": "2"}), metadata: json!({}),
            },
            K::ExecuteReply { parent_msg_id: Some("r1".into()), status: "ok".into(), execution_count: 2 },
            status(Some("r1"), "idle"),
            // late, after done: no run takes it any more
            K::Stream { msg_id: "o".into(), parent_msg_id: Some("r1".into()), name: "stdout".into(), text: "late".into() },
        ];
        let mut returned = Vec::new();
        for ev in &events {
            returned.push(server.pump_event(&session, "s", gen, kgen, ev).is_some());
        }
        assert_eq!(returned, vec![false, false, false, false, false, true], "only the late event keeps its note");
        let sent = notes(&mut rx);
        let shape: Vec<String> = sent
            .iter()
            .map(|(m, p)| match m.as_str() {
                "code_event" => format!("code:{}", p["event"]["kind"].as_str().unwrap()),
                "kernel_event" => format!("kernel:{}:{}", p["event"]["kind"].as_str().unwrap(),
                                          p["event"]["state"].as_str().unwrap_or("")),
                other => other.to_string(),
            })
            .collect();
        assert_eq!(shape, ["kernel:status:busy", "code:execute_result", "kernel:status:idle", "code:done"]);
        let done = &sent[3].1;
        assert_eq!(done["exec_id"], "e1");
        assert_eq!(done["event"], json!({"kind": "done", "status": "ok", "execution_count": 2}));
    }

    /// B3: a notebook's runs send no code_event, and a status is a note of
    /// the kernel's state only when it changes (two notes for a run), never a
    /// global note, whoever its parent is.
    #[test]
    fn statuses_become_two_state_notes_and_no_global_note() {
        let (server, session, mut rx) = pump_fixture();
        let kgen = session.retire_kernel();
        route(&session, "r1", "e1");
        let gen = session.widgets.store.lock().gen();
        // busy, busy, idle, idle: a cell's request, no request at all, an
        // unrouted parent, a script run's request
        let seq = [
            status(Some("m1"), "busy"),
            status(None, "busy"),
            status(Some("other"), "idle"),
            status(Some("r1"), "idle"),
        ];
        for ev in &seq {
            assert!(server.pump_event(&session, "s", gen, kgen, ev).is_none(), "a status sent a global note: {ev:?}");
        }
        let sent = notes(&mut rx);
        let kernel = kernel_notes(&sent);
        assert_eq!(kernel, vec![json!({"kind": "status", "state": "busy"}), json!({"kind": "status", "state": "idle"})]);
        assert!(sent.iter().all(|(m, _)| m != "code_event"), "a status was told as a code event");
        let cell: Vec<_> = sent.iter().filter(|(m, _)| m == "cell_event").collect();
        assert_eq!(cell.len(), 1, "the cell's own busy still reaches its cell: {sent:?}");
        assert_eq!(cell[0].1["event"], json!({"kind": "status", "state": "busy"}));
        assert_eq!(session.kernel_state.lock().as_str(), "idle");
        // a state that did not change sends nothing, and a starting status
        // once the kernel is in is not a state
        server.pump_event(&session, "s", gen, kgen, &status(None, "idle"));
        server.pump_event(&session, "s", gen, kgen, &status(None, "starting"));
        assert!(notes(&mut rx).is_empty());
        assert_eq!(session.kernel_state.lock().as_str(), "idle");
    }

    /// The ready probe's kernel_info_request (sent once a start has spawned
    /// the kernel) gets a busy and an idle on iopub like any request. Neither
    /// is a run: the state stays idle and no note says busy, so a script that
    /// waits for its run to be busy is not told so before the run executes.
    #[test]
    fn the_ready_probes_statuses_are_not_the_kernels_state() {
        let (server, session, mut rx) = pump_fixture();
        let kgen = session.retire_kernel();
        *session.kernel_state.lock() = "idle".into();
        let gen = session.widgets.store.lock().gen();
        let probe = format!("{}{}", "jnv-ready-", "0d9c1f0e");
        assert!(crate::kernel::is_ready_probe(&probe));
        assert!(!crate::kernel::is_ready_probe("m1"));
        for state in ["busy", "idle"] {
            assert!(server.pump_event(&session, "s", gen, kgen, &status(Some(probe.as_str()), state)).is_none());
        }
        assert!(kernel_notes(&notes(&mut rx)).is_empty(), "the probe's statuses were told as the kernel's state");
        assert_eq!(session.kernel_state.lock().as_str(), "idle");
        // the run after it is told as before
        server.pump_event(&session, "s", gen, kgen, &status(Some("m1"), "busy"));
        assert_eq!(kernel_notes(&notes(&mut rx)), vec![json!({"kind": "status", "state": "busy"})]);
        assert_eq!(session.kernel_state.lock().as_str(), "busy");
    }

    #[test]
    fn a_retired_kernels_events_send_nothing() {
        let (server, session, mut rx) = pump_fixture();
        let old = session.retire_kernel();
        session.retire_kernel();
        route(&session, "r1", "e1");
        *session.kernel_state.lock() = "idle".into();
        let gen = session.widgets.store.lock().gen();
        let ev = crate::kernel::KernelEvent::Stream {
            msg_id: "o".into(), parent_msg_id: Some("r1".into()), name: "stdout".into(), text: "x".into(),
        };
        assert!(server.pump_event(&session, "s", gen, old, &ev).is_none());
        assert!(server.pump_event(&session, "s", gen, old, &status(Some("r1"), "busy")).is_none());
        assert!(server.pump_event(&session, "s", gen, old, &status(Some("r1"), "idle")).is_none());
        assert!(notes(&mut rx).is_empty(), "a retired kernel's event was sent");
        assert_eq!(session.kernel_state.lock().as_str(), "idle", "a retired kernel changed the state");
        assert_eq!(session.msg_to_exec.get("r1").unwrap().idle, false, "a retired kernel's event reached the run");
    }

    #[test]
    fn default_kernel_name_is_the_usual_spec_of_the_language() {
        let want = [
            (None, "python3"),
            (Some("python"), "python3"),
            (Some("Python"), "python3"),
            (Some("julia"), "julia"),
            (Some("Julia"), "julia"),
            (Some("r"), "ir"),
            (Some("R"), "ir"),
            (Some("lua"), "lua"),
            (Some("Lua"), "lua"),
            (Some("C++"), "c++"),
        ];
        for (language, name) in want {
            assert_eq!(default_kernel_name(language), name, "language {language:?}");
        }
    }

    #[tokio::test]
    async fn hello_names_the_protocol_and_the_backend() {
        let (server, _, _rx) = pump_fixture();
        let got = call(&server, "hello", json!({})).await.expect("hello answers");
        assert_eq!(got, json!({ "protocol": 1, "version": env!("CARGO_PKG_VERSION") }));
        assert_eq!(super::super::PROTOCOL_VERSION, 1);
    }

    #[tokio::test]
    async fn kernel_open_makes_a_kernel_session_in_a_directory() {
        let (server, _, _rx) = pump_fixture();
        let missing = std::env::temp_dir().join(format!("jupynvim-no-such-dir-{}", uuid::Uuid::new_v4()));
        let err = call(&server, "kernel_open", json!({ "cwd": missing.to_string_lossy() })).await
            .expect_err("a missing directory is refused")
            .to_string();
        assert_eq!(err, format!("no such directory: {}", missing.display()));
        let file = std::env::temp_dir().join(format!("jupynvim-a-file-{}", uuid::Uuid::new_v4()));
        std::fs::write(&file, "x").unwrap();
        let err = call(&server, "kernel_open", json!({ "cwd": file.to_string_lossy() })).await
            .expect_err("a file is no directory")
            .to_string();
        assert!(err.starts_with("no such directory: "), "{err}");
        std::fs::remove_file(&file).unwrap();
        let err = call(&server, "kernel_open", json!({})).await.expect_err("cwd is required").to_string();
        assert_eq!(err, "cwd required");
        assert_eq!(server.sessions.len(), 1, "a refused open left a session behind");

        let dir = std::env::temp_dir();
        let got = call(&server, "kernel_open", json!({ "cwd": dir.to_string_lossy() })).await
            .expect("an existing directory opens");
        let id = got["session_id"].as_str().expect("the session id").to_string();
        let session = server.sessions.get(&id).expect("the session is in the map").clone();
        assert!(session.kernel_only);
        assert_eq!(session.dir(), Some(dir.as_path()));
        assert_eq!(session.id, id);
        let status = call(&server, "kernel_status", json!({ "session_id": id })).await.unwrap();
        assert_eq!(status, json!({ "running": false, "state": "none" }));
        let err = call(&server, "save", json!({ "session_id": id })).await.expect_err("nothing to save").to_string();
        assert_eq!(err, "a kernel session has no notebook file");
        let closed = call(&server, "close", json!({ "session_id": id })).await.unwrap();
        assert_eq!(closed, json!({ "ok": true }));
        assert!(server.sessions.get(&id).is_none(), "close left the kernel session");
    }

    #[tokio::test]
    async fn execute_code_wants_an_exec_id_and_a_kernel() {
        let (server, session, mut rx) = pump_fixture();
        let sid = "s";
        let err = call(&server, "execute_code", json!({ "session_id": sid, "code": "1" })).await
            .expect_err("exec_id is required")
            .to_string();
        assert_eq!(err, "exec_id required");
        let err = call(&server, "execute_code", json!({ "session_id": sid, "exec_id": "e1" })).await
            .expect_err("code is required")
            .to_string();
        assert_eq!(err, "code required");
        let err = call(&server, "execute_code", json!({ "code": "1", "exec_id": "e1" })).await
            .expect_err("session_id is required")
            .to_string();
        assert_eq!(err, "session_id required");
        let err = call(&server, "execute_code", json!({ "session_id": "nope", "code": "1", "exec_id": "e1" })).await
            .expect_err("no such session")
            .to_string();
        assert_eq!(err, "no session");
        let err = call(&server, "execute_code", json!({ "session_id": sid, "code": "1", "exec_id": "e1" })).await
            .expect_err("no kernel")
            .to_string();
        assert_eq!(err, "kernel not started");
        assert!(session.msg_to_exec.is_empty(), "a refused run left a route");
        assert!(notes(&mut rx).is_empty());
    }

    #[tokio::test]
    async fn stop_kernel_tells_of_the_stop_and_a_restarts_stop_does_not() {
        let (server, session, mut rx) = pump_fixture();
        *session.kernel_state.lock() = "busy".into();
        // what a restart does first: no note (the start that follows tells)
        server.stop_kernel(json!({ "session_id": "s" })).await.expect("a stop without a kernel is ok");
        assert!(kernel_notes(&notes(&mut rx)).is_empty(), "a restart's stop sent a note");
        // the frontend's stop
        let gen_before = *session.kernel_gen.lock();
        let got = call(&server, "stop_kernel", json!({ "session_id": "s" })).await.unwrap();
        assert_eq!(got, json!({ "ok": true }));
        assert_eq!(*session.kernel_gen.lock(), gen_before + 1, "a stop moves the generation on");
        assert_eq!(kernel_notes(&notes(&mut rx)), vec![json!({ "kind": "stopped" })]);
        assert_eq!(session.kernel_state.lock().as_str(), "none");
        // a stop of a session that is not there is an error, with no note
        let err = call(&server, "stop_kernel", json!({ "session_id": "nope" })).await.expect_err("no session");
        assert_eq!(err.to_string(), "no session");
        assert!(notes(&mut rx).is_empty());
    }

    #[tokio::test]
    async fn kernel_status_of_a_session_without_a_kernel() {
        let (server, _, _rx) = pump_fixture();
        let got = call(&server, "kernel_status", json!({ "session_id": "s" })).await.unwrap();
        assert_eq!(got, json!({ "running": false, "state": "none" }));
        let err = call(&server, "kernel_status", json!({ "session_id": "nope" })).await.expect_err("no session");
        assert_eq!(err.to_string(), "no session");
        let err = call(&server, "kernel_status", json!({})).await.expect_err("session_id");
        assert_eq!(err.to_string(), "session_id required");
    }

    fn request(method: &str, params: Vec<(&str, rmpv::Value)>) -> rmpv::Value {
        let map = params.into_iter().map(|(k, v)| (rmpv::Value::from(k), v)).collect();
        rmpv::Value::Array(vec![0u32.into(), 7u32.into(), method.into(), rmpv::Value::Array(vec![rmpv::Value::Map(map)])])
    }

    fn start_gen_in(val: &rmpv::Value) -> Vec<u64> {
        let p = &val.as_array().unwrap()[3].as_array().unwrap()[0];
        p.as_map().unwrap().iter().filter(|(k, _)| k.as_str() == Some(START_GEN)).filter_map(|(_, v)| v.as_u64()).collect()
    }

    #[test]
    fn start_requests_are_numbered_in_arrival_order() {
        let (server, session, _rx) = pump_fixture();
        let mut a = request("restart_kernel", vec![("session_id", "s".into())]);
        let mut b = request("start_kernel", vec![("session_id", "s".into()), ("kernel_name", "python3".into())]);
        number_start(&server.sessions, &mut a);
        number_start(&server.sessions, &mut b);
        assert_eq!(start_gen_in(&a), vec![1]);
        assert_eq!(start_gen_in(&b), vec![2]);
        assert_eq!(session.current_start(), 2);
        // the restart, whatever order the tasks run in, is the older start
        assert_eq!(stale_start(&session, 1), Some("a newer kernel start replaced this one"));
        assert_eq!(stale_start(&session, 2), None);
        // a start's number is read back by its handler, and a call made in-process takes the next
        let p = super::super::params_json(&b.as_array().unwrap()[3]);
        assert_eq!(start_gen_of(&session, &p), 2);
        assert_eq!(start_gen_of(&session, &json!({"session_id": "s"})), 3);
    }

    #[test]
    fn a_start_number_sent_by_the_frontend_is_replaced() {
        let (server, _session, _rx) = pump_fixture();
        let mut a = request("start_kernel", vec![("session_id", "s".into()), (START_GEN, 99u32.into())]);
        number_start(&server.sessions, &mut a);
        assert_eq!(start_gen_in(&a), vec![1]);
    }

    #[tokio::test]
    async fn a_restart_a_newer_start_replaced_stops_nothing() {
        // the restart was numbered 1, then a newer start 2 (its kernel may
        // already be in the slot): the restart answers "newer" and its stop
        // never runs, so the kernel generation stays where it was
        let (server, session, _rx) = pump_fixture();
        session.next_start();
        session.next_start();
        let before = *session.kernel_gen.lock();
        let err = server.clone().restart_kernel(json!({"session_id": "s", "start_gen": 1})).await.unwrap_err();
        assert_eq!(format!("{err:#}"), "a newer kernel start replaced this one");
        assert_eq!(*session.kernel_gen.lock(), before);
        assert_eq!(session.current_start(), 2);
    }

    #[test]
    fn only_start_requests_of_an_open_session_are_numbered() {
        let (server, session, _rx) = pump_fixture();
        for mut val in [
            request("stop_kernel", vec![("session_id", "s".into())]),
            request("execute", vec![("session_id", "s".into())]),
            request("start_kernel", vec![("session_id", "gone".into())]),
            request("start_kernel", vec![]),
            // a notification is never a start
            rmpv::Value::Array(vec![2u32.into(), "start_kernel".into(),
                rmpv::Value::Array(vec![rmpv::Value::Map(vec![("session_id".into(), "s".into())])])]),
        ] {
            let before = val.clone();
            number_start(&server.sessions, &mut val);
            assert_eq!(val, before);
        }
        assert_eq!(session.current_start(), 0);
    }

    // ---- the project env a start takes (auto_venv) ----

    /// A fresh temp root for one test (removed first, so a rerun starts clean).
    fn env_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("jvtest-autovenv-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        root
    }

    fn mk_exec(path: &Path) {
        use std::os::unix::fs::PermissionsExt;
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    /// An env with a python and no kernel of its own (a venv made without
    /// ipykernel): the start offers it with an ipykernel install. Its python.
    fn mk_bare_env(prefix: &Path) -> String {
        let py = prefix.join("bin/python");
        mk_exec(&py);
        py.to_string_lossy().into_owned()
    }

    /// An env with its own kernel for `language` (as ipykernel, IJulia or
    /// IRkernel install one into it). Its interpreter, as the spec's argv
    /// names it once found.
    fn mk_env_with_kernel(prefix: &Path, kernel: &str, language: &str) -> String {
        let py = prefix.join("bin/python");
        mk_exec(&py);
        let kdir = prefix.join("share/jupyter/kernels").join(kernel);
        std::fs::create_dir_all(&kdir).unwrap();
        std::fs::write(
            kdir.join("kernel.json"),
            json!({
                "argv": ["python", "-m", "ipykernel_launcher", "-f", "{connection_file}"],
                "display_name": kernel,
                "language": language,
            })
            .to_string(),
        )
        .unwrap();
        py.to_string_lossy().into_owned()
    }

    /// A session for a notebook in `dir` whose metadata is `metadata`.
    fn session_in(dir: &Path, metadata: Json) -> Arc<crate::session::Session> {
        std::fs::create_dir_all(dir).unwrap();
        let path = dir.join("nb.ipynb");
        let nb = json!({
            "cells": [{ "cell_type": "code", "id": "c1", "metadata": {}, "source": "x = 1",
                        "execution_count": null, "outputs": [] }],
            "metadata": metadata, "nbformat": 4, "nbformat_minor": 5,
        });
        std::fs::write(&path, nb.to_string()).unwrap();
        crate::session::Session::open("s".into(), path).expect("the notebook opens")
    }

    fn auto(kernel_name: Option<&str>, auto_venv: bool) -> StartParams {
        StartParams { kernel_name: kernel_name.map(str::to_string), python_path: None, language: None, auto_venv }
    }

    /// The interpreter of the spec a start would run (None: no spec).
    fn started(server: &Server, session: &crate::session::Session, params: &StartParams) -> Option<String> {
        server.resolve_spec(session, params).ok().and_then(|r| r.spec.argv.first().cloned())
    }

    /// A notebook the editor reads as Python takes the project env beside
    /// it, whatever spelling its metadata uses: the same rule as the
    /// buffer's filetype, so a local and a remote open decide alike. VS
    /// Code's plaintext (a notebook saved before a kernel was picked) is no
    /// language, which means Python.
    #[test]
    fn the_project_env_is_taken_for_every_spelling_of_python() {
        let root = env_root("python");
        let dir = root.join("proj");
        let venv_py = mk_bare_env(&dir.join(".venv"));
        let server = Server::new();
        for meta in [
            json!({ "language_info": { "name": "plaintext" } }),
            json!({ "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "python3" } }),
            json!({ "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "Python 3" } }),
            json!({ "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "" },
                    "language_info": { "name": "python" } }),
            json!({ "language_info": { "name": "ipython" } }),
            json!({ "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "python" } }),
            json!({}),
        ] {
            let session = session_in(&dir, meta.clone());
            assert_eq!(started(&server, &session, &auto(None, true)).as_deref(), Some(venv_py.as_str()),
                "metadata {meta}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A kernel-only session (`kernel_open`, a script's kernel) has no
    /// notebook: its directory is the session's own, and the language is the
    /// request's, read the way a notebook's is. Its project env is the one in
    /// that directory, for every spelling of Python and for none other.
    #[test]
    fn a_kernel_session_takes_the_project_env_of_its_directory_for_the_language_it_asks() {
        let root = env_root("kernelonly");
        let dir = root.join("proj");
        let venv_py = mk_bare_env(&dir.join(".venv"));
        let server = Server::new();
        let session = crate::session::Session::kernel_only("k".into(), dir.clone());
        let with_language = |language: &str| StartParams {
            kernel_name: None,
            python_path: None,
            language: Some(language.to_string()),
            auto_venv: true,
        };
        for language in ["python", "Python", "python3", "Python 3", "ipython"] {
            assert_eq!(started(&server, &session, &with_language(language)).as_deref(), Some(venv_py.as_str()),
                "language {language}");
        }
        for language in ["julia", "R"] {
            assert_ne!(started(&server, &session, &with_language(language)).as_deref(), Some(venv_py.as_str()),
                "language {language}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A kernelspec registered in `dir` (a kernelspec dir, `<dir>/<name>/kernel.json`) that runs `py`. Its python.
    fn registered_kernel(dir: &Path, name: &str, language: &str, py: &Path) -> String {
        mk_exec(py);
        let kdir = dir.join(name);
        std::fs::create_dir_all(&kdir).unwrap();
        let py = py.to_string_lossy().into_owned();
        std::fs::write(
            kdir.join("kernel.json"),
            json!({
                "argv": [py, "-m", "ipykernel_launcher", "-f", "{connection_file}"],
                "display_name": name,
                "language": language,
            })
            .to_string(),
        )
        .unwrap();
        py
    }

    /// The env beside a notebook of another language is not its kernel, and
    /// neither is any env when auto_venv is off or a kernel was picked:
    /// whatever else the machine has (here nothing, a registered python3, or
    /// a conda env with ipykernel, the registry conda users have), a
    /// Python notebook then gets that Python or none, never the project's.
    #[test]
    fn the_project_env_is_left_for_another_language_and_when_auto_venv_is_off() {
        let root = env_root("other");
        let dir = root.join("proj");
        let venv_py = mk_bare_env(&dir.join(".venv"));
        let reg = root.join("registry");
        let reg_py = registered_kernel(&reg, "python3", "python", &root.join("sys/bin/python"));
        let conda = root.join("conda/envs/base");
        let conda_py = mk_env_with_kernel(&conda, "python3", "python");
        let server = Server::new();
        // (metadata, the start's params, whether the notebook is Python)
        let cases = [
            (json!({ "kernelspec": { "name": "julia-1.12", "display_name": "Julia", "language": "julia" } }), auto(None, true), false),
            (json!({ "kernelspec": { "name": "ir", "display_name": "R", "language": "R" } }), auto(None, true), false),
            (json!({ "kernelspec": { "name": "julia-1.12", "language": "" }, "language_info": { "name": "julia" } }), auto(None, true), false),
            (json!({ "kernelspec": { "name": "ir", "language": "plaintext" }, "language_info": { "name": "R" } }), auto(None, true), false),
            (json!({ "language_info": { "name": "plaintext" } }), auto(None, false), true),
            (json!({ "kernelspec": { "name": "python3", "language": "python3" } }), auto(None, false), true),
            (json!({ "language_info": { "name": "plaintext" } }), auto(Some("python3"), true), true),
        ];
        for (host, dirs, prefixes, python) in [
            ("nothing else", vec![], vec![], None),
            ("a registered python3", vec![reg.clone()], vec![], Some(reg_py.as_str())),
            ("a conda env with ipykernel", vec![], vec![conda.clone()], Some(conda_py.as_str())),
        ] {
            kernelspec::with_test_host(dirs, prefixes, || {
                for (meta, params, is_python) in &cases {
                    let session = session_in(&dir, meta.clone());
                    let got = started(&server, &session, params);
                    let what = format!("{host}: metadata {meta}, auto_venv {}, kernel {:?}", params.auto_venv, params.kernel_name);
                    assert_ne!(got.as_deref(), Some(venv_py.as_str()), "{what}");
                    assert_eq!(got.as_deref(), if *is_python { python } else { None }, "{what}");
                }
            });
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// The walk a start makes: in each dir from the notebook's up, .venv,
    /// venv, env, then Pixi's default env; the closest dir first.
    #[test]
    fn the_walk_takes_the_closest_env_in_order() {
        let root = env_root("order");
        let dir = root.join("work/proj/notebooks");
        let dot = mk_bare_env(&dir.join(".venv"));
        let plain = mk_bare_env(&dir.join("venv"));
        let env = mk_bare_env(&dir.join("env"));
        let pixi = mk_env_with_kernel(&dir.join(".pixi/envs/default"), "python3", "python");
        let outer = mk_bare_env(&root.join("work/proj/.venv"));
        let server = Server::new();
        let meta = json!({ "kernelspec": { "name": "python3", "display_name": "Python 3", "language": "python" } });
        for (want, then_remove) in [
            (dot, Some(dir.join(".venv"))),
            (plain, Some(dir.join("venv"))),
            (env, Some(dir.join("env"))),
            (pixi, Some(dir.join(".pixi"))),
            (outer, None),
        ] {
            let session = session_in(&dir, meta.clone());
            assert_eq!(started(&server, &session, &auto(None, true)).as_deref(), Some(want.as_str()));
            if let Some(p) = then_remove {
                std::fs::remove_dir_all(p).unwrap();
            }
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    /// A notebook whose kernel is not installed falls back to an installed
    /// kernel of its language, read the same way: "Python 3" is python, and
    /// an empty kernelspec.language is passed over for language_info.
    ///
    /// The machine has a registered Python kernel and the project env holds a
    /// Julia one: a kernel registered in a project env is a kernel of its
    /// language like any other (only the env's Python is the auto-venv's).
    #[test]
    fn a_missing_kernel_falls_back_by_the_language_the_editor_reads() {
        let root = env_root("fallback");
        let dir = root.join("proj");
        mk_env_with_kernel(&dir.join(".venv"), "jvtest-julia-kernel", "julia");
        let reg = root.join("registry");
        registered_kernel(&reg, "jvtest-python", "python", &root.join("sys/bin/python"));
        let server = Server::new();
        kernelspec::with_test_host(vec![reg.clone()], vec![], || {
            for (meta, want) in [
                (json!({ "kernelspec": { "name": "jvtest-no-such-kernel", "language": "Python 3" } }), "python"),
                (json!({ "kernelspec": { "name": "jvtest-no-such-kernel", "language": "" },
                         "language_info": { "name": "julia" } }), "julia"),
            ] {
                let session = session_in(&dir, meta.clone());
                let got = server
                    .resolve_spec(&session, &auto(None, false))
                    .map(|r| r.spec.language.to_lowercase())
                    .map_err(|e| format!("{e:#}"));
                assert_eq!(got.as_deref(), Ok(want), "metadata {meta}");
            }
        });
        let _ = std::fs::remove_dir_all(&root);
    }

    // ---- complete and inspect with `if_idle` (T23, F21) -------------------
    //
    // ipykernel reads its shell socket only between runs, so a complete or
    // inspect request written while a run is in flight waits for the run
    // (and piles up in the kernel's queue). A caller that passes `if_idle`
    // (the editor's hover and completion) gets `{status: "busy"}` at once
    // while the session's run gate has a run, and nothing is written to the
    // kernel. A caller that does not (the API) keeps the old contract.

    /// A session of `pump_fixture` whose kernel slot holds a stub kernel; what
    /// is written to the kernel's shell channel arrives on the receiver.
    fn kernel_rig(label: &str) -> (Arc<Server>, Arc<Session>, tokio::sync::mpsc::UnboundedReceiver<zeromq::ZmqMessage>, PathBuf, crate::kernel::connfile::BackendDir) {
        let (server, session, _out) = pump_fixture();
        let root = std::env::temp_dir().join(format!("jvtest-ifidle-{}-{label}", std::process::id()));
        crate::kernel::connfile::remove_tree(&root);
        crate::kernel::connfile::mkdir_private(&root).unwrap();
        let backend = crate::kernel::connfile::BackendDir::create(&root, label).unwrap();
        let kdir = backend.new_kernel_dir().unwrap();
        let (kernel, shell) = Kernel::stub_with_shell("ks", kdir);
        *session.kernel.try_write().expect("the slot is free") = Some(kernel);
        (server, session, shell, root, backend)
    }

    /// The msg_types of the frames on the shell channel so far.
    fn shell_types(shell: &mut tokio::sync::mpsc::UnboundedReceiver<zeromq::ZmqMessage>) -> Vec<String> {
        let mut out = Vec::new();
        while let Ok(m) = shell.try_recv() {
            let text = m.into_vec().iter().map(|f| String::from_utf8_lossy(f).into_owned()).collect::<Vec<_>>().join("|");
            let kind = ["execute_request", "complete_request", "inspect_request"].iter().find(|k| text.contains(**k));
            out.push(kind.map(|k| k.to_string()).unwrap_or_else(|| "other".to_string()));
        }
        out
    }

    fn ask(server: &Arc<Server>, method: &str, extra: Json) -> tokio::task::JoinHandle<Result<Json>> {
        let mut p = json!({ "session_id": "s", "code": "pri", "cursor_pos": 3 });
        for (k, v) in extra.as_object().unwrap() {
            p[k] = v.clone();
        }
        let server = server.clone();
        let method = method.to_string();
        tokio::spawn(async move {
            if method == "complete" { server.complete(p).await } else { server.inspect(p).await }
        })
    }

    async fn start_run(session: &Arc<Session>, id: &str) {
        session.kernel.read().await.as_ref().unwrap().execute_with_id("import time", id.to_string()).await.unwrap();
    }

    #[tokio::test]
    async fn if_idle_answers_busy_at_once_and_writes_nothing_while_a_run_is_in_flight() {
        for method in ["complete", "inspect"] {
            let (server, session, mut shell, root, backend) = kernel_rig(&format!("busy-{method}"));
            start_run(&session, "run-1").await;
            assert_eq!(shell_types(&mut shell), vec!["execute_request"], "the run is written");
            assert!(session.kernel.read().await.as_ref().unwrap().running(), "the run is in flight");
            let t0 = std::time::Instant::now();
            let got = tokio::time::timeout(Duration::from_millis(50), ask(&server, method, json!({ "if_idle": true })))
                .await
                .unwrap_or_else(|_| panic!("{method} with if_idle waited for the kernel during a run"))
                .unwrap()
                .unwrap();
            assert_eq!(got, json!({ "status": "busy" }), "{method}");
            assert!(t0.elapsed() < Duration::from_millis(50), "{method} answered in {:?}", t0.elapsed());
            assert!(shell_types(&mut shell).is_empty(), "{method} with if_idle wrote a request to the kernel during a run");
            backend.remove();
            crate::kernel::connfile::remove_tree(&root);
        }
    }

    #[tokio::test]
    async fn without_if_idle_the_request_is_written_during_a_run_as_before() {
        for method in ["complete", "inspect"] {
            for extra in [json!({}), json!({ "if_idle": false }), json!({ "if_idle": "yes" })] {
                let (server, session, mut shell, root, backend) = kernel_rig(&format!("api-{method}"));
                start_run(&session, "run-1").await;
                assert_eq!(shell_types(&mut shell), vec!["execute_request"]);
                let call = ask(&server, method, extra.clone());
                tokio::time::sleep(Duration::from_millis(100)).await;
                assert_eq!(shell_types(&mut shell), vec![format!("{method}_request")], "{method} with {extra}: the request is written");
                call.abort();
                backend.remove();
                crate::kernel::connfile::remove_tree(&root);
            }
        }
    }

    #[tokio::test]
    async fn with_no_run_in_flight_if_idle_writes_the_request() {
        for method in ["complete", "inspect"] {
            let (server, session, mut shell, root, backend) = kernel_rig(&format!("idle-{method}"));
            assert!(!session.kernel.read().await.as_ref().unwrap().running());
            let call = ask(&server, method, json!({ "if_idle": true }));
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert_eq!(shell_types(&mut shell), vec![format!("{method}_request")], "{method}: the kernel is asked");
            call.abort();
            // a run that began and ended is no run in flight: the kernel is asked again
            start_run(&session, "run-1").await;
            assert_eq!(shell_types(&mut shell), vec!["execute_request"]);
            session.kernel.read().await.as_ref().unwrap().end_run("run-1");
            assert!(!session.kernel.read().await.as_ref().unwrap().running(), "both ends came");
            let call = ask(&server, method, json!({ "if_idle": true }));
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert_eq!(shell_types(&mut shell), vec![format!("{method}_request")], "{method}: asked after the run ended");
            call.abort();
            backend.remove();
            crate::kernel::connfile::remove_tree(&root);
        }
    }

    #[tokio::test]
    async fn if_idle_with_no_kernel_is_the_error_it_was() {
        for method in ["complete", "inspect"] {
            let (server, _session, _out) = pump_fixture();
            let err = ask(&server, method, json!({ "if_idle": true })).await.unwrap().unwrap_err();
            assert_eq!(err.to_string(), "kernel not started", "{method}");
        }
    }
}
