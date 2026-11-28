//! The helper's log: one line per event on stderr, which the library points
//! at the log file (`web.log`). Nothing in the helper writes to stdout.
//!
//! A line is `[jupynvim-web <pid> <unix secs.millis> <LEVEL>] <text>`. The
//! level is `info` until the hello says otherwise; `JUPYNVIM_WEB_LOG=debug`
//! in the environment turns on debug from the start.

use std::fmt;
use std::io::Write;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Level {
    Error = 0,
    Warn = 1,
    Info = 2,
    Debug = 3,
}

impl Level {
    fn name(self) -> &'static str {
        match self {
            Level::Error => "ERROR",
            Level::Warn => "WARN",
            Level::Info => "INFO",
            Level::Debug => "DEBUG",
        }
    }

    pub fn parse(s: &str) -> Option<Level> {
        match s {
            "error" => Some(Level::Error),
            "warn" => Some(Level::Warn),
            "info" => Some(Level::Info),
            "debug" => Some(Level::Debug),
            _ => None,
        }
    }
}

static LEVEL: AtomicU8 = AtomicU8::new(Level::Info as u8);

pub fn set_level(l: Level) {
    LEVEL.store(l as u8, Ordering::Relaxed);
}

pub fn enabled(l: Level) -> bool {
    l as u8 <= LEVEL.load(Ordering::Relaxed)
}

/// Write one line (one `write` call, so lines from threads never mix).
pub fn write(l: Level, args: fmt::Arguments<'_>) {
    if !enabled(l) {
        return;
    }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let line = format!("[jupynvim-web {} {}.{:03} {}] {}\n", std::process::id(), now.as_secs(), now.subsec_millis(), l.name(), args);
    // A closed or full stderr loses the line; the helper goes on.
    let _ = std::io::stderr().lock().write_all(line.as_bytes());
}

/// `log!(Level::Info, "format {}", args)`.
macro_rules! log {
    ($lvl:expr, $($arg:tt)*) => {
        $crate::log::write($lvl, format_args!($($arg)*))
    };
}
