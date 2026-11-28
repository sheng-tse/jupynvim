//! The device scale of the display an editor's window is on (D25): how many
//! device pixels a CSS pixel is, so a plot a notebook sizes in CSS pixels
//! draws as large as VS Code draws it on that display.
//!
//! On macOS the window is the frontmost one of the terminal application:
//! the first ancestor of the editor's UI process that owns an on-screen
//! window (`CGWindowListCopyWindowInfo` lists them front to back). The
//! display it lies on is the one it overlaps most, and the scale is that
//! display's current mode in pixels over its mode in points. With no
//! window found the main display answers. Elsewhere every display is 1x.
//! [`scale_for`] is the pure part; [`run_scale`] is job kind 1288, run on a
//! worker (the calls take milliseconds the first time).

use crate::runtime::jobs::JobErr;
use super::wire::err;

/// A rectangle in the global desktop coordinates of the window server.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Rect {
    fn overlap(&self, o: &Rect) -> f64 {
        let w = (self.x + self.w).min(o.x + o.w) - self.x.max(o.x);
        let h = (self.y + self.h).min(o.y + o.h) - self.y.max(o.y);
        if w > 0.0 && h > 0.0 {
            w * h
        } else {
            0.0
        }
    }
}

/// One display: where it is, its scale (device pixels per point) and whether
/// it is the main one.
#[derive(Clone, Copy, Debug)]
pub struct Display {
    pub rect: Rect,
    pub scale: f64,
    pub main: bool,
}

/// The scale of the display `window` overlaps most (the first one on a tie);
/// the main display's when there is no window or it lies on none of them (the
/// first display when none is main); `None` with no displays.
pub fn scale_for(displays: &[Display], window: Option<Rect>) -> Option<f64> {
    let mut best: Option<(f64, f64)> = None;
    if let Some(w) = window {
        for d in displays {
            let a = d.rect.overlap(&w);
            if a > 0.0 && best.is_none_or(|(b, _)| a > b) {
                best = Some((a, d.scale));
            }
        }
    }
    if let Some((_, s)) = best {
        return Some(s);
    }
    displays.iter().find(|d| d.main).or(displays.first()).map(|d| d.scale)
}

/// `scale * 100` as the answer carries it, 100 to 800.
pub fn encode(scale: f64) -> u16 {
    if !scale.is_finite() {
        return 100;
    }
    ((scale * 100.0).round() as i64).clamp(100, 800) as u16
}

/// DISPLAY_SCALE: a u32 pid in, the u16 scale times 100 out.
pub fn run_scale(input: &[u8]) -> Result<Vec<u8>, JobErr> {
    let Ok(b) = <[u8; 4]>::try_from(input) else {
        return err("DISPLAY_SCALE wants 4 bytes (u32 pid)");
    };
    Ok(encode(device_scale(u32::from_le_bytes(b))).to_le_bytes().to_vec())
}

#[cfg(not(target_os = "macos"))]
fn device_scale(_pid: u32) -> f64 {
    1.0
}

#[cfg(target_os = "macos")]
fn device_scale(pid: u32) -> f64 {
    mac::scale(pid).unwrap_or(1.0)
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{scale_for, Display, Rect};
    use std::ffi::c_void;

    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CGPoint {
        x: f64,
        y: f64,
    }
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CGSize {
        width: f64,
        height: f64,
    }
    #[repr(C)]
    #[derive(Clone, Copy, Default)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    #[link(name = "ApplicationServices", kind = "framework")]
    extern "C" {
        fn CGGetActiveDisplayList(max: u32, ids: *mut u32, count: *mut u32) -> i32;
        fn CGMainDisplayID() -> u32;
        fn CGDisplayBounds(id: u32) -> CGRect;
        fn CGDisplayCopyDisplayMode(id: u32) -> *const c_void;
        fn CGDisplayModeGetWidth(mode: *const c_void) -> usize;
        fn CGDisplayModeGetPixelWidth(mode: *const c_void) -> usize;
        fn CGDisplayModeRelease(mode: *const c_void);
        fn CGWindowListCopyWindowInfo(option: u32, window: u32) -> *const c_void;
        fn CGRectMakeWithDictionaryRepresentation(dict: *const c_void, rect: *mut CGRect) -> bool;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFArrayGetCount(a: *const c_void) -> isize;
        fn CFArrayGetValueAtIndex(a: *const c_void, i: isize) -> *const c_void;
        fn CFDictionaryGetValue(d: *const c_void, key: *const c_void) -> *const c_void;
        fn CFNumberGetValue(n: *const c_void, kind: i32, out: *mut c_void) -> bool;
        fn CFRelease(o: *const c_void);
        fn CFStringCreateWithCString(alloc: *const c_void, s: *const std::ffi::c_char, enc: u32) -> *const c_void;
    }

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_CF_NUMBER_SINT32: i32 = 3;
    /// `kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements`
    const WINDOW_LIST: u32 = 1 | 16;

    /// A CFString key the window dictionaries are read with.
    struct Key(*const c_void);
    impl Key {
        fn new(s: &std::ffi::CStr) -> Key {
            // SAFETY: a valid C string; the result is released in drop.
            Key(unsafe { CFStringCreateWithCString(std::ptr::null(), s.as_ptr(), K_CF_STRING_ENCODING_UTF8) })
        }
    }
    impl Drop for Key {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: created by CFStringCreateWithCString.
                unsafe { CFRelease(self.0) };
            }
        }
    }

    fn displays() -> Vec<Display> {
        let mut ids = [0u32; 32];
        let mut n = 0u32;
        // SAFETY: ids holds 32 entries and the count says how many are set.
        if unsafe { CGGetActiveDisplayList(32, ids.as_mut_ptr(), &mut n) } != 0 {
            return Vec::new();
        }
        // SAFETY: plain query.
        let main = unsafe { CGMainDisplayID() };
        let mut out = Vec::new();
        for &id in ids.iter().take(n as usize) {
            // SAFETY: id is one the system listed; the mode is released below.
            unsafe {
                let r = CGDisplayBounds(id);
                let mode = CGDisplayCopyDisplayMode(id);
                let scale = if mode.is_null() {
                    1.0
                } else {
                    let (pw, w) = (CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetWidth(mode));
                    CGDisplayModeRelease(mode);
                    if w == 0 {
                        1.0
                    } else {
                        pw as f64 / w as f64
                    }
                };
                out.push(Display {
                    rect: Rect { x: r.origin.x, y: r.origin.y, w: r.size.width, h: r.size.height },
                    scale,
                    main: id == main,
                });
            }
        }
        out
    }

    /// The parent of `pid`, if the system says.
    fn parent(pid: u32) -> Option<u32> {
        // SAFETY: proc_pidinfo fills at most the size it is given.
        unsafe {
            let mut info: libc::proc_bsdinfo = std::mem::zeroed();
            let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
            let got = libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDTBSDINFO, 0, &mut info as *mut _ as *mut c_void, size);
            if got != size || info.pbi_ppid == 0 {
                return None;
            }
            Some(info.pbi_ppid)
        }
    }

    /// The pid and the ancestors of `pid` up to eight steps.
    fn lineage(pid: u32) -> Vec<u32> {
        let mut v = vec![pid];
        let mut p = pid;
        while v.len() < 8 {
            match parent(p) {
                Some(q) if q > 1 && !v.contains(&q) => {
                    v.push(q);
                    p = q;
                }
                _ => break,
            }
        }
        v
    }

    /// The bounds of the frontmost normal on-screen window of the nearest
    /// ancestor of `pid` that owns one.
    fn window_of(pid: u32) -> Option<Rect> {
        let chain = lineage(pid);
        // SAFETY: the list is released below; every value read from it is
        // used while it lives.
        unsafe {
            let list = CGWindowListCopyWindowInfo(WINDOW_LIST, 0);
            if list.is_null() {
                return None;
            }
            let k_pid = Key::new(c"kCGWindowOwnerPID");
            let k_layer = Key::new(c"kCGWindowLayer");
            let k_bounds = Key::new(c"kCGWindowBounds");
            let num = |d: *const c_void, k: &Key| -> Option<i32> {
                let v = CFDictionaryGetValue(d, k.0);
                if v.is_null() {
                    return None;
                }
                let mut out = 0i32;
                CFNumberGetValue(v, K_CF_NUMBER_SINT32, &mut out as *mut i32 as *mut c_void).then_some(out)
            };
            let n = CFArrayGetCount(list);
            let mut found = None;
            'by_ancestor: for want in chain {
                for i in 0..n {
                    let d = CFArrayGetValueAtIndex(list, i);
                    if d.is_null() || num(d, &k_pid) != Some(want as i32) || num(d, &k_layer) != Some(0) {
                        continue;
                    }
                    let b = CFDictionaryGetValue(d, k_bounds.0);
                    let mut r = CGRect::default();
                    if !b.is_null() && CGRectMakeWithDictionaryRepresentation(b, &mut r) && r.size.width > 0.0 {
                        found = Some(Rect { x: r.origin.x, y: r.origin.y, w: r.size.width, h: r.size.height });
                        break 'by_ancestor;
                    }
                }
            }
            CFRelease(list);
            found
        }
    }

    pub fn scale(pid: u32) -> Option<f64> {
        scale_for(&displays(), window_of(pid))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(x: f64, y: f64, w: f64, h: f64) -> Rect {
        Rect { x, y, w, h }
    }
    fn d(x: f64, scale: f64, main: bool) -> Display {
        Display { rect: r(x, 0.0, 1000.0, 800.0), scale, main }
    }

    #[test]
    fn one_display_gives_its_scale_with_or_without_a_window() {
        let one = [d(0.0, 2.0, true)];
        assert_eq!(scale_for(&one, Some(r(100.0, 100.0, 300.0, 200.0))), Some(2.0));
        assert_eq!(scale_for(&one, None), Some(2.0));
        assert_eq!(scale_for(&one, Some(r(5000.0, 0.0, 10.0, 10.0))), Some(2.0), "off every display: the main one");
    }

    #[test]
    fn a_window_takes_the_scale_of_the_display_it_is_on() {
        let two = [d(0.0, 2.0, true), d(1000.0, 1.0, false)];
        assert_eq!(scale_for(&two, Some(r(100.0, 50.0, 400.0, 300.0))), Some(2.0));
        assert_eq!(scale_for(&two, Some(r(1100.0, 50.0, 400.0, 300.0))), Some(1.0));
        let swapped = [d(0.0, 1.0, false), d(1000.0, 2.0, true)];
        assert_eq!(scale_for(&swapped, Some(r(100.0, 50.0, 400.0, 300.0))), Some(1.0));
        assert_eq!(scale_for(&swapped, Some(r(1100.0, 50.0, 400.0, 300.0))), Some(2.0));
    }

    #[test]
    fn a_window_across_two_displays_takes_the_one_with_more_of_it() {
        let two = [d(0.0, 2.0, true), d(1000.0, 1.0, false)];
        assert_eq!(scale_for(&two, Some(r(800.0, 0.0, 500.0, 300.0))), Some(1.0), "300 of 500 columns on the right");
        assert_eq!(scale_for(&two, Some(r(600.0, 0.0, 500.0, 300.0))), Some(2.0), "400 of 500 on the left");
        assert_eq!(scale_for(&two, Some(r(750.0, 0.0, 500.0, 300.0))), Some(2.0), "a tie goes to the first");
    }

    #[test]
    fn no_window_gives_the_main_display_and_no_display_gives_nothing() {
        let two = [d(0.0, 1.0, false), d(1000.0, 2.0, true)];
        assert_eq!(scale_for(&two, None), Some(2.0));
        assert_eq!(scale_for(&two, Some(r(-4000.0, 0.0, 10.0, 10.0))), Some(2.0));
        let none_main = [d(0.0, 1.5, false), d(1000.0, 2.0, false)];
        assert_eq!(scale_for(&none_main, None), Some(1.5));
        assert_eq!(scale_for(&[], Some(r(0.0, 0.0, 10.0, 10.0))), None);
        assert_eq!(scale_for(&[], None), None);
    }

    #[test]
    fn the_answer_carries_the_scale_times_one_hundred() {
        assert_eq!(encode(1.0), 100);
        assert_eq!(encode(2.0), 200);
        assert_eq!(encode(1.5), 150);
        assert_eq!(encode(0.0), 100);
        assert_eq!(encode(f64::NAN), 100);
        assert_eq!(encode(99.0), 800);
        assert_eq!(run_scale(&[1, 2, 3]).unwrap_err(), JobErr::Err("DISPLAY_SCALE wants 4 bytes (u32 pid)".into()));
    }
}
