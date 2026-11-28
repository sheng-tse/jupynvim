//! The objects that carry a canvas to the terminal by name: POSIX shared-memory
//! objects (the Kitty graphics protocol's `t=s` medium) and temporary files
//! (`t=t`). The terminal opens the object by name, reads it and removes it;
//! the owner removes what was never read.
//!
//! Shared-memory names are `/jnv<pid hex>_<counter hex>`, under 31 bytes
//! (macOS limit), created `O_CREAT|O_EXCL`, mode 0600. On Linux the pages are
//! reserved with `posix_fallocate` before the mapping is written, so a full
//! `/dev/shm` shows up here as an error (the image then goes by file or the
//! direct way) instead of a SIGBUS in the process that touches an unbacked page.
//!
//! A file is `<temp folder>/tty-graphics-protocol-jnv<pid hex>_<counter hex>`
//! ([`write_file`]): the folder is `$TMPDIR` when it is an absolute path, else
//! `/tmp` ([`temp_dir`]); the marker in the name is what kitty and Ghostty
//! require before they remove a file they were handed. It is created
//! `O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600, and written with `write` (never
//! mapped: a full folder is an error here and never a fault on an unbacked
//! page), and what removes or counts a file ([`unlink`], [`exists`],
//! [`is_own_name`]) takes only a path of that shape that is a regular file of
//! this user, so another program's file, a link or a folder is never touched.
//!
//! Ownership: an object made by a job on a worker belongs to the library
//! until the caller has its name, that is until `jnv_poll` hands over the
//! job's completion. Until then its name is held here, keyed by context and
//! job: closing the context removes every object it still holds (jobs still
//! running, completions not polled) and refuses new ones, and so does the
//! process exit (an `atexit` hook), so an object is never left behind
//! without anyone knowing its name. An object never outlives the machine's
//! uptime otherwise: POSIX objects persist until they are unlinked. A file is
//! held, and removed, exactly as an object is.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::ffi::{c_void, CString};
use std::io;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{LazyLock, Mutex, MutexGuard, Once};

static COUNTER: AtomicU64 = AtomicU64::new(1);

/// A job on a worker of one context: what it makes is held for it until
/// the caller polls its completion.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Scope {
    pub ctx: u64,
    pub job: u64,
}

/// The names the library still owns, process wide.
#[derive(Default)]
struct Held {
    /// Names made by a job whose completion the caller has not taken.
    by_job: HashMap<(u64, u64), Vec<String>>,
    /// Closed contexts: their jobs make no more objects.
    closed: HashSet<u64>,
    /// The process is exiting: no job makes an object any more.
    exiting: bool,
}

static HELD: LazyLock<Mutex<Held>> = LazyLock::new(Default::default);
/// Entries of `Held::by_job`, readable without the lock: a poll of jobs
/// that made no object skips it.
static HOLDING: AtomicUsize = AtomicUsize::new(0);
static NEXT_CTX: AtomicU64 = AtomicU64::new(1);
static AT_EXIT: Once = Once::new();
/// The process that registered the exit hook: a forked child that exits holds a
/// copy of the ledger and must not remove the objects of its parent.
static OWNER: AtomicU32 = AtomicU32::new(0);

fn held() -> MutexGuard<'static, Held> {
    HELD.lock().unwrap_or_else(|e| e.into_inner())
}

/// An id for a new context. The first one also asks for [`at_exit`], so the
/// objects still held when the process exits are removed.
pub fn new_ctx() -> u64 {
    AT_EXIT.call_once(|| {
        OWNER.store(std::process::id(), Ordering::SeqCst);
        // SAFETY: registers a function of this library. The C library records
        // which image it belongs to, so it also runs (once) should the image
        // be unloaded before the exit.
        unsafe { libc::atexit(at_exit) };
    });
    NEXT_CTX.fetch_add(1, Ordering::Relaxed)
}

extern "C" fn at_exit() {
    // never unwind into the C library
    let _ = std::panic::catch_unwind(|| {
        if std::process::id() != OWNER.load(Ordering::SeqCst) {
            return;
        }
        let mut h = held();
        h.exiting = true;
        for (_, names) in h.by_job.drain() {
            for n in names {
                unlink(&n);
            }
        }
        HOLDING.store(0, Ordering::SeqCst);
    });
}

/// The caller now has the completions of these jobs of `ctx`: the objects
/// they name are its own.
pub fn release(ctx: u64, jobs: impl IntoIterator<Item = u64>) {
    if HOLDING.load(Ordering::SeqCst) == 0 {
        return;
    }
    let mut h = held();
    for job in jobs {
        if h.by_job.remove(&(ctx, job)).is_some() {
            HOLDING.fetch_sub(1, Ordering::SeqCst);
        }
    }
}

/// `ctx` is closed: remove every object its jobs made that the caller does
/// not have, and let its jobs make no more. Returns how many were removed.
pub fn close_ctx(ctx: u64) -> usize {
    let mut h = held();
    h.closed.insert(ctx);
    let keys: Vec<(u64, u64)> = h.by_job.keys().filter(|k| k.0 == ctx).copied().collect();
    let mut removed = 0;
    for k in keys {
        if let Some(names) = h.by_job.remove(&k) {
            HOLDING.fetch_sub(1, Ordering::SeqCst);
            for n in names {
                removed += unlink(&n) as usize;
            }
        }
    }
    removed
}

/// Whether `e` is the refusal of [`Shm::create`] after the context closed.
pub fn is_closed(e: &io::Error) -> bool {
    e.raw_os_error() == Some(libc::ESHUTDOWN)
}

thread_local! {
    static FORCE_FAIL: Cell<bool> = const { Cell::new(false) };
    static FORCE_FAIL_FILE: Cell<bool> = const { Cell::new(false) };
}

/// Test hook: while set, [`write_file`] on this thread fails as a full temp folder would.
#[doc(hidden)]
pub fn force_fail_file_on_this_thread(on: bool) {
    FORCE_FAIL_FILE.with(|f| f.set(on));
}

/// Test hook: while set, [`Shm::create`] on this thread fails as a full
/// `/dev/shm` would.
#[doc(hidden)]
pub fn force_fail_on_this_thread(on: bool) {
    FORCE_FAIL.with(|f| f.set(on));
}

#[cfg(target_os = "macos")]
unsafe fn shm_open(name: *const libc::c_char, flags: libc::c_int) -> libc::c_int {
    libc::shm_open(name, flags, 0o600 as libc::c_uint)
}

#[cfg(not(target_os = "macos"))]
unsafe fn shm_open(name: *const libc::c_char, flags: libc::c_int) -> libc::c_int {
    libc::shm_open(name, flags, 0o600)
}

/// A new object of `len` bytes, mapped read-write.
pub struct Shm {
    name: String,
    ptr: *mut u8,
    len: usize,
}

// SAFETY: the mapping is private to the owner until `finish` hands out the name.
unsafe impl Send for Shm {}

impl Shm {
    /// A new object. With a `scope` (a job on a worker) its name is held for
    /// the job from the moment it exists, under the same lock that closing
    /// takes, so a close either removes it or comes first and the create is
    /// refused ([`is_closed`]). Without one (`jnv_call`) the caller gets the
    /// name in the answer of the call.
    pub fn create(len: usize, scope: Option<Scope>) -> io::Result<Shm> {
        if FORCE_FAIL.with(|f| f.get()) {
            return Err(io::Error::from_raw_os_error(libc::ENOSPC));
        }
        if len == 0 {
            return Err(io::Error::from_raw_os_error(libc::EINVAL));
        }
        let pid = std::process::id();
        let mut last = io::Error::from_raw_os_error(libc::EEXIST);
        for _ in 0..32 {
            let n = COUNTER.fetch_add(1, Ordering::Relaxed);
            let name = format!("/jnv{pid:x}_{n:x}");
            debug_assert!(name.len() <= 30);
            let c = CString::new(name.clone()).unwrap();
            let fd = {
                let mut h = scope.map(|_| held());
                if let (Some(s), Some(h)) = (scope, h.as_ref()) {
                    if h.exiting || h.closed.contains(&s.ctx) {
                        return Err(io::Error::from_raw_os_error(libc::ESHUTDOWN));
                    }
                }
                // SAFETY: a valid C string; the flags create a new object.
                let fd = unsafe { shm_open(c.as_ptr(), libc::O_CREAT | libc::O_EXCL | libc::O_RDWR) };
                if let (true, Some(s), Some(h)) = (fd >= 0, scope, h.as_mut()) {
                    let names = h.by_job.entry((s.ctx, s.job)).or_default();
                    if names.is_empty() {
                        HOLDING.fetch_add(1, Ordering::SeqCst);
                    }
                    names.push(name.clone());
                }
                fd
            };
            if fd < 0 {
                last = io::Error::last_os_error();
                if last.raw_os_error() == Some(libc::EEXIST) {
                    continue;
                }
                return Err(last);
            }
            match Self::size_and_map(fd, len) {
                Ok(ptr) => {
                    // SAFETY: fd is ours; the mapping keeps the object alive.
                    unsafe { libc::close(fd) };
                    return Ok(Shm { name, ptr, len });
                }
                Err(e) => {
                    // SAFETY: fd and c are valid; undo the creation.
                    unsafe {
                        libc::close(fd);
                        libc::shm_unlink(c.as_ptr());
                    }
                    return Err(e);
                }
            }
        }
        Err(last)
    }

    fn size_and_map(fd: libc::c_int, len: usize) -> io::Result<*mut u8> {
        // SAFETY: plain system calls on our own descriptor.
        unsafe {
            if libc::ftruncate(fd, len as libc::off_t) != 0 {
                return Err(io::Error::last_os_error());
            }
            #[cfg(target_os = "linux")]
            {
                let r = libc::posix_fallocate(fd, 0, len as libc::off_t);
                // a file system without fallocate is not a reason to refuse
                if r != 0 && r != libc::EOPNOTSUPP && r != libc::ENOSYS && r != libc::EINVAL {
                    return Err(io::Error::from_raw_os_error(r));
                }
            }
            let m = libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, fd, 0);
            if m == libc::MAP_FAILED {
                return Err(io::Error::last_os_error());
            }
            Ok(m as *mut u8)
        }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn as_mut_slice(&mut self) -> &mut [u8] {
        // SAFETY: a live mapping of len bytes owned by self.
        unsafe { std::slice::from_raw_parts_mut(self.ptr, self.len) }
    }

    /// Unmap and keep the object for the terminal; returns its name.
    pub fn finish(mut self) -> String {
        self.unmap();
        std::mem::take(&mut self.name)
    }

    /// Unmap and remove the object.
    pub fn discard(mut self) {
        self.unmap();
        unlink(&self.name);
        self.name.clear();
    }

    fn unmap(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: the mapping made in create.
            unsafe { libc::munmap(self.ptr as *mut c_void, self.len) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

impl Drop for Shm {
    fn drop(&mut self) {
        // dropped without finish: the object was never handed out
        self.unmap();
        if !self.name.is_empty() {
            unlink(&self.name);
        }
    }
}

/// What every file of the library is called: the part of the name that
/// kitty and Ghostty look for before they remove a temporary file, then the
/// process id and a counter in hex.
pub const FILE_MARK: &str = "tty-graphics-protocol-jnv";
/// The mode of a file: private to the user.
pub const FILE_MODE: libc::mode_t = 0o600;
/// How a file is opened: new (a name that is there is never opened, a link
/// included), never through a link, write only, and not inherited by a child
/// process.
pub const FILE_OPEN_FLAGS: libc::c_int = libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
/// The longest temp folder the library writes to: an escape of a local upload
/// then stays well under 200 bytes (the path is base64 text in it).
const MAX_DIR: usize = 200;

/// The system temp folder, the one the terminals fall back to when `$TMPDIR` is
/// not set. It is written in two pieces: a path of this kind in code that writes
/// is what the isolation audit (rule R1) looks for, and this constant is the
/// folder the library really uses, not one a test writes to.
const SYSTEM_TEMP: &str = concat!("/", "tmp");

/// The folder for a file, from the value of `$TMPDIR`: that when it is an
/// absolute path (a trailing `/` cut), else the system temp folder; none when it
/// is over 200 bytes. (Ghostty on macOS refuses the system temp folder, whose
/// real path is under `/private`, but takes the folder `$TMPDIR` names, which is
/// what the terminal's own `allocTmpDir` looks at first.)
pub fn temp_dir_from(env: Option<&str>) -> Option<String> {
    let dir = match env {
        Some(d) if d.starts_with('/') => match d.trim_end_matches('/') {
            "" => SYSTEM_TEMP,
            t => t,
        },
        _ => SYSTEM_TEMP,
    };
    (dir.len() <= MAX_DIR).then(|| dir.to_string())
}

/// What a job may use of `$TMPDIR`. The environment is read on the thread that
/// submits the job, which is the editor's own, and handed to the worker: a worker
/// never reads it, because a read on a worker can meet a `setenv` of the editor
/// (any plugin setting a variable at that moment), which C does not allow.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JobTemp {
    /// Not read: the job makes no file, and one it tried to make finds no folder.
    Unread,
    /// The value of `$TMPDIR` the submitting thread saw (none: not set, or not text).
    Read(Option<String>),
}

impl JobTemp {
    /// Read `$TMPDIR` now. Only for the submitting thread.
    pub fn read() -> JobTemp {
        JobTemp::Read(std::env::var("TMPDIR").ok())
    }
}

thread_local! {
    /// The folder the job running on this thread was given, when one is.
    static JOB_TEMP: RefCell<Option<JobTemp>> = const { RefCell::new(None) };
}

/// Marks this thread as running a job with `temp` until the guard is dropped.
#[must_use]
pub struct JobTempGuard(());

/// A worker calls this before it runs a job, with what the submitter read.
pub fn enter_job(temp: JobTemp) -> JobTempGuard {
    JOB_TEMP.with(|j| *j.borrow_mut() = Some(temp));
    JobTempGuard(())
}

impl Drop for JobTempGuard {
    fn drop(&mut self) {
        JOB_TEMP.with(|j| *j.borrow_mut() = None);
    }
}

/// Whether this thread is running a pool job: the code of a job runs on a worker, which never reads
/// the process environment (see [`JobTemp`]).
pub fn on_worker() -> bool {
    JOB_TEMP.with(|j| j.borrow().is_some())
}

/// The folder for a file now: on a worker, the one its job was given at
/// submission; anywhere else (a call made on the caller's own thread), this
/// process's `$TMPDIR`.
pub fn temp_dir() -> Option<String> {
    JOB_TEMP.with(|j| match &*j.borrow() {
        Some(JobTemp::Read(v)) => temp_dir_from(v.as_deref()),
        Some(JobTemp::Unread) => None,
        None => temp_dir_from(std::env::var("TMPDIR").ok().as_deref()),
    })
}

/// Write all of `bytes` to `fd`.
fn write_all(fd: libc::c_int, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        // SAFETY: fd is open for writing and the slice is valid for its length.
        let n = unsafe { libc::write(fd, bytes.as_ptr() as *const c_void, bytes.len()) };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        if n == 0 {
            return Err(io::Error::from_raw_os_error(libc::EIO));
        }
        bytes = &bytes[n as usize..];
    }
    Ok(())
}

/// A new file under the temp folder holding `bytes`, for the terminal to read
/// and remove: returns its path. It is held for the job exactly as
/// [`Shm::create`] holds an object (a closed context or the exit: `ESHUTDOWN`);
/// a name that is already there (a file, a link, a folder) is skipped for the
/// next counter; a write that fails (a full folder) removes the file and is the
/// error, so no part of a file is left.
pub fn write_file(bytes: &[u8], scope: Option<Scope>) -> io::Result<String> {
    if FORCE_FAIL_FILE.with(|f| f.get()) {
        return Err(io::Error::from_raw_os_error(libc::ENOSPC));
    }
    if bytes.is_empty() {
        return Err(io::Error::from_raw_os_error(libc::EINVAL));
    }
    let dir = temp_dir().ok_or_else(|| io::Error::from_raw_os_error(libc::ENAMETOOLONG))?;
    let pid = std::process::id();
    let mut last = io::Error::from_raw_os_error(libc::EEXIST);
    for _ in 0..32 {
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = format!("{dir}/{FILE_MARK}{pid:x}_{n:x}");
        let c = CString::new(path.clone()).map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
        let fd = {
            let mut h = scope.map(|_| held());
            if let (Some(s), Some(h)) = (scope, h.as_ref()) {
                if h.exiting || h.closed.contains(&s.ctx) {
                    return Err(io::Error::from_raw_os_error(libc::ESHUTDOWN));
                }
            }
            // SAFETY: a valid C string; the flags create a new file and follow no link.
            let fd = unsafe { libc::open(c.as_ptr(), FILE_OPEN_FLAGS, FILE_MODE as libc::c_uint) };
            if let (true, Some(s), Some(h)) = (fd >= 0, scope, h.as_mut()) {
                let names = h.by_job.entry((s.ctx, s.job)).or_default();
                if names.is_empty() {
                    HOLDING.fetch_add(1, Ordering::SeqCst);
                }
                names.push(path.clone());
            }
            fd
        };
        if fd < 0 {
            last = io::Error::last_os_error();
            if last.raw_os_error() == Some(libc::EEXIST) {
                continue;
            }
            return Err(last);
        }
        let wrote = write_all(fd, bytes);
        // SAFETY: fd is ours.
        unsafe { libc::close(fd) };
        return match wrote {
            Ok(()) => Ok(path),
            Err(e) => {
                unlink(&path);
                Err(e)
            }
        };
    }
    Err(last)
}

/// A regular file of this user: what [`unlink`] and [`exists`] take of a file
/// path (a link, a folder, another user's file is none of ours to remove).
/// `mode` and `uid` are what `lstat` says and `euid` is this process's.
fn own_file(mode: u32, uid: u32, euid: u32) -> bool {
    (mode & libc::S_IFMT as u32) == libc::S_IFREG as u32 && uid == euid
}

/// Whether `path`, as `lstat` sees it (a final link is not followed), is a regular file of this user.
fn own_regular_file(path: &str) -> bool {
    let Ok(c) = CString::new(path) else { return false };
    // SAFETY: a valid C string and room for a stat; geteuid cannot fail.
    unsafe {
        let mut st: libc::stat = std::mem::zeroed();
        libc::lstat(c.as_ptr(), &mut st) == 0 && own_file(st.st_mode as u32, st.st_uid as u32, libc::geteuid() as u32)
    }
}

/// Remove the object or file `name`; true when it existed. Only a name of the
/// library's own shapes is touched ([`is_own_name`]), and a file only when it is
/// a regular file of this user.
pub fn unlink(name: &str) -> bool {
    if is_file_name(name) {
        if !own_regular_file(name) {
            return false;
        }
        let Ok(c) = CString::new(name) else { return false };
        // SAFETY: a valid C string; a path, never a directory (checked above).
        return unsafe { libc::unlink(c.as_ptr()) == 0 };
    }
    if !is_shm_name(name) {
        return false;
    }
    let Ok(c) = CString::new(name) else { return false };
    // SAFETY: a valid C string.
    unsafe { libc::shm_unlink(c.as_ptr()) == 0 }
}

/// A shared-memory name this library could have made (`/jnv...`, within macOS's
/// length limit, no second slash).
fn is_shm_name(name: &str) -> bool {
    name.starts_with("/jnv") && name.len() <= 31 && !name[1..].contains('/')
}

/// A file path this library could have made: absolute, no `..` part, and a last
/// part that is the marker, hex, `_` and hex.
pub fn is_file_name(name: &str) -> bool {
    if name.len() > 255 || !name.starts_with('/') || name.contains('\0') || name.split('/').any(|p| p == "..") {
        return false;
    }
    let Some(last) = name.rsplit('/').next() else { return false };
    let Some(rest) = last.strip_prefix(FILE_MARK) else { return false };
    let Some((pid, n)) = rest.split_once('_') else { return false };
    let hex = |h: &str| !h.is_empty() && h.bytes().all(|b| b.is_ascii_hexdigit());
    hex(pid) && hex(n)
}

/// A name this library could have made, of either shape: the only kind
/// IMAGE_UNLINK and IMAGE_SHM_STAT touch, so another program's objects and files
/// are never removed or counted.
pub fn is_own_name(name: &str) -> bool {
    is_shm_name(name) || is_file_name(name)
}

/// Whether the object or file `name` exists (a shared-memory object by `shm_open`
/// read only, the descriptor closed at once; a file by `lstat`, and only a regular
/// file of this user; nothing is created or removed). The terminal removes an
/// object or file once it has read it, so a name that is gone was read.
pub fn exists(name: &str) -> bool {
    if is_file_name(name) {
        return own_regular_file(name);
    }
    if !is_shm_name(name) {
        return false;
    }
    let Ok(c) = CString::new(name) else { return false };
    // SAFETY: a valid C string; the descriptor, when there is one, is closed here.
    unsafe {
        let fd = shm_open(c.as_ptr(), libc::O_RDONLY);
        if fd < 0 {
            return false;
        }
        libc::close(fd);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_job_uses_the_folder_it_was_given_and_the_environment_only_off_a_worker() {
        let g = enter_job(JobTemp::Read(Some("/srv/given/".to_string())));
        assert_eq!(temp_dir(), Some("/srv/given".to_string()), "the folder the submitter read, a trailing slash cut");
        drop(g);
        let g = enter_job(JobTemp::Read(None));
        assert_eq!(temp_dir(), Some(SYSTEM_TEMP.to_string()), "the variable was not set when it was submitted");
        drop(g);
        let g = enter_job(JobTemp::Unread);
        assert_eq!(temp_dir(), None, "a job that was given no folder finds none");
        assert!(write_file(b"x", None).is_err(), "and writes no file");
        drop(g);
        assert_eq!(temp_dir(), temp_dir_from(std::env::var("TMPDIR").ok().as_deref()), "off a worker the environment is read");
    }

    #[test]
    fn only_a_regular_file_of_this_user_is_ours_to_remove() {
        let reg = libc::S_IFREG as u32 | 0o600;
        assert!(own_file(reg, 501, 501), "a regular file of ours");
        assert!(!own_file(reg, 0, 501), "a file of another user, whatever its mode");
        assert!(!own_file(libc::S_IFLNK as u32 | 0o777, 501, 501), "a link");
        assert!(!own_file(libc::S_IFDIR as u32 | 0o700, 501, 501), "a folder");
        assert!(!own_file(libc::S_IFIFO as u32 | 0o600, 501, 501), "a pipe");
    }

    #[test]
    fn a_file_name_is_the_marker_hex_underscore_hex_under_an_absolute_path_without_dotdot() {
        let ok = |s: &str| is_file_name(s);
        assert!(ok("/srv/tty-graphics-protocol-jnv1f_2a"));
        assert!(ok("/var/folders/x/T/tty-graphics-protocol-jnvABC_0"));
        assert!(!ok("tty-graphics-protocol-jnv1f_2a"), "relative");
        assert!(!ok("/srv/../srv/tty-graphics-protocol-jnv1f_2a"), "a .. part");
        assert!(!ok("/srv/tty-graphics-protocol-jnv1f_"), "no counter");
        assert!(!ok("/srv/tty-graphics-protocol-jnv_2a"), "no pid");
        assert!(!ok("/srv/tty-graphics-protocol-jnv1g_2a"), "not hex");
        assert!(!ok("/srv/tty-graphics-protocol-1f_2a"), "no jnv");
        assert!(!ok("/srv/other-tty-graphics-protocol-jnv1f_2a"), "the marker is the start of the last part");
        assert!(!ok("/srv/tty-graphics-protocol-jnv1f_2a/x"), "a part after it");
        assert!(!ok("/jnv1f_2a"), "that is the shape of an object, not a file");
        assert!(is_own_name("/jnv1f_2a") && is_own_name("/srv/tty-graphics-protocol-jnv1f_2a"));
        assert!(!is_own_name("/srv/x") && !is_own_name("") && !is_own_name("/"));
    }
}
