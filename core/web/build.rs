//! On macOS: compile the WKWebView host (`src/mac/host.m`, Objective-C with
//! ARC) and embed `Info.plist` in the helper's `__TEXT,__info_plist`
//! section, so the system sees a background-only app (never in the Dock,
//! never the frontmost app) with a bundle identifier of its own (nothing
//! stored under the user's names). Nothing on other systems.

use std::env;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let host_m = dir.join("src/mac/host.m");
    let host_h = dir.join("src/mac/host.h");
    let plist = dir.join("Info.plist");
    for p in [&host_m, &host_h, &plist] {
        println!("cargo:rerun-if-changed={}", p.display());
    }
    println!("cargo:rerun-if-env-changed=MACOSX_DEPLOYMENT_TARGET");
    // The oldest macOS the helper runs on (WKWebpagePreferences and
    // WKContentRuleListStore need 11.0).
    if env::var_os("MACOSX_DEPLOYMENT_TARGET").is_none() {
        env::set_var("MACOSX_DEPLOYMENT_TARGET", "11.0");
    }
    cc::Build::new()
        .file(&host_m)
        .include(dir.join("src/mac"))
        .flag("-fobjc-arc")
        .flag("-fmodules")
        .flag("-Wall")
        .flag("-Wextra")
        .flag("-Wno-unused-parameter")
        .compile("jnvw_mac");
    // The frameworks (AppKit, WebKit, Foundation, CoreGraphics,
    // QuartzCore) are linked by `#[link]` on the host's declarations in
    // src/engine/mac.rs, so only what uses the host loads them (the
    // integration test programs of this package never do).
    println!("cargo:rustc-link-arg-bin=jupynvim-web=-Wl,-sectcreate,__TEXT,__info_plist,{}", plist.display());
}
