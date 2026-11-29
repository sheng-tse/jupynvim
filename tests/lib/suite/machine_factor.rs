//! The machine factor of the timed checks, for the Rust budgets (not a test of its own: a test includes it with
//! `#[path = ".../tests/lib/suite/machine_factor.rs"] mod machine_factor;`).
//!
//! One number for a whole suite run: how much slower this machine runs than the 16 core M3 Max the budgets were
//! set on, clamp(max(cpu, timer), 1, 8) (`tests/lib/suite/machine_factor.lua` measures it and says what it is made
//! of). The suite measures it once and exports `JNV_MACHINE_FACTOR`, which this reads; with no such variable it
//! reads the run's kept reading (`$JNV_RUN_ROOT/machine_factor`), else measures one now in a Neovim of its own
//! (`nvim` on PATH, or `JNV_NVIM`), else it is 1 (every budget as written). On that Mac at rest it is 1.00.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

/// The factor's ceiling.
pub const CAP: f64 = 8.0;

/// The file that measures it, from the crate that includes this one (`core/<crate>`).
const MEASURE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/lib/suite/machine_factor.lua");

/// The first number of a kept reading ("<factor> <cpu> <timer> ..."), clamped to 1..CAP.
pub fn parse(line: &str) -> Option<f64> {
    let f: f64 = line.split_whitespace().next()?.parse().ok()?;
    f.is_finite().then(|| f.clamp(1.0, CAP))
}

fn read() -> (f64, String) {
    if let Some(v) = std::env::var_os("JNV_MACHINE_FACTOR") {
        if let Some(f) = parse(&v.to_string_lossy()) {
            return (f, "JNV_MACHINE_FACTOR".into());
        }
    }
    let kept = std::env::var_os("JNV_RUN_ROOT").map(|r| std::path::Path::new(&r).join("machine_factor"));
    if let Some(f) = kept.as_ref().and_then(|p| std::fs::read_to_string(p).ok()).and_then(|t| parse(&t)) {
        return (f, "the run's reading".into());
    }
    let nvim = std::env::var_os("JNV_NVIM").unwrap_or_else(|| "nvim".into());
    let out = std::process::Command::new(nvim)
        .args(["--clean", "--headless", "-l", MEASURE, "--measure"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output();
    if let Ok(o) = out {
        let text = String::from_utf8_lossy(&o.stdout).into_owned();
        if let (true, Some(f)) = (o.status.success(), parse(&text)) {
            if let Some(p) = kept {
                let _ = std::fs::write(p, &text);
            }
            return (f, "measured now".into());
        }
    }
    (1.0, "no reading (no Neovim answered), so every budget as written".into())
}

/// The factor, read once a process, and where it came from.
pub fn machine_factor_why() -> &'static (f64, String) {
    static F: OnceLock<(f64, String)> = OnceLock::new();
    F.get_or_init(read)
}

/// A factor a test pins (its bits; 0 for none): see [`pin`].
static PINNED: AtomicU64 = AtomicU64::new(0);

/// The factor, read once a process (or the one a test pinned).
pub fn machine_factor() -> f64 {
    match PINNED.load(Ordering::SeqCst) {
        0 => machine_factor_why().0,
        bits => f64::from_bits(bits),
    }
}

/// The factor is `f` until the guard drops (a test of a rule's own figures
/// reads the same on every machine); the one before comes back then.
pub fn pin(f: f64) -> Pin {
    Pin(PINNED.swap(f.to_bits(), Ordering::SeqCst))
}

/// See [`pin`].
pub struct Pin(u64);

impl Drop for Pin {
    fn drop(&mut self) {
        PINNED.store(self.0, Ordering::SeqCst);
    }
}
