//! One job in a process of its own.
//!
//! Reading and drawing an SVG runs code that no check made before it can
//! bound: an XML reader that expands entities, a selector matcher that
//! recurses once per sibling and backtracks through every ancestor, passes
//! that compare every element with every other, and a renderer whose cost has
//! more dimensions than any estimate knows of. The library runs inside
//! Neovim, so a stack overflow there ends the editor, a runaway allocation
//! gets it killed, and a job that never returns holds a worker and a core
//! until the editor exits. A limit that holds whatever the code does has to
//! sit around the whole job.
//!
//! [`run`] forks the calling worker. The child does the job and nothing else
//! and answers through a shared mapping: the pixels go straight into it, so
//! nothing is copied through a pipe. How far the child can go:
//! - its stack ends at the worker's guard page: a signal handler on a stack of
//!   its own turns the overflow into an exit code, before any crash report;
//! - its heap ends at [`MAX_HEAP`]: the counting allocator ends it there
//!   ([`budget::limit`]), on every system (macOS has no working `RLIMIT_AS`);
//! - its clock ends at [`MAX_TIME`]: the worker waits for it no longer, and
//!   kills it. `jnv_cancel` and `jnv_close` kill it too, so a stuck job can
//!   be stopped.
//!
//! Whatever ends the child, the worker answers a message and Neovim goes on.
//! Only SVG pays for this: about a millisecond, on a worker, also for a
//! Neovim that holds hundreds of megabytes.
//!
//! Forking a process that has other threads leaves only the calling thread in
//! the child, and any lock another thread held stays locked there: a `Once`
//! that another thread was running at that moment never ends in the child.
//! The child takes care not to need one: it runs only what `run` was given,
//! which is this library's own Rust on libc; the system allocator is the one
//! lock it shares, and glibc and macOS make that one safe across a fork.
//! What is initialised once and could be mid-way on another thread is settled
//! before the fork ([`settle`], and the caller for the font database and the
//! heap probe). For anything left, a job only ever computes, so a child that
//! uses no processor for half a second is waiting for what will never come:
//! it ends itself and the worker forks again, past the moment the lock was
//! held. It never returns to the code of the host, runs no exit handler and
//! writes to no file the host has open: it leaves through `_exit`, with every
//! descriptor but its own closed, its signals its own, and out of the
//! terminal's session.
//!
//! A child that outlives its parent ends by itself: a timer looks at the
//! parent ten times a second, and the same timer and `RLIMIT_CPU` stop it if
//! nothing else does.

use std::ffi::c_int;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicI32, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use super::budget;
use super::svg_limits::MAX_SVG_BYTES;
use crate::runtime::jobs::{os_error_text, JobCx, JobErr};

/// Any SVG answers within this, the worker's own work after the child included.
pub const BUDGET: Duration = Duration::from_secs(10);
/// How long one job may run.
pub const MAX_TIME: Duration = Duration::from_secs(9);
/// The most heap one job may hold. Its canvas is apart, in the shared mapping.
pub const MAX_HEAP: usize = MAX_SVG_BYTES as usize;

/// What a direct transmit (zlib, base64, chunks) takes the worker per byte of
/// a canvas of noise, the worst a canvas can be: 17 to 21 ns measured at a
/// load of 45 on 16 cores, and up to 44 ns in the worst run seen. A job that
/// falls behind sends the rest as it is ([`super::encode::zlib`]).
const TRANSMIT_NS_PER_BYTE: u64 = 30;

/// What the worker needs after a draw to send a canvas of `bytes` through the
/// text of the direct medium, which a draw's clock leaves it.
pub fn transmit_time(bytes: u64) -> Duration {
    Duration::from_nanos(bytes.saturating_mul(TRANSMIT_NS_PER_BYTE))
}

/// How often the worker looks at the cancel flag while the child runs.
const WAIT_TICK_MS: u128 = 20;
/// How often the child looks at its parent and at the processor time it used.
const CHILD_TICK_US: libc::suseconds_t = 100_000;
/// The child stops itself after this many of its ticks (12 s): only a child
/// whose worker is gone gets this far.
const CHILD_TICKS: u32 = 120;
/// A tick with less processor time than this is one the child spent waiting.
const IDLE_TICK_NS: u64 = 1_000_000;
/// So many such ticks in a row and it waits for something that will not come.
const STUCK_TICKS: u32 = 5;
/// The CPU seconds of a child, a last line for the timer.
const CHILD_CPU_SECONDS: libc::rlim_t = 15;
/// The stack of the child's signal handlers.
const SIGNAL_STACK: usize = 64 << 10;

/// The bytes of the head that hold the state and the message.
const FIXED_BYTES: usize = 4096;
/// The room the child has for what its drawing learned about characters: the faces its text needed a fallback for
/// ([`super::fonts::Notes`]).
const NOTES_BYTES: usize = 128 << 10;
/// The bytes before the pixels in the shared mapping.
const HEAD_BYTES: usize = FIXED_BYTES + NOTES_BYTES;
const MESSAGE_BYTES: usize = FIXED_BYTES - 32;

const EXIT_CRASH: c_int = 121;
const EXIT_TIME: c_int = 122;
const EXIT_ORPHAN: c_int = 123;
const EXIT_STUCK: c_int = 124;

const STATE_NONE: u32 = 0;
const STATE_DONE: u32 = 1;
const STATE_FAILED: u32 = 2;

/// What the child leaves at the start of the mapping.
#[repr(C)]
struct Head {
    state: AtomicU32,
    w: u32,
    h: u32,
    alpha: u32,
    len: u32,
    /// The packs the drawing's characters need ([`super::scripts`]) and the HTML flag.
    missing: u32,
    /// The bytes of the notes after the fixed part of the head.
    notes_len: u32,
    pad: u32,
    message: [u8; MESSAGE_BYTES],
}

/// What a job is doing, for the words of its answers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Task {
    Read,
    Draw,
    /// A PNG or a JPEG past the size of an ordinary picture, read at the size it is shown at
    /// ([`super::big`]).
    Big,
}

impl Task {
    fn verb(self) -> &'static str {
        match self {
            Task::Read => "read",
            Task::Draw => "draw",
            Task::Big => "decode",
        }
    }

    /// What the job works on, for the words of its answers.
    fn noun(self) -> &'static str {
        match self {
            Task::Read | Task::Draw => "the SVG",
            Task::Big => "the image",
        }
    }
}

/// What the job's body says about what it did.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Reply {
    pub w: u32,
    pub h: u32,
    /// Some pixel is not fully opaque.
    pub alpha: bool,
}

/// A job's reply and the pixels it left.
pub struct Answer {
    pub reply: Reply,
    pub pixels: Vec<u8>,
    /// The packs the drawing's characters need, with [`super::scripts::FLAG_HTML_BEYOND`] when the HTML of
    /// a `foreignObject` held what the layout does not model.
    pub missing: u32,
    /// The characters its text needed a fallback face for, with the PostScript name of the face the text
    /// asked for (what the macOS cascade is asked).
    pub pairs: Vec<(String, char)>,
}

static LAST_CHILD: AtomicI32 = AtomicI32::new(0);

/// The process id of the last child made here (for the tests: a child must
/// be gone when its job is).
pub fn last_child() -> i32 {
    LAST_CHILD.load(Ordering::Relaxed)
}

fn memory_error(task: Task) -> JobErr {
    if task == Task::Big {
        return JobErr::Err("the image needs too much memory to decode".to_string());
    }
    JobErr::Err(format!("the SVG needs too much memory to {} (the limit is {} MB)", task.verb(), MAX_SVG_BYTES >> 20))
}

fn time_error(task: Task) -> JobErr {
    JobErr::Err(format!("{} takes too long to {}", task.noun(), task.verb()))
}

fn crash_error(task: Task) -> JobErr {
    JobErr::Err(format!("{} is too complex to {}", task.noun(), task.verb()))
}

fn start_error(task: Task, e: io::Error) -> JobErr {
    JobErr::Err(format!("cannot {} {}: no process to do it in: {}", task.verb(), task.noun(), os_error_text(&e)))
}

/// Something outside ended the child: a memory killer, or a person.
fn killed_error(task: Task) -> JobErr {
    JobErr::Err(format!("could not {} {}: the system ended its process", task.verb(), task.noun()))
}

/// Memory both processes see: the head, then `len` bytes for the pixels.
/// Pages exist once touched, so a large canvas costs only what is drawn.
struct Mapping {
    ptr: *mut u8,
    len: usize,
}

impl Mapping {
    fn new(pixels: usize) -> io::Result<Mapping> {
        let len = HEAD_BYTES + pixels;
        // SAFETY: a fresh anonymous mapping, no address asked for.
        let ptr = unsafe { libc::mmap(null_mut(), len, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED | libc::MAP_ANON, -1, 0) };
        if ptr == libc::MAP_FAILED {
            return Err(io::Error::last_os_error());
        }
        Ok(Mapping { ptr: ptr as *mut u8, len })
    }

    fn head(&self) -> *mut Head {
        self.ptr as *mut Head
    }

    /// The room for the notes, after the fixed part of the head.
    fn notes(&self) -> *mut u8 {
        // SAFETY: within the mapping, whose head is `HEAD_BYTES` long.
        unsafe { self.ptr.add(FIXED_BYTES) }
    }

    /// The pixels, at the page after the head.
    ///
    /// # Safety
    /// One user at a time: the child while it runs, the worker once it ended.
    #[allow(clippy::mut_from_ref)]
    unsafe fn pixels(&self) -> &mut [u8] {
        // SAFETY: within the mapping; the caller's contract.
        unsafe { std::slice::from_raw_parts_mut(self.ptr.add(HEAD_BYTES), self.len - HEAD_BYTES) }
    }
}

impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: the mapping made in `new`, used by no one past this point.
        unsafe { libc::munmap(self.ptr as *mut libc::c_void, self.len) };
    }
}

/// A pipe whose write end only the child keeps: the read end sees the
/// child's end at once, however it ended.
fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [-1 as c_int; 2];
    // SAFETY: a valid array of two descriptors.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: both were just made and belong to nobody else.
    let (rd, wr) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
    for fd in fds {
        // kept from programs the host starts; one that slips through only
        // delays the sight of the end, which `wait` also looks for by itself
        // SAFETY: a descriptor of this process.
        unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    Ok((rd, wr))
}

/// What must not be half way on another thread when the worker forks: the
/// panic hook, set once by the first guard of the process, and the keys of
/// this thread's hash maps, which come from the system's random generator.
/// Either one only waits here if another thread is in the middle of it, and a
/// child would wait for it for ever.
///
/// On a Mac there is one more: libnotify keeps its globals in alloc-once slot
/// 0 of libSystem. The first `localtime_r`, DNS or notify call on any thread
/// takes that slot, and so does every fork child, in the handler libSystem
/// runs first in it (`_notify_fork_child`). A fork while another thread is
/// taking the slot leaves the child with a half-taken one, and the handler
/// aborts it ("os_once_t is corrupt") before it runs a line of ours. Asking
/// libnotify one question that needs its globals takes the slot here, on the
/// forking thread, so a child finds it done; once it is done it is done for
/// the process, and one that another thread is still taking makes this call
/// wait, which is the place to wait.
pub fn settle() {
    let _ = crate::runtime::panic::guard(|| ());
    let _ = std::collections::hash_map::RandomState::new();
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            // <notify.h>, in libSystem: needs the globals, and no notification
            fn notify_is_valid_token(val: c_int) -> bool;
        }
        // SAFETY: a pure question about a token number; any number is allowed.
        let _ = unsafe { notify_is_valid_token(0) };
    }
}

/// Run `body` in a process of its own, with `pixels` bytes of zeroes to draw
/// into. `body` must only use what is settled before this call (see the top
/// of this file), and never returns to the caller's address space: what it
/// changes other than the pixels and the [`Reply`] is lost with the child.
/// It may run more than once. `deadline` is when the job's time is up: the
/// caller counts [`MAX_TIME`] from when the job began, less what it still has
/// to do with the answer.
pub fn run<F>(cx: &JobCx, task: Task, deadline: Instant, pixels: usize, body: F) -> Result<Answer, JobErr>
where
    F: Fn(&mut [u8]) -> Result<Reply, JobErr>,
{
    settle();
    loop {
        if cx.cancel.load(Ordering::Relaxed) {
            return Err(JobErr::Cancelled);
        }
        let map = Mapping::new(pixels).map_err(|e| start_error(task, e))?;
        let (rd, wr) = pipe().map_err(|e| start_error(task, e))?;
        // SAFETY: plain libc calls; the child side never returns (`child` is `!`).
        let pid = unsafe {
            let parent = libc::getpid();
            // the child's first instructions must not meet a signal handler of the host
            let mut all: libc::sigset_t = std::mem::zeroed();
            let mut old: libc::sigset_t = std::mem::zeroed();
            libc::sigfillset(&mut all);
            libc::pthread_sigmask(libc::SIG_SETMASK, &all, &mut old);
            let pid = libc::fork();
            if pid == 0 {
                child(&map, wr.as_raw_fd(), parent, task, &body);
            }
            let e = io::Error::last_os_error();
            libc::pthread_sigmask(libc::SIG_SETMASK, &old, null_mut());
            if pid < 0 {
                return Err(start_error(task, e));
            }
            pid
        };
        LAST_CHILD.store(pid, Ordering::Relaxed);
        drop(wr);
        let status = wait(cx, pid, rd.as_raw_fd(), task, deadline)?;
        if !status.is_some_and(|s| libc::WIFEXITED(s) && libc::WEXITSTATUS(s) == EXIT_STUCK) {
            return answer(status, &map, task);
        }
        // the fork met a lock of another thread: the next one will not, and
        // the clock of the job goes on
    }
}

/// `waitpid`, again after a signal.
fn reap(pid: libc::pid_t, flags: c_int) -> io::Result<Option<c_int>> {
    loop {
        let mut status = 0;
        // SAFETY: a valid status to fill.
        let r = unsafe { libc::waitpid(pid, &mut status, flags) };
        if r == pid {
            return Ok(Some(status));
        }
        if r == 0 {
            return Ok(None);
        }
        let e = io::Error::last_os_error();
        if e.raw_os_error() != Some(libc::EINTR) {
            return Err(e);
        }
    }
}

/// Kill the child and wait until it is gone.
fn end(pid: libc::pid_t) {
    // SAFETY: the child of this call: not reaped yet, so its pid is still its own.
    unsafe { libc::kill(pid, libc::SIGKILL) };
    let _ = reap(pid, 0);
}

/// Wait for the child: its wait status, or `None` when the host has children
/// reaped for it. A cancel kills it, and so does the clock.
fn wait(cx: &JobCx, pid: libc::pid_t, rd: c_int, task: Task, deadline: Instant) -> Result<Option<c_int>, JobErr> {
    let mut ended = false;
    loop {
        if cx.cancel.load(Ordering::Relaxed) {
            end(pid);
            return Err(JobErr::Cancelled);
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            end(pid);
            return Err(time_error(task));
        }
        if ended {
            // the pipe says it is over; the process follows within moments
            std::thread::sleep(Duration::from_millis(1));
        } else {
            let mut p = libc::pollfd { fd: rd, events: libc::POLLIN, revents: 0 };
            let ms = left.as_millis().clamp(1, WAIT_TICK_MS) as c_int;
            // SAFETY: one valid pollfd.
            ended = unsafe { libc::poll(&mut p, 1, ms) } > 0;
        }
        match reap(pid, libc::WNOHANG) {
            Ok(Some(status)) => return Ok(Some(status)),
            Ok(None) => {}
            Err(_) => return Ok(None),
        }
    }
}

/// What the end of the child means.
fn answer(status: Option<c_int>, map: &Mapping, task: Task) -> Result<Answer, JobErr> {
    // SAFETY: the child has ended, so the mapping is the worker's alone.
    let head = unsafe { &*map.head() };
    let state = head.state.load(Ordering::Acquire);
    let code = match status {
        Some(s) if libc::WIFEXITED(s) => libc::WEXITSTATUS(s),
        Some(_) => return Err(killed_error(task)),
        // nothing to read: the mapping says whether it finished
        None => {
            if state == STATE_NONE {
                return Err(crash_error(task));
            }
            0
        }
    };
    match code {
        0 => {}
        budget::EXIT_HEAP => return Err(memory_error(task)),
        EXIT_TIME => return Err(time_error(task)),
        _ => return Err(crash_error(task)),
    }
    match state {
        STATE_DONE => {
            // SAFETY: as above.
            let src = unsafe { map.pixels() };
            let mut pixels = Vec::new();
            pixels.try_reserve_exact(src.len()).map_err(|_| memory_error(task))?;
            pixels.extend_from_slice(src);
            // SAFETY: the child has ended; the notes are within the head.
            let notes = unsafe { std::slice::from_raw_parts(map.notes(), (head.notes_len as usize).min(NOTES_BYTES)) };
            Ok(Answer { reply: Reply { w: head.w, h: head.h, alpha: head.alpha != 0 }, pixels, missing: head.missing, pairs: read_pairs(notes) })
        }
        STATE_FAILED => {
            let n = (head.len as usize).min(MESSAGE_BYTES);
            Err(JobErr::Err(String::from_utf8_lossy(&head.message[..n]).into_owned()))
        }
        _ => Err(crash_error(task)),
    }
}

// ---------------------------------------------------------------- the child

/// The process that made this one.
static PARENT: AtomicI32 = AtomicI32::new(0);
/// Ticks left to the child.
static TICKS: AtomicU32 = AtomicU32::new(CHILD_TICKS);
/// The processor time of the child at its last tick, and how many ticks in a
/// row went by without any.
static CPU_NS: AtomicU64 = AtomicU64::new(0);
static IDLE_TICKS: AtomicU32 = AtomicU32::new(0);

/// The processor time of this process in nanoseconds.
fn cpu_ns() -> u64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: a valid timespec; clock_gettime is async-signal-safe.
    unsafe { libc::clock_gettime(libc::CLOCK_PROCESS_CPUTIME_ID, &mut t) };
    t.tv_sec as u64 * 1_000_000_000 + t.tv_nsec as u64
}

extern "C" fn on_fatal(_: c_int) {
    // SAFETY: async-signal-safe.
    unsafe { libc::_exit(EXIT_CRASH) }
}

extern "C" fn on_cpu(_: c_int) {
    // SAFETY: async-signal-safe.
    unsafe { libc::_exit(EXIT_TIME) }
}

extern "C" fn on_tick(_: c_int) {
    // SAFETY: getppid and _exit are async-signal-safe.
    unsafe {
        if libc::getppid() != PARENT.load(Ordering::Relaxed) {
            libc::_exit(EXIT_ORPHAN);
        }
        if TICKS.fetch_sub(1, Ordering::Relaxed) <= 1 {
            libc::_exit(EXIT_TIME);
        }
        let now = cpu_ns();
        if now.saturating_sub(CPU_NS.swap(now, Ordering::Relaxed)) >= IDLE_TICK_NS {
            IDLE_TICKS.store(0, Ordering::Relaxed);
        } else if IDLE_TICKS.fetch_add(1, Ordering::Relaxed) + 1 >= STUCK_TICKS {
            libc::_exit(EXIT_STUCK);
        }
    }
}

/// `h` for `sig`, on the signal stack, nothing else delivered during it.
unsafe fn handle(sig: c_int, h: extern "C" fn(c_int)) {
    // SAFETY: a zeroed sigaction is valid; the fields are filled below.
    unsafe {
        let mut a: libc::sigaction = std::mem::zeroed();
        a.sa_sigaction = h as usize;
        a.sa_flags = libc::SA_ONSTACK | libc::SA_RESTART;
        libc::sigfillset(&mut a.sa_mask);
        libc::sigaction(sig, &a, null_mut());
    }
}

/// Every signal back to its default, then the ones this process answers. A
/// fault is an exit code, not a crash: nothing dumps, nothing reports.
unsafe fn take_signals() {
    // SAFETY: plain libc calls with valid arguments; an unknown signal number only fails.
    unsafe {
        for sig in 1..65 {
            libc::signal(sig, libc::SIG_DFL);
        }
        let stack = libc::mmap(null_mut(), SIGNAL_STACK, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_PRIVATE | libc::MAP_ANON, -1, 0);
        if stack == libc::MAP_FAILED {
            libc::_exit(EXIT_CRASH);
        }
        let st = libc::stack_t { ss_sp: stack, ss_flags: 0, ss_size: SIGNAL_STACK };
        libc::sigaltstack(&st, null_mut());
        for sig in [libc::SIGSEGV, libc::SIGBUS, libc::SIGILL, libc::SIGFPE, libc::SIGABRT, libc::SIGTRAP, libc::SIGSYS] {
            handle(sig, on_fatal);
        }
        handle(libc::SIGXCPU, on_cpu);
        handle(libc::SIGALRM, on_tick);
    }
}

/// Close every descriptor but `keep`; stdin, stdout and stderr become the null device.
fn take_descriptors(keep: c_int) {
    // SAFETY: fcntl, close, open and dup2 on this process's descriptors; only
    // this thread exists here, so no descriptor changes under the loop.
    unsafe {
        // the three below are overwritten
        let keep = if keep < 3 { libc::fcntl(keep, libc::F_DUPFD, 3) } else { keep };
        let mut open = Vec::new();
        match std::fs::read_dir("/dev/fd") {
            Ok(dir) => {
                for e in dir.flatten() {
                    if let Some(fd) = e.file_name().to_str().and_then(|n| n.parse::<c_int>().ok()) {
                        open.push(fd);
                    }
                }
            }
            Err(_) => open.extend(0..1024),
        }
        for fd in open {
            if fd != keep {
                libc::close(fd);
            }
        }
        let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR);
        for fd in 0..3 {
            if null >= 0 && null != fd {
                libc::dup2(null, fd);
            }
        }
        if null > 2 {
            libc::close(null);
        }
    }
}

/// The child's clock and its place outside the terminal's session.
unsafe fn take_limits() {
    // SAFETY: plain libc calls with valid arguments.
    unsafe {
        let none = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        libc::setrlimit(libc::RLIMIT_CORE, &none);
        let cpu = libc::rlimit { rlim_cur: CHILD_CPU_SECONDS, rlim_max: CHILD_CPU_SECONDS + 1 };
        libc::setrlimit(libc::RLIMIT_CPU, &cpu);
        let tick = libc::timeval { tv_sec: 0, tv_usec: CHILD_TICK_US };
        let timer = libc::itimerval { it_interval: tick, it_value: tick };
        libc::setitimer(libc::ITIMER_REAL, &timer, null_mut());
        libc::setsid();
        #[cfg(target_os = "linux")]
        libc::prctl(libc::PR_SET_NAME, c"jupynvim-svg".as_ptr());
    }
}

/// The pairs of the notes: per pair a u32 character, a u8 length and the name.
fn read_pairs(mut b: &[u8]) -> Vec<(String, char)> {
    let mut out = Vec::new();
    while b.len() >= 5 {
        let c = u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
        let n = b[4] as usize;
        let Some(name) = b.get(5..5 + n) else { break };
        if let (Some(c), Ok(name)) = (char::from_u32(c), std::str::from_utf8(name)) {
            out.push((name.to_string(), c));
        }
        b = &b[5 + n..];
    }
    out
}

/// What the drawing learned about characters, into the head: the packs they need, the HTML flag and the pairs
/// that fit.
fn leave_notes(map: &Mapping, head: &mut Head) {
    let notes = super::fonts::take_notes();
    head.missing = notes.mask | if resvg::usvg::take_beyond() { super::scripts::FLAG_HTML_BEYOND } else { 0 };
    // SAFETY: the room after the fixed part of the head is this process's to write until it ends.
    let room = unsafe { std::slice::from_raw_parts_mut(map.notes(), NOTES_BYTES) };
    let mut at = 0;
    for (name, c) in &notes.pairs {
        let n = name.len().min(255);
        if at + 5 + n > NOTES_BYTES {
            break;
        }
        room[at..at + 4].copy_from_slice(&(*c as u32).to_le_bytes());
        room[at + 4] = n as u8;
        room[at + 5..at + 5 + n].copy_from_slice(&name.as_bytes()[..n]);
        at += 5 + n;
    }
    head.notes_len = at as u32;
}

/// Leave a message for the worker.
fn fail(head: &mut Head, message: &str) {
    let n = message.len().min(MESSAGE_BYTES);
    head.message[..n].copy_from_slice(&message.as_bytes()[..n]);
    head.len = n as u32;
    head.state.store(STATE_FAILED, Ordering::Release);
}

/// The child: set up, run `body`, leave the answer in the mapping and go.
unsafe fn child<F>(map: &Mapping, wr: c_int, parent: libc::pid_t, task: Task, body: &F) -> !
where
    F: Fn(&mut [u8]) -> Result<Reply, JobErr>,
{
    PARENT.store(parent, Ordering::Relaxed);
    TICKS.store(CHILD_TICKS, Ordering::Relaxed);
    CPU_NS.store(cpu_ns(), Ordering::Relaxed);
    IDLE_TICKS.store(0, Ordering::Relaxed);
    // SAFETY: each is a sequence of plain libc calls; signals are blocked until
    // the mask is emptied below, and this is the only thread of the process.
    unsafe {
        take_signals();
        take_descriptors(wr);
        take_limits();
        let mut none: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut none);
        libc::pthread_sigmask(libc::SIG_SETMASK, &none, null_mut());
    }
    budget::limit(MAX_HEAP);
    // SAFETY: the worker reads the mapping only after this process ended.
    let r = crate::runtime::panic::guard(|| body(unsafe { map.pixels() }));
    // SAFETY: as above; head points at the start of the mapping, and `_exit` never returns.
    unsafe {
        let head = &mut *map.head();
        match r {
            Ok(Ok(reply)) => {
                head.w = reply.w;
                head.h = reply.h;
                head.alpha = u32::from(reply.alpha);
                leave_notes(map, head);
                head.state.store(STATE_DONE, Ordering::Release);
            }
            Ok(Err(JobErr::Err(m))) => fail(head, &m),
            Err(panic) => fail(head, &format!("could not {} {}: {panic}", task.verb(), task.noun())),
            Ok(Err(JobErr::Cancelled)) => libc::_exit(EXIT_CRASH),
        }
        libc::_exit(0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::hint::black_box;
    use std::sync::atomic::AtomicBool;
    use std::sync::{Arc, Mutex};

    /// How long a test waits for what must come before it calls it a hang. What has an exact limit
    /// on a wall clock is held in `tests/image_hostile.rs`, where a late run runs again.
    const HANG: Duration = Duration::from_secs(30);

    fn free(task: Task, pixels: usize, body: impl Fn(&mut [u8]) -> Result<Reply, JobErr>) -> Result<Answer, JobErr> {
        let cancel = AtomicBool::new(false);
        run(&JobCx { cancel: &cancel, on_worker: true, shm: None }, task, Instant::now() + MAX_TIME, pixels, body)
    }

    fn message(r: Result<Answer, JobErr>) -> String {
        match r {
            Err(JobErr::Err(m)) => m,
            Err(JobErr::Cancelled) => "cancelled".into(),
            Ok(_) => "answered".into(),
        }
    }

    #[test]
    fn the_pixels_and_the_reply_come_back() {
        let a = free(Task::Draw, 1 << 20, |out| {
            assert!(out.iter().all(|&b| b == 0), "the pixels start as zeroes");
            for (i, b) in out.iter_mut().enumerate() {
                *b = (i % 251) as u8;
            }
            Ok(Reply { w: 3, h: 4, alpha: true })
        })
        .unwrap_or_else(|_| panic!("the job failed"));
        assert_eq!(a.reply, Reply { w: 3, h: 4, alpha: true });
        assert_eq!(a.pixels.len(), 1 << 20);
        assert!(a.pixels.iter().enumerate().all(|(i, &b)| b as usize == i % 251));
    }

    #[test]
    fn a_job_without_pixels_answers_its_reply() {
        let a = free(Task::Read, 0, |out| {
            assert!(out.is_empty());
            Ok(Reply { w: 7, h: 9, alpha: false })
        })
        .unwrap_or_else(|_| panic!("the job failed"));
        assert_eq!((a.reply.w, a.reply.h, a.pixels.len()), (7, 9, 0));
    }

    #[test]
    fn what_the_job_changes_stays_in_its_process() {
        let seen = AtomicBool::new(false);
        let _ = free(Task::Read, 0, |_| {
            seen.store(true, Ordering::Relaxed);
            Ok(Reply::default())
        });
        assert!(!seen.load(Ordering::Relaxed));
    }

    #[test]
    fn an_error_comes_back_as_it_is() {
        assert_eq!(message(free(Task::Read, 0, |_| Err(JobErr::Err("no such \u{00e9}lement".into())))), "no such \u{00e9}lement");
    }

    #[test]
    fn a_long_message_is_cut_and_stays_text() {
        let long = "\u{00e9}".repeat(10_000);
        let m = message(free(Task::Read, 0, |_| Err(JobErr::Err(long.clone()))));
        assert!(m.len() >= MESSAGE_BYTES - 4 && m.len() <= MESSAGE_BYTES + 4, "{}", m.len());
        assert!(m.starts_with("\u{00e9}\u{00e9}"));
    }

    #[test]
    fn a_panic_is_an_error_with_its_text() {
        let m = message(free(Task::Draw, 0, |_| panic!("boom in the parser")));
        assert!(m.starts_with("could not draw the SVG: boom in the parser"), "{m}");
    }

    #[test]
    fn an_abort_is_the_complex_error() {
        assert_eq!(message(free(Task::Read, 0, |_| std::process::abort())), "the SVG is too complex to read");
    }

    #[inline(never)]
    #[allow(unconditional_recursion)]
    fn deep(n: u64) -> u64 {
        let a = [n; 64];
        black_box(&a);
        deep(n + 1).wrapping_add(a[3])
    }

    #[test]
    fn a_stack_overflow_is_the_complex_error() {
        assert_eq!(message(free(Task::Draw, 0, |_| Ok(Reply { w: deep(0) as u32, ..Reply::default() }))), "the SVG is too complex to draw");
    }

    #[test]
    fn a_fault_is_the_complex_error() {
        let m = message(free(Task::Read, 0, |_| {
            // SAFETY: not safe at all: a write to an address nothing maps.
            unsafe { std::ptr::write_volatile(black_box(8usize) as *mut u8, 1) };
            Ok(Reply::default())
        }));
        assert_eq!(m, "the SVG is too complex to read");
    }

    const HEAP: &str = "the SVG needs too much memory to draw (the limit is 768 MB)";

    #[test]
    fn many_small_blocks_end_at_the_limit_of_the_heap() {
        let m = message(free(Task::Draw, 0, |_| {
            let mut all = Vec::new();
            loop {
                all.push(black_box(vec![1u8; 1 << 20]));
            }
        }));
        assert_eq!(m, HEAP);
    }

    #[test]
    fn one_huge_block_ends_at_the_limit_of_the_heap() {
        let m = message(free(Task::Draw, 0, |_| {
            let v = vec![1u8; 64 << 30];
            Ok(Reply { w: black_box(&v).len() as u32, ..Reply::default() })
        }));
        assert_eq!(m, HEAP);
    }

    #[test]
    fn small_nodes_count_what_the_allocator_holds() {
        // forty million boxes of one byte: 40 MB asked for, 32 bytes each held, past the limit at 25 million
        let m = message(free(Task::Draw, 0, |_| {
            let mut all: Vec<Box<u8>> = Vec::with_capacity(40_000_000);
            for i in 0..40_000_000u32 {
                all.push(Box::new(i as u8));
            }
            Ok(Reply { w: black_box(&all).len() as u32, ..Reply::default() })
        }));
        assert_eq!(m, HEAP);
    }

    #[test]
    fn memory_given_back_does_not_count() {
        let a = free(Task::Read, 0, |_| {
            for _ in 0..40 {
                black_box(vec![1u8; 64 << 20]);
            }
            Ok(Reply { w: 1, ..Reply::default() })
        });
        assert_eq!(a.map(|a| a.reply.w).map_err(|_| ()), Ok(1));
    }

    #[test]
    fn a_process_killed_from_outside_says_so() {
        let m = message(free(Task::Draw, 0, |_| {
            // SAFETY: ends this process, which is the child.
            unsafe { libc::kill(libc::getpid(), libc::SIGKILL) };
            Ok(Reply::default())
        }));
        assert_eq!(m, "could not draw the SVG: the system ended its process");
    }

    #[test]
    fn an_unknown_exit_is_the_complex_error() {
        // SAFETY: ends this process, which is the child.
        let m = message(free(Task::Read, 0, |_| unsafe { libc::_exit(3) }));
        assert_eq!(m, "the SVG is too complex to read");
    }

    #[test]
    fn a_job_that_ended_without_an_answer_is_the_complex_error() {
        // SAFETY: ends this process, which is the child.
        let m = message(free(Task::Read, 0, |_| unsafe { libc::_exit(0) }));
        assert_eq!(m, "the SVG is too complex to read");
    }

    #[test]
    fn a_cancelled_job_starts_nothing() {
        let cancel = AtomicBool::new(true);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let r = run(&cx, Task::Read, Instant::now() + MAX_TIME, 0, |_| Ok(Reply::default()));
        assert!(matches!(r, Err(JobErr::Cancelled)));
    }

    #[test]
    fn a_cancel_ends_a_job_that_would_never_answer() {
        let cancel = Arc::new(AtomicBool::new(false));
        let c2 = cancel.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(50));
            c2.store(true, Ordering::Relaxed);
        });
        let t = Instant::now();
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let r = run(&cx, Task::Read, Instant::now() + MAX_TIME, 0, |_| loop {
            black_box(0);
        });
        assert!(matches!(r, Err(JobErr::Cancelled)));
        assert!(t.elapsed() < HANG, "{:?}", t.elapsed());
    }

    #[test]
    fn a_lock_held_at_the_fork_costs_a_moment_not_the_job() {
        static HELD: Mutex<u32> = Mutex::new(5);
        let (tx, rx) = std::sync::mpsc::channel();
        let holder = std::thread::spawn(move || {
            let g = HELD.lock().unwrap();
            tx.send(()).unwrap();
            std::thread::sleep(Duration::from_millis(200));
            drop(g);
        });
        rx.recv().unwrap();
        let t = Instant::now();
        // the first child has a copy of the lock that nobody will ever open
        let a = free(Task::Read, 0, |_| Ok(Reply { w: *HELD.lock().unwrap(), ..Reply::default() }));
        let took = t.elapsed();
        holder.join().unwrap();
        assert_eq!(a.map(|a| a.reply.w).map_err(|_| ()), Ok(5));
        assert!(took < HANG, "{took:?}");
    }

    #[test]
    fn a_job_that_only_waits_ends_on_the_clock() {
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let t = Instant::now();
        let r = run(&cx, Task::Read, t + Duration::from_secs(2), 0, |_| loop {
            std::thread::sleep(Duration::from_secs(1));
        });
        assert_eq!(message(r), "the SVG takes too long to read");
        // no load ends a clock early: the lower bound holds on any machine
        assert!(t.elapsed() >= Duration::from_secs(2), "{:?}", t.elapsed());
        assert!(t.elapsed() < HANG, "{:?}", t.elapsed());
    }

    #[test]
    fn the_clock_counts_from_the_start_of_the_job() {
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let t = Instant::now();
        let r = run(&cx, Task::Draw, t + Duration::from_millis(50), 0, |_| loop {
            black_box(0);
        });
        assert_eq!(message(r), "the SVG takes too long to draw");
        assert!(t.elapsed() >= Duration::from_millis(50), "{:?}", t.elapsed());
        assert!(t.elapsed() < HANG, "{:?}", t.elapsed());
    }

    #[test]
    fn the_job_sees_no_descriptor_of_the_host() {
        let (rd, wr) = pipe().unwrap();
        let (a, b) = (rd.as_raw_fd(), wr.as_raw_fd());
        let answer = free(Task::Read, 0, |_| {
            // SAFETY: fcntl on numbers, which may not be descriptors.
            let open = |fd| unsafe { libc::fcntl(fd, libc::F_GETFD) } != -1;
            let tty = |fd| unsafe { libc::isatty(fd) } == 1;
            Ok(Reply { w: u32::from(open(a) || open(b)), h: u32::from(tty(0) || tty(1) || tty(2)), alpha: false })
        });
        assert_eq!(answer.map(|a| (a.reply.w, a.reply.h)).map_err(|_| ()), Ok((0, 0)));
    }

    #[test]
    fn the_job_has_a_session_of_its_own() {
        let answer = free(Task::Read, 0, |_| {
            // SAFETY: plain questions.
            let own = unsafe { libc::getsid(0) == libc::getpid() };
            Ok(Reply { w: u32::from(own), ..Reply::default() })
        });
        assert_eq!(answer.map(|a| a.reply.w).map_err(|_| ()), Ok(1));
    }

    #[test]
    fn a_failure_to_start_a_process_is_told_by_its_kind_and_number() {
        let e = io::Error::from_raw_os_error(libc::EAGAIN);
        let want = format!("cannot read the SVG: no process to do it in: {} (os error {})", e.kind(), libc::EAGAIN);
        assert_eq!(start_error(Task::Read, e), JobErr::Err(want), "the C library's own text for the number is never asked for");
    }
}
