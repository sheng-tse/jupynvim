//! `jupynvim-web`: the offscreen web engine helper of jupynvim.
//!
//! The library in Neovim's process starts one helper per editor with
//! `--serve`, its end of a Unix socket pair on fd 3, /dev/null on stdin
//! and stdout, and the log file on stderr. The helper renders HTML to
//! pixels with a web engine and answers over the wire protocol of
//! `libjupynvim::web::proto`; frames travel as shared memory descriptors.
//!
//! Serving never writes to stdout or the terminal (stdin and stdout are
//! pointed at /dev/null at start, whatever they were), inherits no other
//! descriptor (everything above 3 is closed first), reads fd 3 blocking
//! whatever mode it came in, cannot be killed by SIGPIPE, exits on SIGTERM
//! and when the library's end closes, and logs to stderr only.
//!
//! Exit codes: 0 normal (shutdown, end of file, SIGTERM), 2 protocol error
//! (no hello in 10 s, a first message that is not hello, a bad header),
//! 3 the engine died, 4 no engine, 5 the hello wants another version, 70 an
//! internal error.

#[macro_use]
mod log;
mod engine;
mod frame;
mod host;
mod svg;

use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use jupynvim::web::proto::{self, Msg, Reader};
use serde_json::{json, Value};

use crate::engine::{HostInput, HostTx};
use crate::host::{Host, HostConfig};
use crate::log::Level;

const VERSION: &str = env!("CARGO_PKG_VERSION");
/// The socket to the library.
const SOCK: RawFd = 3;
const EXIT_PROTOCOL: i32 = 2;
const EXIT_NO_ENGINE: i32 = 4;
const EXIT_VERSION: i32 = 5;
const EXIT_INTERNAL: i32 = 70;
const HELLO_WAIT: Duration = Duration::from_secs(10);
/// A log above this is moved to `<log>.1` at start.
const LOG_ROTATE_BYTES: u64 = 5 << 20;

fn main() {
    // No accessibility bus for the engines: GTK and WebKit would try to
    // reach one (and wait for it) at every start. Set before any thread.
    std::env::set_var("NO_AT_BRIDGE", "1");
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("--version") => println!("jupynvim-web {VERSION}"),
        Some("--serve") => std::process::exit(serve()),
        Some("--guard") => std::process::exit(guard(&args[1..])),
        Some("--probe-engine") => std::process::exit(probe_engine_child(&args[1..])),
        Some("--probe") => match probe(&args[1..]) {
            Ok(v) => println!("{v}"),
            Err(e) => {
                eprintln!("jupynvim-web --probe: {e}");
                std::process::exit(EXIT_PROTOCOL);
            }
        },
        _ => {
            eprintln!(
                "usage: jupynvim-web --version | --serve | --probe [--engine E] [--chrome PATH]... [--start] [--sandbox true|false] | --guard PGID"
            );
            std::process::exit(EXIT_PROTOCOL);
        }
    }
}

/// `--guard <pgid>`: started by a helper whose Chrome leads process group
/// `pgid`, with a pipe from that helper on stdin. A byte from the helper
/// means Chrome is gone: exit. End of file without one means the helper
/// died while Chrome ran: end Chrome's process group, then exit.
fn guard(args: &[String]) -> i32 {
    let Some(pgid) = args.first().and_then(|a| a.parse::<i32>().ok()).filter(|&p| p > 1) else {
        eprintln!("usage: jupynvim-web --guard <process group>");
        return EXIT_PROTOCOL;
    };
    close_fds_above_3();
    // SAFETY: closing an inherited descriptor nothing here owns.
    unsafe { libc::close(SOCK) };
    let mut b = [0u8; 1];
    loop {
        // SAFETY: read into a live 1-byte buffer.
        let n = unsafe { libc::read(0, b.as_mut_ptr() as *mut libc::c_void, 1) };
        if n == 1 {
            return 0;
        }
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        break;
    }
    // SAFETY: signal 0 to the group only checks that it has members; a
    // group id is never reused while the group has a member.
    if unsafe { libc::kill(-pgid, 0) } == 0 {
        log!(Level::Info, "guard: the helper is gone and Chrome runs; ending Chrome's process group {pgid}");
        // SAFETY: as above; SIGKILL makes no crash report.
        unsafe { libc::kill(-pgid, libc::SIGKILL) };
    }
    0
}

/// One JSON line: which engines this helper could start here, and the one
/// `select` would try first. Starts nothing, unless `--start` asks for the
/// Linux WebKit engines' probe children (each starts its engine once in a
/// process of its own, as a hello would; `--sandbox false` as with the
/// hello's).
fn probe(args: &[String]) -> Result<Value, String> {
    let mut pref = "auto".to_string();
    let mut chrome = Vec::new();
    let mut start = false;
    let mut sandbox = true;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--engine" => pref = it.next().ok_or("--engine needs a value")?.clone(),
            "--chrome" => chrome.push(it.next().ok_or("--chrome needs a path")?.clone()),
            "--start" => start = true,
            "--sandbox" => {
                sandbox = match it.next().map(String::as_str) {
                    Some("true") => true,
                    Some("false") => false,
                    _ => return Err("--sandbox needs true or false".into()),
                }
            }
            o => return Err(format!("unknown argument {o:?}")),
        }
    }
    if !engine::known_preference(&pref) {
        return Err(format!("unknown engine {pref:?}: {}", engine::PREFERENCES));
    }
    let mut av = engine::availability(&pref, &chrome);
    if start {
        probe_start(&mut av, sandbox)?;
    }
    let engines: Vec<Value> = av
        .iter()
        .map(|a| {
            let mut v = json!({ "engine": a.engine, "ok": a.ok, "why": a.why });
            if let Some(p) = &a.path {
                v["path"] = json!(p);
                // Chrome's own version: the only time it is asked (5 s at
                // most), since selection never needs it.
                if a.engine == "chrome" && a.ok {
                    v["version"] = json!(engine::chrome::read_version(std::path::Path::new(p)));
                }
            }
            v
        })
        .collect();
    let pick = av.iter().find(|a| a.ok).map_or(Value::Null, |a| json!(a.engine));
    Ok(json!({ "engines": engines, "pick": pick }))
}

/// `--probe --start`: the verdict of each Linux WebKit engine's probe child
/// in its `why` (its version when it started).
#[cfg(target_os = "linux")]
fn probe_start(av: &mut [engine::Avail], sandbox: bool) -> Result<(), String> {
    let base = std::env::temp_dir();
    let tmp = make_tmpdir(&base).map(TmpDir).map_err(|e| format!("cannot make a temp dir under {}: {e}", base.display()))?;
    for a in av.iter_mut().filter(|a| a.ok) {
        if let Some(kind) = engine::probe_kind(&a.engine) {
            match engine::linux_probe::probe_engine(kind, sandbox, &tmp.0) {
                Ok(v) => a.why = format!("{v} starts here"),
                Err(why) => {
                    a.ok = false;
                    a.why = why;
                }
            }
        }
    }
    Ok(())
}

#[cfg(not(target_os = "linux"))]
fn probe_start(_av: &mut [engine::Avail], _sandbox: bool) -> Result<(), String> {
    Ok(())
}

/// `--probe-engine <gtk|wpe> --tmp <dir>`: start that Linux WebKit engine
/// exactly as a helper does, render a 64 x 32 green page and check its
/// snapshot, then print `ok <engine version>` (exit 0) or `fail <why>`
/// (exit 3) on stdout, within 8 s. Makes no core dump: WebKit aborts its
/// process when its sandbox cannot start, and the helper reads the abort
/// from this child's end.
fn probe_engine_child(args: &[String]) -> i32 {
    // SAFETY: plain process settings at start, before any thread.
    unsafe {
        #[cfg(target_os = "linux")]
        libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0);
        let none = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        libc::setrlimit(libc::RLIMIT_CORE, &none);
    }
    let (mut kind, mut tmp) = (None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--tmp" => tmp = it.next().map(std::path::PathBuf::from),
            k if kind.is_none() => kind = Some(k.to_string()),
            o => {
                println!("fail unknown argument {o:?}");
                return 3;
            }
        }
    }
    let (Some(kind), Some(tmp)) = (kind, tmp) else {
        println!("fail usage: jupynvim-web --probe-engine <gtk|wpe> --tmp <dir>");
        return 3;
    };
    match probe_child_run(&kind, &tmp) {
        Ok(v) => {
            println!("ok {v}");
            0
        }
        Err(why) => {
            println!("fail {}", why.replace('\n', " "));
            3
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn probe_child_run(kind: &str, _tmp: &std::path::Path) -> Result<String, String> {
    Err(format!("this build of the helper has no {kind} engine"))
}

#[cfg(target_os = "linux")]
fn probe_child_run(kind: &str, tmp: &std::path::Path) -> Result<String, String> {
    use std::os::unix::fs::DirBuilderExt;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(tmp).map_err(|e| format!("cannot make {}: {e}", tmp.display()))?;
    engine::set_tmpdir(tmp.to_path_buf());
    let (tx, rx) = mpsc::channel::<HostInput>();
    let htx = HostTx::new(tx, Arc::new(engine::wake));
    let mut eng: Box<dyn engine::Engine> = match kind {
        "gtk" => Box::new(engine::gtk::GtkEngine::new(htx.clone())?),
        "wpe" => Box::new(engine::wpe::WpeEngine::new(htx.clone())?),
        k => return Err(format!("no probe for {k:?}: use gtk or wpe")),
    };
    drop(htx);
    let spec = engine::ViewSpec { css_width: 64.0, css_height: 32.0, scale: 1.0, network: false, javascript: true, live: false };
    eng.create(1, &spec)?;
    eng.load(1, PROBE_PAGE.as_bytes(), host::DEFAULT_URL);
    let version = eng.version();
    let driver = ProbeDriver { rx, deadline: Instant::now() + PROBE_CHILD_CAP, result: None };
    let (_, d, mut eng) = engine::glib::run_glib(driver, eng);
    eng.shutdown();
    d.result.unwrap_or_else(|| Err("no answer".into())).map(|()| version)
}

/// The probe child's page: green, edge to edge.
#[cfg(target_os = "linux")]
const PROBE_PAGE: &str = "<!doctype html><body style=\"margin:0;background:#00ff00\"></body>";
/// The probe child's own cap.
#[cfg(target_os = "linux")]
const PROBE_CHILD_CAP: Duration = Duration::from_secs(8);

/// The probe child's loop: the load, then one exact snapshot whose center
/// must be the page's green.
#[cfg(target_os = "linux")]
struct ProbeDriver {
    rx: mpsc::Receiver<HostInput>,
    deadline: Instant,
    result: Option<Result<(), String>>,
}

#[cfg(target_os = "linux")]
impl engine::glib::Driver for ProbeDriver {
    fn turn(&mut self, eng: &mut dyn engine::Engine) -> Option<i32> {
        use engine::{EngineEvent, PixelFormat, Pixels};
        while self.result.is_none() {
            let Ok(i) = self.rx.try_recv() else { break };
            let HostInput::Engine(e) = i else { continue };
            match e {
                EngineEvent::Loaded { ok: true, .. } => eng.snapshot(1, [0.0, 0.0, 64.0, 32.0], 1),
                EngineEvent::Loaded { error, .. } => {
                    self.result = Some(Err(format!("the page did not load: {}", error.unwrap_or_default())));
                }
                EngineEvent::Snapshot { result: Err(e), .. } => self.result = Some(Err(format!("no snapshot: {e}"))),
                EngineEvent::Snapshot { result: Ok(s), .. } => {
                    // The center pixel, premultiplied BGRA from both engines.
                    let at = 16 * s.stride as usize + 32 * 4;
                    let px = match &s.data {
                        Pixels::Vec(v) => v.get(at..at + 4).map(<[u8]>::to_vec),
                        Pixels::Shm(_) => None,
                    };
                    let ok = s.format == PixelFormat::BgraPremul && (s.width, s.height) == (64, 32) && px.as_deref() == Some(&[0, 255, 0, 255][..]);
                    self.result = Some(if ok {
                        Ok(())
                    } else {
                        Err(format!("the snapshot is {} x {} with {px:?} at its center, not the page's green", s.width, s.height))
                    });
                }
                EngineEvent::Crashed { reason, .. } => self.result = Some(Err(format!("the page process ended: {reason}"))),
                EngineEvent::Fatal { reason } => self.result = Some(Err(reason)),
                EngineEvent::Page { .. } => {}
            }
        }
        if self.result.is_none() && Instant::now() >= self.deadline {
            self.result = Some(Err(format!("no answer in {} s", PROBE_CHILD_CAP.as_secs())));
        }
        self.result.as_ref().map(|r| if r.is_ok() { 0 } else { 3 })
    }

    fn next_deadline(&self) -> Option<Instant> {
        Some(self.deadline)
    }

    fn into_any(self: Box<Self>) -> Box<dyn std::any::Any> {
        self
    }
}

/// The prefix of the helper's temp dirs under `$TMPDIR`.
const TMP_PREFIX: &str = "jupynvim-web-";

/// Remove the temp dirs of helpers that are gone (`jupynvim-web-<pid>-*`
/// of this user whose pid runs no process), each by its absolute path.
fn sweep_stale_tmpdirs(base: &std::path::Path) {
    let Ok(rd) = std::fs::read_dir(base) else { return };
    // SAFETY: getuid has no preconditions.
    let uid = unsafe { libc::getuid() };
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(rest) = name.to_str().and_then(|n| n.strip_prefix(TMP_PREFIX)) else { continue };
        let Some((pid, suffix)) = rest.split_once('-') else { continue };
        let Ok(pid) = pid.parse::<i32>() else { continue };
        if pid <= 0 || pid as u32 == std::process::id() || suffix.len() != 6 {
            continue;
        }
        use std::os::unix::fs::MetadataExt;
        let path = base.join(&name);
        let Ok(md) = std::fs::symlink_metadata(&path) else { continue };
        if !md.is_dir() || md.uid() != uid {
            continue;
        }
        // SAFETY: signal 0 only asks whether the pid exists.
        let gone = unsafe { libc::kill(pid, 0) } != 0 && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
        if gone {
            match std::fs::remove_dir_all(&path) {
                Ok(()) => log!(Level::Info, "removed the temp dir of gone helper {pid}: {}", path.display()),
                Err(e) => log!(Level::Warn, "cannot remove the stale temp dir {}: {e}", path.display()),
            }
        }
    }
}

/// A new temp dir `$TMPDIR/jupynvim-web-<pid>-XXXXXX` (mode 0700).
fn make_tmpdir(base: &std::path::Path) -> io::Result<std::path::PathBuf> {
    use std::os::unix::ffi::{OsStrExt, OsStringExt};
    let mut t = base.join(format!("{TMP_PREFIX}{}-XXXXXX", std::process::id())).into_os_string().into_vec();
    if t.contains(&0) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "the temp dir's path holds a NUL"));
    }
    t.push(0);
    // SAFETY: mkdtemp edits the NUL-terminated template in place.
    let p = unsafe { libc::mkdtemp(t.as_mut_ptr() as *mut libc::c_char) };
    if p.is_null() {
        return Err(io::Error::last_os_error());
    }
    t.pop();
    Ok(std::path::PathBuf::from(std::ffi::OsStr::from_bytes(&t)))
}

/// The helper's temp dir: made at start, removed at exit.
struct TmpDir(std::path::PathBuf);

impl Drop for TmpDir {
    fn drop(&mut self) {
        match std::fs::remove_dir_all(&self.0) {
            Ok(()) => log!(Level::Debug, "removed the temp dir {}", self.0.display()),
            Err(e) => log!(Level::Warn, "cannot remove the temp dir {}: {e}", self.0.display()),
        }
    }
}

// ----- what an engine's processes leave running -----

/// One process as the system lists it: its parent, and the time it
/// started, which tells it from a later process that got the same pid.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ProcStat {
    ppid: i32,
    start: u64,
}

/// `pid`'s parent and start time. `None` once it is gone (a process that
/// has ended and only waits to be reaped counts as gone) and for a process
/// this user may not read.
#[cfg(target_os = "macos")]
fn proc_stat(pid: i32) -> Option<ProcStat> {
    // SAFETY: proc_pidinfo writes at most the given size into a zeroed
    // proc_bsdinfo.
    unsafe {
        let mut bi: libc::proc_bsdinfo = std::mem::zeroed();
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let n = libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, &mut bi as *mut _ as *mut libc::c_void, size);
        (n == size && bi.pbi_status != libc::SZOMB)
            .then(|| ProcStat { ppid: bi.pbi_ppid as i32, start: bi.pbi_start_tvsec.wrapping_mul(1_000_000).wrapping_add(bi.pbi_start_tvusec) })
    }
}

#[cfg(not(target_os = "macos"))]
fn proc_stat(pid: i32) -> Option<ProcStat> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    parse_proc_stat(&stat)
}

/// A line of `/proc/<pid>/stat`: `pid (comm) state ppid ...`, the start
/// time its field 22. The name may hold spaces and parentheses, so the
/// fields are counted from after its last `)`. State `Z` (ended, not yet
/// reaped) and `X` count as gone.
#[cfg(any(not(target_os = "macos"), test))]
fn parse_proc_stat(stat: &str) -> Option<ProcStat> {
    let rest = &stat[stat.rfind(')')? + 1..];
    let mut f = rest.split_whitespace();
    let state = f.next()?;
    if state == "Z" || state == "X" {
        return None;
    }
    let ppid = f.next()?.parse().ok()?;
    // The next field is the fifth: the 22nd is 17 further.
    let start = f.nth(17)?.parse().ok()?;
    Some(ProcStat { ppid, start })
}

/// Every pid of the system.
#[cfg(target_os = "macos")]
fn all_pids() -> Vec<i32> {
    // SAFETY: with no buffer the call only counts; then it fills at most
    // the bytes given and returns how many pids it wrote.
    unsafe {
        let n = libc::proc_listallpids(std::ptr::null_mut(), 0);
        if n <= 0 {
            return Vec::new();
        }
        let mut buf = vec![0 as libc::pid_t; n as usize + 64];
        let bytes = (buf.len() * std::mem::size_of::<libc::pid_t>()) as libc::c_int;
        let got = libc::proc_listallpids(buf.as_mut_ptr() as *mut libc::c_void, bytes);
        buf.truncate(got.max(0) as usize);
        buf
    }
}

#[cfg(not(target_os = "macos"))]
fn all_pids() -> Vec<i32> {
    let Ok(rd) = std::fs::read_dir("/proc") else { return Vec::new() };
    rd.flatten().filter_map(|e| e.file_name().to_str().and_then(|s| s.parse().ok())).collect()
}

/// The arguments `pid` runs with, each ending in a NUL, read into `buf`
/// (whose length is the most the system gives: macOS `KERN_ARGMAX`);
/// `None` when they cannot be read.
#[cfg(target_os = "macos")]
fn proc_args(pid: i32, buf: &mut [u8]) -> Option<Vec<u8>> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    let mut len = buf.len();
    // SAFETY: a three-level name and an out buffer of `len` bytes; the
    // kernel writes at most `len` and sets it to what it wrote.
    if unsafe { libc::sysctl(mib.as_mut_ptr(), 3, buf.as_mut_ptr().cast(), &mut len, std::ptr::null_mut(), 0) } != 0 {
        return None;
    }
    // argc, the executable's path, NULs up to the first argument, the
    // arguments (the environment follows them and is left out).
    let buf = buf.get(..len)?;
    let argc = usize::try_from(i32::from_ne_bytes(buf.get(..4)?.try_into().ok()?)).ok()?;
    let rest = &buf[4..];
    let path_end = rest.iter().position(|&b| b == 0)?;
    let first = path_end + rest[path_end..].iter().position(|&b| b != 0)?;
    let mut out = Vec::new();
    for a in rest[first..].split(|&b| b == 0).take(argc) {
        out.extend_from_slice(a);
        out.push(0);
    }
    Some(out)
}

#[cfg(not(target_os = "macos"))]
fn proc_args(pid: i32, _buf: &mut [u8]) -> Option<Vec<u8>> {
    std::fs::read(format!("/proc/{pid}/cmdline")).ok()
}

/// The size of the buffer [`proc_args`] reads into.
fn args_buffer() -> Vec<u8> {
    #[cfg(target_os = "macos")]
    {
        let mut argmax: libc::c_int = 0;
        let mut len = std::mem::size_of::<libc::c_int>();
        let mut mib = [libc::CTL_KERN, libc::KERN_ARGMAX];
        // SAFETY: a two-level name and an int-sized out buffer whose size
        // `len` gives.
        let rc = unsafe { libc::sysctl(mib.as_mut_ptr(), 2, (&mut argmax as *mut libc::c_int).cast(), &mut len, std::ptr::null_mut(), 0) };
        vec![0u8; if rc == 0 && argmax > 0 { argmax as usize } else { 1 << 20 }]
    }
    #[cfg(not(target_os = "macos"))]
    {
        Vec::new()
    }
}

/// The processes this helper and its engines started: every process whose
/// chain of parents leads to the helper, by pid and start time. A process
/// stays in the set once seen, so one that loses its parent afterwards
/// (the system's first process adopts it) is still held, and so is each
/// process it starts later, as long as a reading sees it with its parent.
#[derive(Default)]
struct Descendants {
    known: std::collections::HashMap<i32, ProcStat>,
}

impl Descendants {
    /// Read the process table and add what descends from this process or
    /// from a process already held that still runs.
    fn refresh(&mut self) {
        let table: std::collections::HashMap<i32, ProcStat> = all_pids().into_iter().filter_map(|p| proc_stat(p).map(|s| (p, s))).collect();
        self.add_from(std::process::id() as i32, &table);
    }

    /// [`Descendants::refresh`] on a given table, for the process `me`.
    fn add_from(&mut self, me: i32, table: &std::collections::HashMap<i32, ProcStat>) {
        loop {
            let mut added = false;
            for (&pid, st) in table {
                if pid <= 1 || pid == me || self.known.get(&pid).is_some_and(|k| k.start == st.start) {
                    continue;
                }
                // Its parent is this process, or one held that still runs
                // (the same start time: not another process with its pid).
                let ours = st.ppid == me || self.known.get(&st.ppid).is_some_and(|k| table.get(&st.ppid).is_some_and(|t| t.start == k.start));
                if ours {
                    self.known.insert(pid, *st);
                    added = true;
                }
            }
            if !added {
                return;
            }
        }
    }

    /// The held processes that still run, in pid order.
    fn running(&self) -> Vec<i32> {
        let mut v: Vec<i32> = self.known.iter().filter(|(&p, s)| proc_stat(p).is_some_and(|n| n.start == s.start)).map(|(&p, _)| p).collect();
        v.sort_unstable();
        v
    }

    /// End every held process that still runs: SIGTERM, SIGKILL to those
    /// left `TERM_WAIT` later, and a wait until all are gone, `GONE_WAIT`
    /// at most.
    fn end(&self) {
        let mut left = self.running();
        if left.is_empty() {
            return;
        }
        log!(Level::Info, "ending {} processes the engine left running: {left:?}", left.len());
        let signal = |pids: &[i32], sig: libc::c_int| {
            for &p in pids {
                // Still the process held (not another with its pid).
                if self.known.get(&p).is_some_and(|s| proc_stat(p).is_some_and(|n| n.start == s.start)) {
                    // SAFETY: a signal to one process this helper or its
                    // engine started, by its pid, checked just above.
                    unsafe { libc::kill(p, sig) };
                }
            }
        };
        signal(&left, libc::SIGTERM);
        let t = Instant::now();
        let mut killed = false;
        loop {
            std::thread::sleep(Duration::from_millis(2));
            left = self.running();
            if left.is_empty() {
                break;
            }
            if !killed && t.elapsed() >= TERM_WAIT {
                log!(Level::Warn, "still running {} ms after SIGTERM: {left:?}; ending them", TERM_WAIT.as_millis());
                signal(&left, libc::SIGKILL);
                killed = true;
            }
            if t.elapsed() >= GONE_WAIT {
                log!(Level::Warn, "processes the engine left still run after {} ms: {left:?}", GONE_WAIT.as_millis());
                return;
            }
        }
        log!(Level::Debug, "the processes the engine left are gone after {:.1} ms", t.elapsed().as_secs_f64() * 1000.0);
    }
}

/// How long a process the engine left has to end on SIGTERM.
const TERM_WAIT: Duration = Duration::from_millis(500);
/// How long the helper waits for the processes the engine left, in all.
const GONE_WAIT: Duration = Duration::from_secs(2);
/// How long the helper waits for a process that names its temp dir and is
/// not of its own tree (a browser's crash handler, which leaves it at its
/// start and ends by itself once its browser is gone).
const NAMING_WAIT: Duration = Duration::from_millis(500);

/// The processes whose arguments name `dir`, but for this one.
fn procs_naming(dir: &std::path::Path) -> Vec<i32> {
    use std::os::unix::ffi::OsStrExt;
    let needle = dir.as_os_str().as_bytes();
    let me = std::process::id() as i32;
    let mut buf = args_buffer();
    let mut v: Vec<i32> = all_pids()
        .into_iter()
        .filter(|&p| p > 1 && p != me)
        .filter(|&p| proc_args(p, &mut buf).is_some_and(|a| !needle.is_empty() && a.windows(needle.len()).any(|w| w == needle)))
        .filter(|&p| proc_stat(p).is_some())
        .collect();
    v.sort_unstable();
    v
}

/// End the engine and then, before the helper's temp dir `tmp` goes,
/// every process the engine left running: what descends from the helper
/// is read before the engine ends and again while it ends (a process that
/// leaves its process group, or whose parent ends first, is still held by
/// its pid and start time), and ended once the engine is gone. A process
/// outside that tree whose arguments name the temp dir (a browser's crash
/// handler) ends by itself with its browser: the helper only waits for
/// it. An engine without processes of its own costs two readings of the
/// process table.
fn end_engine(eng: &mut dyn engine::Engine, tmp: &std::path::Path) {
    use std::sync::atomic::AtomicBool;
    use std::sync::Mutex;
    let mut first = Descendants::default();
    first.refresh();
    if first.known.is_empty() {
        eng.shutdown();
        // What the shutdown itself started and left.
        first.refresh();
        first.end();
        return;
    }
    let held = Arc::new(Mutex::new(first));
    let stop = Arc::new(AtomicBool::new(false));
    let (h, s) = (held.clone(), stop.clone());
    let watcher = std::thread::Builder::new().name("jnv-web-procs".into()).spawn(move || {
        while !s.load(Ordering::Relaxed) {
            let t = Instant::now();
            h.lock().unwrap_or_else(|e| e.into_inner()).refresh();
            // Never more than a fifth of one CPU.
            std::thread::sleep((t.elapsed() * 4).max(Duration::from_millis(10)));
        }
    });
    eng.shutdown();
    stop.store(true, Ordering::Relaxed);
    if let Ok(w) = watcher {
        let _ = w.join();
    }
    let mut held = held.lock().unwrap_or_else(|e| e.into_inner());
    held.refresh();
    held.end();
    let t = Instant::now();
    let mut naming = procs_naming(tmp);
    while !naming.is_empty() && t.elapsed() < NAMING_WAIT {
        std::thread::sleep(Duration::from_millis(5));
        naming.retain(|&p| proc_stat(p).is_some());
    }
    if !naming.is_empty() {
        log!(Level::Warn, "processes naming the temp dir still run after {} ms: {naming:?}", NAMING_WAIT.as_millis());
    }
}

fn borrowed(fd: RawFd) -> BorrowedFd<'static> {
    // SAFETY: fd 3 is opened before the helper starts and is never closed
    // while it runs.
    unsafe { BorrowedFd::borrow_raw(fd) }
}

fn serve() -> i32 {
    // Before anything opens a descriptor: inherit nothing above the socket.
    close_fds_above_3();
    // SAFETY: plain signal setup at start, before any thread exists.
    unsafe { libc::signal(libc::SIGPIPE, libc::SIG_IGN) };
    devnull_on(0, libc::O_RDONLY);
    devnull_on(1, libc::O_WRONLY);
    std::panic::set_hook(Box::new(|info| {
        log!(Level::Error, "internal error: {info}");
        std::process::exit(EXIT_INTERNAL);
    }));
    if std::env::var("JUPYNVIM_WEB_LOG").is_ok_and(|v| v == "debug") {
        log::set_level(Level::Debug);
    }
    rotate_log();
    // SAFETY: fcntl only queries fd 3.
    if unsafe { libc::fcntl(SOCK, libc::F_GETFD) } < 0 {
        log!(Level::Error, "fd 3 is not open: start the helper with its socket on fd 3");
        return EXIT_PROTOCOL;
    }
    let sock = borrowed(SOCK);
    // The reader thread blocks in recvmsg, so the socket must be blocking
    // even when it was handed over with O_NONBLOCK (a file status flag that
    // travels with the open socket).
    if let Err(e) = set_blocking(SOCK) {
        log!(Level::Error, "cannot make fd 3 blocking: {e}");
        return EXIT_PROTOCOL;
    }
    let _ = proto::set_cloexec(sock);
    let _ = proto::set_nosigpipe(sock);
    let term = match term_pipe() {
        Ok(fd) => fd,
        Err(e) => {
            log!(Level::Error, "cannot set up SIGTERM handling: {e}");
            return EXIT_INTERNAL;
        }
    };
    log!(Level::Info, "jupynvim-web {VERSION} serving");

    let mut reader = Reader::new();
    let hello = match read_hello(&mut reader, term.as_raw_fd()) {
        Ok(Some(m)) => m,
        Ok(None) => {
            log!(Level::Info, "SIGTERM before the hello; exiting");
            return 0;
        }
        Err(code) => return code,
    };
    let v: Value = match serde_json::from_slice(&hello.head) {
        Ok(v @ Value::Object(_)) => v,
        _ => {
            reply_error(0, "the hello head is not a JSON object", "bad_request", None);
            log!(Level::Error, "the hello head is not a JSON object");
            return EXIT_PROTOCOL;
        }
    };
    if let Some(l) = v["log"].as_str().and_then(Level::parse) {
        if !log::enabled(Level::Debug) || l == Level::Debug {
            log::set_level(l);
        }
    }
    let want = v["want"].as_str().unwrap_or("");
    if want != VERSION {
        let why = format!("this helper is version {VERSION}, the plugin wants {want:?}: rebuild or reinstall the helper");
        reply_error(0, &why, "version", None);
        log!(Level::Error, "{}", host::cut_text(&why));
        return EXIT_VERSION;
    }
    let pref = v["engine"].as_str().unwrap_or("auto");
    if !engine::known_preference(pref) {
        let why = format!("unknown engine {pref:?}: {}", engine::PREFERENCES);
        reply_error(0, &why, "bad_request", None);
        log!(Level::Error, "{}", host::cut_text(&why));
        return EXIT_PROTOCOL;
    }
    let max_fps = v["max_fps"].as_u64().unwrap_or(30).clamp(1, 240) as u32;
    let render_views = v["render_views"].as_u64().unwrap_or(2).clamp(1, 8) as usize;
    // Tests: each RENDER, VIEW_OPEN and VIEW_LOAD reply names the FNV-1a 64
    // of the body received (`sum`), and the test engine's hello answer can
    // wait (`delay_ms`, at most 5000), so a start stays in progress. Chrome
    // emulates `chrome_pad` (a whole 0 to 4, default 0) CSS pixels more
    // than each side of a view, a Chrome laying out another viewport than
    // the view's, while the frame stays the view's; and with `net_log` (an
    // absolute path prefix) each Chrome writes its NetLog to
    // `<prefix>-<n>.json` (a relative one is ignored with a warning).
    let sums = v["sums"].as_bool().unwrap_or(false);
    let delay = Duration::from_millis(v["delay_ms"].as_u64().unwrap_or(0).min(5000));
    let (chrome_tests, warning) = chrome_tests(&v);
    if let Some(w) = warning {
        log!(Level::Warn, "{w}");
    }
    // The browser sandbox: on unless the hello says false (web.sandbox).
    let sandbox = v["sandbox"].as_bool().unwrap_or(true);
    // The first request's scale, when the library knew one: a Chrome's real
    // scale (`chrome.rs`).
    let scale = v["scale"].as_f64().filter(|s| (0.1..=8.0).contains(s)).unwrap_or(1.0);
    let chrome: Vec<String> =
        v["chrome"].as_array().map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect()).unwrap_or_default();

    // The helper's own temp dir (WebKit's rule store, Chrome's profile),
    // after removing those of helpers that are gone.
    let base = std::env::temp_dir();
    sweep_stale_tmpdirs(&base);
    let tmp = match make_tmpdir(&base) {
        Ok(p) => TmpDir(p),
        Err(e) => {
            let why = format!("cannot make a temp dir under {}: {e}", base.display());
            reply_error(0, &why, "engine", None);
            log!(Level::Error, "{why}");
            return EXIT_INTERNAL;
        }
    };
    engine::set_tmpdir(tmp.0.clone());

    let (tx, rx) = mpsc::channel::<HostInput>();
    // The wake of the engine's main loop: none for the channel loop (it
    // blocks on the channel itself), a posted turn for a native loop.
    let htx = HostTx::new(tx, Arc::new(engine::wake));
    let (mut eng, passed) = match engine::select(pref, &chrome, &htx, sandbox, scale, &chrome_tests) {
        Ok(e) => e,
        Err(reasons) => {
            let rs: Vec<Value> = reasons.iter().map(|(e, why)| json!({ "engine": e, "why": why })).collect();
            let why = format!("no web engine is available for {pref:?}");
            reply_error(0, &why, "no_engine", Some(json!(rs)));
            log!(Level::Error, "{why}: {reasons:?}");
            return EXIT_NO_ENGINE;
        }
    };
    if !delay.is_zero() && eng.name() == "fake" {
        log!(Level::Debug, "the hello's answer waits {} ms, as it asks", delay.as_millis());
        if wait_term(term.as_raw_fd(), delay) {
            log!(Level::Info, "SIGTERM before the hello was answered; exiting");
            end_engine(eng.as_mut(), &tmp.0);
            return 0;
        }
    }
    let reasons: Vec<Value> = passed.iter().map(|(e, why)| json!({ "engine": e, "why": why })).collect();
    let ok = json!({
        "ok": true, "engine": eng.name(), "engine_version": eng.version(), "version": VERSION,
        "pid": std::process::id(), "proto": proto::PROTO, "reasons": reasons,
    });
    if let Err(e) = proto::send(sock, &Msg { op: proto::REPLY, head: ok.to_string().into_bytes(), ..Msg::default() }) {
        log!(Level::Error, "cannot answer the hello: {e}");
        end_engine(eng.as_mut(), &tmp.0);
        return 0;
    }
    log!(Level::Info, "engine {} ({}) ready; max_fps {max_fps}, render_views {render_views}, sandbox {sandbox}", eng.name(), eng.version());

    // Writer: everything the host sends, in order. The host never hands it
    // a message outside the limits; if one came anyway it is answered or
    // dropped here (`host::within_limits`), never allowed to stop the
    // writer. Only a failed write to the socket ends it.
    let (out_tx, out_rx) = mpsc::channel::<Msg>();
    let (done_tx, done_rx) = mpsc::channel::<()>();
    let writer = std::thread::Builder::new().name("jnv-web-w".into()).spawn(move || {
        for m in out_rx {
            let Some(m) = host::within_limits(m) else { continue };
            log!(Level::Debug, "send op {} job {} view {} fd {}", m.op, m.job, m.view, m.fd.is_some());
            if let Err(e) = proto::send(borrowed(SOCK), &m) {
                log!(Level::Warn, "write to the library failed: {e}");
                break;
            }
        }
        let _ = done_tx.send(());
    });
    // Reader: frames from the library, end of file, protocol errors.
    let rtx = htx.clone();
    let reader_thread = std::thread::Builder::new().name("jnv-web-r".into()).spawn(move || loop {
        match reader.read_msg(borrowed(SOCK)) {
            Ok(Some(m)) => rtx.send(HostInput::Lib(m)),
            Ok(None) => return rtx.send(HostInput::Eof),
            Err(e) => {
                match e.kind() {
                    io::ErrorKind::UnexpectedEof | io::ErrorKind::ConnectionReset => rtx.send(HostInput::Eof),
                    _ => rtx.send(HostInput::Bad(e.to_string())),
                }
                return;
            }
        }
    });
    // SIGTERM: the handler writes a byte, this thread turns it into input.
    let ttx = htx.clone();
    let term_thread = std::thread::Builder::new().name("jnv-web-sig".into()).spawn(move || {
        let mut b = [0u8; 1];
        loop {
            // SAFETY: read into a live 1-byte buffer from our own pipe.
            let n = unsafe { libc::read(term.as_raw_fd(), b.as_mut_ptr() as *mut libc::c_void, 1) };
            if n == 1 {
                return ttx.send(HostInput::Term);
            }
            if n == 0 || io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                return;
            }
        }
    });
    if writer.is_err() || reader_thread.is_err() || term_thread.is_err() {
        log!(Level::Error, "cannot start the helper's threads");
        return EXIT_INTERNAL;
    }
    drop(htx);

    let mut host = Host::new(HostConfig { max_fps, render_views, sums }, rx, out_tx);
    let (code, host, mut eng) = match eng.loop_kind() {
        engine::LoopKind::Channel => {
            let code = engine::run_channel_loop(&mut host, eng.as_mut());
            (code, host, eng)
        }
        #[cfg(target_os = "macos")]
        engine::LoopKind::Cocoa => engine::mac::run_cocoa(host, eng),
        #[cfg(not(target_os = "macos"))]
        engine::LoopKind::Cocoa => {
            log!(Level::Error, "the engine needs the Cocoa loop, which this system has not");
            (EXIT_INTERNAL, host, eng)
        }
        #[cfg(target_os = "linux")]
        engine::LoopKind::Glib => {
            let (code, d, eng) = engine::glib::run_glib(engine::glib::HostDriver(host), eng);
            (code, d.0, eng)
        }
        #[cfg(not(target_os = "linux"))]
        engine::LoopKind::Glib => {
            log!(Level::Error, "the engine needs the GLib loop, which this build has not");
            (EXIT_INTERNAL, host, eng)
        }
    };
    end_engine(eng.as_mut(), &tmp.0);
    // The temp dir before the wait below: the library ends a helper that
    // takes over 2 s to go, and nothing may be left of it then.
    drop(tmp);
    // Let the writer send what is queued (a shutdown's reply), briefly.
    drop(host);
    let _ = done_rx.recv_timeout(Duration::from_millis(500));
    log!(Level::Info, "exiting with {code}");
    code
}

/// Wait for the first message, which must be a hello, at most 10 s.
/// `Ok(None)`: SIGTERM came first. `Err(code)`: the exit code.
/// The hello's Chrome test settings (`chrome_pad`, `net_log`; see `main`),
/// and the warning a relative `net_log` gets.
fn chrome_tests(v: &Value) -> (engine::chrome::ChromeTests, Option<String>) {
    let pad = v["chrome_pad"].as_u64().unwrap_or(0).min(4) as u32;
    let (net_log, warning) = match v["net_log"].as_str().map(std::path::PathBuf::from) {
        Some(p) if p.is_absolute() => (Some(p), None),
        Some(p) => (None, Some(format!("the hello's net_log {} is not an absolute path; no NetLog", host::cut_text(&p.display().to_string())))),
        None => (None, None),
    };
    (engine::chrome::ChromeTests { pad, net_log }, warning)
}

fn read_hello(reader: &mut Reader, term: RawFd) -> Result<Option<Msg>, i32> {
    let end = Instant::now() + HELLO_WAIT;
    loop {
        match reader.take_buffered() {
            Ok(Some(m)) if m.op == proto::HELLO => return Ok(Some(m)),
            Ok(Some(m)) => {
                log!(Level::Error, "the first message is op {}, not hello; exiting", m.op);
                return Err(EXIT_PROTOCOL);
            }
            Ok(None) => {}
            Err(e) => {
                log!(Level::Error, "protocol error before the hello: {e}; exiting");
                return Err(EXIT_PROTOCOL);
            }
        }
        let left = end.saturating_duration_since(Instant::now());
        if left.is_zero() {
            log!(Level::Error, "no hello within {} s; exiting", HELLO_WAIT.as_secs());
            return Err(EXIT_PROTOCOL);
        }
        let mut p =
            [libc::pollfd { fd: SOCK, events: libc::POLLIN, revents: 0 }, libc::pollfd { fd: term, events: libc::POLLIN, revents: 0 }];
        // SAFETY: two valid pollfds.
        let rc = unsafe { libc::poll(p.as_mut_ptr(), 2, left.as_millis().min(i32::MAX as u128) as i32) };
        if rc < 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            log!(Level::Error, "poll failed before the hello: {}", io::Error::last_os_error());
            return Err(EXIT_PROTOCOL);
        }
        if p[1].revents != 0 {
            return Ok(None);
        }
        if p[0].revents != 0 {
            match reader.fill(borrowed(SOCK)) {
                Ok(0) => {
                    log!(Level::Error, "the library closed the connection before the hello; exiting");
                    return Err(EXIT_PROTOCOL);
                }
                Ok(_) => {}
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => {
                    log!(Level::Error, "protocol error before the hello: {e}; exiting");
                    return Err(EXIT_PROTOCOL);
                }
            }
        }
    }
}

/// Wait `d` unless SIGTERM comes first (its pipe `term` turns readable):
/// true when it came.
fn wait_term(term: RawFd, d: Duration) -> bool {
    let end = Instant::now() + d;
    loop {
        let left = end.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return false;
        }
        let mut p = libc::pollfd { fd: term, events: libc::POLLIN, revents: 0 };
        // SAFETY: one valid pollfd.
        let rc = unsafe { libc::poll(&mut p, 1, left.as_millis().clamp(1, i32::MAX as u128) as i32) };
        if rc > 0 && p.revents != 0 {
            return true;
        }
    }
}

fn reply_error(job: u64, why: &str, code: &str, reasons: Option<Value>) {
    let mut head = json!({ "error": host::cut_text(why), "code": code });
    if let Some(r) = reasons {
        head["reasons"] = r;
    }
    let m = Msg { op: proto::REPLY, flags: proto::F_ERROR, job, head: head.to_string().into_bytes(), ..Msg::default() };
    if let Err(e) = proto::send(borrowed(SOCK), &m) {
        log!(Level::Warn, "cannot send the error reply: {e}");
    }
}

/// Close every descriptor above 3 the helper may have inherited.
fn close_fds_above_3() {
    #[cfg(target_os = "linux")]
    {
        // SAFETY: close_range on our own descriptor table.
        if unsafe { libc::syscall(libc::SYS_close_range, 4u32, u32::MAX, 0u32) } == 0 {
            return;
        }
    }
    let dir = if cfg!(target_os = "linux") { "/proc/self/fd" } else { "/dev/fd" };
    // The listing's own descriptor is closed when the iterator is dropped
    // at the end of this statement; closing its number again below is a
    // harmless EBADF (nothing else runs yet to reuse it).
    let listed: Option<Vec<i32>> =
        std::fs::read_dir(dir).ok().map(|rd| rd.filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok()).collect());
    match listed {
        Some(fds) => {
            for fd in fds.into_iter().filter(|&fd| fd > SOCK) {
                // SAFETY: closing an inherited descriptor nothing here owns.
                unsafe { libc::close(fd) };
            }
        }
        None => {
            // SAFETY: sysconf has no preconditions.
            let max = unsafe { libc::sysconf(libc::_SC_OPEN_MAX) };
            let max = if max <= 0 || max > 1 << 20 { 1 << 16 } else { max as i32 };
            for fd in SOCK + 1..max {
                // SAFETY: as above.
                unsafe { libc::close(fd) };
            }
        }
    }
}

/// Clear `O_NONBLOCK` on `fd`.
fn set_blocking(fd: RawFd) -> io::Result<()> {
    // SAFETY: fcntl on a descriptor checked to be open.
    let fl = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if fl < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: as above.
    if fl & libc::O_NONBLOCK != 0 && unsafe { libc::fcntl(fd, libc::F_SETFL, fl & !libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Point `fd` at /dev/null.
fn devnull_on(fd: RawFd, flags: libc::c_int) {
    // SAFETY: open and dup2 with a static C string; the temporary
    // descriptor is closed unless it already is `fd`.
    unsafe {
        let n = libc::open(c"/dev/null".as_ptr(), flags | libc::O_CLOEXEC);
        if n >= 0 && n != fd {
            libc::dup2(n, fd);
            libc::close(n);
        } else if n == fd {
            // Opened straight onto fd: keep it inheritable like a std fd.
            let fl = libc::fcntl(fd, libc::F_GETFD);
            libc::fcntl(fd, libc::F_SETFD, fl & !libc::FD_CLOEXEC);
        }
    }
}

/// The path of the regular file on stderr, if it is one.
fn stderr_path() -> Option<std::path::PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let mut buf = vec![0u8; libc::PATH_MAX as usize + 1];
        // SAFETY: F_GETPATH writes a NUL-terminated path of at most
        // MAXPATHLEN bytes into the buffer.
        if unsafe { libc::fcntl(2, libc::F_GETPATH, buf.as_mut_ptr()) } != 0 {
            return None;
        }
        let end = buf.iter().position(|&b| b == 0)?;
        use std::os::unix::ffi::OsStrExt;
        Some(std::path::PathBuf::from(std::ffi::OsStr::from_bytes(&buf[..end])))
    }
    #[cfg(not(target_os = "macos"))]
    {
        std::fs::read_link("/proc/self/fd/2").ok()
    }
}

/// Move a log above 5 MiB aside to `<log>.1` and continue in a fresh one.
fn rotate_log() {
    // SAFETY: fstat into a zeroed stat on fd 2.
    let st = unsafe {
        let mut st: libc::stat = std::mem::zeroed();
        if libc::fstat(2, &mut st) != 0 {
            return;
        }
        st
    };
    if st.st_mode & libc::S_IFMT != libc::S_IFREG || (st.st_size as u64) <= LOG_ROTATE_BYTES {
        return;
    }
    let Some(path) = stderr_path() else { return };
    let mut old = path.clone().into_os_string();
    old.push(".1");
    if std::fs::rename(&path, &old).is_err() {
        return;
    }
    use std::os::unix::ffi::OsStrExt;
    let Ok(c) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return };
    // SAFETY: open with a valid C string, then dup2 onto stderr.
    unsafe {
        let fd = libc::open(c.as_ptr(), libc::O_WRONLY | libc::O_APPEND | libc::O_CREAT | libc::O_CLOEXEC, 0o600 as libc::c_uint);
        if fd >= 0 {
            libc::dup2(fd, 2);
            libc::close(fd);
        }
    }
    log!(Level::Info, "the log grew above {} MiB; the old one is {}", LOG_ROTATE_BYTES >> 20, std::path::Path::new(&old).display());
}

/// The write end the SIGTERM handler writes to.
static TERM_FD: AtomicI32 = AtomicI32::new(-1);

extern "C" fn on_sigterm(_: libc::c_int) {
    // Only async-signal-safe calls; errno is preserved for the code the
    // signal interrupted.
    let fd = TERM_FD.load(Ordering::Relaxed);
    if fd >= 0 {
        // SAFETY: errno access and write(2) are async-signal-safe.
        unsafe {
            let e = errno_ptr();
            let saved = *e;
            let b = 1u8;
            libc::write(fd, &b as *const u8 as *const libc::c_void, 1);
            *e = saved;
        }
    }
}

#[cfg(target_vendor = "apple")]
unsafe fn errno_ptr() -> *mut libc::c_int {
    libc::__error()
}

#[cfg(not(target_vendor = "apple"))]
unsafe fn errno_ptr() -> *mut libc::c_int {
    libc::__errno_location()
}

/// A pipe whose read end turns readable on SIGTERM.
fn term_pipe() -> io::Result<OwnedFd> {
    let mut p = [0 as RawFd; 2];
    // SAFETY: pipe into a 2-int array.
    if unsafe { libc::pipe(p.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: both descriptors were just created; the write end lives for
    // the life of the process (the handler may write at any time).
    let (r, w) = unsafe { (OwnedFd::from_raw_fd(p[0]), OwnedFd::from_raw_fd(p[1])) };
    use std::os::fd::AsFd;
    proto::set_cloexec(r.as_fd())?;
    proto::set_cloexec(w.as_fd())?;
    // SAFETY: fcntl on our own pipe's write end.
    unsafe {
        let fl = libc::fcntl(w.as_raw_fd(), libc::F_GETFL);
        libc::fcntl(w.as_raw_fd(), libc::F_SETFL, fl | libc::O_NONBLOCK);
    }
    TERM_FD.store(w.as_raw_fd(), Ordering::Relaxed);
    std::mem::forget(w);
    // SAFETY: installing a handler that only does async-signal-safe work.
    unsafe {
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = on_sigterm as *const () as usize;
        sa.sa_flags = libc::SA_RESTART;
        libc::sigemptyset(&mut sa.sa_mask);
        if libc::sigaction(libc::SIGTERM, &sa, std::ptr::null_mut()) != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(r)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    /// The hello's Chrome test settings: `chrome_pad` a whole 0 to 4
    /// (default 0, more is 4), `net_log` an absolute prefix only, a
    /// relative one ignored with a warning.
    #[test]
    fn the_hellos_chrome_test_settings() {
        let t = |v| {
            let (c, w) = super::chrome_tests(&v);
            (c.pad, c.net_log.map(|p| p.display().to_string()), w.is_some())
        };
        assert_eq!(t(json!({})), (0, None, false));
        assert_eq!(t(json!({ "chrome_pad": 1 })), (1, None, false));
        assert_eq!(t(json!({ "chrome_pad": 4 })), (4, None, false));
        assert_eq!(t(json!({ "chrome_pad": 9 })), (4, None, false));
        assert_eq!(t(json!({ "chrome_pad": -1 })), (0, None, false));
        assert_eq!(t(json!({ "chrome_pad": 1.5 })), (0, None, false));
        assert_eq!(t(json!({ "net_log": "/tmp/x/netlog" })), (0, Some("/tmp/x/netlog".to_string()), false));
        assert_eq!(t(json!({ "net_log": "x/netlog" })), (0, None, true));
        let (_, w) = super::chrome_tests(&json!({ "net_log": "x/netlog" }));
        assert_eq!(w.as_deref(), Some("the hello's net_log x/netlog is not an absolute path; no NetLog"));
    }

    /// A line of `/proc/<pid>/stat`: the parent is field 4 and the start
    /// time field 22, counted from after the name's last `)` (a name may
    /// hold spaces and parentheses); a process that has ended and waits to
    /// be reaped is gone.
    #[test]
    fn a_proc_stat_line_gives_the_parent_and_the_start_time() {
        use super::{parse_proc_stat, ProcStat};
        let line = |comm: &str, state: &str| format!("77 ({comm}) {state} 42 77 77 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 10 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0");
        assert_eq!(parse_proc_stat(&line("sleep", "S")), Some(ProcStat { ppid: 42, start: 987654 }));
        assert_eq!(parse_proc_stat(&line("a b) (c", "R")), Some(ProcStat { ppid: 42, start: 987654 }));
        assert_eq!(parse_proc_stat(&line("sleep", "Z")), None, "ended, not yet reaped");
        assert_eq!(parse_proc_stat("77 (cut) S 42 77"), None, "a line cut short");
        assert_eq!(parse_proc_stat("no name"), None);
    }

    /// What descends from the helper is held by pid and start time: its
    /// children and theirs; a held process that lost its parent stays, and
    /// what it starts later is added; another process that got a held
    /// process's pid, and what that one starts, never is.
    #[test]
    fn descendants_are_held_across_a_lost_parent_and_a_reused_pid() {
        use super::{Descendants, ProcStat};
        use std::collections::HashMap;
        let st = |ppid, start| ProcStat { ppid, start };
        let me = 100;
        let mut d = Descendants::default();
        // 200 is the helper's child, 300 its child; 400 is someone else's.
        let t1: HashMap<i32, ProcStat> = [(1, st(0, 1)), (me, st(50, 5)), (200, st(me, 10)), (300, st(200, 11)), (400, st(1, 12))].into();
        d.add_from(me, &t1);
        let mut held: Vec<i32> = d.known.keys().copied().collect();
        held.sort_unstable();
        assert_eq!(held, [200, 300]);
        // 200 ended: 300 now belongs to pid 1, and starts 500.
        let t2: HashMap<i32, ProcStat> = [(1, st(0, 1)), (me, st(50, 5)), (300, st(1, 11)), (500, st(300, 20)), (400, st(1, 12))].into();
        d.add_from(me, &t2);
        let mut held: Vec<i32> = d.known.keys().copied().collect();
        held.sort_unstable();
        assert_eq!(held, [200, 300, 500], "300 stays, 500 is its child");
        // Pid 200 now is another process (a later start), with a child of
        // its own: neither is the helper's.
        let t3: HashMap<i32, ProcStat> = [(1, st(0, 1)), (me, st(50, 5)), (200, st(1, 99)), (600, st(200, 100))].into();
        d.add_from(me, &t3);
        assert_eq!(d.known.get(&200), Some(&st(me, 10)), "the held 200 is the one that started at 10");
        assert!(!d.known.contains_key(&600), "600 descends from another process with pid 200");
        // The helper itself and pid 1 are never held.
        let t4: HashMap<i32, ProcStat> = [(1, st(me, 1)), (me, st(me, 5))].into();
        let mut e = Descendants::default();
        e.add_from(me, &t4);
        assert!(e.known.is_empty());
    }

    /// The real thing: a child that starts a process and ends leaves that
    /// process without its parent; it was seen with its parent, so it is
    /// still held, `end` ends it, and nothing held runs afterwards. Its
    /// arguments name what they held (`procs_naming`).
    #[test]
    fn a_process_that_lost_its_parent_is_ended() {
        use super::{proc_stat, procs_naming, Descendants};
        use std::process::{Command, Stdio};
        let marker = std::env::temp_dir().join(format!("jnv-web-unit-{}-{}", std::process::id(), line!()));
        // The shell starts a sleeper (the marker an argument it does not
        // use) and waits; the sleeper is this process's grandchild.
        let script = "/usr/bin/perl -e 'sleep 30' \"$1\" & wait";
        let mut child = Command::new("/bin/sh").args(["-c", script, "sh"]).arg(&marker).stdin(Stdio::null()).spawn().expect("sh");
        let pid = child.id() as i32;
        let me = std::process::id() as i32;
        let mut d = Descendants::default();
        let mut grandchild = None;
        for _ in 0..500 {
            d.refresh();
            grandchild = d.known.iter().find(|(_, s)| s.ppid == pid).map(|(&p, _)| p);
            if grandchild.is_some() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let grandchild = grandchild.expect("the shell's sleeper is found below it");
        assert!(d.known.get(&pid).is_some_and(|s| s.ppid == me), "the shell is this process's child");
        // Only this test's two processes: other tests of this process
        // have children of their own.
        d.known.retain(|&p, _| p == pid || p == grandchild);
        // The shell ends: its sleeper loses its parent.
        child.kill().expect("kill the shell");
        child.wait().expect("reap the shell");
        let mut adopted = false;
        for _ in 0..500 {
            adopted = proc_stat(grandchild).is_some_and(|s| s.ppid != pid);
            if adopted {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(adopted, "the sleeper {grandchild} has another parent once the shell is gone");
        assert_eq!(d.running(), [grandchild], "the sleeper is still held, the shell is gone");
        let mut naming = Vec::new();
        for _ in 0..200 {
            naming = procs_naming(&marker);
            if naming == [grandchild] {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert_eq!(naming, [grandchild], "the sleeper's arguments name {}", marker.display());
        let t = std::time::Instant::now();
        d.end();
        assert!(d.running().is_empty(), "nothing held runs after end ({:?})", t.elapsed());
        assert!(proc_stat(grandchild).is_none(), "the sleeper {grandchild} is gone");
        assert!(t.elapsed() < super::GONE_WAIT, "ended by SIGTERM well within the wait: {:?}", t.elapsed());
        assert!(procs_naming(&marker).is_empty());
    }
}
