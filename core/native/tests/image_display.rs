//! DISPLAY_SCALE (job kind 1288) through the job entry: the scale of the
//! display a process's window is on, times 100. The pure choice of a display
//! is unit-tested in `image::display`; this file asks the real system.

use std::sync::atomic::AtomicBool;

use jupynvim::runtime::jobs::{run, JobCx};

const DISPLAY_SCALE: u32 = 1288;

fn ask(pid: u32) -> u16 {
    let cancel = AtomicBool::new(false);
    let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
    let o = run(DISPLAY_SCALE, &pid.to_le_bytes(), &cx).expect("DISPLAY_SCALE").unwrap();
    assert_eq!(o.len(), 2);
    u16::from_le_bytes([o[0], o[1]])
}

#[test]
fn the_answer_is_a_scale_between_one_and_eight_for_any_pid() {
    for pid in [std::process::id(), 1, 0, u32::MAX, 999_999_999] {
        let s = ask(pid);
        assert!((100..=800).contains(&s), "pid {pid}: {s}");
    }
}

#[test]
fn a_request_of_the_wrong_size_is_an_error() {
    let cancel = AtomicBool::new(false);
    let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
    assert!(run(DISPLAY_SCALE, &[], &cx).is_err());
    assert!(run(DISPLAY_SCALE, &[0; 8], &cx).is_err());
}

#[cfg(not(target_os = "macos"))]
#[test]
fn off_macos_every_display_is_one_times() {
    assert_eq!(ask(std::process::id()), 100);
}

/// With one display the scale of this process (the main display unless an
/// ancestor owns a window on another) is the backing scale factor the window
/// server reports for it, which `osascript` reads through AppKit.
#[cfg(target_os = "macos")]
#[test]
fn on_macos_one_display_gives_its_backing_scale_factor() {
    use std::process::Command;
    let script = "ObjC.import('AppKit'); $.NSScreen.screens.count + ' ' + $.NSScreen.mainScreen.backingScaleFactor";
    let out = Command::new("osascript").args(["-l", "JavaScript", "-e", script]).output().expect("osascript runs");
    assert!(out.status.success(), "osascript: {}", String::from_utf8_lossy(&out.stderr));
    let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let mut parts = text.split_whitespace();
    let count: usize = parts.next().and_then(|s| s.parse().ok()).expect("a display count");
    let factor: f64 = parts.next().and_then(|s| s.parse().ok()).expect("a backing scale factor");
    if count != 1 {
        eprintln!("skipped: {count} displays (the test compares with the main display, which holds the window only with one)");
        return;
    }
    assert_eq!(ask(std::process::id()), (factor * 100.0).round() as u16, "osascript says {text}");
}

/// A process that owns no window (launchd, pid 1, and none of its ancestors
/// do) gets the main display's scale, however many displays there are: the
/// first of `NSScreen.screens`, the one with the menu bar.
#[cfg(target_os = "macos")]
#[test]
fn on_macos_a_pid_without_windows_gives_the_main_display_scale() {
    use std::process::Command;
    let script = "ObjC.import('AppKit'); $.NSScreen.screens.objectAtIndex(0).backingScaleFactor + ''";
    let out = Command::new("osascript").args(["-l", "JavaScript", "-e", script]).output().expect("osascript runs");
    assert!(out.status.success(), "osascript: {}", String::from_utf8_lossy(&out.stderr));
    let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let factor: f64 = text.parse().expect("a backing scale factor");
    assert_eq!(ask(1), (factor * 100.0).round() as u16, "osascript says the main display is {text}");
}
