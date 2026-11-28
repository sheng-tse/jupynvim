//! The clock of the timed kernel tests (test code only).
//!
//! A timing limit is only as good as the measurement it is compared with, and a shared machine
//! slows a measurement without any change to the code: the thread waits for a CPU. This module
//! decides a limit on the measurements the host did not disturb, as the clock of
//! `tests/lib/vkitty/perfclock.py` does for the Python tests.
//!
//!   - `HostClock` runs a thread of its own that asks for a 1 ms sleep over and over and keeps
//!     every sleep that came back late. How late the host ran that thread over a stretch of time
//!     is how late it ran the code under test there.
//!   - A measurement is clean when no sleep of its stretch came back more than `CLEAN_LAG` late.
//!   - A limit passes on any measurement within it (a busy host only makes a measurement slower),
//!     fails when the clean measurements are beyond it, and is undecided when the host left no
//!     clean measurement: the test then passes with a note that says so. `JNV_FASTOPEN_DECIDE=1`
//!     makes an undecided limit a failure, for a run on a quiet machine that must decide.
//!     The limits themselves are not changed, and a quiet host decides every one.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// The sleep the clock's thread asks for each time.
const TICK: Duration = Duration::from_millis(1);
/// A sleep that came back this much later than asked is kept.
const LATE: Duration = Duration::from_micros(500);
/// A stretch is clean when no sleep that overlaps it came back later than this. The code under
/// test has its own worst case inside its limit (a 5 ms probe step and a few ms of connecting
/// inside 10 ms), so what the host may add on top of it is a couple of ms.
pub const CLEAN_LAG: Duration = Duration::from_millis(2);
/// The least share of the stretches of a run that must be clean for the clean ones to decide.
pub const MIN_CLEAN_SHARE: f64 = 0.2;
/// The name of the variable that makes an undecided limit a failure.
pub const DECIDE_VAR: &str = "JNV_FASTOPEN_DECIDE";

/// How late the host ran a thread of this process, sleep by sleep.
pub struct HostClock {
    /// (asked at, back at) of every sleep that came back late.
    late: Arc<parking_lot::Mutex<Vec<(Instant, Instant)>>>,
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl HostClock {
    /// Starts the clock's thread; dropping the clock stops and joins it.
    pub fn start() -> Self {
        let late = Arc::new(parking_lot::Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let thread = {
            let (late, stop) = (late.clone(), stop.clone());
            std::thread::Builder::new()
                .name("host-clock".into())
                .spawn(move || {
                    while !stop.load(Ordering::Relaxed) {
                        let asked = Instant::now();
                        std::thread::sleep(TICK);
                        let back = Instant::now();
                        if back.duration_since(asked) > TICK + LATE {
                            late.lock().push((asked, back));
                        }
                    }
                })
                .expect("the host clock's thread")
        };
        HostClock { late, stop, thread: Some(thread) }
    }

    /// A clock that saw exactly these late sleeps (the tests of the rules below).
    #[cfg(test)]
    pub fn from_late(late: Vec<(Instant, Instant)>) -> Self {
        HostClock {
            late: Arc::new(parking_lot::Mutex::new(late)),
            stop: Arc::new(AtomicBool::new(true)),
            thread: None,
        }
    }

    /// The most a sleep that overlaps `from..to` came back late (zero when none did).
    pub fn lag_between(&self, from: Instant, to: Instant) -> Duration {
        self.late
            .lock()
            .iter()
            .filter(|(asked, back)| *back >= from && *asked <= to)
            .map(|(asked, back)| back.duration_since(*asked).saturating_sub(TICK))
            .max()
            .unwrap_or(Duration::ZERO)
    }

    /// True when the host left `from..to` alone (see `CLEAN_LAG`).
    pub fn clean_between(&self, from: Instant, to: Instant) -> bool {
        self.lag_between(from, to) <= CLEAN_LAG
    }
}

impl Drop for HostClock {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Pass,
    Fail,
    Undecided,
}

/// Whole measurements `(value, clean)` against an upper bound: any one within the limit passes;
/// else a clean one beyond it fails; else the host left nothing to decide with.
pub fn tries_verdict(tries: &[(Duration, bool)], limit: Duration) -> Verdict {
    if tries.iter().any(|(value, _)| *value <= limit) {
        Verdict::Pass
    } else if tries.iter().any(|(_, clean)| *clean) {
        Verdict::Fail
    } else {
        Verdict::Undecided
    }
}

/// Stretches `(count, clean)` of a run that must each hold at least `floor` events, against the
/// whole run's `total` and its floor `total_floor`: a run with enough events passes whatever the
/// host did; else, when at least `MIN_CLEAN_SHARE` of the stretches are clean, the median count of
/// the clean ones decides (a median, so that one stretch the host cut short in a way its clock
/// did not see cannot fail a run); else the host left nothing to decide with.
pub fn counts_verdict(stretches: &[(usize, bool)], total: usize, total_floor: usize, floor: usize) -> Verdict {
    if total >= total_floor {
        return Verdict::Pass;
    }
    let mut clean: Vec<usize> = stretches.iter().filter(|(_, c)| *c).map(|(n, _)| *n).collect();
    if stretches.is_empty() || (clean.len() as f64) < MIN_CLEAN_SHARE * stretches.len() as f64 || clean.is_empty() {
        return Verdict::Undecided;
    }
    clean.sort_unstable();
    if clean[clean.len() / 2] >= floor {
        Verdict::Pass
    } else {
        Verdict::Fail
    }
}

/// True when the value of `DECIDE_VAR` (`None`: unset) wants an undecided limit to fail.
pub fn decide_wanted(value: Option<&str>) -> bool {
    value == Some("1")
}

/// Ends a timed test: a failed verdict panics with `detail`, an undecided one prints a note (and
/// panics when `DECIDE_VAR` is 1), a passed one prints `detail`.
pub fn conclude(what: &str, verdict: Verdict, detail: &str) {
    match verdict {
        Verdict::Pass => println!("{what}: {detail}"),
        Verdict::Fail => panic!("{what}: {detail} (every clean measurement was beyond the limit)"),
        Verdict::Undecided => {
            let decide = decide_wanted(std::env::var(DECIDE_VAR).ok().as_deref());
            if decide {
                panic!("{what}: {detail} (undecided: the host left no clean measurement, and {DECIDE_VAR}=1 wants a decided result)");
            }
            println!("{what}: UNDECIDED, the host left no clean measurement: {detail}");
        }
    }
}

/// Up to three tries of one measurement (`one_try` gives the value to compare with `limit` and
/// the stretch it was made in); the first within the limit ends them. Decided by `tries_verdict`.
pub async fn timed(
    what: &str,
    limit: Duration,
    mut one_try: impl AsyncFnMut() -> (Duration, Instant, Instant),
) {
    let clock = HostClock::start();
    let mut tries: Vec<(Duration, bool)> = Vec::new();
    for _ in 0..3 {
        let (value, from, to) = one_try().await;
        tries.push((value, clock.clean_between(from, to)));
        if value <= limit {
            break;
        }
    }
    let lags: Vec<String> = tries.iter().map(|(v, c)| format!("{v:?}{}", if *c { "" } else { " (busy host)" })).collect();
    conclude(what, tries_verdict(&tries, limit), &format!("{} (limit {limit:?}; tries: {})", lags.last().unwrap(), lags.join(", ")));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }

    #[test]
    fn a_measurement_within_the_limit_passes_whatever_the_host_did() {
        assert_eq!(tries_verdict(&[(ms(12), false), (ms(9), false)], ms(10)), Verdict::Pass);
        assert_eq!(tries_verdict(&[(ms(5), true)], ms(10)), Verdict::Pass);
    }

    #[test]
    fn a_clean_measurement_beyond_the_limit_fails() {
        assert_eq!(tries_verdict(&[(ms(12), true)], ms(10)), Verdict::Fail);
        // one busy, one clean: the clean one decides
        assert_eq!(tries_verdict(&[(ms(43), false), (ms(11), true), (ms(40), false)], ms(10)), Verdict::Fail);
    }

    #[test]
    fn only_busy_measurements_beyond_the_limit_decide_nothing() {
        assert_eq!(tries_verdict(&[(ms(12), false), (ms(10) + Duration::from_nanos(1), false)], ms(10)), Verdict::Undecided);
    }

    #[test]
    fn a_run_with_enough_events_passes_and_the_clean_stretches_decide_a_short_one() {
        // 40 stretches of 12 events each: the total is short, the clean ones hold 12
        let all_good: Vec<(usize, bool)> = (0..40).map(|_| (12, true)).collect();
        assert_eq!(counts_verdict(&all_good, 480, 1000, 10), Verdict::Pass, "median 12 of the clean stretches");
        // stretches of 2 events (a probe that backed off): clean, so the run fails
        let backed_off: Vec<(usize, bool)> = (0..40).map(|_| (2, true)).collect();
        assert_eq!(counts_verdict(&backed_off, 80, 1000, 10), Verdict::Fail);
        // the same count on a busy host decides nothing
        let busy: Vec<(usize, bool)> = (0..40).map(|_| (2, false)).collect();
        assert_eq!(counts_verdict(&busy, 80, 1000, 10), Verdict::Undecided);
        // enough events in all: pass, clean or not
        assert_eq!(counts_verdict(&busy, 1900, 1000, 10), Verdict::Pass);
        // too few clean stretches (under a fifth) decide nothing, however short they are
        let mut mostly_busy: Vec<(usize, bool)> = (0..40).map(|_| (2, false)).collect();
        for s in mostly_busy.iter_mut().take(7) {
            s.1 = true;
        }
        assert_eq!(counts_verdict(&mostly_busy, 80, 1000, 10), Verdict::Undecided);
        // a median, not a minimum: one clean stretch the host cut short does not fail the run
        let mut one_short: Vec<(usize, bool)> = (0..40).map(|_| (15, true)).collect();
        one_short[3].0 = 4;
        assert_eq!(counts_verdict(&one_short, 900, 1000, 10), Verdict::Pass);
        assert_eq!(counts_verdict(&[], 0, 1000, 10), Verdict::Undecided);
    }

    #[test]
    fn the_flag_wants_a_decided_result_only_when_it_is_1() {
        assert!(decide_wanted(Some("1")));
        for v in [None, Some(""), Some("0"), Some("yes")] {
            assert!(!decide_wanted(v), "{v:?}");
        }
    }

    #[test]
    #[should_panic(expected = "every clean measurement was beyond the limit")]
    fn a_failed_verdict_panics() {
        conclude("t", Verdict::Fail, "11 ms");
    }

    #[test]
    fn a_passed_or_undecided_verdict_does_not_panic_unless_a_decided_result_is_wanted() {
        // DECIDE_VAR is not changed here (tests run in parallel in one process); the panic of an
        // undecided verdict under the flag is the branch `decide_wanted` selects
        conclude("t", Verdict::Pass, "5 ms");
        if !decide_wanted(std::env::var(DECIDE_VAR).ok().as_deref()) {
            conclude("t", Verdict::Undecided, "42 ms");
        }
    }

    #[test]
    fn the_clock_reports_the_lateness_of_the_sleeps_that_overlap_a_stretch() {
        let t0 = Instant::now();
        let at = |n: u64| t0 + ms(n);
        // a sleep asked for at 100 ms that came back at 108 ms: 7 ms late (the sleep asked for 1 ms)
        let clock = HostClock::from_late(vec![(at(100), at(108)), (at(300), at(302))]);
        assert_eq!(clock.lag_between(at(0), at(50)), Duration::ZERO, "before it");
        assert_eq!(clock.lag_between(at(104), at(106)), ms(7), "inside it");
        assert_eq!(clock.lag_between(at(107), at(120)), ms(7), "it ended inside the stretch");
        assert_eq!(clock.lag_between(at(90), at(101)), ms(7), "it began inside the stretch");
        assert_eq!(clock.lag_between(at(109), at(299)), Duration::ZERO, "between the two");
        assert_eq!(clock.lag_between(at(0), at(400)), ms(7), "the worst of all");
        assert!(!clock.clean_between(at(90), at(110)));
        assert!(clock.clean_between(at(250), at(350)), "1 ms late is under CLEAN_LAG");
    }

    #[test]
    fn the_clock_thread_runs_and_stops_with_its_owner() {
        let from = Instant::now();
        let clock = HostClock::start();
        std::thread::sleep(ms(30));
        let to = Instant::now();
        // whatever the host did, the answer is a duration and asking does not block
        let _ = clock.lag_between(from, to);
        let t = Instant::now();
        drop(clock);
        assert!(t.elapsed() < Duration::from_secs(2), "dropping the clock joined its thread late");
    }
}
