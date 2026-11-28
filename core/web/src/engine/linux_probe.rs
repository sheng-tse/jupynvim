//! The probe child of the Linux WebKit engines.
//!
//! WebKit aborts its UI process when its browser sandbox cannot start
//! (bubblewrap finds no user namespaces, or may not mount `/proc`), and in
//! the helper that UI process is the helper itself. So before the helper
//! starts WebKitGTK or WPE, [`probe_engine`] starts that engine once in a
//! child (`jupynvim-web --probe-engine gtk|wpe --tmp <dir>`, which makes no
//! core dump), which renders a 64 x 32 green page and prints `ok
//! <version>` or `fail <why>`. The verdict comes from [`probe_why`] (pure,
//! compiled everywhere): the child's own line, or for a child that died,
//! WebKit's last words on its stderr. A reason that is the sandbox's ends
//! with the hint that `web.sandbox = false` renders without it; the sandbox
//! is never turned off silently. Verdicts are kept per engine and sandbox
//! setting for the helper's life.

/// How a probe child ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ended {
    Exited(i32),
    Signaled(i32),
    /// It ran past the cap and was killed.
    TimedOut,
}

/// The cap on a probe child, spawn to verdict.
pub const PROBE_CAP_SECS: u64 = 10;

/// What ends a reason that is the browser sandbox's.
pub const SANDBOX_HINT: &str =
    "the browser sandbox cannot start here (unprivileged user namespaces are off or restricted); web.sandbox = false renders without it";

/// The engine's name in reasons (`gtk` is `webkitgtk`).
pub fn engine_name(kind: &str) -> &str {
    match kind {
        "gtk" => "webkitgtk",
        k => k,
    }
}

/// Whether a reason is the browser sandbox's (bubblewrap's or Chrome's
/// own words for it).
pub fn is_sandbox_reason(why: &str) -> bool {
    ["bwrap", "namespace", "Operation not permitted", "No usable sandbox"].iter().any(|k| why.contains(k))
}

/// `why`, with the sandbox hint when it is the sandbox's reason.
pub fn with_sandbox_hint(why: String) -> String {
    if is_sandbox_reason(&why) && !why.ends_with(SANDBOX_HINT) {
        format!("{why}; {SANDBOX_HINT}")
    } else {
        why
    }
}

/// What a dead child said last that says something: its last line about
/// the sandbox when there is one (bubblewrap's words come before WebKit's
/// own error about the page process that never started), else its last
/// line that is not empty and not GLib's note that no accessibility bus
/// answers (which every start without a desktop session prints).
pub fn last_words(stderr_tail: &[String]) -> Option<&str> {
    let said = || {
        stderr_tail.iter().rev().map(|l| l.trim()).filter(|l| !l.is_empty() && !l.to_ascii_lowercase().contains("accessibility bus"))
    };
    said().find(|l| is_sandbox_reason(l)).or_else(|| said().next())
}

/// The verdict on a probe child of engine `kind` (`gtk`, `wpe`): its
/// version, or why the engine cannot run here.
pub fn probe_why(kind: &str, ended: Ended, stdout_line: Option<&str>, stderr_tail: &[String]) -> Result<String, String> {
    let name = engine_name(kind);
    let line = stdout_line.map(str::trim).unwrap_or("");
    let words = || last_words(stderr_tail).unwrap_or("it printed nothing");
    let why = match ended {
        Ended::TimedOut => format!("the {name} engine did not start within {PROBE_CAP_SECS} s"),
        Ended::Exited(0) if line.starts_with("ok ") || line == "ok" => {
            return Ok(line.strip_prefix("ok").unwrap_or("").trim().to_string());
        }
        _ if line.starts_with("fail ") || line == "fail" => {
            let w = line.strip_prefix("fail").unwrap_or("").trim();
            if w.is_empty() {
                format!("the {name} engine failed at start: {}", words())
            } else {
                w.to_string()
            }
        }
        Ended::Signaled(n) => format!("the {name} engine ended at start (signal {n}): {}", words()),
        Ended::Exited(0) => format!("the {name} engine's probe printed no verdict: {}", words()),
        Ended::Exited(n) => format!("the {name} engine ended at start (exit {n}): {}", words()),
    };
    Err(with_sandbox_hint(why))
}

#[cfg(target_os = "linux")]
pub use spawn::probe_engine;

#[cfg(target_os = "linux")]
mod spawn {
    use std::collections::HashMap;
    use std::io::{BufRead, BufReader};
    use std::os::unix::process::ExitStatusExt;
    use std::path::Path;
    use std::process::{Command, Stdio};
    use std::sync::{Arc, Mutex, OnceLock};
    use std::time::{Duration, Instant};

    use super::{probe_why, Ended, PROBE_CAP_SECS};
    use crate::log::Level;

    /// The stderr lines a verdict keeps.
    const TAIL: usize = 6;

    type Verdicts = Mutex<HashMap<(String, bool), Result<String, String>>>;

    fn verdicts() -> &'static Verdicts {
        static V: OnceLock<Verdicts> = OnceLock::new();
        V.get_or_init(|| Mutex::new(HashMap::new()))
    }

    /// Start engine `kind` (`gtk`, `wpe`) once in a probe child with the
    /// sandbox on or off, under `tmp` (`<tmp>/probe-<kind>`): its version,
    /// or why it cannot run here. Kept for the helper's life per `(kind,
    /// sandbox)`. Every line the child prints goes to the helper's log.
    pub fn probe_engine(kind: &str, sandbox: bool, tmp: &Path) -> Result<String, String> {
        let key = (kind.to_string(), sandbox);
        if let Some(v) = verdicts().lock().unwrap_or_else(|e| e.into_inner()).get(&key) {
            return v.clone();
        }
        let t = Instant::now();
        let v = run(kind, sandbox, tmp);
        let ms = t.elapsed().as_secs_f64() * 1000.0;
        match &v {
            Ok(ver) => log!(Level::Info, "probe {kind}: ok ({ver}), sandbox {sandbox}, in {ms:.1} ms"),
            Err(why) => log!(Level::Info, "probe {kind}: fail ({why}), sandbox {sandbox}, in {ms:.1} ms"),
        }
        verdicts().lock().unwrap_or_else(|e| e.into_inner()).insert(key, v.clone());
        v
    }

    fn run(kind: &str, sandbox: bool, tmp: &Path) -> Result<String, String> {
        let dir = tmp.join(format!("probe-{kind}"));
        let mut cmd = Command::new("/proc/self/exe");
        cmd.arg("--probe-engine").arg(kind).arg("--tmp").arg(&dir);
        cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        if sandbox {
            cmd.env_remove("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS");
        } else {
            cmd.env("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS", "1");
        }
        let mut child = cmd.spawn().map_err(|e| format!("the {} engine's probe could not start: {e}", super::engine_name(kind)))?;
        let pid = child.id() as i32;
        let verdict: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
        let tail: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let mut readers = Vec::new();
        if let Some(out) = child.stdout.take() {
            let verdict = verdict.clone();
            let k = kind.to_string();
            readers.push(std::thread::Builder::new().name("jnv-probe-o".into()).spawn(move || {
                for line in BufReader::new(out).lines() {
                    let Ok(line) = line else { break };
                    log!(Level::Info, "probe {k}: {line}");
                    let t = line.trim();
                    if t == "ok" || t == "fail" || t.starts_with("ok ") || t.starts_with("fail ") {
                        *verdict.lock().unwrap_or_else(|e| e.into_inner()) = Some(t.to_string());
                    }
                }
            }));
        }
        if let Some(err) = child.stderr.take() {
            let tail = tail.clone();
            let k = kind.to_string();
            readers.push(std::thread::Builder::new().name("jnv-probe-e".into()).spawn(move || {
                for line in BufReader::new(err).lines() {
                    let Ok(line) = line else { break };
                    log!(Level::Info, "probe {k}: {line}");
                    let mut t = tail.lock().unwrap_or_else(|e| e.into_inner());
                    t.push(line);
                    if t.len() > TAIL {
                        t.remove(0);
                    }
                }
            }));
        }
        let end = Instant::now() + Duration::from_secs(PROBE_CAP_SECS);
        let ended = loop {
            match child.try_wait() {
                Ok(Some(st)) => break st.code().map(Ended::Exited).or(st.signal().map(Ended::Signaled)).unwrap_or(Ended::Exited(-1)),
                Ok(None) if Instant::now() >= end => {
                    // SAFETY: our own unreaped child: its pid is still ours.
                    unsafe { libc::kill(pid, libc::SIGKILL) };
                    let _ = child.wait();
                    break Ended::TimedOut;
                }
                Ok(None) => std::thread::sleep(Duration::from_millis(5)),
                Err(e) => {
                    // SAFETY: as above.
                    unsafe { libc::kill(pid, libc::SIGKILL) };
                    let _ = child.wait();
                    return Err(format!("the {} engine's probe could not be waited for: {e}", super::engine_name(kind)));
                }
            }
        };
        // The readers end with the child's pipes, which WebKit's own
        // processes may hold open for a moment after the child: wait for
        // the verdict line (or both pipes' end), 1 s at most, and a dead
        // child's last words a moment longer.
        let readers: Vec<_> = readers.into_iter().flatten().collect();
        let rend = Instant::now() + Duration::from_millis(1000);
        let done = |rs: &[std::thread::JoinHandle<()>]| rs.iter().all(|r| r.is_finished());
        while Instant::now() < rend && !done(&readers) {
            let got = verdict.lock().unwrap_or_else(|e| e.into_inner()).is_some();
            if got && !matches!(ended, Ended::Signaled(_)) {
                break;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        for r in readers {
            if r.is_finished() {
                let _ = r.join();
            }
        }
        let line = verdict.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let tail = tail.lock().unwrap_or_else(|e| e.into_inner()).clone();
        probe_why(kind, ended, line.as_deref(), &tail)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn an_ok_line_with_exit_0_is_the_version() {
        assert_eq!(probe_why("gtk", Ended::Exited(0), Some("ok WebKitGTK 2.50.6 (4.1)"), &[]), Ok("WebKitGTK 2.50.6 (4.1)".into()));
        assert_eq!(probe_why("wpe", Ended::Exited(0), Some("ok WPE WebKit 2.48.3 (API 2.0)\n"), &lines(&["noise"])), Ok("WPE WebKit 2.48.3 (API 2.0)".into()));
    }

    #[test]
    fn a_fail_line_is_the_reason() {
        assert_eq!(
            probe_why("gtk", Ended::Exited(3), Some("fail the page did not load: no display"), &lines(&["x"])),
            Err("the page did not load: no display".into())
        );
        assert_eq!(probe_why("wpe", Ended::Exited(3), Some("fail no answer in 8 s"), &[]), Err("no answer in 8 s".into()));
        // An ok line that did not exit 0 is no verdict of success.
        let e = probe_why("gtk", Ended::Exited(3), Some("ok 1"), &lines(&["late failure"])).unwrap_err();
        assert_eq!(e, "the webkitgtk engine ended at start (exit 3): late failure");
    }

    #[test]
    fn a_signal_death_says_webkits_last_words_with_the_sandbox_hint() {
        let tail = lines(&[
            "bwrap: Creating new namespace failed: Operation not permitted",
            "",
            "(jupynvim-web:12): GLib-GIO-WARNING **: Couldn't connect to accessibility bus: Failed to connect to socket",
        ]);
        let e = probe_why("gtk", Ended::Signaled(5), None, &tail).unwrap_err();
        assert_eq!(
            e,
            "the webkitgtk engine ended at start (signal 5): bwrap: Creating new namespace failed: Operation not permitted; \
             the browser sandbox cannot start here (unprivileged user namespaces are off or restricted); web.sandbox = false renders without it"
        );
        assert!(e.ends_with("web.sandbox = false renders without it"));
        let e = probe_why("wpe", Ended::Signaled(5), None, &lines(&["bwrap: Can't mount proc on /proc: Operation not permitted"])).unwrap_err();
        assert!(e.starts_with("the wpe engine ended at start (signal 5): bwrap: Can't mount proc"), "{e}");
        assert!(e.ends_with(SANDBOX_HINT), "{e}");
    }

    #[test]
    fn bubblewraps_words_win_over_webkits_error_after_them() {
        // As WPE 2.48 and WebKitGTK 2.54 print it where user namespaces are
        // off (Docker's default security).
        let tail = lines(&[
            "bwrap: No permissions to create a new namespace, likely because the kernel does not allow non-privileged user namespaces.",
            "",
            "** (process:165): ERROR **: 12:04:07.305: readPIDFromPeer: Unexpected short read from PID socket",
        ]);
        let e = probe_why("wpe", Ended::Signaled(5), None, &tail).unwrap_err();
        assert!(e.starts_with("the wpe engine ended at start (signal 5): bwrap: No permissions to create a new namespace"), "{e}");
        assert!(e.ends_with(SANDBOX_HINT), "{e}");
        let e = probe_why("gtk", Ended::Signaled(5), None, &lines(&["** ERROR **: Connection: failed to receive credentials"])).unwrap_err();
        assert_eq!(e, "the webkitgtk engine ended at start (signal 5): ** ERROR **: Connection: failed to receive credentials");
    }

    #[test]
    fn a_death_that_is_not_the_sandbox_gets_no_hint() {
        let e = probe_why("gtk", Ended::Signaled(11), None, &lines(&["Unable to init server: Could not connect: Connection refused"])).unwrap_err();
        assert_eq!(e, "the webkitgtk engine ended at start (signal 11): Unable to init server: Could not connect: Connection refused");
        let e = probe_why("wpe", Ended::Signaled(9), None, &lines(&["", "  "])).unwrap_err();
        assert_eq!(e, "the wpe engine ended at start (signal 9): it printed nothing");
        // Only the accessibility note: nothing else was said.
        let e = probe_why("gtk", Ended::Signaled(6), None, &lines(&["Couldn't connect to accessibility bus: x"])).unwrap_err();
        assert_eq!(e, "the webkitgtk engine ended at start (signal 6): it printed nothing");
    }

    #[test]
    fn a_timeout_says_so() {
        assert_eq!(probe_why("gtk", Ended::TimedOut, None, &lines(&["anything"])), Err("the webkitgtk engine did not start within 10 s".into()));
        assert_eq!(probe_why("wpe", Ended::TimedOut, Some("ok 2.48"), &[]), Err("the wpe engine did not start within 10 s".into()));
    }

    #[test]
    fn chromes_own_sandbox_words_get_the_hint_once() {
        let w = with_sandbox_hint("Chrome ended at start: No usable sandbox! Update your kernel".into());
        assert!(w.ends_with(SANDBOX_HINT), "{w}");
        assert_eq!(with_sandbox_hint(w.clone()), w, "the hint is added once");
        assert_eq!(with_sandbox_hint("Chrome ended at start: out of memory".into()), "Chrome ended at start: out of memory");
    }
}
