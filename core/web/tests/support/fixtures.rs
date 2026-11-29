//! The engine suite's fixtures and engines.
//!
//! Fixtures are the HTML files under `tests/fixtures/web/`. Each one also
//! carries a `<!--jnv-fake {...}-->` directive, which a real engine ignores
//! (it is a comment) and which makes the test engine stand in for the page
//! as far as it can (its size, its color, its timing).
//!
//! Engines: the suite runs for each engine named by `JNV_WEB_ENGINES`, a
//! comma separated list (default: `fake,wkwebview,chrome` on macOS,
//! `fake,webkitgtk,chrome` on Linux, where `wpe` runs when named). A
//! named engine that is not available here fails its tests with what it
//! needs; it is never skipped.

use std::path::PathBuf;

use serde_json::Value;

use super::raw::BIN;

/// A fixture's bytes.
pub fn fixture(name: &str) -> Vec<u8> {
    let p = fixture_path(name);
    std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
}

pub fn fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures/web").join(name)
}

/// The engines this build has engine tests for.
pub const KNOWN: &[&str] = if cfg!(target_os = "macos") { &["fake", "wkwebview", "chrome"] } else { &["fake", "webkitgtk", "wpe", "chrome"] };

/// The default list when `JNV_WEB_ENGINES` is not set. WPE runs where it
/// is named: the usual Linux CI runner (Ubuntu 24.04) has no WPE package.
pub const DEFAULT: &str = if cfg!(target_os = "macos") { "fake,wkwebview,chrome" } else { "fake,webkitgtk,chrome" };

/// The engines `JNV_WEB_ENGINES` names, in order.
pub fn engine_list() -> Vec<String> {
    let raw = std::env::var("JNV_WEB_ENGINES").unwrap_or_else(|_| DEFAULT.to_string());
    raw.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect()
}

pub fn listed(engine: &str) -> bool {
    engine_list().iter().any(|e| e == engine)
}

/// One engine of the suite.
#[derive(Clone, Debug)]
pub struct Eng {
    /// The name the helper answers with (`engine` in a reply).
    pub name: &'static str,
    /// The hello's `engine` preference that selects it.
    pub pref: &'static str,
    /// A real browser engine (not the test engine).
    pub real: bool,
}

impl Eng {
    pub fn named(name: &str) -> Eng {
        match name {
            "fake" => Eng { name: "fake", pref: "fake", real: false },
            "wkwebview" => Eng { name: "wkwebview", pref: "webkit", real: true },
            // Each Linux WebKit engine by its own name: "webkit" would fall
            // back from WebKitGTK to WPE.
            "webkitgtk" => Eng { name: "webkitgtk", pref: "webkitgtk", real: true },
            "wpe" => Eng { name: "wpe", pref: "wpe", real: true },
            "chrome" => Eng { name: "chrome", pref: "chrome", real: true },
            other => panic!("unknown engine {other:?} in JNV_WEB_ENGINES"),
        }
    }

    /// What this engine needs, for the message of an unavailable engine.
    pub fn needs(&self) -> &'static str {
        match self.name {
            "wkwebview" => "the system WebKit in a logged-in macOS desktop session (run the tests from that session, or leave wkwebview out of JNV_WEB_ENGINES)",
            "webkitgtk" => "libwebkit2gtk-4.1 (or 4.0) and a desktop session (DISPLAY, for example under xvfb-run -a, or WAYLAND_DISPLAY)",
            "wpe" => "WPE WebKit (libWPEWebKit-2.0, -1.1 or -1.0), libwpe and WPEBackend-fdo 1.8 or later",
            "chrome" => "Google Chrome, Chromium, Edge or Brave installed, or JUPYNVIM_CHROME naming one",
            _ => "nothing",
        }
    }

    /// Fail unless the helper can start this engine here: a named engine
    /// is never skipped. Asks `jupynvim-web --probe --engine <pref>`, with
    /// `--chrome` naming JUPYNVIM_CHROME when it is set: the hello the
    /// suite's helpers get names that Chrome first
    /// (`client::config_text_hello`), so the probe asks about the same one
    /// (a Chrome at that path alone, outside the usual places, is
    /// available).
    pub fn require(&self) {
        if !self.real {
            return;
        }
        let mut args = vec!["--probe", "--engine", self.pref];
        let chrome = std::env::var("JUPYNVIM_CHROME").unwrap_or_default();
        if !chrome.is_empty() {
            args.extend(["--chrome", chrome.as_str()]);
        }
        let out = std::process::Command::new(BIN)
            .args(&args)
            .stdin(std::process::Stdio::null())
            .output()
            .unwrap_or_else(|e| panic!("{BIN} --probe: {e}"));
        let text = String::from_utf8_lossy(&out.stdout).to_string();
        let v: Value = serde_json::from_str(text.trim()).unwrap_or_else(|e| panic!("--probe printed no JSON ({e}): {text:?}"));
        let me = v["engines"].as_array().and_then(|a| a.iter().find(|x| x["engine"] == self.name).cloned());
        match me {
            Some(x) if x["ok"] == true => {}
            Some(x) => panic!(
                "{} is named in JNV_WEB_ENGINES but is not available here: {}. It needs {}.",
                self.name,
                x["why"].as_str().unwrap_or("no reason given"),
                self.needs()
            ),
            None => panic!("{} is named in JNV_WEB_ENGINES but the helper does not know it ({text}). It needs {}.", self.name, self.needs()),
        }
    }
}

/// A frame's pixels with its size.
pub struct Frame {
    pub w: u32,
    pub h: u32,
    pub px: Vec<u8>,
}

impl Frame {
    pub fn at(&self, x: u32, y: u32) -> [u8; 4] {
        assert!(x < self.w && y < self.h, "pixel {x},{y} outside the {}x{} frame", self.w, self.h);
        let i = (y as usize * self.w as usize + x as usize) * 4;
        [self.px[i], self.px[i + 1], self.px[i + 2], self.px[i + 3]]
    }

    /// The first pixel in `[x0, x1) x [y0, y1)` that `ok` refuses.
    pub fn find_bad(&self, x0: u32, y0: u32, x1: u32, y1: u32, ok: impl Fn([u8; 4]) -> bool) -> Option<(u32, u32, [u8; 4])> {
        for y in y0..y1.min(self.h) {
            for x in x0..x1.min(self.w) {
                let p = self.at(x, y);
                if !ok(p) {
                    return Some((x, y, p));
                }
            }
        }
        None
    }

    /// Every pixel of the rectangle is exactly `rgba`.
    pub fn expect(&self, x0: u32, y0: u32, x1: u32, y1: u32, rgba: [u8; 4], what: &str) {
        if let Some((x, y, p)) = self.find_bad(x0, y0, x1, y1, |p| p == rgba) {
            panic!("{what}: pixel {x},{y} is {p:?}, not {rgba:?} (rect {x0},{y0} to {x1},{y1} of {}x{})", self.w, self.h);
        }
    }

    /// Every pixel of the rectangle is within `tol` of `rgba` per channel.
    pub fn expect_near(&self, x0: u32, y0: u32, x1: u32, y1: u32, rgba: [u8; 4], tol: u8, what: &str) {
        if let Some((x, y, p)) = self.find_bad(x0, y0, x1, y1, |p| near(p, rgba, tol)) {
            panic!("{what}: pixel {x},{y} is {p:?}, not within {tol} of {rgba:?} ({}x{})", self.w, self.h);
        }
    }

    /// How many pixels of the rectangle `pred` accepts.
    pub fn count(&self, x0: u32, y0: u32, x1: u32, y1: u32, pred: impl Fn([u8; 4]) -> bool) -> usize {
        let mut n = 0;
        for y in y0..y1.min(self.h) {
            for x in x0..x1.min(self.w) {
                if pred(self.at(x, y)) {
                    n += 1;
                }
            }
        }
        n
    }
}

pub fn near(a: [u8; 4], b: [u8; 4], tol: u8) -> bool {
    a.iter().zip(b.iter()).all(|(x, y)| x.abs_diff(*y) <= tol)
}

/// Rec. 601 luma of a pixel's color, 0 to 255.
pub fn luma(p: [u8; 4]) -> f64 {
    0.299 * p[0] as f64 + 0.587 * p[1] as f64 + 0.114 * p[2] as f64
}

/// `#rrggbb` as opaque RGBA.
pub fn rgb(hex: &str) -> [u8; 4] {
    let h = hex.trim_start_matches('#');
    let b = |i: usize| u8::from_str_radix(&h[i..i + 2], 16).expect("hex color");
    [b(0), b(2), b(4), 255]
}
