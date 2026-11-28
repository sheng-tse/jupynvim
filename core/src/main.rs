// jupynvim-core: Jupyter notebook backend for Neovim
//
// Speaks msgpack-rpc over stdio to the Lua frontend.
// Speaks Jupyter wire protocol (ZMQ + HMAC-SHA256) to kernels.
// Owns .ipynb parsing/writing.

use anyhow::Result;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;
use tracing_subscriber::EnvFilter;

mod kernel;
mod kitty;
mod logfile;
mod notebook;
mod rpc;
mod session;
mod widgets;
mod writes;

/// The absolute path of core.log, set by init_logging.
static LOG_FILE: OnceLock<PathBuf> = OnceLock::new();

/// Where core.log is, or None before logging is set up.
pub fn log_file() -> Option<&'static PathBuf> {
    LOG_FILE.get()
}

/// How long teardown waits for blocking work to finish. Blocking work at exit
/// is a directory walk (spawn_blocking in rpc/search.rs), a tokio::fs call
/// (rpc/fs.rs) or the writer's stdout write, which blocks when the frontend
/// stops reading. PTY readers and the stdin reader are plain threads and are
/// not waited for. Tasks are dropped at once; this only bounds the wait for
/// blocking work.
const TEARDOWN_GRACE: Duration = Duration::from_millis(500);

/// Serializes the tests that set the panic hook or panic on purpose. The hook
/// is process-wide, so a panic from one test must not reach another test's
/// capturing hook.
#[cfg(test)]
pub(crate) static TEST_PANIC_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn main() {
    let args: Vec<OsString> = std::env::args_os().collect();
    // `--version` prints the version and exits (used by the frontend to verify
    // a deployed remote binary). Must short-circuit before the stdio server.
    if args.iter().skip(1).any(|a| a == "--version" || a == "-V") {
        println!("jupynvim-core {}", env!("CARGO_PKG_VERSION"));
        return;
    }
    // The kernel guard process (guard.rs): no runtime, no logging setup.
    if args.get(1).is_some_and(|a| a == "--guard") {
        if let Err(e) = kernel::guard::run(&args[2..]) {
            eprintln!("Error: {e:?}");
            std::process::exit(1);
        }
        return;
    }

    let rt = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("Error: {e:?}");
            std::process::exit(1);
        }
    };
    let code = match rt.block_on(serve()) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("Error: {e:?}");
            1
        }
    };
    // A notebook save, file write or file removal still running is finished
    // first, so no file is left cut short; none starts from now on.
    finish_writes(WRITE_WAIT);
    // The stdin reader is a plain thread, so nothing here waits for it.
    teardown(rt);
    // Exit with the code. Returning from main would exit with 0, and a thread
    // still blocked (the stdin reader, a stuck walk) is ended by the exit too.
    std::process::exit(code);
}

/// How long the exit waits for notebook saves and file changes still running.
const WRITE_WAIT: Duration = Duration::from_secs(10);

/// Waits, up to `limit`, for the notebook saves and file changes still
/// running (writes.rs), and logs what it waited for.
fn finish_writes(limit: Duration) {
    let t = std::time::Instant::now();
    let left = writes::close(limit);
    if left > 0 {
        tracing::warn!("exit: {left} file write(s) still running after {} s; exiting anyway", limit.as_secs());
    } else if t.elapsed() >= Duration::from_millis(1) {
        tracing::info!("exit: waited {} ms for a file write to finish", t.elapsed().as_millis());
    }
}

/// Shuts the runtime down. Every task still running is dropped at once, so a
/// child process that a task owns with kill_on_drop (a kernel still starting,
/// a relayed language server) is killed. Blocking work gets at most
/// TEARDOWN_GRACE to finish.
fn teardown(rt: tokio::runtime::Runtime) {
    rt.shutdown_timeout(TEARDOWN_GRACE);
}

/// Runs the stdio server until it ends and returns the exit code it should have.
async fn serve() -> Result<i32> {
    init_logging(&log_dir(std::env::var_os("JUPYNVIM_LOG_DIR")))?;
    tracing::info!("jupynvim-core starting (v{})", env!("CARGO_PKG_VERSION"));

    let server = rpc::Server::new();
    let reason = server.run_stdio().await?;
    let code = reason.exit_code();
    tracing::info!("jupynvim-core exiting ({reason:?}, code {code})");
    Ok(code)
}

/// Appends every panic to `log_file`, one line each, then runs the previous
/// hook, which still prints to stderr. A crash leaves its reason in core.log
/// even when nobody is reading the frontend's stderr.
fn install_panic_hook(log_file: PathBuf) {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let mut line = panic_line(info);
        line.push('\n');
        // The line keeps core.log's cap and mode, and a log path that is not
        // a regular file is left alone (opening a named pipe with no reader
        // would block the panicking thread for good).
        logfile::append_line(&log_file, &line);
        previous(info);
    }));
}

/// The message a panic carried: its &str or String, else "Box<dyn Any>". Also
/// used for the error reply to a request whose handler panicked.
pub(crate) fn panic_message(payload: &(dyn std::any::Any + Send)) -> &str {
    if let Some(s) = payload.downcast_ref::<&str>() {
        s
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.as_str()
    } else {
        "Box<dyn Any>"
    }
}

/// `<rfc3339> PANIC thread '<name>' at <file>:<line>:<col>: <payload>`. The
/// payload is the &str or String the panic carried, or `Box<dyn Any>`.
fn panic_line(info: &std::panic::PanicHookInfo<'_>) -> String {
    let message = panic_message(info.payload());
    let thread = std::thread::current();
    let name = thread.name().unwrap_or("<unnamed>");
    let at = match info.location() {
        Some(l) => format!("{}:{}:{}", l.file(), l.line(), l.column()),
        None => "<unknown>".to_string(),
    };
    // UTC with microseconds, the same layout tracing writes to core.log.
    let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Micros, true);
    format!("{now} PANIC thread '{name}' at {at}: {message}")
}

/// Directory for core.log: $JUPYNVIM_LOG_DIR when set and not empty, else
/// the platform cache dir plus "jupynvim", else the temp dir plus "jupynvim".
pub(crate) fn log_dir(env_dir: Option<std::ffi::OsString>) -> PathBuf {
    match env_dir {
        Some(d) if !d.is_empty() => PathBuf::from(d),
        _ => dirs::cache_dir().unwrap_or_else(std::env::temp_dir).join("jupynvim"),
    }
}

/// Logs to `log_dir`/core.log and sends panics there too. serve calls this
/// first thing, so the log path and the panic hook are set up together.
fn init_logging(log_dir: &Path) -> Result<()> {
    std::fs::create_dir_all(log_dir)?;

    // Absolute, so the path the frontend shows and the path a panic is written
    // to do not depend on the working directory.
    let log_path = std::path::absolute(log_dir.join("core.log"))
        .unwrap_or_else(|_| log_dir.join("core.log"));
    install_panic_hook(log_path.clone());
    let _ = LOG_FILE.set(log_path.clone());

    // core.log stays within its cap (logfile). A log that cannot be opened
    // is no reason to stop: the backend then runs without one.
    let file = logfile::CappedFile::open(&log_path, logfile::CORE_LOG_CAP);
    let env = EnvFilter::try_from_env("JUPYNVIM_LOG").unwrap_or_else(|_| EnvFilter::new("info"));

    tracing_subscriber::fmt()
        .with_env_filter(env)
        .with_writer(std::sync::Mutex::new(file))
        .with_ansi(false)
        .with_target(true)
        .with_thread_ids(false)
        .init();

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{OsStr, OsString};

    #[test]
    fn exit_code_follows_the_shell_convention() {
        use rpc::ExitReason;
        assert_eq!(ExitReason::Clean.exit_code(), 0);
        assert_eq!(ExitReason::Signal(15).exit_code(), 143);
        assert_eq!(ExitReason::Signal(1).exit_code(), 129);
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("jnv-{tag}-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Installs `mine` for the panic that carries `marker`, and passes every
    /// other panic to the hook that was set before. Returns that hook for
    /// put_back. The hook is process-wide, so another test that panics while
    /// this one runs must neither reach `mine` nor be lost.
    fn forward_others(
        marker: &'static str,
        mine: impl Fn(&std::panic::PanicHookInfo<'_>) + Send + Sync + 'static,
    ) -> std::sync::Arc<Box<dyn Fn(&std::panic::PanicHookInfo<'_>) + Send + Sync>> {
        let before = std::sync::Arc::new(std::panic::take_hook());
        let forward = before.clone();
        std::panic::set_hook(Box::new(move |info| {
            if panic_message(info.payload()) == marker {
                mine(info);
            } else {
                forward(info);
            }
        }));
        before
    }

    /// Makes the hook that forward_others returned the process hook again.
    fn put_back(before: std::sync::Arc<Box<dyn Fn(&std::panic::PanicHookInfo<'_>) + Send + Sync>>) {
        let _ = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| before(info)));
    }

    #[test]
    fn panic_line_has_the_documented_layout() {
        let _lock = TEST_PANIC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let captured = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
        let sink = captured.clone();
        let before = forward_others("boom-layout-test", move |info| {
            *sink.lock().unwrap() = panic_line(info);
        });
        let caught = std::panic::catch_unwind(|| panic!("boom-layout-test"));
        put_back(before);
        assert!(caught.is_err(), "the panic did not unwind");

        let line = captured.lock().unwrap().clone();
        let (stamp, rest) = line.split_once(' ').expect("a timestamp first");
        assert!(chrono::DateTime::parse_from_rfc3339(stamp).is_ok(), "not rfc3339: {stamp}");
        assert!(rest.starts_with("PANIC thread '"), "{line}");
        assert!(line.contains("main.rs:"), "{line}");
        assert!(line.ends_with("boom-layout-test"), "{line}");
    }

    #[test]
    fn panic_hook_appends_the_panic_to_the_log() {
        let _lock = TEST_PANIC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = temp_dir("panic-hook");
        // Stands in for the hook that was set before logging started (the
        // default one in a real run): this test's panic must still reach it.
        let previous_ran = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = previous_ran.clone();
        let before = forward_others("boom-restart-test", move |_| {
            flag.store(true, std::sync::atomic::Ordering::SeqCst);
        });

        // init_logging is what main calls: it installs the panic hook over
        // the previous one and points LOG_FILE at the same core.log.
        init_logging(&dir).unwrap();
        // Another test failing meanwhile: its panic is logged as well, and it
        // is not the panic this test checks.
        let _ = std::thread::spawn(|| panic!("another-test-panics")).join();
        let caught = std::panic::catch_unwind(|| panic!("boom-restart-test"));
        put_back(before);
        assert!(caught.is_err(), "the panic did not unwind");
        assert!(
            previous_ran.load(std::sync::atomic::Ordering::SeqCst),
            "the previous panic hook did not run"
        );

        let log = dir.join("core.log");
        assert_eq!(log_file().map(|p| p.as_path()), Some(log.as_path()));
        let text = std::fs::read_to_string(&log).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&dir);
        let ours: Vec<&str> = text.lines().filter(|l| l.contains("boom-restart-test")).collect();
        assert_eq!(ours.len(), 1, "one line per panic of this test, got: {text:?}");
        assert!(ours[0].contains("PANIC thread '"), "{}", ours[0]);
        assert!(ours[0].contains("main.rs:"), "{}", ours[0]);
        let others = text.lines().filter(|l| l.contains("PANIC") && l.contains("another-test-panics")).count();
        assert_eq!(others, 1, "the other test's panic is not logged once: {text:?}");
    }

    /// A core.log that is not a regular file (a named pipe with no reader) is
    /// left alone: opening it to write would block the panicking thread for
    /// good, and the README promises nothing is logged there.
    #[test]
    fn panic_hook_leaves_a_log_that_is_not_a_file_alone() {
        use std::os::unix::fs::OpenOptionsExt;
        let _lock = TEST_PANIC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = temp_dir("panic-fifo");
        let log = dir.join("core.log");
        let c = std::ffi::CString::new(log.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY: c is a valid C string; mkfifo only makes a directory entry.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0, "mkfifo {}", log.display());

        let before = forward_others("boom-fifo-test", |_| {});
        install_panic_hook(log.clone());
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let caught = std::panic::catch_unwind(|| panic!("boom-fifo-test"));
            let _ = tx.send(caught.is_err());
        });
        let joined = rx.recv_timeout(Duration::from_secs(2));

        // A reader on the pipe now. It also frees a hook that is stuck
        // opening the pipe for writing (the process-wide hook is held while
        // it runs, and put_back below would wait for it for good).
        let rd = std::fs::OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(&log).unwrap();
        let finished = joined.is_ok() || rx.recv_timeout(Duration::from_secs(5)).is_ok();
        if finished {
            put_back(before);
        }
        let mut buf = [0u8; 256];
        let got = std::io::Read::read(&mut &rd, &mut buf);
        let is_fifo = std::os::unix::fs::FileTypeExt::is_fifo(&std::fs::metadata(&log).unwrap().file_type());
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(joined, Ok(true), "the panicking thread did not finish within 2 s: the hook is stuck on the pipe");
        assert!(
            matches!(got, Ok(0)) || got.as_ref().is_err_and(|e| e.kind() == std::io::ErrorKind::WouldBlock),
            "the pipe got a panic line: {got:?}"
        );
        assert!(is_fifo, "core.log is no longer the pipe");
    }

    #[test]
    fn log_dir_uses_the_env_dir() {
        assert_eq!(log_dir(Some(OsString::from("/x/y"))), PathBuf::from("/x/y"));
    }

    #[test]
    fn log_dir_ignores_an_empty_env_dir() {
        assert_eq!(log_dir(Some(OsString::new())), log_dir(None));
    }

    #[test]
    fn log_dir_default_ends_in_jupynvim() {
        let d = log_dir(None);
        assert_eq!(d.file_name(), Some(OsStr::new("jupynvim")));
        assert!(d.is_absolute(), "default log dir is relative: {}", d.display());
    }

    #[test]
    fn teardown_is_bounded_and_drops_every_task() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;

        /// Sets its flag when it is dropped, which is what dropping its task does.
        struct Flag(Arc<AtomicBool>);
        impl Drop for Flag {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }

        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .unwrap();
        let dropped = Arc::new(AtomicBool::new(false));
        let flag = Flag(dropped.clone());
        rt.spawn(async move {
            let _flag = flag;
            std::future::pending::<()>().await
        });
        // Blocking work that outlasts the grace period: it reports that it
        // started, then sleeps far longer than teardown may wait.
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        rt.spawn_blocking(move || {
            let _ = started_tx.send(());
            std::thread::sleep(Duration::from_secs(5));
        });
        started_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("the blocking task did not start");

        let t0 = std::time::Instant::now();
        teardown(rt);
        let ms = t0.elapsed().as_millis();
        println!("teardown took {ms} ms");
        assert!(ms < 1000, "teardown took {ms} ms: the wait for blocking work is not bounded");
        assert!(dropped.load(Ordering::SeqCst), "teardown did not drop the pending task");
    }
}
