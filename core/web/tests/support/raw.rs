//! `RawHelper`: the freshly built `jupynvim-web` driven over the raw wire
//! protocol, the way the library drives it, so a test sees exactly the
//! bytes, descriptors, exit codes and log lines of the helper.
//!
//! The helper gets one end of a socket pair as fd 3 (`pre_exec` does only
//! `dup2` and clears close-on-exec on the result), stdin and stdout from
//! /dev/null unless a test asks for a pipe, and stderr appended to a log
//! file in the test's own temporary directory. Dropping a `RawHelper` kills
//! a helper that is still running, by its pid, and reaps it, so no test
//! leaves a process behind even when it fails.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::fd::{AsFd, AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub use jupynvim::web::proto::{self, Msg, Reader};
pub use jupynvim::web::shm;
use serde_json::Value;

/// The helper cargo built for this test run.
pub const BIN: &str = env!("CARGO_BIN_EXE_jupynvim-web");

/// Spawning forks this process, and a descriptor that is not close-on-exec
/// at that moment leaks into the child. Every spawn holds this lock, and so
/// does a test while it makes such a descriptor on purpose.
static SPAWN_LOCK: Mutex<()> = Mutex::new(());

pub fn lock_spawn() -> MutexGuard<'static, ()> {
    SPAWN_LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

/// The version in core/Cargo.toml's `[package]` section.
pub fn core_version() -> String {
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("Cargo.toml");
    let text = fs::read_to_string(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()));
    let mut in_package = false;
    for line in text.lines() {
        let t = line.trim();
        if t.starts_with('[') {
            in_package = t == "[package]";
            continue;
        }
        if in_package {
            if let Some(rest) = t.strip_prefix("version") {
                let v = rest.trim_start().trim_start_matches('=').trim();
                return v.trim_matches('"').to_string();
            }
        }
    }
    panic!("no version in {}", p.display());
}

/// A directory of its own under the system's temporary directory, removed
/// when dropped.
pub struct TempDir(pub PathBuf);

impl TempDir {
    pub fn new(tag: &str) -> TempDir {
        static N: AtomicU64 = AtomicU64::new(0);
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().subsec_nanos();
        let p =
            std::env::temp_dir().join(format!("jnv-web-test-{}-{}-{}-{nanos}", tag, std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()));
        TempDir(p)
    }
    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Appends the line `<pid>` to the pid log at `path` in one write. The file
/// is opened for appending, so each write lands whole at the end even when
/// other test processes of the run append to the same log at once (a
/// `writeln!` would write the number and the newline separately, and lines
/// of two processes could merge).
pub fn append_pid_line(path: &Path, pid: u32) -> io::Result<()> {
    let mut f = File::options().create(true).append(true).open(path)?;
    f.write_all(format!("{pid}\n").as_bytes())
}

/// Records a spawned pid in `$JNV_WEB_PID_LOG` when set, so a run can
/// prove afterwards that none of them is still alive.
fn log_pid(pid: u32) {
    if let Some(p) = std::env::var_os("JNV_WEB_PID_LOG") {
        let _ = append_pid_line(Path::new(&p), pid);
    }
}

/// `jupynvim-web <args>` to completion, stdout and stderr captured.
pub fn run_helper(args: &[&str]) -> std::process::Output {
    let _g = lock_spawn();
    let child = Command::new(BIN)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn jupynvim-web");
    log_pid(child.id());
    drop(_g);
    child.wait_with_output().expect("wait")
}

/// Makes descriptors a child inherits on purpose, under the spawn lock:
/// returns (fd given to the child, its number there, fd the test keeps).
pub type ExtraFd = Box<dyn FnOnce() -> (OwnedFd, i32, OwnedFd)>;

/// What a test can change about a spawn.
#[derive(Default)]
pub struct Spawn {
    /// Stderr appends to this file instead of `<dir>/helper.log`.
    pub log: Option<PathBuf>,
    /// Pipe the helper's stdout to the test.
    pub stdout_pipe: bool,
    /// Extra environment.
    pub env: Vec<(String, String)>,
    pub extra_fd: Option<ExtraFd>,
    /// Give the helper its socket with `O_NONBLOCK` set.
    pub nonblocking: bool,
}

pub struct RawHelper {
    pub child: Child,
    pub pid: i32,
    sock: Option<OwnedFd>,
    reader: Reader,
    pub dir: TempDir,
    pub log: PathBuf,
    pub stdout: Option<ChildStdout>,
    pub kept_fd: Option<OwnedFd>,
    exited: Option<ExitStatus>,
    next_job: u64,
}

fn cvt(rc: libc::c_int) -> io::Result<libc::c_int> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(rc)
    }
}

impl RawHelper {
    pub fn spawn() -> RawHelper {
        Self::spawn_with(Spawn::default())
    }

    pub fn spawn_with(o: Spawn) -> RawHelper {
        let dir = TempDir::new("raw");
        let log = o.log.clone().unwrap_or_else(|| dir.path().join("helper.log"));
        let g = lock_spawn();
        // A plain socket pair, without the library's SO_NOSIGPIPE, so the
        // helper must protect itself against a vanished peer.
        let (mine, theirs) = UnixStream::pair().expect("socketpair");
        let mine = OwnedFd::from(mine);
        let theirs = OwnedFd::from(theirs);
        if o.nonblocking {
            // A file status flag: it stays with the open socket through
            // the dup2 onto fd 3 and the exec.
            // SAFETY: fcntl on the descriptor just created.
            unsafe {
                let fl = cvt(libc::fcntl(theirs.as_raw_fd(), libc::F_GETFL)).expect("F_GETFL");
                cvt(libc::fcntl(theirs.as_raw_fd(), libc::F_SETFL, fl | libc::O_NONBLOCK)).expect("F_SETFL");
            }
        }
        let stderr = File::options().create(true).append(true).open(&log).expect("log file");
        let extra = o.extra_fd.map(|f| f());
        let sock_raw = theirs.as_raw_fd();
        let extra_raw = extra.as_ref().map(|(fd, target, _)| (fd.as_raw_fd(), *target));
        let mut cmd = Command::new(BIN);
        cmd.arg("--serve").stdin(Stdio::null()).stderr(Stdio::from(stderr));
        cmd.stdout(if o.stdout_pipe { Stdio::piped() } else { Stdio::null() });
        // Full logs, so a failing test shows what the helper did.
        cmd.env("JUPYNVIM_WEB_LOG", "debug");
        for (k, v) in &o.env {
            cmd.env(k, v);
        }
        // SAFETY: only async-signal-safe calls (fcntl, dup2) between fork
        // and exec. The sources are first moved above 64 so that placing
        // one on its target never overwrites the other.
        unsafe {
            cmd.pre_exec(move || {
                let s = cvt(libc::fcntl(sock_raw, libc::F_DUPFD_CLOEXEC, 64))?;
                let e = match extra_raw {
                    Some((fd, t)) => Some((cvt(libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 64))?, t)),
                    None => None,
                };
                cvt(libc::dup2(s, 3))?;
                cvt(libc::fcntl(3, libc::F_SETFD, 0))?;
                if let Some((fd, t)) = e {
                    cvt(libc::dup2(fd, t))?;
                    cvt(libc::fcntl(t, libc::F_SETFD, 0))?;
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn().expect("spawn jupynvim-web --serve");
        log_pid(child.id());
        drop(theirs);
        let kept_fd = extra.map(|(given, _, kept)| {
            drop(given);
            kept
        });
        drop(g);
        let pid = child.id() as i32;
        let stdout = child.stdout.take();
        RawHelper { child, pid, sock: Some(mine), reader: Reader::new(), dir, log, stdout, kept_fd, exited: None, next_job: 1 }
    }

    pub fn sock(&self) -> &OwnedFd {
        self.sock.as_ref().expect("the socket is open")
    }

    pub fn send(&self, m: &Msg) -> io::Result<()> {
        proto::send(self.sock().as_fd(), m)
    }

    pub fn send_raw(&self, mut b: &[u8]) {
        while !b.is_empty() {
            // SAFETY: a valid fd and a live buffer.
            let n = unsafe { libc::write(self.sock().as_raw_fd(), b.as_ptr() as *const libc::c_void, b.len()) };
            assert!(n > 0, "write: {}", io::Error::last_os_error());
            b = &b[n as usize..];
        }
    }

    /// Close the test's end: the helper sees end of file.
    pub fn close_sock(&mut self) {
        self.sock = None;
    }

    /// The next message, or `TimedOut` after `timeout`; `Ok(None)` at EOF.
    pub fn recv(&mut self, timeout: Duration) -> io::Result<Option<Msg>> {
        let end = Instant::now() + timeout;
        loop {
            if let Some(m) = self.reader.take_buffered()? {
                return Ok(Some(m));
            }
            let left = end.saturating_duration_since(Instant::now());
            let mut p = libc::pollfd { fd: self.sock().as_raw_fd(), events: libc::POLLIN, revents: 0 };
            // SAFETY: one valid pollfd.
            let rc = unsafe { libc::poll(&mut p, 1, left.as_millis().min(i32::MAX as u128) as i32) };
            if rc < 0 {
                let e = io::Error::last_os_error();
                if e.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(e);
            }
            if rc == 0 {
                return Err(io::ErrorKind::TimedOut.into());
            }
            let fd = self.sock.as_ref().unwrap().as_fd();
            if self.reader.fill(fd)? == 0 {
                return if self.reader.pending() == 0 { Ok(None) } else { Err(io::ErrorKind::UnexpectedEof.into()) };
            }
        }
    }

    /// The next message; fails the test with the helper's log otherwise.
    pub fn expect(&mut self, timeout: Duration) -> Msg {
        match self.recv(timeout) {
            Ok(Some(m)) => m,
            Ok(None) => panic!("helper closed the socket\n--- log ---\n{}", self.log_text()),
            Err(e) => panic!("no message: {e}\n--- log ---\n{}", self.log_text()),
        }
    }

    /// Every message that arrives within `d`, each with its arrival time
    /// relative to the call.
    pub fn collect(&mut self, d: Duration) -> Vec<(Duration, Msg)> {
        let t0 = Instant::now();
        let end = t0 + d;
        let mut out = Vec::new();
        loop {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return out;
            }
            match self.recv(left) {
                Ok(Some(m)) => out.push((t0.elapsed(), m)),
                Ok(None) => return out,
                Err(e) if e.kind() == io::ErrorKind::TimedOut => return out,
                Err(e) => panic!("recv: {e}\n--- log ---\n{}", self.log_text()),
            }
        }
    }

    /// The next message matching `pred`; messages that do not match are
    /// returned in order in the second element.
    pub fn wait_for(&mut self, timeout: Duration, mut pred: impl FnMut(&Msg) -> bool) -> (Msg, Vec<Msg>) {
        let end = Instant::now() + timeout;
        let mut skipped = Vec::new();
        loop {
            let left = end.saturating_duration_since(Instant::now());
            let m = self.expect(left);
            if pred(&m) {
                return (m, skipped);
            }
            skipped.push(m);
        }
    }

    pub fn job(&mut self) -> u64 {
        let j = self.next_job;
        self.next_job += 1;
        j
    }

    /// Send a request; returns its job id.
    pub fn request(&mut self, op: u16, view: u64, head: &Value, body: &[u8]) -> u64 {
        let job = self.job();
        let m = Msg { op, job, view, head: head.to_string().into_bytes(), body: body.to_vec(), ..Msg::default() };
        self.send(&m).expect("send");
        job
    }

    /// The reply to `job`, skipping (and returning) anything else.
    pub fn reply(&mut self, job: u64, timeout: Duration) -> (Msg, Vec<Msg>) {
        self.wait_for(timeout, |m| m.op == proto::REPLY && m.job == job)
    }

    pub fn hello(&mut self, head: &Value) -> Msg {
        let m = Msg { op: proto::HELLO, head: head.to_string().into_bytes(), ..Msg::default() };
        self.send(&m).expect("send hello");
        self.expect(Duration::from_secs(10))
    }

    /// Hello with the fake engine, merged with `extra`; checks it succeeded.
    pub fn hello_fake(&mut self, extra: Value) -> Value {
        let mut head = serde_json::json!({ "want": core_version(), "engine": "fake", "log": "debug" });
        if let (Some(h), Some(e)) = (head.as_object_mut(), extra.as_object()) {
            for (k, v) in e {
                h.insert(k.clone(), v.clone());
            }
        }
        let r = self.hello(&head);
        assert_eq!(r.op, proto::REPLY, "hello reply op");
        assert_eq!(r.flags & proto::F_ERROR, 0, "hello failed: {}", String::from_utf8_lossy(&r.head));
        head_json(&r)
    }

    /// SHUTDOWN, its reply, and exit 0.
    pub fn shutdown(&mut self) {
        let job = self.request(proto::SHUTDOWN, 0, &serde_json::json!({}), b"");
        let (r, _) = self.reply(job, Duration::from_secs(5));
        assert_eq!(head_json(&r)["ok"], true);
        let st = self.wait_exit(Duration::from_secs(5)).expect("the helper exits after shutdown");
        assert_eq!(st.code(), Some(0), "exit status {st:?}\n--- log ---\n{}", self.log_text());
    }

    /// Wait for the helper to exit, at most `timeout`.
    pub fn wait_exit(&mut self, timeout: Duration) -> Option<ExitStatus> {
        if self.exited.is_some() {
            return self.exited;
        }
        let end = Instant::now() + timeout;
        loop {
            if let Ok(Some(st)) = self.child.try_wait() {
                self.exited = Some(st);
                return Some(st);
            }
            if Instant::now() >= end {
                return None;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    pub fn signal(&self, sig: i32) {
        // SAFETY: a signal to this test's own child, by its pid.
        assert_eq!(unsafe { libc::kill(self.pid, sig) }, 0);
    }

    pub fn log_text(&self) -> String {
        fs::read_to_string(&self.log).unwrap_or_default()
    }

    pub fn read_stdout(&mut self) -> Vec<u8> {
        let mut v = Vec::new();
        if let Some(mut s) = self.stdout.take() {
            let _ = s.read_to_end(&mut v);
        }
        v
    }
}

impl Drop for RawHelper {
    fn drop(&mut self) {
        self.sock = None;
        if self.exited.is_none() {
            if let Ok(Some(st)) = self.child.try_wait() {
                self.exited = Some(st);
                return;
            }
            // SAFETY: a signal to this test's own child, by its pid.
            unsafe { libc::kill(self.pid, libc::SIGKILL) };
            let _ = self.child.wait();
        }
    }
}

/// The message's head as JSON.
pub fn head_json(m: &Msg) -> Value {
    serde_json::from_slice(&m.head).unwrap_or_else(|e| panic!("head is not JSON ({e}): {}", String::from_utf8_lossy(&m.head)))
}

/// A document for the fake engine with the given behavior.
pub fn fake_doc(directive: &Value) -> Vec<u8> {
    format!("<!doctype html><!--jnv-fake {directive}--><p>fake</p>").into_bytes()
}

/// Map a frame message's pixels: (pixels, width, height, stride).
pub fn frame_pixels(m: Msg) -> (shm::ShmMap, u32, u32, u32) {
    assert!(m.flags & proto::F_FD != 0, "a frame carries F_FD: {}", String::from_utf8_lossy(&m.head));
    let need = m.height as usize * m.stride as usize;
    let (w, h, s) = (m.width, m.height, m.stride);
    let fd = m.fd.expect("a frame carries its fd");
    (shm::map_readonly(fd, need).expect("map the frame"), w, h, s)
}

/// Every pixel of a frame equals `rgba`.
pub fn assert_solid(px: &[u8], rgba: [u8; 4], what: &str) {
    assert!(!px.is_empty(), "{what}: no pixels");
    for (i, p) in px.chunks_exact(4).enumerate() {
        assert_eq!(p, &rgba, "{what}: pixel {i}");
    }
}

/// An error reply's head; checks F_ERROR and the code.
pub fn assert_error(m: &Msg, code: &str) -> Value {
    assert_eq!(m.op, proto::REPLY);
    assert!(m.flags & proto::F_ERROR != 0, "expected an error {code}, got {}", String::from_utf8_lossy(&m.head));
    let v = head_json(m);
    assert_eq!(v["code"], code, "{v}");
    assert!(v["error"].is_string(), "{v}");
    v
}

pub fn exit_desc(st: ExitStatus) -> String {
    match (st.code(), st.signal()) {
        (Some(c), _) => format!("exit {c}"),
        (None, Some(s)) => format!("signal {s}"),
        _ => format!("{st:?}"),
    }
}

/// Wrap a descriptor number the caller owns.
///
/// # Safety
/// `fd` is open and owned by nobody else.
pub unsafe fn owned(fd: i32) -> OwnedFd {
    OwnedFd::from_raw_fd(fd)
}
