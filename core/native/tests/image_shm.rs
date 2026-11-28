//! Who owns the objects an image job makes for the terminal, shared memory or
//! temporary files: the library, until the caller has their names (the
//! completion handed over by `jnv_poll`); then the caller. Closing a context,
//! or the process exiting, removes every object the library still owns, and a
//! job that runs on after the close makes no new one. The same for the
//! temporary file medium (a file under the temp folder, named for the terminal
//! and written with `O_EXCL`, mode 0600), which has its own tests below the
//! shared-memory ones (the lifetime tests run once for each kind).
//!
//! The objects are found by name the way the terminal finds them
//! (`/jnv<pid hex>_<counter hex>` with `shm_open`, or
//! `<temp folder>/tty-graphics-protocol-jnv<pid hex>_<counter hex>`), over the
//! counter range a test used: a QUERY before and after tells the range. The
//! tests of this file run one at a time (one process-wide counter and ledger).

use std::ffi::{c_char, CString};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::process::ExitStatusExt;
use std::process::{Command, Stdio};
use std::ptr::null_mut;
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use base64::Engine;

use jupynvim::runtime::abi::{JnvBuf, JnvDone, CANCELLED, FLAG_COPY, KIND_SLEEP, OK, PRIO_NORMAL};
use jupynvim::image::{isolate, shm};
use jupynvim::runtime::jobs::{run, JobCx, JobErr};

const PROBE: u32 = 1280;
const PREPARE: u32 = 1281;
const UNLINK: u32 = 1282;
const QUERY: u32 = 1283;
const SHM_STAT: u32 = 1287;

static SERIAL: Mutex<()> = Mutex::new(());

fn serial() -> std::sync::MutexGuard<'static, ()> {
    SERIAL.lock().unwrap_or_else(|e| e.into_inner())
}

fn fixture(name: &str) -> Vec<u8> {
    let p = format!("{}/../../tests/fixtures/images/{}", env!("CARGO_MANIFEST_DIR"), name);
    std::fs::read(&p).unwrap_or_else(|e| panic!("fixture {p}: {e}"))
}

/// The source stays valid for the rest of the process: submitted jobs read it in place.
fn leaked(name: &str) -> &'static [u8] {
    Box::leak(fixture(name).into_boxed_slice())
}

/// What a lifetime test makes: shared-memory objects, or the temporary files of the file medium.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    Shm,
    File,
}

impl Kind {
    /// The PREPARE medium that makes this kind.
    fn medium(self) -> u8 {
        match self {
            Kind::Shm => 0,
            Kind::File => 2,
        }
    }
    fn word(self) -> &'static str {
        match self {
            Kind::Shm => "shm",
            Kind::File => "file",
        }
    }
}

/// A PREPARE of `src` drawn at w x h on a canvas of the same size (one pixel
/// per cell), 4.9 MB for 1280 x 960, in this medium with the virtual placement.
fn prepare_req(src: &[u8], w: u32, h: u32, medium: u8, id: u32) -> Vec<u8> {
    prepare_req_flags(src, w, h, medium, 2, id)
}

fn prepare_req_flags(src: &[u8], w: u32, h: u32, medium: u8, flags: u8, id: u32) -> Vec<u8> {
    prepare_req_full(src, w, h, 0, medium, flags, 128, &[id])
}

#[allow(clippy::too_many_arguments)]
fn prepare_req_full(src: &[u8], w: u32, h: u32, mode: u8, medium: u8, flags: u8, cap_mb: u32, ids: &[u32]) -> Vec<u8> {
    let mut r = Vec::new();
    r.extend_from_slice(b"JIQ1");
    r.extend_from_slice(&1u32.to_le_bytes());
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    // enc auto, the mode, the medium, the flags, mime from the bytes
    r.extend_from_slice(&[0, mode, medium, flags, 0, 0]);
    for v in [w as u16, h as u16, 1, 1, 0] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for v in [w, h, 0, cap_mb, ids.len() as u32] {
        r.extend_from_slice(&v.to_le_bytes());
    }
    for id in ids {
        r.extend_from_slice(&id.to_le_bytes());
    }
    assert_eq!(r.len(), 60 + 4 * ids.len());
    r
}

/// The temp folder the library writes its files to.
fn dir() -> String {
    shm::temp_dir().expect("a temp folder the library can use")
}

/// A path (a file), not the name of a shared-memory object (which has no slash after its first).
fn is_file_name(name: &str) -> bool {
    name.len() > 1 && name[1..].contains('/')
}

/// Whether the object or file `name` exists (a file as `lstat` says, a link is not followed).
fn exists(name: &str) -> bool {
    if is_file_name(name) {
        return std::fs::symlink_metadata(name).is_ok();
    }
    let c = CString::new(name).unwrap();
    // SAFETY: a valid C string; the descriptor is closed at once.
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_RDONLY, 0);
        if fd >= 0 {
            libc::close(fd);
            true
        } else {
            false
        }
    }
}

fn remove(name: &str) -> bool {
    if is_file_name(name) {
        return std::fs::remove_file(name).is_ok();
    }
    let c = CString::new(name).unwrap();
    // SAFETY: a valid C string.
    unsafe { libc::shm_unlink(c.as_ptr()) == 0 }
}

fn name_of(kind: Kind, pid: u32, n: u64) -> String {
    match kind {
        Kind::Shm => format!("/jnv{pid:x}_{n:x}"),
        Kind::File => format!("{}/{}{pid:x}_{n:x}", dir(), shm::FILE_MARK),
    }
}

/// The counter of the next object this process makes: a QUERY makes one (its
/// name carries the counter) and it is removed again.
fn counter_now() -> u64 {
    let cancel = AtomicBool::new(false);
    let mut q = 7u32.to_le_bytes().to_vec();
    q.push(0);
    let o = run(QUERY, &q, &JobCx { cancel: &cancel, on_worker: false, shm: None }).expect("QUERY").unwrap();
    let len = o[0] as usize;
    let name = std::str::from_utf8(&o[1..1 + len]).unwrap().to_string();
    assert!(remove(&name), "the QUERY object {name} exists");
    let hex = name.rsplit('_').next().unwrap();
    u64::from_str_radix(hex, 16).unwrap()
}

/// The objects of `pid` that exist among counters `from..to`.
fn alive(kind: Kind, pid: u32, from: u64, to: u64) -> Vec<String> {
    (from..to).map(|n| name_of(kind, pid, n)).filter(|n| exists(n)).collect()
}

/// Remove what is left in the range, so a failing test leaves no objects.
fn sweep(kind: Kind, pid: u32, from: u64, to: u64) {
    for n in alive(kind, pid, from, to) {
        remove(&n);
    }
}

/// Every file of this process the library made in the temp folder, whatever its counter.
fn files_of(pid: u32) -> Vec<String> {
    let start = format!("{}{pid:x}_", shm::FILE_MARK);
    let mut v = Vec::new();
    for e in std::fs::read_dir(dir()).unwrap().flatten() {
        let n = e.file_name().to_string_lossy().to_string();
        if n.starts_with(&start) {
            v.push(format!("{}/{n}", dir()));
        }
    }
    v
}

fn open(workers: u32) -> *mut jupynvim::JnvCtx {
    let mut err: *mut JnvBuf = null_mut();
    // SAFETY: err is valid for a write.
    let ctx = unsafe { jupynvim::jnv_open(workers, &mut err) };
    assert!(!ctx.is_null());
    ctx
}

fn submit(ctx: *mut jupynvim::JnvCtx, req: &[u8]) -> u64 {
    let mut job = 0u64;
    // SAFETY: the request lives until the end of the test; its source is leaked.
    let st = unsafe { jupynvim::jnv_submit(ctx, PREPARE, 1, req.as_ptr() as *const c_char, req.len(), &mut job) };
    assert_eq!(st, OK);
    job
}

/// The shared-memory names of a PREPARE answer (JIR1).
fn names_of(o: &[u8]) -> Vec<String> {
    assert_eq!(&o[..4], b"JIR1");
    let u32at = |at: usize| u32::from_le_bytes(o[at..at + 4].try_into().unwrap()) as usize;
    let nframes = u32at(8);
    let mut at = 24;
    for _ in 0..nframes {
        at += 8 + u32at(at + 4);
    }
    let nn = u32at(at);
    at += 4;
    let mut names = Vec::new();
    for _ in 0..nn {
        let l = o[at] as usize;
        names.push(String::from_utf8(o[at + 1..at + 1 + l].to_vec()).unwrap());
        at += 1 + l;
    }
    names
}

/// Poll until `want` completions arrived (all kept, with their results).
fn poll_n(ctx: *mut jupynvim::JnvCtx, want: usize, limit: Duration) -> Vec<(u64, i32, Vec<u8>)> {
    let t = Instant::now();
    let mut out = Vec::new();
    while out.len() < want {
        let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 8];
        // SAFETY: an open context and room for 8 completions.
        let n = unsafe { jupynvim::jnv_poll(ctx, done.as_mut_ptr(), 8) };
        for d in &done[..n] {
            let bytes = if d.result.is_null() {
                Vec::new()
            } else {
                // SAFETY: a buffer the library handed out, freed right after the copy.
                let b = unsafe { std::slice::from_raw_parts((*d.result).ptr, (*d.result).len).to_vec() };
                unsafe { jupynvim::jnv_buf_free(d.result) };
                b
            };
            out.push((d.job, d.status, bytes));
        }
        assert!(t.elapsed() < limit, "only {} of {want} completions after {:?}", out.len(), limit);
        if n == 0 {
            std::thread::sleep(Duration::from_millis(2));
        }
    }
    out
}

const JOBS: usize = 64;

fn closing_a_context_while_prepares_run_leaves_no_object_for(kind: Kind) {
    let _g = serial();
    let pid = std::process::id();
    let src = leaked("plot.png");
    let before = counter_now();
    let ctx = open(2);
    let req = prepare_req(src, 1280, 960, kind.medium(), 0x00ab_cdef);
    for _ in 0..JOBS {
        submit(ctx, &req);
    }
    // two workers draw 4.9 MB canvases: wait until some are done and not polled
    // (their objects exist, held by the library), others still run
    let t = Instant::now();
    loop {
        let now = counter_now();
        if alive(kind, pid, before + 1, now).len() >= 3 {
            break;
        }
        assert!(t.elapsed() < Duration::from_secs(20), "no object was made");
        std::thread::sleep(Duration::from_millis(2));
    }
    // SAFETY: an open context, closed once.
    unsafe { jupynvim::jnv_close(ctx) };
    let after = counter_now();
    let left = alive(kind, pid, before + 1, after);
    sweep(kind, pid, before + 1, after);
    assert!(left.is_empty(), "objects left behind by the close: {left:?}");
    // the workers go on with the job they run and make no new object: wait for them to end
    std::thread::sleep(Duration::from_millis(400));
    let end = counter_now();
    let late = alive(kind, pid, after + 1, end);
    sweep(kind, pid, after + 1, end);
    assert!(late.is_empty(), "a job made an object after the close: {late:?}");
}

fn a_child_that_exits_with_jobs_running_leaves_no_object_for(kind: Kind) {
    let _g = serial();
    let exe = std::env::current_exe().unwrap();
    let mut child = Command::new(exe)
        .args(["--exact", "child_main", "--ignored", "--nocapture", "--test-threads=1"])
        .env("JNV_SHM_CHILD", kind.word())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn the test binary");
    let pid = child.id();
    let mut text = String::new();
    {
        use std::io::Read;
        child.stdout.take().unwrap().read_to_string(&mut text).unwrap();
    }
    let status = child.wait().unwrap();
    // the child said how many objects were there when it exited
    // (the harness prints "test child_main ... " before the child's own line)
    let made: usize = text
        .split("JNV_SHM_CHILD made ")
        .nth(1)
        .and_then(|v| v.lines().next())
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or_else(|| panic!("the child did not report (status {status:?}, signal {:?}): {text}", status.signal()));
    assert!(made >= 3, "the child held {made} {} objects when it exited: the check proves nothing", kind.word());
    let left = alive(kind, pid, 1, 400);
    sweep(kind, pid, 1, 400);
    assert!(left.is_empty(), "objects left behind by the exit: {left:?}");
}

/// The child of the test above: jobs running, completions not polled, then `exit`. The variable
/// says which medium it makes its objects in.
#[test]
#[ignore]
fn child_main() {
    let kind = match std::env::var("JNV_SHM_CHILD").as_deref() {
        Ok("shm") => Kind::Shm,
        Ok("file") => Kind::File,
        _ => return,
    };
    let pid = std::process::id();
    let src = leaked("plot.png");
    let ctx = open(2);
    let req = prepare_req(src, 1280, 960, kind.medium(), 0x00ab_cdef);
    for _ in 0..JOBS {
        submit(ctx, &req);
    }
    let t = Instant::now();
    loop {
        let now = counter_now();
        if alive(kind, pid, 1, now).len() >= 3 {
            break;
        }
        assert!(t.elapsed() < Duration::from_secs(20));
        std::thread::sleep(Duration::from_millis(2));
    }
    let now = counter_now();
    println!("JNV_SHM_CHILD made {}", alive(kind, pid, 1, now).len());
    use std::io::Write;
    let _ = std::io::stdout().flush();
    // no jnv_close: the process just exits while jobs run
    std::process::exit(0);
}

fn polled_names_belong_to_the_caller_until_it_unlinks_them_for(kind: Kind) {
    let _g = serial();
    let pid = std::process::id();
    let src = leaked("plot.png");
    let before = counter_now();
    let ctx = open(2);
    let req = prepare_req(src, 640, 480, kind.medium(), 0x00ab_cdef);
    let n = 8;
    for _ in 0..n {
        submit(ctx, &req);
    }
    let done = poll_n(ctx, n, Duration::from_secs(30));
    let mut names = Vec::new();
    for (job, status, bytes) in &done {
        assert_eq!(*status, OK, "job {job}");
        names.extend(names_of(bytes));
    }
    assert_eq!(names.len(), n);
    for nm in &names {
        assert!(exists(nm), "{nm} exists after the poll handed it over");
    }
    // closing the context does not take them back: the caller has their names
    // SAFETY: an open context, closed once.
    unsafe { jupynvim::jnv_close(ctx) };
    for nm in &names {
        assert!(exists(nm), "{nm} survives the close once polled");
    }
    // the caller unlinks them (UNLINK, as the editor does) and they are gone
    let mut req = (names.len() as u16).to_le_bytes().to_vec();
    for nm in &names {
        req.push(nm.len() as u8);
        req.extend_from_slice(nm.as_bytes());
    }
    let cancel = AtomicBool::new(false);
    let o = run(UNLINK, &req, &JobCx { cancel: &cancel, on_worker: false, shm: None }).unwrap().unwrap();
    assert_eq!(u32::from_le_bytes(o[..4].try_into().unwrap()) as usize, n);
    let end = counter_now();
    let left = alive(kind, pid, before + 1, end);
    sweep(kind, pid, before + 1, end);
    assert!(left.is_empty(), "left after UNLINK: {left:?}");
}

fn closing_one_context_keeps_the_objects_of_another_for(kind: Kind) {
    let _g = serial();
    let pid = std::process::id();
    let src = leaked("plot.png");
    let before = counter_now();
    let (a, b) = (open(1), open(1));
    let req = prepare_req(src, 640, 480, kind.medium(), 0x00ab_cdef);
    let (ja, jb) = (submit(a, &req), submit(b, &req));
    // both jobs are done and neither is polled: the library holds both objects
    let t = Instant::now();
    loop {
        let now = counter_now();
        if alive(kind, pid, before + 1, now).len() >= 2 {
            break;
        }
        assert!(t.elapsed() < Duration::from_secs(20), "jobs {ja} and {jb} made no objects");
        std::thread::sleep(Duration::from_millis(2));
    }
    // SAFETY: open contexts, each closed once.
    unsafe { jupynvim::jnv_close(a) };
    let mid = counter_now();
    let left = alive(kind, pid, before + 1, mid);
    assert_eq!(left.len(), 1, "the other context keeps its object: {left:?}");
    // a poll of b hands its object over, so its close takes nothing
    let done = poll_n(b, 1, Duration::from_secs(10));
    let names = names_of(&done[0].2);
    assert_eq!(names.len(), 1);
    // SAFETY: as above.
    unsafe { jupynvim::jnv_close(b) };
    assert!(exists(&names[0]), "polled, so the close of its context leaves it");
    let end = counter_now();
    sweep(kind, pid, before + 1, end);
}

fn a_job_on_a_closed_context_answers_cancelled_and_makes_nothing_for(kind: Kind) {
    let _g = serial();
    let pid = std::process::id();
    let src = fixture("plot.png");
    let before = counter_now();
    let ctx = shm::new_ctx();
    assert_eq!(shm::close_ctx(ctx), 0, "nothing held yet");
    let cancel = AtomicBool::new(false);
    let cx = JobCx { cancel: &cancel, on_worker: true, shm: Some(shm::Scope { ctx, job: 1 }) };
    // PREPARE into shared memory: cancelled, not an error and not a direct fallback
    let r = run(PREPARE, &prepare_req(&src, 640, 480, kind.medium(), 1), &cx);
    assert_eq!(r, Err(JobErr::Cancelled));
    // so is a QUERY, for either kind of object
    let mut q = 7u32.to_le_bytes().to_vec();
    q.push(0);
    if kind == Kind::File {
        q.push(kind.medium());
    }
    assert_eq!(run(QUERY, &q, &cx), Err(JobErr::Cancelled));
    // a PREPARE that needs no shared memory (direct medium) still answers
    let direct = run(PREPARE, &prepare_req(&src, 640, 480, 1, 1), &cx).expect("direct needs no object").unwrap();
    assert_eq!(&direct[..4], b"JIR1");
    assert!(names_of(&direct).is_empty());
    // and a PROBE is not a job of shared memory at all
    let mut probe = Vec::new();
    probe.extend_from_slice(b"JIP1");
    probe.extend_from_slice(&[0, 0, 0, 0]);
    probe.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    probe.extend_from_slice(&(src.len() as u64).to_le_bytes());
    let p = run(PROBE, &probe, &cx).expect("PROBE").unwrap();
    assert_eq!(&p[..4], b"JIO1");
    let end = counter_now();
    let made = alive(kind, pid, before + 1, end);
    sweep(kind, pid, before + 1, end);
    assert!(made.is_empty(), "a closed context made objects: {made:?}");
    // the same job on a context that is open makes its object, and is held for the caller
    let open_ctx = shm::new_ctx();
    let cx = JobCx { cancel: &cancel, on_worker: true, shm: Some(shm::Scope { ctx: open_ctx, job: 9 }) };
    let r = run(PREPARE, &prepare_req(&src, 640, 480, kind.medium(), 1), &cx).expect("an open context draws").unwrap();
    let names = names_of(&r);
    assert_eq!(names.len(), 1);
    assert!(exists(&names[0]));
    // the context closes before the caller polled it: the object is removed
    assert_eq!(shm::close_ctx(open_ctx), 1);
    assert!(!exists(&names[0]), "closing removes what the caller never took");
    let _ = (OK, CANCELLED);
}

fn a_forked_child_that_exits_leaves_the_objects_of_its_parent_for(kind: Kind) {
    let _g = serial();
    let pid = std::process::id();
    let src = leaked("plot.png");
    let before = counter_now();
    let ctx = open(1);
    let req = prepare_req(src, 640, 480, kind.medium(), 0x00ab_cdef);
    submit(ctx, &req);
    // the job is done and not polled: the library holds its object
    let t = Instant::now();
    loop {
        let now = counter_now();
        if !alive(kind, pid, before + 1, now).is_empty() {
            break;
        }
        assert!(t.elapsed() < Duration::from_secs(20), "no object was made");
        std::thread::sleep(Duration::from_millis(2));
    }
    // a child that is a copy of this process and exits the ordinary way, as a
    // forked helper of an editor does, must not run the cleanup of its parent
    // SAFETY: fork and exit as a process that forks a helper would; the child only calls exit.
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        // SAFETY: the child's whole life; the alarm ends it should exit ever hang.
        unsafe {
            libc::alarm(30);
            libc::exit(0);
        }
    }
    let mut status = 0;
    // SAFETY: waits for the child just made.
    unsafe { libc::waitpid(child, &mut status, 0) };
    assert!(libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0, "the child ended with status {status}");
    let now = counter_now();
    let kept = alive(kind, pid, before + 1, now);
    // the parent's own close removes it
    // SAFETY: an open context, closed once.
    unsafe { jupynvim::jnv_close(ctx) };
    let end = counter_now();
    let left = alive(kind, pid, before + 1, end);
    sweep(kind, pid, before + 1, end);
    assert_eq!(kept.len(), 1, "the object of the parent survives the exit of a forked child: {kept:?}");
    assert!(left.is_empty(), "the close of the parent removes it: {left:?}");
}

fn the_process_of_an_svg_job_leaves_the_objects_of_its_parent_for(kind: Kind) {
    let _g = serial();
    let pid = std::process::id();
    let src = leaked("plot.png");
    let svg = leaked("shapes.svg");
    let before = counter_now();
    let ctx = open(2);
    let req = prepare_req(src, 640, 480, kind.medium(), 0x00ab_cdef);
    submit(ctx, &req);
    let t = Instant::now();
    loop {
        if !alive(kind, pid, before + 1, counter_now()).is_empty() {
            break;
        }
        assert!(t.elapsed() < Duration::from_secs(20), "no object was made");
        std::thread::sleep(Duration::from_millis(2));
    }
    // an SVG job is a copy of this process that ends: the ledger it holds is
    // not its own. Nothing is polled until that process is gone, so the object
    // of the first job is in its copy of the ledger when it ends.
    let last = isolate::last_child();
    let mut probe = b"JIP1\0\0\0\0".to_vec();
    probe.extend_from_slice(&(svg.as_ptr() as usize as u64).to_le_bytes());
    probe.extend_from_slice(&(svg.len() as u64).to_le_bytes());
    let mut job = 0u64;
    // SAFETY: an open context; the input stays valid until the job is polled below.
    let st = unsafe { jupynvim::jnv_submit(ctx, PROBE, 1, probe.as_ptr() as *const c_char, probe.len(), &mut job) };
    assert_eq!(st, OK);
    let t = Instant::now();
    while isolate::last_child() == last {
        assert!(t.elapsed() < Duration::from_secs(20), "no process was started");
        std::thread::sleep(Duration::from_millis(1));
    }
    // SAFETY: signal 0 only asks; the worker reaps its child, then the pid is gone.
    while unsafe { libc::kill(isolate::last_child(), 0) } == 0 {
        assert!(t.elapsed() < Duration::from_secs(20), "the process did not end");
        std::thread::sleep(Duration::from_millis(1));
    }
    let done = poll_n(ctx, 2, Duration::from_secs(20));
    assert!(done.iter().all(|d| d.1 == OK), "both jobs answer");
    let image = done.iter().find(|d| d.2.starts_with(b"JIR1")).expect("the answer of the PREPARE");
    let names = names_of(&image.2);
    let kept = names.iter().filter(|n| exists(n)).count();
    // SAFETY: an open context, closed once.
    unsafe { jupynvim::jnv_close(ctx) };
    let end = counter_now();
    sweep(kind, pid, before + 1, end);
    assert_eq!(kept, 1, "the object of the parent survives the end of the job's process: {names:?}");
}

// The seven lifetime tests, once for shared memory and once for the temporary files of the file medium.

#[test]
fn closing_a_context_while_prepares_run_leaves_no_object() {
    closing_a_context_while_prepares_run_leaves_no_object_for(Kind::Shm);
}

#[test]
fn closing_a_context_while_prepares_run_leaves_no_file() {
    closing_a_context_while_prepares_run_leaves_no_object_for(Kind::File);
}

#[test]
fn a_child_that_exits_with_jobs_running_leaves_no_object() {
    a_child_that_exits_with_jobs_running_leaves_no_object_for(Kind::Shm);
}

#[test]
fn a_child_that_exits_with_jobs_running_leaves_no_file() {
    a_child_that_exits_with_jobs_running_leaves_no_object_for(Kind::File);
}

#[test]
fn polled_names_belong_to_the_caller_until_it_unlinks_them() {
    polled_names_belong_to_the_caller_until_it_unlinks_them_for(Kind::Shm);
}

#[test]
fn polled_files_belong_to_the_caller_until_it_unlinks_them() {
    polled_names_belong_to_the_caller_until_it_unlinks_them_for(Kind::File);
}

#[test]
fn closing_one_context_keeps_the_objects_of_another() {
    closing_one_context_keeps_the_objects_of_another_for(Kind::Shm);
}

#[test]
fn closing_one_context_keeps_the_files_of_another() {
    closing_one_context_keeps_the_objects_of_another_for(Kind::File);
}

#[test]
fn a_job_on_a_closed_context_answers_cancelled_and_makes_nothing() {
    a_job_on_a_closed_context_answers_cancelled_and_makes_nothing_for(Kind::Shm);
}

#[test]
fn a_job_on_a_closed_context_answers_cancelled_and_writes_nothing() {
    a_job_on_a_closed_context_answers_cancelled_and_makes_nothing_for(Kind::File);
}

#[test]
fn a_forked_child_that_exits_leaves_the_objects_of_its_parent() {
    a_forked_child_that_exits_leaves_the_objects_of_its_parent_for(Kind::Shm);
}

#[test]
fn a_forked_child_that_exits_leaves_the_files_of_its_parent() {
    a_forked_child_that_exits_leaves_the_objects_of_its_parent_for(Kind::File);
}

#[test]
fn the_process_of_an_svg_job_leaves_the_objects_of_its_parent() {
    the_process_of_an_svg_job_leaves_the_objects_of_its_parent_for(Kind::Shm);
}

#[test]
fn the_process_of_an_svg_job_leaves_the_files_of_its_parent() {
    the_process_of_an_svg_job_leaves_the_objects_of_its_parent_for(Kind::File);
}

/// The request of UNLINK and SHM_STAT: u16 count, then each name as a length byte and its bytes.
fn names_req(names: &[&str]) -> Vec<u8> {
    let mut r = (names.len() as u16).to_le_bytes().to_vec();
    for n in names {
        r.push(n.len() as u8);
        r.extend_from_slice(n.as_bytes());
    }
    r
}

fn stat(names: &[&str]) -> u32 {
    let cancel = AtomicBool::new(false);
    let o = run(SHM_STAT, &names_req(names), &JobCx { cancel: &cancel, on_worker: false, shm: None }).expect("SHM_STAT").unwrap();
    u32::from_le_bytes(o[..4].try_into().unwrap())
}

#[test]
fn shm_stat_counts_the_names_that_exist_and_unlinks_nothing() {
    let _g = serial();
    let pid = std::process::id();
    let before = counter_now();
    // two QUERY objects of this library: both present
    let cancel = AtomicBool::new(false);
    let mut names = Vec::new();
    for k in 0..2u32 {
        let mut q = (100 + k).to_le_bytes().to_vec();
        q.push(0);
        let o = run(QUERY, &q, &JobCx { cancel: &cancel, on_worker: false, shm: None }).expect("QUERY").unwrap();
        let len = o[0] as usize;
        names.push(std::str::from_utf8(&o[1..1 + len]).unwrap().to_string());
    }
    let refs: Vec<&str> = names.iter().map(|s| s.as_str()).collect();
    assert_eq!(stat(&refs), 2, "present: {names:?}");
    assert_eq!(stat(&refs), 2, "asking again changes nothing");
    assert!(names.iter().all(|n| exists(n)), "nothing was unlinked");
    // one read (unlinked) by the terminal: 1 present
    assert!(remove(&names[0]));
    assert_eq!(stat(&refs), 1, "after one is unlinked");
    assert!(remove(&names[1]));
    assert_eq!(stat(&refs), 0, "after both are unlinked");
    assert_eq!(stat(&[]), 0, "no names");
    sweep(Kind::Shm, pid, before + 1, counter_now());
}

#[test]
fn shm_stat_never_counts_a_foreign_name() {
    let _g = serial();
    // an object of another program, made here by hand: it exists, and is not ours to count
    let foreign = format!("/other_{:x}", std::process::id());
    let c = CString::new(foreign.clone()).unwrap();
    // SAFETY: a valid C string; created, then removed at the end of this test.
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_CREAT | libc::O_RDWR, 0o600 as libc::c_uint);
        assert!(fd >= 0, "the foreign object is made");
        libc::close(fd);
    }
    assert!(exists(&foreign));
    let too_long = format!("/jnv{}", "0".repeat(40));
    let nested = "/jnv1/2".to_string();
    assert_eq!(stat(&[&foreign, &too_long, &nested, "jnv1_1", "", "/jnv"]), 0, "foreign, over-long, nested and slashless names");
    assert!(exists(&foreign), "it is still there");
    assert!(remove(&foreign));
}

#[test]
fn shm_stat_of_a_short_request_is_an_error_not_a_count() {
    let cancel = AtomicBool::new(false);
    let cx = JobCx { cancel: &cancel, on_worker: false, shm: None };
    assert!(run(SHM_STAT, &[], &cx).is_err());
    assert!(run(SHM_STAT, &[2, 0, 5, b'a'], &cx).is_err(), "a name that is cut short");
}

// ------------------------------------------------------ the temporary file medium

/// The bytes of the shared-memory object `name`, read as the terminal reads it (and the object removed).
fn read_shm_bytes(name: &str, len: usize) -> Vec<u8> {
    let c = CString::new(name).unwrap();
    // SAFETY: a valid C string; the mapping is read and unmapped here, the object unlinked after.
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_RDONLY, 0);
        assert!(fd >= 0, "shm_open({name}): {}", std::io::Error::last_os_error());
        let m = libc::mmap(null_mut(), len, libc::PROT_READ, libc::MAP_SHARED, fd, 0);
        assert_ne!(m, libc::MAP_FAILED);
        let v = std::slice::from_raw_parts(m as *const u8, len).to_vec();
        libc::munmap(m, len);
        libc::close(fd);
        libc::shm_unlink(c.as_ptr());
        v
    }
}

/// The escape stream of the first frame of a JIR1 answer.
fn first_frame(o: &[u8]) -> Vec<u8> {
    assert_eq!(&o[..4], b"JIR1");
    let nframes = u32::from_le_bytes(o[8..12].try_into().unwrap());
    assert!(nframes >= 1);
    let len = u32::from_le_bytes(o[28..32].try_into().unwrap()) as usize;
    o[32..32 + len].to_vec()
}

/// The escape stream of frame `k` of a JIR1 answer.
fn frame_of(o: &[u8], k: usize) -> Vec<u8> {
    let mut at = 24;
    for _ in 0..k {
        at += 8 + u32::from_le_bytes(o[at + 4..at + 8].try_into().unwrap()) as usize;
    }
    let len = u32::from_le_bytes(o[at + 4..at + 8].try_into().unwrap()) as usize;
    o[at + 8..at + 8 + len].to_vec()
}

fn prepare_on_thread(req: &[u8]) -> Result<Vec<u8>, JobErr> {
    let cancel = AtomicBool::new(false);
    run(PREPARE, req, &JobCx { cancel: &cancel, on_worker: true, shm: None }).map(|o| o.unwrap())
}

fn query_on_thread(req: &[u8]) -> Result<Vec<u8>, JobErr> {
    let cancel = AtomicBool::new(false);
    run(QUERY, req, &JobCx { cancel: &cancel, on_worker: false, shm: None }).map(|o| o.unwrap())
}

fn b64(s: &str) -> String {
    base64::engine::general_purpose::STANDARD.encode(s.as_bytes())
}

/// The name and the escape of a QUERY answer.
fn query_answer(o: &[u8]) -> (String, String) {
    let n = o[0] as usize;
    (String::from_utf8(o[1..1 + n].to_vec()).unwrap(), String::from_utf8(o[1 + n..].to_vec()).unwrap())
}

fn mode_of(path: &str) -> u32 {
    std::fs::symlink_metadata(path).unwrap().permissions().mode() & 0o7777
}

#[test]
fn a_file_canvas_is_private_exact_and_named_for_the_terminal() {
    let _g = serial();
    let pid = std::process::id();
    let src = fixture("plot.png");
    let id = 0x00ab_cdef;
    let before = counter_now();
    // the canvas of the same request through shared memory: what the file must equal, byte for byte
    let o = prepare_on_thread(&prepare_req(&src, 640, 480, 0, id)).expect("the shared-memory PREPARE");
    let shm_names = names_of(&o);
    assert_eq!(shm_names.len(), 1);
    let want = read_shm_bytes(&shm_names[0], 640 * 480 * 4);
    // the file medium: one file, under the temp folder, named for the terminal
    let o = prepare_on_thread(&prepare_req(&src, 640, 480, 2, id)).expect("the file PREPARE");
    let names = names_of(&o);
    assert_eq!(names.len(), 1, "one canvas, one file: {names:?}");
    let path = &names[0];
    let start = format!("{}/{}{pid:x}_", dir(), shm::FILE_MARK);
    assert!(path.starts_with(&start), "{path} is not {start}<counter>");
    assert!(path.len() < 200, "{path}: the escape of a local upload stays under 200 bytes");
    let md = std::fs::symlink_metadata(path).unwrap();
    assert!(md.file_type().is_file(), "a regular file, not a link or a folder");
    assert_eq!(md.permissions().mode() & 0o7777, 0o600, "private to the user");
    assert_eq!(md.uid(), unsafe { libc::geteuid() }, "the user's own");
    assert_eq!(md.len(), 640 * 480 * 4, "exactly the canvas");
    assert!(std::fs::read(path).unwrap() == want, "the file holds the canvas the shared-memory medium draws");
    // the escape: a=t, f=32 with the size, t=t, the id, no S and no O, the path in base64
    let esc = String::from_utf8(first_frame(&o)).unwrap();
    let tx = format!("\x1b_Ga=t,f=32,s=640,v=480,t=t,i={id},q=2;{}\x1b\\", b64(path));
    assert!(esc.starts_with(&tx), "the transmit is\n{tx:?}\nnot\n{esc:?}");
    let rest = &esc[tx.len()..];
    assert_eq!(rest, format!("\x1b_Ga=p,U=1,i={id},p=1,c=640,r=480,q=2\x1b\\"), "then the placement, nothing else");
    for key in [",S=", ",O=", ";S=", "o=z", "t=s"] {
        assert!(!tx.contains(key), "{key} in the transmit {tx:?}");
    }
    assert!(tx.len() < 200, "{} bytes", tx.len());
    assert_eq!(unlink_names(&names), 1);
    // wrapped for tmux: every escape of the stream on its own, each ESC doubled
    let o = prepare_on_thread(&prepare_req_flags(&src, 640, 480, 2, 2 | 1, id)).unwrap();
    let names = names_of(&o);
    let esc = String::from_utf8(first_frame(&o)).unwrap();
    let tx = format!("\x1bPtmux;\x1b\x1b_Ga=t,f=32,s=640,v=480,t=t,i={id},q=2;{}\x1b\x1b\\\x1b\\", b64(&names[0]));
    assert!(esc.starts_with(&tx), "wrapped: {esc:?}");
    assert_eq!(unlink_names(&names), 1);

    // a file and a link of the next two names are there before the job: neither is opened, written
    // or followed, and the job takes the name after them
    let n = counter_now();
    let first = name_of(Kind::File, pid, n + 1);
    let link = name_of(Kind::File, pid, n + 2);
    let target = format!("{}/jnv-t9-target-{pid:x}", dir());
    std::fs::write(&first, b"the file that was there first").unwrap();
    std::fs::write(&target, b"the target of the link").unwrap();
    std::os::unix::fs::symlink(&target, &link).unwrap();
    let kept_mode = mode_of(&first);
    let o = prepare_on_thread(&prepare_req(&src, 640, 480, 2, id)).unwrap();
    let names = names_of(&o);
    let got_ok = names == vec![name_of(Kind::File, pid, n + 3)];
    let first_same = std::fs::read(&first).map(|b| b == b"the file that was there first").unwrap_or(false);
    let target_same = std::fs::read(&target).map(|b| b == b"the target of the link").unwrap_or(false);
    let link_still = std::fs::symlink_metadata(&link).map(|m| m.file_type().is_symlink()).unwrap_or(false);
    let first_mode = mode_of(&first);
    for f in [&first, &link, &target] {
        let _ = std::fs::remove_file(f);
    }
    unlink_names(&names);
    let end = counter_now();
    sweep(Kind::File, pid, before + 1, end);
    assert!(got_ok, "the job skips both names and takes the third: {names:?}");
    assert!(first_same, "the file that was there is untouched");
    assert!(target_same, "the target of the link is untouched");
    assert!(link_still, "the link is still a link");
    assert_eq!(first_mode, kept_mode, "and its mode");
    assert!(files_of(pid).is_empty(), "no file of this process is left: {:?}", files_of(pid));
}

/// UNLINK of these names (the answer: how many were removed).
fn unlink_names(names: &[String]) -> u32 {
    let refs: Vec<&str> = names.iter().map(|s| s.as_str()).collect();
    let cancel = AtomicBool::new(false);
    let o = run(UNLINK, &names_req(&refs), &JobCx { cancel: &cancel, on_worker: false, shm: None }).expect("UNLINK").unwrap();
    u32::from_le_bytes(o[..4].try_into().unwrap())
}

#[test]
fn the_file_is_opened_to_be_new_unfollowed_private_and_not_inherited() {
    // the flags and the mode of the one open(): each is a defence, and a test of its own below
    // (the pre-made name, the mode of the file) proves the behavior for those it can; a link of the
    // next name is refused by O_EXCL alone (POSIX: an existing path, a link included, fails the
    // exclusive create), so O_NOFOLLOW is the second wall and is held here
    let f = shm::FILE_OPEN_FLAGS;
    assert!(f & libc::O_CREAT != 0, "O_CREAT");
    assert!(f & libc::O_EXCL != 0, "O_EXCL: a name that is there is never opened");
    assert!(f & libc::O_NOFOLLOW != 0, "O_NOFOLLOW: a link is never followed");
    assert!(f & libc::O_CLOEXEC != 0, "O_CLOEXEC: no child process inherits the descriptor");
    assert!(f & libc::O_ACCMODE == libc::O_WRONLY, "write only");
    assert!(f & libc::O_TRUNC == 0, "nothing is truncated");
    assert_eq!(shm::FILE_MODE, 0o600);
}

#[test]
fn the_temp_folder_is_tmpdir_then_tmp() {
    let _g = serial();
    let t = shm::temp_dir_from;
    assert_eq!(t(Some("/var/folders/ab/cd/T/")), Some("/var/folders/ab/cd/T".to_string()), "a trailing slash is cut");
    assert_eq!(t(Some("/var/folders/ab/cd/T")), Some("/var/folders/ab/cd/T".to_string()));
    assert_eq!(t(Some("/run/user/1000")), Some("/run/user/1000".to_string()));
    // the system temp folder, the one the terminals fall back to (spelled in pieces: the isolation audit
    // reads a fixed temp path in a test as one the test writes to, and none of these writes anything)
    let system = Some(["", "tmp"].join("/"));
    assert_eq!(t(None), system, "no TMPDIR: the system temp folder");
    assert_eq!(t(Some("")), system, "an empty one is none");
    assert_eq!(t(Some("relative/dir")), system, "a relative one is not used");
    assert_eq!(t(Some("/")), system, "nor the root");
    let at_limit = format!("/{}", "a".repeat(199));
    assert_eq!(t(Some(&at_limit)), Some(at_limit.clone()), "200 bytes is the most");
    assert_eq!(t(Some(&format!("{at_limit}/"))), Some(at_limit.clone()), "counted without its trailing slash");
    assert_eq!(t(Some(&format!("{at_limit}a"))), None, "201 bytes: no folder");
    // what the library really uses is this function over the process's own TMPDIR
    assert_eq!(shm::temp_dir(), t(std::env::var("TMPDIR").ok().as_deref()));
}

#[test]
fn a_quiet_question_asks_for_no_answer_at_all() {
    // A Neovim that hands the editor no APC answers (0.11) has the terminal's answer typed into the
    // buffer as keys, so it asks both questions with q=2 (flags bit 1): the terminal still reads the object,
    // which is how the editor learns, and says nothing. Without the bit the question is as it was.
    let _g = serial();
    for (medium, kind) in [(0u8, "s"), (2u8, "t")] {
        let mut req = 330u32.to_le_bytes().to_vec();
        req.push(2);
        req.push(medium);
        let (name, esc) = query_answer(&query_on_thread(&req).expect("a quiet QUERY"));
        assert_eq!(esc, format!("\x1b_Ga=q,i=330,s=1,v=1,f=24,t={kind},q=2;{}\x1b\\", b64(&name)), "medium {medium}");
        assert!(remove(&name));
        // quiet and wrapped for tmux: both bits
        req[4] = 3;
        let (name, esc) = query_answer(&query_on_thread(&req).expect("a quiet wrapped QUERY"));
        assert_eq!(
            esc,
            format!("\x1bPtmux;\x1b\x1b_Ga=q,i=330,s=1,v=1,f=24,t={kind},q=2;{}\x1b\x1b\\\x1b\\", b64(&name)),
            "medium {medium}, wrapped"
        );
        assert!(remove(&name));
        // neither bit: the question that asks for an answer
        req[4] = 0;
        let (name, esc) = query_answer(&query_on_thread(&req).expect("a QUERY"));
        assert!(!esc.contains("q=2"), "{esc}");
        assert!(remove(&name));
    }
}

#[test]
fn a_query_for_a_file_makes_three_bytes_and_asks_t() {
    let _g = serial();
    let pid = std::process::id();
    let before = counter_now();
    // 6 bytes: qid, flags, medium 2
    let mut req = 321u32.to_le_bytes().to_vec();
    req.extend_from_slice(&[0, 2]);
    let (path, esc) = query_answer(&query_on_thread(&req).expect("QUERY for a file"));
    assert!(path.starts_with(&format!("{}/{}{pid:x}_", dir(), shm::FILE_MARK)), "{path}");
    let md = std::fs::symlink_metadata(&path).unwrap();
    assert!(md.file_type().is_file() && md.len() == 3 && md.permissions().mode() & 0o7777 == 0o600, "{md:?}");
    assert_eq!(std::fs::read(&path).unwrap(), vec![0, 0, 0]);
    assert_eq!(esc, format!("\x1b_Ga=q,i=321,s=1,v=1,f=24,t=t;{}\x1b\\", b64(&path)));
    assert_eq!(unlink_names(&[path]), 1);
    // wrapped
    req[4] = 1;
    let (path, esc) = query_answer(&query_on_thread(&req).unwrap());
    assert_eq!(esc, format!("\x1bPtmux;\x1b\x1b_Ga=q,i=321,s=1,v=1,f=24,t=t;{}\x1b\x1b\\\x1b\\", b64(&path)));
    assert_eq!(unlink_names(&[path]), 1);
    // 5 bytes: shared memory, as before; and medium 0 named is the same
    let mut five = 322u32.to_le_bytes().to_vec();
    five.push(0);
    let (name, esc) = query_answer(&query_on_thread(&five).unwrap());
    assert!(name.starts_with("/jnv"), "{name}");
    assert_eq!(esc, format!("\x1b_Ga=q,i=322,s=1,v=1,f=24,t=s;{}\x1b\\", b64(&name)));
    assert!(remove(&name));
    five.push(0);
    let (name, esc) = query_answer(&query_on_thread(&five).unwrap());
    assert!(name.starts_with("/jnv") && esc.contains("t=s"), "{name} {esc}");
    assert!(remove(&name));
    // any other medium is an error and makes nothing
    let mut bad = 323u32.to_le_bytes().to_vec();
    bad.extend_from_slice(&[0, 7]);
    assert!(matches!(query_on_thread(&bad), Err(JobErr::Err(_))), "medium 7");
    // (medium 1 is the direct question since the third question: a pixel in the escape, no object)
    bad[5] = 3;
    assert!(matches!(query_on_thread(&bad), Err(JobErr::Err(_))), "medium 3");
    // a folder that cannot take the file: an error, and nothing is left
    shm::force_fail_file_on_this_thread(true);
    let failed = query_on_thread(&req);
    shm::force_fail_file_on_this_thread(false);
    assert!(matches!(failed, Err(JobErr::Err(_))), "{failed:?}");
    let end = counter_now();
    sweep(Kind::File, pid, before + 1, end);
    sweep(Kind::Shm, pid, before + 1, end);
    assert!(files_of(pid).is_empty(), "{:?}", files_of(pid));
}

#[test]
fn unlink_and_stat_take_files_and_only_the_librarys_own() {
    let _g = serial();
    let pid = std::process::id();
    let d = dir();
    let before = counter_now();
    // the library's own file: a QUERY makes one
    let mut req = 55u32.to_le_bytes().to_vec();
    req.extend_from_slice(&[0, 2]);
    let (own, _) = query_answer(&query_on_thread(&req).unwrap());
    // a file of another program, a name that is nearly ours, a link and a folder of our shape,
    // and our file by a path that holds `..`
    let foreign = format!("{d}/some-other-program-{pid:x}");
    let near_miss = format!("{d}/{}{pid:x}_zz", shm::FILE_MARK);
    let near_miss2 = format!("{d}/{}_1", shm::FILE_MARK);
    let target = format!("{d}/jnv-t9-target-{pid:x}");
    let link = format!("{d}/{}{pid:x}_fff01", shm::FILE_MARK);
    let folder = format!("{d}/{}{pid:x}_fff02", shm::FILE_MARK);
    let real = format!("{d}/{}{pid:x}_fff03", shm::FILE_MARK);
    let base = std::path::Path::new(&d).file_name().unwrap().to_string_lossy().to_string();
    let dotdot = format!("{d}/../{base}/{}{pid:x}_fff03", shm::FILE_MARK);
    for f in [&foreign, &near_miss, &near_miss2, &target, &real] {
        std::fs::write(f, b"not the library's to remove").unwrap();
    }
    std::os::unix::fs::symlink(&target, &link).unwrap();
    std::fs::create_dir(&folder).unwrap();
    let relative = format!("{}{pid:x}_fff03", shm::FILE_MARK);
    let everything: Vec<&str> = vec![&own, &foreign, &near_miss, &near_miss2, &link, &folder, &dotdot, &relative, "", "/", &d];
    // counted: only the library's own file, and counting removes nothing
    assert_eq!(stat(&everything), 1, "only {own} is ours: {everything:?}");
    assert_eq!(stat(&everything), 1, "asking again changes nothing");
    assert!(exists(&own));
    // removed: only that one
    let removed = unlink_names(&everything.iter().map(|s| s.to_string()).collect::<Vec<_>>());
    let state = (
        exists(&own),
        exists(&foreign),
        exists(&near_miss),
        exists(&near_miss2),
        std::fs::symlink_metadata(&link).map(|m| m.file_type().is_symlink()).unwrap_or(false),
        std::fs::read(&target).is_ok(),
        std::fs::metadata(&folder).map(|m| m.is_dir()).unwrap_or(false),
        exists(&real),
        std::fs::metadata(&d).map(|m| m.is_dir()).unwrap_or(false),
    );
    // a file of our shape that is a regular file of ours is removed by its plain path
    let by_plain = unlink_names(&[real.clone()]);
    let real_gone = !exists(&real);
    for f in [&foreign, &near_miss, &near_miss2, &target, &link, &real] {
        let _ = std::fs::remove_file(f);
    }
    let _ = std::fs::remove_dir(&folder);
    let _ = remove(&own);
    sweep(Kind::File, pid, before + 1, counter_now());
    assert_eq!(removed, 1, "one name of all of them was the library's own");
    assert_eq!(state, (false, true, true, true, true, true, true, true, true), "own gone; the rest stays (own, foreign, near, near2, link, target, folder, real, tmp folder)");
    assert_eq!(by_plain, 1, "a regular file of the library's shape and user goes by its plain path");
    assert!(real_gone);
}

#[test]
fn a_canvas_that_does_not_fit_in_shared_memory_goes_by_file_when_the_terminal_reads_files() {
    let _g = serial();
    let pid = std::process::id();
    let src = fixture("plot.png");
    let id = 0x00ab_cdef;
    let before = counter_now();
    // shared memory cannot take the canvas: with bit 3 (the terminal reads files) it is a file
    shm::force_fail_on_this_thread(true);
    let with = prepare_on_thread(&prepare_req_flags(&src, 640, 480, 0, 2 | 8, id));
    let without = prepare_on_thread(&prepare_req_flags(&src, 640, 480, 0, 2, id));
    // and with shared memory failing and the file too: direct
    shm::force_fail_file_on_this_thread(true);
    let both = prepare_on_thread(&prepare_req_flags(&src, 640, 480, 0, 2 | 8, id));
    shm::force_fail_on_this_thread(false);
    // the file medium itself, with the folder unable to take it: direct, nothing left
    let medium2 = prepare_on_thread(&prepare_req_flags(&src, 640, 480, 2, 2, id));
    shm::force_fail_file_on_this_thread(false);
    let with = with.expect("bit 3");
    let names = names_of(&with);
    let esc = String::from_utf8(first_frame(&with)).unwrap();
    assert_eq!(names.len(), 1, "bit 3: a file: {names:?}");
    assert!(names[0].starts_with(&format!("{}/{}", dir(), shm::FILE_MARK)), "{}", names[0]);
    assert!(esc.contains("t=t") && !esc.contains("t=s") && !esc.contains("o=z"), "{esc:?}");
    assert_eq!(std::fs::metadata(&names[0]).unwrap().len(), 640 * 480 * 4);
    unlink_names(&names);
    let without = without.expect("no bit");
    assert!(names_of(&without).is_empty(), "no bit: no object of any kind");
    let esc = String::from_utf8_lossy(&first_frame(&without)).to_string();
    assert!(esc.contains("o=z") && !esc.contains("t=t") && !esc.contains("t=s"), "no bit: direct, {}", &esc[..60.min(esc.len())]);
    let both = both.expect("both failing");
    assert!(names_of(&both).is_empty(), "both failing: direct");
    assert!(String::from_utf8_lossy(&first_frame(&both)).contains("o=z"), "both failing: direct");
    let medium2 = medium2.expect("medium 2 with the folder failing");
    assert!(names_of(&medium2).is_empty(), "medium 2, folder failing: no name");
    assert!(String::from_utf8_lossy(&first_frame(&medium2)).contains("o=z"), "medium 2, folder failing: direct");
    sweep(Kind::File, pid, before + 1, counter_now());
    assert!(files_of(pid).is_empty(), "no file is left by any of them: {:?}", files_of(pid));
    // shared memory, when it can be made, is first even with bit 3
    let o = prepare_on_thread(&prepare_req_flags(&src, 640, 480, 0, 2 | 8, id)).unwrap();
    let names = names_of(&o);
    assert!(names.len() == 1 && names[0].starts_with("/jnv"), "shared memory first: {names:?}");
    assert!(String::from_utf8_lossy(&first_frame(&o)).contains("t=s"));
    remove(&names[0]);
}

#[test]
fn an_animation_in_the_file_medium_makes_one_file_a_frame() {
    let _g = serial();
    let pid = std::process::id();
    let src = fixture("anim.gif");
    let before = counter_now();
    let ids: Vec<u32> = (0..40).map(|k| 0x0020_0000 + k).collect();
    // mode 1 animate, medium 2, room for every frame as its own image
    let o = prepare_on_thread(&prepare_req_full(&src, 160, 120, 1, 2, 2, 128, &ids)).expect("animate in the file medium");
    assert_eq!(o[4], 1, "kind swap: every frame its own image");
    let frames = u32::from_le_bytes(o[8..12].try_into().unwrap()) as usize;
    assert!(frames > 2, "an animation: {frames} frames");
    let names = names_of(&o);
    assert_eq!(names.len(), frames, "a file a frame");
    let mut seen = std::collections::HashSet::new();
    for (k, n) in names.iter().enumerate() {
        assert!(seen.insert(n.clone()), "{n} is named twice");
        let md = std::fs::symlink_metadata(n).unwrap();
        assert!(md.file_type().is_file() && md.len() == 160 * 120 * 4 && md.permissions().mode() & 0o7777 == 0o600, "{n}: {md:?}");
        let esc = String::from_utf8(frame_of(&o, k)).unwrap();
        let tx = format!("\x1b_Ga=t,f=32,s=160,v=120,t=t,i={},q=2;{}\x1b\\", ids[k], b64(n));
        assert!(esc.starts_with(&tx), "frame {k}: {esc:?}");
    }
    assert_eq!(unlink_names(&names) as usize, frames, "every file goes with its name");
    assert!(files_of(pid).is_empty(), "{:?}", files_of(pid));
    // replace mode (one image, frames as PNG text) makes no object in any medium
    let o = prepare_on_thread(&prepare_req_full(&src, 160, 120, 1, 2, 2, 0, &ids[..1])).unwrap();
    assert_eq!(o[4], 2, "kind replace");
    assert!(names_of(&o).is_empty(), "replace mode names nothing");
    sweep(Kind::File, pid, before + 1, counter_now());
}

/// Submit a job of any kind (the request is copied).
fn submit_kind(ctx: *mut jupynvim::JnvCtx, kind: u32, req: &[u8]) -> u64 {
    let mut job = 0u64;
    // SAFETY: the request is copied during the call; job is valid for a write.
    let st = unsafe { jupynvim::jnv_submit(ctx, kind, PRIO_NORMAL | FLAG_COPY, req.as_ptr() as *const c_char, req.len(), &mut job) };
    assert_eq!(st, OK);
    job
}

/// The folder of a file path.
fn parent_of(path: &str) -> &str {
    path.rsplit_once('/').expect("an absolute path").0
}

/// The folder a file goes to is the one `$TMPDIR` named when the job was submitted, read on the submitting thread:
/// a worker never reads the environment, where the read can meet a `setenv` of the editor (any plugin setting a
/// variable at that moment). One worker is held by a sleeping job, so the two PREPAREs queued behind it write
/// their files only after the variable was changed twice more.
#[test]
fn a_job_writes_its_file_under_the_folder_named_when_it_was_submitted() {
    let _g = serial();
    let pid = std::process::id();
    let saved = std::env::var_os("TMPDIR");
    let base = dir();
    let folders: Vec<String> = ["a", "b", "c"]
        .iter()
        .map(|k| {
            let d = format!("{base}/jnv-submit-{pid:x}-{k}");
            std::fs::create_dir(&d).unwrap_or_else(|e| panic!("{d}: {e}"));
            d
        })
        .collect();
    let plot = leaked("plot.png");
    let gif = leaked("anim.gif");
    let ids: Vec<u32> = (0..40).map(|k| 0x0030_0000 + k).collect();
    let ctx = open(1);
    submit_kind(ctx, KIND_SLEEP, &400u32.to_le_bytes());
    std::env::set_var("TMPDIR", &folders[0]);
    // (the requests live to the end of the test: a job reads its request in place when a worker takes it)
    let req_one = prepare_req(plot, 640, 480, 2, 0x00ab_cdef);
    let req_many = prepare_req_full(gif, 160, 120, 1, 2, 2, 128, &ids);
    let one = submit(ctx, &req_one);
    std::env::set_var("TMPDIR", &folders[1]);
    let many = submit(ctx, &req_many);
    // the editor's variable now names a third folder, and the jobs are still waiting for the worker
    std::env::set_var("TMPDIR", &folders[2]);
    let done = poll_n(ctx, 3, Duration::from_secs(30));
    match &saved {
        Some(v) => std::env::set_var("TMPDIR", v),
        None => std::env::remove_var("TMPDIR"),
    }
    // SAFETY: an open context, closed once.
    unsafe { jupynvim::jnv_close(ctx) };
    let mut checked = 0;
    let mut stray = Vec::new();
    for (job, status, bytes) in &done {
        if *job != one && *job != many {
            continue;
        }
        assert_eq!(*status, OK, "job {job}: {}", String::from_utf8_lossy(bytes));
        let want = &folders[if *job == one { 0 } else { 1 }];
        let names = names_of(bytes);
        assert!(!names.is_empty(), "job {job} wrote files");
        for n in &names {
            checked += 1;
            if parent_of(n) != want {
                stray.push(format!("{n} (wanted a file under {want})"));
            }
        }
        unlink_names(&names);
    }
    for d in &folders {
        let left: Vec<_> = std::fs::read_dir(d).unwrap().filter_map(|e| e.ok()).map(|e| e.file_name()).collect();
        assert!(left.is_empty(), "{d} still holds {left:?}");
        let _ = std::fs::remove_dir(d);
    }
    assert!(checked > 2, "the animation has several frames: {checked} files");
    assert!(stray.is_empty(), "each file goes where the variable pointed when its job was submitted: {stray:?}");
}


/// An OS error is told on a worker as `<kind> (os error N)`, never through the C library's own text:
/// glibc translates `strerror` through gettext, which reads `LANGUAGE` with `getenv` whenever the locale is
/// not C (and Neovim sets the locale from the user's), and a worker never reads the environment. The folder
/// `$TMPDIR` names is missing, so the file of a QUERY cannot be made: the answer is the same on every system.
#[test]
fn an_os_error_on_a_worker_is_told_without_the_c_librarys_text() {
    let _g = serial();
    let pid = std::process::id();
    let saved = std::env::var_os("TMPDIR");
    let missing = format!("{}/jnv-missing-{pid:x}", dir());
    assert!(std::fs::metadata(&missing).is_err(), "{missing} must not exist");
    std::env::set_var("TMPDIR", &missing);
    let ctx = open(1);
    let mut req = 77u32.to_le_bytes().to_vec();
    req.extend_from_slice(&[0, 2]);
    let job = submit_kind(ctx, QUERY, &req);
    match &saved {
        Some(v) => std::env::set_var("TMPDIR", v),
        None => std::env::remove_var("TMPDIR"),
    }
    let done = poll_n(ctx, 1, Duration::from_secs(30));
    // SAFETY: an open context, closed once.
    unsafe { jupynvim::jnv_close(ctx) };
    let (j, status, bytes) = &done[0];
    assert_eq!(*j, job);
    assert_eq!(*status, jupynvim::runtime::abi::ERR, "the file cannot be made");
    assert_eq!(
        String::from_utf8_lossy(bytes),
        "QUERY: cannot write a temporary file: entity not found (os error 2)",
        "the kind and the number, no text of the C library"
    );
    // the other failures of the same two lines: a full device, for each medium
    let told = |medium: u8| {
        let mut r = 78u32.to_le_bytes().to_vec();
        r.extend_from_slice(&[0, medium]);
        match query_on_thread(&r) {
            Err(JobErr::Err(m)) => m,
            other => panic!("medium {medium}: {other:?}"),
        }
    };
    shm::force_fail_on_this_thread(true);
    let object = told(0);
    shm::force_fail_on_this_thread(false);
    shm::force_fail_file_on_this_thread(true);
    let file = told(2);
    shm::force_fail_file_on_this_thread(false);
    let full = std::io::Error::from_raw_os_error(libc::ENOSPC);
    let want = |what: &str| format!("QUERY: cannot {what}: {} (os error {})", full.kind(), libc::ENOSPC);
    assert_eq!(object, want("make a shared-memory object"));
    assert_eq!(file, want("write a temporary file"));
}
