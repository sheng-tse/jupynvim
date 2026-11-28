//! Starting and reaping the web helper.
//!
//! The helper is started with `posix_spawn` (no fork of Neovim's whole
//! address space, and nothing runs in the child before `exec`), so it
//! inherits nothing of Neovim's but what is given: its end of the socket
//! pair as fd 3, `/dev/null` as stdin and stdout, the log file (opened
//! here first, so a log that cannot be opened is told apart from a helper
//! that cannot start; appended, created private to the user; its
//! directory must exist) or `/dev/null` as stderr, an empty signal mask,
//! every catchable signal at its default disposition, and a process group
//! of its own, so a Ctrl-C in the terminal never reaches it. On macOS `POSIX_SPAWN_CLOEXEC_DEFAULT`
//! closes every other descriptor in the child; elsewhere every descriptor
//! the library makes is close-on-exec and the helper closes everything
//! above 3 first thing.
//!
//! Signals go to the helper's pid only, never to a group, and only while
//! it is not yet reaped (the web client keeps that order).

use std::ffi::{c_char, CStr, CString};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::ptr::null_mut;
use std::time::{Duration, Instant};

use super::proto;

/// A started helper: its pid and the library's end of the socket pair
/// (close-on-exec, and `SO_NOSIGPIPE` on Apple platforms).
pub struct Child {
    pub pid: i32,
    pub sock: OwnedFd,
}

/// Start `helper --serve` with this process's environment as it is now;
/// `log` is the file stderr appends to.
pub fn spawn_helper(helper: &CStr, log: Option<&CStr>) -> io::Result<Child> {
    spawn(&[helper, c"--serve"], log)
}

/// Start `argv` with this process's environment as it is now.
pub fn spawn(argv: &[&CStr], log: Option<&CStr>) -> io::Result<Child> {
    spawn_env(argv, log, &environment())
}

/// This process's environment as `KEY=VALUE` strings, read through the
/// standard library's lock. The web client reads it on the thread that
/// changes the environment (Neovim's main thread, in `jnv_web_config`), so
/// a spawn on another thread never reads the environment while it changes.
pub fn environment() -> Vec<CString> {
    std::env::vars_os()
        .filter_map(|(k, v)| {
            let mut s = k.as_bytes().to_vec();
            s.push(b'=');
            s.extend_from_slice(v.as_bytes());
            CString::new(s).ok()
        })
        .collect()
}

/// A posix_spawn family status as a result (they return the error number
/// instead of setting errno).
fn check(rc: libc::c_int) -> io::Result<()> {
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(rc))
    }
}

/// Open `log` for a helper's stderr: write only, appended, created with
/// mode 0600, close-on-exec in this process. Its directory must exist.
pub fn open_log(log: &CStr) -> io::Result<OwnedFd> {
    let flags = libc::O_WRONLY | libc::O_APPEND | libc::O_CREAT | libc::O_CLOEXEC;
    // SAFETY: open of a NUL-terminated path; the result is checked.
    let fd = unsafe { libc::open(log.as_ptr(), flags, 0o600 as libc::c_uint) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: just opened, owned by nobody else.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Start `argv[0]` with arguments `argv` and environment `env`: a new
/// socket pair's child end on fd 3, `/dev/null` on 0 and 1, `log` (or
/// `/dev/null`) appended on 2, and the rest as the module says. A log that
/// cannot be opened fails with an error that names it.
pub fn spawn_env(argv: &[&CStr], log: Option<&CStr>, env: &[CString]) -> io::Result<Child> {
    let errlog = match log {
        Some(l) => Some(open_log(l).map_err(|e| io::Error::new(e.kind(), format!("cannot open the log {}: {e}", l.to_string_lossy())))?),
        None => None,
    };
    spawn_fds(argv, errlog, env)
}

/// A descriptor of 4 or above for `fd` (itself when it is one): the file
/// actions write 0 to 3, and a dup2 of a descriptor onto itself keeps its
/// close-on-exec flag on some systems.
fn above_3(fd: OwnedFd) -> io::Result<OwnedFd> {
    if fd.as_raw_fd() > 3 {
        return Ok(fd);
    }
    // SAFETY: fcntl on a valid descriptor; the result is a new one.
    let new = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 10) };
    if new < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: just created, owned by nobody else.
    Ok(unsafe { OwnedFd::from_raw_fd(new) })
}

/// [`spawn_env`] with stderr given as a descriptor (`None`: `/dev/null`),
/// which is closed here once the child has its copy.
pub fn spawn_fds(argv: &[&CStr], stderr: Option<OwnedFd>, env: &[CString]) -> io::Result<Child> {
    if argv.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "spawn needs a program"));
    }
    let stderr = stderr.map(above_3).transpose()?;
    let (mine, theirs) = proto::socketpair_cloexec()?;
    let theirs = above_3(theirs)?;
    let mut argp: Vec<*mut c_char> = argv.iter().map(|a| a.as_ptr() as *mut c_char).collect();
    argp.push(null_mut());
    let mut envp: Vec<*mut c_char> = env.iter().map(|e| e.as_ptr() as *mut c_char).collect();
    envp.push(null_mut());
    let mut pid: libc::pid_t = 0;
    // SAFETY: both structures are initialized before use and destroyed on
    // every path; every pointer passed (paths, argv, envp, the sets)
    // outlives the posix_spawn call.
    unsafe {
        let mut fa: libc::posix_spawn_file_actions_t = std::mem::zeroed();
        check(libc::posix_spawn_file_actions_init(&mut fa))?;
        let mut at: libc::posix_spawnattr_t = std::mem::zeroed();
        if let Err(e) = check(libc::posix_spawnattr_init(&mut at)) {
            libc::posix_spawn_file_actions_destroy(&mut fa);
            return Err(e);
        }
        let r = (|| -> io::Result<()> {
            check(libc::posix_spawn_file_actions_adddup2(&mut fa, theirs.as_raw_fd(), 3))?;
            check(libc::posix_spawn_file_actions_addopen(&mut fa, 0, c"/dev/null".as_ptr(), libc::O_RDONLY, 0))?;
            check(libc::posix_spawn_file_actions_addopen(&mut fa, 1, c"/dev/null".as_ptr(), libc::O_WRONLY, 0))?;
            match &stderr {
                Some(fd) => check(libc::posix_spawn_file_actions_adddup2(&mut fa, fd.as_raw_fd(), 2))?,
                None => check(libc::posix_spawn_file_actions_addopen(&mut fa, 2, c"/dev/null".as_ptr(), libc::O_WRONLY, 0))?,
            }
            let mut none: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut none);
            check(libc::posix_spawnattr_setsigmask(&mut at, &none))?;
            let mut all: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut all);
            for sig in 1..32 {
                if sig != libc::SIGKILL && sig != libc::SIGSTOP {
                    libc::sigaddset(&mut all, sig);
                }
            }
            check(libc::posix_spawnattr_setsigdefault(&mut at, &all))?;
            check(libc::posix_spawnattr_setpgroup(&mut at, 0))?;
            #[allow(unused_mut)]
            let mut flags = libc::POSIX_SPAWN_SETSIGMASK | libc::POSIX_SPAWN_SETSIGDEF | libc::POSIX_SPAWN_SETPGROUP;
            #[cfg(target_vendor = "apple")]
            {
                flags |= libc::POSIX_SPAWN_CLOEXEC_DEFAULT;
            }
            check(libc::posix_spawnattr_setflags(&mut at, flags as libc::c_short))?;
            check(libc::posix_spawn(&mut pid, argp[0], &fa, &at, argp.as_ptr(), envp.as_ptr()))
        })();
        libc::posix_spawnattr_destroy(&mut at);
        libc::posix_spawn_file_actions_destroy(&mut fa);
        r?;
    }
    // The child has its copies on fds 3 and 2; ours close here.
    drop(theirs);
    drop(stderr);
    Ok(Child { pid, sock: mine })
}

/// The raw wait status of `pid` if it has ended (it is reaped now),
/// `Ok(None)` while it runs, an error (`ECHILD`) when it is not a child of
/// this process (already reaped).
pub fn try_reap(pid: i32) -> io::Result<Option<i32>> {
    let mut st: libc::c_int = 0;
    loop {
        // SAFETY: waitpid on one pid with a status out-pointer.
        let r = unsafe { libc::waitpid(pid, &mut st, libc::WNOHANG) };
        if r == pid {
            return Ok(Some(st));
        }
        if r == 0 {
            return Ok(None);
        }
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

/// Wait up to `wait_ms` for `pid` to end, then SIGKILL it by pid and wait
/// for it. The raw wait status, or `None` when it is not a child of this
/// process. Only for a caller that alone signals and reaps `pid`.
pub fn reap(pid: i32, wait_ms: u64) -> Option<i32> {
    let start = Instant::now();
    let limit = Duration::from_millis(wait_ms);
    loop {
        match try_reap(pid) {
            Ok(Some(st)) => return Some(st),
            Err(_) => return None,
            Ok(None) => {}
        }
        if start.elapsed() >= limit {
            break;
        }
        std::thread::sleep(step(start.elapsed()));
    }
    kill(pid, libc::SIGKILL);
    let mut st: libc::c_int = 0;
    loop {
        // SAFETY: as in try_reap, blocking: SIGKILL ends the child.
        let r = unsafe { libc::waitpid(pid, &mut st, 0) };
        if r == pid {
            return Some(st);
        }
        if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
            return None;
        }
    }
}

/// How long to sleep between two looks at a child that has not ended,
/// `waited` after the first: 1 ms at first (a helper told to go usually
/// has gone), then 10 ms, then 200 ms.
pub fn step(waited: Duration) -> Duration {
    if waited < Duration::from_millis(20) {
        Duration::from_millis(1)
    } else if waited < Duration::from_secs(5) {
        Duration::from_millis(10)
    } else {
        Duration::from_millis(200)
    }
}

/// Send `sig` to `pid`, by pid only: never to a group (a pid of 0 or below
/// is refused, since kill would take it as one).
pub fn kill(pid: i32, sig: i32) {
    if pid > 0 {
        // SAFETY: kill of one positive pid.
        unsafe { libc::kill(pid, sig) };
    }
}

/// A raw wait status in words: `exited with status N` or `was killed by
/// signal N`.
pub fn describe_status(st: i32) -> String {
    if libc::WIFEXITED(st) {
        format!("exited with status {}", libc::WEXITSTATUS(st))
    } else if libc::WIFSIGNALED(st) {
        format!("was killed by signal {}", libc::WTERMSIG(st))
    } else {
        format!("ended (wait status {st:#x})")
    }
}

// The tests of this module start processes, so they are in the web
// package's `tests/client.rs` (module `spawn`), not here: no unit test of
// the library starts a process (see `tests/source_rules.rs`).
