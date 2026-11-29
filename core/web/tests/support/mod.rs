//! Shared helpers of the web helper's integration tests.

#![allow(dead_code)]

pub mod dns;
pub mod fixtures;
pub mod http;
#[allow(dead_code)]
#[path = "../../../../tests/lib/suite/machine_factor.rs"]
pub mod machine_factor;
pub mod raw;
pub mod ssim;

/// User plus system CPU time of `pid` in nanoseconds (macOS:
/// `proc_pidinfo(PROC_PIDTASKINFO)`, whose times are Mach ticks on Apple
/// silicon and are converted with the timebase; Linux: the process CPU
/// clock, `clock_getcpuclockid` then `clock_gettime`, the scheduler's
/// runtime of every thread in nanoseconds, ended threads included, never
/// `/proc/<pid>/stat`'s 10 ms ticks).
#[allow(deprecated)]
pub fn cpu_ns(pid: i32) -> Option<u64> {
    #[cfg(target_os = "macos")]
    {
        // SAFETY: proc_pidinfo writes at most the given size into a zeroed
        // proc_taskinfo; mach_timebase_info fills a plain struct.
        unsafe {
            let mut ti: libc::proc_taskinfo = std::mem::zeroed();
            let size = std::mem::size_of::<libc::proc_taskinfo>() as libc::c_int;
            let n = libc::proc_pidinfo(pid, libc::PROC_PIDTASKINFO, 0, &mut ti as *mut _ as *mut libc::c_void, size);
            if n != size {
                return None;
            }
            let mut tb: libc::mach_timebase_info = std::mem::zeroed();
            libc::mach_timebase_info(&mut tb);
            let ticks = ti.pti_total_user as u128 + ti.pti_total_system as u128;
            let (numer, denom) = if tb.denom == 0 { (1, 1) } else { (tb.numer as u128, tb.denom as u128) };
            Some((ticks * numer / denom) as u64)
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let mut clk: libc::clockid_t = 0;
        let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
        // SAFETY: both write only the plain value they are given; the
        // first returns an error number (ESRCH for a pid that is gone).
        unsafe {
            if libc::clock_getcpuclockid(pid, &mut clk) != 0 || libc::clock_gettime(clk, &mut ts) != 0 {
                return None;
            }
        }
        Some(ts.tv_sec as u64 * 1_000_000_000 + ts.tv_nsec as u64)
    }
}

/// The executable path of `pid`, if it runs and can be read.
pub fn process_path(pid: i32) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        let mut buf = vec![0u8; 4 * libc::PATH_MAX as usize];
        // SAFETY: proc_pidpath writes at most the buffer's size.
        let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32) };
        if n <= 0 {
            return None;
        }
        Some(String::from_utf8_lossy(&buf[..n as usize]).into_owned())
    }
    #[cfg(not(target_os = "macos"))]
    {
        std::fs::read_link(format!("/proc/{pid}/exe")).ok().map(|p| p.to_string_lossy().into_owned())
    }
}

/// The parent of `pid`, if it runs and can be read (macOS:
/// `proc_pidinfo(PROC_PIDTBSDINFO)`; Linux: `/proc/<pid>/stat` field 4).
pub fn parent_pid(pid: i32) -> Option<i32> {
    #[cfg(target_os = "macos")]
    {
        // SAFETY: proc_pidinfo writes at most the given size into a zeroed
        // proc_bsdinfo.
        unsafe {
            let mut bi: libc::proc_bsdinfo = std::mem::zeroed();
            let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
            let n = libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, &mut bi as *mut _ as *mut libc::c_void, size);
            (n == size).then_some(bi.pbi_ppid as i32)
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let text = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        // The command (field 2) may hold spaces: count from after its ')'.
        let rest = &text[text.rfind(')')? + 2..];
        rest.split_whitespace().nth(1)?.parse().ok()
    }
}

/// Whether `ancestor` is on the parent chain of `pid` (or is `pid`).
pub fn descends_from(pid: i32, ancestor: i32) -> bool {
    let mut p = pid;
    for _ in 0..64 {
        if p == ancestor {
            return true;
        }
        match parent_pid(p) {
            Some(q) if q > 1 && q != p => p = q,
            _ => return false,
        }
    }
    false
}

/// The kernel's name of `pid` (`/proc/<pid>/comm`, at most 15 bytes),
/// readable even for a process in a sandbox's namespaces.
#[cfg(target_os = "linux")]
pub fn comm(pid: i32) -> Option<String> {
    std::fs::read_to_string(format!("/proc/{pid}/comm")).ok().map(|s| s.trim_end_matches('\n').to_string())
}

/// Whether `pid` runs a WebKit network process (macOS: WKWebView's; Linux:
/// WebKitGTK's or WPE's, by the name the kernel keeps, a zombie running
/// nothing).
pub fn is_network(pid: i32) -> bool {
    #[cfg(target_os = "macos")]
    {
        process_path(pid).is_some_and(|p| p.contains("com.apple.WebKit.Networking"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        let zombie = std::fs::read_to_string(format!("/proc/{pid}/stat"))
            .ok()
            .and_then(|s| s.rfind(')').map(|c| s[c + 1..].split_whitespace().next() == Some("Z")))
            .unwrap_or(false);
        !zombie && comm(pid).is_some_and(|c| ["WebKitNetworkPr", "WPENetworkProce"].contains(&c.as_str()))
    }
}

/// Whether `pid` is a WebKit page process (macOS: WKWebView's WebContent;
/// Linux: WebKitGTK's or WPE's web process, by the name the kernel keeps).
pub fn is_webcontent(pid: i32) -> bool {
    #[cfg(target_os = "macos")]
    {
        process_path(pid).is_some_and(|p| p.contains("com.apple.WebKit.WebContent"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        comm(pid).is_some_and(|c| c == "WebKitWebProces" || c == "WPEWebProcess")
    }
}

/// Whether `pid` is a WebKit process of any kind (page, network, GPU).
pub fn is_webkit(pid: i32) -> bool {
    #[cfg(target_os = "macos")]
    {
        process_path(pid).is_some_and(|p| p.contains("com.apple.WebKit."))
    }
    #[cfg(not(target_os = "macos"))]
    {
        comm(pid).is_some_and(|c| {
            ["WebKitWebProces", "WebKitNetworkPr", "WebKitGPUProces", "WPEWebProcess", "WPENetworkProce", "WPEGPUProcess"].contains(&c.as_str())
        })
    }
}

/// The arguments `pid` runs with, as one line (each argument, a space
/// between); `None` once it is gone. macOS: the kernel's `KERN_PROCARGS2`,
/// what `ps -o args=` reads, but without starting a process: a `ps` per
/// pid took seconds on a busy machine, which made the samples of
/// `spinning_page` miss a 4 s spin. Linux: `/proc/<pid>/cmdline`.
pub fn args_of(pid: i32) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        let mut argmax: libc::c_int = 0;
        let mut len = std::mem::size_of::<libc::c_int>();
        let mut mib = [libc::CTL_KERN, libc::KERN_ARGMAX];
        // SAFETY: a two-level name and an int-sized out buffer whose size
        // `len` gives.
        let rc = unsafe { libc::sysctl(mib.as_mut_ptr(), 2, (&mut argmax as *mut libc::c_int).cast(), &mut len, std::ptr::null_mut(), 0) };
        if rc != 0 || argmax <= 0 {
            return None;
        }
        let mut buf = vec![0u8; argmax as usize];
        let mut len = buf.len();
        let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
        // SAFETY: a three-level name and an out buffer of `len` bytes; the
        // kernel writes at most `len` and sets it to what it wrote.
        let rc = unsafe { libc::sysctl(mib.as_mut_ptr(), 3, buf.as_mut_ptr().cast(), &mut len, std::ptr::null_mut(), 0) };
        if rc != 0 {
            return None;
        }
        // argc, the executable's path, NULs up to the first argument, then
        // the arguments, each ending in a NUL (the environment follows).
        let buf = buf.get(..len)?;
        let argc = usize::try_from(i32::from_ne_bytes(buf.get(..4)?.try_into().ok()?)).ok()?;
        let rest = &buf[4..];
        let path_end = rest.iter().position(|&b| b == 0)?;
        let first = path_end + rest[path_end..].iter().position(|&b| b != 0)?;
        let args: Vec<String> = rest[first..].split(|&b| b == 0).take(argc).map(|a| String::from_utf8_lossy(a).into_owned()).collect();
        let s = args.join(" ").trim().to_string();
        (!s.is_empty()).then_some(s)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let raw = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
        let s: String = String::from_utf8_lossy(&raw).replace('\0', " ").trim().to_string();
        (!s.is_empty()).then_some(s)
    }
}

/// What the system reports of an app (macOS, [`app_state`]).
#[cfg(target_os = "macos")]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AppState {
    /// `pid` is a running application the system knows.
    pub found: bool,
    /// Its activation policy: 0 regular, 1 accessory, 2 prohibited (a
    /// background-only app); -1 when not found.
    pub policy: i64,
    /// It is the active app.
    pub active: bool,
    /// It owns the menu bar (false when not found).
    pub menu: bool,
    /// The system names a frontmost app: the query works.
    pub front_known: bool,
    /// The frontmost app's pid as AppKit gives it (0 when there is none;
    /// AppKit gives -1 for some running apps).
    pub front: i32,
}

/// [`AppState`] of `pid`, read from outside the process; panics when the
/// query fails (see [`try_app_state`]).
#[cfg(target_os = "macos")]
pub fn app_state(pid: i32) -> AppState {
    try_app_state(pid).unwrap_or_else(|why| panic!("{why}"))
}

/// [`AppState`] of `pid`, read from outside the process: AppKit's
/// `NSRunningApplication` and `NSWorkspace` through [`osascript_js`]. Err
/// says why when it cannot run or prints no `found policy active menu
/// front_known front` line.
#[cfg(target_os = "macos")]
pub fn try_app_state(pid: i32) -> Result<AppState, String> {
    let script = format!(
        "ObjC.import(\"AppKit\"); var a = $.NSRunningApplication.runningApplicationWithProcessIdentifier({pid}); \
         var f = $.NSWorkspace.sharedWorkspace.frontmostApplication; \
         (a.isNil() ? \"0 -1 0 0\" : \"1 \" + a.activationPolicy + \" \" + (a.active ? 1 : 0) + \" \" + (a.ownsMenuBar ? 1 : 0)) \
         + \" \" + (f.isNil() ? \"0 0\" : \"1 \" + f.processIdentifier)"
    );
    let text = osascript_js(&script, &format!("pid {pid}"))?;
    let f: Vec<&str> = text.split_whitespace().collect();
    let parsed = match f.as_slice() {
        [found, policy, active, menu, front_known, front] => (|| {
            Some(AppState {
                found: *found == "1",
                policy: policy.parse().ok()?,
                active: *active == "1",
                menu: *menu == "1",
                front_known: *front_known == "1",
                front: front.parse().ok()?,
            })
        })(),
        _ => None,
    };
    parsed.ok_or_else(|| format!("osascript for pid {pid} printed {text:?}"))
}

/// A window the window server lists for a process ([`windows_of`]).
#[cfg(target_os = "macos")]
#[derive(Clone, Debug, PartialEq)]
pub struct Win {
    /// Its level (0 for ordinary windows; a menu's is 101).
    pub layer: i64,
    /// It is on the screen.
    pub onscreen: bool,
    /// Its bounds in screen points.
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

/// Every window of `pid` the window server lists
/// (`CGWindowListCopyWindowInfo`, through [`osascript_js`]), on the screen
/// or not.
#[cfg(target_os = "macos")]
pub fn windows_of(pid: i32) -> Result<Vec<Win>, String> {
    let script = format!(
        "ObjC.import(\"CoreGraphics\"); ObjC.import(\"Foundation\"); \
         var list = ObjC.castRefToObject($.CGWindowListCopyWindowInfo($.kCGWindowListOptionAll, $.kCGNullWindowID)); \
         var out = [\"windows\"]; \
         for (var i = 0; i < list.count; i++) {{ var w = list.objectAtIndex(i); var o = w.objectForKey(\"kCGWindowOwnerPID\"); \
           if (!o || o.intValue != {pid}) continue; var b = w.objectForKey(\"kCGWindowBounds\"); var on = w.objectForKey(\"kCGWindowIsOnscreen\"); \
           out.push(w.objectForKey(\"kCGWindowLayer\").intValue + \" \" + (on && on.boolValue ? 1 : 0) + \" \" + b.objectForKey(\"X\").doubleValue + \" \" \
             + b.objectForKey(\"Y\").doubleValue + \" \" + b.objectForKey(\"Width\").doubleValue + \" \" + b.objectForKey(\"Height\").doubleValue); }} \
         out.join(\"\\n\")"
    );
    let text = osascript_js(&script, &format!("the windows of pid {pid}"))?;
    let mut lines = text.lines();
    if lines.next().map(str::trim) != Some("windows") {
        return Err(format!("osascript listed no windows of pid {pid}: {text:?}"));
    }
    lines
        .filter(|l| !l.trim().is_empty())
        .map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            let num = |i: usize| f.get(i).and_then(|v| v.parse::<f64>().ok()).ok_or_else(|| format!("a window line of pid {pid}: {l:?}"));
            Ok(Win { layer: num(0)? as i64, onscreen: num(1)? == 1.0, x: num(2)?, y: num(3)?, w: num(4)?, h: num(5)? })
        })
        .collect()
}

/// What `script` (JavaScript for Automation) prints, run by `/usr/bin/osascript
/// -l JavaScript` with `CFFIXED_USER_HOME` set to a fresh temp dir (removed
/// afterwards by its absolute path), so it writes nothing under the user's
/// Library, and killed after 20 s. Err says why when it cannot run or
/// prints nothing in time; `what` names what was asked.
#[cfg(target_os = "macos")]
pub fn osascript_js(script: &str, what: &str) -> Result<String, String> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::Duration;
    static SEQ: AtomicU64 = AtomicU64::new(0);
    let home = std::env::temp_dir().join(format!("jnv-app-state-{}-{}", std::process::id(), SEQ.fetch_add(1, Ordering::SeqCst)));
    assert!(home.is_absolute(), "the temp dir {} is not absolute", home.display());
    std::fs::create_dir(&home).unwrap_or_else(|e| panic!("cannot make {}: {e}", home.display()));
    let spawned = Command::new("/usr/bin/osascript")
        .args(["-l", "JavaScript", "-e", script])
        .env("CFFIXED_USER_HOME", &home)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn();
    let mut child = match spawned {
        Ok(c) => c,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&home);
            return Err(format!("cannot run /usr/bin/osascript: {e}"));
        }
    };
    let (mut out, mut err) = (child.stdout.take().expect("stdout"), child.stderr.take().expect("stderr"));
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut s = String::new();
        let _ = out.read_to_string(&mut s);
        let _ = tx.send(s);
    });
    let errs = std::thread::spawn(move || {
        let mut s = String::new();
        let _ = err.read_to_string(&mut s);
        s
    });
    let text = rx.recv_timeout(Duration::from_secs(20)).ok();
    if text.is_none() {
        // Our own child, not waited for yet, so its pid is still its own.
        let _ = child.kill();
    }
    let status = child.wait();
    let errs = errs.join().unwrap_or_default();
    let _ = std::fs::remove_dir_all(&home);
    match text {
        Some(t) if !t.trim().is_empty() => Ok(t),
        Some(t) => Err(format!("osascript printed nothing for {what} ({status:?}; stdout {t:?}; stderr: {errs:?})")),
        None => Err(format!("osascript gave no answer within 20 s for {what} (stderr: {errs:?})")),
    }
}

/// The processes whose arguments name `path` (a helper's temp dir: Chrome
/// and its helpers, and Chrome's crash handler, which leaves Chrome's
/// process group), as `(pid, arguments)`. Read-only (`ps -ax`).
pub fn procs_naming(path: &std::path::Path) -> Vec<(i32, String)> {
    let needle = path.to_string_lossy().to_string();
    let out = match std::process::Command::new("ps").args(["-axww", "-o", "pid=,args="]).output() {
        Ok(o) => String::from_utf8_lossy(&o.stdout).to_string(),
        Err(_) => return Vec::new(),
    };
    out.lines()
        .filter(|l| l.contains(&needle))
        .filter_map(|l| {
            let l = l.trim_start();
            let (pid, args) = l.split_once(' ')?;
            Some((pid.parse().ok()?, args.chars().take(200).collect()))
        })
        .filter(|(pid, _): &(i32, String)| *pid as u32 != std::process::id())
        .collect()
}

/// Wait until no process names `path`, at most `ms`; those left.
pub fn wait_none_naming(path: &std::path::Path, ms: u64) -> Vec<(i32, String)> {
    wait_none_naming_within(path, &mut Within::new(ms))
}

/// [`wait_none_naming`] until `w` runs out (a limit several waits share).
pub fn wait_none_naming_within(path: &std::path::Path, w: &mut Within) -> Vec<(i32, String)> {
    loop {
        let left = procs_naming(path);
        if left.is_empty() {
            return left;
        }
        if w.out() {
            println!("processes naming {} at the limit ({}): {left:?}", path.display(), w.says());
            return left;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// Whether `pid` is a Chrome renderer (a page process): its arguments
/// hold `--type=renderer`.
pub fn is_chrome_renderer(pid: i32) -> bool {
    args_of(pid).is_some_and(|a| a.contains("--type=renderer"))
}

/// Whether `pid` runs a Chrome build of any vendor (the browser or one of
/// its helpers).
pub fn is_chrome(pid: i32) -> bool {
    process_path(pid).is_some_and(|p| {
        let p = p.to_lowercase();
        ["chrom", "microsoft edge", "msedge", "brave"].iter().any(|k| p.contains(k))
    })
}

/// The crash reports under `home`'s `~/Library/Logs/DiagnosticReports`
/// whose process name starts with one of `prefixes`, also behind macOS's
/// `Exc..._` prefix (`ExcUserFault_Google Chrome-...`). Names only,
/// read-only.
pub fn crash_reports(home: &std::path::Path, prefixes: &[&str]) -> std::collections::BTreeSet<String> {
    let dir = home.join("Library/Logs/DiagnosticReports");
    let names: Vec<String> = match std::fs::read_dir(&dir) {
        Ok(rd) => rd.filter_map(|e| e.ok()?.file_name().into_string().ok()).collect(),
        Err(_) => Vec::new(),
    };
    names
        .into_iter()
        .filter(|n| {
            let stem = match n.split_once('_') {
                Some((exc, rest)) if exc.starts_with("Exc") && exc.chars().all(|c| c.is_ascii_alphanumeric()) => rest,
                _ => n.as_str(),
            };
            prefixes.iter().any(|p| stem.starts_with(p))
        })
        .map(|n| format!("~/Library/Logs/DiagnosticReports/{n}"))
        .collect()
}

/// The process names whose crash reports the suite watches.
pub const CRASH_PREFIXES: &[&str] =
    &["jupynvim-web", "jupynvim_web", "com.apple.WebKit", "nvim", "Google Chrome", "Chromium", "chrome-headless-shell"];

/// A tiny HTTP server on 127.0.0.1 for frames: `/frame` is an HTML page
/// whose script asks for `/ran` (so its running is seen), anything else an
/// empty answer. It records every request line; dropping it stops it.
pub struct HtmlServer {
    pub port: u16,
    lines: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl HtmlServer {
    pub fn start() -> HtmlServer {
        use std::io::{Read, Write};
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::{Arc, Mutex};
        let l = std::net::TcpListener::bind("127.0.0.1:0").expect("bind 127.0.0.1:0");
        l.set_nonblocking(true).expect("nonblocking listener");
        let port = l.local_addr().expect("local addr").port();
        let lines = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let (ln, st) = (lines.clone(), stop.clone());
        let thread = std::thread::Builder::new()
            .name("jnv-test-html".into())
            .spawn(move || {
                while !st.load(Ordering::Relaxed) {
                    let Ok((mut s, _)) = l.accept() else {
                        std::thread::sleep(std::time::Duration::from_millis(5));
                        continue;
                    };
                    let _ = s.set_nonblocking(false);
                    let _ = s.set_read_timeout(Some(std::time::Duration::from_secs(2)));
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 1024];
                    while !buf.windows(4).any(|w| w == b"\r\n\r\n") && buf.len() < 64 << 10 {
                        match s.read(&mut chunk) {
                            Ok(0) | Err(_) => break,
                            Ok(n) => buf.extend_from_slice(&chunk[..n]),
                        }
                    }
                    let first = String::from_utf8_lossy(&buf).lines().next().unwrap_or("").to_string();
                    if !first.contains(" HTTP/") {
                        continue;
                    }
                    let frame = first.starts_with("GET /frame ");
                    ln.lock().unwrap_or_else(|e| e.into_inner()).push(first);
                    let body: &[u8] = if frame {
                        b"<!doctype html><html><body style=\"margin:0;background:#9ece6a\"><script>new Image().src = '/ran';</script></body></html>"
                    } else {
                        b""
                    };
                    let head = format!(
                        "HTTP/1.1 {}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
                        if frame { "200 OK" } else { "204 No Content" },
                        body.len()
                    );
                    let _ = s.write_all(head.as_bytes());
                    let _ = s.write_all(body);
                    let _ = s.flush();
                }
            })
            .expect("the frame server's thread");
        HtmlServer { port, lines, stop, thread: Some(thread) }
    }

    /// The request lines seen so far, in order.
    pub fn lines(&self) -> Vec<String> {
        self.lines.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn clear(&self) {
        self.lines.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }

    /// Whether a request for `path` came.
    pub fn saw(&self, path: &str) -> bool {
        let want = format!("GET {path} ");
        self.lines().iter().any(|l| l.starts_with(&want))
    }
}

impl Drop for HtmlServer {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

/// The real home directory of this user, from the password database (never
/// `$HOME` or `CFFIXED_USER_HOME`).
pub fn real_home() -> std::path::PathBuf {
    use std::ffi::CStr;
    use std::os::unix::ffi::OsStrExt;
    // SAFETY: getpwuid_r fills `pw` with pointers into `buf`, which lives
    // until the path is copied out below.
    unsafe {
        let mut pw: libc::passwd = std::mem::zeroed();
        let mut out: *mut libc::passwd = std::ptr::null_mut();
        let mut buf = vec![0 as libc::c_char; 16 << 10];
        let rc = libc::getpwuid_r(libc::getuid(), &mut pw, buf.as_mut_ptr(), buf.len(), &mut out);
        assert!(rc == 0 && !out.is_null() && !pw.pw_dir.is_null(), "getpwuid_r found no home for uid {}", libc::getuid());
        std::path::PathBuf::from(std::ffi::OsStr::from_bytes(CStr::from_ptr(pw.pw_dir).to_bytes()))
    }
}

/// The hello's Chrome test settings (`main.rs`) as `hello_extra` pairs:
/// `chrome_pad`, the CSS pixels Chrome emulates beyond each side of a view
/// (a Chrome laying out another viewport than the view's), and `net_log`,
/// the absolute path prefix of each Chrome's NetLog
/// (`<prefix>-<n>.json`).
pub fn chrome_hello(pad: u32, net_log: Option<&std::path::Path>) -> String {
    let mut s = format!(",\"chrome_pad\":{pad}");
    if let Some(p) = net_log {
        s.push_str(&format!(",\"net_log\":{}", serde_json::Value::from(p.display().to_string())));
    }
    s
}

/// The events of a Chrome NetLog (`--log-net-log`), each with its type's
/// name from the log's constants, in order. The file is `{"constants":
/// {...},"events": [ {...}, {...}, ... ]` and more after the list; a
/// Chrome that was killed leaves it unterminated, maybe in the middle of
/// an event, so the events are read one value at a time with a stream
/// deserializer and the reading stops at the first incomplete one. A type
/// the constants do not name is `"?<number>"`.
pub fn netlog_events(path: &std::path::Path) -> Vec<(String, serde_json::Value)> {
    netlog_events_so_far(path).unwrap_or_else(|e| panic!("{e}"))
}

/// [`netlog_events`] of a NetLog that may still be written (a Chrome that
/// runs): why not, while it has no whole constants or no event list yet.
pub fn netlog_events_so_far(path: &std::path::Path) -> Result<Vec<(String, serde_json::Value)>, String> {
    use serde_json::Value;
    let text = std::fs::read_to_string(path).map_err(|e| format!("the NetLog {}: {e}", path.display()))?;
    let after = |s: &str, key: &str| -> Result<usize, String> {
        s.find(key).map(|i| i + key.len()).ok_or_else(|| format!("the NetLog {} has no {key}", path.display()))
    };
    let at = after(&text, "\"constants\":")?;
    let mut consts = serde_json::Deserializer::from_str(&text[at..]).into_iter::<Value>();
    let constants = match consts.next() {
        Some(Ok(v)) => v,
        other => return Err(format!("the NetLog {} has no whole constants: {other:?}", path.display())),
    };
    let rest = &text[at + consts.byte_offset()..];
    let names: std::collections::HashMap<u64, String> = constants["logEventTypes"]
        .as_object()
        .ok_or_else(|| format!("the NetLog {} names no event types", path.display()))?
        .iter()
        .filter_map(|(k, v)| Some((v.as_u64()?, k.clone())))
        .collect();
    let mut s = &rest[after(rest, "\"events\":")?..];
    s = s.trim_start().strip_prefix('[').ok_or_else(|| format!("the NetLog {}'s events are no list", path.display()))?;
    let mut out = Vec::new();
    loop {
        s = s.trim_start();
        s = s.strip_prefix(',').unwrap_or(s).trim_start();
        if s.is_empty() || s.starts_with(']') {
            break;
        }
        let mut one = serde_json::Deserializer::from_str(s).into_iter::<Value>();
        let Some(Ok(ev)) = one.next() else { break };
        s = &s[one.byte_offset()..];
        let ty = ev["type"].as_u64().map(|t| names.get(&t).cloned().unwrap_or_else(|| format!("?{t}"))).unwrap_or_default();
        out.push((ty, ev));
    }
    Ok(out)
}

/// Where the helper's Chromes send their sign-in, component and form
/// autofill requests (`FLAGS` in `chrome.rs`): port 1 is on Chrome's list of ports it never
/// connects to, so each such request fails on this machine.
pub const CHROME_SINK: &str = "http://127.0.0.1:1/";

/// The server the helper's Chromes resolve to nothing (`FLAGS` in
/// `chrome.rs`): Google's update server, which Google Chrome reports to
/// as it ends. A request to it fails on this machine before any lookup or
/// connection, whoever makes it.
pub const CHROME_SUNK_HOST: &str = "update.googleapis.com";

/// What Chrome's resolver is asked in place of [`CHROME_SUNK_HOST`] (the
/// rule maps it to `~NOTFOUND`): no name, so the request fails at once
/// and no lookup job is made for it (a job would be judged wrong as any
/// other).
pub const CHROME_NOWHERE: &str = "~notfound";

/// The host of an `http` or `https` URL, without its port.
fn url_host(u: &str) -> Option<&str> {
    let rest = u.strip_prefix("https://").or_else(|| u.strip_prefix("http://"))?;
    let authority = rest.split(['/', '?', '#']).next()?;
    Some(authority.rsplit_once(':').map_or(authority, |(h, port)| if port.bytes().all(|b| b.is_ascii_digit()) { h } else { authority }))
}

/// Whether a URL is one a page of the engine suite may ask for: the
/// helper's own document origin and the local schemes.
pub fn page_url(u: &str) -> bool {
    ["https://jupynvim.invalid/", "data:", "about:", "blob:"].iter().any(|p| u.starts_with(p))
}

/// Whether a host (an address without its port, IPv6 with or without its
/// brackets) is a loopback IP: 127.0.0.0/8, ::1 or an IPv4-mapped
/// loopback.
pub fn is_loopback_ip(h: &str) -> bool {
    let h = h.strip_prefix('[').and_then(|r| r.strip_suffix(']')).unwrap_or(h);
    match h.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(a)) => a.is_loopback(),
        Ok(std::net::IpAddr::V6(a)) => a.is_loopback() || a.to_ipv4_mapped().is_some_and(|v| v.is_loopback()),
        Err(_) => false,
    }
}

/// Whether a host (an address without its port, or a name) is the
/// loopback: a loopback IP ([`is_loopback_ip`]) or localhost.
pub fn is_loopback_host(h: &str) -> bool {
    is_loopback_ip(h) || h.eq_ignore_ascii_case("localhost")
}

/// The host of `address:port` (`[v6]:port` too).
pub fn host_of(a: &str) -> &str {
    if let Some(rest) = a.strip_prefix('[') {
        return rest.split(']').next().unwrap_or(rest);
    }
    a.rsplit_once(':').map_or(a, |(h, _)| h)
}

/// The host a resolver request of a NetLog names: its `host` is
/// `scheme://host:port`, `scheme://host` or a bare host, IPv6 in brackets
/// (kept: [`is_loopback_ip`] reads them).
fn resolver_host(h: &str) -> &str {
    let h = h.split_once("://").map_or(h, |(_, rest)| rest);
    match h.rsplit_once(':') {
        Some((host, port)) if !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) => host,
        _ => h,
    }
}

/// What one Chrome's NetLog says reached the network ([`netlog_verdict`]):
/// each count is of the events judged, and `wrong` names every one that
/// is Chrome's own on the network.
#[derive(Debug, Default)]
pub struct NetVerdict {
    /// Resolver requests of names (or of addresses not on the loopback)
    /// and resolver jobs: wrong.
    pub lookups: usize,
    /// Resolver requests of a loopback IP literal, which resolve without
    /// a lookup.
    pub literals: usize,
    /// Resolver requests of [`CHROME_NOWHERE`], what [`CHROME_SUNK_HOST`]
    /// is mapped to: they fail at once, without a lookup.
    pub nowhere: usize,
    /// URL jobs neither the pages' nor the sink's: wrong.
    pub own: usize,
    /// URL jobs to [`CHROME_SINK`] or to [`CHROME_SUNK_HOST`], each
    /// failing on this machine.
    pub sunk: usize,
    /// URL jobs of the pages ([`page_url`]).
    pub pages: usize,
    /// TCP connects and QUIC sessions off the loopback, and UDP connects
    /// off it whose socket sent bytes: wrong.
    pub connects: usize,
    /// UDP connects off the loopback whose socket sent nothing (the
    /// resolver's IPv6 reachability check): a connect of a UDP socket
    /// sends no packet.
    pub quiet_udp: usize,
    /// Connects and sessions to the loopback.
    pub local: usize,
    /// The URLs sent to the sink, in order.
    pub sunk_urls: Vec<String>,
    /// One line for each wrong event: `<name>: <type> <what>`.
    pub wrong: Vec<String>,
}

impl NetVerdict {
    /// Adds another NetLog's verdict to this one.
    pub fn add(&mut self, o: NetVerdict) {
        self.lookups += o.lookups;
        self.literals += o.literals;
        self.nowhere += o.nowhere;
        self.own += o.own;
        self.sunk += o.sunk;
        self.pages += o.pages;
        self.connects += o.connects;
        self.quiet_udp += o.quiet_udp;
        self.local += o.local;
        self.sunk_urls.extend(o.sunk_urls);
        self.wrong.extend(o.wrong);
    }
}

/// Judges the events of one Chrome's NetLog ([`netlog_events`]; `name`
/// starts each line of `wrong`) by what reaches the network. A URL job
/// (`URL_REQUEST_START_JOB`, `HTTP_STREAM_JOB_CONTROLLER`) is the pages'
/// ([`page_url`]), the sink's ([`CHROME_SINK`], or one to
/// [`CHROME_SUNK_HOST`], whose name resolves to nothing: a lookup of it or
/// a connection for it would be judged by its own event) or Chrome's own
/// (wrong). A
/// resolver job (`HOST_RESOLVER_MANAGER_JOB`) is wrong, since only a name
/// makes one; a resolver request (`HOST_RESOLVER_MANAGER_REQUEST`) is a
/// literal when its host is a loopback IP, nowhere when it is
/// [`CHROME_NOWHERE`], else wrong. A TCP connect
/// (`TCP_CONNECT_ATTEMPT`) or QUIC session (`QUIC_SESSION`) off the
/// loopback is wrong; a `UDP_CONNECT` off it is quiet when no
/// `UDP_BYTES_SENT` of this NetLog carries its `source.id` (the
/// resolver's IPv6 reachability check connects a UDP socket and sends
/// nothing), else (its socket sent bytes, or it names no source) wrong.
/// Each is judged at its begin (or its only event):
/// the end Chrome logs after a begin carries only its result. A begin
/// without the URL, host or address it is judged by is wrong.
pub fn netlog_verdict(name: &str, events: &[(String, serde_json::Value)]) -> NetVerdict {
    let source = |ev: &serde_json::Value| ev["source"]["id"].as_u64();
    let sent: std::collections::HashSet<u64> =
        events.iter().filter(|(ty, _)| ty == "UDP_BYTES_SENT").filter_map(|(_, ev)| source(ev)).collect();
    let mut v = NetVerdict::default();
    for (ty, ev) in events {
        if ev["phase"].as_u64() == Some(2) {
            continue;
        }
        let p = &ev["params"];
        let mut wrong = |what: String| v.wrong.push(format!("{name}: {ty} {what}"));
        match ty.as_str() {
            "URL_REQUEST_START_JOB" | "HTTP_STREAM_JOB_CONTROLLER" => match p["url"].as_str() {
                Some(u) if page_url(u) => v.pages += 1,
                Some(u) if u.starts_with(CHROME_SINK) || url_host(u) == Some(CHROME_SUNK_HOST) => {
                    v.sunk += 1;
                    v.sunk_urls.push(u.to_string());
                }
                Some(u) => {
                    wrong(u.to_string());
                    v.own += 1;
                }
                None => {
                    wrong(format!("{p} (no url)"));
                    v.own += 1;
                }
            },
            "HOST_RESOLVER_MANAGER_JOB" => {
                wrong(p.to_string());
                v.lookups += 1;
            }
            "HOST_RESOLVER_MANAGER_REQUEST" => match p["host"].as_str() {
                Some(h) if is_loopback_ip(resolver_host(h)) => v.literals += 1,
                Some(h) if resolver_host(h).eq_ignore_ascii_case(CHROME_NOWHERE) => v.nowhere += 1,
                _ => {
                    wrong(p.to_string());
                    v.lookups += 1;
                }
            },
            "TCP_CONNECT_ATTEMPT" | "UDP_CONNECT" | "QUIC_SESSION" => {
                match p["address"].as_str().map(host_of).or_else(|| p["host"].as_str()) {
                    Some(h) if is_loopback_host(h) => v.local += 1,
                    Some(_) if ty == "UDP_CONNECT" && source(ev).is_some_and(|id| !sent.contains(&id)) => v.quiet_udp += 1,
                    Some(_) if ty == "UDP_CONNECT" => {
                        wrong(format!("{p} (its socket sent bytes)"));
                        v.connects += 1;
                    }
                    Some(_) => {
                        wrong(p.to_string());
                        v.connects += 1;
                    }
                    None => {
                        wrong(format!("{p} (no address)"));
                        v.connects += 1;
                    }
                }
            }
            _ => {}
        }
    }
    v
}

/// The helper's own temporary directories for `pid`
/// (`$TMPDIR/jupynvim-web-<pid>-XXXXXX`).
pub fn helper_tmpdirs(pid: i32) -> Vec<std::path::PathBuf> {
    let prefix = format!("jupynvim-web-{pid}-");
    match std::fs::read_dir(std::env::temp_dir()) {
        Ok(rd) => rd
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_str().is_some_and(|n| n.starts_with(&prefix)))
            .map(|e| e.path())
            .collect(),
        Err(_) => Vec::new(),
    }
}

// ----- wall-clock limits read by the load -----
//
// Every wall-clock limit of these tests is its budget times the load
// factor max(1, L / N): L the largest 1-minute load average read before the
// measured series, between its runs and after it, N the logical CPUs it is
// shared among. CPU-bound work with L runnable threads on N CPUs runs about
// L / N times slower, and the load average is the system's own reading of
// that: it adds no load, and in a container it is the whole machine's. At
// rest the factor is 1.00, so the budget itself is asserted. The gauge's
// factor is also held at the run's machine factor (machine_factor.rs: how
// much slower this machine runs than the M3 Max the budgets were set on, or
// how late its timers wake; 1.00 on that Mac at rest): the two multiply, as
// a slower machine at a load runs slower by both.

/// A reading `<load1> <ncpu>` (the text of `JNV_LOAD_FAKE` and of the file
/// `JNV_HOST_LOAD` names): the 1-minute load average and the logical CPUs.
pub fn parse_load(s: &str) -> Option<(f64, f64)> {
    let mut it = s.split_whitespace();
    let l: f64 = it.next()?.parse().ok()?;
    let n: f64 = it.next()?.parse().ok()?;
    (l.is_finite() && l >= 0.0 && n.is_finite() && n >= 1.0).then_some((l, n))
}

/// This machine's reading: `getloadavg`'s 1-minute average and the CPUs
/// this process may use (`available_parallelism`, which follows a
/// container's CPU limit). `JNV_LOAD_FAKE` stands for it (the unit's own
/// readings); a fake that does not read as `<load1> <ncpu>` fails.
pub fn load_reading() -> Option<(f64, f64)> {
    if let Some(s) = std::env::var_os("JNV_LOAD_FAKE") {
        let s = s.to_string_lossy();
        return Some(parse_load(&s).unwrap_or_else(|| panic!("JNV_LOAD_FAKE {s:?} is not \"<load1> <ncpu>\"")));
    }
    let mut a = [0f64; 1];
    // SAFETY: room for the one average asked.
    if unsafe { libc::getloadavg(a.as_mut_ptr(), 1) } < 1 {
        return None;
    }
    let n = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
    Some((a[0], n as f64))
}

/// The host's reading in a container: the file `JNV_HOST_LOAD` names, which
/// the host rewrites every 2 s (`tests/container/web/check.sh`). None when the
/// variable is unset or the file holds no whole reading.
pub fn host_load_reading() -> Option<(f64, f64)> {
    let p = std::env::var_os("JNV_HOST_LOAD")?;
    parse_load(&std::fs::read_to_string(p).ok()?)
}

/// The load factor now: max(1, L / N) over this machine's reading and the
/// host's, the larger.
pub fn load_factor_now() -> f64 {
    [load_reading(), host_load_reading()].into_iter().flatten().map(|(l, n)| l / n).fold(1.0, f64::max)
}

/// The largest load factor read over a measured series: read at its start,
/// then by [`LoadGauge::sample`] between its runs and after it.
#[derive(Clone, Debug)]
pub struct LoadGauge {
    max: f64,
}

impl LoadGauge {
    pub fn start() -> LoadGauge {
        let mut g = LoadGauge { max: 1.0 };
        g.sample();
        g
    }

    pub fn sample(&mut self) {
        self.max = self.max.max(load_factor_now());
    }

    /// The load factor times the run's machine factor: what a budget is
    /// multiplied by.
    pub fn factor(&self) -> f64 {
        self.max * machine_factor::machine_factor()
    }

    /// The load factor alone.
    pub fn load(&self) -> f64 {
        self.max
    }
}

/// A budget read by the load: the budget times the gauge's factor.
pub fn limit(budget: f64, g: &LoadGauge) -> f64 {
    budget * g.factor()
}

/// "budget <b> ms, load factor <f>, limit <l> ms", with ", machine factor
/// <m>" after the load factor when the machine factor is above 1.
pub fn says(budget: f64, g: &LoadGauge) -> String {
    let m = machine_factor::machine_factor();
    let mf = if m > 1.0 { format!(", machine factor {m:.2}") } else { String::new() };
    format!("budget {budget} ms, load factor {:.2}{mf}, limit {:.2} ms", g.load(), limit(budget, g))
}

/// Checks a measured time against its budget read by the load: samples the
/// gauge once more (after the series), prints `<what>: <value> ms (budget
/// <b> ms, load factor <f>, limit <l> ms) ok|OVER` and panics when over.
pub fn assert_within(took: std::time::Duration, budget_ms: f64, g: &mut LoadGauge, what: &str) {
    assert_ms_within(took.as_secs_f64() * 1000.0, budget_ms, g, what);
}

/// [`assert_within`] for a value already in milliseconds.
pub fn assert_ms_within(value: f64, budget_ms: f64, g: &mut LoadGauge, what: &str) {
    g.sample();
    let ok = value <= limit(budget_ms, g);
    println!("{what}: {value:.3} ms ({}) {}", says(budget_ms, g), if ok { "ok" } else { "OVER" });
    assert!(ok, "{what}: {value:.3} ms, over the limit ({})", says(budget_ms, g));
}

/// A wait of at most a budget read by the load: it runs out once the time
/// since its start is over the budget times the largest load factor read
/// from its start on. The load is read again whenever the wait would run
/// out, so a load that rose while it waited counts.
pub struct Within {
    t0: std::time::Instant,
    budget_ms: f64,
    g: LoadGauge,
}

impl Within {
    pub fn new(budget_ms: u64) -> Within {
        Within { t0: std::time::Instant::now(), budget_ms: budget_ms as f64, g: LoadGauge::start() }
    }

    /// Milliseconds left, 0 once it ran out.
    pub fn left_ms(&mut self) -> u64 {
        let el = self.t0.elapsed().as_secs_f64() * 1000.0;
        if el >= limit(self.budget_ms, &self.g) {
            self.g.sample();
        }
        (limit(self.budget_ms, &self.g) - el).max(0.0).ceil() as u64
    }

    pub fn out(&mut self) -> bool {
        self.left_ms() == 0
    }

    /// "budget <b> ms, load factor <f>, limit <l> ms".
    pub fn says(&self) -> String {
        says(self.budget_ms, &self.g)
    }
}

/// How late this machine's timed waits come, read while a measured series
/// runs: a thread of its own waits `interval` again and again as the
/// helper's loop waits for its next deadline (a channel's timed receive),
/// and the factor is the mean period over `interval` (at least 1). The load average
/// does not show a machine whose timers come late: macOS coalesces the
/// timers of a process clamped below the default QoS (a 50 ms sleep takes
/// 96 ms at utility, 129 at background, measured; see [`clamped`]), and a
/// virtual machine's are as late as its host gives it CPUs. Anything paced
/// by a timer (a live view's frames at `max_fps`) is that much slower.
pub struct TimerGauge {
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<Vec<f64>>>,
    interval_ms: f64,
}

impl TimerGauge {
    pub fn start(interval_ms: u64) -> TimerGauge {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let st = stop.clone();
        let thread = std::thread::Builder::new()
            .name("jnv-test-timers".into())
            .spawn(move || {
                // The wait of the helper's own loop: a channel's timed
                // receive (no one sends).
                let (_tx, rx) = std::sync::mpsc::channel::<()>();
                let mut periods = Vec::new();
                while !st.load(std::sync::atomic::Ordering::SeqCst) {
                    let t = std::time::Instant::now();
                    let _ = rx.recv_timeout(std::time::Duration::from_millis(interval_ms));
                    periods.push(t.elapsed().as_secs_f64() * 1000.0);
                }
                periods
            })
            .ok();
        TimerGauge { stop, thread, interval_ms: interval_ms as f64 }
    }

    /// The factor (1 when nothing was read) and "timer factor <f> (<n>
    /// waits of <i> ms, mean <m> ms)". A mean less than a quarter over the
    /// interval is the machine's own leeway, not a throttle (macOS lets a
    /// timed wait run about 10 % long: 50 ms waits took 56 to 57 ms at the
    /// default QoS, 154 to 167 at utility, measured), and reads as 1, so a
    /// machine that is not throttled keeps the budget itself.
    pub fn stop(mut self) -> (f64, String) {
        self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
        let periods = self.thread.take().and_then(|t| t.join().ok()).unwrap_or_default();
        if periods.is_empty() {
            return (1.0, "timer factor 1.00 (no wait read)".into());
        }
        let mean = periods.iter().sum::<f64>() / periods.len() as f64;
        let raw = mean / self.interval_ms;
        let f = if raw < 1.25 { 1.0 } else { raw };
        (f, format!("timer factor {f:.2} ({} waits of {} ms, mean {mean:.1} ms)", periods.len(), self.interval_ms))
    }

    /// How much later than asked one wait may wake here, in ms: the 99th
    /// percentile wait less the interval (0 while that wait is within the
    /// machine's own leeway, a quarter over the interval), with "timer
    /// lateness <l> ms (<n> waits of <i> ms, mean <m> ms, p99 <w> ms)". On
    /// a machine whose CPU quota runs out (a container whose lanes share
    /// it) a thread that becomes runnable waits for the next quota period,
    /// whatever the work it then does: such a wait adds a time, not a
    /// multiple, up to a whole period (the mean lateness is half of one).
    pub fn stop_late(mut self) -> (f64, String) {
        self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
        let mut periods = self.thread.take().and_then(|t| t.join().ok()).unwrap_or_default();
        if periods.is_empty() {
            return (0.0, "timer lateness 0 ms (no wait read)".into());
        }
        periods.sort_by(f64::total_cmp);
        let mean = periods.iter().sum::<f64>() / periods.len() as f64;
        let p99 = periods[(periods.len() * 99 / 100).min(periods.len() - 1)];
        let late = if p99 / self.interval_ms < 1.25 { 0.0 } else { p99 - self.interval_ms };
        (late, format!("timer lateness {late:.1} ms ({} waits of {} ms, mean {mean:.1} ms, p99 {p99:.1} ms)", periods.len(), self.interval_ms))
    }
}

/// How much slower a fixed piece of CPU work runs during a measured series
/// than at its fastest in the same series: a thread of its own runs one
/// slice of work every 20 ms, and the factor is the median slice over the
/// fastest (at least 1). A machine whose CPUs other work takes (a container
/// whose lanes share its CPU quota, a VM whose host is busy) runs every
/// slice of work slower without its load average showing it; the fastest
/// slice is the work at rest, read in the same run, so no constant of this
/// machine stands for it.
pub struct WorkGauge {
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<Vec<f64>>>,
}

impl WorkGauge {
    pub fn start() -> WorkGauge {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let st = stop.clone();
        let thread = std::thread::Builder::new()
            .name("jnv-test-work".into())
            .spawn(move || {
                let mut slices = Vec::new();
                let mut x = 0x9e37_79b9_7f4a_7c15u64;
                while !st.load(std::sync::atomic::Ordering::SeqCst) {
                    let t = std::time::Instant::now();
                    for _ in 0..200_000 {
                        x = std::hint::black_box(x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407));
                    }
                    slices.push(t.elapsed().as_secs_f64() * 1000.0);
                    std::thread::sleep(std::time::Duration::from_millis(20));
                }
                std::hint::black_box(x);
                slices
            })
            .ok();
        WorkGauge { stop, thread }
    }

    /// The factor (1 when nothing was read) and "work factor <f> (<n>
    /// slices, median <m> ms, fastest <b> ms)".
    pub fn stop(mut self) -> (f64, String) {
        self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
        let mut slices = self.thread.take().and_then(|t| t.join().ok()).unwrap_or_default();
        if slices.is_empty() {
            return (1.0, "work factor 1.00 (no slice read)".into());
        }
        slices.sort_by(f64::total_cmp);
        let (fastest, median) = (slices[0], slices[slices.len() / 2]);
        // Under half again of the fastest is the machine's own spread
        // (cores of two speeds, their clocks), not other work: read as 1.
        let raw = median / fastest.max(1e-6);
        let f = if raw < 1.5 { 1.0 } else { raw };
        (f, format!("work factor {f:.2} ({} slices, median {median:.3} ms, fastest {fastest:.3} ms)", slices.len()))
    }
}

/// macOS: why this process runs below the default QoS, if it does, `None`
/// at the default. A process clamped to utility or background
/// (`taskpolicy -c`, a launchd job of `ProcessType` Background) has its
/// main thread at that class, or is in the background (`PRIO_DARWIN_BG`);
/// the helper and its engine processes inherit the clamp, and macOS runs
/// them on its efficiency cores and coalesces their timers, so work that
/// costs nothing at the default (WebKit's own on the helper's main thread
/// for about 5 s after a page changes) shows in their CPU time, and
/// anything a timer paces comes late. (The GitHub macOS runner's jobs act
/// so: a 5 ms sleep took 13 to 42 ms there, and a live view paced every
/// 50 ms framed every 78.) Elsewhere `None`.
pub fn clamped() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn pthread_main_thread_np() -> libc::pthread_t;
            fn pthread_get_qos_class_np(thread: libc::pthread_t, qos: *mut u32, relative: *mut libc::c_int) -> libc::c_int;
        }
        // SAFETY: the main thread's handle is valid for the process's life;
        // the QoS query writes two plain values; getpriority reads this
        // process's own state.
        let (qos, bg) = unsafe {
            let (mut q, mut r) = (0u32, 0);
            let ok = pthread_get_qos_class_np(pthread_main_thread_np(), &mut q, &mut r) == 0;
            (if ok { Some(q) } else { None }, libc::getpriority(libc::PRIO_DARWIN_PROCESS, 0))
        };
        let name = |q: u32| match q {
            0x21 => "user interactive",
            0x19 => "user initiated",
            0x15 => "default",
            0x11 => "utility",
            0x09 => "background",
            _ => "unspecified",
        };
        match (qos, bg) {
            (_, 1) => Some(format!("this process runs in the background (PRIO_DARWIN_BG; its main thread's QoS {})", qos.map_or("unread", name))),
            (Some(q), _) if q == 0x11 || q == 0x09 => Some(format!("this process runs clamped below the default QoS (its main thread's QoS {})", name(q))),
            _ => None,
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// The frame interval of a live view: the mean ms per animation frame over
/// 30 frames in its page (its eval answers once the promise does).
pub fn frame_interval(l: &mut client::Lib, view: u64) -> f64 {
    const SRC: &str = "new Promise(r => { let n = 0, t0 = 0; const f = t => { if (!t0) t0 = t; \
                       if (++n === 31) r((t - t0) / 30); else requestAnimationFrame(f); }; requestAnimationFrame(f); })";
    let j = l.send(jupynvim::runtime::abi::WEB_VIEW_EVAL, view, 0, "{}", SRC.as_bytes());
    let r = l.wait_job(j, 15_000);
    assert_eq!(r.status, jupynvim::runtime::abi::OK, "the frame interval of view {view}: {}", r.text);
    r.json()["value"].as_f64().unwrap_or_else(|| panic!("the frame interval of view {view} is not a number: {}", r.text))
}

/// A frame interval's factor: max(1, interval / 16.7 ms). A budget measured
/// in an engine that draws a frame every `interval` ms scales by it.
pub fn frame_factor(interval: f64) -> f64 {
    (interval / 16.7).max(1.0)
}

/// The library's web client driven the way Neovim drives it: through the
/// exported `jnv_*` functions on a real `jnv_open` context, with the wake
/// fd watched and every completion collected by `jnv_poll`. The helper is
/// the freshly built `jupynvim-web`.
///
/// Every `Lib` holds [`client::TEST_LOCK`] for its whole life, so the
/// client tests run one at a time: they count this process's descriptors,
/// time calls and kill helpers by pid. Dropping a `Lib` closes its context
/// and waits until every helper pid it saw is gone (killing one that is
/// still there after 3 s, which a test then reports), so no test leaves a
/// process behind.
///
/// `jnv_web_send` reads a request's head and body in place until the
/// request's completion is collected, so [`Lib::try_send`] sends copies it
/// keeps (anchors) and, when the completion comes, overwrites them with
/// 0xA5 and keeps them while the context is open: a library that read a
/// request's bytes after its completion would see that pattern, never
/// freed memory (a check that cannot crash the test). Once `jnv_close`
/// returned they are freed (the library never reads a completed
/// request); the copies of requests that never completed are kept for the
/// rest of the process, as the contract asks.
pub mod client {
    use std::cell::RefCell;
    use std::collections::{HashMap, VecDeque};
    use std::ffi::c_char;
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::ptr::{null, null_mut};
    use std::sync::{Mutex, MutexGuard};
    use std::time::{Duration, Instant};

    use jupynvim::runtime::abi::*;
    use jupynvim::*;
    use serde_json::Value;

    use super::raw::{append_pid_line, core_version, TempDir, BIN};

    pub static TEST_LOCK: Mutex<()> = Mutex::new(());

    /// One `jnv_done` record, its result copied out as text.
    #[derive(Debug, Clone)]
    pub struct Rec {
        pub job: u64,
        pub kind: u32,
        pub status: i32,
        pub text: String,
        /// When the test collected it.
        pub at: Instant,
        /// Its place in the order `jnv_poll` returned records.
        pub seq: u64,
    }

    impl Rec {
        pub fn json(&self) -> Value {
            serde_json::from_str(&self.text).unwrap_or_else(|e| panic!("not JSON ({e}): {}", self.text))
        }
        /// The error code of an error record.
        pub fn code(&self) -> String {
            self.json()["code"].as_str().unwrap_or("").to_string()
        }
    }

    /// A fake engine document: `<!--jnv-fake {json}-->`.
    pub fn doc(directive: &str) -> Vec<u8> {
        format!("<!--jnv-fake {directive}-->").into_bytes()
    }

    /// A render head: width in CSS pixels and scale, the rest default.
    pub fn head(width: u32, scale: f64) -> String {
        format!("{{\"width\":{width},\"scale\":{scale}}}")
    }

    /// FNV-1a 64 of `b` as the helper's `sum` writes it (16 lowercase hex
    /// digits; hello `"sums":true`).
    pub fn fnv1a64(b: &[u8]) -> String {
        let mut h: u64 = 0xcbf2_9ce4_8422_2325;
        for &x in b {
            h ^= x as u64;
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        format!("{h:016x}")
    }

    /// A fake engine document of exactly `size` bytes: `directive`, then a
    /// comment of filler that differs from one call to the next (`seed`),
    /// so no two such documents are equal.
    pub fn big_doc(directive: &str, size: usize, seed: u64) -> Vec<u8> {
        let mut d = doc(directive);
        d.extend(b"<!--");
        let mut x = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
        while d.len() < size - 3 {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            // Letters only: nothing that could end the comment.
            d.push(b'a' + (x % 26) as u8);
        }
        d.extend(b"-->");
        assert_eq!(d.len(), size);
        d
    }

    /// The config text for the freshly built helper with `engine` in the
    /// hello, the log in `log`, plus `extra` lines.
    pub fn config_text(log: &Path, engine: &str, want: &str, extra: &str) -> String {
        config_text_hello(log, engine, want, "", extra)
    }

    /// [`config_text`] with `hello_extra` (`,"key":value` pairs) added to
    /// the hello. JUPYNVIM_CHROME, when set, is the hello's Chrome list
    /// (unless `hello_extra` gives one), as the plugin's own hello names
    /// it: the suite then runs on that build, not on whichever Chrome sits
    /// in the usual places.
    pub fn config_text_hello(log: &Path, engine: &str, want: &str, hello_extra: &str, extra: &str) -> String {
        let chrome = match std::env::var("JUPYNVIM_CHROME") {
            Ok(c) if !c.is_empty() && !hello_extra.contains("\"chrome\"") => {
                format!(",\"chrome\":[{}]", serde_json::Value::from(c))
            }
            _ => String::new(),
        };
        let mut t = format!(
            "helper={BIN}\nlog={}\nhello={{\"want\":\"{want}\",\"engine\":\"{engine}\",\"log\":\"debug\"{hello_extra}{chrome}}}\n",
            log.display()
        );
        t.push_str(extra);
        t
    }

    /// Whether `pid` names no process (reaped, or never there).
    pub fn pid_gone(pid: i32) -> bool {
        // SAFETY: signal 0 only checks that the pid exists.
        let rc = unsafe { libc::kill(pid, 0) };
        rc != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
    }

    /// Wait until `pid` is gone, at most `ms` read by the load
    /// ([`super::Within`]); true when it went.
    pub fn wait_gone(pid: i32, ms: u64) -> bool {
        wait_gone_within(pid, &mut super::Within::new(ms))
    }

    /// Wait until `pid` is gone, at most until `w` runs out (a limit
    /// several waits share); true when it went.
    pub fn wait_gone_within(pid: i32, w: &mut super::Within) -> bool {
        loop {
            if pid_gone(pid) {
                return true;
            }
            if w.out() {
                println!("process {pid} still runs at the limit ({})", w.says());
                return false;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    /// Whether `pid` runs this test run's helper binary (a pid can be
    /// reused once its helper is reaped; this tells the two apart).
    pub fn is_helper(pid: i32) -> bool {
        let out = std::process::Command::new("ps").args(["-o", "command=", "-p", &pid.to_string()]).output();
        match out {
            Ok(o) => String::from_utf8_lossy(&o.stdout).contains(BIN),
            Err(_) => false,
        }
    }

    /// Open descriptors of this process, counted over 0 to 4095.
    pub fn open_fds() -> usize {
        // SAFETY: F_GETFD only reads a descriptor's flags.
        (0..4096).filter(|&fd| unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0).count()
    }

    /// Wait until the descriptor count stays the same for 300 ms (at most
    /// 5 s), so threads of earlier tests that are still closing theirs are
    /// done; the count.
    pub fn stable_fds() -> usize {
        let end = Instant::now() + Duration::from_secs(5);
        let mut last = open_fds();
        let mut since = Instant::now();
        while Instant::now() < end {
            std::thread::sleep(Duration::from_millis(20));
            let n = open_fds();
            if n != last {
                last = n;
                since = Instant::now();
            } else if since.elapsed() >= Duration::from_millis(300) {
                break;
            }
        }
        last
    }

    /// A request's head and body as `try_send` copied them.
    type HeadBody = (Vec<u8>, Vec<u8>);

    pub struct Lib {
        pub ctx: *mut JnvCtx,
        pub wake: i32,
        pub dir: TempDir,
        pub log: PathBuf,
        pub engine: String,
        /// Records collected and not yet taken by a wait.
        pub recs: VecDeque<Rec>,
        /// Every job-0 record (engine and helper events), in order.
        pub events: Vec<Rec>,
        /// Every helper pid this test saw.
        pub pids: Vec<i32>,
        pub leftover: Vec<i32>,
        /// How many completion records each job got (job 0, the events,
        /// left out).
        pub completions: HashMap<u64, usize>,
        /// The copies `try_send` sent, by job, until the job's completion
        /// is collected: the library reads them in place until then.
        anchors: RefCell<HashMap<u64, HeadBody>>,
        /// Those copies once their job completed, overwritten with 0xA5,
        /// kept while the context is open and freed once it is closed.
        retired: RefCell<Vec<HeadBody>>,
        seq: u64,
        _g: MutexGuard<'static, ()>,
    }

    impl Lib {
        /// A context with one worker, its wake fd taken, configured for
        /// `engine` with `extra` config lines.
        pub fn open(engine: &str, extra: &str) -> Lib {
            Lib::open_hello(engine, "", extra)
        }

        /// [`Lib::open`] with `hello_extra` (`,"key":value` pairs) in the
        /// hello.
        pub fn open_hello(engine: &str, hello_extra: &str, extra: &str) -> Lib {
            let mut l = Lib::bare();
            l.engine = engine.to_string();
            let text = config_text_hello(&l.log, engine, &core_version(), hello_extra, extra);
            assert_eq!(l.configure(&text), OK, "config: {text}");
            l
        }

        /// A context with one worker and its wake fd taken, not configured.
        pub fn bare() -> Lib {
            let g = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
            let dir = TempDir::new("client");
            let log = dir.path().join("web.log");
            let mut err: *mut JnvBuf = null_mut();
            let ctx = unsafe { jnv_open(1, &mut err) };
            assert!(!ctx.is_null(), "jnv_open failed");
            let wake = unsafe { jnv_wake_fd(ctx) };
            assert!(wake >= 0, "wake fd");
            Lib {
                ctx,
                wake,
                dir,
                log,
                engine: "fake".into(),
                recs: VecDeque::new(),
                events: Vec::new(),
                pids: Vec::new(),
                leftover: Vec::new(),
                completions: HashMap::new(),
                anchors: RefCell::new(HashMap::new()),
                retired: RefCell::new(Vec::new()),
                seq: 0,
                _g: g,
            }
        }

        pub fn configure(&self, text: &str) -> i32 {
            unsafe { jnv_web_config(self.ctx, text.as_ptr() as *const c_char, text.len()) }
        }

        /// Configure again with this test's helper, log and engine, the
        /// given `want` and extra lines.
        pub fn reconfigure(&self, want: &str, extra: &str) -> i32 {
            self.configure(&config_text(&self.log, &self.engine, want, extra))
        }

        /// `jnv_web_send` of copies of `head` and `body`, which this `Lib`
        /// keeps until the job's completion is collected (see the module).
        pub fn try_send(&self, op: u32, view: u64, flags: u32, head: &str, body: &[u8]) -> (i32, u64) {
            let (h, b) = (head.as_bytes().to_vec(), body.to_vec());
            // SAFETY: the copies stay alive and unchanged in `anchors` until
            // the job's completion is collected (`pump`), and for the rest
            // of the process after close (`Drop`); a refusal keeps nothing.
            let (st, job) = unsafe { self.send_borrowed(op, view, flags, &h, &b) };
            if st == OK {
                self.anchors.borrow_mut().insert(job, (h, b));
            }
            (st, job)
        }

        /// `jnv_web_send` of `head` and `body` themselves (an empty one as
        /// NULL), read in place by the library.
        ///
        /// # Safety
        /// Both stay alive and unchanged until the job's completion is
        /// collected by [`Lib::pump`], or for the rest of the process once
        /// the context is closed.
        pub unsafe fn send_borrowed(&self, op: u32, view: u64, flags: u32, head: &[u8], body: &[u8]) -> (i32, u64) {
            let ptr = |b: &[u8]| if b.is_empty() { null() } else { b.as_ptr() as *const c_char };
            let mut job = 0u64;
            let st = unsafe { jnv_web_send(self.ctx, op, view, flags, ptr(head), head.len(), ptr(body), body.len(), &mut job) };
            (st, job)
        }

        /// How many completion records `job` got so far.
        pub fn completions_of(&self, job: u64) -> usize {
            self.completions.get(&job).copied().unwrap_or(0)
        }

        /// A completed job's copies: overwritten with 0xA5 and kept.
        fn retire(&self, job: u64) {
            if let Some((mut h, mut b)) = self.anchors.borrow_mut().remove(&job) {
                h.fill(0xa5);
                b.fill(0xa5);
                self.retired.borrow_mut().push((h, b));
            }
        }

        pub fn send(&self, op: u32, view: u64, flags: u32, head: &str, body: &[u8]) -> u64 {
            let (st, job) = self.try_send(op, view, flags, head, body);
            assert_eq!(st, OK, "jnv_web_send op {op} view {view} flags {flags}");
            assert!(job > 0);
            job
        }

        /// A RENDER of a fake document at `width` CSS pixels, scale 1.
        pub fn render(&self, directive: &str, width: u32, cache: bool) -> u64 {
            let flags = if cache { WEB_CACHE } else { 0 };
            self.send(WEB_RENDER, 0, flags, &head(width, 1.0), &doc(directive))
        }

        /// Collect every completion that is ready, waiting at most `ms` for
        /// the wake fd to become readable; how many came.
        pub fn pump(&mut self, ms: i32) -> usize {
            let mut pfd = libc::pollfd { fd: self.wake, events: libc::POLLIN, revents: 0 };
            let ready = unsafe { libc::poll(&mut pfd, 1, ms) };
            if ready > 0 {
                let mut b = [0u8; 64];
                unsafe { libc::read(self.wake, b.as_mut_ptr() as *mut libc::c_void, b.len()) };
            }
            let mut n = 0;
            loop {
                let mut out = [JnvDone { job: 0, kind: 0, status: 0, result: null_mut() }; 32];
                let k = unsafe { jnv_poll(self.ctx, out.as_mut_ptr(), out.len()) };
                for d in &out[..k] {
                    let text = if d.result.is_null() {
                        String::new()
                    } else {
                        let b = unsafe { &*d.result };
                        let s = String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(b.ptr, b.len) }).into_owned();
                        unsafe { jnv_buf_free(d.result) };
                        s
                    };
                    self.seq += 1;
                    let r = Rec { job: d.job, kind: d.kind, status: d.status, text, at: Instant::now(), seq: self.seq };
                    if r.job == 0 {
                        self.note_event(&r);
                        self.events.push(r.clone());
                    } else {
                        *self.completions.entry(r.job).or_insert(0) += 1;
                        self.retire(r.job);
                    }
                    self.recs.push_back(r);
                }
                n += k;
                if k < out.len() {
                    break;
                }
            }
            n
        }

        fn note_event(&mut self, r: &Rec) {
            if let Ok(v) = serde_json::from_str::<Value>(&r.text) {
                if v["event"] == "engine" {
                    if let Some(p) = v["pid"].as_i64() {
                        self.note_pid(p as i32);
                    }
                }
            }
        }

        pub fn note_pid(&mut self, pid: i32) {
            if pid > 0 && !self.pids.contains(&pid) {
                self.pids.push(pid);
                if let Some(p) = std::env::var_os("JNV_WEB_PID_LOG") {
                    let _ = append_pid_line(Path::new(&p), pid as u32);
                }
            }
        }

        /// The completion of `job` (kind WEB), at most `ms` read by the
        /// load ([`super::Within`]).
        pub fn wait_job(&mut self, job: u64, ms: u64) -> Rec {
            let mut w = super::Within::new(ms);
            loop {
                if let Some(i) = self.recs.iter().position(|r| r.job == job) {
                    let r = self.recs.remove(i).unwrap();
                    assert_eq!(r.kind, KIND_WEB, "kind of job {job}: {r:?}");
                    return r;
                }
                let left = w.left_ms();
                if left == 0 {
                    panic!(
                        "no completion of job {job} within the limit ({}); state {}; events {:?}; log tail:\n{}",
                        w.says(),
                        self.state_text(),
                        self.events,
                        self.log_tail()
                    );
                }
                self.pump(left.clamp(1, 50) as i32);
            }
        }

        /// The completion of `job`, which must be OK; its reply JSON.
        pub fn ok(&mut self, job: u64, ms: u64) -> Value {
            let r = self.wait_job(job, ms);
            assert_eq!(r.status, OK, "job {job}: {}", r.text);
            r.json()
        }

        /// The next event (job 0) not taken yet that `pred` accepts, at
        /// most `ms` read by the load ([`super::Within`]).
        pub fn wait_event(&mut self, ms: u64, pred: impl FnMut(&Value) -> bool) -> Rec {
            self.wait_event_within(&mut super::Within::new(ms), pred)
        }

        /// [`Lib::wait_event`] until `w` runs out (a limit several waits
        /// share).
        pub fn wait_event_within(&mut self, w: &mut super::Within, mut pred: impl FnMut(&Value) -> bool) -> Rec {
            loop {
                if let Some(i) = self.recs.iter().position(|r| r.job == 0 && pred(&r.json())) {
                    let r = self.recs.remove(i).unwrap();
                    assert_eq!(r.kind, KIND_WEB_EVENT, "event kind: {r:?}");
                    assert_eq!(r.status, OK, "event status: {r:?}");
                    return r;
                }
                let left = w.left_ms();
                if left == 0 {
                    panic!("no such event within the limit ({}); events {:?}; state {}", w.says(), self.events, self.state_text());
                }
                self.pump(left.clamp(1, 50) as i32);
            }
        }

        /// An engine event with `state`.
        pub fn wait_engine(&mut self, state: &str, ms: u64) -> Value {
            self.wait_event(ms, |v| v["event"] == "engine" && v["state"] == state).json()
        }

        pub fn state_text(&self) -> String {
            let mut out: *mut JnvBuf = null_mut();
            let st = unsafe { jnv_web_state(self.ctx, &mut out) };
            assert_eq!(st, OK, "jnv_web_state");
            assert!(!out.is_null());
            let b = unsafe { &*out };
            let s = String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(b.ptr, b.len) }).into_owned();
            unsafe { jnv_buf_free(out) };
            s
        }

        /// The decoded `jnv_web_state`; a running helper's pid is noted.
        pub fn state(&mut self) -> Value {
            let v: Value = serde_json::from_str(&self.state_text()).expect("state is JSON");
            if let Some(p) = v["pid"].as_i64() {
                self.note_pid(p as i32);
            }
            v
        }

        pub fn pid(&mut self) -> i32 {
            let v = self.state();
            v["pid"].as_i64().unwrap_or_else(|| panic!("no pid in {v}")) as i32
        }

        /// `jnv_web_frame`: the buffer, or the status.
        pub fn frame(&self, id: u64) -> Result<*mut JnvBuf, i32> {
            let mut out: *mut JnvBuf = null_mut();
            let st = unsafe { jnv_web_frame(self.ctx, id, &mut out) };
            if st == OK {
                assert!(!out.is_null());
                Ok(out)
            } else {
                assert!(out.is_null(), "out stays NULL on failure");
                Err(st)
            }
        }

        /// A frame's pixels copied out, the buffer freed.
        pub fn pixels(&self, id: u64) -> Vec<u8> {
            let b = self.frame(id).unwrap_or_else(|st| panic!("frame {id}: status {st}"));
            let v = unsafe { std::slice::from_raw_parts((*b).ptr, (*b).len).to_vec() };
            unsafe { jnv_buf_free(b) };
            v
        }

        pub fn stop(&self) -> i32 {
            unsafe { jnv_web_stop(self.ctx) }
        }

        pub fn cancel(&self, job: u64) -> i32 {
            unsafe { jnv_cancel(self.ctx, job) }
        }

        /// `jnv_close`, timed; the context is gone afterwards.
        pub fn close(&mut self) -> Duration {
            let t = Instant::now();
            unsafe { jnv_close(self.ctx) };
            let d = t.elapsed();
            self.ctx = null_mut();
            // Completed requests are never read again: their copies go.
            self.retired.borrow_mut().clear();
            d
        }

        pub fn log_text(&self) -> String {
            fs::read_to_string(&self.log).unwrap_or_default()
        }

        pub fn log_tail(&self) -> String {
            let t = self.log_text();
            let lines: Vec<&str> = t.lines().collect();
            lines[lines.len().saturating_sub(30)..].join("\n")
        }

        /// The helper's log lines for requests of `op`.
        pub fn requests_logged(&self, op: u16) -> usize {
            let needle = format!("request op {op} job ");
            self.log_text().lines().filter(|l| l.contains(&needle)).count()
        }

        /// Whether the helper's log shows request `job` of `op` arriving.
        pub fn logged_job(&self, op: u16, job: u64) -> bool {
            let needle = format!("request op {op} job {job} ");
            self.log_text().lines().any(|l| l.contains(&needle))
        }

        /// Wait until the helper's log holds `text`, at most `ms` read by
        /// the load ([`super::Within`]).
        pub fn wait_log(&mut self, text: &str, ms: u64) {
            let mut w = super::Within::new(ms);
            while !self.log_text().contains(text) {
                assert!(!w.out(), "the helper never logged {text:?} within the limit ({}); log tail:\n{}", w.says(), self.log_tail());
                self.pump(5);
            }
        }
    }

    impl Drop for Lib {
        fn drop(&mut self) {
            if !self.ctx.is_null() {
                let _ = self.state();
                self.close();
            }
            // After close the library may still read a request it never
            // completed, so its copies are never freed (`close` freed the
            // retired ones).
            std::mem::forget(std::mem::take(&mut *self.anchors.borrow_mut()));
            unsafe { libc::close(self.wake) };
            for &p in &self.pids {
                if !wait_gone(p, 3000) && is_helper(p) {
                    self.leftover.push(p);
                    // SAFETY: a helper this test saw, still running this
                    // test's binary (checked just above); never a group.
                    unsafe { libc::kill(p, libc::SIGKILL) };
                }
            }
            // A failing test keeps the helper's whole log when
            // JNV_WEB_KEEP_LOGS names a directory (for diagnosis).
            if std::thread::panicking() {
                if let Some(dir) = std::env::var_os("JNV_WEB_KEEP_LOGS") {
                    let name = std::thread::current().name().unwrap_or("test").replace("::", "-");
                    let _ = fs::copy(&self.log, Path::new(&dir).join(format!("{name}.log")));
                }
            }
            if !self.leftover.is_empty() && !std::thread::panicking() {
                panic!("helpers still running 3 s after close: {:?}", self.leftover);
            }
        }
    }
}
