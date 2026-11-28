//! The Chrome DevTools protocol over a pipe: Chrome runs as the helper's
//! child with `--remote-debugging-pipe`, reading commands on its fd 3 and
//! writing replies and events on its fd 4, each message one JSON object
//! ended by a NUL byte.
//!
//! [`Pipe::spawn`] starts Chrome with the two pipe ends on fds 3 and 4
//! (made inheritable explicitly: a `dup2` onto the same number would keep
//! close-on-exec, and Chrome then finds no pipe), /dev/null on stdin and
//! stdout and a pipe on stderr, whose reader thread copies every line to
//! the helper's log and keeps the last few (the reason of a Chrome that
//! ends at start, [`Pipe::stderr_tail`]), as the leader of a
//! process group of its own, which every helper process Chrome starts
//! joins. On Linux Chrome also gets `PR_SET_PDEATHSIG(SIGKILL)`, so it dies
//! with the thread that started it (the helper's main thread, which lives
//! as long as the helper); on macOS Chrome exits by itself once its fd 3
//! reaches end of file, which the kernel brings about when the helper dies.
//!
//! [`Pipe::kill`] ends the whole group at once while Chrome is still the
//! helper's unreaped child, so the group id cannot name anything else:
//! ending only Chrome's own pid would leave its helper processes to wind
//! down by themselves, which takes seconds on a busy machine.
//!
//! Two threads of its own: a writer that sends queued commands in order
//! (so no caller ever blocks on the pipe, and the reader can answer
//! Chrome while Chrome waits for its own writes to be read), and a reader
//! that splits Chrome's output into messages and hands each one to the
//! engine's handler, then the end of the stream.

use std::collections::VecDeque;
use std::ffi::OsString;
use std::io::{self, BufRead, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::log::Level;

/// One message from Chrome: a reply (`id`) or an event (`method`), with
/// the session it belongs to (none for the browser itself).
#[derive(Debug)]
pub struct Incoming {
    pub id: Option<u64>,
    pub method: Option<String>,
    pub session: Option<String>,
    /// A reply's `result` or an event's `params` (`Null` when absent).
    pub body: Value,
    /// A failed command's error message.
    pub error: Option<String>,
}

impl Incoming {
    fn parse(bytes: &[u8]) -> Result<Incoming, String> {
        let mut v: Value = serde_json::from_slice(bytes).map_err(|e| format!("not JSON: {e}"))?;
        let Some(o) = v.as_object_mut() else { return Err("not a JSON object".into()) };
        let id = o.get("id").and_then(Value::as_u64);
        let method = match o.remove("method") {
            Some(Value::String(s)) => Some(s),
            _ => None,
        };
        let session = match o.remove("sessionId") {
            Some(Value::String(s)) => Some(s),
            _ => None,
        };
        let error = o.get("error").map(|e| e.get("message").and_then(Value::as_str).map_or_else(|| e.to_string(), str::to_string));
        let body = o.remove("result").or_else(|| o.remove("params")).unwrap_or(Value::Null);
        if id.is_none() && method.is_none() {
            return Err("neither a reply nor an event".into());
        }
        Ok(Incoming { id, method, session, body, error })
    }
}

/// What the reader hands the engine.
pub enum Event {
    Msg(Incoming),
    /// Chrome's output ended (it exited or closed its fd 4), with why.
    End(String),
}

/// The engine's handler of everything Chrome sends, called on the reader
/// thread in order.
pub type Handler = Box<dyn FnMut(&Arc<Pipe>, Event) + Send>;

/// The last lines of Chrome's stderr and whether it ended, with the
/// condition its end is waited on by.
type Tail = Arc<(Mutex<(VecDeque<String>, bool)>, Condvar)>;

/// A running Chrome and its pipe.
pub struct Pipe {
    pub pid: i32,
    child: Mutex<Option<Child>>,
    /// Commands for the writer; `None` once the input was closed.
    out: Mutex<Option<mpsc::Sender<Vec<u8>>>>,
    next: AtomicU64,
    /// Set by [`Pipe::close_input`]: the end of Chrome's output that
    /// follows is expected.
    closing: AtomicBool,
    /// The last lines of Chrome's stderr, and whether it ended.
    tail: Tail,
}

/// The stderr lines [`Pipe::stderr_tail`] keeps.
const TAIL_LINES: usize = 6;

/// What a Chrome that ended said last: its last fatal line, else its last
/// line that is not empty.
pub fn last_words(tail: &[String]) -> Option<String> {
    let t: Vec<&str> = tail.iter().map(|l| l.trim()).filter(|l| !l.is_empty()).collect();
    t.iter().rev().find(|l| l.contains("FATAL")).or(t.last()).map(|l| l.to_string())
}

/// A pipe whose two ends are close-on-exec, as (read, write).
pub fn pipe_cloexec() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut p = [0 as RawFd; 2];
    // SAFETY: pipe into a 2-int array.
    if unsafe { libc::pipe(p.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: both descriptors were just created and are owned here.
    let (r, w) = unsafe { (OwnedFd::from_raw_fd(p[0]), OwnedFd::from_raw_fd(p[1])) };
    for fd in [r.as_raw_fd(), w.as_raw_fd()] {
        // SAFETY: fcntl on a descriptor owned here.
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok((r, w))
}

/// A close-on-exec copy of `fd` numbered 10 or above, so that the child's
/// `dup2` onto 3 and 4 can never overwrite the other end before it is
/// copied.
fn dup_high(fd: OwnedFd) -> io::Result<OwnedFd> {
    // SAFETY: F_DUPFD_CLOEXEC on a descriptor owned here.
    let n = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 10) };
    if n < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `n` was just created by fcntl.
    Ok(unsafe { OwnedFd::from_raw_fd(n) })
}

impl Pipe {
    /// Start `exe` with `args` (and `env` added to the helper's own) and
    /// the DevTools pipe on fds 3 and 4; `handler` gets every message from
    /// the reader thread.
    pub fn spawn(exe: &Path, args: &[String], env: &[(OsString, OsString)], handler: Handler) -> io::Result<Arc<Pipe>> {
        // Commands: Chrome reads fd 3, the helper writes. Replies and
        // events: Chrome writes fd 4, the helper reads.
        let (c_in, p_out) = pipe_cloexec()?;
        let (p_in, c_out) = pipe_cloexec()?;
        let (c_in, c_out) = (dup_high(c_in)?, dup_high(c_out)?);
        let (cr, cw) = (c_in.as_raw_fd(), c_out.as_raw_fd());
        #[cfg(target_os = "linux")]
        // SAFETY: getpid has no preconditions.
        let parent = unsafe { libc::getpid() };
        let mut cmd = Command::new(exe);
        cmd.args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped());
        for (k, v) in env {
            cmd.env(k, v);
        }
        // SAFETY: the closure runs in the child between fork and exec and
        // only makes async-signal-safe calls (setpgid, dup2, fcntl, prctl,
        // getppid).
        unsafe {
            cmd.pre_exec(move || {
                if libc::setpgid(0, 0) != 0 {
                    return Err(io::Error::last_os_error());
                }
                if libc::dup2(cr, 3) < 0 || libc::dup2(cw, 4) < 0 {
                    return Err(io::Error::last_os_error());
                }
                for fd in [3, 4] {
                    let fl = libc::fcntl(fd, libc::F_GETFD);
                    if fl < 0 || libc::fcntl(fd, libc::F_SETFD, fl & !libc::FD_CLOEXEC) < 0 {
                        return Err(io::Error::last_os_error());
                    }
                }
                #[cfg(target_os = "linux")]
                {
                    if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL as libc::c_ulong, 0, 0, 0) != 0 {
                        return Err(io::Error::last_os_error());
                    }
                    // The helper died before the death signal was armed.
                    if libc::getppid() != parent {
                        return Err(io::Error::from_raw_os_error(libc::ESRCH));
                    }
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn()?;
        // Chrome's ends live on in Chrome only.
        drop(c_in);
        drop(c_out);
        let pid = child.id() as i32;
        let tail: Tail = Arc::new((Mutex::new((VecDeque::new(), false)), Condvar::new()));
        if let Some(err) = child.stderr.take() {
            let t = tail.clone();
            let spawned = std::thread::Builder::new().name("jnv-cdp-e".into()).spawn(move || {
                for line in io::BufReader::new(err).lines() {
                    let Ok(line) = line else { break };
                    log!(Level::Info, "chrome: {line}");
                    let mut g = t.0.lock().unwrap_or_else(|e| e.into_inner());
                    g.0.push_back(line);
                    if g.0.len() > TAIL_LINES {
                        g.0.pop_front();
                    }
                }
                t.0.lock().unwrap_or_else(|e| e.into_inner()).1 = true;
                t.1.notify_all();
            });
            if spawned.is_err() {
                log!(Level::Warn, "cannot read Chrome's stderr: its lines are lost");
            }
        }
        let (tx, rx) = mpsc::channel::<Vec<u8>>();
        let pipe = Arc::new(Pipe {
            pid,
            child: Mutex::new(Some(child)),
            out: Mutex::new(Some(tx)),
            next: AtomicU64::new(1),
            closing: AtomicBool::new(false),
            tail,
        });
        let w = std::thread::Builder::new().name("jnv-cdp-w".into()).spawn(move || writer(p_out, rx));
        let rp = pipe.clone();
        let r = std::thread::Builder::new().name("jnv-cdp-r".into()).spawn(move || reader(rp, p_in, handler));
        if let Err(e) = w.and(r) {
            pipe.close_input();
            pipe.kill();
            return Err(e);
        }
        Ok(pipe)
    }

    /// A fresh command id (register what its reply means before sending).
    pub fn id(&self) -> u64 {
        self.next.fetch_add(1, Ordering::Relaxed)
    }

    /// Queue command `id` for the writer; false once the input is closed.
    pub fn send(&self, id: u64, method: &str, params: Value, session: Option<&str>) -> bool {
        let mut m = serde_json::Map::with_capacity(4);
        m.insert("id".into(), Value::from(id));
        m.insert("method".into(), Value::from(method));
        m.insert("params".into(), params);
        if let Some(s) = session {
            m.insert("sessionId".into(), Value::from(s));
        }
        let mut bytes = Value::Object(m).to_string().into_bytes();
        bytes.push(0);
        if crate::log::enabled(Level::Debug) && method != "Fetch.fulfillRequest" {
            log!(Level::Debug, "cdp > {id} {method}{}", session.map(|s| format!(" [{}]", short(s))).unwrap_or_default());
        }
        match self.out.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            Some(tx) => tx.send(bytes).is_ok(),
            None => false,
        }
    }

    /// Close Chrome's command input after what is queued: Chrome then
    /// exits by itself. The end of its output that follows is expected.
    pub fn close_input(&self) {
        self.closing.store(true, Ordering::SeqCst);
        self.out.lock().unwrap_or_else(|e| e.into_inner()).take();
    }

    /// Chrome's last stderr lines, once its stderr ended or `wait` passed.
    pub fn stderr_tail(&self, wait: Duration) -> Vec<String> {
        let end = Instant::now() + wait;
        let (m, cv) = &*self.tail;
        let mut g = m.lock().unwrap_or_else(|e| e.into_inner());
        while !g.1 {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            g = cv.wait_timeout(g, left).unwrap_or_else(|e| e.into_inner()).0;
        }
        g.0.iter().cloned().collect()
    }

    /// Whether [`Pipe::close_input`] was called.
    pub fn closing(&self) -> bool {
        self.closing.load(Ordering::SeqCst)
    }

    /// Wait at most `d` for Chrome to exit, leaving it unreaped (so its
    /// pid, and the id of its process group, stay taken); true when it
    /// exited.
    pub fn wait_exit(&self, d: Duration) -> bool {
        let end = Instant::now() + d;
        let g = self.child.lock().unwrap_or_else(|e| e.into_inner());
        if g.is_none() {
            return true;
        }
        loop {
            if exited_unreaped(self.pid) {
                return true;
            }
            if Instant::now() >= end {
                return false;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// SIGKILL Chrome's process group (Chrome and every helper process it
    /// started), without waiting. Done only while Chrome is still this
    /// helper's unreaped child, so the group id is its own.
    pub fn kill_group(&self) {
        let g = self.child.lock().unwrap_or_else(|e| e.into_inner());
        if g.is_some() {
            // SAFETY: a signal to the group Chrome leads; Chrome is
            // unreaped, so no other group can have this id.
            unsafe { libc::kill(-self.pid, libc::SIGKILL) };
        }
    }

    /// Wait at most `wait` for Chrome to end, signal its group once more
    /// (a process a member was forking as the first signal went out can
    /// miss it; Chrome is still unreaped, so the id is still its group's),
    /// and reap it: its exit status, or `None` while it still runs (it is
    /// then the system's to reap once this helper exits).
    pub fn reap(&self, wait: Duration) -> Option<ExitStatus> {
        let mut g = self.child.lock().unwrap_or_else(|e| e.into_inner());
        g.as_ref()?;
        let end = Instant::now() + wait;
        while !exited_unreaped(self.pid) {
            if Instant::now() >= end {
                return None;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        // SAFETY: as above.
        unsafe { libc::kill(-self.pid, libc::SIGKILL) };
        g.take()?.wait().ok()
    }

    /// [`Pipe::kill_group`], then [`Pipe::reap`] within a second.
    pub fn kill(&self) -> Option<ExitStatus> {
        self.kill_group();
        self.reap(Duration::from_secs(1))
    }
}

/// Whether child `pid` has exited, leaving it unreaped (or it is gone).
fn exited_unreaped(pid: i32) -> bool {
    // SAFETY: waitid into a zeroed siginfo; WNOWAIT leaves the child as it
    // is.
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOHANG | libc::WNOWAIT) };
    if rc != 0 {
        // ECHILD: not a child any more (reaped).
        return true;
    }
    si_pid(&info) != 0
}

#[cfg(target_os = "linux")]
fn si_pid(i: &libc::siginfo_t) -> libc::pid_t {
    // SAFETY: waitid filled in a child's state change (or zeroes).
    unsafe { i.si_pid() }
}

#[cfg(not(target_os = "linux"))]
fn si_pid(i: &libc::siginfo_t) -> libc::pid_t {
    i.si_pid
}

/// The first characters of a session or target id, for the log.
pub fn short(id: &str) -> &str {
    id.get(..8).unwrap_or(id)
}

fn writer(fd: OwnedFd, rx: mpsc::Receiver<Vec<u8>>) {
    let mut f = std::fs::File::from(fd);
    for m in rx {
        if let Err(e) = f.write_all(&m) {
            log!(Level::Warn, "writing to Chrome failed: {e}");
            return;
        }
    }
    // Every sender is gone: closing `f` is Chrome's end of input.
}

fn reader(pipe: Arc<Pipe>, fd: OwnedFd, mut handler: Handler) {
    let mut f = std::fs::File::from(fd);
    let mut buf: Vec<u8> = Vec::with_capacity(1 << 16);
    let mut chunk = vec![0u8; 1 << 16];
    let why = loop {
        match f.read(&mut chunk) {
            Ok(0) => break "Chrome closed its DevTools pipe".to_string(),
            Ok(n) => {
                let start = buf.len();
                buf.extend_from_slice(&chunk[..n]);
                // Split on NUL, scanning only the new bytes.
                let mut from = 0;
                let mut scan = start;
                while let Some(i) = buf[scan..].iter().position(|&b| b == 0) {
                    let end = scan + i;
                    match Incoming::parse(&buf[from..end]) {
                        Ok(m) => handler(&pipe, Event::Msg(m)),
                        Err(e) => log!(Level::Warn, "a message from Chrome is {e}; dropped"),
                    }
                    from = end + 1;
                    scan = from;
                }
                if from > 0 {
                    buf.drain(..from);
                }
                // A large message (a screenshot) arrives in many chunks:
                // read bigger ones while it grows.
                if buf.len() > chunk.len() && chunk.len() < (1 << 22) {
                    chunk.resize(chunk.len() * 2, 0);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => break format!("reading Chrome's DevTools pipe failed: {e}"),
        }
    };
    handler(&pipe, Event::End(why));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_and_events_parse_with_their_session() {
        let r = Incoming::parse(br#"{"id":7,"result":{"targetId":"T1"},"sessionId":"S1"}"#).unwrap();
        assert_eq!((r.id, r.method.as_deref(), r.session.as_deref()), (Some(7), None, Some("S1")));
        assert_eq!(r.body["targetId"], "T1");
        let e = Incoming::parse(br#"{"method":"Page.loadEventFired","params":{"timestamp":1.5}}"#).unwrap();
        assert_eq!((e.id, e.method.as_deref(), e.session), (None, Some("Page.loadEventFired"), None));
        assert_eq!(e.body["timestamp"], 1.5);
        let f = Incoming::parse(br#"{"id":9,"error":{"code":-32000,"message":"No target"}}"#).unwrap();
        assert_eq!(f.error.as_deref(), Some("No target"));
        assert!(Incoming::parse(b"[1]").is_err());
        assert!(Incoming::parse(br#"{"x":1}"#).is_err());
        assert!(Incoming::parse(b"{").is_err());
    }

    #[test]
    fn a_child_gets_both_pipe_ends_on_3_and_4() {
        // /bin/sh stands in for Chrome: it copies fd 3 to fd 4 with each
        // newline made a NUL, which proves both ends arrived inheritable,
        // and it ends when its input does.
        let (tx, rx) = mpsc::channel::<String>();
        let handler: Handler = Box::new(move |_, ev| {
            let _ = tx.send(match ev {
                Event::Msg(m) => format!("msg {:?} {}", m.id, m.body),
                Event::End(why) => format!("end {why}"),
            });
        });
        let args = vec!["-c".to_string(), "tr '\\n' '\\000' <&3 >&4".to_string()];
        let p = Pipe::spawn(Path::new("/bin/sh"), &args, &[], handler).expect("spawn /bin/sh");
        // `send` writes a NUL-ended command; the newline-ended raw line
        // that follows becomes a NUL-ended message too.
        assert!(p.send(1, "Browser.getVersion", serde_json::json!({}), None));
        let raw = p.out.lock().unwrap().as_ref().unwrap().clone();
        raw.send(b"{\"id\":2,\"result\":{\"ok\":true}}\n".to_vec()).unwrap();
        drop(raw);
        p.close_input();
        assert!(!p.send(3, "Browser.close", serde_json::json!({}), None), "no send after close_input");
        // The echoed command (its params as the body), then the raw reply.
        let a = rx.recv_timeout(Duration::from_secs(5)).expect("a first message");
        assert_eq!(a, "msg Some(1) {}");
        let b = rx.recv_timeout(Duration::from_secs(5)).expect("a second message");
        assert_eq!(b, "msg Some(2) {\"ok\":true}");
        let end = rx.recv_timeout(Duration::from_secs(5)).expect("the end");
        assert!(end.starts_with("end "), "{end}");
        assert!(p.closing());
        assert!(p.wait_exit(Duration::from_secs(5)), "the child exited");
        assert!(p.kill().is_some_and(|s| s.success()), "reaped with its own exit status");
    }

    #[test]
    fn kill_ends_the_whole_process_group() {
        // The child leads its own group; the process it starts (capped at
        // 30 s whatever happens) joins it, and the child says so on fd 4
        // once it is started.
        let args = vec!["-c".to_string(), "perl -e 'alarm 30; sleep 30' & printf '{\"id\":1,\"result\":{}}\\000' >&4; wait".to_string()];
        let (tx, rx) = mpsc::channel::<()>();
        let tx = Mutex::new(tx);
        let handler: Handler = Box::new(move |_, ev| {
            if let Event::Msg(_) = ev {
                let _ = tx.lock().unwrap().send(());
            }
        });
        let p = Pipe::spawn(Path::new("/bin/sh"), &args, &[], handler).expect("spawn");
        // SAFETY: getpgid only reads.
        assert_eq!(unsafe { libc::getpgid(p.pid) }, p.pid, "the child leads its own process group");
        rx.recv_timeout(Duration::from_secs(10)).expect("the child started its own child");
        assert!(!p.wait_exit(Duration::from_millis(50)), "it runs");
        let st = p.kill().expect("reaped");
        assert!(!st.success(), "killed: {st}");
        assert!(p.kill().is_none(), "reaped once");
        // Nothing of the group is left once the system reaps the orphan.
        let end = Instant::now() + Duration::from_secs(5);
        // SAFETY: signal 0 to a group only checks that it has members.
        while unsafe { libc::kill(-p.pid, 0) } == 0 && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(10));
        }
        // SAFETY: as above.
        assert_ne!(unsafe { libc::kill(-p.pid, 0) }, 0, "the group has no member left");
    }

    #[test]
    fn chromes_stderr_is_kept_and_its_last_words_found() {
        // /bin/sh stands in for a Chrome that dies at start: eight lines on
        // stderr, a fatal one among the last six, then its exit.
        let script = "for i in 1 2 3; do echo early $i >&2; done; \
            echo '[1:1:FATAL:zygote_host_impl_linux.cc(128)] No usable sandbox!' >&2; \
            echo '#0 0x5555 (frame)' >&2; echo '' >&2; echo 'late 1' >&2; echo 'late 2' >&2; exit 5";
        let args = vec!["-c".to_string(), script.to_string()];
        let handler: Handler = Box::new(|_, _| {});
        let p = Pipe::spawn(Path::new("/bin/sh"), &args, &[], handler).expect("spawn /bin/sh");
        let tail = p.stderr_tail(Duration::from_secs(5));
        assert_eq!(tail.len(), 6, "{tail:?}");
        assert_eq!(tail.last().map(String::as_str), Some("late 2"));
        assert!(tail.iter().all(|l| !l.starts_with("early 1")), "only the last six: {tail:?}");
        assert_eq!(last_words(&tail).as_deref(), Some("[1:1:FATAL:zygote_host_impl_linux.cc(128)] No usable sandbox!"));
        assert_eq!(last_words(&["a".into(), "  ".into(), "b".into(), "".into()]).as_deref(), Some("b"));
        assert_eq!(last_words(&[]), None);
        assert!(p.wait_exit(Duration::from_secs(5)));
        p.kill();
    }
}
