// Start a Jupyter kernel and own its sockets (shell, control, iopub).
//
// Each start writes its connection file into a dir of its own in the
// backend's private runtime dir (connfile.rs); the dir is removed when the
// kernel exits for any reason. An ipykernel gets port 0 for every socket,
// binds its own ports and writes them back to the file, and the backend
// connects once they are there. Other kernels (IJulia, IRkernel and the
// rest never write their ports back) get ports held in TIME_WAIT, which
// nobody binding port 0 is handed, and count as started only once they
// answer a kernel_info_request signed with the file's key; a start whose
// ports were taken anyway is retried with new ones. Each kernel runs in a
// session of its own, is registered with the kernel guard process
// (guard.rs), and is stopped with its whole process group, also when only
// its own process exits.

pub(crate) mod connfile;
mod gate;
pub(crate) mod guard;
#[cfg(test)]
mod hostclock;
pub(crate) mod kernelspec;
pub(crate) mod protocol;
pub(crate) mod shell_gate;
mod stall;

use anyhow::{anyhow, Result};
use bytes::Bytes;
use dashmap::DashMap;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::future::Future;
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};
use tokio::process::{Child, Command};
use tokio::sync::{mpsc, oneshot, watch, Mutex};
use tokio::task::JoinHandle;
use uuid::Uuid;
use zeromq::{DealerSocket, Socket, SocketRecv, SocketSend, SubSocket, ZmqMessage};

use crate::kernel::connfile::{KernelDir, Runtime};
use crate::kernel::kernelspec::KernelSpec;
use crate::kernel::protocol::Message;
use crate::kernel::stall::ShellWatch;

/// How long a start may take while the kernel's process runs (a first-run
/// Julia precompile takes minutes); a process that exits ends it at once.
const START_TIMEOUT: Duration = Duration::from_secs(300);

/// The msg_id of the ready probe's kernel_info_requests starts with this,
/// and so does that of the start's handshake with a kernel on reserved ports
/// (`kernel_info_handshake`). The kernel's iopub tells a busy and an idle for
/// each of them too; they are no run, so they are not the kernel's state for
/// the frontend (`is_ready_probe`, the event pump's state note): a script's
/// handle reads `busy` only while a run executes. The handshake's status
/// pair reaches the backend when the kernel takes the iopub subscription in
/// before it reads the handshake (a kernel that is slow to read its first
/// request: IRkernel, IJulia, a loaded machine), and was noted as a state
/// change before any run.
const READY_PROBE_PREFIX: &str = "jnv-ready-";

/// How long the ready probe waits, after a kernel_info reply, for the
/// kernel's iopub to show that it reaches the backend before it asks again
/// (`confirm_iopub`); and how many times it asks in all before it lets the
/// gate's runs go without it.
const IOPUB_WAIT: Duration = Duration::from_millis(100);
const IOPUB_TRIES: u32 = 30;

/// Whether `msg_id` is the ready probe's kernel_info_request.
pub(crate) fn is_ready_probe(msg_id: &str) -> bool {
    msg_id.starts_with(READY_PROBE_PREFIX)
}
/// How often a starting kernel is looked at. The connection file a kernel
/// writes its ports back to is read every POLL all along (a read costs
/// almost nothing, and a slow start is not made slower). Reserved ports
/// are probed every POLL for the first POLL_FAST_FOR after the spawn (a
/// kernel that starts fast is seen at once; Julia and R take several
/// seconds to open their ports, and are still seen within a few ms of it),
/// then every POLL_SLOW (one that takes minutes, such as a first-run Julia
/// precompile, is not probed hundreds of times a second all along).
const POLL: Duration = Duration::from_millis(5);
const POLL_FAST_FOR: Duration = Duration::from_secs(10);
const POLL_SLOW: Duration = Duration::from_millis(50);
/// What a start of a kernel taken for ipykernel waits for: the kernel
/// writing back the ports it bound (pause, late).
const WRITE_PORTS: &str = "write its ports";
/// zeromq's connect retries a refused connection forever, so each one is
/// bounded.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// A probe of one port during a start (loopback answers at once).
const PROBE_TIMEOUT: Duration = Duration::from_secs(1);
/// Starts of a kernel given reserved ports: the first two with ports held
/// in TIME_WAIT, the last with ports held until just before the spawn.
const RESERVED_ATTEMPTS: u32 = 3;
/// How much of a kernel's stderr is kept for a failed start's message.
const TAIL_MAX: usize = 8192;
/// The end of a kernel's stderr while it starts; None once the start is over.
type StartTail = Arc<parking_lot::Mutex<Option<String>>>;
/// Room above the highest open fd for fds other threads open before a fork.
const FD_MARGIN: libc::c_int = 256;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConnectionInfo {
    pub ip: String,
    pub transport: String,
    pub shell_port: u16,
    pub iopub_port: u16,
    pub stdin_port: u16,
    pub control_port: u16,
    pub hb_port: u16,
    pub key: String,
    pub signature_scheme: String,
    pub kernel_name: String,
}

impl ConnectionInfo {
    /// Localhost over tcp with a new key; `ports` in the order shell,
    /// iopub, stdin, control, hb (0: the kernel binds one itself).
    pub fn new(kernel_name: &str, ports: [u16; 5]) -> Self {
        Self {
            ip: "127.0.0.1".to_string(),
            transport: "tcp".to_string(),
            shell_port: ports[0],
            iopub_port: ports[1],
            stdin_port: ports[2],
            control_port: ports[3],
            hb_port: ports[4],
            key: Uuid::new_v4().to_string(),
            signature_scheme: "hmac-sha256".to_string(),
            kernel_name: kernel_name.to_string(),
        }
    }

    /// The ports in the order shell, iopub, stdin, control, hb.
    pub fn ports(&self) -> [u16; 5] {
        [self.shell_port, self.iopub_port, self.stdin_port, self.control_port, self.hb_port]
    }

    /// The same connection with other ports. (connfile.rs builds the info
    /// a kernel wrote back by itself; this is the same rule.)
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn with_ports(&self, ports: [u16; 5]) -> Self {
        Self {
            shell_port: ports[0],
            iopub_port: ports[1],
            stdin_port: ports[2],
            control_port: ports[3],
            hb_port: ports[4],
            ..self.clone()
        }
    }

    pub fn endpoint(&self, port: u16) -> String {
        format!("{}://{}:{}", self.transport, self.ip, port)
    }
}

/// Who chooses a kernel's ports.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PortMode {
    /// Every port is written as 0; the kernel binds its own and writes
    /// them back to the connection file (ipykernel does).
    KernelBinds,
    /// The kernel binds the ports it is given and never writes them back:
    /// they are reserved for it (reserve_ports).
    Reserved,
}

impl PortMode {
    /// `metadata.jupynvim.ports` ("kernel" or "reserved") when the
    /// kernelspec sets it. Else KernelBinds for an ipykernel (an argv
    /// element `ipykernel`, or one with `ipykernel_launcher` in it: the
    /// module, the launcher script and shell wrappers around them) and for
    /// a kernel jupynvim gives ipykernel itself (`ensure_ipykernel`), and
    /// Reserved for every other kernel.
    pub fn for_spec(spec: &KernelSpec) -> PortMode {
        match spec.metadata.pointer("/jupynvim/ports").and_then(Value::as_str) {
            Some("kernel") => return PortMode::KernelBinds,
            Some("reserved") => return PortMode::Reserved,
            _ => {}
        }
        let ensured = spec.metadata.pointer("/jupynvim/ensure_ipykernel").and_then(Value::as_bool) == Some(true);
        if ensured || spec.argv.iter().any(|a| a == "ipykernel" || a.contains("ipykernel_launcher")) {
            PortMode::KernelBinds
        } else {
            PortMode::Reserved
        }
    }
}

/// `n` distinct ports for a kernel that binds the ports it is given. Each
/// is left in TIME_WAIT by a connection to it that its own side closed
/// first: a bind without SO_REUSEADDR is then refused, and binding port 0
/// never hands it out, while a listener that sets SO_REUSEADDR (libzmq,
/// Rust std and tokio do) binds it. TIME_WAIT lasts about 30 s on macOS
/// and 60 s on Linux.
pub fn reserve_ports(n: usize) -> std::io::Result<Vec<u16>> {
    use std::io::Read;
    use std::net::{TcpListener, TcpStream};
    let mut held = Vec::with_capacity(n);
    let mut ports = Vec::with_capacity(n);
    while ports.len() < n {
        // held until all n are made, so they are distinct
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        let addr = listener.local_addr()?;
        let mut client = TcpStream::connect(addr)?;
        let (server, _) = listener.accept()?;
        // the side bound to the port closes first, so the TIME_WAIT is on
        // the port's side of the connection
        drop(server);
        client.set_read_timeout(Some(PROBE_TIMEOUT))?;
        let _ = client.read(&mut [0u8; 1]); // end of file: the close arrived
        drop(client);
        ports.push(addr.port());
        held.push(listener);
    }
    Ok(ports)
}

/// `n` distinct ports with a listener on each, dropped just before the
/// kernel starts: the last attempt, for a kernel whose sockets lack
/// SO_REUSEADDR and so cannot bind a port in TIME_WAIT.
fn pick_held(n: usize) -> std::io::Result<(Vec<u16>, Vec<std::net::TcpListener>)> {
    let mut held = Vec::with_capacity(n);
    let mut ports = Vec::with_capacity(n);
    for _ in 0..n {
        let listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        ports.push(listener.local_addr()?.port());
        held.push(listener);
    }
    Ok((ports, held))
}

fn port_list(ports: &[u16; 5]) -> String {
    ports.iter().map(u16::to_string).collect::<Vec<_>>().join(",")
}

/// The wait before the next probe of a starting kernel's reserved ports,
/// `since` its spawn.
fn poll_step(since: Duration) -> Duration {
    if since < POLL_FAST_FOR {
        POLL
    } else {
        POLL_SLOW
    }
}

/// Appends `text` to a kernel's stderr tail, keeping its last TAIL_MAX
/// bytes, cut on a char boundary.
fn push_tail(tail: &mut String, text: &str) {
    tail.push_str(text);
    if tail.len() > TAIL_MAX {
        let mut cut = tail.len() - TAIL_MAX;
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        tail.drain(..cut);
    }
}

/// The last `n` lines of `s`, without the final newline.
fn last_lines(s: &str, n: usize) -> &str {
    let t = s.trim_end_matches(['\n', '\r']);
    let start = t.rmatch_indices('\n').nth(n.saturating_sub(1)).map_or(0, |(i, _)| i + 1);
    &t[start..]
}

/// Why a start failed: AddrInUse when the kernel's stderr says its address
/// was in use (its ports were taken; a new attempt gets new ones).
enum LaunchError {
    AddrInUse(anyhow::Error),
    Other(anyhow::Error),
}

fn classify(tail: &str, err: anyhow::Error) -> LaunchError {
    if tail.contains("Address already in use") || tail.contains("EADDRINUSE") {
        LaunchError::AddrInUse(err)
    } else {
        LaunchError::Other(err)
    }
}

/// A running kernel's process group, the dir of its start, and the task
/// that owns its process (which reports the exit on `exited`).
struct KernelProc {
    pgid: i32,
    exited: watch::Receiver<bool>,
    dir: Arc<KernelDir>,
    /// set once the group was sent SIGKILL (shared with that task)
    killed: Arc<AtomicBool>,
    /// turns true when we stop the kernel ourselves (a stop, a restart, the
    /// kernel dropped), which `killed` cannot say: the task that owns the
    /// process sets that one for a kernel that exited by itself too
    stopped: watch::Sender<bool>,
}

impl KernelProc {
    /// Our own kill: the kernel's group is stopped, and `stopped` says so.
    fn kill_group(&self) {
        self.stopped.send_replace(true);
        kill_group_once(self.pgid, &self.killed)
    }
}

/// SIGKILL to a kernel's process group, at most once per kernel: once the
/// group is gone, its id can be another group's.
fn kill_group_once(pgid: i32, killed: &AtomicBool) {
    if !killed.swap(true, Ordering::AcqRel) && pgid > 1 {
        // SAFETY: killpg only sends a signal. A pgid above 1 names one
        // process group, the kernel's own (it leads a session of its own),
        // never the backend's and never every process.
        unsafe { libc::killpg(pgid, libc::SIGKILL) };
    }
}

/// The kernel's process leads a session of its own: no controlling
/// terminal, none of the terminal's signals, and its whole group can be
/// stopped. It also keeps no fd above 2 across the exec (no_inherited_fds).
fn own_session(cmd: &mut Command) {
    // SAFETY: the closure runs in the child between fork and exec. It
    // calls only setsid, which is async-signal-safe, and allocates nothing.
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    no_inherited_fds(cmd.as_std_mut());
}

/// A Command for any other process the backend starts (a language server,
/// a command the frontend runs, a Python probe): it keeps no fd above 2
/// across its exec (no_inherited_fds), so it never holds the guard's pipe.
pub(crate) fn command(program: impl AsRef<std::ffi::OsStr>) -> Command {
    let mut cmd = Command::new(program);
    no_inherited_fds(cmd.as_std_mut());
    cmd
}

/// The process `cmd` starts keeps no fd above 2 across its exec. Rust's std
/// on macOS makes a pipe or socket first and sets close-on-exec on it
/// after, so one made on another thread at the moment of the fork would
/// stay open in the new process for its whole life: a kernel's pipe that
/// a guard holds never reaches end of file while that guard lives, nor the
/// guard's pipe while a kernel, a language server or any other process the
/// backend started holds it. For every process the backend starts.
pub(crate) fn no_inherited_fds(cmd: &mut std::process::Command) {
    use std::os::unix::process::CommandExt;
    let last = highest_fd_to_mark();
    // SAFETY: the closure runs in the child between fork and exec, after
    // std set up its stdin, stdout and stderr. It calls only fcntl, which
    // is async-signal-safe, and allocates nothing.
    unsafe {
        cmd.pre_exec(move || {
            for fd in 3..=last {
                let flags = libc::fcntl(fd, libc::F_GETFD);
                if flags >= 0 && flags & libc::FD_CLOEXEC == 0 {
                    libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
                }
            }
            Ok(())
        });
    }
}

/// The highest fd a process forked now can have: the highest open one, plus
/// room for fds other threads open before the fork (a new fd takes the
/// lowest free number), within the fd limit.
fn highest_fd_to_mark() -> libc::c_int {
    let mut rl = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
    // SAFETY: getrlimit only fills the struct it is given.
    let limit = if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut rl) } == 0 {
        rl.rlim_cur.min(1 << 20) as libc::c_int
    } else {
        1 << 16
    };
    let open = std::fs::read_dir("/dev/fd").ok().map(|dir| {
        dir.filter_map(|e| e.ok()?.file_name().to_str()?.parse::<libc::c_int>().ok()).max().unwrap_or(2)
    });
    match open {
        Some(highest) => highest.saturating_add(FD_MARGIN).min(limit - 1),
        None => (limit - 1).min(1 << 16),
    }
}

/// The kernel's command: the kernelspec's env, then JPY_PARENT_PID (an
/// ipykernel exits within a second once this process is gone, even when
/// the guard is gone too), stdin closed, stdout and stderr read by the
/// backend, a session of its own.
fn kernel_command(spec: &KernelSpec, argv: &[String], cwd: Option<&Path>) -> Command {
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    for (k, v) in &spec.env {
        cmd.env(k, v);
    }
    cmd.env("JPY_PARENT_PID", std::process::id().to_string());
    if let Some(d) = cwd {
        cmd.current_dir(d);
    }
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    own_session(&mut cmd);
    cmd
}

/// What a spawn that failed says to the user. A kernel whose interpreter is
/// not there (NotFound, or PermissionDenied for one that cannot be executed)
/// gets the one line that names the kernel and the path (the check is made
/// again here: the file may have gone after the check that found it, or the
/// check may have been skipped); any other error is the error it is, an
/// `io::Error`, for the caller to say what was run.
fn spawn_error(spec: &KernelSpec, e: &std::io::Error) -> anyhow::Error {
    use std::io::ErrorKind::{NotFound, PermissionDenied};
    if matches!(e.kind(), NotFound | PermissionDenied) {
        if let Some(b) = kernelspec::interpreter_problem(spec) {
            return kernelspec::start_error(&spec.name, &b);
        }
    }
    anyhow::Error::new(std::io::Error::new(e.kind(), e.to_string()))
}

/// Spawns the kernel's process (`cmd`, made by `kernel_command` from `argv`).
/// A failure that names a broken interpreter is one line (`spawn_error`); any
/// other keeps what was run, and the full context is also logged at warn.
fn spawn_kernel(spec: &KernelSpec, argv: &[String], cwd: Option<&Path>, mut cmd: Command) -> Result<Child> {
    cmd.spawn().map_err(|e| {
        let context = format!(
            "spawning {:?} (cwd={:?}, argv0_exists={}, env_keys={:?})",
            argv,
            cwd,
            Path::new(&argv[0]).exists(),
            spec.env.keys().collect::<Vec<_>>()
        );
        tracing::warn!("{context}: {e}");
        let err = spawn_error(spec, &e);
        if err.is::<std::io::Error>() { err.context(context) } else { err }
    })
}

/// Why a start stopped after the spawn.
enum Stop {
    /// the kernel's process exited (not reaped yet: abort reaps it)
    Exited,
    Failed(anyhow::Error),
}

/// What a wait during a start ended with.
enum During<T> {
    Done(T),
    Exited,
    Late,
}

/// `fut`, unless the kernel's process exits first or `until` passes.
async fn during<F: Future>(child: &mut Leader, until: tokio::time::Instant, fut: F) -> During<F::Output> {
    tokio::select! {
        biased;
        () = child.exit() => During::Exited,
        v = fut => During::Done(v),
        _ = tokio::time::sleep_until(until) => During::Late,
    }
}

/// A kernel's process, and the sight of its exit without reaping it. While
/// an exited process is not reaped its pid, and so its group's id, cannot
/// be given to another process; so whatever else runs in its group is sent
/// SIGKILL (kill_group_once) before it is reaped (Child::wait), and the
/// signal can reach no other group.
struct Leader {
    child: Child,
    /// true once the process has exited, seen by a thread of its own that
    /// waits with WNOWAIT (wait_exited_unreaped); None when that thread
    /// cannot be started, and the exit is then seen by reaping the process
    exited: Option<watch::Receiver<bool>>,
}

impl Leader {
    fn new(child: Child) -> Leader {
        let exited = child.id().and_then(|pid| {
            let (tx, rx) = watch::channel(false);
            // Not tokio's blocking pool: dropping the runtime at exit waits
            // for every task still running there.
            let spawned = std::thread::Builder::new()
                .name("jnv-kexit".into())
                .stack_size(64 * 1024)
                .spawn(move || {
                    wait_exited_unreaped(pid);
                    tx.send_replace(true);
                });
            match spawned {
                Ok(_) => Some(rx),
                Err(e) => {
                    tracing::warn!("kernel: cannot start a thread to see pid {pid} exit ({e}); it is reaped at its exit");
                    None
                }
            }
        });
        Leader { child, exited }
    }

    /// Resolves once the process has exited; it is not reaped yet unless no
    /// thread could watch it.
    async fn exit(&mut self) {
        if let Some(rx) = &mut self.exited {
            if rx.wait_for(|e| *e).await.is_ok() {
                return;
            }
        }
        let _ = self.child.wait().await;
    }
}

/// Blocks until the child process `pid` has exited, and leaves it
/// unreaped (waitid with WEXITED | WNOWAIT). Returns at once when it is not
/// a child of this process any more.
// id_t is a u32 on macOS and on Linux.
#[allow(clippy::unnecessary_cast)]
fn wait_exited_unreaped(pid: u32) {
    let id = pid as libc::id_t;
    loop {
        // SAFETY: info is a valid siginfo_t for the call to fill in; waitid
        // with WNOWAIT only reads the child's state.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::waitid(libc::P_PID, id, &mut info, libc::WEXITED | libc::WNOWAIT) };
        if rc == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return;
        }
    }
}

/// Output produced by a running cell or kernel idle/busy transitions, etc.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum KernelEvent {
    Stream {
        msg_id: String,
        parent_msg_id: Option<String>,
        name: String, // "stdout" | "stderr"
        text: String,
    },
    DisplayData {
        msg_id: String,
        parent_msg_id: Option<String>,
        data: Value,     // mime bundle
        metadata: Value,
        transient: Value,
    },
    ExecuteResult {
        msg_id: String,
        parent_msg_id: Option<String>,
        execution_count: u64,
        data: Value,
        metadata: Value,
    },
    Error {
        msg_id: String,
        parent_msg_id: Option<String>,
        ename: String,
        evalue: String,
        traceback: Vec<String>,
    },
    Status {
        execution_state: String, // "busy" | "idle" | "starting"
        parent_msg_id: Option<String>,
    },
    ExecuteInput {
        parent_msg_id: Option<String>,
        execution_count: u64,
        code: String,
    },
    ExecuteReply {
        parent_msg_id: Option<String>,
        status: String, // "ok" | "error" | "abort"
        execution_count: u64,
    },
    UpdateDisplayData {
        msg_id: String,
        parent_msg_id: Option<String>,
        data: Value,
        metadata: Value,
        transient: Value,
    },
    ClearOutput {
        parent_msg_id: Option<String>,
        wait: bool,
    },
    KernelInfo {
        parent_msg_id: Option<String>,
        info: Value,
    },
    /// Widget comm traffic (ipywidgets). Binary buffers stay bytes. The JSON
    /// form skips them; the derived Debug form prints them, so a comm event must
    /// never reach a Debug-formatted path such as the pump's kernel_event
    /// fallback (the pump hands every comm event to widget_pre, which consumes it).
    CommOpen {
        msg_id: String,
        parent_msg_id: Option<String>,
        comm_id: String,
        target_name: String,
        data: Value,
        metadata: Value,
        #[serde(skip)]
        buffers: Vec<Bytes>,
    },
    CommMsg {
        msg_id: String,
        parent_msg_id: Option<String>,
        comm_id: String,
        data: Value,
        #[serde(skip)]
        buffers: Vec<Bytes>,
    },
    CommClose {
        parent_msg_id: Option<String>,
        comm_id: String,
        data: Value,
    },
    /// Internal, never sent to a cell or to Lua: the kernel's process has
    /// exited and everything it wrote before has been put on the channel
    /// ahead of this marker (see `sequence_exit`). The event pump flushes
    /// what it holds, reports the exit and ends.
    Exited,
}

impl KernelEvent {
    /// True for the widget comm variants, which the event pump hands to the
    /// widget store instead of the cell or global notification path.
    pub fn is_comm(&self) -> bool {
        matches!(
            self,
            KernelEvent::CommOpen { .. } | KernelEvent::CommMsg { .. } | KernelEvent::CommClose { .. }
        )
    }
}

pub struct Kernel {
    spec: KernelSpec,
    conn: ConnectionInfo,
    session: String,
    /// its process group, the dir of its start, its exit
    process: KernelProc,
    /// Outgoing-frame channel for shell socket (the socket-owning task drains
    /// this). Only what never waits goes through it directly (`shell_request`,
    /// `kernel_info`, comm messages); an execute_request goes through `gate`.
    shell_tx: mpsc::UnboundedSender<ZmqMessage>,
    /// Gives the kernel one run at a time (gate.rs): an execute_request is
    /// written once the run before it is over.
    gate: Arc<gate::ShellGate>,
    /// Outgoing-frame channel for control socket
    control_tx: mpsc::UnboundedSender<ZmqMessage>,
    iopub_handle: tokio::task::JoinHandle<()>,
    /// Take this once with `take_events()` and drive it from a single consumer task.
    events: Mutex<Option<mpsc::UnboundedReceiver<KernelEvent>>>,
    /// Outstanding shell requests awaiting their reply, keyed by msg_id.
    /// `complete` and `inspect` register a oneshot here BEFORE sending so the
    /// socket owner can deliver the matching reply directly. execute_request
    /// uses iopub events for streaming output and doesn't wait on this map.
    pending: Arc<DashMap<String, oneshot::Sender<Value>>>,
    /// What was sent on the shell channel and what the kernel showed of life,
    /// so a kernel that stops reading its shell socket is nudged (stall.rs).
    watch: Arc<ShellWatch>,
    /// When its process was spawned (the start of ready_probe's clock).
    t_spawn: Instant,
}

impl Kernel {
    /// Starts a kernel from `spec`: one attempt for a kernel that binds its
    /// own ports, up to RESERVED_ATTEMPTS for one given reserved ports,
    /// whose ports someone else can still take (then it exits with an
    /// address in use, and the next attempt gets new ports).
    pub async fn launch(spec: KernelSpec, cwd: Option<PathBuf>) -> Result<Self> {
        let rt = crate::kernel::connfile::runtime()?;
        let mode = PortMode::for_spec(&spec);
        let attempts = match mode {
            PortMode::KernelBinds => 1,
            PortMode::Reserved => RESERVED_ATTEMPTS,
        };
        let mut attempt = 1;
        loop {
            match Self::launch_once(&spec, cwd.clone(), rt, mode, attempt).await {
                Ok(kernel) => return Ok(kernel),
                Err(LaunchError::AddrInUse(e)) if attempt < attempts => {
                    tracing::info!("kernel start: attempt {attempt} failed: {e:#}");
                    attempt += 1;
                    tracing::warn!(
                        "kernel start: address in use, retrying with new ports (attempt {attempt} of {RESERVED_ATTEMPTS})"
                    );
                }
                Err(LaunchError::AddrInUse(e) | LaunchError::Other(e)) => return Err(e),
            }
        }
    }

    async fn launch_once(
        spec: &KernelSpec,
        cwd: Option<PathBuf>,
        rt: &'static Runtime,
        mode: PortMode,
        attempt: u32,
    ) -> Result<Self, LaunchError> {
        use LaunchError::Other;
        let name = &spec.name;
        // 1. A dir of its own for this start (made again when something
        // removed the backend's dir).
        let kdir = rt.new_kernel_dir().map_err(Other)?;

        // 2. The ports.
        let mut held = Vec::new();
        let (ports, how) = match (mode, attempt) {
            (PortMode::KernelBinds, _) => ([0; 5], None),
            (PortMode::Reserved, 1 | 2) => {
                let v = tokio::task::spawn_blocking(|| reserve_ports(5))
                    .await
                    .map_err(|e| Other(anyhow!("reserving ports for kernel '{name}': {e}")))?
                    .map_err(|e| Other(anyhow!("cannot reserve ports for kernel '{name}': {e}")))?;
                (five(v).map_err(Other)?, Some("reserved"))
            }
            (PortMode::Reserved, _) => {
                let (v, listeners) =
                    pick_held(5).map_err(|e| Other(anyhow!("cannot pick ports for kernel '{name}': {e}")))?;
                held = listeners;
                (five(v).map_err(Other)?, Some("picked"))
            }
        };

        // 3. The connection file (0600, a new file).
        let conn = ConnectionInfo::new(name, ports);
        if let Some(how) = how {
            tracing::info!("kernel ports: {how} {}", port_list(&conn.ports()));
        }
        kdir.write_connection(&conn).map_err(Other)?;

        // 4. The command.
        let conn_path = kdir.conn_path();
        tracing::info!(conn = %conn_path.display(), kernel = %name, ?mode, attempt, "launching kernel");
        let argv: Vec<String> = spec
            .argv
            .iter()
            .map(|a| {
                a.replace("{connection_file}", conn_path.to_string_lossy().as_ref())
                    .replace("{resource_dir}", spec.path.to_string_lossy().as_ref())
            })
            .collect();
        if argv.is_empty() {
            return Err(Other(anyhow!("kernel '{name}' has empty argv")));
        }
        // A cwd that is missing fails the spawn with the same ENOENT as a
        // missing argv[0], so it is checked here; the kernel then runs in
        // the backend's own cwd.
        let resolved_cwd = match cwd {
            Some(d) if d.exists() => Some(d),
            Some(d) => {
                tracing::warn!("kernel cwd {} does not exist; spawning without chdir", d.display());
                None
            }
            None => None,
        };
        let cmd = kernel_command(spec, &argv, resolved_cwd.as_deref());

        // 5. The spawn; from now on the kernel's group is registered with
        // the guard.
        drop(held);
        let child = spawn_kernel(spec, &argv, resolved_cwd.as_deref(), cmd).map_err(Other)?;
        let Some(pid) = child.id() else {
            return Err(Other(anyhow!("kernel '{name}' was gone right after its spawn")));
        };
        let mut child = Leader::new(child);
        // it leads its own session, so its group id is its pid
        let pgid = pid as i32;
        crate::kernel::guard::register(pgid);
        let t_spawn = Instant::now();
        let deadline = tokio::time::Instant::from_std(t_spawn + START_TIMEOUT);

        // 6. Its stdout and stderr are read from now on (a full pipe would
        // block it); until the start is over, the end of its stderr is kept
        // for an error message.
        let (tx, rx) = mpsc::unbounded_channel::<KernelEvent>();
        // The execute_request the kernel runs, written by the gate: IPython's
        // `!cmd` shell output that IPython did not capture via sys.stdout
        // (the kernel's own fd 1 and 2) is attributed to that cell.
        let active_msg_id: Arc<parking_lot::Mutex<Option<String>>> = Arc::new(parking_lot::Mutex::new(None));
        let tail: StartTail = Arc::new(parking_lot::Mutex::new(Some(String::new())));
        // IPython's `!cmd` shell magic writes to the kernel's fd 1 directly
        // (a subprocess inherits it), not through sys.stdout's iopub
        // redirection, so the pipes are forwarded as Stream events.
        let stdout_task = child.child.stdout.take().map(|s| {
            tokio::spawn(drain_pipe(s, "stdout".to_string(), active_msg_id.clone(), tx.clone(), None))
        });
        let stderr_task = child.child.stderr.take().map(|s| {
            tokio::spawn(drain_pipe(s, "stderr".to_string(), active_msg_id.clone(), tx.clone(), Some(tail.clone())))
        });

        // 7 to 9. Its ports, the sockets, and for reserved ports its answer.
        let session = Uuid::new_v4().to_string();
        let (conn, shell, control, iopub) =
            match bring_up(&mut child, name, &kdir, conn, mode, t_spawn, deadline, &session).await {
                Ok(up) => up,
                Err(stop) => return Err(abort(child, pgid, &kdir, stderr_task, &tail, name, stop).await),
            };
        // the start is over: its stderr is no longer kept
        *tail.lock() = None;

        // 10. Running.
        tracing::info!("kernel sockets connected {} ms after spawn", t_spawn.elapsed().as_millis());
        let key = conn.key.as_bytes().to_vec();
        let key_for_nudges = key.clone();
        let flow = Arc::new(IopubFlow::new());
        let sw = Arc::new(ShellWatch::new());
        // The gate sits in front of the shell channel. A run is over when the
        // iopub task has read its idle status and the shell socket's owner
        // its reply (the two ends of the kernel's answer). The owner holds the
        // gate weakly: the gate holds the owner's sender, and a strong
        // reference would keep the owner and its socket alive after the kernel
        // (the strong holders are the Kernel and the iopub task, which is
        // aborted at kill and at drop). The gate tells the stall watch of an
        // execute_request when it writes it, not when it is given: one held
        // behind a long run has not reached the kernel yet.
        let (shell_tx, shell_rx) = mpsc::unbounded_channel::<ZmqMessage>();
        // A new kernel's gate holds every run until the kernel's iopub is seen
        // to reach the backend (gate.rs; the ready probe asks for it).
        let gate = gate::ShellGate::new(shell_tx.clone(), active_msg_id.clone(), sw.clone(), false);
        let iopub_handle =
            tokio::spawn(iopub_loop(iopub, key.clone(), tx.clone(), flow.clone(), sw.clone(), gate.clone()));
        // One owner per shell and control socket: a select on its outgoing
        // channel and the socket's recv.
        let (control_tx, control_rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let pending: Arc<DashMap<String, oneshot::Sender<Value>>> = Arc::new(DashMap::new());
        tokio::spawn(socket_owner(
            shell,
            shell_rx,
            key.clone(),
            tx.clone(),
            "shell",
            Some(pending.clone()),
            Some(Arc::downgrade(&gate)),
            Some(shell_gate::PATIENCE),
        ));
        let tx_exit_marker = tx.clone();
        tokio::spawn(socket_owner(control, control_rx, key, tx, "control", None, None, None));

        // 11. A task owns the kernel's process from now on, and another puts
        // the exit marker on the event channel once all that the kernel wrote
        // before it exited is there.
        let (tx_exit, exited) = watch::channel(false);
        let killed = Arc::new(AtomicBool::new(false));
        let (stopped, stopped_rx) = watch::channel(false);
        tokio::spawn(watch_exit(child, pgid, kdir.clone(), killed.clone(), tx_exit));
        tokio::spawn(stall::watchdog(sw.clone(), conn.endpoint(conn.shell_port), key_for_nudges, session.clone(), exited.clone()));
        let drains: Vec<JoinHandle<()>> = stdout_task.into_iter().chain(stderr_task).collect();
        tokio::spawn(sequence_exit(exited.clone(), stopped_rx, drains, flow, tx_exit_marker));

        // 12.
        Ok(Self {
            spec: spec.clone(),
            conn,
            session,
            process: KernelProc { pgid, exited, dir: kdir, killed, stopped },
            shell_tx,
            gate,
            control_tx,
            iopub_handle,
            events: Mutex::new(Some(rx)),
            pending,
            watch: sw,
            t_spawn,
        })
    }

    pub fn spec(&self) -> &KernelSpec { &self.spec }
    pub fn session(&self) -> &str { &self.session }

    /// A kernel with no process and no sockets, only an identity (its
    /// `session`) and the dir `dir`, for tests of what holds one in a slot.
    #[cfg(test)]
    pub(crate) fn stub(session: &str, dir: Arc<KernelDir>) -> Kernel {
        Self::stub_with_shell(session, dir).0
    }

    /// `stub`, with the receiving end of its shell channel: what the backend
    /// writes to the kernel (a run the gate writes, a complete_request)
    /// arrives on it, so a test reads what would have reached the socket.
    #[cfg(test)]
    pub(crate) fn stub_with_shell(session: &str, dir: Arc<KernelDir>) -> (Kernel, mpsc::UnboundedReceiver<ZmqMessage>) {
        let (shell_tx, shell_rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let (control_tx, _) = mpsc::unbounded_channel::<ZmqMessage>();
        let (_, exited) = watch::channel(false);
        let sw = Arc::new(ShellWatch::new());
        let gate = gate::ShellGate::new(shell_tx.clone(), Arc::new(parking_lot::Mutex::new(None)), sw.clone(), true);
        let kernel = Kernel {
            spec: KernelSpec {
                name: "stub".into(),
                path: PathBuf::new(),
                argv: Vec::new(),
                display_name: "Stub".into(),
                language: "python".into(),
                interrupt_mode: None,
                env: Default::default(),
                metadata: Value::Null,
                broken: None,
            },
            conn: ConnectionInfo::new("stub", [0; 5]),
            session: session.to_string(),
            // no group (pgid 0 is never signalled) and nothing to wait for
            process: KernelProc { pgid: 0, exited, dir, killed: Arc::new(AtomicBool::new(true)), stopped: watch::channel(false).0 },
            shell_tx,
            gate,
            control_tx,
            iopub_handle: tokio::spawn(async {}),
            events: Mutex::new(None),
            pending: Arc::new(DashMap::new()),
            watch: sw,
            t_spawn: Instant::now(),
        };
        (kernel, shell_rx)
    }

    /// A future that resolves when the kernel is idle, with the time since
    /// its spawn: a signed kernel_info_request goes out when the future is
    /// first polled and the future ends with its reply. It ends with an
    /// error when the kernel's process exits first, or after START_TIMEOUT.
    /// It owns what it needs (clones of the shell channel, the pending map,
    /// the key, the session id, the exit watch and the gate), so it outlives
    /// the borrow of the kernel and can run in a task of its own. After the
    /// reply it makes sure the kernel's iopub reaches the backend before the
    /// gate writes a run (`confirm_iopub`), and whatever its outcome the gate
    /// holds no run past it. The backend's start always runs it
    /// (`launch_into`); a kernel whose probe is never run writes no run.
    pub fn ready_probe(&self) -> impl Future<Output = Result<Duration>> + Send + 'static {
        let shell_tx = self.shell_tx.clone();
        let pending = self.pending.clone();
        let key = self.conn.key.as_bytes().to_vec();
        let session = self.session.clone();
        let exited = self.process.exited.clone();
        let t_spawn = self.t_spawn;
        let gate = self.gate.clone();
        async move {
            let first = probe_ready(shell_tx.clone(), pending.clone(), key.clone(), session.clone(), exited.clone(), t_spawn).await;
            if first.is_ok() {
                let ask = || probe_ready(shell_tx.clone(), pending.clone(), key.clone(), session.clone(), exited.clone(), t_spawn);
                if !confirm_iopub(&gate, IOPUB_WAIT, IOPUB_TRIES, ask).await && !gate.is_live() {
                    tracing::warn!(
                        "kernel start: no message of the kernel's iopub came for {IOPUB_TRIES} kernel_info requests; its runs go without it"
                    );
                }
            }
            gate.on_iopub();
            first
        }
    }

    /// Move the events receiver out. Returns None if already taken.
    pub async fn take_events(&self) -> Option<mpsc::UnboundedReceiver<KernelEvent>> {
        self.events.lock().await.take()
    }

    /// Send `execute_request`. Returns the msg_id that's already known BEFORE
    /// the bytes hit the wire, so callers can register routing tables before
    /// iopub events start coming back.
    pub async fn execute(&self, code: &str) -> Result<String> {
        self.execute_with_id(code, Uuid::new_v4().to_string()).await
    }

    /// Same as `execute`, but the msg_id is provided externally, handy for
    /// pre-registering msg_id → cell_id BEFORE the request goes out, avoiding
    /// the race where iopub events arrive before the routing map is updated.
    pub async fn execute_with_id(&self, code: &str, msg_id: String) -> Result<String> {
        self.execute_with_id_opts(code, msg_id, false, true).await
    }

    /// `execute_with_id` with explicit silent and store_history flags.
    /// silent=true tells the kernel not to broadcast iopub results AND
    /// not to increment the execution counter. store_history=false also
    /// keeps the run out of Out[N] cache. The request is written to the
    /// kernel once the kernel's run before it is over (gate.rs); this returns
    /// when it is given to the gate, not when it is written.
    pub async fn execute_with_id_opts(
        &self,
        code: &str,
        msg_id: String,
        silent: bool,
        store_history: bool,
    ) -> Result<String> {
        let mut msg = Message::new(
            "execute_request",
            self.session.clone(),
            protocol::execute_request(code, silent, store_history),
        );
        msg.header.msg_id = msg_id.clone();
        let key = self.conn.key.as_bytes();
        let frames = msg.to_frames(key)?;
        let zmsg = frames_to_zmq(frames);
        // The kernel gets one run at a time: the gate writes this request
        // now or once the run before it is over, and when it does, marks it
        // as the active execute (for drain_pipe's raw stdout/stderr lines)
        // and tells the stall watch it went out.
        self.gate.execute(msg_id.clone(), silent, zmsg)?;
        Ok(msg_id)
    }

    /// Whether a run is in flight on this kernel: one the gate gave the
    /// socket (or holds behind the one it gave) whose idle status and reply
    /// have not both come (gate.rs). ipykernel reads its shell socket only
    /// between runs, so a `complete_request` or `inspect_request` written now
    /// waits for the run; a caller that would rather have no answer than a
    /// late one (a hover or a completion in an editor) asks first.
    pub fn running(&self) -> bool {
        self.gate.running()
    }

    /// Both ends of the answer to run `msg_id` came (a test's way to end a
    /// run the gate was given).
    #[cfg(test)]
    pub(crate) fn end_run(&self, msg_id: &str) {
        self.gate.on_idle(msg_id);
        self.gate.on_reply(msg_id);
    }

    /// Send `complete_request` and await the kernel's `complete_reply`.
    /// Returns the reply content as JSON: `{matches, cursor_start, cursor_end,
    /// metadata, status}`. Times out at 2s.
    pub async fn complete(&self, code: &str, cursor_pos: usize) -> Result<Value> {
        self.shell_request(
            "complete_request",
            json!({ "code": code, "cursor_pos": cursor_pos }),
        )
        .await
    }

    /// Send `inspect_request` and await the kernel's `inspect_reply`.
    /// Returns `{status, found, data, metadata}`. detail_level 0 = brief, 1 = full.
    pub async fn inspect(&self, code: &str, cursor_pos: usize, detail_level: u8) -> Result<Value> {
        self.shell_request(
            "inspect_request",
            json!({ "code": code, "cursor_pos": cursor_pos, "detail_level": detail_level }),
        )
        .await
    }

    /// Send a shell-channel request that expects a single reply (not iopub
    /// events). Registers a oneshot in `pending` keyed by msg_id BEFORE the
    /// frame goes out, so the socket owner can route the reply directly.
    async fn shell_request(&self, msg_type: &'static str, content: Value) -> Result<Value> {
        let msg_id = Uuid::new_v4().to_string();
        let (tx, rx) = oneshot::channel();
        self.pending.insert(msg_id.clone(), tx);

        let mut msg = Message::new(msg_type, self.session.clone(), content);
        msg.header.msg_id = msg_id.clone();
        let key = self.conn.key.as_bytes();
        let frames = msg.to_frames(key)?;
        let zmsg = frames_to_zmq(frames);
        self.watch.sent(&msg_id);
        if self.shell_tx.send(zmsg).is_err() {
            self.pending.remove(&msg_id);
            return Err(anyhow!("shell channel closed"));
        }

        match tokio::time::timeout(Duration::from_millis(2000), rx).await {
            Ok(Ok(reply)) => Ok(reply),
            Ok(Err(_)) => {
                self.pending.remove(&msg_id);
                Err(anyhow!("{msg_type} reply dropped"))
            }
            Err(_) => {
                self.pending.remove(&msg_id);
                Err(anyhow!("{msg_type} timed out"))
            }
        }
    }

    /// A synchronous sender for this kernel's comm traffic: it owns a clone of
    /// the shell channel and the signing key (see CommSender). The session keeps
    /// it for as long as this kernel is its current one.
    pub fn comm_sender(&self) -> CommSender {
        CommSender::new(
            self.shell_tx.clone(),
            self.conn.key.as_bytes().to_vec(),
            self.session.clone(),
        )
        .watched(self.watch.clone())
    }

    pub async fn kernel_info(&self) -> Result<()> {
        let msg = Message::new(
            "kernel_info_request",
            self.session.clone(),
            protocol::kernel_info_request(),
        );
        let key = self.conn.key.as_bytes();
        let frames = msg.to_frames(key)?;
        self.watch.sent(&msg.header.msg_id);
        self.shell_tx.send(frames_to_zmq(frames)).map_err(|_| anyhow!("shell closed"))?;
        Ok(())
    }

    pub async fn interrupt(&self) -> Result<()> {
        let msg = Message::new(
            "interrupt_request",
            self.session.clone(),
            protocol::interrupt_request(),
        );
        let key = self.conn.key.as_bytes();
        let frames = msg.to_frames(key)?;
        self.control_tx.send(frames_to_zmq(frames)).map_err(|_| anyhow!("control closed"))?;
        Ok(())
    }

    pub async fn shutdown(&self, restart: bool) -> Result<()> {
        let msg = Message::new(
            "shutdown_request",
            self.session.clone(),
            protocol::shutdown_request(restart),
        );
        let key = self.conn.key.as_bytes();
        let frames = msg.to_frames(key)?;
        self.control_tx.send(frames_to_zmq(frames)).map_err(|_| anyhow!("control closed"))?;
        Ok(())
    }

    /// Stops the kernel with its whole process group and waits, up to 5 s,
    /// for the task that owns its process to see it exit (that task removes
    /// its dir and unregisters it from the guard; both are done here too,
    /// for a kernel that did not exit in time).
    pub async fn kill(&self) -> Result<()> {
        self.iopub_handle.abort();
        self.process.kill_group();
        let mut exited = self.process.exited.clone();
        let wait = async move { exited.wait_for(|e| *e).await.is_ok() };
        if tokio::time::timeout(Duration::from_secs(5), wait).await.is_err() {
            tracing::warn!(pgid = self.process.pgid, "kernel: still running 5 s after SIGKILL");
        }
        self.process.dir.remove();
        crate::kernel::guard::unregister(self.process.pgid);
        Ok(())
    }
}

impl Drop for Kernel {
    /// Whatever path drops a kernel, its group is stopped and its dir and
    /// registration go (each step happens once, so after kill() this does
    /// nothing).
    fn drop(&mut self) {
        self.iopub_handle.abort();
        self.process.kill_group();
        self.process.dir.remove();
        crate::kernel::guard::unregister(self.process.pgid);
    }
}

/// Sends a signed kernel_info_request through `shell_tx` and waits for its
/// reply (delivered by the shell's socket owner through `pending`), the
/// kernel's exit (`exited`) or START_TIMEOUT, whichever comes first. Ok is
/// the time since `t_spawn`; on an error the pending entry is removed.
async fn probe_ready(
    shell_tx: mpsc::UnboundedSender<ZmqMessage>,
    pending: Arc<DashMap<String, oneshot::Sender<Value>>>,
    key: Vec<u8>,
    session: String,
    mut exited: watch::Receiver<bool>,
    t_spawn: Instant,
) -> Result<Duration> {
    let mut msg = Message::new("kernel_info_request", session, protocol::kernel_info_request());
    msg.header.msg_id = format!("{READY_PROBE_PREFIX}{}", Uuid::new_v4());
    let id = msg.header.msg_id.clone();
    let frames = msg.to_frames(&key)?;
    let (tx, rx) = oneshot::channel();
    pending.insert(id.clone(), tx);
    if shell_tx.send(frames_to_zmq(frames)).is_err() {
        pending.remove(&id);
        return Err(anyhow!("shell channel closed"));
    }
    let out = tokio::select! {
        reply = rx => match reply {
            Ok(_) => Ok(t_spawn.elapsed()),
            Err(_) => Err(anyhow!("the kernel_info reply was dropped")),
        },
        // Ok(_) and Err(_) both mean the exit watch ended: the exit was
        // reported, or the task that reports it is gone.
        _ = exited.wait_for(|e| *e) => Err(anyhow!("the kernel exited before it was idle")),
        _ = tokio::time::sleep(START_TIMEOUT) => {
            Err(anyhow!("the kernel was not idle within {} s", START_TIMEOUT.as_secs()))
        }
    };
    if out.is_err() {
        pending.remove(&id);
    }
    out
}

/// Waits until the kernel's iopub is seen to reach the backend (`gate`'s
/// `on_iopub`, from the iopub loop) and returns true; while it is not, after
/// each `wait` it asks again (`ask`: another kernel_info_request, whose busy
/// and idle are the message that shows it), `tries` times in all counting
/// the probe before it. False when the asks ran out or one failed (the
/// kernel exited, the channel closed). The kernel's PUB socket drops what it
/// publishes before it took the subscription in, so the status of the first
/// kernel_info may never come, and that of a later one does.
async fn confirm_iopub<F, Fut>(gate: &gate::ShellGate, wait: Duration, tries: u32, mut ask: F) -> bool
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<Duration>>,
{
    let mut asked = 1;
    loop {
        let until = Instant::now() + wait;
        while !gate.is_live() && Instant::now() < until {
            tokio::time::sleep(POLL).await;
        }
        if gate.is_live() {
            return true;
        }
        if asked >= tries {
            return false;
        }
        if ask().await.is_err() {
            return false;
        }
        asked += 1;
    }
}

fn five(v: Vec<u16>) -> Result<[u16; 5]> {
    v.try_into().map_err(|v: Vec<u16>| anyhow!("expected 5 ports, got {}", v.len()))
}

/// Owns a running kernel's process until it exits, for any reason. Then
/// whatever else runs in its group is stopped while the process is not
/// reaped yet (Leader), the process is reaped, its dir is removed and its
/// group unregistered from the guard (so the guard never signals a group id
/// that may be reused), and only then is the exit reported.
async fn watch_exit(
    mut child: Leader,
    pgid: i32,
    dir: Arc<KernelDir>,
    killed: Arc<AtomicBool>,
    tx_exit: watch::Sender<bool>,
) {
    child.exit().await;
    #[cfg(test)]
    tests::note_kill(pgid);
    kill_group_once(pgid, &killed);
    let st = child.child.wait().await;
    tracing::info!(?st, pgid, "kernel process exited");
    dir.remove();
    crate::kernel::guard::unregister(pgid);
    tx_exit.send_replace(true);
}

/// Steps 7 to 9 of a start, each ended early by the kernel's exit and
/// bounded by `deadline`: the kernel's ports, the connected shell, control
/// and iopub sockets, and for reserved ports a signed kernel_info_reply.
#[allow(clippy::too_many_arguments)]
async fn bring_up(
    child: &mut Leader,
    name: &str,
    kdir: &KernelDir,
    conn: ConnectionInfo,
    mode: PortMode,
    t_spawn: Instant,
    deadline: tokio::time::Instant,
    session: &str,
) -> Result<(ConnectionInfo, DealerSocket, DealerSocket, SubSocket), Stop> {
    match mode {
        PortMode::KernelBinds => {
            // 7. The kernel wrote back the ports it bound.
            let conn = loop {
                #[cfg(test)]
                tests::WRITE_BACK_READS.with(|r| r.borrow_mut().push(t_spawn.elapsed()));
                match kdir.read_written_back(&conn) {
                    Ok(Some(c)) => {
                        tracing::info!("kernel ports: written back by the kernel in {} ms", t_spawn.elapsed().as_millis());
                        break c;
                    }
                    Ok(None) => {}
                    Err(e) => return Err(Stop::Failed(e)),
                }
                pause(child, deadline, POLL, name, WRITE_PORTS).await?;
            };
            // 8. Its own ports, bound before they were written: a failed
            // connect is a failed start.
            let (shell, control, iopub) = connect_all(child, deadline, &conn, name).await?;
            #[cfg(test)]
            tests::CONNECTED_AT.with(|c| c.set(Some(Instant::now())));
            Ok((conn, shell, control, iopub))
        }
        PortMode::Reserved => {
            // 7 and 8. The ports were reserved, but another process can
            // still hold one: then a connect finds that process (it fails,
            // or never completes) while the kernel, which cannot bind the
            // port, exits with an address in use, and that exit ends the
            // start (a new attempt gets new ports). So until the kernel's
            // sockets answer, its exit or the deadline, the ports are
            // probed and connected again.
            let mut misses = 0u32;
            let (shell, control, iopub) = loop {
                wait_open(child, deadline, t_spawn, &conn, name).await?;
                match connect_all(child, deadline, &conn, name).await {
                    Ok(sockets) => {
                        #[cfg(test)]
                        tests::CONNECTED_AT.with(|c| c.set(Some(Instant::now())));
                        break sockets;
                    }
                    Err(Stop::Failed(e)) => {
                        if misses == 0 {
                            tracing::info!("kernel start: {e:#}; trying again while the kernel runs");
                        }
                        misses += 1;
                        pause(child, deadline, poll_step(t_spawn.elapsed()), name, "open its ports").await?;
                    }
                    Err(stop) => return Err(stop),
                }
            };
            if misses > 0 {
                tracing::info!("kernel start: the sockets connected after {misses} failed tries");
            }
            // 9. The kernel counts as started only once it answers, signed
            // with this file's key: the ports are its own.
            let mut shell = shell;
            kernel_info_handshake(child, deadline, &mut shell, &conn, session, name).await?;
            Ok((conn, shell, control, iopub))
        }
    }
}

fn late(name: &str, what: &str) -> Stop {
    // A kernel taken for ipykernel that never writes its ports back is
    // most likely another kernel: name the setting that gives it reserved
    // ports.
    let hint = if what == WRITE_PORTS {
        "; if it is not ipykernel, add \"jupynvim\": {\"ports\": \"reserved\"} to the metadata of its kernel.json"
    } else {
        ""
    };
    Stop::Failed(anyhow!("kernel '{name}' did not {what} within {} s{hint}", START_TIMEOUT.as_secs()))
}

/// Waits `d`, ended early by the kernel's exit or the deadline (`what` the
/// kernel did not do by then).
async fn pause(
    child: &mut Leader,
    deadline: tokio::time::Instant,
    d: Duration,
    name: &str,
    what: &str,
) -> Result<(), Stop> {
    #[cfg(test)]
    if what == WRITE_PORTS {
        tests::WRITE_BACK_PAUSE_MAX.with(|m| m.set(m.get().max(d)));
    }
    match during(child, deadline, tokio::time::sleep(d)).await {
        During::Done(()) => Ok(()),
        During::Exited => Err(Stop::Exited),
        During::Late => Err(late(name, what)),
    }
}

/// Until something accepts a connection on the shell, iopub and control
/// ports (a refused connect returns at once on loopback, so the sockets'
/// connects never meet zeromq's backoff). Probed as often as poll_step says
/// for the time since the spawn (`t_spawn`).
async fn wait_open(
    child: &mut Leader,
    deadline: tokio::time::Instant,
    t_spawn: Instant,
    conn: &ConnectionInfo,
    name: &str,
) -> Result<(), Stop> {
    let ports = [conn.shell_port, conn.iopub_port, conn.control_port];
    let mut open = [false; 3];
    loop {
        #[cfg(test)]
        {
            tests::PROBE_ROUNDS.with(|n| n.set(n.get() + 1));
            tests::PROBE_TIMES.with(|t| t.borrow_mut().push(t_spawn.elapsed()));
        }
        let probe = async {
            for (i, p) in ports.iter().enumerate() {
                if !open[i] {
                    let c = tokio::net::TcpStream::connect((conn.ip.as_str(), *p));
                    open[i] = matches!(tokio::time::timeout(PROBE_TIMEOUT, c).await, Ok(Ok(_)));
                }
            }
            open.iter().all(|o| *o)
        };
        match during(child, deadline, probe).await {
            During::Done(true) => return Ok(()),
            During::Done(false) => {}
            During::Exited => return Err(Stop::Exited),
            During::Late => return Err(late(name, "open its ports")),
        }
        let since = t_spawn.elapsed();
        let step = poll_step(since);
        #[cfg(test)]
        tests::PROBE_PAUSES.with(|p| p.borrow_mut().push((since, step)));
        pause(child, deadline, step, name, "open its ports").await?;
    }
}

/// New shell, control and iopub sockets connected to the kernel's ports
/// (iopub subscribes to everything before it connects).
async fn connect_all(
    child: &mut Leader,
    deadline: tokio::time::Instant,
    conn: &ConnectionInfo,
    name: &str,
) -> Result<(DealerSocket, DealerSocket, SubSocket), Stop> {
    let mut shell = DealerSocket::new();
    let mut control = DealerSocket::new();
    let mut iopub = SubSocket::new();
    iopub.subscribe("").await.map_err(|e| Stop::Failed(anyhow!("iopub subscribe: {e}")))?;
    connect_one(child, deadline, &mut shell, &conn.endpoint(conn.shell_port), name, "shell").await?;
    connect_one(child, deadline, &mut control, &conn.endpoint(conn.control_port), name, "control").await?;
    connect_one(child, deadline, &mut iopub, &conn.endpoint(conn.iopub_port), name, "iopub").await?;
    Ok((shell, control, iopub))
}

/// Sends a kernel_info_request on shell and waits for its reply, signed with
/// the connection's key; anything else on shell is skipped.
async fn kernel_info_handshake(
    child: &mut Leader,
    deadline: tokio::time::Instant,
    shell: &mut DealerSocket,
    conn: &ConnectionInfo,
    session: &str,
    name: &str,
) -> Result<(), Stop> {
    let what = "answer kernel_info";
    let key = conn.key.as_bytes();
    let mut request = Message::new("kernel_info_request", session.to_string(), protocol::kernel_info_request());
    // no run: its busy and idle are not the kernel's state (READY_PROBE_PREFIX)
    request.header.msg_id = format!("{READY_PROBE_PREFIX}{}", Uuid::new_v4());
    let id = request.header.msg_id.clone();
    let frames = request.to_frames(key).map_err(Stop::Failed)?;
    match during(child, deadline, shell.send(frames_to_zmq(frames))).await {
        During::Done(Ok(())) => {}
        During::Done(Err(e)) => return Err(Stop::Failed(anyhow!("kernel '{name}': kernel_info_request: {e}"))),
        During::Exited => return Err(Stop::Exited),
        During::Late => return Err(late(name, what)),
    }
    loop {
        match during(child, deadline, shell.recv()).await {
            During::Done(Ok(z)) => match Message::from_frames(zmq_to_frames(z), key) {
                Ok(m) if m.header.msg_type == "kernel_info_reply"
                    && m.parent_header.get("msg_id").and_then(Value::as_str) == Some(id.as_str()) =>
                {
                    return Ok(())
                }
                Ok(m) => tracing::info!("kernel start: {} on shell before the kernel_info_reply; skipped", m.header.msg_type),
                Err(e) if e.to_string().starts_with("HMAC") => {
                    tracing::warn!("kernel start: a message on shell failed its signature check; skipped")
                }
                Err(e) => tracing::warn!("kernel start: a message on shell was skipped: {e}"),
            },
            During::Done(Err(e)) => {
                tracing::warn!("kernel start: shell recv: {e}");
                pause(child, deadline, Duration::from_millis(50), name, what).await?;
            }
            During::Exited => return Err(Stop::Exited),
            During::Late => return Err(late(name, what)),
        }
    }
}

/// Connects one socket to the kernel, ended early by the kernel's exit and
/// bounded by CONNECT_TIMEOUT (zeromq's connect never gives up by itself).
async fn connect_one<S: Socket>(
    child: &mut Leader,
    deadline: tokio::time::Instant,
    sock: &mut S,
    endpoint: &str,
    name: &str,
    label: &str,
) -> Result<(), Stop> {
    let until = deadline.min(tokio::time::Instant::now() + CONNECT_TIMEOUT);
    match during(child, until, sock.connect(endpoint)).await {
        During::Done(Ok(())) => Ok(()),
        During::Done(Err(e)) => Err(Stop::Failed(anyhow!("kernel '{name}': connecting its {label} socket to {endpoint}: {e}"))),
        During::Exited => Err(Stop::Exited),
        During::Late => Err(Stop::Failed(anyhow!(
            "kernel '{name}': its {label} socket at {endpoint} did not connect within {} s",
            CONNECT_TIMEOUT.as_secs()
        ))),
    }
}

/// Ends a start that failed after the spawn: the kernel's group is stopped,
/// unregistered and its dir removed; then the error, with the end of the
/// kernel's stderr, classified as an address in use or not.
async fn abort(
    mut child: Leader,
    pgid: i32,
    kdir: &KernelDir,
    stderr_task: Option<JoinHandle<()>>,
    tail: &StartTail,
    name: &str,
    stop: Stop,
) -> LaunchError {
    // the group first, then the process is reaped (Leader)
    #[cfg(test)]
    tests::note_kill(pgid);
    kill_group_once(pgid, &AtomicBool::new(false));
    let st = tokio::time::timeout(Duration::from_secs(2), child.child.wait()).await;
    crate::kernel::guard::unregister(pgid);
    kdir.remove();
    // the rest of its stderr: every process that wrote it is gone now
    if let Some(t) = stderr_task {
        let _ = tokio::time::timeout(Duration::from_secs(1), t).await;
    }
    let tail = tail.lock().take().unwrap_or_default();
    let out = last_lines(&tail, 20);
    let err = match stop {
        Stop::Exited => {
            let st = match st {
                Ok(Ok(s)) => s.to_string(),
                Ok(Err(e)) => format!("status unknown: {e}"),
                Err(_) => "status unknown: not reaped within 2 s".to_string(),
            };
            anyhow!("kernel '{name}' exited during start ({st}): {}", if out.is_empty() { "nothing on stderr" } else { out })
        }
        Stop::Failed(e) if out.is_empty() => e,
        Stop::Failed(e) => anyhow!("{e:#}; its stderr ended with:\n{out}"),
    };
    classify(&tail, err)
}

/// Owns a DEALER socket. Drains an outgoing channel and recv()s replies.
/// Replies are parsed and forwarded as ExecuteReply (or other shell-side msg).
async fn socket_owner(
    mut sock: DealerSocket,
    mut out_rx: mpsc::UnboundedReceiver<ZmqMessage>,
    key: Vec<u8>,
    tx: mpsc::UnboundedSender<KernelEvent>,
    label: &'static str,
    pending: Option<Arc<DashMap<String, oneshot::Sender<Value>>>>,
    run_gate: Option<Weak<gate::ShellGate>>,
    gate_patience: Option<Duration>,
) {
    // The shell socket sends through the request gate (shell_gate.rs): a
    // message goes out only while no reply is owed for the request before it,
    // and a reply that does not come in `gate_patience` is given up. Control
    // has none: its requests (interrupt, shutdown) must go out at once. The
    // run gate (gate.rs, `run_gate`) sits above it: it writes a run to this
    // socket's channel only once the run before it is over.
    let mut gate = gate_patience.map(shell_gate::RequestGate::new);
    loop {
        // when the request in flight has been waited for long enough
        let expiry = async {
            match gate.as_ref().and_then(|g| g.deadline()) {
                Some(at) => tokio::time::sleep_until(at).await,
                None => std::future::pending::<()>().await,
            }
        };
        tokio::select! {
            biased; // prefer sends so outgoing isn't starved by recv
            out = out_rx.recv() => {
                match out {
                    Some(zmsg) => match gate.as_mut() {
                        Some(g) => {
                            g.push(zmsg);
                            send_ready(&mut sock, g, label).await;
                        }
                        None => {
                            if let Err(e) = sock.send(zmsg).await {
                                tracing::warn!("{label} send: {e}");
                            }
                        }
                    },
                    None => {
                        tracing::info!("{label} outgoing channel closed; owner exit");
                        return;
                    }
                }
            }
            recv = sock.recv() => {
                match recv {
                    Ok(zmsg) => {
                        let frames = zmq_to_frames(zmsg);
                        match Message::from_frames(frames, &key) {
                            Ok(reply) => {
                                let parent = reply
                                    .parent_header
                                    .get("msg_id")
                                    .and_then(|v| v.as_str())
                                    .map(|s| s.to_string());
                                // The reply the gate waits for lets the next
                                // message go.
                                if let (Some(g), Some(pid)) = (gate.as_mut(), parent.as_deref()) {
                                    if g.on_reply(pid) {
                                        send_ready(&mut sock, g, label).await;
                                    }
                                }
                                // If a caller is awaiting this msg_id (complete_request,
                                // inspect_request, etc.), deliver the content directly
                                // via the oneshot and skip the events-channel path.
                                if let (Some(map), Some(pid)) = (pending.as_ref(), parent.as_ref()) {
                                    if let Some((_, sender)) = map.remove(pid) {
                                        let _ = sender.send(reply.content);
                                        continue;
                                    }
                                }
                                let status = reply
                                    .content
                                    .get("status")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("unknown")
                                    .to_string();
                                let exec_count = reply
                                    .content
                                    .get("execution_count")
                                    .and_then(|v| v.as_u64())
                                    .unwrap_or(0);
                                // An execute_reply is one end of a run's answer, its
                                // idle status the other: the gate writes the next run
                                // when both are in (or one second after one of them
                                // when the other never comes).
                                if reply.header.msg_type == "execute_reply" {
                                    if let (Some(run_gate), Some(pid)) =
                                        (run_gate.as_ref().and_then(Weak::upgrade), parent.as_deref())
                                    {
                                        run_gate.on_reply(pid);
                                    }
                                }
                                if reply.header.msg_type == "kernel_info_reply" {
                                    let _ = tx.send(KernelEvent::KernelInfo {
                                        parent_msg_id: parent,
                                        info: reply.content,
                                    });
                                } else {
                                    let _ = tx.send(KernelEvent::ExecuteReply {
                                        parent_msg_id: parent,
                                        status,
                                        execution_count: exec_count,
                                    });
                                }
                            }
                            Err(e) => tracing::warn!("{label} reply parse: {e}"),
                        }
                    }
                    Err(e) => {
                        tracing::warn!("{label} recv error: {e}");
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
            _ = expiry => {
                if let Some(g) = gate.as_mut() {
                    if let Some(req) = g.give_up() {
                        tracing::warn!(
                            "{label}: no reply to {} {} within {:?}; the messages behind it go out",
                            req.msg_type, req.msg_id, gate_patience.unwrap_or_default()
                        );
                    }
                    send_ready(&mut sock, g, label).await;
                }
            }
        }
    }
}

/// Sends what the gate lets out: every message up to and including the next
/// request, which then owes its reply.
async fn send_ready(sock: &mut DealerSocket, gate: &mut shell_gate::RequestGate, label: &str) {
    while let Some((zmsg, owed)) = gate.pop_ready() {
        if let Err(e) = sock.send(zmsg).await {
            tracing::warn!("{label} send: {e}");
            // no reply will come for a request that was not sent
            if let Some(id) = owed {
                gate.send_failed(&id);
            }
        }
    }
}

/// How long the exit marker waits for the kernel's stdout and stderr to end,
/// and then for its iopub messages to have been forwarded.
const EXIT_PIPES_CAP: Duration = Duration::from_secs(2);
const EXIT_IOPUB_CAP: Duration = Duration::from_secs(2);
/// No iopub message for this long after the pipes ended: nothing more is on
/// its way from the transport.
const EXIT_IOPUB_QUIET: Duration = Duration::from_millis(100);

/// What the iopub loop has taken in and what it has put on the event
/// channel, and when it last took one in, so `sequence_exit` can tell when
/// everything a kernel published before it died has been forwarded.
struct IopubFlow {
    base: tokio::time::Instant,
    received: AtomicU64,
    forwarded: AtomicU64,
    /// nanoseconds after `base` of the latest receive
    last_recv: AtomicU64,
}

impl IopubFlow {
    fn new() -> Self {
        IopubFlow { base: tokio::time::Instant::now(), received: AtomicU64::new(0), forwarded: AtomicU64::new(0), last_recv: AtomicU64::new(0) }
    }

    /// A message came off the socket (called before it is handled).
    fn note_received(&self) {
        self.last_recv.store(self.base.elapsed().as_nanos() as u64, Ordering::Release);
        self.received.fetch_add(1, Ordering::Release);
    }

    /// A message taken in was handled: forwarded, or dropped for what it is.
    fn note_forwarded(&self) {
        self.forwarded.fetch_add(1, Ordering::Release);
    }

    /// Resolves once every message taken in has been handled and none was
    /// taken in for `quiet` (counted from now at the earliest).
    async fn settled(&self, quiet: Duration) {
        let from = self.base.elapsed();
        loop {
            let forwarded = self.forwarded.load(Ordering::Acquire);
            let received = self.received.load(Ordering::Acquire);
            let last = Duration::from_nanos(self.last_recv.load(Ordering::Acquire)).max(from);
            let idle = self.base.elapsed().saturating_sub(last);
            if received == forwarded && idle >= quiet {
                return;
            }
            let wait = if received == forwarded { quiet - idle } else { Duration::from_millis(5) };
            tokio::time::sleep(wait.max(Duration::from_millis(1))).await;
        }
    }
}

/// Puts `KernelEvent::Exited` on the event channel after the kernel's
/// process has exited and everything it wrote before is on the channel: both
/// its pipes read to their end (`drains`, at most EXIT_PIPES_CAP) and its
/// iopub messages all forwarded with none taken in for EXIT_IOPUB_QUIET (at
/// most EXIT_IOPUB_CAP). The channel is in order, so whoever reads the
/// marker has seen all of it. Our own kill (`stopped`) ends the waits at
/// once: nothing of a kernel we stopped is wanted.
async fn sequence_exit(
    mut exited: watch::Receiver<bool>,
    mut stopped: watch::Receiver<bool>,
    drains: Vec<JoinHandle<()>>,
    flow: Arc<IopubFlow>,
    tx: mpsc::UnboundedSender<KernelEvent>,
) {
    let dead = tokio::select! {
        r = exited.wait_for(|e| *e) => r.is_ok(),
        _ = stopped.wait_for(|s| *s) => true,
    };
    if !dead {
        return;
    }
    let settle = async {
        let ended = async {
            for d in drains {
                let _ = d.await;
            }
        };
        if tokio::time::timeout(EXIT_PIPES_CAP, ended).await.is_err() {
            tracing::warn!("kernel exit: its stdout or stderr did not end within {EXIT_PIPES_CAP:?}");
        }
        if tokio::time::timeout(EXIT_IOPUB_CAP, flow.settled(EXIT_IOPUB_QUIET)).await.is_err() {
            tracing::warn!("kernel exit: its iopub messages did not settle within {EXIT_IOPUB_CAP:?}");
        }
    };
    tokio::select! {
        () = settle => {}
        _ = stopped.wait_for(|s| *s) => {}
    }
    let _ = tx.send(KernelEvent::Exited);
}

/// Read lines from a kernel-process pipe (stdout or stderr) and emit each as
/// a synthetic Stream event attributed to the most recent execute_request.
/// Necessary because IPython's `!cmd` shell magic writes to the kernel's
/// real fd 1 (via subprocess inherit), not through sys.stdout's iopub
/// redirection, so this output never reaches the iopub_loop. With `tail`,
/// the end of what was read is kept there too (push_tail) until the start
/// is over (the tail is None from then on, and this lets go of it).
async fn drain_pipe<R>(
    pipe: R,
    stream_name: String,
    active: Arc<parking_lot::Mutex<Option<String>>>,
    tx: mpsc::UnboundedSender<KernelEvent>,
    mut tail: Option<StartTail>,
)
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
{
    use tokio::io::{AsyncBufReadExt, BufReader};
    let mut reader = BufReader::new(pipe);
    let mut buf = Vec::with_capacity(1024);
    tracing::info!("drain_pipe({}) started", stream_name);
    loop {
        buf.clear();
        match reader.read_until(b'\n', &mut buf).await {
            Ok(0) => {
                tracing::info!("drain_pipe({}) EOF", stream_name);
                break;
            }
            Ok(_) => {
                let text = String::from_utf8_lossy(&buf).to_string();
                let started = tail.as_ref().is_some_and(|t| match t.lock().as_mut() {
                    Some(kept) => {
                        push_tail(kept, &text);
                        false
                    }
                    None => true,
                });
                if started {
                    tail = None;
                }
                let parent = active.lock().clone();
                tracing::debug!("drain_pipe({}) got {} bytes, parent={:?}", stream_name, buf.len(), parent);
                if tx.send(KernelEvent::Stream {
                    msg_id: Uuid::new_v4().to_string(),
                    parent_msg_id: parent,
                    name: stream_name.clone(),
                    text,
                }).is_err() {
                    return;
                }
            }
            Err(e) => {
                tracing::warn!("drain_pipe({}) read error: {e}", stream_name);
                return;
            }
        }
    }
}

async fn iopub_loop(
    mut sock: SubSocket,
    key: Vec<u8>,
    tx: mpsc::UnboundedSender<KernelEvent>,
    flow: Arc<IopubFlow>,
    watch: Arc<ShellWatch>,
    gate: Arc<gate::ShellGate>,
) {
    loop {
        match sock.recv().await {
            Ok(zmsg) => {
                flow.note_received();
                // what the kernel publishes reaches the backend: the runs the
                // gate held until then go (gate.rs)
                gate.on_iopub();
                let sent = match Message::from_frames(zmq_to_frames(zmsg), &key) {
                    Ok(msg) => {
                        let parent = msg.parent_header.get("msg_id").and_then(|v| v.as_str());
                        tracing::debug!("iopub recv type={} parent={}", msg.header.msg_type, parent.unwrap_or(""));
                        // a sign of life of the kernel; what it says about our own nudge goes no further
                        let state = (msg.header.msg_type == "status")
                            .then(|| msg.content.get("execution_state").and_then(|v| v.as_str()))
                            .flatten();
                        if watch.alive(parent, state) {
                            true
                        } else {
                            // The idle status is one end of a run's answer: the next run
                            // may go to the kernel before this status is passed on.
                            if state == Some("idle") {
                                if let Some(parent) = parent.filter(|p| !p.is_empty()) {
                                    gate.on_idle(parent);
                                }
                            }
                            match iopub_to_event(&msg) {
                                Some(ev) => tx.send(ev).is_ok(),
                                None => {
                                    tracing::debug!("iopub: no event mapping for type {}", msg.header.msg_type);
                                    true
                                }
                            }
                        }
                    }
                    Err(e) => {
                        tracing::warn!("iopub parse: {e}");
                        true
                    }
                };
                flow.note_forwarded();
                if !sent {
                    tracing::info!("iopub event channel closed; iopub loop exit");
                    return;
                }
            }
            Err(e) => {
                tracing::warn!("iopub recv: {e}");
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
    }
}

fn iopub_to_event(msg: &Message) -> Option<KernelEvent> {
    let parent = msg
        .parent_header
        .get("msg_id")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let msg_id = msg.header.msg_id.clone();
    let c = &msg.content;
    match msg.header.msg_type.as_str() {
        "stream" => Some(KernelEvent::Stream {
            msg_id,
            parent_msg_id: parent,
            name: c.get("name").and_then(|v| v.as_str()).unwrap_or("stdout").to_string(),
            text: c.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        }),
        "display_data" => Some(KernelEvent::DisplayData {
            msg_id,
            parent_msg_id: parent,
            data: c.get("data").cloned().unwrap_or(json!({})),
            metadata: c.get("metadata").cloned().unwrap_or(json!({})),
            transient: c.get("transient").cloned().unwrap_or(json!({})),
        }),
        "update_display_data" => Some(KernelEvent::UpdateDisplayData {
            msg_id,
            parent_msg_id: parent,
            data: c.get("data").cloned().unwrap_or(json!({})),
            metadata: c.get("metadata").cloned().unwrap_or(json!({})),
            transient: c.get("transient").cloned().unwrap_or(json!({})),
        }),
        "execute_result" => Some(KernelEvent::ExecuteResult {
            msg_id,
            parent_msg_id: parent,
            execution_count: c.get("execution_count").and_then(|v| v.as_u64()).unwrap_or(0),
            data: c.get("data").cloned().unwrap_or(json!({})),
            metadata: c.get("metadata").cloned().unwrap_or(json!({})),
        }),
        "error" => Some(KernelEvent::Error {
            msg_id,
            parent_msg_id: parent,
            ename: c.get("ename").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            evalue: c.get("evalue").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            traceback: c
                .get("traceback")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|t| t.as_str().map(|s| s.to_string()))
                        .collect()
                })
                .unwrap_or_default(),
        }),
        "status" => Some(KernelEvent::Status {
            execution_state: c
                .get("execution_state")
                .and_then(|v| v.as_str())
                .unwrap_or("idle")
                .to_string(),
            parent_msg_id: parent,
        }),
        "execute_input" => Some(KernelEvent::ExecuteInput {
            parent_msg_id: parent,
            execution_count: c.get("execution_count").and_then(|v| v.as_u64()).unwrap_or(0),
            code: c.get("code").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        }),
        "clear_output" => Some(KernelEvent::ClearOutput {
            parent_msg_id: parent,
            wait: c.get("wait").and_then(|v| v.as_bool()).unwrap_or(false),
        }),
        "comm_open" => Some(KernelEvent::CommOpen {
            msg_id,
            parent_msg_id: parent,
            comm_id: c.get("comm_id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            target_name: c.get("target_name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            data: c.get("data").cloned().unwrap_or(json!({})),
            metadata: msg.metadata.clone(),
            buffers: msg.buffers.clone(),
        }),
        "comm_msg" => Some(KernelEvent::CommMsg {
            msg_id,
            parent_msg_id: parent,
            comm_id: c.get("comm_id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            data: c.get("data").cloned().unwrap_or(json!({})),
            buffers: msg.buffers.clone(),
        }),
        "comm_close" => Some(KernelEvent::CommClose {
            parent_msg_id: parent,
            comm_id: c.get("comm_id").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            data: c.get("data").cloned().unwrap_or(json!({})),
        }),
        _ => None,
    }
}

/// An outgoing comm message with our own msg_id, metadata and binary buffers.
/// `Message::to_frames` turns it into the signed wire format.
fn comm_message(
    session: &str,
    msg_type: &str,
    content: Value,
    metadata: Value,
    buffers: Vec<Bytes>,
    msg_id: String,
) -> Message {
    let mut msg = Message::new(msg_type, session, content);
    msg.header.msg_id = msg_id;
    msg.metadata = metadata;
    msg.buffers = buffers;
    msg
}

/// Synchronous sender for widget comm traffic. It owns a clone of the kernel's
/// shell channel sender and the signing key, so a caller sends without an
/// await and without holding the kernel.
#[derive(Clone)]
pub struct CommSender {
    shell_tx: mpsc::UnboundedSender<ZmqMessage>,
    key: Vec<u8>,
    session: String,
    /// the kernel's shell watch: what this sends is a request it watches
    watch: Option<Arc<ShellWatch>>,
}

impl CommSender {
    pub(crate) fn new(
        shell_tx: mpsc::UnboundedSender<ZmqMessage>,
        key: Vec<u8>,
        session: String,
    ) -> Self {
        Self { shell_tx, key, session, watch: None }
    }

    /// The same sender, its messages watched by the kernel's shell watch.
    fn watched(mut self, watch: Arc<ShellWatch>) -> Self {
        self.watch = Some(watch);
        self
    }

    /// Build, sign and push one comm message under `msg_id`. Binary buffers
    /// follow the content frame.
    pub fn send(
        &self,
        msg_type: &str,
        content: Value,
        metadata: Value,
        buffers: Vec<Bytes>,
        msg_id: String,
    ) -> Result<()> {
        let msg = comm_message(&self.session, msg_type, content, metadata, buffers, msg_id);
        let frames = msg.to_frames(&self.key)?;
        if let Some(w) = &self.watch {
            w.sent(&msg.header.msg_id);
        }
        self.shell_tx
            .send(frames_to_zmq(frames))
            .map_err(|_| anyhow!("shell channel closed"))
    }
}

fn frames_to_zmq(frames: Vec<Bytes>) -> ZmqMessage {
    let mut iter = frames.into_iter();
    let first = iter.next().unwrap_or_default();
    let mut zmsg = ZmqMessage::from(first);
    for f in iter {
        zmsg.push_back(f);
    }
    zmsg
}

fn zmq_to_frames(zmsg: ZmqMessage) -> Vec<Bytes> {
    zmsg.into_vec()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::{BTreeSet, HashMap};
    use std::io::ErrorKind;
    use std::net::{Ipv4Addr, SocketAddr};
    use std::time::Instant;

    const KEY: &[u8] = b"0123456789abcdef";

    /// The kernel's iopub frames for `msg`: a topic frame, then the signed
    /// wire format. Parsing them back covers framing, HMAC and buffer frames.
    fn on_iopub(msg: &Message) -> Message {
        let mut frames = vec![Bytes::from_static(b"comm")];
        frames.extend(msg.to_frames(KEY).unwrap());
        Message::from_frames(frames, KEY).unwrap()
    }

    /// A kernel message sent as the reply to execute_request "exec-1".
    fn from_execute(msg_type: &str, content: Value) -> Message {
        let mut msg = Message::new(msg_type, "kernel-session", content);
        msg.parent_header = json!({ "msg_id": "exec-1", "msg_type": "execute_request" });
        msg
    }

    #[test]
    fn comm_open_becomes_an_event_with_its_buffers() {
        let mut msg = from_execute(
            "comm_open",
            json!({
                "comm_id": "c1",
                "target_name": "jupyter.widget",
                "data": {
                    "state": { "_model_name": "ImageModel" },
                    "buffer_paths": [["value"]],
                },
            }),
        );
        msg.metadata = json!({ "version": "2.1.0" });
        msg.buffers = vec![Bytes::from_static(b"\x89PNG")];

        let parsed = on_iopub(&msg);
        match iopub_to_event(&parsed) {
            Some(KernelEvent::CommOpen {
                msg_id,
                parent_msg_id,
                comm_id,
                target_name,
                data,
                metadata,
                buffers,
            }) => {
                assert_eq!(msg_id, parsed.header.msg_id);
                assert_eq!(parent_msg_id.as_deref(), Some("exec-1"));
                assert_eq!(comm_id, "c1");
                assert_eq!(target_name, "jupyter.widget");
                assert_eq!(data["buffer_paths"], json!([["value"]]));
                assert_eq!(data["state"]["_model_name"], "ImageModel");
                assert_eq!(metadata["version"], "2.1.0");
                assert_eq!(buffers.len(), 1);
                assert_eq!(&buffers[0][..], b"\x89PNG");
            }
            other => panic!("expected CommOpen, got {other:?}"),
        }
    }

    #[test]
    fn comm_msg_becomes_an_event() {
        let msg = from_execute(
            "comm_msg",
            json!({
                "comm_id": "c1",
                "data": { "method": "update", "state": { "value": 3 } },
            }),
        );

        let parsed = on_iopub(&msg);
        match iopub_to_event(&parsed) {
            Some(KernelEvent::CommMsg {
                msg_id,
                parent_msg_id,
                comm_id,
                data,
                buffers,
            }) => {
                assert_eq!(msg_id, parsed.header.msg_id);
                assert_eq!(parent_msg_id.as_deref(), Some("exec-1"));
                assert_eq!(comm_id, "c1");
                assert_eq!(data, json!({ "method": "update", "state": { "value": 3 } }));
                assert!(buffers.is_empty());
            }
            other => panic!("expected CommMsg, got {other:?}"),
        }
    }

    #[test]
    fn comm_msg_with_a_buffer_becomes_an_event() {
        // A binary value travels as a buffer next to its buffer_paths entry.
        // The event must carry the path and the same bytes.
        let mut msg = from_execute(
            "comm_msg",
            json!({
                "comm_id": "c1",
                "data": { "method": "update", "state": {}, "buffer_paths": [["value"]] },
            }),
        );
        msg.buffers = vec![Bytes::from_static(b"\x89PNG-two")];

        let parsed = on_iopub(&msg);
        match iopub_to_event(&parsed) {
            Some(KernelEvent::CommMsg {
                comm_id,
                data,
                buffers,
                ..
            }) => {
                assert_eq!(comm_id, "c1");
                assert_eq!(data["buffer_paths"], json!([["value"]]));
                assert_eq!(buffers.len(), 1);
                assert_eq!(&buffers[0][..], b"\x89PNG-two");
            }
            other => panic!("expected CommMsg, got {other:?}"),
        }
    }

    #[test]
    fn comm_close_becomes_an_event() {
        let msg = from_execute(
            "comm_close",
            json!({ "comm_id": "c1", "data": { "reason": "x" } }),
        );

        let parsed = on_iopub(&msg);
        match iopub_to_event(&parsed) {
            Some(KernelEvent::CommClose {
                parent_msg_id,
                comm_id,
                data,
            }) => {
                assert_eq!(parent_msg_id.as_deref(), Some("exec-1"));
                assert_eq!(comm_id, "c1");
                assert_eq!(data, json!({ "reason": "x" }));
            }
            other => panic!("expected CommClose, got {other:?}"),
        }
    }

    #[test]
    fn comm_open_without_a_parent_has_no_parent_msg_id() {
        // A kernel can open a comm outside any execute request (for example
        // while it starts); the parent header is then the empty object.
        let msg = Message::new(
            "comm_open",
            "kernel-session",
            json!({ "comm_id": "c2", "target_name": "jupyter.widget", "data": {} }),
        );

        match iopub_to_event(&on_iopub(&msg)) {
            Some(KernelEvent::CommOpen { parent_msg_id, comm_id, .. }) => {
                assert_eq!(parent_msg_id, None);
                assert_eq!(comm_id, "c2");
            }
            other => panic!("expected CommOpen, got {other:?}"),
        }
    }

    #[test]
    fn is_comm_is_true_only_for_widget_comm_events() {
        let open = KernelEvent::CommOpen {
            msg_id: "m".into(),
            parent_msg_id: None,
            comm_id: "c".into(),
            target_name: "jupyter.widget".into(),
            data: json!({}),
            metadata: json!({}),
            buffers: Vec::new(),
        };
        let msg = KernelEvent::CommMsg {
            msg_id: "m".into(),
            parent_msg_id: None,
            comm_id: "c".into(),
            data: json!({}),
            buffers: Vec::new(),
        };
        let close = KernelEvent::CommClose {
            parent_msg_id: None,
            comm_id: "c".into(),
            data: json!({}),
        };
        let status = KernelEvent::Status {
            execution_state: "idle".into(),
            parent_msg_id: None,
        };
        assert!(open.is_comm());
        assert!(msg.is_comm());
        assert!(close.is_comm());
        assert!(!status.is_comm());
    }

    #[test]
    fn outgoing_comm_frames_carry_the_msg_id_metadata_and_buffers() {
        let msg = comm_message(
            "kernel-session",
            "comm_msg",
            json!({ "comm_id": "c1", "data": { "method": "custom", "content": { "event": "click" } } }),
            json!({ "version": "2.1.0" }),
            vec![Bytes::from_static(b"\x00\x01\x02")],
            "ui-1".to_string(),
        );
        let mut wire = vec![Bytes::from_static(b"routing-id")];
        wire.extend(msg.to_frames(KEY).unwrap());

        let got = Message::from_frames(wire.clone(), KEY).unwrap();
        assert_eq!(got.header.msg_type, "comm_msg");
        assert_eq!(got.header.msg_id, "ui-1");
        assert_eq!(got.metadata, json!({ "version": "2.1.0" }));
        assert_eq!(got.content["comm_id"], "c1");
        assert_eq!(got.content["data"]["method"], "custom");
        assert_eq!(got.buffers.len(), 1);
        assert_eq!(&got.buffers[0][..], b"\x00\x01\x02");

        // The signature covers the header, parent, metadata and content.
        assert!(Message::from_frames(wire, b"another-key-0000").is_err());
    }

    #[test]
    fn a_watched_comm_sender_notes_what_it_sends_and_a_plain_one_does_not() {
        let (tx, mut rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let w = Arc::new(ShellWatch::with_after(Duration::from_millis(1)));
        let plain = CommSender::new(tx.clone(), KEY.to_vec(), "s".to_string());
        plain.send("comm_msg", json!({"comm_id": "c"}), json!({}), vec![], "m0".to_string()).unwrap();
        assert_eq!(w.poll(), stall::Step::Nothing, "a sender with no watch notes nothing");
        let watched = CommSender::new(tx, KEY.to_vec(), "s".to_string()).watched(w.clone());
        watched.send("comm_msg", json!({"comm_id": "c"}), json!({}), vec![], "m1".to_string()).unwrap();
        assert_ne!(w.poll(), stall::Step::Nothing, "the request sent is watched");
        assert!(!w.alive(Some("m1"), Some("busy")), "its busy is the kernel's, not a nudge's");
        assert_eq!(w.poll(), stall::Step::Nothing, "read: nothing waits any more");
        assert!(rx.try_recv().is_ok() && rx.try_recv().is_ok(), "both went out");
    }

    #[test]
    fn comm_sender_pushes_signed_frames() {
        let (tx, mut rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let sender = CommSender::new(tx, KEY.to_vec(), "kernel-session".to_string());
        sender
            .send(
                "comm_msg",
                json!({
                    "comm_id": "c1",
                    "data": { "method": "update", "state": { "value": 3 } },
                }),
                json!({ "version": "2.1.0" }),
                vec![Bytes::from_static(b"BUF")],
                "ui-2".to_string(),
            )
            .unwrap();

        let frames = zmq_to_frames(rx.try_recv().expect("one message was pushed"));
        let got = Message::from_frames(frames.clone(), KEY).unwrap();
        assert_eq!(got.header.msg_type, "comm_msg");
        assert_eq!(got.header.msg_id, "ui-2");
        assert_eq!(got.metadata, json!({ "version": "2.1.0" }));
        assert_eq!(got.content["data"]["state"]["value"], 3);
        assert_eq!(got.buffers.len(), 1);
        assert_eq!(&got.buffers[0][..], b"BUF");
        assert!(Message::from_frames(frames, b"another-key-0000").is_err());

        // A closed shell channel is an error for the caller, never a panic.
        drop(rx);
        let err = sender
            .send(
                "comm_close",
                json!({ "comm_id": "c1", "data": {} }),
                json!({}),
                Vec::new(),
                "ui-3".into(),
            )
            .unwrap_err();
        assert_eq!(err.to_string(), "shell channel closed");
    }

    fn test_spec(argv: &[&str], metadata: Value) -> KernelSpec {
        KernelSpec {
            name: "k".into(),
            path: PathBuf::from("/x"),
            argv: argv.iter().map(|s| s.to_string()).collect(),
            display_name: "k".into(),
            language: "python".into(),
            interrupt_mode: None,
            env: HashMap::new(),
            metadata,
            broken: None,
        }
    }

    #[test]
    fn k1_port_mode_for_spec() {
        use PortMode::*;
        let cf = "{connection_file}";
        let py = ["/py", "-Xfrozen_modules=off", "-m", "ipykernel_launcher", "-f", cf];
        let julia = ["julia", "-i", "--color=yes", "/x/IJulia/src/kernel.jl", cf];
        let cases: Vec<(&str, Vec<&str>, Value, PortMode)> = vec![
            ("the python3 kernelspec", py.to_vec(), Value::Null, KernelBinds),
            ("python -m ipykernel", vec!["/py", "-m", "ipykernel", "-f", cf], Value::Null, KernelBinds),
            ("python -m ipykernel_launcher", vec!["/py", "-m", "ipykernel_launcher", "-f", cf], Value::Null, KernelBinds),
            ("the launcher script by path", vec!["/py", "/site/ipykernel_launcher.py", "-f", cf], Value::Null, KernelBinds),
            ("the launcher script by name", vec!["/py", "ipykernel_launcher.py", "-f", cf], Value::Null, KernelBinds),
            (
                "a shell wrapper that stays the parent (jnv-wrap)",
                vec!["/bin/sh", "-c", "\"$0\" -m ipykernel_launcher -f \"$1\"; exit $?", "/py", cf],
                Value::Null,
                KernelBinds,
            ),
            (
                "a shell wrapper that execs (jnv-slow)",
                vec!["/bin/sh", "-c", "sleep 1; exec \"$0\" -m ipykernel_launcher -f \"$1\"", "/py", cf],
                Value::Null,
                KernelBinds,
            ),
            ("IJulia", julia.to_vec(), Value::Null, Reserved),
            ("IRkernel", vec!["R", "--slave", "-e", "IRkernel::main()", "--args", cf], Value::Null, Reserved),
            ("xeus-python", vec!["xpython", "-f", cf], Value::Null, Reserved),
            ("ports reserved overrides ipykernel", py.to_vec(), json!({"jupynvim": {"ports": "reserved"}}), Reserved),
            ("ports kernel overrides IJulia", julia.to_vec(), json!({"jupynvim": {"ports": "kernel"}}), KernelBinds),
            (
                "ports reserved overrides ensure_ipykernel",
                vec!["/env/bin/python", "-m", "mykernel"],
                json!({"jupynvim": {"ports": "reserved", "ensure_ipykernel": true}}),
                Reserved,
            ),
            ("an unknown ports value is ignored", julia.to_vec(), json!({"jupynvim": {"ports": "auto"}}), Reserved),
            (
                "ensure_ipykernel",
                vec!["/env/bin/python", "-m", "mykernel"],
                json!({"jupynvim": {"ensure_ipykernel": true}}),
                KernelBinds,
            ),
            ("ensure_ipykernel false", julia.to_vec(), json!({"jupynvim": {"ensure_ipykernel": false}}), Reserved),
        ];
        let wrong: Vec<String> = cases
            .iter()
            .filter_map(|(what, argv, meta, want)| {
                let got = PortMode::for_spec(&test_spec(argv, meta.clone()));
                (got != *want).then(|| format!("{what}: {got:?}, want {want:?}"))
            })
            .collect();
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
    }

    fn plain_bind(port: u16) -> std::io::Result<socket2::Socket> {
        // socket2 sets no SO_REUSEADDR: a bind as plain as it gets
        let s = socket2::Socket::new(socket2::Domain::IPV4, socket2::Type::STREAM, None)?;
        let addr: SocketAddr = (Ipv4Addr::LOCALHOST, port).into();
        s.bind(&addr.into())?;
        Ok(s)
    }

    /// Runs `kernel::tests::<child>` in a process of its own with `var` set:
    /// a socket or pipe made in this process could otherwise be inherited
    /// by a process another test starts at the same moment (Rust's std on
    /// macOS sets close-on-exec only after it made the fd).
    fn run_alone(child: &str, var: &str) {
        let exe = std::env::current_exe().unwrap();
        let out = std::process::Command::new(&exe)
            .args([&format!("kernel::tests::{child}"), "--exact", "--ignored", "--nocapture", "--test-threads=1"])
            .env(var, "1")
            .output()
            .unwrap();
        let text = format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
        assert!(out.status.success(), "{text}");
        assert!(text.contains(&format!("{child}: every check ran")), "{text}");
    }

    #[test]
    fn k2_reserved_ports_refuse_a_plain_bind_and_take_a_reuseaddr_one() {
        run_alone("k2_child", "JVTEST_K2");
    }

    #[test]
    #[ignore = "run by k2 in a process of its own"]
    fn k2_child() {
        if std::env::var_os("JVTEST_K2").is_none() {
            return;
        }
        let ports = reserve_ports(5).unwrap();
        assert_eq!(ports.len(), 5);
        assert_eq!(ports.iter().collect::<BTreeSet<_>>().len(), 5, "ports not distinct: {ports:?}");
        let mut wrong = Vec::new();
        for &p in &ports {
            match plain_bind(p) {
                Err(e) if e.kind() == ErrorKind::AddrInUse => {}
                Err(e) => wrong.push(format!("port {p}: a plain bind failed with {e}, not AddrInUse")),
                Ok(_) => wrong.push(format!("port {p} took a plain bind")),
            }
            // what libzmq, std and tokio listeners do (SO_REUSEADDR)
            if let Err(e) = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, p)) {
                wrong.push(format!("port {p} refused a listener with SO_REUSEADDR: {e}"));
            }
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
        // The difference: a port picked and released at once takes a plain bind.
        let naive = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap().local_addr().unwrap().port();
        assert!(plain_bind(naive).is_ok(), "a port picked and released at once refused a plain bind");
        println!("k2_child: every check ran");
    }

    #[test]
    fn k8_held_ports_refuse_every_bind_until_released() {
        run_alone("k8_child", "JVTEST_K8");
    }

    #[test]
    #[ignore = "run by k8 in a process of its own"]
    fn k8_child() {
        if std::env::var_os("JVTEST_K8").is_none() {
            return;
        }
        let (ports, held) = pick_held(5).unwrap();
        assert_eq!(ports.len(), 5);
        assert_eq!(ports.iter().collect::<BTreeSet<_>>().len(), 5, "ports not distinct: {ports:?}");
        let mut wrong = Vec::new();
        for &p in &ports {
            if !matches!(plain_bind(p), Err(e) if e.kind() == ErrorKind::AddrInUse) {
                wrong.push(format!("held port {p} did not refuse a plain bind"));
            }
            if !matches!(std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, p)), Err(e) if e.kind() == ErrorKind::AddrInUse) {
                wrong.push(format!("held port {p} did not refuse a listener with SO_REUSEADDR"));
            }
        }
        drop(held);
        for &p in &ports {
            if let Err(e) = plain_bind(p) {
                wrong.push(format!("port {p} refused a plain bind once released: {e}"));
            }
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
        println!("k8_child: every check ran");
    }

    #[test]
    fn k3_the_stderr_tail_keeps_the_last_8192_bytes_on_a_char_boundary() {
        let mut t = String::new();
        push_tail(&mut t, "x\n");
        assert_eq!(t, "x\n", "a short tail is kept whole");
        let mut t = String::new();
        push_tail(&mut t, &"a".repeat(5000));
        push_tail(&mut t, &"b".repeat(5000));
        assert_eq!(t.len(), TAIL_MAX);
        assert!(t.ends_with(&"b".repeat(5000)) && t.starts_with('a'));
        // 3-byte chars: 12000 bytes, and 8192 is not a char boundary from the end
        let mut t = String::new();
        push_tail(&mut t, &"\u{20ac}".repeat(4000));
        assert_eq!(t.len(), 8190);
        assert!(t.chars().all(|c| c == '\u{20ac}'));
        // one chunk far over the limit
        let mut t = "old".to_string();
        push_tail(&mut t, &"z".repeat(100_000));
        assert_eq!(t, "z".repeat(TAIL_MAX));
        // the last lines of a tail, for the error message
        let text: String = (1..=30).map(|i| format!("line {i}\n")).collect();
        let last = last_lines(&text, 20);
        assert!(last.starts_with("line 11\n") && last.ends_with("line 30"), "{last:?}");
        assert_eq!(last_lines("one\ntwo\n", 20), "one\ntwo");
    }

    #[test]
    fn k4_address_in_use_is_told_apart() {
        let zmq = "Traceback (most recent call last):\n  File \"kernelapp.py\", line 1\n\
                   zmq.error.ZMQError: Address already in use (addr='tcp://127.0.0.1:5555')\n";
        assert!(matches!(classify(zmq, anyhow!("e")), LaunchError::AddrInUse(_)), "ZMQError Address already in use");
        assert!(matches!(classify("bind failed: EADDRINUSE\n", anyhow!("e")), LaunchError::AddrInUse(_)), "EADDRINUSE");
        for other in ["ModuleNotFoundError: No module named 'ipykernel'\n", "", "Permission denied\n"] {
            assert!(matches!(classify(other, anyhow!("e")), LaunchError::Other(_)), "{other:?}");
        }
    }

    // K15: every other process the backend starts (a language server, a
    // command the frontend runs, a Python probe) is made with command(), and
    // keeps no fd above 2 across its exec either: one another thread made at
    // that moment without close-on-exec yet would keep the guard's pipe open
    #[test]
    fn k15_other_processes_keep_no_inherited_fd() {
        run_alone("k15_child", "JVTEST_K15");
    }

    #[test]
    #[ignore = "run by k15 in a process of its own: no other test may start a process while its pipe is open"]
    fn k15_child() {
        if std::env::var_os("JVTEST_K15").is_none() {
            return;
        }
        let mut fds = [0 as libc::c_int; 2];
        // SAFETY: pipe writes two fds, without close-on-exec, into the array.
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        let (r, w) = (fds[0], fds[1]);
        // End of file on the read end once no process holds the write end:
        // within `limit` unless a child inherited it.
        let eof_within = |limit: Duration| -> bool {
            let mut pfd = libc::pollfd { fd: r, events: libc::POLLIN, revents: 0 };
            // SAFETY: one pollfd, valid for the call.
            unsafe { libc::poll(&mut pfd, 1, limit.as_millis() as libc::c_int) == 1 }
        };
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let (control_kept, free) = rt.block_on(async {
            // control: a process started with a plain Command keeps the fd
            let mut plain = Command::new("/bin/sleep").arg("5").stdin(Stdio::null()).spawn().unwrap();
            let mut other = command("/bin/sleep").arg("5").stdin(Stdio::null()).spawn().unwrap();
            // SAFETY: closes the write end this process holds, nothing else.
            unsafe { libc::close(w) };
            let control_kept = !eof_within(Duration::from_millis(300));
            let _ = plain.kill().await;
            // the control held the write end; now only the other one could
            let free = eof_within(Duration::from_millis(1000));
            let _ = other.kill().await;
            (control_kept, free)
        });
        // SAFETY: closes the read end this test made.
        unsafe { libc::close(r) };
        assert!(control_kept, "control: a process started plainly did not keep the fd, so this test proves nothing");
        assert!(free, "a process made with command() kept a write end it inherited");
        println!("k15_child: every check ran");
    }

    #[test]
    fn k5_a_kernel_leads_a_session_of_its_own_and_keeps_no_inherited_fd() {
        run_alone("k5_child", "JVTEST_K5");
    }

    #[test]
    #[ignore = "run by k5 in a process of its own: no other test may start a process while its pipe is open"]
    fn k5_child() {
        if std::env::var_os("JVTEST_K5").is_none() {
            return;
        }
        // A pipe whose ends lack close-on-exec, as Rust's std on macOS makes
        // one (pipe, then fcntl) on another thread while a kernel starts.
        let mut fds = [0 as libc::c_int; 2];
        // SAFETY: pipe writes two fds into the array it is given.
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        let (r, w) = (fds[0], fds[1]);
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let wrong = rt.block_on(async {
            use tokio::io::AsyncBufReadExt;
            let mut spec = test_spec(&[], Value::Null);
            // the backend's own value comes after the kernelspec's
            spec.env.insert("JPY_PARENT_PID".into(), "1".into());
            let argv: Vec<String> =
                ["/bin/sh", "-c", "echo \"$JPY_PARENT_PID\"; exec sleep 5"].map(String::from).to_vec();
            let mut child = kernel_command(&spec, &argv, None).spawn().unwrap();
            let pid = child.id().unwrap() as libc::pid_t;
            // SAFETY: closes the write end this process holds, nothing else.
            unsafe { libc::close(w) };
            // End of file as soon as no process holds the write end: at once,
            // unless the kernel inherited it.
            let mut pfd = libc::pollfd { fd: r, events: libc::POLLIN, revents: 0 };
            let t = Instant::now();
            // SAFETY: one pollfd, valid for the call.
            let ready = unsafe { libc::poll(&mut pfd, 1, 2000) };
            let took = t.elapsed();
            let mut line = String::new();
            let mut out = tokio::io::BufReader::new(child.stdout.take().unwrap());
            let _ = tokio::time::timeout(Duration::from_secs(2), out.read_line(&mut line)).await;
            // SAFETY: getsid and getpgid only read; killpg signals the child's group, or fails.
            let (sid, pgid) = unsafe { (libc::getsid(pid), libc::getpgid(pid)) };
            unsafe { libc::killpg(pid, libc::SIGKILL) };
            unsafe { libc::kill(pid, libc::SIGKILL) };
            let _ = child.wait().await;
            let mut wrong = Vec::new();
            if ready != 1 || took >= Duration::from_secs(1) {
                wrong.push(format!("the kernel process kept the write end of a pipe it inherited (no end of file within {took:?})"));
            }
            if sid != pid || pgid != pid {
                wrong.push(format!("the kernel process (pid {pid}) is in session {sid} and group {pgid}, not its own"));
            }
            if line.trim() != std::process::id().to_string() {
                wrong.push(format!("JPY_PARENT_PID is {:?}, want this process ({})", line.trim(), std::process::id()));
            }
            wrong
        });
        // SAFETY: closes the read end this test made.
        unsafe { libc::close(r) };
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
        println!("k5_child: every check ran");
    }

    #[test]
    fn k6_connection_info_ports() {
        let c = ConnectionInfo::new("py", [1, 2, 3, 4, 5]);
        assert_eq!(c.ports(), [1, 2, 3, 4, 5]);
        assert_eq!((c.shell_port, c.iopub_port, c.stdin_port, c.control_port, c.hb_port), (1, 2, 3, 4, 5));
        assert_eq!((c.ip.as_str(), c.transport.as_str(), c.signature_scheme.as_str()), ("127.0.0.1", "tcp", "hmac-sha256"));
        assert_eq!(c.key.len(), 36);
        assert_ne!(c.key, ConnectionInfo::new("py", [0; 5]).key, "every connection gets a key of its own");
        let d = c.with_ports([6, 7, 8, 9, 10]);
        assert_eq!(d.ports(), [6, 7, 8, 9, 10]);
        assert_eq!((d.key, d.kernel_name), (c.key.clone(), c.kernel_name.clone()));
        assert_eq!(c.endpoint(4), "tcp://127.0.0.1:4");
    }

    /// A process that is gone (reaped by whoever its parent is).
    fn gone(pid: libc::pid_t) -> bool {
        // SAFETY: kill with signal 0 only checks that the process exists.
        unsafe { libc::kill(pid, 0) == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn k7_when_the_kernel_exits_its_group_is_stopped_and_its_dir_removed() {
        use tokio::io::AsyncBufReadExt;
        let root = std::env::temp_dir().join(format!("jvtest-kernel-{}-k7", std::process::id()));
        crate::kernel::connfile::remove_tree(&root);
        crate::kernel::connfile::mkdir_private(&root).unwrap();
        let backend = crate::kernel::connfile::BackendDir::create(&root, "k7").unwrap();
        let kdir = backend.new_kernel_dir().unwrap();
        // The kernel's own process exits at once and leaves a sleep in its group.
        let argv: Vec<String> = ["/bin/sh", "-c", "sleep 30 & echo $!; exit 0"].map(String::from).to_vec();
        let mut child = kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap();
        let pgid = child.id().unwrap() as i32;
        let mut line = String::new();
        tokio::io::BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).await.unwrap();
        let sleep: libc::pid_t = line.trim().parse().unwrap();
        let (tx_exit, mut exited) = watch::channel(false);
        let killed = Arc::new(AtomicBool::new(false));
        let watcher = tokio::spawn(watch_exit(Leader::new(child), pgid, kdir.clone(), killed.clone(), tx_exit));
        let reported = tokio::time::timeout(Duration::from_secs(5), exited.wait_for(|e| *e)).await.is_ok();
        let dir_gone = !kdir.path().exists();
        let t = Instant::now();
        while !gone(sleep) && t.elapsed() < Duration::from_secs(3) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let sleep_gone = gone(sleep);
        if !sleep_gone {
            // SAFETY: the sleep this test started, by pid.
            unsafe { libc::kill(sleep, libc::SIGKILL) };
        }
        let _ = watcher.await;
        backend.remove();
        crate::kernel::connfile::remove_tree(&root);
        assert!(reported, "the kernel's exit was not reported");
        assert!(dir_gone, "the kernel dir was still there when the exit was reported");
        assert!(killed.load(Ordering::Acquire), "the group was not marked as stopped");
        assert!(sleep_gone, "the sleep the kernel left in its group still ran 3 s after the kernel exited");
    }

    thread_local! {
        /// The probe rounds wait_open made on this thread.
        pub(super) static PROBE_ROUNDS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
        /// The longest pause the write-back loop asked for on this thread
        /// (recorded by pause, for the write-back's WRITE_PORTS).
        pub(super) static WRITE_BACK_PAUSE_MAX: std::cell::Cell<Duration> =
            const { std::cell::Cell::new(Duration::ZERO) };
        /// When, since the spawn, the write-back loop on this thread read the
        /// connection file, each time.
        pub(super) static WRITE_BACK_READS: std::cell::RefCell<Vec<Duration>> =
            const { std::cell::RefCell::new(Vec::new()) };
        /// When, since the spawn, each probe round of wait_open on this
        /// thread began.
        pub(super) static PROBE_TIMES: std::cell::RefCell<Vec<Duration>> =
            const { std::cell::RefCell::new(Vec::new()) };
        /// The pause wait_open on this thread asked for after each probe
        /// round, with the time since the spawn it was asked at.
        pub(super) static PROBE_PAUSES: std::cell::RefCell<Vec<(Duration, Duration)>> =
            const { std::cell::RefCell::new(Vec::new()) };
        /// When bring_up on this thread had the sockets connected (set right
        /// after connect_all returned Ok).
        pub(super) static CONNECTED_AT: std::cell::Cell<Option<Instant>> =
            const { std::cell::Cell::new(None) };
    }

    // K14 (B3): the connection file a kernel writes its ports back to is read
    // every 5 ms also after the first second (only the reserved-port probe
    // backs off, after 10 s, K10): the loop never asks for a longer pause,
    // and it reads the file far more often after 1.1 s than a 50 ms step could
    #[tokio::test]
    async fn k14_the_write_back_is_read_every_5_ms_all_along() {
        let (root, backend, kdir) = kernel_dir("k14");
        let argv: Vec<String> = ["/bin/sh", "-c", "exec sleep 2.1"].map(String::from).to_vec();
        let mut child = Leader::new(kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap());
        let t_spawn = Instant::now();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        let conn = ConnectionInfo::new("k", [0; 5]);
        WRITE_BACK_PAUSE_MAX.with(|m| m.set(Duration::ZERO));
        WRITE_BACK_READS.with(|r| r.borrow_mut().clear());
        let r = bring_up(&mut child, "k", &kdir, conn, PortMode::KernelBinds, t_spawn, deadline, "s").await;
        let took = t_spawn.elapsed();
        let asked = WRITE_BACK_PAUSE_MAX.with(|m| m.get());
        let reads = WRITE_BACK_READS.with(|r| r.borrow().clone());
        let tail: StartTail = Arc::new(parking_lot::Mutex::new(None));
        let pgid = child.child.id().unwrap() as i32;
        let _ = abort(child, pgid, &kdir, None, &tail, "k", Stop::Exited).await;
        backend.remove();
        crate::kernel::connfile::remove_tree(&root);
        let late: Vec<Duration> = reads.iter().copied().filter(|t| *t >= Duration::from_millis(1100)).collect();
        let gap = late.windows(2).map(|w| w[1] - w[0]).max().unwrap_or_default();
        println!(
            "k14: took {took:?}, {} reads, {} after 1.1 s (their longest gap {gap:?}), longest pause asked {asked:?}",
            reads.len(),
            late.len()
        );
        assert!(matches!(r, Err(Stop::Exited)), "the read loop did not end with the kernel's exit");
        assert!(took >= Duration::from_secs(2), "the kernel exited after {took:?}, before the test's 2.1 s");
        assert_eq!(asked, POLL, "the write-back loop paused {asked:?} between two reads");
        // 5 ms apart gives about 200 reads in the second after 1.1 s, a
        // 50 ms step at most 21
        assert!(
            late.len() >= 30,
            "only {} reads of the write-back after 1.1 s, {took:?} after the spawn (longest gap {gap:?})",
            late.len()
        );
    }

    /// What a kernel's process (pid = its group's id) was when its group was
    /// sent SIGKILL by watch_exit or abort.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub(super) enum LeaderState {
        Running,
        /// exited, not reaped yet: its pid, the group's id, is still taken
        Unreaped,
        /// reaped: the id can be given to another process
        Reaped,
    }

    static KILLS: parking_lot::Mutex<Vec<(i32, LeaderState)>> = parking_lot::Mutex::new(Vec::new());

    /// The state of the child process `pid`, read without reaping it.
    pub(super) fn leader_state(pid: i32) -> LeaderState {
        // SAFETY: info is a valid siginfo_t for the call to fill in; waitid
        // with WNOWAIT only reads the child's state.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let rc = unsafe {
            libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOHANG | libc::WNOWAIT)
        };
        if rc != 0 {
            return LeaderState::Reaped;
        }
        #[cfg(target_os = "linux")]
        // SAFETY: waitid filled in a child's state change, which has si_pid.
        let got = unsafe { info.si_pid() };
        #[cfg(not(target_os = "linux"))]
        let got = info.si_pid;
        // no state change: si_pid stays 0
        if got == pid {
            LeaderState::Unreaped
        } else {
            LeaderState::Running
        }
    }

    pub(super) fn note_kill(pgid: i32) {
        KILLS.lock().push((pgid, leader_state(pgid)));
    }

    fn kill_noted(pgid: i32) -> Option<LeaderState> {
        KILLS.lock().iter().find(|(g, _)| *g == pgid).map(|(_, s)| *s)
    }

    /// A backend dir in a root of its own and a kernel dir in it.
    fn kernel_dir(label: &str) -> (PathBuf, crate::kernel::connfile::BackendDir, Arc<KernelDir>) {
        let root = std::env::temp_dir().join(format!("jvtest-kernel-{}-{label}", std::process::id()));
        crate::kernel::connfile::remove_tree(&root);
        crate::kernel::connfile::mkdir_private(&root).unwrap();
        let backend = crate::kernel::connfile::BackendDir::create(&root, label).unwrap();
        let kdir = backend.new_kernel_dir().unwrap();
        (root, backend, kdir)
    }

    // K12 (D17): when a running kernel's process exits, its group is sent
    // SIGKILL before the process is reaped, so the group's id cannot have
    // been given to another process yet; then it is reaped
    #[tokio::test(flavor = "multi_thread")]
    async fn k12_the_group_is_stopped_before_its_leader_is_reaped() {
        let (root, backend, kdir) = kernel_dir("k12");
        let argv: Vec<String> = ["/bin/sh", "-c", "exit 0"].map(String::from).to_vec();
        let child = kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap();
        let pgid = child.id().unwrap() as i32;
        let (tx_exit, mut exited) = watch::channel(false);
        let killed = Arc::new(AtomicBool::new(false));
        let watcher = tokio::spawn(watch_exit(Leader::new(child), pgid, kdir.clone(), killed.clone(), tx_exit));
        let reported = tokio::time::timeout(Duration::from_secs(5), exited.wait_for(|e| *e)).await.is_ok();
        let _ = watcher.await;
        let after = leader_state(pgid);
        backend.remove();
        crate::kernel::connfile::remove_tree(&root);
        assert!(reported, "the kernel's exit was not reported");
        assert_eq!(kill_noted(pgid), Some(LeaderState::Unreaped), "the group was signalled after its leader was reaped");
        assert!(killed.load(Ordering::Acquire));
        assert_eq!(after, LeaderState::Reaped, "the kernel's process was never reaped");
    }

    // K13 (D17): a kernel that exits during its start is seen to exit without
    // being reaped; the start's abort stops its group first, then reaps it
    // and names its exit status
    #[tokio::test(flavor = "multi_thread")]
    async fn k13_a_start_that_ends_with_the_exit_stops_the_group_before_reaping() {
        let (root, backend, kdir) = kernel_dir("k13");
        let argv: Vec<String> = ["/bin/sh", "-c", "echo gone >&2; exit 3"].map(String::from).to_vec();
        let mut child = Leader::new(kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap());
        let pgid = child.child.id().unwrap() as i32;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        let t0 = Instant::now();
        let r = pause(&mut child, deadline, Duration::from_secs(20), "k", WRITE_PORTS).await;
        let took = t0.elapsed();
        let seen = leader_state(pgid);
        let tail: StartTail = Arc::new(parking_lot::Mutex::new(Some("gone\n".to_string())));
        let err = match abort(child, pgid, &kdir, None, &tail, "k", Stop::Exited).await {
            LaunchError::AddrInUse(e) | LaunchError::Other(e) => format!("{e:#}"),
        };
        let after = leader_state(pgid);
        backend.remove();
        crate::kernel::connfile::remove_tree(&root);
        assert!(matches!(r, Err(Stop::Exited)), "the wait did not end with the kernel's exit");
        assert!(took < Duration::from_secs(10), "the exit was seen after {took:?}");
        assert_eq!(seen, LeaderState::Unreaped, "the start reaped the kernel's process when it saw it exit");
        assert_eq!(kill_noted(pgid), Some(LeaderState::Unreaped), "abort signalled the group after reaping its leader");
        assert_eq!(after, LeaderState::Reaped, "abort did not reap the kernel's process");
        assert!(err.contains("exited during start (exit status: 3)") && err.contains("gone"), "{err}");
    }

    // K16: the timeout of a kernel taken for ipykernel that never writes its
    // ports back names the setting that gives it reserved ports; no other
    // timeout of a start does
    #[tokio::test]
    async fn k16_a_kernel_that_never_writes_its_ports_is_told_the_fix() {
        let hint = "\"jupynvim\": {\"ports\": \"reserved\"}";
        let text = |s: Stop| match s {
            Stop::Failed(e) => format!("{e:#}"),
            Stop::Exited => panic!("a timeout that reads as the kernel's exit"),
        };
        let w = text(late("k", WRITE_PORTS));
        assert!(w.contains("did not write its ports within 300 s"), "{w}");
        assert!(w.contains(hint), "the timeout of the write-back does not name the fix: {w}");
        let o = text(late("k", "open its ports"));
        assert!(!o.contains(hint) && !o.contains("metadata"), "the timeout of reserved ports names the fix: {o}");

        // the wait for the write-back itself ends with it once its deadline
        // passed (a pause far longer than the deadline, so that the deadline
        // ends it whatever the load)
        let argv: Vec<String> = ["/bin/sh", "-c", "exec sleep 30"].map(String::from).to_vec();
        let mut child = Leader::new(kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap());
        let pgid = child.child.id().unwrap() as i32;
        let r = pause(&mut child, tokio::time::Instant::now(), Duration::from_secs(20), "k", WRITE_PORTS).await;
        kill_group_once(pgid, &AtomicBool::new(false));
        let st = tokio::time::timeout(Duration::from_secs(10), child.child.wait()).await;
        let got = match r {
            Err(Stop::Failed(e)) => format!("{e:#}"),
            Err(Stop::Exited) => "the kernel's exit".to_string(),
            Ok(()) => "the end of the pause".to_string(),
        };
        assert!(got.contains(hint), "the wait for the write-back ended with {got}");
        assert!(matches!(st, Ok(Ok(_))), "the sleep was not reaped: {st:?}");
    }

    // K9: a starting kernel's reserved ports are probed every 5 ms in its
    // first 10 s and every 50 ms after that
    #[test]
    fn k9_poll_step() {
        assert_eq!(
            (POLL, POLL_FAST_FOR, POLL_SLOW),
            (Duration::from_millis(5), Duration::from_secs(10), Duration::from_millis(50))
        );
        assert_eq!(poll_step(Duration::ZERO), POLL);
        assert_eq!(poll_step(Duration::from_secs(1)), POLL);
        assert_eq!(poll_step(Duration::from_millis(9_999)), POLL);
        assert_eq!(poll_step(Duration::from_secs(10)), POLL_SLOW);
        assert_eq!(poll_step(START_TIMEOUT), POLL_SLOW);
    }

    // K10: the ports of a kernel given reserved ports are probed every 5 ms
    // for the first 10 s of its start (Julia and R take several seconds to
    // open theirs, and are seen within a few ms of it), and far less often
    // after that (a start can take minutes). The pauses the loop asks for
    // are checked as they are (no host changes them); the rounds it made
    // in the first 10 s are judged by the rule of hostclock.rs: 1000 rounds
    // in all pass whatever the host did; fewer are judged by the 100 ms
    // stretches the host left alone (the median of them holds at least 10
    // rounds, 5 ms apart gives about 18; the 50 ms step gave 2), and a host
    // that left too few of them leaves the run undecided.
    #[tokio::test]
    async fn k10_wait_open_probes_every_5_ms_for_10_s_then_far_less_often() {
        // three ports nothing listens on
        let closed: Vec<u16> = (0..3)
            .map(|_| std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap().local_addr().unwrap().port())
            .collect();
        let conn = ConnectionInfo::new("k", [closed[0], closed[1], 0, closed[2], 0]);
        let argv: Vec<String> = ["/bin/sh", "-c", "exec sleep 11"].map(String::from).to_vec();
        let clock = hostclock::HostClock::start();
        let mut child = Leader::new(kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap());
        let t_spawn = Instant::now();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
        PROBE_ROUNDS.with(|n| n.set(0));
        PROBE_TIMES.with(|t| t.borrow_mut().clear());
        PROBE_PAUSES.with(|p| p.borrow_mut().clear());
        let r = wait_open(&mut child, deadline, t_spawn, &conn, "k").await;
        let took = t_spawn.elapsed();
        let times = PROBE_TIMES.with(|t| t.borrow().clone());
        let pauses = PROBE_PAUSES.with(|p| p.borrow().clone());
        let ten = Duration::from_secs(10);
        let before = times.iter().filter(|t| **t < ten).count();
        let late: Vec<Duration> = times.iter().copied().filter(|t| *t >= ten).collect();
        let gap = late.windows(2).map(|w| w[1] - w[0]).min();
        println!("k10: {} probe rounds in {took:?}, {before} before 10 s, {} after (their shortest gap {gap:?})", times.len(), late.len());
        assert!(matches!(r, Err(Stop::Exited)), "wait_open did not end with the kernel's exit");
        assert!(took >= Duration::from_secs(11), "the kernel exited after {took:?}, before the test's 11 s");
        assert_eq!(times.len(), PROBE_ROUNDS.with(|n| n.get()));
        // what the loop asked for, which no host changes (so this part
        // always decides): 5 ms after every round of the first 10 s, 50 ms
        // after every round of the time after it
        assert!(!pauses.is_empty(), "wait_open asked for no pause");
        for (since, asked) in &pauses {
            let want = if *since < ten { Duration::from_millis(5) } else { Duration::from_millis(50) };
            assert_eq!(*asked, want, "the pause asked for at {since:?} after the spawn");
        }
        // the first 10 s in 100 ms stretches: the rounds each held, and
        // whether the host left it alone
        let width = Duration::from_millis(100);
        let stretches: Vec<(usize, bool)> = (0..100u32)
            .map(|i| {
                let (a, b) = (width * i, width * (i + 1));
                let n = times.iter().filter(|t| **t >= a && **t < b).count();
                (n, clock.clean_between(t_spawn + a, t_spawn + b))
            })
            .collect();
        let clean: Vec<usize> = stretches.iter().filter(|(_, c)| *c).map(|(n, _)| *n).collect();
        // 5 ms apart gives about 1900 rounds in the 10 s (the 50 ms step of
        // before gave 200 in the first second and 18 in the 9 s after it)
        hostclock::conclude(
            "k10",
            hostclock::counts_verdict(&stretches, before, 1000, 10),
            &format!("{before} probe rounds in the first 10 s, {} of 100 stretches clean, their rounds {clean:?}", clean.len()),
        );
        // about 20 in the last second, 50 ms apart (a stall of the host
        // that second can cut them short); the pause before the first of
        // them was asked for at less than 10 s, so the gaps that count are
        // the ones between rounds after 10 s, which no host can shorten
        if clock.clean_between(t_spawn + ten, t_spawn + took) {
            assert!(late.len() >= 5, "only {} probe rounds after 10 s in {took:?}", late.len());
        }
        let gap = gap.expect("two probe rounds after 10 s");
        assert!(gap >= Duration::from_millis(45), "two probe rounds after 10 s were only {gap:?} apart");
    }

    /// Fresh ports nothing holds (five distinct ones).
    fn free_ports() -> [u16; 5] {
        let held: Vec<std::net::TcpListener> =
            (0..5).map(|_| std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap()).collect();
        let ports: Vec<u16> = held.iter().map(|l| l.local_addr().unwrap().port()).collect();
        five(ports).unwrap()
    }

    /// Answers every signed kernel_info_request on `shell` the way a kernel
    /// does: a kernel_info_reply to the sender, with the request's header as
    /// its parent.
    async fn answer_kernel_info(mut shell: zeromq::RouterSocket, key: Vec<u8>) {
        loop {
            let Ok(z) = shell.recv().await else { return };
            let Ok(req) = Message::from_frames(zmq_to_frames(z), &key) else { continue };
            if req.header.msg_type != "kernel_info_request" {
                continue;
            }
            let mut reply = Message::new("kernel_info_reply", req.header.session.clone(), json!({ "status": "ok" }));
            reply.identities = req.identities.clone();
            reply.parent_header = serde_json::to_value(&req.header).unwrap();
            let _ = shell.send(frames_to_zmq(reply.to_frames(&key).unwrap())).await;
        }
    }

    /// A fake kernel that opens the ports of `conn` after `delay` (shell and
    /// control: ROUTER, iopub: PUB), then answers kernel_info_requests on
    /// shell. `bound` is the instant all three were bound.
    fn fake_kernel_on(
        conn: ConnectionInfo,
        delay: Duration,
        bound: Arc<parking_lot::Mutex<Option<Instant>>>,
    ) -> JoinHandle<()> {
        use zeromq::{PubSocket, RouterSocket};
        tokio::spawn(async move {
            tokio::time::sleep(delay).await;
            let (mut shell, mut control, mut iopub) = (RouterSocket::new(), RouterSocket::new(), PubSocket::new());
            shell.bind(&conn.endpoint(conn.shell_port)).await.unwrap();
            control.bind(&conn.endpoint(conn.control_port)).await.unwrap();
            iopub.bind(&conn.endpoint(conn.iopub_port)).await.unwrap();
            *bound.lock() = Some(Instant::now());
            answer_kernel_info(shell, conn.key.as_bytes().to_vec()).await;
            drop((control, iopub));
        })
    }

    // K17 (FO-04): the sockets of a kernel given reserved ports connect
    // within 10 ms of its ports opening, whether they open after 50 ms,
    // 400 ms or 1.5 s (the probe is every 5 ms all along, K10). Up to three
    // tries each; the first within 10 ms passes, and a try is judged by the
    // rule of hostclock.rs (a clean try beyond 10 ms fails, only busy ones
    // leave it undecided).
    #[tokio::test]
    async fn k17_reserved_sockets_connect_within_10_ms_of_the_ports_opening() {
        for delay_ms in [50u64, 400, 1500] {
            let label = format!("k17-{delay_ms}");
            hostclock::timed(&label, Duration::from_millis(10), async || {
                let (root, backend, kdir) = kernel_dir(&label);
                let argv: Vec<String> = ["/bin/sh", "-c", "exec sleep 30"].map(String::from).to_vec();
                let mut child = Leader::new(kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap());
                let pgid = child.child.id().unwrap() as i32;
                let conn = ConnectionInfo::new("k", free_ports());
                let bound = Arc::new(parking_lot::Mutex::new(None));
                let fake = fake_kernel_on(conn.clone(), Duration::from_millis(delay_ms), bound.clone());
                let t_spawn = Instant::now();
                let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
                CONNECTED_AT.with(|c| c.set(None));
                let up = bring_up(&mut child, "k", &kdir, conn, PortMode::Reserved, t_spawn, deadline, "s").await;
                let connected = CONNECTED_AT.with(|c| c.get());
                let opened = *bound.lock();
                fake.abort();
                let failure = match &up {
                    Ok(_) => None,
                    Err(Stop::Failed(e)) => Some(format!("{e:#}")),
                    Err(Stop::Exited) => Some("the kernel's exit".to_string()),
                };
                drop(up);
                let tail: StartTail = Arc::new(parking_lot::Mutex::new(None));
                let _ = abort(child, pgid, &kdir, None, &tail, "k", Stop::Exited).await;
                backend.remove();
                crate::kernel::connfile::remove_tree(&root);
                assert!(failure.is_none(), "the start failed: {failure:?}");
                let opened = opened.expect("the fake kernel never opened its ports");
                let connected = connected.unwrap();
                (connected.duration_since(opened), opened, connected)
            })
            .await;
        }
    }

    // K18 (FO-04): the sockets of a kernel that binds its own ports connect
    // within 10 ms of it writing them back to its connection file (tries and
    // verdict as in K17)
    #[tokio::test]
    async fn k18_written_back_ports_connect_within_10_ms() {
        use zeromq::{PubSocket, RouterSocket};
        for delay_ms in [50u64, 400] {
            let label = format!("k18-{delay_ms}");
            hostclock::timed(&label, Duration::from_millis(10), async || {
                let (root, backend, kdir) = kernel_dir(&label);
                let argv: Vec<String> = ["/bin/sh", "-c", "exec sleep 30"].map(String::from).to_vec();
                let mut child = Leader::new(kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap());
                let pgid = child.child.id().unwrap() as i32;
                // the file as the backend wrote it: every port 0
                let conn = ConnectionInfo::new("k", [0; 5]);
                kdir.write_connection(&conn).unwrap();
                let written = Arc::new(parking_lot::Mutex::new(None));
                let fake = {
                    let (conn, kdir, written) = (conn.clone(), kdir.clone(), written.clone());
                    tokio::spawn(async move {
                        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                        let (mut shell, mut control, mut iopub) = (RouterSocket::new(), RouterSocket::new(), PubSocket::new());
                        let port = |e: zeromq::Endpoint| match e {
                            zeromq::Endpoint::Tcp(_, p) => p,
                            other => panic!("not a tcp endpoint: {other:?}"),
                        };
                        let sp = port(shell.bind("tcp://127.0.0.1:0").await.unwrap());
                        let cp = port(control.bind("tcp://127.0.0.1:0").await.unwrap());
                        let ip = port(iopub.bind("tcp://127.0.0.1:0").await.unwrap());
                        // it never gets the ports of stdin and hb (nothing here uses them)
                        let real = conn.with_ports([sp, ip, 1, cp, 2]);
                        std::fs::write(kdir.conn_path(), serde_json::to_vec(&real).unwrap()).unwrap();
                        *written.lock() = Some(Instant::now());
                        std::future::pending::<()>().await;
                        drop((shell, control, iopub));
                    })
                };
                let t_spawn = Instant::now();
                let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
                CONNECTED_AT.with(|c| c.set(None));
                let up = bring_up(&mut child, "k", &kdir, conn, PortMode::KernelBinds, t_spawn, deadline, "s").await;
                let connected = CONNECTED_AT.with(|c| c.get());
                let wrote = *written.lock();
                fake.abort();
                let failure = match &up {
                    Ok(_) => None,
                    Err(Stop::Failed(e)) => Some(format!("{e:#}")),
                    Err(Stop::Exited) => Some("the kernel's exit".to_string()),
                };
                drop(up);
                let tail: StartTail = Arc::new(parking_lot::Mutex::new(None));
                let _ = abort(child, pgid, &kdir, None, &tail, "k", Stop::Exited).await;
                backend.remove();
                crate::kernel::connfile::remove_tree(&root);
                assert!(failure.is_none(), "the start failed: {failure:?}");
                let wrote = wrote.expect("the fake kernel never wrote its ports");
                let connected = connected.unwrap();
                (connected.duration_since(wrote), wrote, connected)
            })
            .await;
        }
    }

    // K19: the ready probe ends with the kernel's reply (the time since the
    // spawn), with the kernel's exit at once, and when the shell channel is
    // closed; a probe that ends without a reply leaves nothing in `pending`
    #[tokio::test]
    async fn k19_the_ready_probe_resolves_when_the_kernel_answers() {
        let key = b"k19-key-0123456789".to_vec();
        let pending: Arc<DashMap<String, oneshot::Sender<Value>>> = Arc::new(DashMap::new());
        let (shell_tx, mut shell_rx) = mpsc::unbounded_channel::<ZmqMessage>();
        // the socket owner of a kernel that answers after 300 ms
        let fake = {
            let (pending, key) = (pending.clone(), key.clone());
            tokio::spawn(async move {
                while let Some(z) = shell_rx.recv().await {
                    let req = Message::from_frames(zmq_to_frames(z), &key).expect("a signed request");
                    assert_eq!(req.header.msg_type, "kernel_info_request");
                    let (pending, id) = (pending.clone(), req.header.msg_id.clone());
                    tokio::spawn(async move {
                        tokio::time::sleep(Duration::from_millis(300)).await;
                        if let Some((_, tx)) = pending.remove(&id) {
                            let _ = tx.send(json!({ "status": "ok" }));
                        }
                    });
                }
            })
        };

        // How late each of the three ends may come after the time its own
        // delay set (100 ms; tries and verdict as in K17, see hostclock.rs).
        let late = Duration::from_millis(100);
        let t_spawn = Instant::now();

        // the reply: at 300 ms (never sooner), and soon after it
        hostclock::timed("k19 the reply", late, async || {
            let (_tx_exit, exited) = watch::channel(false);
            let t = Instant::now();
            let got = probe_ready(shell_tx.clone(), pending.clone(), key.clone(), "s".into(), exited, t_spawn).await;
            let end = Instant::now();
            let took = got.expect("the probe did not resolve with the kernel's reply");
            assert!(
                took >= Duration::from_millis(300),
                "the probe resolved {took:?} after the spawn, the answer came after 300 ms"
            );
            assert!(pending.is_empty(), "the answered probe left its entry in pending");
            (end.duration_since(t).saturating_sub(Duration::from_millis(300)), t, end)
        })
        .await;

        // the exit before the probe: an error at once
        hostclock::timed("k19 the exit before the probe", late, async || {
            let (tx_exit, exited) = watch::channel(false);
            tx_exit.send_replace(true);
            let t = Instant::now();
            let got = probe_ready(shell_tx.clone(), pending.clone(), key.clone(), "s".into(), exited, t_spawn).await;
            let end = Instant::now();
            assert!(got.is_err(), "a probe of a kernel that exited resolved");
            assert!(pending.is_empty(), "the probe of an exited kernel left its entry in pending");
            (end.duration_since(t), t, end)
        })
        .await;

        // the exit while the probe waits (at 100 ms, never sooner)
        hostclock::timed("k19 the exit while the probe waits", late, async || {
            let (tx_exit, exited) = watch::channel(false);
            let t = Instant::now();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(100)).await;
                tx_exit.send_replace(true);
            });
            let got = probe_ready(shell_tx.clone(), pending.clone(), key.clone(), "s".into(), exited, t_spawn).await;
            let end = Instant::now();
            assert!(got.is_err(), "a probe resolved although the kernel exited");
            let took = end.duration_since(t);
            assert!(took >= Duration::from_millis(100), "the probe saw an exit after {took:?}, it came at 100 ms");
            assert!(pending.is_empty());
            (took - Duration::from_millis(100), t, end)
        })
        .await;

        // the shell channel gone
        fake.abort();
        let _ = fake.await;
        let (_tx_exit3, exited3) = watch::channel(false);
        let got = probe_ready(shell_tx, pending.clone(), key, "s".into(), exited3, t_spawn).await;
        assert!(got.is_err(), "a probe resolved with no shell channel");
        assert!(pending.is_empty());
    }

    // K19b: the ready probe asks again until the kernel's iopub shows that it
    // reaches the backend (the kernel's PUB socket drops what it publishes
    // before it took the subscription in), and gives up after its tries
    #[tokio::test]
    async fn k19b_the_probe_asks_again_until_the_kernels_iopub_is_seen() {
        let (tx, mut rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let watch = Arc::new(ShellWatch::with_after(Duration::from_secs(60)));
        let gate = gate::ShellGate::new(tx, Arc::new(parking_lot::Mutex::new(None)), watch, false);
        gate.execute("run-1".into(), false, ZmqMessage::from(Bytes::from_static(b"run"))).unwrap();
        let asks = std::cell::Cell::new(0u32);
        let ok = confirm_iopub(&gate, Duration::from_millis(20), 30, || {
            asks.set(asks.get() + 1);
            // the status of the second kernel_info asked again is the first to come
            if asks.get() == 2 {
                gate.on_iopub();
            }
            async { Ok(Duration::ZERO) }
        })
        .await;
        assert!(ok, "the probe gave up although the kernel's iopub came");
        assert_eq!(asks.get(), 2, "asked again until the iopub came, and no more");
        assert!(rx.try_recv().is_ok(), "the held run went once the iopub came");

        let (tx, mut rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let watch = Arc::new(ShellWatch::with_after(Duration::from_secs(60)));
        let deaf = gate::ShellGate::new(tx, Arc::new(parking_lot::Mutex::new(None)), watch, false);
        deaf.execute("run-1".into(), false, ZmqMessage::from(Bytes::from_static(b"run"))).unwrap();
        let asks = std::cell::Cell::new(0u32);
        let ok = confirm_iopub(&deaf, Duration::from_millis(5), 4, || {
            asks.set(asks.get() + 1);
            async { Ok(Duration::ZERO) }
        })
        .await;
        assert!(!ok && asks.get() == 3, "a kernel whose iopub never comes: 4 tries in all, then false ({ok}, {})", asks.get());
        assert!(rx.try_recv().is_err(), "confirm_iopub itself lets nothing go");
        let failing = confirm_iopub(&deaf, Duration::from_millis(5), 30, || async { Err(anyhow!("the kernel exited")) }).await;
        assert!(!failing, "an ask that fails ends the wait");
    }

    // K11: a kernel's stderr is kept only while it starts: once the start is
    // over, the reader lets go of the tail at its next line
    #[tokio::test]
    async fn k11_the_stderr_tail_is_kept_only_during_the_start() {
        use tokio::io::AsyncWriteExt;
        let (mut w, r) = tokio::io::duplex(1 << 16);
        let tail: StartTail = Arc::new(parking_lot::Mutex::new(Some(String::new())));
        let (tx, mut rx) = mpsc::unbounded_channel();
        let active = Arc::new(parking_lot::Mutex::new(None));
        let reader = tokio::spawn(drain_pipe(r, "stderr".to_string(), active, tx, Some(tail.clone())));
        w.write_all(b"starting\n").await.unwrap();
        assert!(rx.recv().await.is_some());
        assert_eq!(tail.lock().as_deref(), Some("starting\n"), "a line read during the start was not kept");
        // the start is over
        *tail.lock() = None;
        w.write_all(b"running\n").await.unwrap();
        assert!(rx.recv().await.is_some());
        assert!(tail.lock().is_none(), "a line read after the start was kept");
        assert_eq!(Arc::strong_count(&tail), 1, "the reader still holds the tail after the start");
        drop(w);
        let _ = reader.await;
    }

    // ---- the exit marker (v0.5.0 w2-coalesce) -----------------------------
    //
    // `sequence_exit` puts KernelEvent::Exited on the event channel once the
    // kernel's process has exited and all it wrote before is on the channel.
    // These tests run it on a paused clock with stand-ins for what it waits
    // for.

    use tokio::time::sleep;

    struct Seq {
        exited: watch::Sender<bool>,
        stopped: watch::Sender<bool>,
        flow: Arc<IopubFlow>,
        rx: mpsc::UnboundedReceiver<KernelEvent>,
        task: JoinHandle<()>,
    }

    fn sequencer(drains: Vec<JoinHandle<()>>) -> Seq {
        let (exited, exited_rx) = watch::channel(false);
        let (stopped, stopped_rx) = watch::channel(false);
        let flow = Arc::new(IopubFlow::new());
        let (tx, rx) = mpsc::unbounded_channel();
        let task = tokio::spawn(sequence_exit(exited_rx, stopped_rx, drains, flow.clone(), tx));
        Seq { exited, stopped, flow, rx, task }
    }

    fn marker(rx: &mut mpsc::UnboundedReceiver<KernelEvent>) -> bool {
        matches!(rx.try_recv(), Ok(KernelEvent::Exited))
    }

    // K17: the marker comes after the process exited, its pipes ended and its
    // iopub messages were all forwarded with none taken in for 100 ms, and
    // not before: the last of them arrives at 350 ms, so the marker comes at
    // 450 ms
    #[tokio::test(start_paused = true)]
    async fn k17_the_exit_marker_waits_for_the_pipes_and_the_iopub_to_settle() {
        let drain = tokio::spawn(async { sleep(Duration::from_millis(300)).await });
        let mut seq = sequencer(vec![drain]);
        sleep(Duration::from_millis(50)).await;
        assert!(!marker(&mut seq.rx), "the marker came before the process exited");
        seq.exited.send_replace(true);
        sleep(Duration::from_millis(250)).await; // 300 ms: the pipe has ended
        let flow = seq.flow.clone();
        tokio::spawn(async move {
            sleep(Duration::from_millis(50)).await; // 350 ms
            flow.note_received();
            sleep(Duration::from_millis(10)).await;
            flow.note_forwarded();
        });
        sleep(Duration::from_millis(100)).await; // 400 ms
        assert!(!marker(&mut seq.rx), "the marker came while a message was taken in at 350 ms and not forwarded");
        sleep(Duration::from_millis(40)).await; // 440 ms: 80 ms after the last message was taken in
        assert!(!marker(&mut seq.rx), "the marker came before 100 ms had passed with no message");
        sleep(Duration::from_millis(20)).await; // 460 ms
        assert!(marker(&mut seq.rx), "the marker did not come once everything had settled");
        assert!(seq.task.is_finished());
    }

    // K18: a pipe that never ends (a process that left its group still holds
    // it) is waited for 2 s, then the iopub's 100 ms
    #[tokio::test(start_paused = true)]
    async fn k18_a_pipe_that_never_ends_is_waited_for_2_s() {
        let drain = tokio::spawn(std::future::pending::<()>());
        let mut seq = sequencer(vec![drain]);
        seq.exited.send_replace(true);
        sleep(Duration::from_millis(1990)).await;
        assert!(!marker(&mut seq.rx), "the marker came before the 2 s cap on the pipes");
        sleep(Duration::from_millis(200)).await;
        assert!(marker(&mut seq.rx), "the marker did not come after the cap and the quiet of the iopub");
    }

    // K19: an iopub message taken in and never forwarded is waited for 2 s
    #[tokio::test(start_paused = true)]
    async fn k19_an_iopub_message_that_is_never_forwarded_is_waited_for_2_s() {
        let mut seq = sequencer(vec![]);
        seq.flow.note_received();
        seq.exited.send_replace(true);
        sleep(Duration::from_millis(1990)).await;
        assert!(!marker(&mut seq.rx), "the marker came while a message was held");
        sleep(Duration::from_millis(30)).await;
        assert!(marker(&mut seq.rx), "the marker did not come after the 2 s cap on the iopub");
    }

    // K20: our own kill ends the waits at once, whatever they wait for, and
    // also before the process has exited
    #[tokio::test(start_paused = true)]
    async fn k20_our_own_kill_ends_the_waits_at_once() {
        let drain = tokio::spawn(std::future::pending::<()>());
        let mut seq = sequencer(vec![drain]);
        seq.exited.send_replace(true);
        sleep(Duration::from_millis(10)).await;
        assert!(!marker(&mut seq.rx));
        seq.stopped.send_replace(true);
        sleep(Duration::from_millis(1)).await;
        assert!(marker(&mut seq.rx), "a stopped kernel's marker waited");
        // stopped while the process has not exited yet
        let mut seq = sequencer(vec![]);
        sleep(Duration::from_millis(10)).await;
        seq.stopped.send_replace(true);
        sleep(Duration::from_millis(1)).await;
        assert!(marker(&mut seq.rx), "a kernel stopped before its exit has no marker");
    }

    // K21: a kernel that never exits and is not stopped sends no marker, and
    // the sequencer ends quietly when the task that owns the process is gone
    #[tokio::test(start_paused = true)]
    async fn k21_no_exit_no_marker() {
        let mut seq = sequencer(vec![]);
        sleep(Duration::from_secs(30)).await;
        assert!(!marker(&mut seq.rx));
        let Seq { exited, stopped, task, mut rx, .. } = seq;
        // the owner of the process goes away (the runtime shuts down) while the kernel is not stopped
        let _keep = stopped;
        drop(exited);
        sleep(Duration::from_millis(1)).await;
        assert!(task.is_finished(), "the sequencer outlived the task it waits for");
        assert!(!marker(&mut rx), "an exit nobody saw was reported");
    }

    // K22: our own kill, and a kernel dropped, say so on `stopped`; a kernel
    // that exits by itself does not (its `killed` flag is set either way)
    #[tokio::test(flavor = "multi_thread")]
    async fn k22_only_our_own_kill_sets_stopped() {
        let (root, backend, kdir) = kernel_dir("k22");
        let k = Kernel::stub("k22-a", kdir.clone());
        let stopped = k.process.stopped.subscribe();
        assert!(!*stopped.borrow());
        k.kill().await.unwrap();
        assert!(*stopped.borrow(), "kill() did not say the kernel was stopped");
        let k = Kernel::stub("k22-b", kdir.clone());
        let stopped = k.process.stopped.subscribe();
        drop(k);
        assert!(*stopped.borrow(), "dropping a kernel did not say it was stopped");
        // a process that exits by itself: its owner task sets `killed`, never `stopped`
        let argv: Vec<String> = ["/bin/sh", "-c", "exit 0"].map(String::from).to_vec();
        let child = kernel_command(&test_spec(&[], Value::Null), &argv, None).spawn().unwrap();
        let pgid = child.id().unwrap() as i32;
        let (tx_exit, exited) = watch::channel(false);
        let killed = Arc::new(AtomicBool::new(false));
        let (stopped_tx, stopped_rx) = watch::channel(false);
        let watcher = tokio::spawn(watch_exit(Leader::new(child), pgid, kdir.clone(), killed.clone(), tx_exit));
        let (tx, mut rx) = mpsc::unbounded_channel();
        let flow = Arc::new(IopubFlow::new());
        let t0 = tokio::time::Instant::now();
        let seq = tokio::spawn(sequence_exit(exited.clone(), stopped_rx, vec![], flow, tx));
        let got = tokio::time::timeout(Duration::from_secs(5), rx.recv()).await;
        let after = t0.elapsed();
        let _ = watcher.await;
        let _ = seq.await;
        backend.remove();
        crate::kernel::connfile::remove_tree(&root);
        assert!(matches!(got, Ok(Some(KernelEvent::Exited))), "no marker for a kernel that exited by itself");
        assert!(killed.load(Ordering::Acquire), "the group was not marked as stopped");
        assert!(!*stopped_tx.borrow(), "a kernel that exited by itself was taken for one we stopped");
        assert!(after >= EXIT_IOPUB_QUIET, "the marker came {after:?} after the exit, before the iopub had been quiet for {EXIT_IOPUB_QUIET:?}");
    }

    // K20: a spawn that fails because the interpreter is not there says which
    // kernel and which path in one line, also when the file went away after
    // the check that found it
    #[tokio::test]
    async fn k20_a_spawn_that_fails_on_a_missing_interpreter_says_so_in_one_line() {
        use std::io::{Error, ErrorKind};
        use std::os::unix::fs::PermissionsExt;
        let mut spec = test_spec(&["/nonexistent/jnv-k20/bin/python", "-m", "ipykernel_launcher", "-f", "{connection_file}"], Value::Null);
        spec.name = "python3".into();
        let one_line = "kernel 'python3' cannot start: /nonexistent/jnv-k20/bin/python is missing";

        // the mapping itself: NotFound and PermissionDenied of an argv[0] that is not there
        assert_eq!(spawn_error(&spec, &Error::from(ErrorKind::NotFound)).to_string(), one_line);
        assert_eq!(spawn_error(&spec, &Error::from(ErrorKind::PermissionDenied)).to_string(), one_line);
        // any other kind of error is the error it is
        let other = spawn_error(&spec, &Error::from(ErrorKind::OutOfMemory));
        assert!(other.is::<Error>() && !other.to_string().contains("cannot start"), "{other:#}");

        // an argv[0] that is there and a NotFound from the spawn (the shebang's interpreter, the
        // directory): not the one line, since the interpreter is not what is missing
        let root = std::env::temp_dir().join(format!("jvtest-k20-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let here = root.join("python");
        std::fs::write(&here, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&here, std::fs::Permissions::from_mode(0o755)).unwrap();
        spec.argv[0] = here.to_string_lossy().into_owned();
        let kept = spawn_error(&spec, &Error::from(ErrorKind::NotFound));
        assert!(kept.is::<Error>() && !kept.to_string().contains("cannot start"), "{kept:#}");

        // a file removed between the check and the spawn: the real spawn error is mapped
        assert_eq!(kernelspec::interpreter_problem(&spec), None, "the check finds it");
        std::fs::remove_file(&here).unwrap();
        let argv: Vec<String> = spec.argv.iter().map(|a| a.replace("{connection_file}", "/x")).collect();
        let want = format!("kernel 'python3' cannot start: {} is missing", here.display());
        let err = spawn_kernel(&spec, &argv, None, kernel_command(&spec, &argv, None)).unwrap_err();
        assert_eq!(err.to_string(), want, "the spawn of a file that was removed");
        assert_eq!(format!("{err:#}"), want, "one line, no spawn context");
        // a spawn that fails for another reason keeps what was run: the interpreter is there and the
        // directory the kernel is to run in is not
        std::fs::write(&here, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&here, std::fs::Permissions::from_mode(0o755)).unwrap();
        let nowhere = root.join("no-such-dir");
        let err = spawn_kernel(&spec, &argv, Some(&nowhere), kernel_command(&spec, &argv, Some(&nowhere))).unwrap_err();
        assert!(format!("{err:#}").contains("spawning") && !format!("{err:#}").contains("cannot start"), "{err:#}");
        let _ = std::fs::remove_dir_all(&root);
    }
    // The shell gate, through a real socket (gate.rs has the rules). A fake
    // kernel is the ROUTER end of a shell socket; the DEALER end is run by
    // socket_owner as a start runs it.
    struct ShellPair {
        router: zeromq::RouterSocket,
        out_tx: mpsc::UnboundedSender<ZmqMessage>,
        events: mpsc::UnboundedReceiver<KernelEvent>,
        pending: Arc<DashMap<String, oneshot::Sender<Value>>>,
    }

    async fn shell_pair(patience: Option<Duration>) -> ShellPair {
        use zeromq::RouterSocket;
        // a port the system picks as it binds: no other test can take it first
        let mut router = RouterSocket::new();
        let ep = router.bind("tcp://127.0.0.1:0").await.unwrap().to_string();
        let mut dealer = DealerSocket::new();
        dealer.connect(&ep).await.unwrap();
        let (out_tx, out_rx) = mpsc::unbounded_channel::<ZmqMessage>();
        let (ev_tx, events) = mpsc::unbounded_channel::<KernelEvent>();
        let pending = Arc::new(DashMap::new());
        tokio::spawn(socket_owner(dealer, out_rx, KEY.to_vec(), ev_tx, "shell", Some(pending.clone()), None, patience));
        ShellPair { router, out_tx, events, pending }
    }

    fn execute_msg(code: &str) -> (ZmqMessage, String) {
        let m = Message::new("execute_request", "s", protocol::execute_request(code, false, true));
        let id = m.header.msg_id.clone();
        (frames_to_zmq(m.to_frames(KEY).unwrap()), id)
    }

    async fn kernel_gets(router: &mut zeromq::RouterSocket, within: Duration) -> Option<Message> {
        let z = tokio::time::timeout(within, router.recv()).await.ok()?.ok()?;
        Message::from_frames(zmq_to_frames(z), KEY).ok()
    }

    async fn kernel_replies(router: &mut zeromq::RouterSocket, req: &Message) {
        let mut reply = Message::new("execute_reply", "kernel-session", json!({ "status": "ok", "execution_count": 1 }));
        reply.identities = req.identities.clone();
        reply.parent_header = serde_json::to_value(&req.header).unwrap();
        router.send(frames_to_zmq(reply.to_frames(KEY).unwrap())).await.unwrap();
    }

    // K21 (G1-138): a request is sent only after the reply to the one before
    // it. A kernel that reads its shell socket the way ipykernel 7 does can
    // lose the wakeup of a request that arrives while it sends a reply, and
    // then does not answer until something else wakes it; so a second
    // execute_request that is sent before the first one's reply comes is the
    // lost second execute. The fake kernel takes the first request, waits to
    // see whether anything else reaches it before it replies, replies, and
    // takes the second. Without the gate the second arrives at once.
    #[tokio::test]
    async fn k21_a_request_is_sent_only_after_the_reply_to_the_one_before() {
        let mut p = shell_pair(Some(shell_gate::PATIENCE)).await;
        let (a, a_id) = execute_msg("print('a')");
        let (b, b_id) = execute_msg("print('b')");
        p.out_tx.send(a).unwrap();
        p.out_tx.send(b).unwrap();

        let first = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the first request arrives");
        assert_eq!(first.header.msg_id, a_id, "requests arrive in the order they were sent");
        let early = kernel_gets(&mut p.router, Duration::from_millis(600)).await;
        assert!(
            early.is_none(),
            "the second request reached the kernel while the reply to the first was still owed: {:?}",
            early.map(|m| m.header.msg_id)
        );
        kernel_replies(&mut p.router, &first).await;
        let second = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the second request arrives after the reply");
        assert_eq!(second.header.msg_id, b_id);
        kernel_replies(&mut p.router, &second).await;

        // both replies reach the event channel, in order
        let mut parents = Vec::new();
        while parents.len() < 2 {
            match tokio::time::timeout(Duration::from_secs(10), p.events.recv()).await {
                Ok(Some(KernelEvent::ExecuteReply { parent_msg_id, .. })) => parents.push(parent_msg_id.unwrap_or_default()),
                Ok(Some(_)) => {}
                other => panic!("no execute_reply event: {other:?}"),
            }
        }
        assert_eq!(parents, vec![a_id, b_id]);
    }

    // K22: the same socket when the kernel does not answer: the second
    // request goes out after the patience, not never.
    #[tokio::test]
    async fn k22_a_request_goes_out_when_the_reply_before_it_does_not_come() {
        let mut p = shell_pair(Some(Duration::from_millis(300))).await;
        let (a, a_id) = execute_msg("while True: pass");
        let (b, b_id) = execute_msg("print('b')");
        p.out_tx.send(a).unwrap();
        p.out_tx.send(b).unwrap();
        let first = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the first request arrives");
        assert_eq!(first.header.msg_id, a_id);
        let t = Instant::now();
        let second = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the second request arrives although no reply came");
        assert_eq!(second.header.msg_id, b_id);
        assert!(t.elapsed() >= Duration::from_millis(250), "it waited for the patience first: {:?}", t.elapsed());
    }

    // K23: messages that get no reply (comm traffic) are not held by a request
    // in flight, so a cell that waits for a widget event gets it; one sent
    // after a request that is held waits behind it, in order.
    #[tokio::test]
    async fn k23_comm_messages_are_not_held_by_a_request_in_flight() {
        let mut p = shell_pair(Some(shell_gate::PATIENCE)).await;
        let comm = |id: &str| {
            let m = comm_message("s", "comm_msg", json!({ "comm_id": "c", "data": {} }), json!({}), Vec::new(), id.to_string());
            frames_to_zmq(m.to_frames(KEY).unwrap())
        };
        let (a, _) = execute_msg("print('a')");
        p.out_tx.send(a).unwrap();
        let first = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the request arrives");
        assert_eq!(first.header.msg_type, "execute_request");
        p.out_tx.send(comm("m1")).unwrap();
        let m1 = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("a comm message reaches the kernel while the request is in flight");
        assert_eq!(m1.header.msg_id, "m1");

        // a request that waits, and a comm message sent after it
        let (b, b_id) = execute_msg("print('b')");
        p.out_tx.send(b).unwrap();
        p.out_tx.send(comm("m2")).unwrap();
        assert!(
            kernel_gets(&mut p.router, Duration::from_millis(600)).await.is_none(),
            "the second request, or the comm message sent after it, reached the kernel while the first reply was owed"
        );
        kernel_replies(&mut p.router, &first).await;
        let second = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the second request after the reply");
        assert_eq!(second.header.msg_id, b_id);
        let m2 = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("m2 after it");
        assert_eq!(m2.header.msg_id, "m2");
    }
    // K24: a request whose reply a caller awaits (complete, inspect, the ready
    // probe) goes through the gate as an execute does: its reply reaches the
    // caller's oneshot, and it releases the request behind it.
    #[tokio::test]
    async fn k24_a_reply_a_caller_awaits_releases_the_request_behind_it() {
        let mut p = shell_pair(Some(shell_gate::PATIENCE)).await;
        let c = Message::new("complete_request", "s", json!({ "code": "pri", "cursor_pos": 3 }));
        let c_id = c.header.msg_id.clone();
        let (tx, rx) = oneshot::channel();
        p.pending.insert(c_id.clone(), tx);
        let (b, b_id) = execute_msg("print('b')");
        p.out_tx.send(frames_to_zmq(c.to_frames(KEY).unwrap())).unwrap();
        p.out_tx.send(b).unwrap();

        let first = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the complete_request arrives");
        assert_eq!(first.header.msg_type, "complete_request");
        assert!(
            kernel_gets(&mut p.router, Duration::from_millis(600)).await.is_none(),
            "the execute_request reached the kernel while the complete_reply was owed"
        );
        let mut reply = Message::new("complete_reply", "kernel-session", json!({ "status": "ok", "matches": ["print"] }));
        reply.identities = first.identities.clone();
        reply.parent_header = serde_json::to_value(&first.header).unwrap();
        p.router.send(frames_to_zmq(reply.to_frames(KEY).unwrap())).await.unwrap();

        let content = tokio::time::timeout(Duration::from_secs(10), rx).await.expect("the reply is delivered").unwrap();
        assert_eq!(content["matches"], json!(["print"]), "the awaiting caller gets the reply's content");
        let second = kernel_gets(&mut p.router, Duration::from_secs(10)).await.expect("the execute_request follows the reply");
        assert_eq!(second.header.msg_id, b_id);
    }
}
