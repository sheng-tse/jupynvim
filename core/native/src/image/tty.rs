//! The size of the terminal a process is attached to, in cells and pixels:
//! `(rows, cols, xpixel, ypixel)` as `TIOCGWINSZ` answers. Neovim's TUI
//! swallows the terminal's own answer to a size query, so the pty is asked
//! directly (the pty's pixel size is what tmux, ssh and a relay set).
//!
//! macOS: `proc_pidinfo(PROC_PIDTBSDINFO)` names the controlling terminal
//! device (`e_tdev`), `devname_r` its node, which is opened without becoming
//! a controlling terminal. Linux: the target of `/proc/<pid>/fd/1`, `0` or
//! `2` that is a terminal.

use super::wire::err;
use crate::runtime::jobs::JobErr;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Winsize {
    pub rows: u16,
    pub cols: u16,
    pub xpixel: u16,
    pub ypixel: u16,
}

fn winsize_of_path(path: &std::ffi::CStr) -> Option<Winsize> {
    // SAFETY: a valid C string; the descriptor is closed below.
    let fd = unsafe { libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_NOCTTY | libc::O_NONBLOCK | libc::O_CLOEXEC) };
    if fd < 0 {
        return None;
    }
    // SAFETY: fd is open; ws is a plain struct the call fills.
    let w = unsafe {
        let mut ws: libc::winsize = std::mem::zeroed();
        let r = libc::ioctl(fd, libc::TIOCGWINSZ as _, &mut ws);
        libc::close(fd);
        if r != 0 {
            return None;
        }
        ws
    };
    Some(Winsize { rows: w.ws_row, cols: w.ws_col, xpixel: w.ws_xpixel, ypixel: w.ws_ypixel })
}

#[cfg(target_os = "macos")]
extern "C" {
    fn devname_r(dev: libc::dev_t, mode: libc::mode_t, buf: *mut libc::c_char, len: libc::c_int) -> *mut libc::c_char;
}

/// Why a process could not be looked at: it does not exist, or it belongs
/// to another user (the system refuses to describe it).
fn unreadable(pid: u32) -> Result<Winsize, JobErr> {
    // SAFETY: signal 0 only checks; pid is a positive pid_t (checked by the callers).
    let r = unsafe { libc::kill(pid as libc::pid_t, 0) };
    let e = std::io::Error::last_os_error().raw_os_error();
    if e == Some(libc::EPERM) && r != 0 {
        err(format!("TTY_SIZE: process {pid} cannot be read (permission denied)"))
    } else if r == 0 {
        err(format!("TTY_SIZE: process {pid} cannot be read"))
    } else {
        err(format!("TTY_SIZE: no process {pid}"))
    }
}

/// Pids that name one process: 1 to the largest pid_t (0 and negative
/// values would name a process group).
fn check_pid(pid: u32) -> Result<(), JobErr> {
    if pid == 0 || pid > i32::MAX as u32 {
        return err(format!("TTY_SIZE: no process {pid}"));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
pub fn tty_size(pid: u32) -> Result<Winsize, JobErr> {
    check_pid(pid)?;
    // SAFETY: proc_bsdinfo is plain data; the call writes at most its size.
    let (n, info) = unsafe {
        let mut info: libc::proc_bsdinfo = std::mem::zeroed();
        let n = libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDTBSDINFO,
            0,
            &mut info as *mut _ as *mut libc::c_void,
            std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int,
        );
        (n, info)
    };
    if n <= 0 {
        return unreadable(pid);
    }
    if info.e_tdev == u32::MAX {
        return err(format!("TTY_SIZE: process {pid} has no terminal"));
    }
    let mut buf = [0 as libc::c_char; 64];
    // SAFETY: buf is 64 bytes and devname_r writes a NUL-terminated name into it.
    let p = unsafe { devname_r(info.e_tdev as libc::dev_t, libc::S_IFCHR, buf.as_mut_ptr(), buf.len() as libc::c_int) };
    if p.is_null() {
        return err(format!("TTY_SIZE: process {pid} has a terminal with no name"));
    }
    // SAFETY: NUL-terminated by devname_r.
    let name = unsafe { std::ffi::CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().into_owned();
    let path = std::ffi::CString::new(format!("/dev/{name}")).map_err(|_| JobErr::Err("TTY_SIZE: bad device name".into()))?;
    match winsize_of_path(&path) {
        Some(w) => Ok(w),
        None => err(format!("TTY_SIZE: cannot read the size of /dev/{name}")),
    }
}

#[cfg(not(target_os = "macos"))]
pub fn tty_size(pid: u32) -> Result<Winsize, JobErr> {
    check_pid(pid)?;
    if !std::path::Path::new(&format!("/proc/{pid}")).exists() {
        return err(format!("TTY_SIZE: no process {pid}"));
    }
    let mut saw_tty = false;
    let mut denied = false;
    for fd in [1, 0, 2] {
        let target = match std::fs::read_link(format!("/proc/{pid}/fd/{fd}")) {
            Ok(t) => t,
            Err(e) => {
                denied |= e.kind() == std::io::ErrorKind::PermissionDenied;
                continue;
            }
        };
        let t = target.to_string_lossy();
        if !(t.starts_with("/dev/pts/") || t.starts_with("/dev/tty") || t.starts_with("/dev/pty")) {
            continue;
        }
        saw_tty = true;
        let Ok(c) = std::ffi::CString::new(t.as_bytes()) else { continue };
        if let Some(w) = winsize_of_path(&c) {
            return Ok(w);
        }
    }
    if saw_tty {
        return err(format!("TTY_SIZE: cannot read the size of the terminal of process {pid}"));
    }
    if denied {
        return unreadable(pid);
    }
    err(format!("TTY_SIZE: process {pid} has no terminal"))
}
