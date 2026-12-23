//! The Chrome engine: an installed Chrome, Chromium, Edge or Brave (or
//! Google's headless Chrome build) run headless as the helper's child and
//! driven over the DevTools protocol on a pipe ([`super::cdp`]).
//!
//! A view is a page target in a window of its own (so it is always its
//! window's active tab, which Chrome keeps drawing; [`create_target_params`]).
//! Every page target is attached automatically
//! and paused before it runs anything (a browser-wide `Target.setAutoAttach`
//! with `waitForDebuggerOnStart`): a target this engine created is set up
//! on its session (the page script, the viewport, a transparent default
//! background, focus, request interception) and then let run; a window a
//! page opened is closed before it loads a byte. The document is served
//! from memory: the view navigates to the document URL and the paused
//! request is answered with the HTML. Every other request goes to the
//! network only when the view allows it. Snapshots are PNG screenshots,
//! decoded on a thread of their own straight into a frame region.
//!
//! Chrome gets a fresh profile under the helper's temp dir and a home of
//! its own there too (macOS: `CFFIXED_USER_HOME`, where Chrome keeps its
//! crash database under the home's `Library` whatever its profile; Linux:
//! `HOME` and the XDG config, cache and data dirs, where it keeps its
//! certificate store and crash database): nothing of this engine may touch
//! the user's own Chrome data. With the hello's `sandbox` false Chrome runs
//! with `--no-sandbox`. When Chrome ends before its first answer, the start
//! fails with Chrome's own last words on its stderr (which the helper's log
//! gets line by line), with the sandbox hint when they are the sandbox's.
//!
//! A guard process (the helper's own binary, `--guard`) ends Chrome's
//! process group if the helper dies without shutting the engine down
//! (killed, say): Chrome exits by itself when its pipe closes, but on a
//! busy machine that took more than 12 s, measured.
//!
//! A Chrome has one real device scale, `--force-device-scale-factor` (see
//! `metrics`): a view at that scale is native in everything, its device
//! pixel ratio, its input positions, its wheels and where they scroll. So
//! the engine runs one Chrome ([`Proc`]) per scale in use, in a real session
//! one: the hello carries the first request's scale. A second one starts
//! only when views at two scales live at once (a terminal moved between
//! displays), without waiting for it, and closes once it has no views while
//! another has. A live view whose scale changes keeps its page: it stays in
//! its Chrome under emulation of the new scale, until a load (which replaces
//! the page anyway) moves it to the Chrome of its scale.
//!
//! Every [`Engine`] method returns at once (they only queue commands, and a
//! new Chrome only starts), except [`Engine::pids`], which asks each Chrome
//! for its process list and waits for the answer (at most two seconds; it
//! serves DEBUG only).

use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::OsString;
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use base64::Engine as _;
use jupynvim::web::shm::{self, ShmMapMut};
use serde_json::{json, Value};

use super::cdp::{self, Event, Incoming, Pipe};
use super::linux_input::{Ack, Family, InputQueue};
use super::{
    Avail, Engine, EngineEvent, HostTx, InputEvent, InputKind, PixelFormat, Pixels, Snapshot, ViewId, ViewSpec, MOD_ALT, MOD_CTRL,
    MOD_META, MOD_SHIFT,
};
use crate::log::Level;

/// Chrome's arguments besides the profile and its scale.
const FLAGS: &[&str] = &[
    "--headless",
    "--remote-debugging-pipe",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-extensions",
    // Component extensions too: each one with a background page is a
    // renderer of its own, which Chrome ends by itself 15 and 30 s later.
    "--disable-component-extensions-with-background-pages",
    "--disable-component-update",
    // Chrome's updater: about 20 s after a start it would install itself
    // under this Chrome's home, call launchctl in the user's session and
    // report to Google. (Chrome's About page starts it too: `key_params`
    // keeps a key press from opening that page.)
    "--disable-updater-scheduler",
    // What runs at this priority is Chrome's own housekeeping and metrics,
    // which no page waits for. On macOS it includes a benchmark of seconds
    // of CPU that makes and deletes Secure Enclave keys in the user's
    // keychain.
    "--disable-best-effort-tasks",
    "--disable-background-networking",
    "--disable-sync",
    "--disable-default-apps",
    "--mute-audio",
    "--hide-scrollbars",
    "--password-store=basic",
    "--use-mock-keychain",
    "--force-color-profile=srgb",
    // Chrome's own requests at start: NetworkTimeServiceQuerying stops
    // the network time (clients2.google.com/time), AimEnabled the
    // search engine's eligibility check (www.google.com/async/folae),
    // SafeBrowsingHashPrefixRealTimeLookups the Safe Browsing key fetch
    // (the gstatic ohttp keys). The preconnect to the search engine
    // (www.google.com, again every 30 s) only the profile's prediction
    // setting stops (`seed_profile`). AutofillServerCommunication stops
    // the form autofill queries: a page's form fields make Chrome ask
    // Google's autofill server (content-autofill.googleapis.com) about
    // the form.
    "--disable-features=Translate,MediaRouter,OptimizationHints,NetworkTimeServiceQuerying,AimEnabled,SafeBrowsingHashPrefixRealTimeLookups,AutofillServerCommunication",
    // The account list of a profile without Google's cookies
    // (accounts.google.com/ListAccounts), asked at start and when stale:
    // SkipListAccountsWithoutGaiaCookies and
    // AvoidAutoTriggerListAccountsOnStale keep it from being asked.
    "--enable-features=SkipListAccountsWithoutGaiaCookies,AvoidAutoTriggerListAccountsOnStale",
    // Whatever feature asks them: the account list of a Chrome without
    // SkipListAccountsWithoutGaiaCookies (before 157), and a component
    // installed on demand, which --disable-component-update does not stop,
    // go to port 1 of the loopback, a port Chrome never connects to, so
    // each fails on this machine before any connection. Sign-in is off,
    // so Google's sign-in server serves nothing else, and component
    // updates are off, so pages lose nothing.
    "--gaia-url=http://127.0.0.1:1/",
    "--component-updater=url-source=http://127.0.0.1:1/",
    // A page's form fields make Chrome ask Google's autofill server about
    // the form: the feature above stops that at its source, and this
    // sends whatever still asks to the same port, where it fails on this
    // machine.
    "--autofill-server-url=http://127.0.0.1:1/",
    // Google Chrome reports the user's activity to Google's update server
    // (update.googleapis.com) as it ends, and has no switch for that
    // report and no URL of its own to turn. So the server's name resolves
    // to nothing in this Chrome: that request, and any other Chrome makes
    // to its update server, fails on this machine before any lookup or
    // connection. A page cannot reach that server either.
    "--host-resolver-rules=MAP update.googleapis.com ~NOTFOUND",
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--disable-backgrounding-occluded-windows",
    "--enable-unsafe-swiftshader",
];

/// What the hello sets for the engine suite only (`main.rs`, beside `sums`
/// and `delay_ms`).
#[derive(Clone, Debug, Default)]
pub struct ChromeTests {
    /// `chrome_pad`: Chrome emulates this many CSS pixels more than each
    /// side of a view (`metrics`), a Chrome that lays out another viewport
    /// than the view's; the frame stays the view's (`Proc::snapshot`).
    pub pad: u32,
    /// `net_log`: an absolute path prefix; each Chrome writes its NetLog
    /// to `<prefix>-<Proc::id>.json`.
    pub net_log: Option<PathBuf>,
}

/// The profile settings that keep Chrome's own features off the network:
/// no preloading (`net.network_prediction_options` 2, which
/// also stops the preconnect to the search engine, and makes Chrome ignore
/// a page's preconnect, dns-prefetch and prerender hints), no Safe
/// Browsing, no sign-in, no search suggestions, no form autofill (so no
/// form is looked up or kept), and no spelling dictionary (where Chrome
/// brings its own spelling checker it would download the dictionary of
/// each language listed, for the first text box a page focuses; where it
/// uses the system's, nothing changes).
const PREFERENCES: &str = r#"{"net":{"network_prediction_options":2},"safebrowsing":{"enabled":false},"signin":{"allowed":false,"allowed_on_next_startup":false},"search":{"suggest_enabled":false},"autofill":{"profile_enabled":false,"credit_card_enabled":false},"spellcheck":{"dictionaries":[],"dictionary":""}}"#;

/// The browser-wide one: no network time queries.
const LOCAL_STATE: &str = r#"{"network_time":{"network_time_queries_enabled":false}}"#;

/// Write [`PREFERENCES`] to `<profile>/Default/Preferences` and
/// [`LOCAL_STATE`] to `<profile>/Local State` before Chrome first starts on
/// the fresh `profile`: its folders only this user may enter (0700), its
/// files only this user may read (0600). A file that is already there is
/// an error (the profile is always new), never one written through.
fn seed_profile(profile: &Path) -> std::io::Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
    let default = profile.join("Default");
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&default)?;
    for d in [profile, default.as_path()] {
        std::fs::set_permissions(d, std::fs::Permissions::from_mode(0o700))?;
    }
    for (path, text) in [(default.join("Preferences"), PREFERENCES), (profile.join("Local State"), LOCAL_STATE)] {
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
        f.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        f.write_all(text.as_bytes())?;
    }
    Ok(())
}

/// How long Chrome may take to answer its first command.
const START_WAIT: Duration = Duration::from_secs(12);
/// How long in all a Chrome that has not answered within [`START_WAIT`] is
/// waited for while its process still runs: a cold start on a loaded machine
/// (a CI runner with two suite sections at once) took more than 12 s, and
/// the user was told no web engine was available. A Chrome that died fails
/// at once (its pipe closes); one that runs and never answers fails here.
const START_CAP: Duration = Duration::from_secs(60);
/// How long `shutdown` waits for Chrome to exit after `Browser.close`
/// before it ends Chrome's process group (Chrome exits in 70 to 120 ms
/// measured, but takes seconds on a very busy machine). The whole shutdown
/// stays well below the 2 s the library gives a helper it told to go.
const CLOSE_WAIT: Duration = Duration::from_millis(500);
/// How long `shutdown` waits to reap Chrome once its group got SIGKILL.
const REAP_WAIT: Duration = Duration::from_millis(500);
/// How long `pids` waits for Chrome's process list.
const PROCS_WAIT: Duration = Duration::from_secs(2);
/// How long `--probe` waits for `<chrome> --version`.
const VERSION_WAIT: Duration = Duration::from_secs(5);

/// The page's transport, taken before any of the document's scripts run:
/// the `__jnvPost` binding (its calls become `Runtime.bindingCalled`) is
/// captured and removed from the page, and in the main frame only (as
/// WebKit's user script) the page script gets it. The main frame also
/// refuses every navigation away from its document (the Navigation API's
/// `navigate` event, cancelled unless it stays in the same document), as
/// WebKit's navigation policy does; the host's own loads come from
/// DevTools, which no page listener sees. In every frame `window.open`
/// opens nothing and returns null, as in WebKit (which opens no window):
/// a window it opens can start loading before DevTools pauses it
/// (measured, one in a dozen runs), so it is never made.
const TRANSPORT: &str = "(function (post) {\
 try { delete window.__jnvPost; } catch (e) {}\
 try { Object.defineProperty(window, 'open', { value: function () { return null; }, writable: false, configurable: false }); } catch (e) {}\
 if (typeof post !== 'function') { return undefined; }\
 if (window.top !== window) { return function (m) { post(m); }; }\
 try { navigation.addEventListener('navigate', function (e) {\
 if (e.cancelable && !(e.destination && e.destination.sameDocument)) { e.preventDefault(); } }); } catch (e) {}\
 return function (m) { post(m); };\
 })(window.__jnvPost)";

/// What the reply to a command means.
enum Action {
    /// A browser command a caller waits for (`Proc::call`).
    Wait,
    /// `Target.createBrowserContext` of the pages without the network.
    Offline,
    /// `Target.createTarget` of a view.
    Created(ViewId),
    /// `Page.navigate` of a view's load.
    Navigate { view: ViewId, load: u64 },
    /// `Page.captureScreenshot` of the whole viewport, expected within a
    /// pixel of `vw` x `vh` each way, cut to the clip `rect` (CSS pixels)
    /// at `scale`.
    Shot { view: ViewId, token: u64, vw: u32, vh: u32, rect: [f64; 4], scale: f64 },
    /// A setup command: a failure is logged.
    Setup(&'static str),
    /// A setup command of a view's session (`claim`): a failure is
    /// logged, and the view's queued commands go once the last answered.
    ViewSetup { view: ViewId, what: &'static str },
    /// A window a page opened was let run with its requests refused: now
    /// close it.
    PopupRun(String),
    /// A subframe document's body, to serve again with the view's script
    /// policy (`code` and `headers` are its response's).
    FrameBody { session: String, request: String, code: i64, headers: Vec<Value> },
    /// That body served: if Chrome refused, the request is failed (a frame
    /// of a view without scripts never runs its own).
    Respond { session: String, request: String },
    /// The page script's `_scales` of a rescaled view: goes behind the
    /// metrics change (see [`Wait`]), a failure is logged.
    Scales,
    /// A view's `Emulation.setDeviceMetricsOverride` after its setup, or
    /// the `Emulation.setVisibleSize` that follows one at a scale other
    /// than the real one (`Proc::resize`, `CView::metrics_out`): a failure
    /// is logged. Chrome answers the first from the page's renderer once
    /// the override is applied, so the commands that wait for the view's
    /// viewport (`CView::after_metrics`) go once none of its metrics
    /// changes is left unanswered.
    ///
    /// With `rescaled` (it changed the view's device scale factor) the
    /// page's media queries are evaluated again first. Chrome updates
    /// `matchMedia(...).matches` for the new resolution but tells no
    /// `change` listener (measured, Chrome 156), so a canvas widget that
    /// redraws on a ratio change would keep its old resolution. A change of
    /// the emulated media type does make Chrome evaluate them and tell the
    /// listeners whose result changed, and only a change does: so it flips
    /// between `screen` (the type the page has anyway, which no query sees
    /// differ) and none.
    Metrics { view: ViewId, rescaled: bool },
    /// An input command of a view (`PageFocus::inputs_out`).
    Input(ViewId),
    /// The registration of a live view's [`FOCUS_OFF`] script: its
    /// identifier.
    FocusScript(ViewId),
}

/// A live view's focus as its page sees it. Chrome cannot take the focus
/// from a page a press focused (the press focuses the page's contents
/// natively, and neither focus emulation nor activating another target
/// takes it away), so every Chrome page keeps the native focus (focus
/// emulation, as static views have it) and the page script keeps the
/// focus of a live view's page itself: `jupynvim._focus(on)` blurs each
/// frame's focused element natively and keeps it as the frame's active
/// element (focusing it again natively on the gain), gives the frame's
/// window its blur or focus event and its `document.hasFocus()`, and
/// closes its lists.
#[derive(Default)]
struct PageFocus {
    /// The page has the focus (static views always).
    on: bool,
    /// The [`FOCUS_OFF`] script, registered while the page lacks the focus
    /// so that each new document starts without it.
    script: FocusScript,
    /// Input commands sent and not answered yet: a focus change runs in the
    /// page's main thread apart from Chrome's input routing, so it waits
    /// until Chrome answered every input sent before it (it handled them).
    inputs_out: u32,
    /// Focus changes released by the input queue while inputs were out.
    held: Vec<Value>,
}

#[derive(Default)]
enum FocusScript {
    #[default]
    None,
    /// Asked for; its identifier not answered yet.
    Adding,
    Added(String),
}

/// What each new document of a live view without the focus runs at its
/// start, after the page script: its frame starts without the focus,
/// quietly (no event; a document starts unfocused in an unfocused window).
const FOCUS_OFF: &str = "window.__jnvFocus && window.__jnvFocus(false, true);";

/// The input queue's marker of a focus change (`PageFocus`).
const FOCUS: &str = "jnv.focus";

/// A view's load in progress, tied to its navigation's own document by
/// the document's loader id.
///
/// A view's target starts paused, so its page applies `Page.enable` only
/// once it runs, while `Page.navigate` is the browser's at once: when the
/// document commits first, Chrome never sends that commit's
/// `Page.frameNavigated` (measured, about one engine suite run in four).
/// So no commit event is waited for. The document has loaded when the
/// main frame's `load` lifecycle event names the navigation's loader
/// (turning lifecycle events on replays those of the page's current
/// document, so a page that applied it late still reports its load), or
/// when the main frame stops loading after the navigation was answered
/// (from the answer on, the frame is loading that document) and after it
/// was seen to start loading during this load. The blank start's replayed
/// `load` names another loader, and its stop (it started before the load)
/// ends no loading this load saw begin, so neither ever counts.
#[derive(Default)]
struct Load {
    gen: u64,
    /// The navigation's document loader: the `Page.navigate` answer's, or
    /// for a reload the next document's the main frame commits.
    loader: Option<String>,
    /// A reload is this load's navigation, and its document has not
    /// committed yet.
    reload: bool,
    /// The loader whose document the main frame shows or loads, as far as
    /// this load knows: whose loading a stop of the main frame ends.
    current: Option<String>,
    /// The main frame started loading during this load, and has not
    /// stopped since.
    loading: bool,
    /// Loaders whose main-frame document finished loading during this
    /// load (a handful at most: the blank start's, the navigation's).
    finished: Vec<String>,
    /// `Loaded` was sent.
    done: bool,
}

impl Load {
    fn new(gen: u64) -> Load {
        Load { gen, ..Load::default() }
    }

    /// `Page.navigate` answered with the navigation's document loader:
    /// from now on the main frame loads that document.
    fn navigated(&mut self, loader: &str) {
        self.loader = Some(loader.to_string());
        self.current = Some(loader.to_string());
    }

    /// The navigation stayed in the document: a reload is this load's
    /// navigation from now on, and its document is the next one the main
    /// frame commits.
    fn reloading(&mut self) {
        self.loader = None;
        self.current = None;
        self.reload = true;
    }

    /// A `Page` event of the view's session; `main` is its main frame.
    fn on_event(&mut self, method: &str, p: &Value, main: &str) {
        match method {
            "Page.lifecycleEvent" if p["frameId"] == main => {
                let Some(l) = p["loaderId"].as_str() else { return };
                match p["name"].as_str() {
                    // A new document committed (`init` is sent live only).
                    Some("init") => self.committed(l),
                    Some("load") => self.finish(l),
                    _ => {}
                }
            }
            "Page.frameNavigated" if p["frame"]["id"] == main => {
                if let Some(l) = p["frame"]["loaderId"].as_str() {
                    self.committed(l);
                }
            }
            "Page.frameStartedLoading" if p["frameId"] == main => self.loading = true,
            "Page.frameStoppedLoading" if p["frameId"] == main => {
                if std::mem::take(&mut self.loading) {
                    if let Some(l) = self.current.clone() {
                        self.finish(&l);
                    }
                }
            }
            _ => {}
        }
    }

    /// The main frame committed a document of loader `l`: the reload's,
    /// when one waits for its document.
    fn committed(&mut self, l: &str) {
        if self.reload {
            self.reload = false;
            self.loader = Some(l.to_string());
        }
        self.current = Some(l.to_string());
    }

    fn finish(&mut self, l: &str) {
        if !self.finished.iter().any(|f| f == l) {
            self.finished.push(l.to_string());
        }
    }

    /// The navigation's document loaded and `Loaded` is still to be sent.
    fn complete(&self) -> bool {
        self.gen != 0 && !self.done && self.loader.as_ref().is_some_and(|l| self.finished.contains(l))
    }
}

struct CView {
    spec: ViewSpec,
    target: Option<String>,
    session: Option<String>,
    /// Commands for the view before its session exists and has answered
    /// its whole setup, in order.
    queued: Vec<Queued>,
    /// Setup commands sent on the session and not answered yet.
    setup_left: usize,
    /// The document of the current load, served to the main frame's
    /// document request.
    doc: Option<Arc<Vec<u8>>>,
    doc_url: String,
    /// A main frame document request for `doc_url` is expected.
    doc_wanted: bool,
    load: Load,
    /// `Crashed` was sent for this view.
    crashed: bool,
    /// Its input commands, released in an order the page sees as sent
    /// (`linux_input`): Chrome dispatches a wheel's DOM event after the
    /// scroll it makes, behind later mouse and key events, so what follows
    /// a wheel waits for the page's acknowledgement of it.
    input: InputQueue<(&'static str, Value)>,
    /// A `Page.captureScreenshot` of the view is in flight (see [`Wait`]).
    shot: bool,
    /// The commands that wait for it, in order.
    after_shot: VecDeque<Queued>,
    /// Its metrics changes (`Action::Metrics`) queued, waiting behind a
    /// screenshot or sent, and not answered yet. The setup's own needs no
    /// count: it is answered before the view is ready (`CView::ready`),
    /// which every command for the view waits for.
    metrics_out: u32,
    /// The commands that wait until `metrics_out` is 0, in order (the
    /// page's `_painted`, `ChromeEngine::paint`).
    after_metrics: VecDeque<Queued>,
    /// The media type is emulated as `screen` (what the page has anyway):
    /// each device scale change flips it (`Action::Metrics`).
    media_screen: bool,
    focus: PageFocus,
}

/// A command for a view's session: method, params, what its reply means.
type Queued = (&'static str, Value, Option<Action>);

const CAPTURE: &str = "Page.captureScreenshot";

const METRICS: &str = "Emulation.setDeviceMetricsOverride";

/// The view's own size (`visible_size`).
const VISIBLE: &str = "Emulation.setVisibleSize";

const NAVIGATE: &str = "Page.navigate";

/// How a view's command waits for the screenshot of the view in flight.
/// Chrome takes each screenshot under device emulation of its own: it
/// saves the view's emulation and size as it finds them, sets the
/// screenshot's, and puts the saved ones back when the screenshot ends,
/// with nothing that keeps two screenshots apart. So a view has one
/// screenshot in flight at a time (a second one would save the first one's
/// emulation), and its device metrics and size change only between
/// screenshots (one set meanwhile would be undone by that end). Input
/// waits only behind such a change or screenshot, to stay in order with
/// it: the screenshot's emulation is the view's own (`metrics`), so input
/// during a screenshot lands where it is sent. The wheel factor of a
/// metrics change stays behind that change, in order with the input around
/// it. A load waits too: a navigation ends a
/// screenshot in flight without an answer, and all that waits for that
/// answer would wait for good. Scripts never wait.
enum Wait {
    /// A screenshot, a metrics change or a load: waits while a screenshot
    /// is in flight.
    Shot,
    /// Input: waits while anything waits.
    Behind,
    Never,
}

fn wait_of(q: &Queued) -> Wait {
    let method = q.0;
    if method == CAPTURE || method == METRICS || method == VISIBLE || method == NAVIGATE {
        Wait::Shot
    } else if method.starts_with("Input.") || matches!(q.2, Some(Action::Scales)) {
        Wait::Behind
    } else {
        Wait::Never
    }
}

impl CView {
    /// The session a command for the view goes to now: once the session
    /// exists and has answered its whole setup; before, commands queue.
    fn ready(&self) -> Option<&str> {
        self.session.as_deref().filter(|_| self.setup_left == 0)
    }

    /// The view's target is attached as `session`, and `setup` commands
    /// are about to go on it.
    fn claimed(&mut self, session: String, setup: usize) {
        self.session = Some(session);
        self.setup_left = setup;
    }

    /// A setup command answered: once it was the last, the queued
    /// commands, in order (empty otherwise).
    fn setup_answered(&mut self) -> Vec<Queued> {
        if self.setup_left == 0 {
            return Vec::new();
        }
        self.setup_left -= 1;
        if self.setup_left > 0 {
            return Vec::new();
        }
        std::mem::take(&mut self.queued)
    }

    /// A command for the ready session: it goes now (returned), or waits
    /// for the screenshot in flight ([`Wait`]). A screenshot that goes is
    /// the one in flight. Something waits only while a screenshot is in
    /// flight.
    fn admit(&mut self, q: Queued) -> Option<Queued> {
        let waits = match wait_of(&q) {
            Wait::Shot => self.shot || !self.after_shot.is_empty(),
            Wait::Behind => !self.after_shot.is_empty(),
            Wait::Never => false,
        };
        if waits {
            self.after_shot.push_back(q);
            return None;
        }
        if q.0 == CAPTURE {
            self.shot = true;
        }
        Some(q)
    }

    /// The screenshot in flight was answered (Chrome restored the view's
    /// emulation first): the commands that waited for it go, in order, up
    /// to and with the next screenshot.
    fn shot_answered(&mut self) -> Vec<Queued> {
        self.shot = false;
        let mut go = Vec::new();
        while let Some(q) = self.after_shot.pop_front() {
            let capture = q.0 == CAPTURE;
            go.push(q);
            if capture {
                self.shot = true;
                break;
            }
        }
        go
    }
}

/// The browser context of the pages without the network, made once per
/// Chrome (`offline_context_params`). Nothing waits for it: a page that
/// comes first waits here, without a target, so it never runs outside it.
#[derive(Default)]
struct Offline {
    id: Option<String>,
    /// Chrome made no context, and why: no such page runs in this Chrome.
    refused: Option<String>,
    /// Views whose page is made once the context is there.
    waiting: Vec<ViewId>,
}

#[derive(Default)]
struct State {
    offline: Offline,
    views: HashMap<ViewId, CView>,
    sessions: HashMap<String, ViewId>,
    targets: HashMap<String, ViewId>,
    /// Page targets attached automatically and not claimed by a view yet
    /// (a view's own, whose `createTarget` answer is still to come, or the
    /// tab Chrome starts with): target id to session.
    attached: HashMap<String, String>,
    /// Targets closed by this engine.
    closing: HashSet<String>,
    /// Windows pages opened, by session, until they are gone.
    popups: HashMap<String, String>,
    /// Frames of a view in processes of their own (cross-site iframes),
    /// by session: the page script there only acknowledges input.
    frames: HashMap<String, ViewId>,
    pending: HashMap<u64, Action>,
    next_load: u64,
    /// Answers to `Action::Wait` commands, by command id.
    waited: HashMap<u64, Result<Value, String>>,
    /// Chrome's output ended, and why.
    ended: Option<String>,
    shutting_down: bool,
}

/// A screenshot to decode: the whole viewport, expected within a pixel of
/// `vw` x `vh` each way, and the clip `rect` (CSS pixels) to cut out of it
/// at `scale`.
struct Shot {
    view: ViewId,
    token: u64,
    vw: u32,
    vh: u32,
    rect: [f64; 4],
    scale: f64,
    data: String,
}

struct Shared {
    st: Mutex<State>,
    cv: Condvar,
    /// Wakes the input timer: a queue changed.
    iq: Condvar,
    tx: HostTx,
    /// The page script of every view (the transport prelude, then the
    /// shared bootstrap).
    script: String,
    /// This Chrome's real device scale.
    real: f64,
    /// [`ChromeTests::pad`].
    pad: u32,
    decode: Mutex<Option<mpsc::Sender<Shot>>>,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.st.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// Send a browser command and wait for its answer, at most `wait` (never
/// on the reader thread, which delivers the answer).
fn call(sh: &Shared, pipe: &Pipe, method: &'static str, params: Value, wait: Duration) -> Result<Value, String> {
    let end = Instant::now() + wait;
    let mut st = sh.lock();
    let id = pipe.id();
    st.pending.insert(id, Action::Wait);
    if !pipe.send(id, method, params, None) {
        st.pending.remove(&id);
        return Err("Chrome's pipe is closed".into());
    }
    loop {
        if let Some(r) = st.waited.remove(&id) {
            return r;
        }
        if let Some(why) = &st.ended {
            return Err(format!("Chrome ended: {why}"));
        }
        let left = end.saturating_duration_since(Instant::now());
        if left.is_zero() {
            st.pending.remove(&id);
            return Err(format!("Chrome did not answer {method} within {:.1} s", wait.as_secs_f64()));
        }
        st = sh.cv.wait_timeout(st, left).unwrap_or_else(|e| e.into_inner()).0;
    }
}

/// Release the view's input commands that may go now.
fn pump_input(pipe: &Pipe, st: &mut State, view: ViewId) {
    let now = Instant::now();
    loop {
        let (next, hits) = match st.views.get_mut(&view) {
            Some(v) => {
                let before = v.input.bound_hits();
                (v.input.next(now), v.input.bound_hits() - before)
            }
            None => return,
        };
        if hits > 0 {
            log!(Level::Info, "view {view}: the page did not acknowledge its input within 1000 ms; sending on");
        }
        match next {
            Some((FOCUS, params)) => {
                let Some(v) = st.views.get_mut(&view) else { return };
                if v.focus.inputs_out > 0 {
                    v.focus.held.push(params);
                } else {
                    focus_cmds(pipe, st, view, params);
                }
            }
            Some((method, params)) => {
                if let Some(v) = st.views.get_mut(&view) {
                    v.focus.inputs_out += 1;
                }
                view_cmd(pipe, st, view, method, params, Some(Action::Input(view)));
            }
            None => return,
        }
    }
}

/// A live view's focus change (`{ "on": bool }`) to its page: its script
/// for new documents, then the change in the page's frames, which the page
/// acknowledges (`iack`).
fn focus_cmds(pipe: &Pipe, st: &mut State, view: ViewId, p: Value) {
    let on = p["on"] == true;
    let Some(v) = st.views.get_mut(&view) else { return };
    v.focus.on = on;
    match (on, std::mem::take(&mut v.focus.script)) {
        (true, FocusScript::Added(id)) => {
            view_cmd(pipe, st, view, "Page.removeScriptToEvaluateOnNewDocument", json!({ "identifier": id }), None);
        }
        (false, FocusScript::None) => {
            v.focus.script = FocusScript::Adding;
            view_cmd(pipe, st, view, "Page.addScriptToEvaluateOnNewDocument", json!({ "source": FOCUS_OFF }), Some(Action::FocusScript(view)));
        }
        // Being added: its answer sees `on` (Action::FocusScript).
        (_, kept) => v.focus.script = kept,
    }
    let expr = format!("window.jupynvim && jupynvim._focus({on})");
    view_cmd(pipe, st, view, "Runtime.evaluate", json!({ "expression": expr, "awaitPromise": false }), None);
}

/// The input queues' waits: whatever the page leaves unacknowledged goes
/// on once its bound passed. Ends when the engine shuts down.
fn input_timer(sh: Arc<Shared>, pipe: Arc<Pipe>) {
    let mut st = sh.lock();
    loop {
        if st.shutting_down || st.ended.is_some() {
            return;
        }
        let now = Instant::now();
        let due: Vec<ViewId> = st.views.iter().filter(|(_, v)| v.input.deadline().is_some_and(|t| t <= now)).map(|(&id, _)| id).collect();
        for view in due {
            pump_input(&pipe, &mut st, view);
        }
        let next = st.views.values().filter_map(|v| v.input.deadline()).min();
        let wait = next.map_or(Duration::from_secs(1), |t| t.saturating_duration_since(Instant::now()).max(Duration::from_millis(1)));
        st = sh.iq.wait_timeout(st, wait).unwrap_or_else(|e| e.into_inner()).0;
    }
}

/// The `Target.createTarget` parameters of a view's page: a window of its
/// own. Chrome draws only the active tab of a window, and on Linux never
/// answers a screenshot of an unchanged page in a tab that is not.
///
/// `ctx`: the browser context it lives in, the default one when `None`.
fn create_target_params(ctx: Option<&str>) -> Value {
    let mut v = json!({ "url": "about:blank", "newWindow": true });
    if let Some(c) = ctx {
        v["browserContextId"] = json!(c);
    }
    v
}

/// The `Target.createBrowserContext` parameters of the pages without the
/// network: a proxy that goes nowhere, for loopback addresses too. The
/// network stack itself then refuses whatever such a page opens, whoever
/// asks: `Fetch` never sees a WebSocket or a shared worker's requests.
fn offline_context_params() -> Value {
    json!({ "proxyServer": "http://127.0.0.1:1", "proxyBypassList": "<-loopback>" })
}

/// UDP never goes through a context's proxy, so a page without the network
/// has no peer connections, which would send it: gone before any of its
/// scripts, in every frame.
const NO_PEER_CONNECTIONS: &str = "delete window.RTCPeerConnection;delete window.webkitRTCPeerConnection;";

/// The script of a view's page and frames.
fn view_script(script: &str, network: bool) -> String {
    if network {
        script.to_string()
    } else {
        format!("{NO_PEER_CONNECTIONS}{script}")
    }
}

/// Why a page without the network cannot run in this Chrome.
fn offline_refused(why: &str) -> String {
    format!("Chrome could not keep the page off the network: {why}")
}

/// Send a command whose reply means `action` (or nothing).
fn cmd(pipe: &Pipe, st: &mut State, method: &'static str, params: Value, session: Option<&str>, action: Option<Action>) -> bool {
    let id = pipe.id();
    if let Some(a) = action {
        st.pending.insert(id, a);
    }
    let ok = pipe.send(id, method, params, session);
    if !ok {
        st.pending.remove(&id);
    }
    ok
}

/// Send a command on a view's session, or queue it until the session
/// exists and has answered its setup (`CView::ready`). A view that is gone
/// drops it.
fn view_cmd(pipe: &Pipe, st: &mut State, view: ViewId, method: &'static str, params: Value, action: Option<Action>) {
    if let Some((s, (method, params, action))) = route(st, view, (method, params, action)) {
        cmd(pipe, st, method, params, Some(&s), action);
    }
}

/// Where a command for a view goes: to its ready session now (returned,
/// with the session), behind the screenshot in flight (`CView::admit`), or
/// queued until the session has answered its setup. A view that is gone
/// drops it.
fn route(st: &mut State, view: ViewId, q: Queued) -> Option<(String, Queued)> {
    let v = st.views.get_mut(&view)?;
    match v.ready().map(str::to_string) {
        Some(s) => v.admit(q).map(|q| (s, q)),
        None => {
            v.queued.push(q);
            None
        }
    }
}

/// The device metrics of a view's spec in a Chrome of real scale `real`
/// (the viewport in whole CSS pixels, rounded up so the view's width always
/// fits).
///
/// At the real scale the emulation is for size alone (`deviceScaleFactor`
/// 0, the screen's): positions, deltas, the scroll a wheel makes and
/// screenshots are Chrome's own, and a screenshot changes nothing.
///
/// At another scale (a live view whose scale changed) the view is emulated
/// at its scale: `scale` (the view drawn that many times its size on this
/// screen) is what Chrome sets for each screenshot of a view whose scale is
/// not the screen's, and puts back afterwards (`CaptureScreenshot` in
/// Chrome's `page_handler.cc`). Set for good, every screenshot finds the
/// emulation it wants and changes nothing. With the view drawn at the
/// screen's scale between screenshots instead (measured, Chrome 156, macOS
/// and Linux, scale 2): a screenshot that overlapped another one was drawn
/// at that scale; input the page handled while a screenshot's emulation was
/// in place (Chrome handles input before the message that restores it)
/// landed at half its position, even when sent after the screenshot's
/// answer; and every screenshot drew the page again at the other scale.
/// Mouse positions are then in the scaled view's pixels (`Proc::mouse`),
/// and a wheel's DOM deltas differ from the ones sent by [`wheel_factor`],
/// until the next load moves the view. The view itself is sized as drawn
/// ([`visible_size`], so Chrome is told not to size it): Chrome sizes it
/// to `width` x `height`, `scale` times smaller than the view it draws,
/// and a wheel the compositor got beyond that size scrolled nothing, its
/// DOM event still dispatched, save while a screenshot had the view sized
/// whole (measured, Chrome 158, a view moved from 0.5 to 2: a wheel
/// scrolled only where its dispatched position, four times the CSS one,
/// was within 200 x 200).
///
/// Under either emulation the page's viewport is Chrome's own, which at a
/// fractional real scale can be a pixel larger than the view: the page
/// reports the one it has once Chrome answered this (`Proc::paint`).
///
/// `pad` ([`ChromeTests::pad`], tests only) CSS pixels more on each side.
fn metrics(spec: &ViewSpec, real: f64, pad: u32) -> Value {
    let pad = i64::from(pad);
    let (w, h) = (spec.css_width.ceil().max(1.0) as i64 + pad, spec.css_height.ceil().max(1.0) as i64 + pad);
    if spec.scale == real {
        json!({ "width": w, "height": h, "deviceScaleFactor": 0, "scale": 1, "mobile": false })
    } else {
        json!({ "width": w, "height": h, "deviceScaleFactor": spec.scale, "scale": spec.scale / real, "mobile": false, "dontSetVisibleSize": true })
    }
}

/// The `Emulation.setVisibleSize` of a view at a scale other than its
/// Chrome's real scale `real` (none at the real scale, where Chrome sizes
/// the view to the metrics' own size): the view as drawn, the metrics'
/// size times their `scale`, in f32 and rounded down as Chrome sizes the
/// view for each screenshot (`ScaleToFlooredSize`), so that a screenshot
/// changes its size no more than its emulation (see [`metrics`]).
fn visible_size(spec: &ViewSpec, real: f64, pad: u32) -> Option<Value> {
    if spec.scale == real {
        return None;
    }
    let k = spec.scale as f32 / real as f32;
    let side = |css: f64| ((css.ceil().max(1.0) as f32 + pad as f32) * k).floor() as i64;
    Some(json!({ "width": side(spec.css_width), "height": side(spec.css_height) }))
}

/// What makes the DOM deltas of a view of scale `s` in a Chrome of real
/// scale `r` the CSS pixels sent: Chrome's are those times `(r / s)^2`
/// (measured at six pairs, Chrome 156), a constant, so an event that stands
/// for several wheels stays exact.
fn wheel_factor(s: f64, r: f64) -> f64 {
    (s / r) * (s / r)
}

/// A view goes from the state: its `CView`, with every command that waits
/// in it (`queued`, `after_shot`, `after_metrics`: a page `_painted` there
/// is never sent).
fn forget(st: &mut State, view: ViewId) -> Option<CView> {
    let v = st.views.remove(&view)?;
    st.offline.waiting.retain(|w| *w != view);
    st.frames.retain(|_, f| *f != view);
    if let Some(s) = &v.session {
        st.sessions.remove(s);
    }
    if let Some(t) = &v.target {
        st.targets.remove(t);
    }
    Some(v)
}

/// A view leaves this Chrome for another, with every screenshot of it, in
/// flight or waiting: the target to close, and the tokens of those
/// screenshots, which nothing answers now.
fn leave(st: &mut State, view: ViewId) -> (Option<String>, Vec<u64>) {
    let mut tokens = Vec::new();
    let mut take = |a: &Action| match a {
        Action::Shot { view: v, token, .. } if *v == view => {
            tokens.push(*token);
            true
        }
        _ => false,
    };
    st.pending.retain(|_, a| !take(a));
    let v = forget(st, view);
    for q in v.iter().flat_map(|v| v.after_shot.iter().chain(&v.queued)) {
        if let Some(a) = &q.2 {
            take(a);
        }
    }
    (v.and_then(|v| v.target), tokens)
}

/// One Chrome: a process, its session with this helper, its profile and
/// its real device scale.
struct Proc {
    /// This engine's number for it: its dirs are `chrome` and `home` for
    /// 0, `chrome-<id>` and `home-<id>` for the others.
    id: u32,
    real: f64,
    sh: Arc<Shared>,
    pipe: Arc<Pipe>,
    path: PathBuf,
    /// The profile and the home Chrome runs with.
    profile: PathBuf,
    home: Option<PathBuf>,
    /// The guard and the write end of its pipe (a byte releases it).
    guard: Option<(std::process::Child, std::os::fd::OwnedFd)>,
    down: bool,
}

pub struct ChromeEngine {
    tx: HostTx,
    exe: PathBuf,
    sandbox: bool,
    tests: ChromeTests,
    version: String,
    /// The first Chrome took the target filter.
    filter: bool,
    procs: Vec<Proc>,
    /// The Chrome of each view, by `Proc::id`.
    home_of: HashMap<ViewId, u32>,
    next: u32,
    /// Chromes that lost their last view, closing on threads of their own.
    retiring: Vec<JoinHandle<()>>,
}

/// How long `shutdown` waits for Chrome's crash handler to end by itself
/// once Chrome's process group is gone (it ends within milliseconds of
/// Chrome, measured; seconds on a busy machine).
const HANDLER_END: Duration = Duration::from_millis(700);
/// How long `shutdown` waits for it to go after its SIGKILL, past that.
const HANDLER_WAIT: Duration = Duration::from_millis(300);

/// Wait for Chrome's crash handler to end, the one process of a Chrome
/// outside its process group: Chrome starts it in a process group of its
/// own (so the group's SIGKILL misses it; launchd adopts it), with its
/// database under `home`'s `Library`, and it ends by itself once its last
/// client is gone, every process of this Chrome. So its end is the one
/// sign that nothing of this Chrome still runs, and the home goes only
/// after it: on a GitHub macOS runner a home removed while the handler
/// still ran was left (the removal met a file made behind it), and one
/// removed right after the handler got SIGKILL came back after the helper
/// was gone (its `Library/Application Support/Google/Chrome`, and with it
/// the helper's whole temp dir). A handler still running `HANDLER_END`
/// after Chrome's group is gone gets SIGKILL (no crash report): it is this
/// Chrome's alone (its arguments name this home; each Chrome has its own),
/// and a pid is ended only while it still runs the process found (its
/// start time unchanged).
fn end_crash_handler(home: &Path) {
    let lib = home.join("Library");
    let found: Vec<(i32, u64)> = crate::procs_naming(&lib).into_iter().filter_map(|p| crate::proc_stat(p).map(|s| (p, s.start))).collect();
    if found.is_empty() {
        return;
    }
    let same = |&(p, start): &(i32, u64)| crate::proc_stat(p).is_some_and(|s| s.start == start);
    let pids = || found.iter().map(|h| h.0).collect::<Vec<_>>();
    let t = Instant::now();
    while found.iter().any(same) && t.elapsed() < HANDLER_END {
        std::thread::sleep(Duration::from_millis(2));
    }
    if !found.iter().any(same) {
        log!(Level::Debug, "Chrome's crash handler {:?} ended by itself in {:.1} ms", pids(), t.elapsed().as_secs_f64() * 1000.0);
        return;
    }
    for h in found.iter().filter(|h| same(h)) {
        // SAFETY: one positive pid that names this Chrome's home and still
        // has the start time read with it.
        unsafe { libc::kill(h.0, libc::SIGKILL) };
    }
    let k = Instant::now();
    while found.iter().any(same) {
        if k.elapsed() >= HANDLER_WAIT {
            log!(Level::Warn, "Chrome's crash handler {:?} still runs {} ms after SIGKILL", pids(), HANDLER_WAIT.as_millis());
            return;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    log!(Level::Info, "Chrome's crash handler {:?} still ran {} ms after Chrome; ended it", pids(), HANDLER_END.as_millis());
}

/// Remove `d` and everything under it, again (at most four times, 5 ms
/// apart) when the removal meets an entry made behind it; what is left of
/// it then is logged.
fn remove_tree(d: &Path) {
    let mut last = None;
    for attempt in 0..5 {
        if attempt > 0 {
            std::thread::sleep(Duration::from_millis(5));
        }
        match std::fs::remove_dir_all(d) {
            Ok(()) => return,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
            Err(e) => last = Some(e),
        }
    }
    let left: Vec<String> = walk_names(d, 3).into_iter().take(20).collect();
    log!(Level::Warn, "cannot remove Chrome's {}: {}; left: {left:?}", d.display(), last.map(|e| e.to_string()).unwrap_or_default());
}

/// The paths under `d`, `depth` levels down at most, relative to it.
fn walk_names(d: &Path, depth: usize) -> Vec<String> {
    let mut out = Vec::new();
    let Ok(rd) = std::fs::read_dir(d) else { return out };
    for e in rd.flatten() {
        let p = e.path();
        out.push(p.strip_prefix(d).map(|r| r.display().to_string()).unwrap_or_default());
        if depth > 1 && e.file_type().is_ok_and(|t| t.is_dir()) {
            out.extend(walk_names(&p, depth - 1).into_iter().map(|n| format!("{}/{n}", e.file_name().to_string_lossy())));
        }
    }
    out
}

/// Start the guard of Chrome's process group `pgid` (see the module
/// comment): `<this executable> --guard <pgid>` reading a pipe from this
/// helper on its stdin.
fn start_guard(pgid: i32) -> std::io::Result<(std::process::Child, std::os::fd::OwnedFd)> {
    let (r, w) = cdp::pipe_cloexec()?;
    let exe = std::env::current_exe()?;
    let child = std::process::Command::new(exe)
        .arg("--guard")
        .arg(pgid.to_string())
        .stdin(std::process::Stdio::from(r))
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::inherit())
        .spawn()?;
    Ok((child, w))
}

/// What attaches every page target, paused before it runs (`filter`:
/// nothing but pages).
fn auto_attach(filter: bool) -> Value {
    let mut v = json!({ "autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true });
    if filter {
        v["filter"] = json!([{ "type": "page" }]);
    }
    v
}

/// The browser-wide setup that nothing waits for.
fn browser_setup(pipe: &Pipe, st: &mut State) {
    // First, so a page without the network waits for it the least.
    cmd(pipe, st, "Target.createBrowserContext", offline_context_params(), None, Some(Action::Offline));
    // Nothing a page does may write a download anywhere.
    cmd(pipe, st, "Browser.setDownloadBehavior", json!({ "behavior": "deny" }), None, Some(Action::Setup("downloads")));
    // A view that allows the network reaches local addresses too, as in
    // WebKit (Chrome would refuse them from a page of a public origin).
    // The permission's name has changed across Chrome versions; each
    // one this Chrome does not know is refused, which is harmless.
    for name in ["local-network-access", "local-network", "loopback-network"] {
        cmd(pipe, st, "Browser.setPermission", json!({ "permission": { "name": name }, "setting": "granted" }), None, None);
    }
}

impl Proc {
    /// Start a Chrome at `exe` with real scale `real`; nothing waits for
    /// it. `sandbox` false runs it without its sandbox.
    fn spawn(tx: HostTx, exe: &Path, sandbox: bool, real: f64, id: u32, tests: &ChromeTests) -> Result<Proc, String> {
        let t = Instant::now();
        let tmp = super::tmpdir().ok_or("the helper has no temp dir for Chrome's profile")?;
        let dir = |name: &str| if id == 0 { name.to_string() } else { format!("{name}-{id}") };
        let profile = tmp.join(dir("chrome"));
        seed_profile(&profile).map_err(|e| format!("cannot prepare Chrome's profile {}: {e}", profile.display()))?;
        let mut env: Vec<(OsString, OsString)> = Vec::new();
        let home = if cfg!(any(target_os = "macos", target_os = "linux")) {
            let h = tmp.join(dir("home"));
            std::fs::create_dir(&h).map_err(|e| format!("cannot make Chrome's home {}: {e}", h.display()))?;
            // Only this user may look inside.
            let _ = std::fs::set_permissions(&h, std::os::unix::fs::PermissionsExt::from_mode(0o700));
            if cfg!(target_os = "macos") {
                env.push(("CFFIXED_USER_HOME".into(), h.clone().into_os_string()));
            } else {
                env.push(("HOME".into(), h.clone().into_os_string()));
                env.push(("XDG_CONFIG_HOME".into(), h.join(".config").into_os_string()));
                env.push(("XDG_CACHE_HOME".into(), h.join(".cache").into_os_string()));
                env.push(("XDG_DATA_HOME".into(), h.join(".local/share").into_os_string()));
            }
            Some(h)
        } else {
            None
        };
        let mut args: Vec<String> = FLAGS.iter().map(|s| s.to_string()).collect();
        args.push(format!("--force-device-scale-factor={real}"));
        if !sandbox {
            args.push("--no-sandbox".into());
        }
        args.push(format!("--user-data-dir={}", profile.display()));
        if let Some(prefix) = &tests.net_log {
            args.push(format!("--log-net-log={}-{id}.json", prefix.display()));
            args.push("--net-log-capture-mode=Default".into());
        }
        args.push("about:blank".into());
        let sh = Arc::new(Shared {
            st: Mutex::new(State::default()),
            cv: Condvar::new(),
            iq: Condvar::new(),
            tx,
            // One frame after the resize: a screenshot from the surface
            // forces a redraw of the page as it is and copies that frame;
            // the page keeps a live view's focus (`PageFocus`).
            script: format!("window.__jnvFocusPage = true;\n{}", super::page_script_ack(TRANSPORT, 1)),
            real,
            pad: tests.pad,
            decode: Mutex::new(None),
        });
        let (dtx, drx) = mpsc::channel::<Shot>();
        *sh.decode.lock().unwrap_or_else(|e| e.into_inner()) = Some(dtx);
        let dsh = sh.clone();
        std::thread::Builder::new()
            .name("jnv-cdp-png".into())
            .spawn(move || decoder(dsh, drx))
            .map_err(|e| format!("cannot start the screenshot decoder: {e}"))?;
        let hsh = sh.clone();
        let handler: cdp::Handler = Box::new(move |pipe, ev| on_event(&hsh, pipe, ev));
        let pipe = match Pipe::spawn(exe, &args, &env, handler) {
            Ok(p) => p,
            Err(e) => {
                // The decoder ends with its channel.
                sh.decode.lock().unwrap_or_else(|e| e.into_inner()).take();
                return Err(format!("cannot start {}: {e}", exe.display()));
            }
        };
        {
            let (tsh, tpipe) = (sh.clone(), pipe.clone());
            if let Err(e) = std::thread::Builder::new().name("jnv-cdp-iq".into()).spawn(move || input_timer(tsh, tpipe)) {
                log!(Level::Warn, "cannot start the input timer ({e}): unacknowledged input waits for the next one");
            }
        }
        let guard = match start_guard(pipe.pid) {
            Ok(g) => Some(g),
            Err(e) => {
                log!(Level::Warn, "cannot start Chrome's guard ({e}); Chrome then outlives a killed helper until it notices");
                None
            }
        };
        log!(Level::Info, "Chrome started at scale {real} in {:.1} ms (pid {})", t.elapsed().as_secs_f64() * 1000.0, pipe.pid);
        Ok(Proc { id, real, sh, pipe, path: exe.to_path_buf(), profile, home, guard, down: false })
    }

    fn call(&self, method: &'static str, params: Value, wait: Duration) -> Result<Value, String> {
        call(&self.sh, &self.pipe, method, params, wait)
    }

    /// The browser-wide setup of the first Chrome, waiting for its first
    /// answer: its version, and whether it took the target filter.
    fn start(&self) -> Result<(String, bool), String> {
        self.start_within(START_WAIT, START_CAP)
    }

    /// [`Proc::start`] with its waits given: `wait` for the first answer,
    /// `cap` in all while the process still runs.
    fn start_within(&self, wait: Duration, cap: Duration) -> Result<(String, bool), String> {
        let t0 = Instant::now();
        let v = match self.call("Browser.getVersion", json!({}), wait) {
            Ok(v) => v,
            // SAFETY: signal 0 to Chrome's own pid only asks whether it runs.
            Err(e) if e.starts_with("Chrome did not answer") && unsafe { libc::kill(self.pipe.pid, 0) } == 0 => {
                log!(Level::Info, "Chrome (pid {}) has not answered in {:.1} s and still runs; waiting up to {:.0} s in all",
                    self.pipe.pid, t0.elapsed().as_secs_f64(), cap.as_secs_f64());
                let rest = cap.saturating_sub(t0.elapsed()).max(Duration::from_millis(100));
                self.call("Browser.getVersion", json!({}), rest)
                    .map_err(|e2| format!("{e2} (no answer in {:.1} s while it ran)", t0.elapsed().as_secs_f64()))?
            }
            Err(e) => return Err(e),
        };
        let end = Instant::now() + wait;
        let version = v["product"].as_str().ok_or("Chrome's version answer has no product")?.to_string();
        // Every page target is attached and paused before it runs: a
        // view's own is set up first, a window a page opened is closed.
        // A Chrome without the target filter attaches other kinds too,
        // which are let go at once (`on_cdp_event`).
        let left = || end.saturating_duration_since(Instant::now()).max(Duration::from_millis(500));
        let mut filter = true;
        if let Err(e) = self.call("Target.setAutoAttach", auto_attach(true), left()) {
            log!(Level::Info, "Chrome refused the target filter ({e}); attaching every kind");
            filter = false;
            self.call("Target.setAutoAttach", auto_attach(false), left()).map_err(|e| format!("Chrome refused to attach its pages: {e}"))?;
        }
        browser_setup(&self.pipe, &mut self.sh.lock());
        Ok((version, filter))
    }

    /// The same setup of a later Chrome, of the same build (`filter` as
    /// the first took it). Nothing waits: Chrome reads its commands in
    /// order once it runs, and what the engine sends next comes behind
    /// them.
    fn setup(&self, filter: bool) {
        let mut st = self.sh.lock();
        cmd(&self.pipe, &mut st, "Target.setAutoAttach", auto_attach(filter), None, Some(Action::Setup("attach")));
        browser_setup(&self.pipe, &mut st);
    }

    /// Queue one input command of `family` (`ack`: the page's
    /// acknowledgement of its DOM event, none for moves and text).
    fn input_cmd(&self, st: &mut State, view: ViewId, method: &'static str, params: Value, family: Family, ack: Option<Ack>) {
        if let Some(v) = st.views.get_mut(&view) {
            v.input.push((method, params), family, ack);
        }
    }

    fn mouse(&self, st: &mut State, view: ViewId, ty: &str, ev: &InputEvent, button: &str, buttons: u8, clicks: u8) {
        // At the real scale, CSS pixels; at another, in the view's scaled
        // pixels (`metrics`). A wheel's deltas stay in CSS pixels (it
        // scrolls by them as sent).
        let k = st.views.get(&view).map_or(1.0, |v| v.spec.scale / self.real);
        let p = json!({
            "type": ty,
            "x": ev.x * k,
            "y": ev.y * k,
            "button": button,
            "buttons": buttons,
            "clickCount": clicks,
            "modifiers": cdp_mods(ev.mods),
            "deltaX": ev.dx,
            "deltaY": ev.dy,
            "pointerType": "mouse",
        });
        // Chrome keeps mouse and key events in order; only a wheel's DOM
        // event comes late, so only a wheel is waited for.
        let (family, ack) = match ty {
            "mouseWheel" => (Family::Wheel, Some(Ack::Wheel)),
            _ => (Family::Mouse, None),
        };
        self.input_cmd(st, view, "Input.dispatchMouseEvent", p, family, ack);
    }

    fn key(&self, st: &mut State, view: ViewId, down: bool, k: &KeyDesc, mods: u8) {
        let p = key_params(down, k, mods, cfg!(target_os = "macos"));
        self.input_cmd(st, view, "Input.dispatchKeyEvent", p, Family::Key, None);
    }
}

/// One key event as `Input.dispatchKeyEvent` takes it. A press that types
/// text is a `keyDown` with its text, any other a `rawKeyDown`. On macOS
/// (`mac`) a press that types nothing carries [`MAC_NO_TEXT`] for its
/// characters: Chrome there makes a system key event of each press and,
/// when the page leaves it unhandled, offers it to its own menus. A press
/// without characters runs "About Google Chrome" (the first menu item
/// with no shortcut), which opens Chrome's About page in a tab of its
/// own; that page looks for an update and, with Google Chrome, starts
/// Google's updater. With a character no menu has, a forwarded key runs
/// no command of Chrome's own, whatever its modifiers. The page reads a
/// press by `key`, `code` and the modifiers, never by these characters.
///
/// Nor does a key on macOS carry `nativeVirtualKeyCode`: with it Chrome
/// makes that system key event, and one that neither the page nor a menu
/// takes ends as the system's alert sound, a beep for every key the page
/// has no use for. Without it Chrome keeps the event to the page, which
/// reads the same press.
fn key_params(down: bool, k: &KeyDesc, mods: u8, mac: bool) -> Value {
    let mut p = json!({
        "type": if !down { "keyUp" } else if k.text.is_empty() { "rawKeyDown" } else { "keyDown" },
        "key": k.key,
        "code": k.code,
        "windowsVirtualKeyCode": k.vk,
        "modifiers": cdp_mods(mods),
    });
    if !mac {
        p["nativeVirtualKeyCode"] = json!(k.vk);
    }
    if down {
        let text = if !k.text.is_empty() {
            k.text.as_str()
        } else if mac {
            MAC_NO_TEXT
        } else {
            ""
        };
        if !text.is_empty() {
            p["text"] = json!(text);
            p["unmodifiedText"] = json!(text);
        }
    }
    p
}

/// The characters of a key press that types nothing, on macOS: U+F8FF, a
/// private-use character that no menu has for a shortcut.
const MAC_NO_TEXT: &str = "\u{f8ff}";

// ----- the reader thread -----

/// The fields of an incoming event worth a debug line (for loads, targets
/// and requests); every other event logs its method only.
fn logged_fields(method: &str) -> &'static [&'static str] {
    match method {
        "Page.lifecycleEvent" => &["name", "loaderId", "frameId"],
        "Page.frameNavigated" => &["frame.id", "frame.parentId", "frame.loaderId", "frame.url"],
        "Page.frameStartedNavigating" => &["frameId", "loaderId", "navigationType", "url"],
        "Page.frameStartedLoading" | "Page.frameStoppedLoading" | "Page.frameDetached" => &["frameId"],
        "Page.navigatedWithinDocument" => &["frameId", "url"],
        "Fetch.requestPaused" => &["resourceType", "frameId", "responseStatusCode", "request.url"],
        "Target.attachedToTarget" => &["sessionId", "targetInfo.targetId", "targetInfo.type", "targetInfo.openerId", "waitingForDebugger"],
        "Target.detachedFromTarget" => &["sessionId", "targetId"],
        "Inspector.detached" => &["reason"],
        "Runtime.bindingCalled" => &["name"],
        _ => &[],
    }
}

/// The first `n` bytes of `s` (on a character boundary).
fn clip(s: &str, n: usize) -> &str {
    let mut end = s.len().min(n);
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// The debug line of a message from Chrome (`cdp < ...`, as `cdp >` is a
/// command's): a reply's id, error and the ids it names (never its data:
/// a screenshot is megabytes), an event's method and the fields
/// `logged_fields` names, each cut to 200 bytes. Without these lines a
/// load that never completes leaves no trace.
fn incoming_line(m: &Incoming) -> Option<String> {
    use std::fmt::Write as _;
    let mut line = String::with_capacity(128);
    match (m.id, m.method.as_deref()) {
        (Some(id), _) => {
            let _ = write!(line, "reply {id}");
            if let Some(e) = &m.error {
                let _ = write!(line, " error {}", clip(e, 200));
            }
            for k in ["loaderId", "frameId", "targetId", "sessionId", "errorText"] {
                if let Some(v) = m.body[k].as_str() {
                    let _ = write!(line, " {k}={}", clip(v, 200));
                }
            }
        }
        (None, Some(method)) => {
            line.push_str(method);
            for path in logged_fields(method) {
                let v = path.split('.').fold(&m.body, |v, k| &v[k]);
                match v {
                    Value::Null => {}
                    Value::String(s) => {
                        let _ = write!(line, " {path}={}", clip(s, 200));
                    }
                    other => {
                        let _ = write!(line, " {path}={other}");
                    }
                }
            }
        }
        (None, None) => return None,
    }
    if let Some(s) = &m.session {
        let _ = write!(line, " [{}]", cdp::short(s));
    }
    Some(line)
}

fn on_event(sh: &Arc<Shared>, pipe: &Arc<Pipe>, ev: Event) {
    if let Event::Msg(m) = &ev {
        if crate::log::enabled(Level::Debug) {
            if let Some(line) = incoming_line(m) {
                log!(Level::Debug, "cdp < {line}");
            }
        }
    }
    match ev {
        Event::Msg(m) => match m.id {
            Some(id) => on_reply(sh, pipe, id, m),
            None => on_cdp_event(sh, pipe, m),
        },
        Event::End(why) => {
            let mut st = sh.lock();
            st.ended = Some(why.clone());
            let expected = st.shutting_down || pipe.closing();
            sh.cv.notify_all();
            drop(st);
            if expected {
                log!(Level::Debug, "Chrome's pipe closed: {why}");
                return;
            }
            let status = if pipe.wait_exit(Duration::from_millis(200)) { ", and it exited" } else { "" };
            sh.tx.event(EngineEvent::Fatal { reason: format!("Chrome ended: {why}{status}") });
        }
    }
}

fn on_reply(sh: &Arc<Shared>, pipe: &Arc<Pipe>, id: u64, m: Incoming) {
    let mut st = sh.lock();
    let Some(action) = st.pending.remove(&id) else {
        if let Some(e) = &m.error {
            log!(Level::Debug, "cdp < {id} failed: {e}");
        }
        return;
    };
    match action {
        Action::Wait => {
            st.waited.insert(id, match m.error {
                Some(e) => Err(e),
                None => Ok(m.body),
            });
            sh.cv.notify_all();
        }
        Action::Setup(what) => {
            if let Some(e) = &m.error {
                log!(Level::Warn, "Chrome refused the {what} setup: {e}");
            }
        }
        Action::Offline => {
            let waiting = std::mem::take(&mut st.offline.waiting);
            let Some(id) = m.body["browserContextId"].as_str().filter(|_| m.error.is_none()).map(str::to_string) else {
                let why = m.error.unwrap_or_else(|| "no context id".into());
                log!(Level::Warn, "Chrome made no context for pages without the network: {why}");
                let reason = offline_refused(&why);
                st.offline.refused = Some(why);
                drop(st);
                for view in waiting {
                    crash(sh, view, &reason);
                }
                return;
            };
            let params = json!({ "behavior": "deny", "browserContextId": id });
            cmd(pipe, &mut st, "Browser.setDownloadBehavior", params, None, Some(Action::Setup("downloads")));
            for view in waiting.into_iter().filter(|v| st.views.contains_key(v)).collect::<Vec<_>>() {
                cmd(pipe, &mut st, "Target.createTarget", create_target_params(Some(&id)), None, Some(Action::Created(view)));
            }
            st.offline.id = Some(id);
        }
        Action::ViewSetup { view, what } => {
            if let Some(e) = &m.error {
                log!(Level::Warn, "view {view}: Chrome refused the {what} setup: {e}");
            }
            let Some(v) = st.views.get_mut(&view) else { return };
            let queued = v.setup_answered();
            let go: Vec<Queued> = queued.into_iter().filter_map(|q| v.admit(q)).collect();
            let s = v.session.clone();
            for (method, params, action) in go {
                cmd(pipe, &mut st, method, params, s.as_deref(), action);
            }
        }
        Action::PopupRun(tid) => close_target(pipe, &mut st, &tid),
        Action::FrameBody { session, request, code, mut headers } => {
            let Some(body) = m.body["body"].as_str().filter(|_| m.error.is_none()) else {
                log!(Level::Warn, "no body of a frame's response ({}); the frame is not loaded", m.error.as_deref().unwrap_or("none"));
                cmd(pipe, &mut st, "Fetch.failRequest", json!({ "requestId": request, "errorReason": "BlockedByClient" }), Some(&session), None);
                return;
            };
            let body = if m.body["base64Encoded"] == true {
                body.to_string()
            } else {
                base64::engine::general_purpose::STANDARD.encode(body.as_bytes())
            };
            headers.push(json!({ "name": "Content-Security-Policy", "value": NO_SCRIPTS }));
            let params = json!({ "requestId": request, "responseCode": code, "responseHeaders": headers, "body": body });
            let action = Action::Respond { session: session.clone(), request: request.clone() };
            cmd(pipe, &mut st, "Fetch.fulfillRequest", params, Some(&session), Some(action));
        }
        Action::Respond { session, request } => {
            if let Some(e) = &m.error {
                log!(Level::Warn, "Chrome refused a frame's response with the script policy ({e}); the frame is not loaded");
                cmd(pipe, &mut st, "Fetch.failRequest", json!({ "requestId": request, "errorReason": "BlockedByClient" }), Some(&session), None);
            }
        }
        Action::Metrics { view, rescaled } => {
            if let Some(e) = &m.error {
                log!(Level::Warn, "view {view}: Chrome refused the resize setup: {e}");
            }
            let Some(v) = st.views.get_mut(&view) else { return };
            if rescaled {
                v.media_screen = !v.media_screen;
                let media = if v.media_screen { "screen" } else { "" };
                view_cmd(pipe, &mut st, view, "Emulation.setEmulatedMedia", json!({ "media": media }), None);
            }
            metrics_answered(pipe, &mut st, view);
        }
        Action::Scales => {
            if let Some(e) = &m.error {
                log!(Level::Warn, "Chrome refused a view's scales: {e}");
            }
        }
        Action::Input(view) => {
            let Some(v) = st.views.get_mut(&view) else { return };
            v.focus.inputs_out = v.focus.inputs_out.saturating_sub(1);
            if v.focus.inputs_out == 0 {
                for p in std::mem::take(&mut v.focus.held) {
                    focus_cmds(pipe, &mut st, view, p);
                }
            }
        }
        Action::FocusScript(view) => {
            let id = m.body["identifier"].as_str().filter(|_| m.error.is_none()).map(str::to_string);
            let Some(v) = st.views.get_mut(&view) else { return };
            match id {
                Some(id) if v.focus.on => {
                    v.focus.script = FocusScript::None;
                    view_cmd(pipe, &mut st, view, "Page.removeScriptToEvaluateOnNewDocument", json!({ "identifier": id }), None);
                }
                Some(id) => v.focus.script = FocusScript::Added(id),
                None => {
                    log!(Level::Warn, "view {view}: Chrome refused the script of a page without the focus: {}", m.error.unwrap_or_default());
                    v.focus.script = FocusScript::None;
                }
            }
        }
        Action::Created(view) => {
            let tid = m.body["targetId"].as_str().map(str::to_string);
            let Some(tid) = tid else {
                let why = m.error.unwrap_or_else(|| "no target id".into());
                log!(Level::Warn, "view {view}: Chrome could not make its page: {why}");
                drop(st);
                crash(sh, view, &format!("Chrome could not make the page: {why}"));
                return;
            };
            if !st.views.contains_key(&view) {
                // Destroyed before Chrome answered.
                close_target(pipe, &mut st, &tid);
                return;
            }
            st.targets.insert(tid.clone(), view);
            if let Some(v) = st.views.get_mut(&view) {
                v.target = Some(tid.clone());
            }
            if let Some(s) = st.attached.remove(&tid) {
                claim(sh, pipe, &mut st, view, s);
            }
        }
        Action::Navigate { view, load } => {
            let Some(v) = st.views.get_mut(&view) else { return };
            if v.load.gen != load || v.load.done {
                return;
            }
            let err = m.error.clone().or_else(|| m.body["errorText"].as_str().filter(|s| !s.is_empty()).map(str::to_string));
            if let Some(e) = err {
                v.load.done = true;
                v.doc_wanted = false;
                drop(st);
                sh.tx.event(EngineEvent::Loaded { view, ok: false, error: Some(format!("the document did not load: {e}")) });
                return;
            }
            let Some(loader) = m.body["loaderId"].as_str().filter(|l| !l.is_empty()) else {
                // The URL differs from the current one only in its
                // fragment: a same-document navigation, which loads
                // nothing. Reload, which asks for the document again and
                // is this load's navigation from now on.
                v.doc_wanted = true;
                v.load.reloading();
                let s = v.session.clone();
                cmd(pipe, &mut st, "Page.reload", json!({ "ignoreCache": true }), s.as_deref(), None);
                return;
            };
            v.load.navigated(loader);
            maybe_loaded(sh, st, view);
        }
        Action::Shot { view, token, vw, vh, rect, scale } => {
            if let Some(v) = st.views.get_mut(&view) {
                let go = v.shot_answered();
                let s = v.ready().map(str::to_string);
                for (method, params, action) in go {
                    cmd(pipe, &mut st, method, params, s.as_deref(), action);
                }
            }
            drop(st);
            let mut body = m.body;
            let data = match (&m.error, body.get_mut("data").map(Value::take)) {
                (None, Some(Value::String(s))) => s,
                (Some(e), _) => {
                    return sh.tx.event(EngineEvent::Snapshot { view, token, result: Err(format!("Chrome took no screenshot: {e}")) });
                }
                _ => {
                    return sh.tx.event(EngineEvent::Snapshot { view, token, result: Err("Chrome's screenshot has no data".into()) });
                }
            };
            let dec = sh.decode.lock().unwrap_or_else(|e| e.into_inner()).clone();
            match dec {
                Some(d) => {
                    if d.send(Shot { view, token, vw, vh, rect, scale, data }).is_err() {
                        sh.tx.event(EngineEvent::Snapshot { view, token, result: Err("the screenshot decoder stopped".into()) });
                    }
                }
                None => sh.tx.event(EngineEvent::Snapshot { view, token, result: Err("the engine is shutting down".into()) }),
            }
        }
    }
}

/// One metrics change of `view` answered: once none is left, the commands
/// that waited for the view's viewport go, in order (`route`).
fn metrics_answered(pipe: &Pipe, st: &mut State, view: ViewId) {
    let Some(v) = st.views.get_mut(&view) else { return };
    v.metrics_out = v.metrics_out.saturating_sub(1);
    if v.metrics_out > 0 {
        return;
    }
    let go = std::mem::take(&mut v.after_metrics);
    for q in go {
        if let Some((s, (method, params, action))) = route(st, view, q) {
            cmd(pipe, st, method, params, Some(&s), action);
        }
    }
}

/// Send `Loaded` once the navigation's own document has loaded (`Load`).
fn maybe_loaded(sh: &Shared, mut st: MutexGuard<'_, State>, view: ViewId) {
    let Some(v) = st.views.get_mut(&view) else { return };
    if !v.load.complete() {
        return;
    }
    v.load.done = true;
    v.doc_wanted = false;
    drop(st);
    sh.tx.event(EngineEvent::Loaded { view, ok: true, error: None });
}

/// A view's page lost its renderer or its target: the host's `Crashed`,
/// once per view. The host then resends a static render once on a new
/// view, and a live view is lost.
fn crash(sh: &Shared, view: ViewId, reason: &str) {
    {
        let mut st = sh.lock();
        let Some(v) = st.views.get_mut(&view) else { return };
        if v.crashed {
            return;
        }
        v.crashed = true;
    }
    sh.tx.event(EngineEvent::Crashed { view, reason: reason.to_string() });
}

fn close_target(pipe: &Pipe, st: &mut State, tid: &str) {
    st.closing.insert(tid.to_string());
    cmd(pipe, st, "Target.closeTarget", json!({ "targetId": tid }), None, None);
}

/// What a view's requests pause on: every request, and for a view without
/// scripts also every document's response (a subframe's, which then gets
/// the view's script policy; the view's own document is served at the
/// request stage and never gets there).
fn fetch_patterns(spec: &ViewSpec) -> Value {
    if spec.javascript {
        json!([{ "urlPattern": "*" }])
    } else {
        json!([{ "urlPattern": "*" }, { "urlPattern": "*", "resourceType": "Document", "requestStage": "Response" }])
    }
}

/// The policy that keeps a document's own scripts from running.
const NO_SCRIPTS: &str = "script-src 'none'";

/// A view's target is attached: set up its session and let it run. What
/// was queued for the view goes once every setup command has answered
/// (`Action::ViewSetup`): the page applies the setup only as it runs, while
/// the browser handles `Page.navigate` at once, so a navigation sent with
/// the setup could commit its document before the page script, the
/// binding and the page's agents were in place (measured: such a document
/// ran without the page script, so its render never got ready).
fn claim(sh: &Shared, pipe: &Pipe, st: &mut State, view: ViewId, session: String) {
    let Some(v) = st.views.get_mut(&view) else { return };
    let setup = setup_cmds(v, session.clone(), &sh.script, sh.real, sh.pad);
    st.sessions.insert(session.clone(), view);
    let s = Some(session.as_str());
    for (method, params, _) in setup {
        cmd(pipe, st, method, params, s, Some(Action::ViewSetup { view, what: method }));
    }
}

/// The setup of a view's session, last the command that lets its page run;
/// the view is claimed with as many setup answers to wait for. Nothing
/// queued for the view is among them (`CView::setup_answered` sends that).
/// Auto-attach of a page's (or frame's) frames that run in processes of
/// their own, each paused until its script is set, and of its dedicated
/// workers: Chrome pauses those while the page waits for a debugger, filter
/// or not, so a kind left out is never let go.
fn frame_attach() -> Value {
    json!({ "autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true, "filter": [{ "type": "iframe" }, { "type": "worker" }] })
}

/// A cross-site frame of `view` attached as `session`: the binding and the
/// page script (which there only acknowledges input), its own frames
/// likewise, then it runs.
fn frame_setup(sh: &Shared, pipe: &Pipe, st: &mut State, view: ViewId, session: &str) {
    st.frames.insert(session.to_string(), view);
    let network = st.views.get(&view).is_some_and(|v| v.spec.network);
    for (m, p) in [
        ("Page.enable", json!({})),
        ("Runtime.enable", json!({})),
        ("Runtime.addBinding", json!({ "name": "__jnvPost" })),
        ("Page.addScriptToEvaluateOnNewDocument", json!({ "source": view_script(&sh.script, network) })),
        ("Target.setAutoAttach", frame_attach()),
        ("Runtime.runIfWaitingForDebugger", json!({})),
    ] {
        cmd(pipe, st, m, p, Some(session), None);
    }
}

fn setup_cmds(v: &mut CView, session: String, script: &str, real: f64, pad: u32) -> Vec<Queued> {
    let spec = &v.spec;
    // A view starts in the Chrome of its scale, so with no visible size
    // (`visible_size`), but metrics at another scale always come with one.
    let size = visible_size(spec, real, pad).map(|s| (VISIBLE, s));
    let mut setup: Vec<Queued> = [
        ("Page.enable", json!({})),
        // How a load is told complete (`Load`): replays the lifecycle of
        // the document the page has by the time it applies this.
        ("Page.setLifecycleEventsEnabled", json!({ "enabled": true })),
        ("Runtime.enable", json!({})),
        ("Runtime.addBinding", json!({ "name": "__jnvPost" })),
        ("Page.addScriptToEvaluateOnNewDocument", json!({ "source": view_script(script, spec.network) })),
        (METRICS, metrics(spec, real, pad)),
        ("Emulation.setDefaultBackgroundColorOverride", json!({ "color": { "r": 0, "g": 0, "b": 0, "a": 0 } })),
        ("Emulation.setFocusEmulationEnabled", json!({ "enabled": true })),
        ("Fetch.enable", json!({ "patterns": fetch_patterns(spec) })),
        // Frames in processes of their own get the page script too (it
        // acknowledges their input).
        ("Target.setAutoAttach", frame_attach()),
        ("Runtime.runIfWaitingForDebugger", json!({})),
    ]
    .into_iter()
    .map(|(m, p)| (m, p, None))
    .collect();
    if let Some((m, p)) = size {
        let at = setup.iter().position(|q| q.0 == METRICS).map_or(setup.len(), |i| i + 1);
        setup.insert(at, (m, p, None));
    }
    v.claimed(session, setup.len());
    setup
}

fn on_cdp_event(sh: &Arc<Shared>, pipe: &Arc<Pipe>, m: Incoming) {
    let Some(method) = m.method.as_deref() else { return };
    let p = &m.body;
    let mut st = sh.lock();
    // Browser-wide events.
    match method {
        "Target.attachedToTarget" => {
            let (Some(s), Some(tid)) = (p["sessionId"].as_str(), p["targetInfo"]["targetId"].as_str()) else { return };
            let ti = &p["targetInfo"];
            if ti["type"] == "iframe" {
                let parent = m.session.as_deref().and_then(|ps| st.sessions.get(ps).or(st.frames.get(ps)).copied());
                if let Some(view) = parent {
                    frame_setup(sh, pipe, &mut st, view, s);
                    return;
                }
            }
            if ti["type"] != "page" {
                // Not a page: a dedicated worker of a page (`frame_attach`),
                // or a kind the browser's filter should keep away. Let it
                // run and leave it alone; only the session that attached
                // it can detach it.
                if p["waitingForDebugger"] == true {
                    cmd(pipe, &mut st, "Runtime.runIfWaitingForDebugger", json!({}), Some(s), None);
                }
                cmd(pipe, &mut st, "Target.detachFromTarget", json!({ "sessionId": s }), m.session.as_deref(), None);
                return;
            }
            if ti["openerId"].as_str().is_some_and(|o| !o.is_empty()) {
                // A window a page opened: closed before it loads anything.
                // Its opener waits for it to exist (`window.open` returns a
                // window), so it is let run first, every request it makes
                // refused, and closed once it runs.
                log!(Level::Info, "closed a window a page opened ({})", ti["url"].as_str().map(crate::host::cut_text).unwrap_or_default());
                st.popups.insert(s.to_string(), tid.to_string());
                cmd(pipe, &mut st, "Fetch.enable", json!({ "patterns": [{ "urlPattern": "*" }] }), Some(s), None);
                cmd(pipe, &mut st, "Runtime.runIfWaitingForDebugger", json!({}), Some(s), Some(Action::PopupRun(tid.to_string())));
                return;
            }
            if st.closing.contains(tid) {
                return;
            }
            match st.targets.get(tid).copied() {
                Some(view) => claim(sh, pipe, &mut st, view, s.to_string()),
                None => {
                    st.attached.insert(tid.to_string(), s.to_string());
                }
            }
            return;
        }
        "Target.detachedFromTarget" => {
            let Some(s) = p["sessionId"].as_str() else { return };
            st.attached.retain(|_, v| v != s);
            st.popups.remove(s);
            st.frames.remove(s);
            if let Some(tid) = p["targetId"].as_str() {
                st.closing.remove(tid);
            }
            if let Some(view) = st.sessions.remove(s) {
                drop(st);
                crash(sh, view, "the page's target went away");
            }
            return;
        }
        _ => {}
    }
    // A window a page opened requests nothing.
    if method == "Fetch.requestPaused" && m.session.as_deref().is_some_and(|s| st.popups.contains_key(s)) {
        if let (Some(s), Some(rid)) = (m.session.as_deref(), p["requestId"].as_str()) {
            cmd(pipe, &mut st, "Fetch.failRequest", json!({ "requestId": rid, "errorReason": "Aborted" }), Some(s), None);
        }
        return;
    }
    // A cross-site frame's session: only its input acknowledgements.
    if let Some(&view) = m.session.as_deref().and_then(|s| st.frames.get(s)) {
        if method == "Runtime.bindingCalled" && p["name"] == "__jnvPost" {
            if let Some(json) = p["payload"].as_str().filter(|j| j.starts_with("{\"t\":\"iack\"")) {
                let k = serde_json::from_str::<Value>(json).ok().and_then(|v| v["k"].as_str().and_then(Ack::parse));
                if let (Some(k), Some(v)) = (k, st.views.get_mut(&view)) {
                    v.input.on_ack(k);
                    pump_input(pipe, &mut st, view);
                    sh.iq.notify_all();
                }
            }
        }
        return;
    }
    // Events of a view's session.
    let Some(view) = m.session.as_deref().and_then(|s| st.sessions.get(s).copied()) else { return };
    match method {
        "Runtime.bindingCalled" if p["name"] == "__jnvPost" => {
            if let Some(json) = p["payload"].as_str() {
                // An input acknowledgement is this engine's own.
                if json.starts_with("{\"t\":\"iack\"") {
                    let k = serde_json::from_str::<Value>(json).ok().and_then(|v| v["k"].as_str().and_then(Ack::parse));
                    if let (Some(k), Some(v)) = (k, st.views.get_mut(&view)) {
                        v.input.on_ack(k);
                        pump_input(pipe, &mut st, view);
                        sh.iq.notify_all();
                    }
                    return;
                }
                drop(st);
                sh.tx.event(EngineEvent::Page { view, json: json.to_string() });
            }
        }
        "Fetch.requestPaused" => on_request(pipe, st, view, m.session.as_deref().unwrap_or(""), p),
        "Page.lifecycleEvent" | "Page.frameNavigated" | "Page.frameStartedLoading" | "Page.frameStoppedLoading" => {
            let Some(v) = st.views.get_mut(&view) else { return };
            let Some(main) = v.target.as_deref() else { return };
            v.load.on_event(method, p, main);
            maybe_loaded(sh, st, view);
        }
        "Inspector.targetCrashed" => {
            drop(st);
            crash(sh, view, "the page's renderer process ended");
        }
        "Inspector.detached" => {
            let why = p["reason"].as_str().unwrap_or("detached").to_string();
            drop(st);
            crash(sh, view, &format!("the page's target detached: {why}"));
        }
        _ => {}
    }
}

/// Whether two URLs name the same document (fragments aside, and a bare
/// origin equal to its `/`).
fn same_doc(a: &str, b: &str) -> bool {
    let cut = |u: &str| -> String {
        let u = u.split('#').next().unwrap_or(u);
        u.trim_end_matches('/').to_string()
    };
    cut(a) == cut(b)
}

/// A paused request: the main frame's own document is served from memory,
/// any other navigation of the main frame is refused, and the rest goes
/// to the network when the view allows it.
/// Whether the host of `url` (http, https, ws or wss) is `invalid` or under
/// it, which never resolves (RFC 6761): the helper's own document origin,
/// `jupynvim.invalid`, is one. Chrome asks a page with the network for its
/// origin's icon (`/favicon.ico`, measured on Chrome 157: a lookup of
/// `jupynvim.invalid` through the system's resolver for each such page),
/// and a page's relative URLs resolve there too. Such a request fails at
/// once, as the lookup would, and nothing asks the network.
fn never_resolves(url: &str) -> bool {
    let Some((scheme, rest)) = url.split_once("://") else { return false };
    if !["http", "https", "ws", "wss"].iter().any(|s| scheme.eq_ignore_ascii_case(s)) {
        return false;
    }
    let authority = rest.split(['/', '?', '#', '\\']).next().unwrap_or("");
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    if host.starts_with('[') {
        return false;
    }
    let host = host.split(':').next().unwrap_or("").trim_end_matches('.').to_ascii_lowercase();
    host == "invalid" || host.ends_with(".invalid")
}

fn on_request(pipe: &Pipe, mut st: MutexGuard<'_, State>, view: ViewId, session: &str, p: &Value) {
    let Some(rid) = p["requestId"].as_str().map(str::to_string) else { return };
    let url = p["request"]["url"].as_str().unwrap_or("");
    let Some(v) = st.views.get_mut(&view) else { return };
    if !p["responseStatusCode"].is_null() || !p["responseErrorReason"].is_null() {
        // A subframe document's response (paused only in a view without
        // scripts): it runs none of its own either, as in WebKit, where
        // scripts are off for every frame.
        if !p["responseErrorReason"].is_null() {
            cmd(pipe, &mut st, "Fetch.continueRequest", json!({ "requestId": rid }), Some(session), None);
            return;
        }
        // Served again whole: a policy added to the headers of a response
        // that goes on is not applied (measured), one of a served
        // response is.
        let headers: Vec<Value> = p["responseHeaders"].as_array().cloned().unwrap_or_default();
        let code = p["responseStatusCode"].as_i64().unwrap_or(200);
        let action = Action::FrameBody { session: session.to_string(), request: rid.clone(), code, headers };
        cmd(pipe, &mut st, "Fetch.getResponseBody", json!({ "requestId": rid }), Some(session), Some(action));
        return;
    }
    let main_doc = p["resourceType"] == "Document" && v.target.as_deref().is_some_and(|t| p["frameId"] == t);
    if main_doc {
        if v.doc_wanted && same_doc(url, &v.doc_url) {
            let doc = v.doc.clone().unwrap_or_default();
            let js = v.spec.javascript;
            drop(st);
            let body = base64::engine::general_purpose::STANDARD.encode(doc.as_slice());
            let mut headers = vec![json!({ "name": "Content-Type", "value": "text/html; charset=utf-8" })];
            if !js {
                // The document's own scripts never run; the page script is
                // not the document's and still does.
                headers.push(json!({ "name": "Content-Security-Policy", "value": NO_SCRIPTS }));
            }
            let params = json!({ "requestId": rid, "responseCode": 200, "responseHeaders": headers, "body": body });
            let id = pipe.id();
            pipe.send(id, "Fetch.fulfillRequest", params, Some(session));
            return;
        }
        log!(Level::Debug, "view {view}: refused a navigation of the page to {}", crate::host::cut_text(url));
        let params = json!({ "requestId": rid, "errorReason": "Aborted" });
        cmd(pipe, &mut st, "Fetch.failRequest", params, Some(session), None);
        return;
    }
    let local = ["data:", "blob:", "about:"].iter().any(|s| url.starts_with(s));
    if !local && v.spec.network && never_resolves(url) {
        // As the lookup would answer, without one (`never_resolves`).
        log!(Level::Debug, "view {view}: {} names a host that never resolves", crate::host::cut_text(url));
        cmd(pipe, &mut st, "Fetch.failRequest", json!({ "requestId": rid, "errorReason": "NameNotResolved" }), Some(session), None);
    } else if local || v.spec.network {
        cmd(pipe, &mut st, "Fetch.continueRequest", json!({ "requestId": rid }), Some(session), None);
    } else {
        log!(Level::Debug, "view {view}: blocked {}", crate::host::cut_text(url));
        cmd(pipe, &mut st, "Fetch.failRequest", json!({ "requestId": rid, "errorReason": "BlockedByClient" }), Some(session), None);
    }
}

// ----- screenshots -----

fn decoder(sh: Arc<Shared>, rx: mpsc::Receiver<Shot>) {
    for s in rx {
        let t = Instant::now();
        let result = cut_shot(&s);
        if let Ok(shot) = &result {
            log!(Level::Debug, "view {}: screenshot {} x {} of about {} x {} decoded in {:.2} ms", s.view, shot.width, shot.height, s.vw, s.vh, t.elapsed().as_secs_f64() * 1000.0);
        }
        sh.tx.event(EngineEvent::Snapshot { view: s.view, token: s.token, result });
    }
}

/// The frame of a screenshot: the whole viewport decoded at its own size
/// (Chrome rounds a viewport of whole CSS pixels times the scale its own
/// way, so it is within a pixel of `round(css x scale)` each way; anything
/// further off is an error), and the clip cut out of it in device pixels
/// (`super::device_clip`).
fn cut_shot(s: &Shot) -> Result<Snapshot, String> {
    let (m, pw, ph) = decode_png(&s.data)?;
    if s.vw == 0 || s.vh == 0 || pw.abs_diff(s.vw) > 1 || ph.abs_diff(s.vh) > 1 {
        return Err(format!("the screenshot is {pw} x {ph} pixels, not round(css x scale) {} x {}", s.vw, s.vh));
    }
    let clip = super::device_clip(s.rect, s.scale, (pw, ph)).map_err(|e| format!("Chrome's screenshot: {e}"))?;
    let m = crop_region(m, pw, ph, &clip)?;
    Ok(Snapshot { width: clip.w, height: clip.h, stride: clip.w * 4, format: PixelFormat::RgbaStraight, data: Pixels::Shm(m) })
}

/// The clip `c` of a `vw` x `vh` RGBA region (the region itself when the
/// clip is all of it).
pub fn crop_region(m: ShmMapMut, vw: u32, vh: u32, c: &super::DeviceClip) -> Result<ShmMapMut, String> {
    if (c.x, c.y, c.w, c.h, c.have_w, c.have_h) == (0, 0, vw, vh, vw, vh) {
        return Ok(m);
    }
    if c.have_w == 0 || c.have_h == 0 || c.x as u64 + c.have_w as u64 > vw as u64 || c.y as u64 + c.have_h as u64 > vh as u64 {
        return Err(format!("the clip {} x {} at {},{} is not inside the {vw} x {vh} viewport", c.w, c.h, c.x, c.y));
    }
    let len = c.w as usize * c.h as usize * 4;
    let mut out = shm::create(len).map_err(|e| format!("no shared memory for a {} x {} snapshot: {e}", c.w, c.h))?;
    super::copy_clip(m.as_slice(), vw as usize * 4, c, out.as_mut_slice());
    Ok(out)
}

/// A base64 PNG as an RGBA region of the PNG's own size, and that size
/// (width, height).
pub fn decode_png(b64: &str) -> Result<(ShmMapMut, u32, u32), String> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(b64).map_err(|e| format!("the screenshot is not base64: {e}"))?;
    let mut d = png::Decoder::new_with_limits(Cursor::new(&bytes[..]), png::Limits { bytes: 1 << 28 });
    d.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16 | png::Transformations::ALPHA);
    let mut r = d.read_info().map_err(|e| format!("the screenshot is not a PNG: {e}"))?;
    let (w, h) = r.info().size();
    if w == 0 || h == 0 {
        return Err(format!("the screenshot is {w} x {h} pixels"));
    }
    let (ct, depth) = r.output_color_type();
    if depth != png::BitDepth::Eight || !matches!(ct, png::ColorType::Rgba | png::ColorType::GrayscaleAlpha) {
        return Err(format!("the screenshot's pixels are {ct:?} at {depth:?} bits"));
    }
    let mut m = shm::create(w as usize * h as usize * 4).map_err(|e| format!("no shared memory for a {w} x {h} snapshot: {e}"))?;
    if ct == png::ColorType::Rgba {
        r.next_frame(m.as_mut_slice()).map_err(|e| format!("the screenshot does not decode: {e}"))?;
        return Ok((m, w, h));
    }
    let need = r.output_buffer_size().ok_or("the screenshot is too large")?;
    let mut px = vec![0u8; need];
    r.next_frame(&mut px).map_err(|e| format!("the screenshot does not decode: {e}"))?;
    for (dst, src) in m.as_mut_slice().chunks_exact_mut(4).zip(px.chunks_exact(2)) {
        dst.copy_from_slice(&[src[0], src[0], src[0], src[1]]);
    }
    Ok((m, w, h))
}

// ----- input -----

/// DevTools modifier bits: Alt 1, Ctrl 2, Meta 4, Shift 8.
fn cdp_mods(m: u8) -> u32 {
    let mut f = 0;
    if m & MOD_ALT != 0 {
        f |= 1;
    }
    if m & MOD_CTRL != 0 {
        f |= 2;
    }
    if m & MOD_META != 0 {
        f |= 4;
    }
    if m & MOD_SHIFT != 0 {
        f |= 8;
    }
    f
}

/// A DOM `button` as DevTools names it, and its bit in `buttons`.
fn button(b: u8) -> (&'static str, u8) {
    match b {
        0 => ("left", 1),
        1 => ("middle", 4),
        2 => ("right", 2),
        3 => ("back", 8),
        4 => ("forward", 16),
        _ => ("none", 0),
    }
}

/// The first pressed button of a DOM `buttons` mask.
fn pressed(buttons: u8) -> &'static str {
    if buttons & 1 != 0 {
        "left"
    } else if buttons & 2 != 0 {
        "right"
    } else if buttons & 4 != 0 {
        "middle"
    } else {
        "none"
    }
}

/// US layout keys by DOM `code`: (Windows virtual key code, character,
/// shifted character); the same keys as the macOS engine's table.
const PRINTABLE: &[(&str, u32, char, char)] = &[
    ("KeyA", 65, 'a', 'A'),
    ("KeyB", 66, 'b', 'B'),
    ("KeyC", 67, 'c', 'C'),
    ("KeyD", 68, 'd', 'D'),
    ("KeyE", 69, 'e', 'E'),
    ("KeyF", 70, 'f', 'F'),
    ("KeyG", 71, 'g', 'G'),
    ("KeyH", 72, 'h', 'H'),
    ("KeyI", 73, 'i', 'I'),
    ("KeyJ", 74, 'j', 'J'),
    ("KeyK", 75, 'k', 'K'),
    ("KeyL", 76, 'l', 'L'),
    ("KeyM", 77, 'm', 'M'),
    ("KeyN", 78, 'n', 'N'),
    ("KeyO", 79, 'o', 'O'),
    ("KeyP", 80, 'p', 'P'),
    ("KeyQ", 81, 'q', 'Q'),
    ("KeyR", 82, 'r', 'R'),
    ("KeyS", 83, 's', 'S'),
    ("KeyT", 84, 't', 'T'),
    ("KeyU", 85, 'u', 'U'),
    ("KeyV", 86, 'v', 'V'),
    ("KeyW", 87, 'w', 'W'),
    ("KeyX", 88, 'x', 'X'),
    ("KeyY", 89, 'y', 'Y'),
    ("KeyZ", 90, 'z', 'Z'),
    ("Digit0", 48, '0', ')'),
    ("Digit1", 49, '1', '!'),
    ("Digit2", 50, '2', '@'),
    ("Digit3", 51, '3', '#'),
    ("Digit4", 52, '4', '$'),
    ("Digit5", 53, '5', '%'),
    ("Digit6", 54, '6', '^'),
    ("Digit7", 55, '7', '&'),
    ("Digit8", 56, '8', '*'),
    ("Digit9", 57, '9', '('),
    ("Equal", 187, '=', '+'),
    ("Minus", 189, '-', '_'),
    ("BracketLeft", 219, '[', '{'),
    ("BracketRight", 221, ']', '}'),
    ("Quote", 222, '\'', '"'),
    ("Semicolon", 186, ';', ':'),
    ("Backslash", 220, '\\', '|'),
    ("Comma", 188, ',', '<'),
    ("Period", 190, '.', '>'),
    ("Slash", 191, '/', '?'),
    ("Backquote", 192, '`', '~'),
    ("Space", 32, ' ', ' '),
];

/// Keys that are not characters, by DOM `code` (which equals their `key`):
/// (Windows virtual key code, the text the key types).
const SPECIAL: &[(&str, u32, &str)] = &[
    ("Enter", 13, "\r"),
    ("Tab", 9, ""),
    ("Backspace", 8, ""),
    ("Escape", 27, ""),
    ("Delete", 46, ""),
    ("Home", 36, ""),
    ("End", 35, ""),
    ("PageUp", 33, ""),
    ("PageDown", 34, ""),
    ("ArrowLeft", 37, ""),
    ("ArrowRight", 39, ""),
    ("ArrowDown", 40, ""),
    ("ArrowUp", 38, ""),
    ("F1", 112, ""),
    ("F2", 113, ""),
    ("F3", 114, ""),
    ("F4", 115, ""),
    ("F5", 116, ""),
    ("F6", 117, ""),
    ("F7", 118, ""),
    ("F8", 119, ""),
    ("F9", 120, ""),
    ("F10", 121, ""),
    ("F11", 122, ""),
    ("F12", 123, ""),
];

/// One key as DevTools takes it.
#[derive(Clone, Debug, PartialEq)]
pub struct KeyDesc {
    pub key: String,
    pub code: String,
    pub vk: u32,
    /// What the key types (empty: nothing, which makes a `rawKeyDown`).
    pub text: String,
}

/// A key event's description from its DOM `key` and `code`. A key types
/// text only without Control, Alt or Meta (they make it a shortcut).
pub fn key_desc(key: &str, code: &str, mods: u8) -> KeyDesc {
    let typing = mods & (MOD_CTRL | MOD_ALT | MOD_META) == 0;
    let name = if code.is_empty() { key } else { code };
    if let Some(&(n, vk, text)) = SPECIAL.iter().find(|(n, _, _)| *n == name) {
        let key = if key.is_empty() { n } else { key };
        return KeyDesc { key: key.into(), code: n.into(), vk, text: if typing { text.into() } else { String::new() } };
    }
    if let Some(&(n, vk, base, shifted)) = PRINTABLE.iter().find(|(n, _, _, _)| *n == code) {
        let typed = if key.chars().count() == 1 {
            key.to_string()
        } else if mods & MOD_SHIFT != 0 {
            shifted.to_string()
        } else {
            base.to_string()
        };
        return KeyDesc { key: typed.clone(), code: n.into(), vk, text: if typing { typed } else { String::new() } };
    }
    if key.chars().count() == 1 {
        let c = key.chars().next().expect("one character");
        let (code, vk, _) = key_for_char(c);
        return KeyDesc { key: key.into(), code, vk, text: if typing { key.into() } else { String::new() } };
    }
    KeyDesc { key: key.into(), code: code.into(), vk: 0, text: String::new() }
}

/// The US key of a typed character: (DOM code, virtual key code, shifted).
/// A character outside the layout has no code and key code 0.
fn key_for_char(c: char) -> (String, u32, bool) {
    for &(n, vk, base, shifted) in PRINTABLE {
        if c == base {
            return (n.into(), vk, false);
        }
        if c == shifted {
            return (n.into(), vk, true);
        }
    }
    (String::new(), 0, false)
}

impl Proc {
    fn pids(&self) -> Vec<i32> {
        let mut out = vec![self.pipe.pid];
        if let Some((g, _)) = &self.guard {
            out.push(g.id() as i32);
        }
        match self.call("SystemInfo.getProcessInfo", json!({}), PROCS_WAIT) {
            Ok(v) => {
                for p in v["processInfo"].as_array().into_iter().flatten().filter_map(|p| p["id"].as_i64()) {
                    let p = p as i32;
                    if p > 0 && !out.contains(&p) {
                        out.push(p);
                    }
                }
            }
            Err(e) => log!(Level::Warn, "Chrome did not list its processes: {e}"),
        }
        out
    }

    fn create(&self, view: ViewId, spec: &ViewSpec) -> Result<(), String> {
        let mut st = self.sh.lock();
        if st.views.contains_key(&view) {
            return Err(format!("view {view} exists"));
        }
        if st.ended.is_some() {
            return Err("Chrome is gone".into());
        }
        // A page without the network lives in its context, or nowhere.
        let ctx = if spec.network { None } else { st.offline.id.clone() };
        if !spec.network {
            if let Some(why) = &st.offline.refused {
                return Err(offline_refused(why));
            }
        }
        st.views.insert(
            view,
            CView {
                spec: spec.clone(),
                target: None,
                session: None,
                queued: Vec::new(),
                setup_left: 0,
                doc: None,
                doc_url: String::new(),
                doc_wanted: false,
                load: Load::default(),
                crashed: false,
                input: InputQueue::new(),
                shot: false,
                after_shot: VecDeque::new(),
                metrics_out: 0,
                after_metrics: VecDeque::new(),
                media_screen: false,
                focus: PageFocus { on: !spec.live, script: if spec.live { FocusScript::Adding } else { FocusScript::None }, ..PageFocus::default() },
            },
        );
        if spec.live {
            // A live view is created without the focus: its documents start
            // without it (queued until its setup is answered, before its
            // first load).
            view_cmd(&self.pipe, &mut st, view, "Page.addScriptToEvaluateOnNewDocument", json!({ "source": FOCUS_OFF }), Some(Action::FocusScript(view)));
        }
        if !spec.network && ctx.is_none() {
            st.offline.waiting.push(view);
            return Ok(());
        }
        if !cmd(&self.pipe, &mut st, "Target.createTarget", create_target_params(ctx.as_deref()), None, Some(Action::Created(view))) {
            st.views.remove(&view);
            return Err("Chrome's pipe is closed".into());
        }
        Ok(())
    }

    fn load(&self, view: ViewId, html: &[u8], base_url: &str) {
        if !(base_url.starts_with("https://") || base_url.starts_with("http://")) {
            // Only a network URL is served from memory; any other would
            // make Chrome load something else (a local file, say).
            let why = format!("Chrome serves a document only at an http or https URL, not {}", crate::host::cut_text(base_url));
            return self.sh.tx.event(EngineEvent::Loaded { view, ok: false, error: Some(why) });
        }
        let mut st = self.sh.lock();
        st.next_load += 1;
        let gen = st.next_load;
        let Some(v) = st.views.get_mut(&view) else { return };
        v.doc = Some(Arc::new(html.to_vec()));
        v.doc_url = base_url.to_string();
        v.doc_wanted = true;
        v.load = Load::new(gen);
        view_cmd(&self.pipe, &mut st, view, NAVIGATE, json!({ "url": base_url }), Some(Action::Navigate { view, load: gen }));
    }

    fn resize(&self, view: ViewId, css_w: f64, css_h: f64, scale: f64) {
        let mut st = self.sh.lock();
        let Some(v) = st.views.get_mut(&view) else { return };
        let rescaled = v.spec.scale != scale;
        v.spec.css_width = css_w;
        v.spec.css_height = css_h;
        v.spec.scale = scale;
        let m = metrics(&v.spec, self.real, self.sh.pad);
        let size = visible_size(&v.spec, self.real, self.sh.pad);
        v.metrics_out += 1 + u32::from(size.is_some());
        view_cmd(&self.pipe, &mut st, view, METRICS, m, Some(Action::Metrics { view, rescaled }));
        if let Some(size) = size {
            view_cmd(&self.pipe, &mut st, view, VISIBLE, size, Some(Action::Metrics { view, rescaled: false }));
        }
        if rescaled {
            let expr = format!("jupynvim._scales({}, 0)", wheel_factor(scale, self.real));
            view_cmd(&self.pipe, &mut st, view, "Runtime.evaluate", json!({ "expression": expr }), Some(Action::Scales));
        }
    }

    fn run_js(&self, view: ViewId, source: &str) {
        let mut st = self.sh.lock();
        view_cmd(&self.pipe, &mut st, view, "Runtime.evaluate", json!({ "expression": source, "awaitPromise": false }), None);
    }

    /// The page's `_painted` of `token` for the viewport it has once every
    /// metrics change of the view was answered: it waits for
    /// them in `after_metrics`, else goes now.
    fn paint(&self, view: ViewId, token: &str) {
        let mut st = self.sh.lock();
        let expr = format!("jupynvim._painted(\"{token}\",-1,-1)");
        let q: Queued = ("Runtime.evaluate", json!({ "expression": expr, "awaitPromise": false }), None);
        let Some(v) = st.views.get_mut(&view) else { return };
        if v.metrics_out > 0 {
            v.after_metrics.push_back(q);
            return;
        }
        if let Some((s, (method, params, action))) = route(&mut st, view, q) {
            cmd(&self.pipe, &mut st, method, params, Some(&s), action);
        }
    }

    fn snapshot(&self, view: ViewId, rect: [f64; 4], token: u64) {
        let mut st = self.sh.lock();
        let Some(v) = st.views.get(&view) else {
            drop(st);
            return self.sh.tx.event(EngineEvent::Snapshot { view, token, result: Err("no such view".into()) });
        };
        let s = &v.spec;
        // Always the whole viewport as it shows (scrolled or not), cut
        // here: a clipped screenshot sometimes shows the clip of the one
        // before it (measured, Chrome 156, in a large view under raster
        // load). The viewport is the whole CSS pixels `metrics` asks for
        // (a fractional side's next whole one, and `ChromeTests::pad` more
        // under the tests' pad); the frame is the clip's.
        let pad = f64::from(self.sh.pad);
        let px = |c: f64| ((c.ceil().max(1.0) + pad) * s.scale).round().max(0.0) as u32;
        let (vw, vh, scale) = (px(s.css_width), px(s.css_height), s.scale);
        let p = json!({ "format": "png", "fromSurface": true, "optimizeForSpeed": true });
        view_cmd(&self.pipe, &mut st, view, CAPTURE, p, Some(Action::Shot { view, token, vw, vh, rect, scale }));
    }

    fn input(&self, view: ViewId, ev: &InputEvent) {
        let mut st = self.sh.lock();
        let (name, bit) = button(ev.button);
        let clicks = ev.clicks.max(1);
        match ev.kind {
            InputKind::MouseDown => self.mouse(&mut st, view, "mousePressed", ev, name, ev.buttons | bit, clicks),
            InputKind::MouseUp => self.mouse(&mut st, view, "mouseReleased", ev, name, ev.buttons & !bit, clicks),
            InputKind::Click => {
                self.mouse(&mut st, view, "mousePressed", ev, name, ev.buttons | bit, clicks);
                self.mouse(&mut st, view, "mouseReleased", ev, name, ev.buttons & !bit, clicks);
            }
            InputKind::MouseMove => self.mouse(&mut st, view, "mouseMoved", ev, pressed(ev.buttons), ev.buttons, 0),
            InputKind::Wheel => self.mouse(&mut st, view, "mouseWheel", ev, "none", ev.buttons, 0),
            InputKind::KeyDown | InputKind::KeyUp => {
                let k = key_desc(&ev.key, &ev.code, ev.mods);
                self.key(&mut st, view, ev.kind == InputKind::KeyDown, &k, ev.mods);
            }
            InputKind::Text => {
                // Each character as keydown, input and keyup: a
                // key press without text, the text inserted, the release.
                // A line break and a tab are their keys.
                for c in ev.text.chars() {
                    let k = match c {
                        '\n' | '\r' => key_desc("Enter", "Enter", ev.mods),
                        '\t' => key_desc("Tab", "Tab", ev.mods),
                        _ => {
                            let (code, vk, shift) = key_for_char(c);
                            let mods = if shift { ev.mods | MOD_SHIFT } else { ev.mods };
                            let k = KeyDesc { key: c.to_string(), code, vk, text: String::new() };
                            self.key(&mut st, view, true, &k, mods);
                            self.input_cmd(&mut st, view, "Input.insertText", json!({ "text": c.to_string() }), Family::Key, None);
                            self.key(&mut st, view, false, &k, mods);
                            continue;
                        }
                    };
                    self.key(&mut st, view, true, &k, ev.mods);
                    self.key(&mut st, view, false, &k, ev.mods);
                }
            }
            InputKind::Focus | InputKind::Blur => {
                let on = ev.kind == InputKind::Focus;
                self.input_cmd(&mut st, view, FOCUS, json!({ "on": on }), Family::Focus, Some(if on { Ack::Focus } else { Ack::Blur }));
            }
        }
        pump_input(&self.pipe, &mut st, view);
        self.sh.iq.notify_all();
    }

    fn destroy(&self, view: ViewId) {
        let mut st = self.sh.lock();
        let Some(v) = forget(&mut st, view) else { return };
        if let Some(t) = &v.target {
            close_target(&self.pipe, &mut st, t);
        }
        // A view whose target Chrome has not named yet is closed when it
        // does (Action::Created finds the view gone).
    }

    /// The view moves to another Chrome: it goes from this one, and the
    /// host gets an error for each of its screenshots, which show a page
    /// the load replaces at a size the view no longer has.
    fn leave(&self, view: ViewId) {
        let mut st = self.sh.lock();
        let (target, tokens) = leave(&mut st, view);
        if let Some(t) = target {
            close_target(&self.pipe, &mut st, &t);
        }
        drop(st);
        for token in tokens {
            self.sh.tx.event(EngineEvent::Snapshot { view, token, result: Err("the view moved to another Chrome".into()) });
        }
    }

    /// The spec of a view whose scale is not this Chrome's.
    fn off_scale(&self, view: ViewId) -> Option<ViewSpec> {
        self.sh.lock().views.get(&view).map(|v| v.spec.clone()).filter(|s| s.scale != self.real)
    }

    fn shutdown(&mut self) {
        if self.down {
            return;
        }
        self.down = true;
        let t = Instant::now();
        {
            let mut st = self.sh.lock();
            st.shutting_down = true;
            self.sh.iq.notify_all();
            st.views.clear();
            st.sessions.clear();
            cmd(&self.pipe, &mut st, "Browser.close", json!({}), None, None);
        }
        let exited = self.pipe.wait_exit(CLOSE_WAIT);
        if !exited {
            log!(Level::Warn, "Chrome (pid {}) did not exit within {} ms of Browser.close; ending it", self.pipe.pid, CLOSE_WAIT.as_millis());
        }
        // Chrome's whole process group: whatever of it still winds down.
        // Then what must not outlive the helper goes first, as the library
        // ends a helper that takes over 2 s to go: the profile and home,
        // and the guard (released: Chrome is ended). Reaping Chrome, which
        // takes long on a very busy machine, comes last.
        self.pipe.kill_group();
        self.pipe.close_input();
        self.sh.decode.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(home) = &self.home {
            end_crash_handler(home);
        }
        for d in [Some(&self.profile), self.home.as_ref()].into_iter().flatten() {
            remove_tree(d);
        }
        if let Some((mut g, w)) = self.guard.take() {
            let mut f = std::fs::File::from(w);
            let _ = std::io::Write::write_all(&mut f, b"x");
            drop(f);
            let end = Instant::now() + Duration::from_millis(100);
            while matches!(g.try_wait(), Ok(None)) && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(2));
            }
            // A guard still running exits on its own (it has its byte); the
            // system reaps it once the helper is gone.
        }
        let status = self.pipe.reap(REAP_WAIT);
        log!(Level::Info, "Chrome (pid {}) closed in {:.1} ms{}", self.pipe.pid, t.elapsed().as_secs_f64() * 1000.0,
            status.map(|s| format!(" ({s})")).unwrap_or_default());
    }
}

impl ChromeEngine {
    /// Start the first Chrome, at `exe` with real scale `scale` (the first
    /// request's), and wait for its first answer; `sandbox` false runs it
    /// without its sandbox; `tests` are the hello's test settings.
    pub fn new(tx: HostTx, exe: &Path, sandbox: bool, scale: f64, tests: ChromeTests) -> Result<ChromeEngine, String> {
        let t = Instant::now();
        let mut p = Proc::spawn(tx.clone(), exe, sandbox, scale, 0, &tests)?;
        match p.start() {
            Ok((version, filter)) => {
                log!(Level::Info, "{version} (pid {}, {}) ready in {:.1} ms", p.pipe.pid, p.path.display(), t.elapsed().as_secs_f64() * 1000.0);
                Ok(ChromeEngine {
                    tx,
                    exe: exe.to_path_buf(),
                    sandbox,
                    tests,
                    version,
                    filter,
                    procs: vec![p],
                    home_of: HashMap::new(),
                    next: 1,
                    retiring: Vec::new(),
                })
            }
            Err(why) => {
                // Chrome that ended before its first answer says why on
                // its stderr (its sandbox, most often).
                let ended = p.sh.lock().ended.is_some();
                let why = if ended {
                    let tail = p.pipe.stderr_tail(Duration::from_millis(500));
                    let words = cdp::last_words(&tail).unwrap_or(why);
                    super::linux_probe::with_sandbox_hint(format!("Chrome ended at start: {words}"))
                } else {
                    why
                };
                p.shutdown();
                Err(why)
            }
        }
    }

    /// The Chrome of `view`.
    fn home(&self, view: ViewId) -> Option<&Proc> {
        let id = *self.home_of.get(&view)?;
        self.procs.iter().find(|p| p.id == id)
    }

    /// The index in `procs` of the Chrome of real scale `scale`, which
    /// starts now if there is none. Nothing waits for it: what is sent to
    /// it goes behind its setup.
    fn proc_for(&mut self, scale: f64) -> Result<usize, String> {
        if let Some(i) = self.procs.iter().position(|p| p.real == scale) {
            return Ok(i);
        }
        let p = Proc::spawn(self.tx.clone(), &self.exe, self.sandbox, scale, self.next, &self.tests)?;
        self.next += 1;
        p.setup(self.filter);
        self.procs.push(p);
        Ok(self.procs.len() - 1)
    }

    /// Every Chrome but `except` that has no views closes, on a thread of
    /// its own (what it takes must not hold the main loop). The temp dir's
    /// sweep and the guard end one a failed thread left.
    fn retire_empty(&mut self, except: u32) {
        let used: HashSet<u32> = self.home_of.values().copied().collect();
        let (keep, go): (Vec<Proc>, Vec<Proc>) = std::mem::take(&mut self.procs).into_iter().partition(|p| p.id == except || used.contains(&p.id));
        self.procs = keep;
        self.retiring.retain(|h| !h.is_finished());
        for mut p in go {
            log!(Level::Info, "the Chrome at scale {} (pid {}) has no views left; closing it", p.real, p.pipe.pid);
            let (real, closing) = (p.real, std::thread::Builder::new().name("jnv-cdp-close".into()).spawn(move || p.shutdown()));
            match closing {
                Ok(h) => self.retiring.push(h),
                Err(e) => log!(Level::Warn, "no thread to close the Chrome at scale {real} ({e}); its guard ends it"),
            }
        }
    }

    /// A load replaces the page anyway: a view at a scale other than its
    /// Chrome's moves to the Chrome of its scale first.
    fn move_view(&mut self, view: ViewId, spec: ViewSpec) -> Result<(), String> {
        let to = self.proc_for(spec.scale)?;
        if let Some(from) = self.home(view) {
            from.leave(view);
        }
        let id = self.procs[to].id;
        if let Err(why) = self.procs[to].create(view, &spec) {
            self.home_of.remove(&view);
            return Err(why);
        }
        self.home_of.insert(view, id);
        log!(Level::Debug, "view {view} moved to the Chrome at scale {}", spec.scale);
        self.retire_empty(id);
        Ok(())
    }
}

impl Engine for ChromeEngine {
    fn name(&self) -> &'static str {
        "chrome"
    }

    fn version(&self) -> String {
        self.version.clone()
    }

    fn pids(&self) -> Vec<i32> {
        self.procs.iter().flat_map(Proc::pids).collect()
    }

    fn scales(&self) -> Option<Vec<f64>> {
        Some(self.procs.iter().map(|p| p.real).collect())
    }

    fn create(&mut self, view: ViewId, spec: &ViewSpec) -> Result<(), String> {
        if self.home_of.contains_key(&view) {
            return Err(format!("view {view} exists"));
        }
        let i = self.proc_for(spec.scale)?;
        self.procs[i].create(view, spec)?;
        let id = self.procs[i].id;
        self.home_of.insert(view, id);
        self.retire_empty(id);
        Ok(())
    }

    fn load(&mut self, view: ViewId, html: &[u8], base_url: &str) {
        if let Some(spec) = self.home(view).and_then(|p| p.off_scale(view)) {
            if let Err(why) = self.move_view(view, spec) {
                return self.tx.event(EngineEvent::Loaded { view, ok: false, error: Some(why) });
            }
        }
        if let Some(p) = self.home(view) {
            p.load(view, html, base_url);
        }
    }

    fn resize(&mut self, view: ViewId, css_w: f64, css_h: f64, scale: f64) {
        if let Some(p) = self.home(view) {
            p.resize(view, css_w, css_h, scale);
        }
    }

    /// None: the page's viewport is Chrome's own rounding of the view's
    /// size (it can be a pixel larger), and no page has to wait for it:
    /// Chrome applies a metrics change before the navigation sent after
    /// it, so a document is never laid out at the size of the one before.
    fn page_viewport(&self, _view: ViewId, _spec: &ViewSpec) -> Option<(f64, f64)> {
        None
    }

    /// The page answers with the viewport Chrome applied: whole CSS pixels
    /// times the real scale, rounded its own way, can be a pixel larger
    /// than the view, so no size is asked for (`Proc::paint`).
    fn paint(&mut self, view: ViewId, token: &str, _css_w: f64, _css_h: f64) {
        if let Some(p) = self.home(view) {
            p.paint(view, token);
        }
    }

    fn run_js(&mut self, view: ViewId, source: &str) {
        if let Some(p) = self.home(view) {
            p.run_js(view, source);
        }
    }

    fn snapshot(&mut self, view: ViewId, rect: [f64; 4], token: u64) {
        match self.home(view) {
            Some(p) => p.snapshot(view, rect, token),
            None => self.tx.event(EngineEvent::Snapshot { view, token, result: Err("no such view".into()) }),
        }
    }

    fn input(&mut self, view: ViewId, ev: &InputEvent) {
        if let Some(p) = self.home(view) {
            p.input(view, ev);
        }
    }

    fn destroy(&mut self, view: ViewId) {
        if let Some(p) = self.home(view) {
            p.destroy(view);
        }
        self.home_of.remove(&view);
        // A Chrome that lost its last view closes while another has views.
        if let Some(&keep) = self.home_of.values().next() {
            self.retire_empty(keep);
        }
    }

    fn shutdown(&mut self) {
        // Each within the bound of its own shutdown, together.
        std::thread::scope(|s| {
            let mut procs = self.procs.iter_mut();
            let first = procs.next();
            for p in procs {
                let (real, closing) = (p.real, std::thread::Builder::new().name("jnv-cdp-close".into()).spawn_scoped(s, move || p.shutdown()));
                if let Err(e) = closing {
                    log!(Level::Warn, "no thread to close the Chrome at scale {real} ({e}); its guard ends it");
                }
            }
            if let Some(p) = first {
                p.shutdown();
            }
        });
        for h in self.retiring.drain(..) {
            let _ = h.join();
        }
    }
}

// ----- finding Chrome -----

/// Where Chrome may be, in order: the hello's list, then the
/// usual install places.
pub fn candidates(hello: &[String]) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = hello.iter().filter(|p| !p.is_empty()).map(PathBuf::from).collect();
    let given = out.len();
    if cfg!(target_os = "macos") {
        let apps = [
            "Google Chrome.app/Contents/MacOS/Google Chrome",
            "Chromium.app/Contents/MacOS/Chromium",
            "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            "Brave Browser.app/Contents/MacOS/Brave Browser",
        ];
        let home = std::env::var_os("HOME").map(PathBuf::from);
        for a in apps {
            out.push(Path::new("/Applications").join(a));
            if let Some(h) = &home {
                out.push(h.join("Applications").join(a));
            }
        }
        // The plan's order: Chrome in both places first, then the others.
        out[given..].sort_by_key(|p| {
            let s = p.to_string_lossy();
            apps.iter().position(|a| s.ends_with(a)).unwrap_or(apps.len())
        });
    } else {
        let names = [
            "google-chrome",
            "google-chrome-stable",
            "chromium",
            "chromium-browser",
            "chrome",
            "chrome-headless-shell",
            "microsoft-edge",
            "brave-browser",
        ];
        let path = std::env::var_os("PATH").unwrap_or_default();
        for n in names {
            for dir in std::env::split_paths(&path) {
                if dir.is_absolute() {
                    out.push(dir.join(n));
                }
            }
        }
        out.push(PathBuf::from("/snap/bin/chromium"));
    }
    out
}

/// Whether `p` is an executable file.
pub fn executable(p: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    if !p.is_absolute() || !p.is_file() {
        return false;
    }
    let Ok(c) = std::ffi::CString::new(p.as_os_str().as_bytes()) else { return false };
    // SAFETY: access with a valid C string.
    unsafe { libc::access(c.as_ptr(), libc::X_OK) == 0 }
}

/// The first Chrome that works here (an executable file), without
/// starting it.
pub fn find(hello: &[String]) -> Avail {
    let c = candidates(hello);
    match c.iter().find(|p| executable(p)) {
        Some(p) => Avail { engine: "chrome".into(), ok: true, why: "an installed Chrome".into(), path: Some(p.to_string_lossy().into_owned()) },
        None => Avail {
            engine: "chrome".into(),
            ok: false,
            why: if hello.is_empty() {
                "no Chrome, Chromium, Edge or Brave is installed in the usual places".into()
            } else {
                format!("no Chrome at {} nor in the usual places", hello.join(", "))
            },
            path: None,
        },
    }
}

/// `<exe> --version`, at most [`VERSION_WAIT`] (only `--probe` asks).
pub fn read_version(exe: &Path) -> Option<String> {
    use std::io::Read;
    let mut child = std::process::Command::new(exe)
        .arg("--version")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    let end = Instant::now() + VERSION_WAIT;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < end => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let mut s = String::new();
    child.stdout.take()?.take(4096).read_to_string(&mut s).ok()?;
    let s = s.trim();
    (!s.is_empty()).then(|| s.to_string())
}

#[cfg(test)]
mod tests {
    use super::super::{DeviceClip, HostInput};
    use super::*;

    /// Where `FLAGS` send Chrome's sign-in, component and autofill requests: port 1
    /// is on Chrome's list of ports it never connects to, so each such
    /// request fails on this machine before any connection is tried.
    const SINK: &str = "http://127.0.0.1:1/";

    #[test]
    fn keys_map_to_windows_virtual_codes_and_their_text() {
        assert_eq!(key_desc("a", "KeyA", 0), KeyDesc { key: "a".into(), code: "KeyA".into(), vk: 65, text: "a".into() });
        assert_eq!(key_desc("A", "KeyA", MOD_SHIFT).text, "A");
        assert_eq!(key_desc("", "KeyA", MOD_SHIFT).key, "A");
        assert_eq!(key_desc("Enter", "Enter", 0), KeyDesc { key: "Enter".into(), code: "Enter".into(), vk: 13, text: "\r".into() });
        assert_eq!(key_desc("Enter", "", 0).vk, 13);
        assert_eq!(key_desc("ArrowUp", "ArrowUp", 0), KeyDesc { key: "ArrowUp".into(), code: "ArrowUp".into(), vk: 38, text: String::new() });
        assert_eq!(key_desc("F12", "F12", 0).vk, 123);
        assert_eq!(key_desc("!", "Digit1", MOD_SHIFT), KeyDesc { key: "!".into(), code: "Digit1".into(), vk: 49, text: "!".into() });
        // A shortcut types nothing.
        assert_eq!(key_desc("c", "KeyC", MOD_CTRL).text, "");
        assert_eq!(key_desc("c", "KeyC", MOD_META).text, "");
        assert_eq!(key_desc("Enter", "Enter", MOD_CTRL).text, "");
        // By key alone.
        assert_eq!(key_desc("?", "", 0).code, "Slash");
        assert_eq!(key_desc("\u{e9}", "", 0), KeyDesc { key: "\u{e9}".into(), code: String::new(), vk: 0, text: "\u{e9}".into() });
        assert_eq!(key_for_char('B'), ("KeyB".into(), 66, true));
        assert_eq!(key_for_char('~'), ("Backquote".into(), 192, true));
    }

    #[test]
    fn the_key_tables_cover_the_macos_engines_keys() {
        // Every code the macOS engine knows has a Windows code here.
        for c in ["KeyQ", "Digit6", "Equal", "BracketRight", "Quote", "Semicolon", "Backslash", "Comma", "Slash", "Period", "Backquote", "Space"] {
            assert!(PRINTABLE.iter().any(|(n, vk, _, _)| *n == c && *vk > 0), "{c}");
        }
        for c in ["Enter", "Tab", "Backspace", "Escape", "Delete", "Home", "End", "PageUp", "PageDown", "ArrowLeft", "F1", "F12"] {
            assert!(SPECIAL.iter().any(|(n, vk, _)| *n == c && *vk > 0), "{c}");
        }
        assert_eq!(PRINTABLE.len(), 48);
        assert_eq!(SPECIAL.len(), 25);
    }

    #[test]
    fn modifiers_and_buttons_map_to_devtools() {
        assert_eq!(cdp_mods(MOD_SHIFT | MOD_META), 8 | 4);
        assert_eq!(cdp_mods(MOD_CTRL | MOD_ALT), 2 | 1);
        assert_eq!(button(0), ("left", 1));
        assert_eq!(button(1), ("middle", 4));
        assert_eq!(button(2), ("right", 2));
        assert_eq!(pressed(4), "middle");
        assert_eq!(pressed(0), "none");
    }

    #[test]
    fn a_view_is_a_window_of_its_own() {
        assert_eq!(create_target_params(None), json!({ "url": "about:blank", "newWindow": true }));
    }

    /// A page without the network lives in a context of its own, whose
    /// proxy goes nowhere, for loopback addresses too.
    #[test]
    fn a_page_without_network_has_a_context_whose_proxy_goes_nowhere() {
        let p = offline_context_params();
        assert_eq!(p["proxyServer"], "http://127.0.0.1:1", "{p}");
        assert_eq!(p["proxyBypassList"], "<-loopback>", "{p}");
        let t = create_target_params(Some("C"));
        assert_eq!(t["browserContextId"], "C", "{t}");
        assert_eq!(t["newWindow"], true, "{t}");
        assert!(create_target_params(None).get("browserContextId").is_none());
    }

    /// UDP never goes through a proxy: such a page has no peer connections,
    /// from before any of its scripts; a page with the network keeps them.
    #[test]
    fn a_page_without_network_has_no_peer_connections() {
        let s = "/* page script */";
        let off = view_script(s, false);
        assert!(off.starts_with(NO_PEER_CONNECTIONS) && off.ends_with(s), "{off}");
        assert!(NO_PEER_CONNECTIONS.contains("delete window.RTCPeerConnection;"), "{NO_PEER_CONNECTIONS}");
        assert!(NO_PEER_CONNECTIONS.contains("delete window.webkitRTCPeerConnection;"), "{NO_PEER_CONNECTIONS}");
        assert_eq!(view_script(s, true), s);
    }

    /// Both the script of a page and that of a cross-site frame of it go
    /// through `view_script`.
    #[test]
    fn a_views_setup_script_follows_its_network() {
        for (network, peer) in [(false, false), (true, true)] {
            let mut v = ready_view();
            v.spec.network = network;
            let setup = setup_cmds(&mut v, "S1".into(), "/* page script */", 1.0, 0);
            let script = setup.iter().find(|(m, _, _)| *m == "Page.addScriptToEvaluateOnNewDocument").expect("the page script");
            assert_eq!(script.1["source"], view_script("/* page script */", network), "peer connections {peer}");
        }
        let (p, sent, _host) = stand_in();
        for (view, network) in [(1, false), (2, true)] {
            let mut v = ready_view();
            v.spec.network = network;
            let mut st = p.sh.lock();
            st.views.insert(view, v);
            frame_setup(&p.sh, &p.pipe, &mut st, view, "F1");
            drop(st);
            let source = (0..6).map(|_| next(&sent)).find(|m| m.method.as_deref() == Some("Page.addScriptToEvaluateOnNewDocument")).expect("the frame's script");
            assert_eq!(source.body["source"], view_script(&p.sh.script, network));
        }
    }

    /// Chrome pauses a dedicated worker while the page waits for a debugger,
    /// filter or not, so a kind left out of the filter is never let go.
    #[test]
    fn frame_attach_takes_workers() {
        let f = frame_attach();
        let kinds: Vec<&str> = f["filter"].as_array().expect("a filter").iter().filter_map(|k| k["type"].as_str()).collect();
        assert!(kinds.contains(&"iframe") && kinds.contains(&"worker"), "{f}");
    }

    /// A worker attached by a page's session runs, and that same session
    /// lets go of it: Chrome knows the session only there.
    #[test]
    fn a_worker_is_let_run_and_left_by_the_session_that_attached_it() {
        let (p, sent, _host) = stand_in();
        let ev = json!({ "sessionId": "W1", "waitingForDebugger": true, "targetInfo": { "targetId": "T9", "type": "worker", "url": "blob:x" } });
        on_cdp_event(&p.sh, &p.pipe, msg(None, Some("Target.attachedToTarget"), Some("PAGE"), ev, None));
        let run = next(&sent);
        assert_eq!((run.method.as_deref(), run.session.as_deref()), (Some("Runtime.runIfWaitingForDebugger"), Some("W1")));
        let go = next(&sent);
        assert_eq!((go.method.as_deref(), go.session.as_deref()), (Some("Target.detachFromTarget"), Some("PAGE")));
        assert_eq!(go.body["sessionId"], "W1");
    }

    /// `network = false` fails closed. A page goes into the context once
    /// Chrome has made it; until then no target exists, so nothing can run
    /// with the network. A view destroyed meanwhile gets no target, a page
    /// with the network never waits, and if Chrome refuses the context the
    /// page ends with the reason instead of running outside it.
    #[test]
    fn a_page_without_network_waits_for_its_context() {
        let spec = |network| ViewSpec { css_width: 100.0, css_height: 40.0, scale: 1.0, network, javascript: true, live: true };
        let (p, sent, _host) = stand_in();
        browser_setup(&p.pipe, &mut p.sh.lock());
        let ask = next(&sent);
        assert_eq!(ask.method.as_deref(), Some("Target.createBrowserContext"), "the first command of the setup");
        assert_eq!(ask.body, offline_context_params());
        for _ in 0..4 {
            assert_ne!(next(&sent).method.as_deref(), Some("Target.createTarget"));
        }
        p.create(1, &spec(false)).expect("the page queues");
        p.create(2, &spec(false)).expect("the page queues");
        p.destroy(2);
        p.create(3, &spec(true)).expect("a page with the network");
        let m = next(&sent);
        assert_eq!(m.method.as_deref(), Some("Target.createTarget"), "only the page with the network goes");
        assert!(m.body.get("browserContextId").is_none(), "{}", m.body);
        assert!(quiet(&sent), "no target before the context");
        on_reply(&p.sh, &p.pipe, ask.id.unwrap(), reply(json!({ "browserContextId": "C1" })));
        let m = next(&sent);
        assert_eq!(m.method.as_deref(), Some("Browser.setDownloadBehavior"), "its downloads are denied too");
        assert_eq!(m.body, json!({ "behavior": "deny", "browserContextId": "C1" }));
        let m = next(&sent);
        assert_eq!(m.method.as_deref(), Some("Target.createTarget"));
        assert_eq!(m.body, create_target_params(Some("C1")));
        assert!(matches!(p.sh.lock().pending.get(&m.id.unwrap()), Some(Action::Created(1))), "it is view 1's");
        assert!(quiet(&sent), "the destroyed view gets no target");
        p.create(4, &spec(false)).expect("the context is there");
        let m = next(&sent);
        assert_eq!(m.body, create_target_params(Some("C1")), "a later page goes at once");

        // A view that left and came back is one view to make, not two.
        let (p, sent, _host) = stand_in();
        browser_setup(&p.pipe, &mut p.sh.lock());
        let ask = next(&sent);
        (0..4).for_each(|_| drop(next(&sent)));
        p.create(1, &spec(false)).expect("the page queues");
        p.leave(1);
        p.create(1, &spec(false)).expect("the page queues again");
        on_reply(&p.sh, &p.pipe, ask.id.unwrap(), reply(json!({ "browserContextId": "C1" })));
        next(&sent);
        assert_eq!(next(&sent).method.as_deref(), Some("Target.createTarget"));
        assert!(quiet(&sent), "one target for the view");

        // Refused: the waiting page ends with the reason, a later one is
        // refused at once, and pages with the network are not touched.
        let (p, sent, host) = stand_in();
        browser_setup(&p.pipe, &mut p.sh.lock());
        let ask = next(&sent);
        (0..4).for_each(|_| drop(next(&sent)));
        p.create(1, &spec(false)).expect("the page queues");
        on_reply(&p.sh, &p.pipe, ask.id.unwrap(), msg(ask.id, None, None, Value::Null, Some("no contexts here")));
        assert!(quiet(&sent), "no page without its context");
        let words = "Chrome could not keep the page off the network: no contexts here";
        match host.recv_timeout(Duration::from_secs(5)) {
            Ok(HostInput::Engine(EngineEvent::Crashed { view: 1, reason })) => assert_eq!(reason, words),
            _ => panic!("the page ends with the reason"),
        }
        assert_eq!(p.create(2, &spec(false)).unwrap_err(), words);
        assert!(!p.sh.lock().views.contains_key(&2), "the view goes");
        p.create(3, &spec(true)).expect("a page with the network");
        assert_eq!(next(&sent).method.as_deref(), Some("Target.createTarget"));
        // An answer without an id is a refusal too.
        let (p, sent, host) = stand_in();
        browser_setup(&p.pipe, &mut p.sh.lock());
        let ask = next(&sent);
        (0..4).for_each(|_| drop(next(&sent)));
        p.create(1, &spec(false)).expect("the page queues");
        on_reply(&p.sh, &p.pipe, ask.id.unwrap(), reply(json!({})));
        assert!(quiet(&sent), "no page without its context");
        assert!(matches!(host.recv_timeout(Duration::from_secs(5)), Ok(HostInput::Engine(EngineEvent::Crashed { view: 1, .. }))));
    }

    /// A `Proc` on a stand-in for Chrome: /bin/sh copies every command back,
    /// so what `sent` gets is what the engine sent; nothing answers until
    /// the test calls `on_reply`. Its input ends with the test.
    fn stand_in() -> (StandIn, mpsc::Receiver<Incoming>, mpsc::Receiver<HostInput>) {
        let (host_tx, host) = mpsc::channel();
        let (sent_tx, sent) = mpsc::channel();
        let sent_tx = Mutex::new(sent_tx);
        let handler: cdp::Handler = Box::new(move |_, ev| {
            if let Event::Msg(m) = ev {
                let _ = sent_tx.lock().unwrap().send(m);
            }
        });
        let args = ["-c".to_string(), "cat <&3 >&4".to_string()];
        let pipe = Pipe::spawn(Path::new("/bin/sh"), &args, &[], handler).expect("spawn /bin/sh");
        let sh = Arc::new(Shared {
            st: Mutex::new(State::default()),
            cv: Condvar::new(),
            iq: Condvar::new(),
            tx: HostTx::new(host_tx, Arc::new(|| {})),
            script: "/* page script */".into(),
            real: 1.0,
            pad: 0,
            decode: Mutex::new(None),
        });
        let proc = Proc { id: 0, real: 1.0, sh, pipe, path: "/bin/sh".into(), profile: "/nonexistent".into(), home: None, guard: None, down: false };
        (StandIn(proc), sent, host)
    }

    struct StandIn(Proc);

    impl std::ops::Deref for StandIn {
        type Target = Proc;
        fn deref(&self) -> &Proc {
            &self.0
        }
    }

    impl Drop for StandIn {
        fn drop(&mut self) {
            self.0.pipe.close_input();
            self.0.pipe.kill();
        }
    }

    fn next(sent: &mpsc::Receiver<Incoming>) -> Incoming {
        sent.recv_timeout(Duration::from_secs(5)).expect("a command")
    }

    fn quiet(sent: &mpsc::Receiver<Incoming>) -> bool {
        sent.recv_timeout(Duration::from_millis(100)).is_err()
    }

    /// A Chrome that has not answered its version within the first wait,
    /// and still runs, is waited for and used; one that never answers fails
    /// at the cap, saying how long it ran.
    #[test]
    fn a_chrome_slow_to_answer_its_version_is_waited_for_while_it_runs() {
        let (p, sent, _host) = stand_in();
        let p = Arc::new(p);
        let answerer = {
            let p = Arc::clone(&p);
            std::thread::spawn(move || {
                // the first ask goes unanswered past the first wait; the second is answered, then the filter
                let first = next(&sent);
                assert_eq!(first.method.as_deref(), Some("Browser.getVersion"));
                let second = next(&sent);
                assert_eq!(second.method.as_deref(), Some("Browser.getVersion"));
                on_reply(&p.sh, &p.pipe, second.id.unwrap(), reply(json!({ "product": "HeadlessChrome/156.0" })));
                let filter = next(&sent);
                on_reply(&p.sh, &p.pipe, filter.id.unwrap(), reply(json!({})));
            })
        };
        let got = p.start_within(Duration::from_millis(200), Duration::from_secs(10));
        answerer.join().unwrap();
        assert_eq!(got.map(|(v, f)| (v, f)), Ok(("HeadlessChrome/156.0".to_string(), true)));

        let (q, sent2, _host2) = stand_in();
        let t = Instant::now();
        let e = q.start_within(Duration::from_millis(200), Duration::from_millis(600)).expect_err("never answered");
        assert!(t.elapsed() >= Duration::from_millis(550), "gave up after {:?}", t.elapsed());
        assert!(e.starts_with("Chrome did not answer Browser.getVersion") && e.contains("while it ran"), "{e}");
        drop(sent2);
    }

    fn reply(result: Value) -> Incoming {
        msg(Some(1), None, None, result, None)
    }

    fn msg(id: Option<u64>, method: Option<&str>, session: Option<&str>, body: Value, error: Option<&str>) -> Incoming {
        Incoming { id, method: method.map(str::to_string), session: session.map(str::to_string), body, error: error.map(str::to_string) }
    }

    #[test]
    fn document_urls_match_without_their_fragment() {
        assert!(same_doc("https://jupynvim.invalid/doc", "https://jupynvim.invalid/doc"));
        assert!(same_doc("https://example.com/", "https://example.com"));
        assert!(same_doc("https://x.org/a#top", "https://x.org/a"));
        assert!(!same_doc("https://x.org/a", "https://x.org/b"));
    }

    /// A PNG of `w` x `h` pixels of `color` type, each pixel `px`.
    fn png_of(w: u32, h: u32, ct: png::ColorType, px: &[u8]) -> String {
        let mut out = Vec::new();
        {
            let mut e = png::Encoder::new(&mut out, w, h);
            e.set_color(ct);
            e.set_depth(png::BitDepth::Eight);
            let mut wr = e.write_header().unwrap();
            let data: Vec<u8> = px.iter().copied().cycle().take(px.len() * (w * h) as usize).collect();
            wr.write_image_data(&data).unwrap();
        }
        base64::engine::general_purpose::STANDARD.encode(out)
    }

    #[test]
    fn screenshots_decode_to_straight_rgba_of_their_own_size() {
        let (m, w, h) = decode_png(&png_of(3, 2, png::ColorType::Rgba, &[255, 0, 0, 128])).unwrap();
        assert_eq!((w, h), (3, 2));
        assert_eq!(m.as_slice(), [255, 0, 0, 128].repeat(6).as_slice());
        // An opaque RGB screenshot gets alpha 255.
        let (m, w, h) = decode_png(&png_of(2, 2, png::ColorType::Rgb, &[1, 2, 3])).unwrap();
        assert_eq!((w, h), (2, 2));
        assert_eq!(m.as_slice(), [1, 2, 3, 255].repeat(4).as_slice());
        // Grey with alpha becomes RGBA.
        let (m, w, h) = decode_png(&png_of(2, 1, png::ColorType::GrayscaleAlpha, &[9, 200])).unwrap();
        assert_eq!((w, h), (2, 1));
        assert_eq!(m.as_slice(), [9, 9, 9, 200].repeat(2).as_slice());
        assert!(decode_png("not base64!").unwrap_err().contains("base64"));
        assert!(decode_png("aGVsbG8=").unwrap_err().contains("PNG"));
    }

    /// A screenshot of `w` x `h` pixels of one colour for a view whose
    /// viewport is expected to be `vw` x `vh`, to cut `rect` out of at
    /// `scale`.
    fn shot_of(w: u32, h: u32, vw: u32, vh: u32, rect: [f64; 4], scale: f64) -> Shot {
        Shot { view: 1, token: 1, vw, vh, rect, scale, data: png_of(w, h, png::ColorType::Rgba, &[9, 8, 7, 255]) }
    }

    /// The frame is cut out of the screenshot Chrome took, whatever its
    /// own rounding of the viewport made it: never an error for a size
    /// within a pixel of the viewport's, never a pixel that is not the
    /// screenshot's.
    #[test]
    fn a_frame_is_cut_out_of_the_screenshot_at_its_own_size() {
        let frame = |s: &Shot| cut_shot(s).map(|f| (f.width, f.height, f.stride));
        // 1133.33 CSS px at 1.75: the viewport is 1134 CSS px, which Chrome
        // makes 1985 pixels; the frame is round(1133.33 x 1.75) = 1983.
        assert_eq!(frame(&shot_of(1985, 163, 1985, 163, [0.0, 0.0, 1133.33, 93.0], 1.75)), Ok((1983, 163, 1983 * 4)));
        // A pixel more or less than the viewport's rounding each way.
        assert_eq!(frame(&shot_of(1984, 164, 1985, 163, [0.0, 0.0, 1133.33, 93.0], 1.75)), Ok((1983, 163, 1983 * 4)));
        // A clip that ends at the right and bottom edges from a fractional
        // origin: 13 x 50 pixels of a 251 x 64 screenshot.
        assert_eq!(frame(&shot_of(251, 64, 251, 64, [190.125, 10.5, 10.25, 40.0], 1.25)), Ok((13, 50, 13 * 4)));
        // A screenshot one pixel short of the frame: its last column and
        // row repeat.
        let f = cut_shot(&shot_of(139, 59, 140, 60, [0.0, 0.0, 93.0, 40.0], 1.5)).unwrap();
        assert_eq!((f.width, f.height), (140, 60));
        let Pixels::Shm(m) = f.data else { panic!("a frame region") };
        assert_eq!(m.as_slice(), [9, 8, 7, 255].repeat(140 * 60).as_slice());
        // Two pixels off the viewport's size is not this view's screenshot.
        let e = frame(&shot_of(1987, 163, 1985, 163, [0.0, 0.0, 1133.33, 93.0], 1.75)).unwrap_err();
        assert!(e.contains("1987 x 163") && e.contains("1985 x 163"), "{e}");
    }

    #[test]
    fn candidates_start_with_the_hellos_list() {
        let c = candidates(&["/opt/my/chrome".to_string()]);
        assert_eq!(c[0], PathBuf::from("/opt/my/chrome"));
        if cfg!(target_os = "macos") {
            assert_eq!(c[1], PathBuf::from("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"));
            assert!(c[2].ends_with("Applications/Google Chrome.app/Contents/MacOS/Google Chrome"));
            assert!(c.last().unwrap().to_string_lossy().contains("Brave Browser"));
        } else {
            assert_eq!(c.last().unwrap(), &PathBuf::from("/snap/bin/chromium"));
        }
        assert!(!executable(Path::new("relative/chrome")));
        assert!(!executable(Path::new("/nonexistent/chrome")));
        assert!(executable(Path::new("/bin/sh")));
        assert!(!find(&["/nonexistent/chrome".into()]).why.is_empty());
    }

    #[test]
    fn messages_from_chrome_log_their_ids_never_their_data() {
        let s = Some("82CCA755EE6CF75ED4CD46F57E491F99");
        let nav = json!({ "frameId": "E964", "isDownload": false, "loaderId": "317C" });
        assert_eq!(incoming_line(&msg(Some(17), None, s, nav, None)).unwrap(), "reply 17 loaderId=317C frameId=E964 [82CCA755]");
        // A screenshot's data stays out.
        let shot = json!({ "data": "iVBORw0KGgo".repeat(100_000) });
        assert_eq!(incoming_line(&msg(Some(30), None, s, shot, None)).unwrap(), "reply 30 [82CCA755]");
        let failed = msg(Some(5), None, None, Value::Null, Some("No target with given id found"));
        assert_eq!(incoming_line(&failed).unwrap(), "reply 5 error No target with given id found");
        let ev = json!({ "frameId": "E964", "loaderId": "317C", "name": "load", "timestamp": 1.5 });
        assert_eq!(
            incoming_line(&msg(None, Some("Page.lifecycleEvent"), s, ev, None)).unwrap(),
            "Page.lifecycleEvent name=load loaderId=317C frameId=E964 [82CCA755]"
        );
        // A long URL is cut; a main frame has no parent to name.
        let url = format!("https://jupynvim.invalid/{}", "a".repeat(1000));
        let ev = json!({ "frame": { "id": "E964", "loaderId": "317C", "url": url, "secureContextType": "Secure" } });
        let line = incoming_line(&msg(None, Some("Page.frameNavigated"), s, ev, None)).unwrap();
        assert_eq!(line, format!("Page.frameNavigated frame.id=E964 frame.loaderId=317C frame.url={} [82CCA755]", &url[..200]));
        let ev = json!({ "sessionId": "D1307E98AA", "targetInfo": { "targetId": "T1", "type": "page", "openerId": "" }, "waitingForDebugger": true });
        assert_eq!(
            incoming_line(&msg(None, Some("Target.attachedToTarget"), None, ev, None)).unwrap(),
            "Target.attachedToTarget sessionId=D1307E98AA targetInfo.targetId=T1 targetInfo.type=page targetInfo.openerId= waitingForDebugger=true"
        );
        let ev = json!({ "context": { "id": 1, "origin": "https://jupynvim.invalid" } });
        assert_eq!(incoming_line(&msg(None, Some("Runtime.executionContextCreated"), s, ev, None)).unwrap(), "Runtime.executionContextCreated [82CCA755]");
        assert_eq!(clip("\u{e9}\u{e9}", 3), "\u{e9}");
    }

    /// A view's commands wait for its session and then for every answer to
    /// that session's setup, and go in the order they came: the hang of a
    /// navigation that committed before the page applied its setup.
    #[test]
    fn a_clip_is_cropped_from_the_whole_viewport() {
        // A 4 x 3 viewport whose pixel at (x, y) holds x, y, 7, 255.
        let mut m = shm::create(4 * 3 * 4).expect("shm");
        for y in 0..3u8 {
            for x in 0..4u8 {
                let i = (y as usize * 4 + x as usize) * 4;
                m.as_mut_slice()[i..i + 4].copy_from_slice(&[x, y, 7, 255]);
            }
        }
        let clip = |x, y, w, h| DeviceClip { x, y, w, h, have_w: w, have_h: h };
        let c = crop_region(m, 4, 3, &clip(1, 1, 2, 2)).expect("a crop inside");
        assert_eq!(c.as_slice(), &[1, 1, 7, 255, 2, 1, 7, 255, 1, 2, 7, 255, 2, 2, 7, 255]);
        let whole = shm::create(4 * 3 * 4).expect("shm");
        assert_eq!(crop_region(whole, 4, 3, &clip(0, 0, 4, 3)).expect("all of it").as_slice().len(), 48);
        let m = shm::create(4 * 3 * 4).expect("shm");
        assert!(crop_region(m, 4, 3, &clip(3, 0, 2, 1)).unwrap_err().contains("not inside"));
    }

    #[test]
    fn view_commands_wait_until_the_whole_setup_answered() {
        let spec = ViewSpec { css_width: 100.0, css_height: 40.0, scale: 1.0, network: false, javascript: true, live: false };
        let mut v = CView {
            spec,
            target: None,
            session: None,
            queued: Vec::new(),
            setup_left: 0,
            doc: None,
            doc_url: String::new(),
            doc_wanted: false,
            load: Load::default(),
            crashed: false,
            input: InputQueue::new(),
            shot: false,
            after_shot: VecDeque::new(),
            metrics_out: 0,
            after_metrics: VecDeque::new(),
            media_screen: false,
            focus: PageFocus::default(),
        };
        assert_eq!(v.ready(), None, "no session yet");
        v.queued.push(("Page.navigate", json!({ "url": "https://jupynvim.invalid/doc" }), None));
        // The claim sends the setup alone, and the page runs only with its
        // last command.
        let setup: Vec<&str> = setup_cmds(&mut v, "S1".into(), "/* page script */", 1.0, 0).into_iter().map(|(m, _, _)| m).collect();
        assert_eq!(setup.len(), 11, "{setup:?}");
        assert_eq!(setup[0], "Page.enable");
        assert!(setup.contains(&"Target.setAutoAttach"), "cross-site frames are attached: {setup:?}");
        assert_eq!(setup.last(), Some(&"Runtime.runIfWaitingForDebugger"));
        assert!(!setup.contains(&"Page.navigate"), "the queued navigation waits: {setup:?}");
        assert_eq!(v.queued.len(), 1);
        assert_eq!(v.ready(), None, "the setup has not answered");
        v.queued.push(("Emulation.setDeviceMetricsOverride", json!({}), None));
        for _ in 0..10 {
            assert!(v.setup_answered().is_empty());
        }
        assert_eq!(v.ready(), None, "one setup answer is still to come");
        let sent: Vec<&str> = v.setup_answered().into_iter().map(|(m, _, _)| m).collect();
        assert_eq!(sent, ["Page.navigate", "Emulation.setDeviceMetricsOverride"], "the queue, in order, after the last answer");
        assert_eq!(v.ready(), Some("S1"), "then commands go at once");
        assert!(v.queued.is_empty());
        assert!(v.setup_answered().is_empty(), "a stray answer sends nothing");
    }

    /// One screenshot of a view in flight at a time: a second one and a
    /// metrics change wait for its answer; input goes at once unless one
    /// of those waits, then behind it; scripts never wait.
    #[test]
    fn a_view_has_one_screenshot_in_flight_and_changes_its_metrics_between_them() {
        let spec = ViewSpec { css_width: 100.0, css_height: 40.0, scale: 2.0, network: false, javascript: true, live: true };
        let mut v = CView {
            spec,
            target: None,
            session: Some("S1".into()),
            queued: Vec::new(),
            setup_left: 0,
            doc: None,
            doc_url: String::new(),
            doc_wanted: false,
            load: Load::default(),
            crashed: false,
            input: InputQueue::new(),
            shot: false,
            after_shot: VecDeque::new(),
            metrics_out: 0,
            after_metrics: VecDeque::new(),
            media_screen: false,
            focus: PageFocus::default(),
        };
        let q = |m: &'static str, k: i64| (m, json!({ "k": k }), None);
        let names = |go: Vec<Queued>| go.into_iter().map(|(m, p, _)| format!("{m} {}", p["k"])).collect::<Vec<_>>();
        const MOUSE: &str = "Input.dispatchMouseEvent";
        assert!(v.admit(q(CAPTURE, 1)).is_some(), "the first screenshot goes");
        assert!(v.shot);
        assert!(v.admit(q("Runtime.evaluate", 2)).is_some(), "a script goes at once");
        assert!(v.admit(q(MOUSE, 4)).is_some(), "input goes at once while nothing waits");
        assert!(v.admit(q(METRICS, 5)).is_none(), "a metrics change waits");
        assert!(v.admit(q("Input.dispatchKeyEvent", 6)).is_none(), "input waits behind it");
        assert!(v.admit(q("Runtime.evaluate", 7)).is_some(), "a script still goes at once");
        assert!(v.admit(q(CAPTURE, 8)).is_none(), "a second screenshot waits");
        assert!(v.admit(q("Input.insertText", 9)).is_none(), "and what follows it");
        assert!(v.admit(q(METRICS, 10)).is_none());
        assert_eq!(names(v.shot_answered()), [format!("{METRICS} 5"), "Input.dispatchKeyEvent 6".into(), format!("{CAPTURE} 8")], "in order, up to the next screenshot");
        assert!(v.shot, "the second is in flight");
        assert!(v.admit(q(MOUSE, 11)).is_none(), "input still waits behind what waits");
        assert_eq!(names(v.shot_answered()), ["Input.insertText 9".to_string(), format!("{METRICS} 10"), format!("{MOUSE} 11")]);
        assert!(!v.shot && v.after_shot.is_empty());
        assert!(v.admit(q(METRICS, 12)).is_some(), "with none in flight a metrics change goes");
        assert!(v.admit(q(MOUSE, 13)).is_some(), "and input");
        assert!(v.shot_answered().is_empty(), "a stray answer sends nothing");
        // A metrics change's wheel factor stays behind it.
        let scales = |k: i64| ("Runtime.evaluate", json!({ "k": k }), Some(Action::Scales));
        assert!(v.admit(scales(14)).is_some(), "with nothing waiting it goes");
        assert!(v.admit(q(CAPTURE, 15)).is_some());
        assert!(v.admit(q(METRICS, 16)).is_none());
        assert!(v.admit(scales(17)).is_none(), "behind the metrics change that waits");
        assert!(v.admit(q(MOUSE, 18)).is_none(), "and input behind it");
        assert_eq!(names(v.shot_answered()), [format!("{METRICS} 16"), "Runtime.evaluate 17".into(), format!("{MOUSE} 18")]);
    }

    /// A ready view of session `S1` at scale 2 with nothing queued.
    fn ready_view() -> CView {
        let spec = ViewSpec { css_width: 200.0, css_height: 200.0, scale: 2.0, network: false, javascript: true, live: true };
        CView {
            spec,
            target: None,
            session: Some("S1".into()),
            queued: Vec::new(),
            setup_left: 0,
            doc: None,
            doc_url: String::new(),
            doc_wanted: false,
            load: Load::default(),
            crashed: false,
            input: InputQueue::new(),
            shot: false,
            after_shot: VecDeque::new(),
            metrics_out: 0,
            after_metrics: VecDeque::new(),
            media_screen: false,
            focus: PageFocus::default(),
        }
    }

    /// A live view's focus change on Chrome (the page keeps it): it goes
    /// once Chrome answered the input sent before it, registers the script
    /// that starts new documents without the focus (and removes it when the
    /// focus comes back), runs `_focus` in the page, and the input after it
    /// waits for the page's acknowledgement.
    #[test]
    fn a_live_views_focus_change_follows_its_input_and_sets_its_new_documents() {
        let (p, sent, _host) = stand_in();
        {
            let mut st = p.sh.lock();
            st.views.insert(1, ready_view());
            st.sessions.insert("S1".into(), 1);
        }
        let ev = |kind| InputEvent { kind, x: 5.0, y: 5.0, button: 0, buttons: 0, clicks: 1, mods: 0, dx: 0.0, dy: 0.0, key: String::new(), code: String::new(), text: String::new() };
        p.input(1, &ev(InputKind::MouseDown));
        let press = next(&sent);
        assert_eq!(press.method.as_deref(), Some("Input.dispatchMouseEvent"));
        p.input(1, &ev(InputKind::Blur));
        assert!(quiet(&sent), "the blur waits for Chrome's answer to the press");
        on_reply(&p.sh, &p.pipe, press.id.unwrap(), reply(json!({})));
        let add = next(&sent);
        assert_eq!((add.method.as_deref(), add.body["source"].as_str()), (Some("Page.addScriptToEvaluateOnNewDocument"), Some(FOCUS_OFF)), "new documents start without the focus");
        let blur = next(&sent);
        assert_eq!((blur.method.as_deref(), blur.body["expression"].as_str()), (Some("Runtime.evaluate"), Some("window.jupynvim && jupynvim._focus(false)")));
        p.input(1, &ev(InputKind::MouseUp));
        assert!(quiet(&sent), "the release waits for the page's acknowledgement of the blur");
        let ack = |k: &str| msg(None, Some("Runtime.bindingCalled"), Some("S1"), json!({ "name": "__jnvPost", "payload": format!("{{\"t\":\"iack\",\"k\":\"{k}\"}}") }), None);
        on_cdp_event(&p.sh, &p.pipe, ack("blur"));
        let up = next(&sent);
        assert_eq!(up.method.as_deref(), Some("Input.dispatchMouseEvent"), "then the release");
        on_reply(&p.sh, &p.pipe, add.id.unwrap(), reply(json!({ "identifier": "7" })));
        p.input(1, &ev(InputKind::Focus));
        assert!(quiet(&sent), "the regain waits for the release's answer");
        on_reply(&p.sh, &p.pipe, up.id.unwrap(), reply(json!({})));
        let rm = next(&sent);
        assert_eq!((rm.method.as_deref(), rm.body["identifier"].as_str()), (Some("Page.removeScriptToEvaluateOnNewDocument"), Some("7")), "new documents start focused again");
        let focus = next(&sent);
        assert_eq!(focus.body["expression"].as_str(), Some("window.jupynvim && jupynvim._focus(true)"));
        on_cdp_event(&p.sh, &p.pipe, ack("focus"));
        assert!(quiet(&sent));
        assert!(p.sh.lock().views[&1].focus.on);
    }

    /// A view's `_painted` goes once every metrics change of
    /// the view was answered (Chrome answers one once it applied it), and
    /// asks for the viewport as it is then: one at once when none is out,
    /// one behind a resize, behind a resize that waits for a screenshot,
    /// behind a rescale's media flip (whose change listeners then come
    /// before the paint), behind two changes, and behind the setup, whose
    /// own metrics change is answered before the view is ready; a
    /// destroyed view's waiting paint goes nowhere.
    #[test]
    fn a_paint_goes_once_the_views_metrics_changes_are_answered() {
        let expr = |m: &Incoming| (m.method.clone().unwrap_or_default(), m.body["expression"].as_str().unwrap_or("").to_string());
        let painted = |t: &str| ("Runtime.evaluate".to_string(), format!("jupynvim._painted(\"{t}\",-1,-1)"));
        let (p, sent, _host) = stand_in();
        p.sh.lock().views.insert(5, ready_view());
        p.paint(5, "7");
        assert_eq!(expr(&next(&sent)), painted("7"), "none out: at once");
        // The stand-in's real scale is 1: at 2 and 1.5 each metrics change
        // comes with the view's size as drawn, answered before the paint.
        let size = |sent: &mpsc::Receiver<Incoming>, w: u32, h: u32| {
            let s = next(sent);
            assert_eq!((s.method.as_deref(), &s.body), (Some(VISIBLE), &json!({ "width": w, "height": h })), "the view's size");
            s
        };
        p.resize(5, 93.0, 40.0, 2.0);
        let m = next(&sent);
        assert_eq!(m.method.as_deref(), Some(METRICS));
        let vs = size(&sent, 186, 80);
        p.paint(5, "8");
        assert!(quiet(&sent), "behind the resize");
        on_reply(&p.sh, &p.pipe, m.id.unwrap(), reply(json!({})));
        assert!(quiet(&sent), "and behind the view's size");
        on_reply(&p.sh, &p.pipe, vs.id.unwrap(), reply(json!({})));
        assert_eq!(expr(&next(&sent)), painted("8"), "once both were answered");
        p.snapshot(5, [0.0, 0.0, 10.0, 10.0], 1);
        let shot = next(&sent);
        assert_eq!(shot.method.as_deref(), Some(CAPTURE));
        p.resize(5, 94.0, 40.0, 2.0);
        p.paint(5, "9");
        assert!(quiet(&sent), "the resize waits for the screenshot, the paint for the resize");
        on_reply(&p.sh, &p.pipe, shot.id.unwrap(), reply(json!({})));
        let m = next(&sent);
        assert_eq!(m.method.as_deref(), Some(METRICS), "after the screenshot");
        let vs = size(&sent, 188, 80);
        assert!(quiet(&sent), "the paint still waits");
        on_reply(&p.sh, &p.pipe, m.id.unwrap(), reply(json!({})));
        on_reply(&p.sh, &p.pipe, vs.id.unwrap(), reply(json!({})));
        assert_eq!(expr(&next(&sent)), painted("9"));
        let flip = |sent: &mpsc::Receiver<Incoming>, media: &str| {
            let f = next(sent);
            assert_eq!((f.method.as_deref(), &f.body), (Some("Emulation.setEmulatedMedia"), &json!({ "media": media })), "the media flip");
        };
        p.resize(5, 94.0, 40.0, 1.5);
        let m = next(&sent);
        assert_eq!(m.method.as_deref(), Some(METRICS), "a rescale");
        let vs = size(&sent, 141, 60);
        assert!(expr(&next(&sent)).1.starts_with("jupynvim._scales("));
        p.paint(5, "10");
        assert!(quiet(&sent));
        on_reply(&p.sh, &p.pipe, m.id.unwrap(), reply(json!({})));
        flip(&sent, "screen");
        assert!(quiet(&sent), "the view's size is still out");
        on_reply(&p.sh, &p.pipe, vs.id.unwrap(), reply(json!({})));
        assert_eq!(expr(&next(&sent)), painted("10"), "after the media flip");
        p.resize(5, 95.0, 40.0, 1.5);
        let m2 = next(&sent);
        let vs2 = size(&sent, 142, 60);
        p.resize(5, 95.0, 40.0, 2.0);
        let m3 = next(&sent);
        let vs3 = size(&sent, 190, 80);
        assert!(expr(&next(&sent)).1.starts_with("jupynvim._scales("));
        p.paint(5, "11");
        on_reply(&p.sh, &p.pipe, m3.id.unwrap(), reply(json!({})));
        flip(&sent, "");
        assert!(quiet(&sent), "one metrics change is still out");
        on_reply(&p.sh, &p.pipe, m2.id.unwrap(), reply(json!({})));
        on_reply(&p.sh, &p.pipe, vs3.id.unwrap(), reply(json!({})));
        assert!(quiet(&sent), "one size is still out");
        on_reply(&p.sh, &p.pipe, vs2.id.unwrap(), reply(json!({})));
        assert_eq!(expr(&next(&sent)), painted("11"), "once all were answered");
        p.resize(5, 95.0, 40.0, 1.0);
        let m4 = next(&sent);
        assert_eq!((m4.method.as_deref(), m4.body.get("dontSetVisibleSize")), (Some(METRICS), None), "at the real scale Chrome sizes the view");
        assert!(expr(&next(&sent)).1.starts_with("jupynvim._scales("), "no size of its own before the scales");
        on_reply(&p.sh, &p.pipe, m4.id.unwrap(), reply(json!({})));
        flip(&sent, "screen");
        p.resize(5, 96.0, 40.0, 1.5);
        let m = next(&sent);
        p.paint(5, "12");
        p.destroy(5);
        while !quiet(&sent) {}
        on_reply(&p.sh, &p.pipe, m.id.unwrap(), reply(json!({})));
        assert!(quiet(&sent), "a destroyed view's paint goes nowhere");

        let (p, sent, _host) = stand_in();
        let mut v = ready_view();
        v.session = None;
        p.sh.lock().views.insert(6, v);
        claim(&p.sh, &p.pipe, &mut p.sh.lock(), 6, "S2".into());
        // 11 commands and, the view being at 2 in a Chrome at 1, its size.
        let setup: Vec<Incoming> = (0..12).map(|_| next(&sent)).collect();
        assert!(quiet(&sent), "the setup alone");
        let i = setup.iter().position(|m| m.method.as_deref() == Some(METRICS)).expect("the setup's metrics");
        assert_eq!(setup[i + 1].method.as_deref(), Some(VISIBLE), "the view's size right after them");
        p.paint(6, "13");
        assert!(quiet(&sent));
        let (metrics, rest): (Vec<Incoming>, Vec<Incoming>) = setup.into_iter().partition(|m| m.method.as_deref() == Some(METRICS));
        assert_eq!(metrics.len(), 1, "one metrics change in the setup");
        on_reply(&p.sh, &p.pipe, metrics[0].id.unwrap(), reply(json!({})));
        assert!(quiet(&sent), "the setup is not answered yet");
        let last = rest.len() - 1;
        for (i, m) in rest.iter().enumerate() {
            on_reply(&p.sh, &p.pipe, m.id.unwrap(), reply(json!({})));
            if i < last {
                assert!(quiet(&sent), "setup answer {i}");
            }
        }
        assert_eq!(p.sh.lock().views[&6].ready(), Some("S2"), "ready once the whole setup answered");
        assert_eq!(expr(&next(&sent)), painted("13"), "then the paint");
    }

    /// A page with the network never asks the resolver for a host under
    /// `invalid` (the helper's own origin among them): the request fails
    /// as the lookup would. Other hosts, and other schemes, go on.
    #[test]
    fn hosts_under_invalid_never_resolve() {
        for u in [
            "https://jupynvim.invalid/favicon.ico",
            "https://jupynvim.invalid",
            "http://a.b.INVALID:8080/x?y",
            "wss://user:pw@jupynvim.invalid./s",
            "https://invalid/",
            "HTTPS://Jupynvim.Invalid#f",
            "https://jupynvim.invalid\\x",
        ] {
            assert!(never_resolves(u), "{u}");
        }
        for u in [
            "https://example.com/favicon.ico",
            "https://invalid.example.com/",
            "https://jupynvim.invalidx/",
            "https://example.com/a.invalid",
            "https://example.com/?h=x.invalid",
            "https://x.invalid@example.com/",
            "http://[::1]:8080/",
            "data:,x.invalid",
            "blob:https://jupynvim.invalid/1",
            "about:blank",
            "ftp://x.invalid/",
        ] {
            assert!(!never_resolves(u), "{u}");
        }
    }

    /// A navigation ends a screenshot in flight without an answer.
    #[test]
    fn a_load_waits_for_the_screenshot_in_flight() {
        let mut v = CView {
            spec: ViewSpec { css_width: 100.0, css_height: 100.0, scale: 1.0, live: true, network: true, javascript: true },
            target: None,
            session: Some("S1".into()),
            queued: Vec::new(),
            setup_left: 0,
            doc: None,
            doc_url: String::new(),
            doc_wanted: false,
            load: Load::default(),
            crashed: false,
            input: InputQueue::new(),
            shot: false,
            after_shot: VecDeque::new(),
            metrics_out: 0,
            after_metrics: VecDeque::new(),
            media_screen: false,
            focus: PageFocus::default(),
        };
        let q = |m: &'static str, k: i64| (m, json!({ "k": k }), None);
        assert!(v.admit(q(CAPTURE, 1)).is_some(), "the screenshot goes");
        assert!(v.admit(q(NAVIGATE, 2)).is_none(), "the load waits for its answer");
        let go = v.shot_answered();
        assert_eq!(go.iter().map(|q| q.0).collect::<Vec<_>>(), [NAVIGATE], "and goes then");
        assert!(!v.shot);
        assert!(v.admit(q(NAVIGATE, 3)).is_some(), "with none in flight it goes at once");
    }

    /// A view that moves to another Chrome: each screenshot of it, in
    /// flight or waiting, is taken back (the host gets an error for each),
    /// nothing is left to send on its session, another view's stay, and
    /// Chrome's late answer finds nothing.
    #[test]
    fn a_moved_views_screenshots_are_answered_and_nothing_stays_on_its_session() {
        let shot = |view, token| Action::Shot { view, token, vw: 400, vh: 400, rect: [0.0, 0.0, 400.0, 400.0], scale: 1.0 };
        let mut st = State::default();
        let mut v = ready_view();
        v.target = Some("T1".into());
        v.shot = true;
        v.after_shot.push_back((METRICS, json!({}), Some(Action::Metrics { view: 5, rescaled: true })));
        v.after_shot.push_back((CAPTURE, json!({}), Some(shot(5, 12))));
        v.queued.push((CAPTURE, json!({}), Some(shot(5, 13))));
        st.views.insert(5, v);
        st.views.insert(6, ready_view());
        st.sessions.insert("S1".into(), 5);
        st.targets.insert("T1".into(), 5);
        st.frames.insert("F1".into(), 5);
        st.pending.insert(100, shot(5, 11));
        st.pending.insert(101, shot(6, 21));
        st.pending.insert(102, Action::Setup("resize"));
        let (target, mut tokens) = leave(&mut st, 5);
        tokens.sort_unstable();
        assert_eq!(tokens, [11, 12, 13], "each screenshot of the view");
        assert_eq!(target.as_deref(), Some("T1"), "its page is to close");
        assert!(!st.views.contains_key(&5) && st.sessions.is_empty() && st.targets.is_empty() && st.frames.is_empty());
        assert!(st.views.contains_key(&6), "the other view stays");
        assert!(matches!(st.pending.get(&101), Some(Action::Shot { view: 6, token: 21, .. })), "its screenshot too");
        assert!(st.pending.contains_key(&102));
        assert!(!st.pending.contains_key(&100), "the late answer finds nothing");
        assert!(route(&mut st, 5, (CAPTURE, json!({}), None)).is_none(), "nothing more goes on the session");
    }

    /// A view at its Chrome's real scale is emulated for size
    /// only; one whose scale changed stays under the emulation each
    /// screenshot sets (`scale` the rest of its scale over the real one).
    #[test]
    fn a_view_is_emulated_for_size_at_its_chromes_scale_and_steadily_at_another() {
        let spec = ViewSpec { css_width: 799.5, css_height: 40.0, scale: 2.0, network: false, javascript: true, live: true };
        assert_eq!(metrics(&spec, 2.0, 0), json!({ "width": 800, "height": 40, "deviceScaleFactor": 0, "scale": 1, "mobile": false }));
        assert_eq!(metrics(&spec, 1.0, 0), json!({ "width": 800, "height": 40, "deviceScaleFactor": 2.0, "scale": 2.0, "mobile": false, "dontSetVisibleSize": true }));
        assert_eq!(metrics(&spec, 1.5, 0), json!({ "width": 800, "height": 40, "deviceScaleFactor": 2.0, "scale": 2.0 / 1.5, "mobile": false, "dontSetVisibleSize": true }));
        // The view as drawn, as Chrome sizes it for a screenshot: none at
        // the real scale; 0.5 to 2 (E54's live view) four times its size.
        assert_eq!(visible_size(&spec, 2.0, 0), None);
        assert_eq!(visible_size(&spec, 1.0, 0), Some(json!({ "width": 1600, "height": 80 })));
        assert_eq!(visible_size(&spec, 1.5, 0), Some(json!({ "width": 1066, "height": 53 })));
        let e54 = ViewSpec { css_width: 200.0, css_height: 200.0, scale: 2.0, network: false, javascript: true, live: true };
        assert_eq!(visible_size(&e54, 0.5, 0), Some(json!({ "width": 800, "height": 800 })));
        assert_eq!(visible_size(&e54, 0.5, 2), Some(json!({ "width": 808, "height": 808 })), "the tests' pad too");
        assert!(!FLAGS.iter().any(|f| f.starts_with("--force-device-scale-factor")), "each process gets its own scale");
    }

    /// `end_crash_handler`: a process naming the home's `Library` (a stand
    /// in for Chrome's crash handler) that ends by itself within
    /// `HANDLER_END` is waited for, never signalled, and the call returns
    /// once it is gone; one still running at `HANDLER_END` gets SIGKILL.
    #[test]
    fn a_crash_handler_is_left_to_end_by_itself_and_ended_past_its_bound() {
        use std::os::unix::process::ExitStatusExt;
        let home = std::env::temp_dir().join(format!("jnv-handler-{}-{}", std::process::id(), line!()));
        let lib = home.join("Library").join("Crashpad");
        // Its arguments name the home to the end (a lone command would let
        // the shell exec it, and the arguments go).
        let stand_in = |prog: &str, args: &[&str]| std::process::Command::new(prog).args(args).arg(&lib).spawn().expect("stand-in");
        let wait_named = || {
            let end = Instant::now() + Duration::from_secs(5);
            while crate::procs_naming(&home.join("Library")).is_empty() {
                assert!(Instant::now() < end, "the stand-in never showed in the process table");
                std::thread::sleep(Duration::from_millis(5));
            }
        };
        let mut quick = stand_in("/bin/sh", &["-c", "sleep 0.3; exit 0", "stand-in"]);
        wait_named();
        let t = Instant::now();
        end_crash_handler(&home);
        let took = t.elapsed();
        let st = quick.wait().expect("reaped");
        assert!(st.success() && st.signal().is_none(), "a handler that ends by itself is not signalled: {st}");
        assert!(took >= Duration::from_millis(150), "the call returned after {took:?}, before the handler ended");
        let mut slow = stand_in("perl", &["-e", "alarm 30; sleep 30"]);
        wait_named();
        let t = Instant::now();
        end_crash_handler(&home);
        let took = t.elapsed();
        let st = slow.wait().expect("reaped");
        assert_eq!(st.signal(), Some(libc::SIGKILL), "a handler past its bound gets SIGKILL: {st}");
        assert!(took >= HANDLER_END && took < HANDLER_END + HANDLER_WAIT + Duration::from_millis(500), "ended after {took:?}");
    }

    /// Chrome's updater stays off (E37 is the real check): without the
    /// switch Google Chrome on macOS installs it under this Chrome's home
    /// about 20 s after a start, and a key press without characters there
    /// runs Chrome's "About" menu item, whose page starts the updater too.
    /// So on macOS every key press carries characters, whatever the key
    /// and its modifiers: its text when it types, else one character no
    /// menu has. Elsewhere a press that types nothing stays as it was, and
    /// a release never carries any.
    #[test]
    fn chrome_starts_no_updater() {
        assert!(FLAGS.contains(&"--disable-updater-scheduler"), "{FLAGS:?}");
        assert_eq!(MAC_NO_TEXT, "\u{f8ff}");
        let keys = [
            (key_desc("ArrowLeft", "ArrowLeft", 0), 0),
            (key_desc("Tab", "Tab", 0), 0),
            (key_desc("Backspace", "Backspace", 0), 0),
            (key_desc("Escape", "Escape", 0), 0),
            (key_desc("F5", "F5", 0), 0),
            (key_desc("a", "KeyA", MOD_CTRL), MOD_CTRL),
            (key_desc("r", "KeyR", MOD_META), MOD_META),
            (key_desc("i", "KeyI", MOD_META | MOD_ALT), MOD_META | MOD_ALT),
            (key_desc("Enter", "Enter", MOD_META), MOD_META),
            (key_desc("Tab", "Tab", MOD_CTRL), MOD_CTRL),
            (key_desc("Shift", "ShiftLeft", MOD_SHIFT), MOD_SHIFT),
            (key_desc("Unidentified", "", 0), 0),
            (key_desc("", "", 0), 0),
            // What `Text` input sends for a character: a press without
            // text of its own (the text is inserted by itself).
            (KeyDesc { key: "a".into(), code: "KeyA".into(), vk: 65, text: String::new() }, 0),
        ];
        for (k, mods) in &keys {
            assert_eq!(k.text, "", "{k:?} types nothing");
            let mac = key_params(true, k, *mods, true);
            assert_eq!(
                (&mac["type"], &mac["text"], &mac["unmodifiedText"]),
                (&json!("rawKeyDown"), &json!(MAC_NO_TEXT), &json!(MAC_NO_TEXT)),
                "{k:?} on macOS: {mac}"
            );
            assert_eq!((&mac["key"], &mac["code"], &mac["modifiers"]), (&json!(k.key), &json!(k.code), &json!(cdp_mods(*mods))), "what the page reads: {mac}");
            // with a native code an unhandled key is a beep of the system
            assert!(mac.get("nativeVirtualKeyCode").is_none(), "{k:?} on macOS has no native code: {mac}");
            let other = key_params(true, k, *mods, false);
            assert_eq!(other["type"], "rawKeyDown", "{k:?}: {other}");
            assert!(other.get("text").is_none() && other.get("unmodifiedText").is_none(), "{k:?} elsewhere: {other}");
            assert_eq!(other["nativeVirtualKeyCode"], json!(k.vk), "{k:?} elsewhere: {other}");
            for mac in [true, false] {
                let up = key_params(false, k, *mods, mac);
                assert_eq!(up["type"], "keyUp", "{k:?}: {up}");
                assert!(up.get("text").is_none() && up.get("unmodifiedText").is_none(), "{k:?} released: {up}");
                assert_eq!(up.get("nativeVirtualKeyCode").is_none(), mac, "{k:?} released: {up}");
            }
        }
        // A press that types keeps its text on every system.
        for (k, text) in [(key_desc("a", "KeyA", 0), "a"), (key_desc("A", "KeyA", MOD_SHIFT), "A"), (key_desc("Enter", "Enter", 0), "\r")] {
            for mac in [true, false] {
                let p = key_params(true, &k, 0, mac);
                assert_eq!((&p["type"], &p["text"], &p["unmodifiedText"]), (&json!("keyDown"), &json!(text), &json!(text)), "{p}");
                assert_eq!(p.get("nativeVirtualKeyCode").is_none(), mac, "{p}");
            }
        }
    }

    /// Chrome starts with its own network features off. The switches name
    /// every feature (a repeated switch would replace the first), sign-in,
    /// component and form autofill requests go to the sink, Chrome's update
    /// server resolves to nothing, and the profile Chrome
    /// starts on holds the settings that stop the rest, only this user may
    /// read it (E44 is the real check).
    #[test]
    fn chrome_starts_with_its_network_features_off() {
        use std::os::unix::fs::PermissionsExt;
        let only = |prefix: &str| -> Vec<&str> { FLAGS.iter().copied().filter(|f| f.starts_with(prefix)).collect() };
        assert_eq!(
            only("--disable-features="),
            ["--disable-features=Translate,MediaRouter,OptimizationHints,NetworkTimeServiceQuerying,AimEnabled,SafeBrowsingHashPrefixRealTimeLookups,AutofillServerCommunication"]
        );
        assert_eq!(only("--enable-features="), ["--enable-features=SkipListAccountsWithoutGaiaCookies,AvoidAutoTriggerListAccountsOnStale"]);
        for sunk in [format!("--gaia-url={SINK}"), format!("--component-updater=url-source={SINK}"), format!("--autofill-server-url={SINK}")] {
            assert_eq!(FLAGS.iter().filter(|f| **f == sunk).count(), 1, "{sunk} once in {FLAGS:?}");
        }
        assert_eq!(only("--gaia-url="), [format!("--gaia-url={SINK}")], "one Gaia URL");
        assert_eq!(only("--component-updater="), [format!("--component-updater=url-source={SINK}")], "one component updater switch");
        assert_eq!(only("--autofill-server-url="), [format!("--autofill-server-url={SINK}")], "one autofill server URL");
        // Chrome's update server resolves to nothing (one rule, the only
        // resolver switch).
        assert_eq!(only("--host-resolver-rules"), ["--host-resolver-rules=MAP update.googleapis.com ~NOTFOUND"]);
        assert!(only("--host-rules").is_empty(), "{FLAGS:?}");
        let dir = std::env::temp_dir().join(format!("jnv-seed-{}-{}", std::process::id(), line!()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        let profile = dir.join("chrome");
        let seeded = seed_profile(&profile);
        let read = |p: &Path| -> (Option<Value>, u32) {
            let v = std::fs::read_to_string(p).ok().and_then(|t| serde_json::from_str(&t).ok());
            (v, std::fs::metadata(p).map_or(0, |m| m.permissions().mode() & 0o777))
        };
        let prefs = read(&profile.join("Default").join("Preferences"));
        let state = read(&profile.join("Local State"));
        let modes = [&profile, &profile.join("Default")].map(|d| std::fs::metadata(d).map_or(0, |m| m.permissions().mode() & 0o777));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(seeded.is_ok(), "{seeded:?}");
        let want = json!({
            "net": { "network_prediction_options": 2 },
            "safebrowsing": { "enabled": false },
            "signin": { "allowed": false, "allowed_on_next_startup": false },
            "search": { "suggest_enabled": false },
            "autofill": { "profile_enabled": false, "credit_card_enabled": false },
            "spellcheck": { "dictionaries": [], "dictionary": "" },
        });
        assert_eq!(prefs, (Some(want), 0o600), "Default/Preferences");
        assert_eq!(state, (Some(json!({ "network_time": { "network_time_queries_enabled": false } })), 0o600), "Local State");
        assert_eq!(modes, [0o700, 0o700], "the profile and Default");
    }

    /// Chrome's own low-priority work stays held back: on macOS it holds a
    /// benchmark of seconds of CPU, which also makes keys in the keychain
    /// (E29 is the real check).
    #[test]
    fn chrome_holds_back_best_effort_work() {
        assert!(FLAGS.contains(&"--disable-best-effort-tasks"), "{FLAGS:?}");
    }

    /// The factor that makes a rescaled view's DOM deltas the CSS ones sent
    /// (Chrome's are the sent ones times `(r / s)^2`): measured at these
    /// six pairs (r, s, Chrome's deltaY for 40), 1 at the real scale.
    #[test]
    fn a_rescaled_views_wheel_factor_undoes_chromes_deltas() {
        for (r, s, dom) in [(1.0, 2.0, 10.0), (1.0, 1.5, 17.78), (1.5, 2.0, 22.5), (2.0, 1.0, 160.0), (2.0, 1.5, 71.11), (1.5, 1.0, 90.0)] {
            let got = dom * wheel_factor(s, r);
            assert!((got - 40.0).abs() < 0.01, "real {r}, view {s}: {dom} becomes {got}");
        }
        assert_eq!(wheel_factor(1.5, 1.5), 1.0);
    }

    // ----- load tracking, fed orders Chrome 156 sent -----

    /// Feeds a load the messages of a view's session in their recorded
    /// order (one JSON message per line, as Chrome sent it, timestamps
    /// left out), as `on_reply` and `on_cdp_event` do: the answer to the
    /// load's `Page.navigate` (id `nav`), then every `Page` event. Returns
    /// the line after which the load first counts as loaded (1-based; 0
    /// when it never does).
    fn feed(load: &mut Load, main: &str, nav: u64, lines: &str) -> usize {
        for (i, line) in lines.lines().map(str::trim).filter(|l| !l.is_empty()).enumerate() {
            let m: Value = serde_json::from_str(line).unwrap_or_else(|e| panic!("line {}: {e}: {line}", i + 1));
            if m["id"] == nav {
                match m["result"]["loaderId"].as_str().filter(|l| !l.is_empty()) {
                    Some(l) => load.navigated(l),
                    None => load.reloading(),
                }
            } else if let Some(method) = m["method"].as_str() {
                load.on_event(method, &m["params"], main);
            }
            if load.complete() {
                return i + 1;
            }
        }
        0
    }

    /// A real hang, as a helper's debug log recorded it (the engine
    /// suite's E20 on Chrome 156). A view's target starts paused and
    /// `Page.navigate` is the browser's at once, so the page's agents came
    /// only after the document had committed: no `Page.frameNavigated`
    /// for it, ever. The helper then had no lifecycle events on; the main
    /// frame's stop after the navigation's answer is its document's. The
    /// methods, frame ids and the answer are the ones that log has.
    #[test]
    fn a_load_whose_commit_came_before_the_page_agents_is_loaded() {
        const ORDER: &str = r#"
            {"method":"Page.frameStartedNavigating","params":{}}
            {"method":"Page.frameStartedLoading","params":{"frameId":"E9643FE2327FFC45D9E4C15D4C4AC578"}}
            {"id":17,"result":{"frameId":"E9643FE2327FFC45D9E4C15D4C4AC578","isDownload":false,"loaderId":"317CC644AC73B5CBAAF0D3AAF950999D"}}
            {"method":"Page.domContentEventFired","params":{}}
            {"method":"Page.loadEventFired","params":{}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"E9643FE2327FFC45D9E4C15D4C4AC578"}}
        "#;
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, "E9643FE2327FFC45D9E4C15D4C4AC578", 17, ORDER), 6);
    }

    /// The same race forced in a probe of Chrome 156 (its `race`
    /// scenario): the agents, lifecycle events among them, are turned on
    /// only once the document has loaded. Chrome replays the document's lifecycle,
    /// `load` included, and sends nothing else: no `frameNavigated`, no
    /// `loadEventFired`, no stop.
    #[test]
    fn a_load_seen_only_in_the_replayed_lifecycle_is_loaded() {
        const ORDER: &str = r#"
            {"id":5,"result":{"frameId":"0E6EA0C4C11D02E559E7CA81B16FF0AD","loaderId":"B4522B319D33ACA655DA24B4072F4D94","isDownload":false}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"0E6EA0C4C11D02E559E7CA81B16FF0AD","loaderId":"B4522B319D33ACA655DA24B4072F4D94","name":"commit"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"0E6EA0C4C11D02E559E7CA81B16FF0AD","loaderId":"B4522B319D33ACA655DA24B4072F4D94","name":"DOMContentLoaded"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"0E6EA0C4C11D02E559E7CA81B16FF0AD","loaderId":"B4522B319D33ACA655DA24B4072F4D94","name":"load"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"0E6EA0C4C11D02E559E7CA81B16FF0AD","loaderId":"B4522B319D33ACA655DA24B4072F4D94","name":"networkAlmostIdle"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"0E6EA0C4C11D02E559E7CA81B16FF0AD","loaderId":"B4522B319D33ACA655DA24B4072F4D94","name":"networkIdle"}}
        "#;
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, "0E6EA0C4C11D02E559E7CA81B16FF0AD", 5, ORDER), 4);
    }

    /// The race forced with the agents turned on between the commit and
    /// the load (scenario `race_midload`: an image held until then): the
    /// replay up to `DOMContentLoaded`, then the load live, still with no
    /// `frameNavigated`.
    #[test]
    fn a_load_whose_agents_came_between_commit_and_load_is_loaded() {
        const ORDER: &str = r#"
            {"id":5,"result":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","isDownload":false}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"commit"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"DOMContentLoaded"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"networkAlmostIdle"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"networkAlmostIdle"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"firstMeaningfulPaint"}}
            {"method":"Page.loadEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"load"}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"7D6CAA3C19AD73D8F808D5E02D5418D3","loaderId":"0129E84ADDE43999C649B244FDB56EFC","name":"firstImagePaint"}}
        "#;
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, "7D6CAA3C19AD73D8F808D5E02D5418D3", 5, ORDER), 8);
    }

    /// The helper's own order (scenario `helper`): turning lifecycle
    /// events on replays the blank start's, `load` included (another
    /// loader), before the navigation is even answered. Only the
    /// navigation's own document counts, however the two interleave, and
    /// no subframe's.
    #[test]
    fn the_blank_start_and_subframes_never_finish_a_load() {
        const MAIN: &str = "29F1952958A6CA0D16C9D143C754F209";
        const BLANK: &str = r#"
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"63BF77B6924598ED1CC19402A91C1BEC","name":"commit"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"63BF77B6924598ED1CC19402A91C1BEC","name":"DOMContentLoaded"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"63BF77B6924598ED1CC19402A91C1BEC","name":"load"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"63BF77B6924598ED1CC19402A91C1BEC","name":"networkAlmostIdle"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"63BF77B6924598ED1CC19402A91C1BEC","name":"networkIdle"}}
        "#;
        const ANSWER: &str = r#"
            {"id":9,"result":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","isDownload":false}}
        "#;
        const DOC: &str = r#"
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","name":"init"}}
            {"method":"Page.frameNavigated","params":{"frame":{"id":"29F1952958A6CA0D16C9D143C754F209","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","url":"https://jupynvim.invalid/doc"},"type":"Navigation"}}
            {"method":"Page.domContentEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","name":"DOMContentLoaded"}}
            {"method":"Page.loadEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","name":"load"}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209"}}
        "#;
        const START: &str = r#"
            {"method":"Page.frameStartedNavigating","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209","url":"https://jupynvim.invalid/doc","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","navigationType":"differentDocument"}}
            {"method":"Page.frameStartedLoading","params":{"frameId":"29F1952958A6CA0D16C9D143C754F209"}}
        "#;
        // As recorded: the start, the blank replay, the answer, the document.
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 9, &[START, BLANK, ANSWER, DOC].concat()), 2 + 5 + 1 + 6, "the document's own load");
        // The blank replay after the answer (the agents late, as in the
        // hang, but before the commit).
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 9, &[START, ANSWER, BLANK].concat()), 0, "the blank start's load is not the document's");
        assert_eq!(feed(&mut l, MAIN, 9, DOC), 6);
        // A subframe's load and stop are not the main frame's.
        const SUB: &str = r#"
            {"method":"Page.lifecycleEvent","params":{"frameId":"C3BEEB6A692FD3EC820999587BD76DCD","loaderId":"2801225A0EB5E6BD77B82D0254607BCC","name":"load"}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"C3BEEB6A692FD3EC820999587BD76DCD"}}
        "#;
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 9, &[ANSWER, SUB].concat()), 0, "a subframe finished, the document did not");
        // Nothing before a load began, and nothing once `Loaded` was sent.
        let mut l = Load::default();
        assert_eq!(feed(&mut l, MAIN, 9, &[ANSWER, DOC].concat()), 0, "no load runs");
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 9, &[ANSWER, DOC].concat()), 7);
        l.done = true;
        assert!(!l.complete(), "a load is reported once");
    }

    /// The blank start's own stop, as a real first render logged it (the
    /// plugin's helper at debug level, Chrome 156): it comes once the load
    /// began, but ends a loading that started before it, so it is no
    /// document's. Moved behind the navigation's answer, it still does not
    /// finish the load; only the navigation's own loading does.
    #[test]
    fn the_blank_starts_stop_never_finishes_a_load() {
        const MAIN: &str = "F2D1E77B046D20C341A8294F46C9E839";
        const BLANK_STOP: &str = r#"
            {"method":"Page.frameStoppedLoading","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839"}}
        "#;
        const BLANK: &str = r#"
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"25961425E52CA70235BABDAE19CB5A29","name":"commit"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"25961425E52CA70235BABDAE19CB5A29","name":"DOMContentLoaded"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"25961425E52CA70235BABDAE19CB5A29","name":"load"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"25961425E52CA70235BABDAE19CB5A29","name":"networkAlmostIdle"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"25961425E52CA70235BABDAE19CB5A29","name":"networkIdle"}}
            {"method":"Page.frameResized","params":{}}
        "#;
        const NAVIGATING: &str = r#"
            {"method":"Page.frameStartedNavigating","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"20BE8BEC628349B86327C3C05BD233FB","navigationType":"differentDocument","url":"https://jupynvim.invalid/doc"}}
        "#;
        const STARTED: &str = r#"
            {"method":"Page.frameStartedLoading","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839"}}
        "#;
        const ANSWER: &str = r#"
            {"id":18,"result":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"20BE8BEC628349B86327C3C05BD233FB"}}
        "#;
        const DOC: &str = r#"
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"20BE8BEC628349B86327C3C05BD233FB","name":"init"}}
            {"method":"Page.frameNavigated","params":{"frame":{"id":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"20BE8BEC628349B86327C3C05BD233FB","url":"https://jupynvim.invalid/doc"},"type":"Navigation"}}
            {"method":"Page.domContentEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"20BE8BEC628349B86327C3C05BD233FB","name":"DOMContentLoaded"}}
            {"method":"Page.loadEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839","loaderId":"20BE8BEC628349B86327C3C05BD233FB","name":"load"}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"F2D1E77B046D20C341A8294F46C9E839"}}
        "#;
        // As logged: the blank stop and replay, then the navigation.
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 18, &[BLANK_STOP, BLANK, NAVIGATING, STARTED, ANSWER, DOC].concat()), 1 + 6 + 1 + 1 + 1 + 6);
        // The blank stop behind the answer, before the navigation's own
        // loading started: not the document's.
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 18, &[NAVIGATING, ANSWER, BLANK_STOP].concat()), 0, "the blank start's stop is no document's");
        assert_eq!(feed(&mut l, MAIN, 18, &[STARTED, DOC].concat()), 1 + 6);
        // Without its lifecycle `load` (a page that stops its own load),
        // the navigation's own stop finishes it.
        let doc_no_load: String = DOC.lines().filter(|x| !x.contains("\"name\":\"load\"")).collect::<Vec<_>>().join("\n");
        let mut l = Load::new(1);
        assert_eq!(feed(&mut l, MAIN, 18, &[NAVIGATING, ANSWER, BLANK_STOP, STARTED, doc_no_load.as_str()].concat()), 1 + 1 + 1 + 1 + 6);
    }

    /// A same-document navigation turned reload (scenario `reload`): the
    /// navigation's answer names no loader; the reload's document is the
    /// next one the main frame commits. What the old document still
    /// reports, and a stop before the new one committed, do not count.
    #[test]
    fn a_reload_is_loaded_by_its_own_document() {
        const MAIN: &str = "6D2DC68621F22CAFF503D4308A3ECAB4";
        const ORDER: &str = r#"
            {"method":"Page.frameStartedNavigating","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","url":"https://jupynvim.invalid/doc#x","loaderId":"A7F5E40AE41605105E241DE817BED86E","navigationType":"sameDocument"}}
            {"method":"Page.frameStartedLoading","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4"}}
            {"id":12,"result":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","isDownload":false}}
            {"method":"Page.frameStartedNavigating","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","url":"https://jupynvim.invalid/doc","loaderId":"5BB4B23230903E678EA7624D4F51ED6B","navigationType":"reloadBypassingCache"}}
            {"method":"Page.frameStartedLoading","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4"}}
            {"id":13,"result":{}}
            {"method":"Page.navigatedWithinDocument","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","url":"https://jupynvim.invalid/doc#x","navigationType":"fragment"}}
            {"method":"Page.frameStartedLoading","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","loaderId":"5BB4B23230903E678EA7624D4F51ED6B","name":"init"}}
            {"method":"Page.frameNavigated","params":{"frame":{"id":"6D2DC68621F22CAFF503D4308A3ECAB4","loaderId":"5BB4B23230903E678EA7624D4F51ED6B","url":"https://jupynvim.invalid/doc"},"type":"Navigation"}}
            {"method":"Page.domContentEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","loaderId":"5BB4B23230903E678EA7624D4F51ED6B","name":"DOMContentLoaded"}}
            {"method":"Page.loadEventFired","params":{}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","loaderId":"5BB4B23230903E678EA7624D4F51ED6B","name":"load"}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4"}}
        "#;
        let mut l = Load::new(2);
        assert_eq!(feed(&mut l, MAIN, 12, ORDER), 14);
        // The old document's late events and a stop before the new
        // document committed, right after the answer.
        const LATE: &str = r#"
            {"method":"Page.lifecycleEvent","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","loaderId":"9A0B7C55D4F16E3A2B1C0D9E8F7A6B5C","name":"networkIdle"}}
            {"method":"Page.lifecycleEvent","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4","loaderId":"9A0B7C55D4F16E3A2B1C0D9E8F7A6B5C","name":"load"}}
            {"method":"Page.frameStoppedLoading","params":{"frameId":"6D2DC68621F22CAFF503D4308A3ECAB4"}}
        "#;
        let lines: Vec<&str> = ORDER.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
        let with_late = [lines[..3].join("\n"), LATE.to_string(), lines[3..].join("\n")].join("\n");
        let mut l = Load::new(2);
        assert_eq!(feed(&mut l, MAIN, 12, &with_late), 14 + 3, "only the reload's own document");
    }
}
