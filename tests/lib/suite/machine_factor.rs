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

/// The runner rule of a measurement (a performance figure against its
/// budget, never a functional check): on a GitHub runner
/// (`GITHUB_ACTIONS=true`) a figure over its limit (the limit already held
/// at the machine factor) but within this many times it prints a REPORT
/// line that names the check, the figure and the limit, and passes; beyond
/// that it fails. Anywhere else a figure over its limit fails, as always
/// (`tests/lib/suite/machine_factor.lua` says the same;
/// `tests/ci/check_log.py` lists the REPORT lines of a run and counts none
/// as a failure).
pub const RUNNER_SLACK: f64 = 3.0;

/// On a GitHub runner?
pub fn on_runner() -> bool {
    std::env::var_os("GITHUB_ACTIONS").is_some_and(|v| v == "true")
}

/// A figure as a REPORT line gives it: four significant digits, a whole
/// number from 1000 on (C's `%.4g` below that, as the other languages
/// print it).
pub fn num(x: f64) -> String {
    if !x.is_finite() || x.abs() >= 1000.0 {
        return format!("{x:.0}");
    }
    if x == 0.0 {
        return "0".into();
    }
    let digits = (3 - x.abs().log10().floor() as i32).clamp(0, 12) as usize;
    let s = format!("{x:.digits$}");
    if s.contains('.') {
        s.trim_end_matches('0').trim_end_matches('.').to_string()
    } else {
        s
    }
}

/// The REPORT line of a figure over its limit, or None when the miss fails:
/// off a runner (`runner` false), or beyond [`RUNNER_SLACK`] times the
/// limit. `base` is what the figure and the limit count from (0; 1 for a
/// ratio, whose margin over 1 is what the slack multiplies); `unit`
/// follows each number (" ms").
pub fn report_line(runner: bool, check: &str, figure: f64, limit: f64, unit: &str, base: f64) -> Option<String> {
    if !runner || limit - base <= 0.0 || figure - base > RUNNER_SLACK * (limit - base) || figure.is_nan() {
        return None;
    }
    let f = machine_factor();
    let note = if f > 1.0 { format!(" (x{f:.2} for this machine)") } else { String::new() };
    Some(format!(
        "REPORT {check}: {}{unit} over its limit {}{unit}{note}, within {} times it on a GitHub runner: reported, not failed",
        num(figure),
        num(limit),
        RUNNER_SLACK as u32
    ))
}

/// The verdict of a measurement over its limit, called when the check's own
/// comparison missed (`let ok = value <= limit || report(...)`): true when
/// the miss is reported (its REPORT line printed: the check passes), false
/// when it fails.
pub fn report(check: &str, figure: f64, limit: f64, unit: &str, base: f64) -> bool {
    match report_line(on_runner(), check, figure, limit, unit, base) {
        Some(line) => {
            println!("{line}");
            true
        }
        None => false,
    }
}

#[cfg(test)]
mod runner_rule {
    // (unused where a test binary has no harness: timing.rs's, which drops the tests)
    #[allow(unused_imports)]
    use super::*;

    // (no factor is pinned here: tests run on threads at once, and the
    // line's note of the factor is the run's)
    const TAIL: &str = ", within 3 times it on a GitHub runner: reported, not failed";

    #[test]
    fn a_runner_reports_twice_its_limit_and_fails_three_and_a_half_times_it() {
        let line = report_line(true, "B0 a figure", 20.0, 10.0, " ms", 0.0).expect("twice the limit is reported");
        assert!(line.starts_with("REPORT B0 a figure: 20 ms over its limit 10 ms") && line.ends_with(TAIL), "{line}");
        assert_eq!(report_line(true, "B0 a figure", 35.0, 10.0, " ms", 0.0), None);
        assert!(report_line(true, "B0 at its edge", 30.0, 10.0, " ms", 0.0).is_some());
        assert_eq!(report_line(true, "B0 no figure", f64::NAN, 10.0, " ms", 0.0), None);
    }

    #[test]
    fn round_3s_wpe_b35_is_reported_on_a_runner_and_fails_off_one() {
        // core/web/tests/timing.rs on the web-engine workflow's Debian job: p50 114.76 ms, limit 100 ms
        let what = "wpe B35 capture of a clip after a change, p50 of 40";
        let line = report_line(true, what, 114.76, 100.0, " ms", 0.0).expect("reported on a runner");
        assert!(line.starts_with(&format!("REPORT {what}: 114.8 ms over its limit 100 ms")) && line.ends_with(TAIL), "{line}");
        assert_eq!(report_line(false, what, 114.76, 100.0, " ms", 0.0), None);
    }

    #[test]
    fn off_a_runner_a_tenth_over_fails() {
        assert_eq!(report_line(false, "B0 a figure", 11.0, 10.0, " ms", 0.0), None);
        assert_eq!(report_line(false, "B0 a figure", 20.0, 10.0, " ms", 0.0), None);
    }

    #[test]
    fn a_ratio_counts_its_margin_over_one() {
        // 1.118 allows 0.118 over 1: three times it is 1.354
        let line = report_line(true, "open_time 160", 1.205, 1.118, "", 1.0).expect("1.205 reported");
        assert!(line.starts_with("REPORT open_time 160: 1.205 over its limit 1.118") && line.ends_with(TAIL), "{line}");
        assert_eq!(report_line(true, "open_time 160", 1.4, 1.118, "", 1.0), None);
    }

    #[test]
    fn numbers_print_as_the_other_languages_print_them() {
        for (x, want) in [(12.7, "12.7"), (8.2, "8.2"), (0.0318, "0.0318"), (114.76, "114.8"), (10125.4, "10125"), (2.0, "2"), (0.0, "0")] {
            assert_eq!(num(x), want, "{x}");
        }
    }
}
