//! The fonts SVG text is drawn with: what the system has and, for what it
//! lacks, the open faces that ship with the library (`vendor/fonts`). A server
//! or a slim container can have no fonts at all, and text with no face to draw
//! it is left out of the picture without a word.
//!
//! Which face a text gets is decided here too ([`selector`]), as a browser
//! decides it: the `font-family` list is read in order, a family name and a
//! generic keyword compare without regard to ASCII case (usvg and fontdb
//! compare exactly, and `dot` writes `Helvetica,sans-Serif`), a name the
//! machine lacks is skipped, and the browser's default font is the last
//! resort. That default is Times New Roman, so on a Mac it is serif. Where
//! fontconfig makes metric aliases, which is everywhere but on a Mac, a metric
//! family the machine lacks is drawn by the first clone of it that the machine
//! has, or is skipped when there is none; the default is serif where the machine
//! has Times New Roman or a clone of it, and the sans generic where it has not.
//!
//! That is the rule of a machine that gives no answers. Fontconfig differs by
//! distribution and by the files of its user, so no fixed order of families is
//! right, and on a machine that has it the library asks it, once, with seven
//! questions to `fc-match` ([`ask`]): what it gives a text with no family, the three
//! generics, and Arial, Times New Roman and Courier New. The generics, the last
//! resort, `system-ui` and the metric families then are what it answers
//! ([`Answers`]), wherever the answer names a face the machine has; where it does not,
//! or where nothing answers, the fixed lists decide. A child process asks, not a
//! linked fontconfig, so that its warnings stay off the terminal and a stall can be
//! killed. The program asked is the machine's own, not the first on PATH, and it runs
//! with the libraries of the machine ([`fc_match`]): a conda, Pixi or Homebrew
//! environment brings a fontconfig with files of its own, and a browser reads the
//! files of the machine. A Mac is never asked: a browser there uses no fontconfig.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::io::Read;
use std::os::fd::{AsRawFd, RawFd};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicPtr, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use resvg::usvg::fontdb::{Database, Family, Query, Source, Stretch, Style, Weight};
use resvg::usvg::{AdvanceFn, FallbackSelectionFn, ScriptFn, FontFamily, FontResolver, FontSelectionFn, FontStretch, FontStyle, Options};

use super::shm;

static SHIPPED_SANS: [&[u8]; 3] = [
    include_bytes!("../../vendor/fonts/NotoSans-Regular.ttf"),
    include_bytes!("../../vendor/fonts/NotoSans-Bold.ttf"),
    include_bytes!("../../vendor/fonts/NotoSans-Italic.ttf"),
];
static SHIPPED_MONO: [&[u8]; 1] = [include_bytes!("../../vendor/fonts/NotoSansMono-Regular.ttf")];
// Liberation Serif has the advances of Times New Roman: it stands for Times, Times New Roman and serif on a
// machine that has no serif face and no metric clone of it, so a label sized for one fits the other.
static SHIPPED_SERIF: [&[u8]; 3] = [
    include_bytes!("../../vendor/fonts/LiberationSerif-Regular.ttf"),
    include_bytes!("../../vendor/fonts/LiberationSerif-Bold.ttf"),
    include_bytes!("../../vendor/fonts/LiberationSerif-Italic.ttf"),
];
// The scripts that ship: a character no face of the machine has is drawn from these, last in the database,
// instead of as a box. The other scripts are packs the plugin fetches (see [`super::scripts`]).
static SHIPPED_SCRIPTS: [&[u8]; 2] = [
    include_bytes!("../../vendor/fonts/NotoSansArabic-Regular.ttf"),
    include_bytes!("../../vendor/fonts/NotoSansHebrew-Regular.ttf"),
];
const SHIPPED_SANS_FAMILY: &str = "Noto Sans";
const SHIPPED_MONO_FAMILY: &str = "Noto Sans Mono";
const SHIPPED_SERIF_FAMILY: &str = "Liberation Serif";

// The lists of a machine that gives no answers (see [`ask`]). The first of each is what a
// browser on macOS has for the generic, though a Mac has the rest too; no other system has
// the first, so one order serves them all. After it comes what Chromium on Linux draws. Sans
// and serif are Arial and Times New Roman or a clone of them, then the list of fontconfig.
// Monospace is that list alone, so its faces come before the clone of Courier New.
const SANS: [&str; 9] = ["Helvetica", "Arial", "Helvetica Neue", "Arimo", "Liberation Sans", "Noto Sans", "DejaVu Sans", "Roboto", "Segoe UI"];
const SERIF: [&str; 6] = ["Times", "Times New Roman", "Tinos", "Liberation Serif", "Noto Serif", "DejaVu Serif"];
const MONO: [&str; 8] = ["Menlo", "DejaVu Sans Mono", "Noto Sans Mono", "Courier New", "Monaco", "Cousine", "Liberation Mono", "Consolas"];
const CURSIVE: [&str; 1] = ["Apple Chancery"];

/// The first of `names` that `db` has a face for.
fn installed<'n>(db: &Database, names: &[&'n str]) -> Option<&'n str> {
    names.iter().copied().find(|name| db.faces().any(|f| f.families.iter().any(|(n, _)| n == name)))
}

/// `db` now holds `faces`, in place: they stay where the library has them.
fn ship(db: &mut Database, faces: &[&'static [u8]]) {
    for face in faces {
        db.load_font_source(Source::Binary(Arc::new(*face)));
    }
}

/// Make every generic family of `db`, and so every text, end at a face. Out of
/// the box they name Arial, Times New Roman and Courier New, and a family
/// that no face has draws nothing. The system's faces come first, so a machine
/// with fonts draws as a browser on it would: a generic is the family that
/// fontconfig answers for it (sans-serif and serif are the clones that answer
/// for Arial and Times New Roman, where there are any), and where no answer
/// names a face of `db` the fixed lists decide. The last resort of a text is
/// the serif generic or the sans one ([`Names::last`]), which is why both
/// must be there on any machine.
/// Cursive stays as fontdb has it unless the browser's face is there, and
/// fantasy as it is: a text whose generic has no face falls to the last resort.
pub fn complete(db: &mut Database, answers: &Answers) {
    let sans = answers.metric(db, 0).or_else(|| answers.family(db, SANS_GENERIC)).or_else(|| installed(db, &SANS).map(String::from));
    let serif = answers.metric(db, 1).or_else(|| answers.family(db, SERIF_GENERIC)).or_else(|| installed(db, &SERIF).map(String::from));
    let mono = answers.family(db, MONO_GENERIC).or_else(|| installed(db, &MONO).map(String::from));
    // What the machine lacks is the library's own, in this order: the first face of the database that has a
    // character is the one that draws it, and the sans and the mono faces are the ones that were first.
    if sans.is_none() {
        ship(db, &SHIPPED_SANS);
    }
    if mono.is_none() {
        ship(db, &SHIPPED_MONO);
    }
    // the scripts come before the serif: Liberation Serif has Hebrew of its own, and a text in a sans face that
    // needs Hebrew is better drawn in Noto Sans Hebrew
    ship(db, &SHIPPED_SCRIPTS);
    if serif.is_none() {
        ship(db, &SHIPPED_SERIF);
    }
    let sans = sans.unwrap_or_else(|| SHIPPED_SANS_FAMILY.to_string());
    let serif = serif.unwrap_or_else(|| SHIPPED_SERIF_FAMILY.to_string());
    let mono = mono.unwrap_or_else(|| SHIPPED_MONO_FAMILY.to_string());
    db.set_sans_serif_family(sans);
    db.set_serif_family(serif);
    db.set_monospace_family(mono);
    if let Some(cursive) = installed(db, &CURSIVE) {
        db.set_cursive_family(cursive);
    }
}

// ---------------------------------------------------------------- asking fontconfig

/// What `fc-match` is asked, as a browser asks fontconfig: no family, the generics, the metric heads.
const QUESTIONS: [&str; 7] = ["", "sans-serif", "serif", "monospace", "Arial", "Times New Roman", "Courier New"];
const NO_FAMILY: usize = 0;
const SANS_GENERIC: usize = 1;
const SERIF_GENERIC: usize = 2;
const MONO_GENERIC: usize = 3;
/// The first of the metric questions: one for each kind of [`METRIC`], in its order.
const FIRST_METRIC: usize = 4;
/// How long the seven questions may take together.
const ASK_CAP: Duration = Duration::from_secs(2);
/// The program of the machine, where a distribution installs it.
const MACHINE_FC_MATCH: &str = "/usr/bin/fc-match";
/// The most that is read of an answer: the answer to any of the questions is a few names.
const ANSWER_MAX: usize = 4096;

/// The families fontconfig answers, in its order, for each of [`QUESTIONS`]. None: no answers.
#[derive(Clone, Default)]
pub struct Answers(Option<[Vec<String>; 7]>);

impl Answers {
    /// Nothing was asked, or nothing answered: the fixed lists decide.
    pub fn none() -> Answers {
        Answers(None)
    }

    /// For a test: one comma list per question.
    pub fn given(lists: [&str; 7]) -> Answers {
        Answers(Some(lists.map(split_families)))
    }

    /// Whether fontconfig answered every question.
    pub fn answered(&self) -> bool {
        self.0.is_some()
    }

    /// The first family of the answer to question `q` that `db` has a face for, as `db` spells it.
    fn family(&self, db: &Database, q: usize) -> Option<String> {
        let list = &self.0.as_ref()?[q];
        list.iter().find_map(|name| db.faces().find_map(|f| f.families.iter().find(|(n, _)| n.eq_ignore_ascii_case(name)).map(|(n, _)| n.clone())))
    }

    /// The same for a metric question, the one of kind `kind` of [`METRIC`]: it counts only if it
    /// is one of the first three names of its kind, the family itself and its two clones. Fontconfig
    /// answers Arial with DejaVu Sans where there is no clone, and a browser does not take that for
    /// Arial.
    fn metric(&self, db: &Database, kind: usize) -> Option<String> {
        let name = self.family(db, FIRST_METRIC + kind)?;
        METRIC[kind][..CLONES].contains(&name.to_ascii_lowercase().as_str()).then_some(name)
    }
}

/// The names of a comma list, in order, with no blanks.
fn split_families(list: &str) -> Vec<String> {
    list.split(',').map(str::trim).filter(|name| !name.is_empty()).map(String::from).collect()
}

/// The program to ask: the one of the machine, and the name, which goes by PATH, where the machine
/// has none. A browser links the fontconfig of the machine and reads its files (`/etc/fonts`). The
/// first `fc-match` on PATH can be the one of a conda, Pixi or Homebrew environment, with its own
/// version of those files and so other answers: with DejaVu and Noto on Debian 13 the two answer
/// `monospace` differently. A machine with no such file, as NixOS, has its program on PATH. The
/// program of the machine is run without `LD_LIBRARY_PATH` ([`question`]): with the library folder
/// of an environment there it loads the fontconfig of that environment, and answers as that does.
pub fn fc_match() -> &'static OsStr {
    fc_match_where(|path| path.exists())
}

/// [`fc_match`] on a machine where `exists` says which files are there.
fn fc_match_where(exists: impl Fn(&Path) -> bool) -> &'static OsStr {
    OsStr::new(if exists(Path::new(MACHINE_FC_MATCH)) { MACHINE_FC_MATCH } else { "fc-match" })
}

/// The environment the font search and the questions to `fc-match` take their variables from: the
/// process's, read on the thread that submits the job ([`note_env`]) and handed to the worker. A
/// worker never reads the process environment: a read on a worker can meet a `setenv` of the editor
/// (any plugin setting a variable at that moment), which C does not allow, and a `Command` that only
/// changes the environment of its child copies `environ` first. So the search and each child take
/// what this holds, a worker that was handed nothing finds an empty one, and goes on without the
/// values.
#[derive(Clone, Debug, Default)]
pub struct FontEnv {
    vars: Vec<(OsString, OsString)>,
}

impl FontEnv {
    /// The process's environment now. Only for the thread that submits a job, or a caller that is not
    /// a worker: the editor's own thread.
    pub fn read() -> FontEnv {
        FontEnv { vars: std::env::vars_os().collect() }
    }

    /// No variable at all: what a worker finds when it was handed nothing.
    pub fn empty() -> FontEnv {
        FontEnv::default()
    }

    /// An environment of these variables, in order.
    pub fn from_pairs<K: Into<OsString>, V: Into<OsString>>(pairs: impl IntoIterator<Item = (K, V)>) -> FontEnv {
        FontEnv { vars: pairs.into_iter().map(|(k, v)| (k.into(), v.into())).collect() }
    }

    /// The value of `name` when there is one and it is text, as `std::env::var` gives it: the first
    /// of the variables of that name, as `getenv` finds it.
    pub fn get(&self, name: &str) -> Option<String> {
        self.vars.iter().find(|(k, _)| k == name).and_then(|(_, v)| v.to_str()).map(String::from)
    }

    /// Every variable, in order.
    pub fn vars(&self) -> impl Iterator<Item = (&OsStr, &OsStr)> {
        self.vars.iter().map(|(k, v)| (k.as_os_str(), v.as_os_str()))
    }
}

/// The environment of the process, read once on the first thread that submits a job that needs it.
static FONT_ENV: OnceLock<FontEnv> = OnceLock::new();

/// Read the environment of this process for the font search, if that is not done yet: the submitter's
/// part (see [`FontEnv`]). After the first it is one atomic load.
pub fn note_env() {
    FONT_ENV.get_or_init(FontEnv::read);
}

/// What the search of this process takes its variables from: what the submitter read; else, on a
/// worker, nothing (a worker never reads; no submission leaves this arm to be reached); else, on
/// the caller's own thread, the environment now.
fn env_for_search() -> FontEnv {
    env_from(FONT_ENV.get(), shm::on_worker())
}

/// [`env_for_search`] given what was noted and whether this thread runs a job.
fn env_from(noted: Option<&FontEnv>, on_worker: bool) -> FontEnv {
    match noted {
        Some(env) => env.clone(),
        None if on_worker => FontEnv::empty(),
        None => FontEnv::read(),
    }
}

/// Where a program that goes by PATH is looked for when the environment it is given has no PATH.
const DEFAULT_PATH: &str = "/usr/bin:/bin";

/// One question to `program`, run with `env` and no other variable. A program named by its path is run
/// with the libraries of the machine. A name that goes by PATH keeps the variable, which it can need to
/// start at all, and is looked for in the PATH of `env` (or [`DEFAULT_PATH`]: the C library takes the
/// process's own PATH, a read of the environment, when the child has none).
fn question(program: &OsStr, question: &str, env: &FontEnv) -> Command {
    let mut command = Command::new(program);
    command.arg("-f").arg("%{family}").arg(format!("{question}:scalable=true")).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    let own = Path::new(program).is_absolute();
    // the child's environment is the one given, and std copies nothing from `environ`
    command.env_clear();
    for (name, value) in env.vars() {
        if !(own && name == "LD_LIBRARY_PATH") {
            command.env(name, value);
        }
    }
    if !own && env.get("PATH").is_none() {
        command.env("PATH", DEFAULT_PATH);
    }
    command
}

/// Ask `program` ([`fc_match`]), the way fontconfig is asked on the command line (`fc-match -f %{family}
/// <question>:scalable=true`) with the environment `env` ([`FontEnv`]): all seven questions at once, and at most for `cap`. Any failure is
/// no answers at all: the program is not there, a question exits with an error or prints
/// nothing, the cap is up. All or nothing keeps two paths and no mixtures of them. Once a
/// question has ended its answer is in its pipe and is read at once, once, so that a child the program
/// leaves behind, which holds the other end of the pipe, holds nothing here.
pub fn ask(program: &OsStr, cap: Duration, env: &FontEnv) -> Answers {
    let start = Instant::now();
    let mut asked = Asked(Vec::with_capacity(QUESTIONS.len()));
    for q in QUESTIONS {
        match question(program, q, env).spawn() {
            Ok(child) => asked.0.push(child),
            Err(_) => return Answers::none(),
        }
    }
    asked.answers(start, cap).map_or_else(Answers::none, |lists| Answers(Some(lists)))
}

/// The processes of the questions. However `ask` leaves, none is left running or unreaped.
struct Asked(Vec<Child>);

impl Drop for Asked {
    fn drop(&mut self) {
        for child in &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// `fd` is read without blocking.
fn nonblocking(fd: RawFd) -> bool {
    // SAFETY: fcntl on a descriptor of a pipe this process holds open; it touches no memory.
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL);
        flags >= 0 && libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) >= 0
    }
}

impl Asked {
    fn answers(&mut self, start: Instant, cap: Duration) -> Option<[Vec<String>; 7]> {
        for child in &self.0 {
            if !nonblocking(child.stdout.as_ref()?.as_raw_fd()) {
                return None;
            }
        }
        let mut ended = [false; QUESTIONS.len()];
        loop {
            let mut waiting = false;
            for (child, done) in self.0.iter_mut().zip(&mut ended) {
                if !*done {
                    match child.try_wait() {
                        Ok(Some(status)) if status.success() => *done = true,
                        Ok(None) => waiting = true,
                        _ => return None,
                    }
                }
            }
            if !waiting {
                break;
            }
            if start.elapsed() >= cap {
                return None;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        let mut lists: [Vec<String>; 7] = Default::default();
        for (child, list) in self.0.iter_mut().zip(&mut lists) {
            let mut buf = [0u8; ANSWER_MAX];
            let n = child.stdout.as_mut()?.read(&mut buf).ok()?;
            *list = split_families(&String::from_utf8_lossy(&buf[..n]));
            if list.is_empty() {
                return None;
            }
        }
        Some(lists)
    }
}

/// Family names, found by what a text writes: the name each face has, under
/// its name in lowercase. CSS compares family names without regard to ASCII
/// case, fontdb compares them exactly. `aliases` says that the machine has the
/// metric aliases of fontconfig (see [`METRIC`]). `clones` says what stands in for
/// a metric family of each kind. Where fontconfig answered, it and not the lists here
/// says that, what `system-ui` is (`own_ui`) and what the last resort is.
pub struct Names {
    map: HashMap<String, String>,
    aliases: bool,
    clones: [Option<String>; 3],
    own_ui: Option<String>,
    last: Last,
}

/// What a text falls to when its list names no family the machine has, and what a text that names
/// no family is drawn in: the default font of a browser.
enum Last {
    Serif,
    SansSerif,
    /// A family of its own: what fontconfig answers for a text that names none.
    Name(String),
}

impl Names {
    fn of(db: &Database, aliases: bool, answers: &Answers) -> Names {
        let mut map = HashMap::new();
        for face in db.faces() {
            for (name, _) in &face.families {
                map.entry(name.to_ascii_lowercase()).or_insert_with(|| name.clone());
            }
        }
        // An answer that names a face of `db` decides, a face of another kind included: then the name
        // is skipped. An answer that names none says nothing of this machine's clones, so the first of
        // the kind that the machine has stands in, as with no answers at all.
        let clones = [0, 1, 2].map(|kind| match answers.family(db, FIRST_METRIC + kind) {
            Some(_) => answers.metric(db, kind),
            None => METRIC[kind].iter().find_map(|name| map.get(*name).cloned()),
        });
        let own_ui = answers.family(db, NO_FAMILY);
        // The default is Times New Roman. Fontconfig answers for it with its clone, which makes the
        // default serif, or else with its own default for a text with no family. With no answer it is
        // serif where the machine has Times New Roman or a clone of it; with neither fontconfig draws
        // its own sans. A Mac has no fontconfig and its Times New Roman is serif.
        let last = if answers.metric(db, 1).is_some() {
            Last::Serif
        } else if let Some(name) = own_ui.clone() {
            Last::Name(name)
        } else if !aliases || METRIC[1].iter().any(|name| map.contains_key(*name)) {
            Last::Serif
        } else {
            Last::SansSerif
        };
        Names { map, aliases, clones, own_ui, last }
    }

    fn get(&self, lower: &str) -> Option<&str> {
        self.map.get(lower).map(String::as_str)
    }

    /// The family a text ends in: after every family it names, and for a text that names none.
    pub fn last(&self) -> Family<'_> {
        match &self.last {
            Last::Serif => Family::Serif,
            Last::SansSerif => Family::SansSerif,
            Last::Name(name) => Family::Name(name),
        }
    }

    /// [`Names::last`] as a word of `font-family`.
    pub fn last_word(&self) -> &str {
        match &self.last {
            Last::Serif => "serif",
            Last::SansSerif => "sans-serif",
            Last::Name(name) => name,
        }
    }
}

/// The fonts of a process: the faces, completed, and the names they go by.
pub struct System {
    pub db: Arc<Database>,
    pub names: Arc<Names>,
    /// What the machine has, so that [`add_dir`] can make the next of these.
    aliases: bool,
    answers: Answers,
    /// How many folders ([`add_dir`]) it holds the faces of.
    dirs: usize,
}

impl System {
    /// Text under `opt` is drawn with these fonts: the families a text names
    /// are found by [`selector`], a character the face it got lacks comes from
    /// any other face that has it ([`fallback`]), and a text that names no family is drawn in
    /// the last resort ([`Names::last`]), as in a browser (usvg's default is Times
    /// New Roman by name, a face a Mac has and a browser there does not use).
    pub fn apply(&self, opt: &mut Options<'static>) {
        opt.fontdb = self.db.clone();
        let table = super::cascade::snapshot();
        opt.font_resolver = FontResolver { select_font: selector(self.names.clone()), select_fallback: fallback(table), select_advance: Some(advance()), select_script: Some(script_face()) };
        opt.font_family = self.names.last_word().to_string();
    }
}

/// The fonts that `load` finds, completed (see [`complete`]), on a machine with
/// fontconfig that gave no answers. A test that loads nothing starts from a machine with no fonts.
pub fn system_with(load: impl FnOnce(&mut Database)) -> System {
    system_on(load, true)
}

/// [`system_with`] on a machine that has the metric aliases or does not.
pub fn system_on(load: impl FnOnce(&mut Database), aliases: bool) -> System {
    system_asked(load, aliases, Answers::none())
}

/// The fonts that `load` finds, completed (see [`complete`]) by what fontconfig answered. A machine with
/// no aliases has no fontconfig to answer, so `answers` count only where `aliases` is true.
pub fn system_asked(load: impl FnOnce(&mut Database), aliases: bool, answers: Answers) -> System {
    let answers = if aliases { answers } else { Answers::none() };
    let mut db = Database::new();
    load(&mut db);
    complete(&mut db, &answers);
    let names = Arc::new(Names::of(&db, aliases, &answers));
    System { db: Arc::new(db), names, aliases, answers, dirs: 0 }
}

// fontconfig makes the metric aliases, and a Mac has no fontconfig: a browser there uses none, a
// Homebrew one included, so it is never asked
const ALIASES: bool = !cfg!(target_os = "macos");

static SYSTEM: OnceLock<System> = OnceLock::new();
/// The fonts of this process once the folders of [`add_dir`] are in them: a snapshot made by a worker and
/// never freed (one for each pack the plugin fetches, a few in a session at most), so a drawing reads it with
/// one atomic load and no lock, which a process of its own made by a fork could never rely on.
static CURRENT: AtomicPtr<System> = AtomicPtr::new(std::ptr::null_mut());
/// One maker of [`CURRENT`] at a time. A forked child never takes it ([`current`]).
static ADDING: Mutex<()> = Mutex::new(());
/// The folders [`add_dir`] was given, and how many times the list grew.
static DIRS: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());
static DIRS_MADE: AtomicUsize = AtomicUsize::new(0);

/// The fonts of this process, found once, before the fork of a worker. On a machine with
/// fontconfig it is asked first (see [`ask`]); this runs on a worker, once, and only for an SVG
/// that can hold text. The search and the questions take their variables from the environment the
/// submitting thread read ([`note_env`]), never from the process's on the worker.
pub fn system() -> &'static System {
    let want = DIRS_MADE.load(Ordering::Acquire);
    let now = current();
    if now.dirs == want {
        return now;
    }
    // a folder came since: the next snapshot has its faces. This is a worker (or a test), never a forked child.
    let _one = ADDING.lock().unwrap_or_else(|e| e.into_inner());
    let now = current();
    let dirs = DIRS.lock().unwrap_or_else(|e| e.into_inner()).clone();
    // (a snapshot is made from the fonts of the machine and every folder, in the order they came)
    let want = DIRS_MADE.load(Ordering::Acquire);
    if now.dirs == want {
        return now;
    }
    let base = SYSTEM.get().unwrap_or(now);
    let mut next = with_dirs(base, &dirs);
    next.dirs = want;
    let next = Box::leak(Box::new(next));
    CURRENT.store(next, Ordering::Release);
    next
}

/// The fonts of `base` and the faces of the font files in `dirs` (and the folders in them), the names of the
/// families made again so that a text that names one finds it. A character that a face of a folder has is
/// drawn from it where no face of the machine has it: the faces come last.
pub fn with_dirs(base: &System, dirs: &[PathBuf]) -> System {
    let mut db = (*base.db).clone();
    for dir in dirs {
        db.load_fonts_dir(dir);
    }
    let names = Arc::new(Names::of(&db, base.aliases, &base.answers));
    System { db: Arc::new(db), names, aliases: base.aliases, answers: base.answers.clone(), dirs: base.dirs }
}

/// The fonts of this process as they are, with no chance of making them: what a forked child draws with
/// (the worker that forked it called [`system`] first). Where nothing was made yet they are found now.
pub fn current() -> &'static System {
    let added = CURRENT.load(Ordering::Acquire);
    if !added.is_null() {
        // SAFETY: a snapshot made by `system`, leaked on purpose: it lives as long as the process.
        return unsafe { &*added };
    }
    SYSTEM.get_or_init(|| found(fc_match(), &env_for_search()))
}

/// The faces in the files of `dir` (and the folders in it) join the fonts of this process, for the drawings
/// that start after this returns; how many font files it holds. A pack the plugin fetched lands here. It only
/// notes the folder: the faces are read by the next job that needs the fonts, on its worker, so the caller
/// (the editor's own thread) pays for a listing and nothing else. The names of the families are made again
/// with them, so a text that names one finds it.
pub fn add_dir(dir: &Path) -> usize {
    let files = std::fs::read_dir(dir)
        .map(|d| d.flatten().filter(|e| matches!(e.path().extension().and_then(|x| x.to_str()).map(str::to_ascii_lowercase).as_deref(), Some("ttf" | "otf" | "ttc" | "otc"))).count())
        .unwrap_or(0);
    let mut dirs = DIRS.lock().unwrap_or_else(|e| e.into_inner());
    if !dirs.iter().any(|d| d == dir) {
        dirs.push(dir.to_path_buf());
        DIRS_MADE.fetch_add(1, Ordering::Release);
    }
    files
}

/// [`system`], asking `program`. The fonts of a process are found once, so this counts only before
/// the first of them: a test uses it to stand in for the program of the machine.
pub fn system_asking(program: &OsStr) -> &'static System {
    SYSTEM.get_or_init(|| found(program, &env_for_search()))
}

/// The fonts of the machine, found with the variables of `env` and nothing else of the process's.
fn found(program: &OsStr, env: &FontEnv) -> System {
    let answers = if ALIASES { ask(program, ASK_CAP, env) } else { Answers::none() };
    system_asked(|db| db.load_system_fonts_with(&|name| env.get(name)), ALIASES, answers)
}

/// The metric families of each kind: Arial, Times New Roman and Courier New, the clones that
/// are metric compatible with them, and the family a Mac has in their place. Fontconfig makes
/// these aliases, so a browser on Linux draws a family of a kind in the first of the kind
/// that the machine has, in this order, and skips the name when it has none. A Mac has no
/// fontconfig, so a browser there skips these names like any other it lacks. Names in lowercase.
const METRIC: [&[&str]; 3] = [
    &["arial", "arimo", "liberation sans", "helvetica"],
    &["times new roman", "tinos", "liberation serif", "times"],
    &["courier new", "cousine", "liberation mono", "courier"],
];
/// Of each kind of [`METRIC`] the first three names are the family and its two clones, which is
/// what an answer of fontconfig must be to stand in for the kind.
const CLONES: usize = 3;

/// What stands in for `lower`, a family the machine lacks, if it is a metric family: the clone
/// that fontconfig answered for its kind, and where its answer names no face of the machine the
/// first of the kind that the machine has ([`Names::of`]). With none the name is skipped.
fn metric<'a>(names: &'a Names, lower: &str) -> Option<Family<'a>> {
    let kind = METRIC.iter().position(|kind| kind.contains(&lower))?;
    names.clones[kind].as_deref().map(Family::Name)
}

/// `system-ui`. Fontconfig answers for it with its default sans, which goes by
/// its own list and passes over the clone of Arial that `sans-serif` is: the
/// answer for a text with no family. Where it gave none, the faces its lists
/// start with, Noto Sans and DejaVu Sans. Without fontconfig it is the sans generic.
fn system_ui(names: &Names) -> Family<'_> {
    let fixed = if names.aliases { ["noto sans", "dejavu sans"].iter().find_map(|name| names.get(name)) } else { None };
    names.own_ui.as_deref().or(fixed).map_or(Family::SansSerif, Family::Name)
}

/// What a text asks for in one place of its `font-family` list, as CSS reads
/// it: a generic keyword or a family name, whatever its case. A name that the
/// machine has a face for is that face. One that it lacks is skipped, so that
/// the next in the list decides, unless it is a metric family and the machine
/// has a clone of its kind.
fn entry<'a>(names: &'a Names, f: &'a FontFamily) -> Option<Family<'a>> {
    match f {
        FontFamily::Serif => Some(Family::Serif),
        FontFamily::SansSerif => Some(Family::SansSerif),
        FontFamily::Cursive => Some(Family::Cursive),
        FontFamily::Fantasy => Some(Family::Fantasy),
        FontFamily::Monospace => Some(Family::Monospace),
        FontFamily::Named(s) => {
            // usvg reads a keyword only in lowercase, and has no word for system-ui. CSS's ui-serif,
            // ui-sans-serif and ui-monospace are the fonts of Safari: a browser here skips them, as
            // the last arm does
            let lower = s.to_ascii_lowercase();
            match lower.as_str() {
                "serif" => Some(Family::Serif),
                "sans-serif" => Some(Family::SansSerif),
                "system-ui" => Some(system_ui(names)),
                "cursive" => Some(Family::Cursive),
                "fantasy" => Some(Family::Fantasy),
                "monospace" => Some(Family::Monospace),
                _ => names.get(&lower).map(Family::Name).or_else(|| if names.aliases { metric(names, &lower) } else { None }),
            }
        }
    }
}

/// How `font` is looked for: the families it names, in order, then the last resort.
pub fn selector(names: Arc<Names>) -> FontSelectionFn<'static> {
    Box::new(move |font, db| {
        let mut list: Vec<Family> = font.families().iter().filter_map(|f| entry(&names, f)).collect();
        // the default font of a browser, as usvg's own selector ends its list with its default
        list.push(names.last());
        let stretch = match font.stretch() {
            FontStretch::UltraCondensed => Stretch::UltraCondensed,
            FontStretch::ExtraCondensed => Stretch::ExtraCondensed,
            FontStretch::Condensed => Stretch::Condensed,
            FontStretch::SemiCondensed => Stretch::SemiCondensed,
            FontStretch::Normal => Stretch::Normal,
            FontStretch::SemiExpanded => Stretch::SemiExpanded,
            FontStretch::Expanded => Stretch::Expanded,
            FontStretch::ExtraExpanded => Stretch::ExtraExpanded,
            FontStretch::UltraExpanded => Stretch::UltraExpanded,
        };
        let style = match font.style() {
            FontStyle::Normal => Style::Normal,
            FontStyle::Italic => Style::Italic,
            FontStyle::Oblique => Style::Oblique,
        };
        db.query(&Query { families: &list, weight: Weight(font.weight()), stretch, style })
    })
}

// ------------------------------------------------------------ characters no face has

/// What the draw of one process learned about the characters its text needed a fallback face for.
#[derive(Default)]
pub struct Notes {
    /// The packs (bits of [`super::scripts`]) that would draw the characters no face has.
    pub mask: u32,
    /// For each character a fallback face was needed for, the PostScript name of the face the text asked
    /// for and the character, at most [`PAIR_CAP`] of them, once each: what the macOS cascade is asked
    /// (only on a Mac, where it is used).
    pub pairs: Vec<(String, char)>,
}

/// The most pairs one draw records.
pub const PAIR_CAP: usize = 4096;

thread_local! {
    static NOTES: std::cell::RefCell<Notes> = std::cell::RefCell::new(Notes::default());
}

/// The notes of this thread since the last call, and the notes start afresh. The process a drawing runs in
/// asks once the drawing is done.
pub fn take_notes() -> Notes {
    NOTES.with(|n| std::mem::take(&mut *n.borrow_mut()))
}

fn note_pair(primary: &str, c: char) {
    if !cfg!(target_os = "macos") || primary.is_empty() {
        return;
    }
    NOTES.with(|n| {
        let mut n = n.borrow_mut();
        if n.pairs.len() < PAIR_CAP && !n.pairs.iter().any(|(p, k)| *k == c && p == primary) {
            n.pairs.push((primary.to_string(), c));
        }
    });
}

fn note_missing(c: char) {
    if let Some(bit) = super::scripts::pack_of(c) {
        NOTES.with(|n| n.borrow_mut().mask |= 1 << bit);
    }
}

/// How a character that the face of a text lacks finds a face that has it: first what the macOS cascade
/// answered for the face and the character ([`super::cascade`]), else the first face of the database with
/// it (usvg's own rule). The character no face has is noted: the packs that would draw it go back with the
/// answer, and the cascade is asked about the rest.
pub fn fallback(cascade: Option<&'static super::cascade::Table>) -> FallbackSelectionFn<'static> {
    let default = FontResolver::default_fallback_selector();
    Box::new(move |c, used, db| {
        let primary = used.first().and_then(|id| db.face(*id)).map(|f| f.post_script_name.clone()).unwrap_or_default();
        if let Some(entry) = cascade.and_then(|t| t.get(&primary, c)) {
            let found = |db: &Database| db.faces().find(|f| f.post_script_name == entry.postscript).map(|f| f.id);
            let id = found(db).or_else(|| {
                // a face of a file the machine's search did not find (a font the system downloads)
                Arc::make_mut(db).load_font_file(&entry.path).ok()?;
                found(db)
            });
            if let Some(id) = id.filter(|id| !used.contains(id)) {
                return Some(id);
            }
        }
        note_pair(&primary, c);
        let found = default(c, used, db);
        if found.is_none() {
            note_missing(c);
        }
        found
    })
}

/// The advance, in pixels, a browser on a Mac gives a glyph of Apple Color Emoji at `size`: 1.25 times the size up
/// to 16 px, the size from 24 px, between them the line that joins the two (`12 + size / 2`), rounded to a whole
/// pixel with halves up. The font's own table says 1 em; the text engine reports another number for each size, and
/// Chrome's layout takes it. Measured against Chrome for Testing in 41 sizes from 6 to 40 px (spec: `image_svg.rs`).
pub fn apple_color_emoji_advance(size: f32) -> f32 {
    let x = if size <= 16.0 {
        1.25 * size
    } else if size < 24.0 {
        12.0 + 0.5 * size
    } else {
        size
    };
    (x + 0.5).floor()
}

/// The face Chrome draws a character of Hebrew, Arabic, Greek or Cyrillic in under the generic families on a Mac
/// ([`super::cascade::chrome_script_face`]): None elsewhere, for the other scripts and where the machine has not the
/// face.
pub fn script_face() -> ScriptFn<'static> {
    Box::new(move |c, primary, db| {
        if !cfg!(target_os = "macos") {
            return None;
        }
        let want = super::cascade::chrome_script_face(&db.face(primary)?.post_script_name, c)?;
        db.faces().find(|f| f.post_script_name == want).map(|f| f.id)
    })
}

/// The advance a glyph has on a Mac where the font's own table says another: Apple Color Emoji's. None elsewhere
/// and for every other face.
pub fn advance() -> AdvanceFn<'static> {
    Box::new(move |db, id, _glyph, size| {
        if !cfg!(target_os = "macos") {
            return None;
        }
        (db.face(id)?.post_script_name == "AppleColorEmoji").then(|| apple_color_emoji_advance(size))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What Chrome for Testing 156 on a Mac measured for the width of one emoji (U+1F600) in `font-size` px, sizes
    /// from 6 to 40 and some that are not whole (a page of `<span style="font-size: ...">`, `getBoundingClientRect`).
    const CHROME_EMOJI: [(f32, f32); 42] = [(6.0, 8.0), (7.0, 9.0), (8.0, 10.0), (9.0, 11.0), (10.0, 13.0), (10.5, 13.0), (11.0, 14.0), (12.0, 15.0), (12.5, 16.0), (13.0, 16.0), (13.5, 17.0), (14.0, 18.0), (14.4, 18.0), (15.0, 19.0), (16.0, 20.0), (17.0, 21.0), (17.6, 21.0), (18.0, 21.0), (19.0, 22.0), (20.0, 22.0), (21.0, 23.0), (21.3, 23.0), (22.0, 23.0), (22.5, 23.0), (23.0, 24.0), (24.0, 24.0), (25.0, 25.0), (26.0, 26.0), (27.0, 27.0), (28.0, 28.0), (29.0, 29.0), (30.0, 30.0), (31.0, 31.0), (32.0, 32.0), (33.0, 33.0), (34.0, 34.0), (35.0, 35.0), (36.0, 36.0), (37.0, 37.0), (38.0, 38.0), (39.0, 39.0), (40.0, 40.0)];

    #[test]
    fn the_advance_of_apple_color_emoji_is_what_chrome_measures_at_every_size() {
        for (size, chrome) in CHROME_EMOJI {
            assert_eq!(apple_color_emoji_advance(size), chrome, "at {size} px");
        }
    }
    use resvg::tiny_skia::{Pixmap, Transform};
    use resvg::usvg::fontdb::{FaceInfo, Language, ID};
    use resvg::usvg::Tree;
    use std::cell::RefCell;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Instant;

    const NS: &str = "xmlns=\"http://www.w3.org/2000/svg\"";

    /// What a machine with no fonts ends up with.
    fn bare() -> System {
        system_with(|_| {})
    }

    /// A face of the machine under test: `family`, with the look of the shipped `face`. So a test
    /// has the families of another machine, whatever this one has, and tells them apart by what they
    /// draw.
    fn has(db: &mut Database, family: &str, face: &'static [u8]) {
        has_as(db, family, face, Style::Normal, Stretch::Normal);
    }

    fn has_as(db: &mut Database, family: &str, face: &'static [u8], style: Style, stretch: Stretch) {
        db.push_face_info(FaceInfo {
            id: ID::dummy(),
            source: Source::Binary(Arc::new(face)),
            index: 0,
            families: vec![(family.to_string(), Language::English_UnitedStates)],
            post_script_name: family.replace(' ', ""),
            style,
            weight: Weight::NORMAL,
            stretch,
            monospaced: false,
        });
    }

    /// A machine whose generics are all told apart, serif being the face that `serif` names:
    /// cursive and fantasy have a look of their own, so a word read as the wrong generic shows.
    /// It has a Times New Roman, as a machine with fontconfig has one or a clone of it: without
    /// one the last resort of a text is the sans generic, not serif.
    fn with_generics(serif: &str) -> System {
        let mut sys = system_with(|db| {
            has(db, "Test Cursive", SHIPPED_SANS[1]);
            has(db, "Test Fantasy", SHIPPED_SANS[2]);
            has(db, "Times New Roman", SHIPPED_SANS[0]);
        });
        let db = Arc::get_mut(&mut sys.db).expect("the database is nobody else's");
        db.set_serif_family(serif);
        db.set_cursive_family("Test Cursive");
        db.set_fantasy_family("Test Fantasy");
        sys
    }

    /// With a serif family that is not the sans one, so that serif, sans and monospace text are told
    /// apart by what they draw on any machine (serif and monospace share a face).
    fn serif_is_mono() -> System {
        with_generics(SHIPPED_MONO_FAMILY)
    }

    fn draw_with(opt: &Options<'static>, svg: &str) -> Pixmap {
        let tree = Tree::from_str(svg, opt).unwrap();
        let s = tree.size();
        let mut pm = Pixmap::new(s.width() as u32, s.height() as u32).unwrap();
        resvg::render(&tree, Transform::identity(), &mut pm.as_mut());
        pm
    }

    /// What `svg` draws on `sys`, under the same options a worker has.
    fn draw(sys: &System, svg: &str) -> Pixmap {
        let mut opt = Options::default();
        sys.apply(&mut opt);
        draw_with(&opt, svg)
    }

    fn ink(pm: &Pixmap) -> usize {
        pm.data().chunks_exact(4).filter(|p| p[3] > 100).count()
    }

    fn text(attrs: &str, label: &str) -> String {
        format!("<svg {NS} width=\"300\" height=\"60\"><text x=\"5\" y=\"40\" font-size=\"30\" {attrs}>{label}</text></svg>")
    }

    /// The pixels of "Hello World" in the family list `families`, as a `font-family` attribute says it.
    fn said(sys: &System, families: &str) -> Vec<u8> {
        let pm = draw(sys, &text(&format!("font-family=\"{families}\""), "Hello World"));
        assert!(ink(&pm) > 100, "{families:?} drew no text");
        pm.data().to_vec()
    }

    fn found(db: &Database, family: Family, weight: Weight, style: Style) -> String {
        let id = db.query(&Query { families: &[family], weight, stretch: Stretch::Normal, style }).expect("no face");
        let face = db.face(id).unwrap();
        format!("{} {} {:?}", face.families[0].0, face.weight.0, face.style)
    }

    #[test]
    fn the_shipped_faces_are_what_their_families_say() {
        let sys = bare();
        let db = &sys.db;
        // Noto Sans in three, Noto Sans Mono, Liberation Serif in three, Noto Sans Arabic and Hebrew
        assert_eq!(db.len(), 9);
        assert_eq!(found(db, Family::SansSerif, Weight::NORMAL, Style::Normal), "Noto Sans 400 Normal");
        assert_eq!(found(db, Family::SansSerif, Weight::BOLD, Style::Normal), "Noto Sans 700 Normal");
        assert_eq!(found(db, Family::SansSerif, Weight::NORMAL, Style::Italic), "Noto Sans 400 Italic");
        assert_eq!(found(db, Family::Serif, Weight::NORMAL, Style::Normal), "Liberation Serif 400 Normal");
        assert_eq!(found(db, Family::Serif, Weight::BOLD, Style::Normal), "Liberation Serif 700 Normal");
        assert_eq!(found(db, Family::Serif, Weight::NORMAL, Style::Italic), "Liberation Serif 400 Italic");
        assert_eq!(found(db, Family::Monospace, Weight::NORMAL, Style::Normal), "Noto Sans Mono 400 Normal");
    }

    #[test]
    fn a_system_that_loads_nothing_still_has_a_face_for_every_generic() {
        // `complete` is part of making a system: a machine that has no fonts must not draw no text
        let sys = system_with(|_| {});
        // cursive and fantasy are left to the last resort of every list
        for generic in [Family::SansSerif, Family::Serif, Family::Monospace] {
            let name = sys.db.family_name(&generic).to_string();
            assert!(sys.db.faces().any(|f| f.families.iter().any(|(n, _)| *n == name)), "{generic:?} is {name:?}, which no face has");
        }
        assert_eq!(found(&sys.db, Family::SansSerif, Weight::NORMAL, Style::Normal), "Noto Sans 400 Normal");
        assert!(sys.names.get("noto sans").is_some() && sys.names.get("noto sans mono").is_some(), "the names are made after the faces are complete");
    }

    #[test]
    fn a_machine_with_no_fonts_draws_text_of_any_family() {
        let sys = bare();
        for attrs in [
            "",
            "font-family=\"sans-serif\"",
            "font-family=\"serif\"",
            "font-family=\"monospace\"",
            "font-family=\"cursive\"",
            "font-family=\"fantasy\"",
            "font-family=\"Times,serif\"",
            "font-family=\"No Such Family\"",
            "font-family=\"'DejaVu Sans', 'Bitstream Vera Sans', sans-serif\"",
        ] {
            assert!(ink(&draw(&sys, &text(attrs, "Hello"))) > 100, "{attrs:?}");
        }
    }

    #[test]
    fn a_machine_with_no_fonts_gets_no_text_without_this() {
        // the case the faces are for, kept in view: nothing is drawn, and nothing says so
        let db = Database::new();
        let names = Arc::new(Names::of(&db, true, &Answers::none()));
        assert_eq!(ink(&draw(&System { db: Arc::new(db), names, aliases: true, answers: Answers::none(), dirs: 0 }, &text("", "Hello"))), 0);
    }

    #[test]
    fn scripts_of_the_shipped_faces_are_drawn() {
        let sys = bare();
        for label in ["Stra\u{df}e caf\u{e9}", "\u{3b1}\u{3b2}\u{3b3} \u{3a3}", "\u{41f}\u{440}\u{438}\u{432}\u{435}\u{442}", "\u{1ea1}\u{1ec7}", "e\u{301}a\u{308}"] {
            assert!(ink(&draw(&sys, &text("", label))) > 60, "{label}");
        }
    }

    #[test]
    fn weights_styles_and_columns_come_from_their_faces() {
        let sys = bare();
        let plain = draw(&sys, &text("font-family=\"sans-serif\"", "Hello"));
        let bold = draw(&sys, &text("font-family=\"sans-serif\" font-weight=\"bold\"", "Hello"));
        let italic = draw(&sys, &text("font-family=\"sans-serif\" font-style=\"italic\"", "Hello"));
        assert!(ink(&bold) > ink(&plain) + ink(&plain) / 5);
        assert_ne!(plain.data(), italic.data());
        let right = |pm: &Pixmap| (0..300).rev().find(|x| (0..60).any(|y| pm.data()[(y * 300 + x) * 4 + 3] > 100)).unwrap();
        let mono = "font-family=\"monospace\"";
        let (narrow, wide) = (right(&draw(&sys, &text(mono, "lllllllll"))), right(&draw(&sys, &text(mono, "WWWWWWWWW"))));
        assert!(narrow.abs_diff(wide) <= 8, "{narrow} {wide}");
    }

    #[test]
    fn the_faces_of_the_system_come_first() {
        // a system that has the sans of the library gets no second copy of it, and its own serif and
        // monospace families are what is missing
        let mut db = Database::new();
        ship(&mut db, &SHIPPED_SANS[..1]);
        complete(&mut db, &Answers::none());
        // the sans, the mono and (a machine with no serif) Liberation Serif in three, and Arabic and Hebrew
        assert_eq!(db.len(), 7, "the system's face and what the library adds: mono, serif in three, two scripts");
        assert_eq!(found(&db, Family::SansSerif, Weight::NORMAL, Style::Normal), "Noto Sans 400 Normal");
        assert_eq!(found(&db, Family::Monospace, Weight::NORMAL, Style::Normal), "Noto Sans Mono 400 Normal");
        // a system with a monospace family only: nothing shipped takes its place
        let mut db = Database::new();
        ship(&mut db, &SHIPPED_MONO);
        complete(&mut db, &Answers::none());
        assert_eq!(db.len(), 9, "the mono face, sans in three, serif in three, two scripts");
        assert_eq!(db.family_name(&Family::Monospace), "Noto Sans Mono");
        assert_eq!(db.family_name(&Family::SansSerif), "Noto Sans");
    }

    /// The two machines these tests run on: serif is the sans face (what a machine with no serif face
    /// gets) or the monospace one. A text that falls to serif by mistake is told from one that does
    /// not on at least one of them, whatever the real machine has.
    fn machines() -> [(&'static str, System); 2] {
        [("serif is sans", with_generics(SHIPPED_SANS_FAMILY)), ("serif is mono", serif_is_mono())]
    }

    #[test]
    fn the_shipped_faces_tell_sans_serif_and_mono_apart() {
        // the control of the tests below: each generic draws differently from the other two, or the
        // two machines would prove nothing
        let sys = serif_is_mono();
        let (sans, serif, mono) = (said(&sys, "sans-serif"), said(&sys, "serif"), said(&sys, "monospace"));
        assert!(sans != serif && sans != mono, "sans looks like another family");
        assert!(serif == mono, "serif is the mono face on this machine");
        // a machine with no serif face has Liberation Serif for it, a face of its own
        let bare = bare();
        assert!(said(&bare, "serif") == said(&bare, "Liberation Serif"), "serif is not Liberation Serif here");
        assert!(said(&bare, "serif") != said(&bare, "sans-serif") && said(&bare, "serif") != said(&bare, "monospace"), "serif looks like another family");
        for (machine, sys) in machines() {
            let (serif, cursive, fantasy) = (said(&sys, "serif"), said(&sys, "cursive"), said(&sys, "fantasy"));
            assert!(cursive != serif && fantasy != serif && cursive != fantasy, "{machine}: cursive or fantasy looks like another family");
        }
    }

    #[test]
    fn a_generic_keyword_in_any_case_is_that_generic() {
        for (machine, sys) in machines() {
            for (written, lower) in [
                ("NoSuch,sans-Serif", "NoSuch,sans-serif"),
                ("NoSuch,SANS-SERIF", "NoSuch,sans-serif"),
                ("NoSuch,SERIF", "NoSuch,serif"),
                ("NoSuch,Serif", "NoSuch,serif"),
                ("NoSuch,MONOSPACE", "NoSuch,monospace"),
                ("NoSuch,Monospace", "NoSuch,monospace"),
                ("NoSuch,Cursive", "NoSuch,cursive"),
                ("NoSuch,Fantasy", "NoSuch,fantasy"),
                ("SANS-SERIF", "sans-serif"),
            ] {
                assert!(said(&sys, written) == said(&sys, lower), "{machine}: {written:?} is not drawn as {lower:?}");
            }
        }
        // and the words are the generics, not the serif that a family nobody has falls to
        let sys = serif_is_mono();
        assert!(said(&sys, "NoSuch,sans-Serif") != said(&sys, "NoSuch,serif"), "sans-Serif was read as serif");
        assert!(said(&sys, "NoSuch,sans-Serif") == said(&sys, "sans-serif"));
        assert!(said(&sys, "NoSuch,MONOSPACE") != said(&sys, "sans-serif"), "MONOSPACE was read as sans");
        let sys = bare();
        assert!(said(&sys, "NoSuch,MONOSPACE") == said(&sys, "monospace") && said(&sys, "monospace") != said(&sys, "serif"));
    }

    #[test]
    fn a_generic_is_what_a_browser_makes_of_it_on_each_machine() {
        // Chrome and Electron on macOS: Times, Helvetica, Menlo and Apple Chancery, though a Mac also
        // has Times New Roman, Arial, Courier New and Comic Sans MS (font defaults in their locale.pak,
        // measured against Chrome). No other machine has the first of each, so one order serves all.
        // Chromium on Linux: sans-serif and serif are Arial and Times New Roman or a metric clone of
        // them, Arimo and Tinos before Liberation, then fontconfig's list; monospace is fontconfig's
        // list alone, whatever clone of Courier New the machine has (measured on Debian 13).
        let table: [(Family, &[&str], &str); 19] = [
            (Family::Monospace, &["Courier New", "Menlo"], "Menlo"),
            (Family::Monospace, &["Consolas", "Monaco", "Courier New", "Menlo"], "Menlo"),
            (Family::SansSerif, &["Arial", "Helvetica"], "Helvetica"),
            (Family::Serif, &["Times New Roman", "Times"], "Times"),
            (Family::Cursive, &["Comic Sans MS", "Apple Chancery"], "Apple Chancery"),
            // a machine that has only one of them, a Linux with the metric clones, one with DejaVu alone
            (Family::Monospace, &["Courier New", "Liberation Mono"], "Courier New"),
            (Family::SansSerif, &["Arial", "Liberation Sans"], "Arial"),
            (Family::Serif, &["Times New Roman", "Liberation Serif"], "Times New Roman"),
            (Family::Monospace, &["Liberation Mono", "DejaVu Sans Mono"], "DejaVu Sans Mono"),
            (Family::Monospace, &["Courier New", "DejaVu Sans Mono"], "DejaVu Sans Mono"),
            (Family::Monospace, &["Noto Sans Mono", "DejaVu Sans Mono"], "DejaVu Sans Mono"),
            (Family::Monospace, &["Cousine"], "Cousine"),
            (Family::SansSerif, &["DejaVu Sans", "Noto Sans"], "Noto Sans"),
            (Family::SansSerif, &["DejaVu Sans", "Noto Sans", "Liberation Sans"], "Liberation Sans"),
            (Family::SansSerif, &["Liberation Sans", "Arimo"], "Arimo"),
            (Family::Serif, &["DejaVu Serif", "Noto Serif"], "Noto Serif"),
            (Family::Serif, &["Noto Serif", "Liberation Serif"], "Liberation Serif"),
            (Family::Serif, &["Liberation Serif", "Tinos"], "Tinos"),
            (Family::Cursive, &["Comic Sans MS"], "Comic Sans MS"),
        ];
        for (generic, machine, want) in table {
            let sys = system_with(|db| {
                for family in machine {
                    has(db, family, SHIPPED_SANS[0]);
                }
            });
            assert_eq!(sys.db.family_name(&generic), want, "{generic:?} on a machine with {machine:?}");
        }
    }

    #[test]
    fn a_generic_draws_in_the_face_it_says_on_a_machine_that_has_both() {
        // the same through a text: the families that lost are told from the ones that won by their look
        let sys = system_with(|db| {
            for (won, lost) in [("Menlo", "Courier New"), ("Helvetica", "Arial"), ("Times", "Times New Roman"), ("Apple Chancery", "Comic Sans MS")] {
                has(db, won, SHIPPED_MONO[0]);
                has(db, lost, SHIPPED_SANS[0]);
            }
        });
        for (generic, won, lost) in [
            ("monospace", "Menlo", "Courier New"),
            ("sans-serif", "Helvetica", "Arial"),
            ("serif", "Times", "Times New Roman"),
            ("cursive", "Apple Chancery", "Comic Sans MS"),
            ("ui-monospace, SFMono-Regular, Menlo, Consolas, monospace", "Menlo", "Courier New"),
        ] {
            assert!(said(&sys, generic) == said(&sys, won), "{generic:?} is not drawn as {won:?}");
            assert!(said(&sys, generic) != said(&sys, lost), "{generic:?} is drawn as {lost:?}");
        }
    }

    #[test]
    fn a_text_that_names_no_family_is_drawn_in_the_serif_generic() {
        // as a browser draws it, where usvg's own default is Times New Roman by name
        let sys = system_with(|db| {
            has(db, "Times", SHIPPED_MONO[0]);
            has(db, "Times New Roman", SHIPPED_SANS[0]);
        });
        let none = draw(&sys, &text("", "Hello World"));
        assert!(none.data() == &said(&sys, "serif")[..], "not drawn as serif");
        assert!(none.data() != &said(&sys, "Times New Roman")[..], "drawn as Times New Roman");
    }

    #[test]
    fn the_generics_of_css_that_name_no_family_are_generics() {
        for (machine, sys) in machines() {
            for (css, generic) in [
                ("system-ui", "sans-serif"),
                ("SYSTEM-UI", "sans-serif"),
            ] {
                assert!(said(&sys, css) == said(&sys, generic), "{machine}: {css:?} is not drawn as {generic:?}");
                // and what follows it is not what decides: the first that is a generic or a face does
                assert!(said(&sys, &format!("{css},serif")) == said(&sys, generic), "{machine}: {css:?},serif is not drawn as {generic:?}");
            }
        }
    }

    #[test]
    fn the_ui_words_of_css_are_skipped_as_a_browser_skips_them() {
        // the fonts of Safari: Chrome and Chromium have no face for them, so the next in the list decides
        for (machine, sys) in machines() {
            for (css, next) in [
                ("ui-serif,monospace", "monospace"),
                ("ui-sans-serif,monospace", "monospace"),
                ("ui-monospace,sans-serif", "sans-serif"),
                ("UI-Monospace,sans-serif", "sans-serif"),
                ("ui-monospace,Noto Sans", "Noto Sans"),
                ("ui-monospace", "serif"),
                ("ui-sans-serif", "serif"),
                ("ui-serif", "serif"),
            ] {
                assert!(said(&sys, css) == said(&sys, next), "{machine}: {css:?} is not drawn as {next:?}");
            }
        }
    }

    #[test]
    fn system_ui_is_the_default_sans_of_a_machine_with_fontconfig() {
        // what fontconfig answers for its default, which goes by its own list: not the metric clone that
        // the sans generic is (measured with Chromium on Debian 13)
        let looks = |db: &mut Database| {
            has(db, "Liberation Sans", SHIPPED_SANS[1]);
            has(db, "DejaVu Sans", SHIPPED_SANS[2]);
        };
        let sys = system_with(looks);
        assert!(said(&sys, "system-ui") == said(&sys, "DejaVu Sans"), "system-ui is not DejaVu Sans");
        assert!(said(&sys, "system-ui") != said(&sys, "sans-serif"), "system-ui is the metric clone");
        let sys = system_with(|db| {
            looks(db);
            has(db, "Noto Sans", SHIPPED_MONO[0]);
        });
        assert!(said(&sys, "system-ui") == said(&sys, "Noto Sans"), "system-ui is not Noto Sans");
        let sys = system_with(|db| has(db, "Liberation Sans", SHIPPED_SANS[1]));
        assert!(said(&sys, "system-ui") == said(&sys, "sans-serif"), "system-ui has no face of its own here");
    }

    #[test]
    fn a_family_name_in_any_case_is_that_family() {
        for (machine, sys) in machines() {
            for (written, real) in [
                ("noto sans", "Noto Sans"),
                ("NOTO SANS", "Noto Sans"),
                ("noto sans mono", "Noto Sans Mono"),
                ("NOTO SANS MONO", "Noto Sans Mono"),
                ("nOtO sAnS mOnO", "Noto Sans Mono"),
            ] {
                assert!(said(&sys, written) == said(&sys, real), "{machine}: {written:?} is not drawn as {real:?}");
            }
            // two faces that a mistake would swap
            assert!(said(&sys, "noto sans") != said(&sys, "Noto Sans Mono"), "{machine}: noto sans is drawn in the mono face");
            assert!(said(&sys, "NOTO SANS MONO") != said(&sys, "Noto Sans"), "{machine}: NOTO SANS MONO is drawn in the sans face");
        }
    }

    /// A machine with DejaVu Sans and DejaVu Sans Mono and nothing else: no Arial, Times New Roman or
    /// Courier New, and no clone of any of them. Each face has a look of its own.
    fn dejavu_only() -> System {
        system_with(|db| {
            has(db, "DejaVu Sans", SHIPPED_SANS[0]);
            has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
        })
    }

    #[test]
    fn a_metric_family_with_no_clone_is_skipped() {
        // Arial and its kin, Times New Roman and its kin, Courier New and its kin: with no face of the
        // kind to stand in for them a browser skips the name like any other it lacks, and the next
        // in the list decides
        let sys = dejavu_only();
        for family in ["Arial", "arial", "Helvetica", "helvetica", "Arimo", "Liberation Sans", "Courier New", "courier new", "Courier", "Cousine", "Liberation Mono"] {
            assert!(said(&sys, &format!("{family}, monospace")) == said(&sys, "monospace"), "{family}, monospace is not drawn as monospace");
        }
        // This machine has no serif face and no clone of Times New Roman, so Liberation Serif, which
        // ships with the library for it (it has the advances of Times New Roman), is the face of those
        // names, where they were skipped before it shipped.
        for family in ["Times New Roman", "times new roman", "Times", "Tinos", "Liberation Serif"] {
            assert!(said(&sys, &format!("{family}, monospace")) == said(&sys, "Liberation Serif"), "{family}, monospace is not drawn as Liberation Serif");
        }
        assert!(said(&sys, "Liberation Serif") != said(&sys, "monospace") && said(&sys, "Liberation Serif") != said(&sys, "sans-serif"));
        assert!(said(&sys, "Arial, monospace") == said(&sys, "monospace"), "Arial, monospace is not drawn as monospace");
        assert!(said(&sys, "Courier New, sans-serif") == said(&sys, "sans-serif"), "Courier New, sans-serif is not drawn as sans");
        // and the faces are told apart, or the rows above prove nothing
        assert!(said(&sys, "monospace") != said(&sys, "sans-serif"));
        // the name alone is Liberation Serif, which is also the last resort of this machine: the default of a browser is Times New Roman
        assert!(said(&sys, "Times New Roman") == said(&sys, "Liberation Serif"), "Times New Roman alone is not drawn as Liberation Serif");
        // a clone the machine has is what draws the name, as it was
        let sys = system_with(|db| {
            has(db, "DejaVu Sans", SHIPPED_SANS[0]);
            has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
            has(db, "Cousine", SHIPPED_SANS[1]);
        });
        assert!(said(&sys, "Courier New, sans-serif") == said(&sys, "Cousine"), "Courier New is not drawn in its clone");
        assert!(said(&sys, "Arial, monospace") == said(&sys, "monospace"), "Arial has no clone here");
    }

    #[test]
    fn the_last_resort_needs_a_face_of_times_or_is_sans() {
        // a browser's default font is Times New Roman, and fontconfig draws it in that face or a clone
        // of it; with none the default is fontconfig's own sans
        let texts = |sys: &System| {
            [
                draw(sys, &text("", "Hello World")).data().to_vec(),
                said(sys, "Verdana"),
                said(sys, "No Such Family"),
                said(sys, "Verdana, Geneva"),
            ]
        };
        // Debian with DejaVu and nothing else: a serif face that is not Times
        let sys = system_with(|db| {
            has(db, "DejaVu Sans", SHIPPED_SANS[0]);
            has(db, "DejaVu Serif", SHIPPED_SANS[1]);
            has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
        });
        assert!(said(&sys, "serif") != said(&sys, "sans-serif"), "serif looks like sans here");
        for (i, drawn) in texts(&sys).iter().enumerate() {
            assert!(drawn == &said(&sys, "sans-serif"), "row {i}: the last resort is not the sans generic on a machine with no Times");
        }
        for times in ["Tinos", "Liberation Serif", "Times New Roman", "Times"] {
            let sys = system_with(|db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[1]);
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
                has(db, times, SHIPPED_MONO[0]);
            });
            for (i, drawn) in texts(&sys).iter().enumerate() {
                assert!(drawn == &said(&sys, "serif"), "{times}, row {i}: the last resort is not the serif generic");
            }
            assert!(said(&sys, "serif") != said(&sys, "sans-serif"), "{times}: serif looks like sans here");
        }
        // a machine with no aliases: the last resort stays serif, with or without the face
        for with in [false, true] {
            let sys = system_on(
                |db| {
                    has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                    has(db, "DejaVu Sans Mono", SHIPPED_SANS[1]);
                    has(db, "DejaVu Serif", SHIPPED_MONO[0]);
                    if with {
                        has(db, "Times New Roman", SHIPPED_SANS[2]);
                    }
                },
                false,
            );
            for (i, drawn) in texts(&sys).iter().enumerate() {
                assert!(drawn == &said(&sys, "serif"), "no aliases, Times {with}, row {i}: the last resort is not the serif generic");
            }
        }
    }

    #[test]
    fn a_machine_without_aliases_skips_a_metric_family_it_lacks() {
        let faces = |db: &mut Database| {
            has(db, "Helvetica", SHIPPED_SANS[0]);
            has(db, "Times", SHIPPED_SANS[1]);
            has(db, "Menlo", SHIPPED_MONO[0]);
            has(db, "Georgia", SHIPPED_SANS[2]);
            has(db, "DejaVu Sans", SHIPPED_SANS[1]);
        };
        let sys = system_on(faces, false);
        for (family, face) in [
            ("Liberation Sans", "serif"),
            ("Liberation Sans, monospace", "monospace"),
            ("Arimo, Georgia", "Georgia"),
            ("Tinos, sans-serif", "sans-serif"),
            ("Cousine, sans-serif", "sans-serif"),
            ("Helvetica", "sans-serif"),
        ] {
            assert!(said(&sys, family) == said(&sys, face), "{family:?} is not drawn as {face:?}");
        }
        // no fontconfig to answer for it, though the machine has the face it would answer with
        assert!(said(&sys, "system-ui") == said(&sys, "sans-serif"), "system-ui is not the sans generic");
        // the same machine with the aliases, so the rule of Linux is held here too
        let sys = system_on(faces, true);
        assert!(said(&sys, "Liberation Sans") == said(&sys, "sans-serif"), "the aliases of a machine that has them are gone");
    }

    #[test]
    fn a_metric_family_the_machine_lacks_is_a_clone_it_has() {
        // Chromium draws Courier New in the clone and monospace in fontconfig's first, on one machine
        let sys = system_with(|db| {
            has(db, "Liberation Mono", SHIPPED_SANS[1]);
            has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
        });
        assert!(said(&sys, "monospace") == said(&sys, "DejaVu Sans Mono"), "monospace is not DejaVu Sans Mono");
        for family in ["Courier New", "courier new", "Courier", "Cousine", "Courier New,sans-serif"] {
            assert!(said(&sys, family) == said(&sys, "Liberation Mono"), "{family:?} is not drawn as its clone");
            assert!(said(&sys, family) != said(&sys, "monospace"), "{family:?} is drawn as the generic");
        }
        // of two clones, the one fontconfig names first; a clone that is there stays itself
        let sys = system_with(|db| {
            has(db, "Cousine", SHIPPED_SANS[0]);
            has(db, "Liberation Mono", SHIPPED_SANS[1]);
            has(db, "Arimo", SHIPPED_SANS[2]);
            has(db, "Liberation Sans", SHIPPED_MONO[0]);
            has(db, "Tinos", SHIPPED_MONO[0]);
        });
        for (family, clone) in [("Courier New", "Cousine"), ("Courier", "Cousine"), ("Arial", "Arimo"), ("Helvetica", "Arimo"), ("Times New Roman", "Tinos"), ("Times", "Tinos"), ("Liberation Serif", "Tinos")] {
            assert!(said(&sys, family) == said(&sys, clone), "{family:?} is not drawn as {clone:?}");
        }
        assert!(said(&sys, "Liberation Mono") != said(&sys, "Cousine"), "a face the machine has is itself");
        // the other two kinds, on a machine whose generic is another face
        let sys = system_with(|db| {
            has(db, "Arial", SHIPPED_SANS[0]);
            has(db, "Times New Roman", SHIPPED_SANS[1]);
            has(db, "Liberation Serif", SHIPPED_MONO[0]);
        });
        assert!(said(&sys, "Times") != said(&sys, "Arial"), "Times is not of its kind");
        assert!(said(&sys, "Tinos") == said(&sys, "Times New Roman"), "the family itself comes first of its kind");
    }

    #[test]
    fn any_other_family_the_machine_lacks_is_skipped() {
        // Verdana is nobody's metric family here: it is skipped and the next in the list decides
        let sys = serif_is_mono();
        assert!(said(&sys, "Verdana,monospace") == said(&sys, "monospace"), "Verdana,monospace is not drawn as mono");
        assert!(said(&sys, "Verdana,sans-serif") == said(&sys, "sans-serif"));
        assert!(said(&sys, "Verdana,Geneva,'DejaVu Sans',monospace") == said(&sys, "monospace"));
        // nothing is left to decide: the last resort, which is serif on this machine (it has a Times New Roman)
        assert!(said(&sys, "Verdana") == said(&sys, "serif"));
        assert!(said(&sys, "Verdana") != said(&sys, "sans-serif"));
        // a face that is there wins over what comes after it
        assert!(said(&sys, "NOTO sans,monospace") == said(&sys, "Noto Sans"));
        // a text that names no family at all is drawn in serif too
        let none = draw(&sys, &text("", "Hello World"));
        assert!(none.data() == &said(&sys, "serif")[..]);
    }

    #[test]
    fn a_face_the_machine_has_comes_before_the_generic_of_its_metric_family() {
        // none of these is a generic here, so what stands in for a missing one is not what they draw
        let sys = system_with(|db| {
            has(db, "Arial", SHIPPED_SANS[0]);
            has(db, "Times New Roman", SHIPPED_SANS[0]);
            has(db, "Courier New", SHIPPED_SANS[0]);
            has(db, "Noto Sans Mono", SHIPPED_MONO[0]);
            has(db, "Arimo", SHIPPED_MONO[0]);
            has(db, "Tinos", SHIPPED_SANS[1]);
            has(db, "Cousine", SHIPPED_SANS[2]);
        });
        for (family, generic, look) in [("Arimo", "sans-serif", "Noto Sans Mono"), ("arimo", "sans-serif", "Noto Sans Mono"), ("TINOS", "serif", "Tinos"), ("Cousine", "monospace", "Cousine")] {
            assert!(said(&sys, family) != said(&sys, generic), "{family:?} is drawn as {generic:?}, though the machine has it");
            assert!(said(&sys, family) == said(&sys, look), "{family:?} is not drawn as {look:?}");
        }
    }

    #[test]
    fn a_character_the_face_lacks_comes_from_a_face_that_has_it() {
        // Noto Sans has no arrow and Noto Sans Mono does, so a label with an arrow on a machine with no
        // fonts is drawn from the second, where the first would draw its box for a missing glyph
        let sys = bare();
        let sans = draw(&sys, &text("font-family=\"sans-serif\"", "\u{2192}"));
        let mono = draw(&sys, &text("font-family=\"monospace\"", "\u{2192}"));
        assert!(ink(&mono) > 20, "the mono face has no arrow");
        assert!(sans.data() == mono.data(), "the arrow is not drawn from the face that has it");
    }

    /// The pixels of "Hello World" in the family `Forms`, with these extra attributes: a family of
    /// faces that differ in `style` or `stretch`, of which only the one asked for looks mono.
    fn in_forms(sys: &System, attrs: &str) -> Vec<u8> {
        draw(sys, &text(&format!("font-family=\"Forms\" {attrs}"), "Hello World")).data().to_vec()
    }

    #[test]
    fn the_style_a_text_asks_for_is_the_face_it_gets() {
        for (css, style) in [("normal", Style::Normal), ("italic", Style::Italic), ("oblique", Style::Oblique)] {
            let sys = system_with(|db| {
                for each in [Style::Normal, Style::Italic, Style::Oblique] {
                    has_as(db, "Forms", if each == style { SHIPPED_MONO[0] } else { SHIPPED_SANS[0] }, each, Stretch::Normal);
                }
            });
            assert!(in_forms(&sys, &format!("font-style=\"{css}\"")) == said(&sys, "Noto Sans Mono"), "font-style {css} did not get its face");
        }
    }

    #[test]
    fn the_stretch_a_text_asks_for_is_the_face_it_gets() {
        let all = [
            ("ultra-condensed", Stretch::UltraCondensed),
            ("extra-condensed", Stretch::ExtraCondensed),
            ("condensed", Stretch::Condensed),
            ("semi-condensed", Stretch::SemiCondensed),
            ("normal", Stretch::Normal),
            ("semi-expanded", Stretch::SemiExpanded),
            ("expanded", Stretch::Expanded),
            ("extra-expanded", Stretch::ExtraExpanded),
            ("ultra-expanded", Stretch::UltraExpanded),
        ];
        for (css, stretch) in all {
            let sys = system_with(|db| {
                for (_, each) in all {
                    has_as(db, "Forms", if each == stretch { SHIPPED_MONO[0] } else { SHIPPED_SANS[0] }, Style::Normal, each);
                }
            });
            assert!(in_forms(&sys, &format!("font-stretch=\"{css}\"")) == said(&sys, "Noto Sans Mono"), "font-stretch {css} did not get its face");
        }
    }

    // ------------------------------------------------------------ the answers of fontconfig

    // What `fc-match` answered, in containers of Debian and Ubuntu (the rows of `logs/plan6`), for
    // the seven questions: no family, sans-serif, serif, monospace, Arial, Times New Roman, Courier New.
    const DEBIAN_12_NOTO: [&str; 7] = ["Noto Sans", "Noto Sans", "DejaVu Serif", "Noto Sans Mono", "Noto Sans", "DejaVu Serif", "Noto Sans Mono"];
    const UBUNTU_22: [&str; 7] = ["DejaVu Sans", "DejaVu Sans", "DejaVu Serif", "DejaVu Sans Mono", "DejaVu Sans", "DejaVu Serif", "DejaVu Sans Mono"];
    const DEBIAN_13_LIBERATION: [&str; 7] = ["DejaVu Sans", "DejaVu Sans", "DejaVu Serif", "DejaVu Sans Mono", "Liberation Sans", "Liberation Serif", "Liberation Mono"];
    const DEBIAN_13_CROSCORE: [&str; 7] = ["DejaVu Sans", "DejaVu Sans", "DejaVu Serif", "DejaVu Sans Mono", "Arimo", "Tinos", "Cousine"];
    const DEBIAN_13_LIBERATION_ONLY: [&str; 7] = ["Liberation Sans", "Liberation Sans", "Liberation Sans", "Liberation Sans", "Liberation Sans", "Liberation Serif", "Liberation Mono"];

    /// A machine that has the faces `load` gives, and whose fontconfig answered `rows`.
    fn asked(load: impl FnOnce(&mut Database), rows: [&str; 7]) -> System {
        system_asked(load, true, Answers::given(rows))
    }

    /// Whether `said(&sys, written)` is the drawing of `face` and is not the drawing of `other`.
    fn drawn_as(sys: &System, written: &str, face: &str, other: &str) -> bool {
        said(sys, written) == said(sys, face) && said(sys, written) != said(sys, other)
    }

    #[test]
    fn the_answers_of_fontconfig_decide_the_generics() {
        // Debian 12 with DejaVu and Noto: fontconfig's monospace is Noto Sans Mono, which the fixed list
        // puts after DejaVu Sans Mono
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[1]);
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
                has(db, "Noto Sans", SHIPPED_SANS[0]);
                has(db, "Noto Sans Mono", SHIPPED_MONO[0]);
            },
            DEBIAN_12_NOTO,
        );
        assert!(drawn_as(&sys, "monospace", "Noto Sans Mono", "DejaVu Sans Mono"), "monospace is not Noto Sans Mono");
        assert!(drawn_as(&sys, "serif", "DejaVu Serif", "Noto Sans"), "serif is not DejaVu Serif");
        // Ubuntu 22.04, the same faces and a Noto Serif: sans-serif and serif are DejaVu's, though the
        // fixed lists put Noto's first
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[1]);
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
                has(db, "Noto Sans", SHIPPED_MONO[0]);
                has(db, "Noto Serif", SHIPPED_SANS[2]);
                has(db, "Noto Sans Mono", SHIPPED_SANS[1]);
            },
            UBUNTU_22,
        );
        assert!(drawn_as(&sys, "sans-serif", "DejaVu Sans", "Noto Sans"), "sans-serif is not DejaVu Sans");
        assert!(drawn_as(&sys, "serif", "DejaVu Serif", "Noto Serif"), "serif is not DejaVu Serif");
        assert!(drawn_as(&sys, "monospace", "DejaVu Sans Mono", "Noto Sans Mono"), "monospace is not DejaVu Sans Mono");
        // Debian 13 with DejaVu and Liberation: the answers for Arial and Times New Roman are the clones, and
        // they are what sans-serif and serif are; monospace is its own answer, not the one for Courier New
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "Liberation Sans", SHIPPED_SANS[1]);
                has(db, "DejaVu Serif", SHIPPED_SANS[2]);
                has(db, "Liberation Serif", SHIPPED_SANS[1]);
                has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
                has(db, "Liberation Mono", SHIPPED_SANS[2]);
            },
            DEBIAN_13_LIBERATION,
        );
        assert!(drawn_as(&sys, "sans-serif", "Liberation Sans", "DejaVu Sans"), "sans-serif is not Liberation Sans");
        assert!(drawn_as(&sys, "serif", "Liberation Serif", "DejaVu Serif"), "serif is not Liberation Serif");
        assert!(drawn_as(&sys, "monospace", "DejaVu Sans Mono", "Liberation Mono"), "monospace is not DejaVu Sans Mono");
        // no answers at all: the fixed lists, as before
        let none = system_asked(
            |db| {
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
                has(db, "Noto Sans Mono", SHIPPED_MONO[0]);
            },
            true,
            Answers::none(),
        );
        assert!(drawn_as(&none, "monospace", "DejaVu Sans Mono", "Noto Sans Mono"), "the fixed list is not what a machine with no answers gets");
    }

    #[test]
    fn answers_count_only_on_a_machine_that_has_fontconfig() {
        // a Mac never asks; were it given answers they would not decide there either
        let load = |db: &mut Database| {
            has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
            has(db, "Noto Sans Mono", SHIPPED_MONO[0]);
        };
        let sys = system_asked(load, false, Answers::given(DEBIAN_12_NOTO));
        assert!(drawn_as(&sys, "monospace", "DejaVu Sans Mono", "Noto Sans Mono"), "answers decided on a machine with no fontconfig");
        let sys = system_asked(load, true, Answers::given(DEBIAN_12_NOTO));
        assert!(drawn_as(&sys, "monospace", "Noto Sans Mono", "DejaVu Sans Mono"), "answers did not decide on a machine with fontconfig");
    }

    #[test]
    fn a_metric_answer_of_another_kind_does_not_count() {
        // fontconfig answers Arial with DejaVu Sans where it has no Arial or clone: that is not Arial's
        // clone, so the name is skipped and the next in the list decides
        let faces = |db: &mut Database| {
            has(db, "DejaVu Sans", SHIPPED_SANS[0]);
            has(db, "DejaVu Serif", SHIPPED_SANS[1]);
            has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
        };
        let sys = asked(faces, UBUNTU_22);
        assert!(drawn_as(&sys, "Arial, monospace", "monospace", "DejaVu Sans"), "Arial, monospace is not drawn as monospace");
        assert!(drawn_as(&sys, "Times New Roman, monospace", "monospace", "DejaVu Serif"), "Times New Roman, monospace is not drawn as monospace");
        assert!(drawn_as(&sys, "Courier New, sans-serif", "sans-serif", "DejaVu Sans Mono"), "Courier New, sans-serif is not drawn as sans-serif");
        assert!(drawn_as(&sys, "Helvetica, Liberation Serif, monospace", "monospace", "DejaVu Sans"), "the other names of a kind are not skipped");
        // the same where the answer is a face the machine has, of the family of another kind
        let mut rows = UBUNTU_22;
        rows[4] = "Nimbus Sans";
        let sys = asked(
            |db| {
                faces(db);
                has(db, "Nimbus Sans", SHIPPED_SANS[2]);
            },
            rows,
        );
        assert!(drawn_as(&sys, "Arial, monospace", "monospace", "Nimbus Sans"), "Nimbus Sans counts as the clone of Arial");
        // a face of the machine that answers for another kind
        let mut rows = UBUNTU_22;
        rows[5] = "DejaVu Sans Mono";
        let sys = asked(faces, rows);
        assert!(drawn_as(&sys, "Times New Roman, sans-serif", "sans-serif", "DejaVu Sans Mono"), "a mono face counts as the clone of Times New Roman");
        // an answer that names a face decides, on a machine that has a name of the kind too
        let sys = asked(
            |db| {
                faces(db);
                has(db, "Helvetica", SHIPPED_SANS[2]);
            },
            UBUNTU_22,
        );
        assert!(drawn_as(&sys, "Arial, monospace", "monospace", "Helvetica"), "Arial is drawn in Helvetica, which fontconfig did not answer");
    }

    #[test]
    fn a_counted_metric_answer_draws_every_family_of_its_kind() {
        // Debian 13 with the croscore fonts: Arial, Helvetica and Liberation Sans are Arimo, and so on
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[0]);
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[0]);
                has(db, "Arimo", SHIPPED_MONO[0]);
                has(db, "Tinos", SHIPPED_SANS[1]);
                has(db, "Cousine", SHIPPED_SANS[2]);
            },
            DEBIAN_13_CROSCORE,
        );
        for (names, clone, other) in [
            (["Arial", "Helvetica", "Liberation Sans", "arial"], "Arimo", "DejaVu Sans"),
            (["Times New Roman", "Times", "Liberation Serif", "TIMES NEW ROMAN"], "Tinos", "DejaVu Serif"),
            (["Courier New", "Courier", "Liberation Mono", "courier new"], "Cousine", "DejaVu Sans Mono"),
        ] {
            for name in names {
                assert!(drawn_as(&sys, &format!("{name}, monospace"), clone, other), "{name} is not drawn as {clone}");
            }
        }
        // fontconfig's answer decides between two clones the machine has, not the order of the lists here
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                for (family, look) in [("Arimo", 0), ("Liberation Sans", 1), ("Tinos", 0), ("Liberation Serif", 1), ("Cousine", 0), ("Liberation Mono", 1)] {
                    has(db, family, SHIPPED_SANS[look]);
                }
            },
            ["DejaVu Sans", "Liberation Sans", "Liberation Serif", "DejaVu Sans", "Liberation Sans", "Liberation Serif", "Liberation Mono"],
        );
        for (name, clone, other) in [("Arial", "Liberation Sans", "Arimo"), ("Helvetica", "Liberation Sans", "Arimo"), ("Times New Roman", "Liberation Serif", "Tinos"), ("Courier", "Liberation Mono", "Cousine")] {
            assert!(drawn_as(&sys, &format!("{name}, monospace"), clone, other), "{name} is not drawn as {clone}");
        }
        assert!(drawn_as(&sys, "sans-serif", "Liberation Sans", "Arimo"), "sans-serif is not the answer for Arial");
        assert!(drawn_as(&sys, "serif", "Liberation Serif", "Tinos"), "serif is not the answer for Times New Roman");
    }

    #[test]
    fn the_last_resort_is_what_fontconfig_gives_text_with_no_family() {
        let none = |sys: &System| draw(sys, &text("", "Hello World")).data().to_vec();
        // Ubuntu 22.04 with DejaVu and Noto: fontconfig's default is DejaVu Sans, though Noto Sans is first
        // in the fixed list
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[1]);
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
                has(db, "Noto Sans", SHIPPED_MONO[0]);
            },
            UBUNTU_22,
        );
        let dejavu = said(&sys, "DejaVu Sans");
        assert!(dejavu != said(&sys, "Noto Sans") && dejavu != said(&sys, "DejaVu Serif"), "the faces look alike");
        for (what, drawn) in [("no family", none(&sys)), ("Verdana", said(&sys, "Verdana")), ("cursive", said(&sys, "cursive")), ("fantasy", said(&sys, "fantasy"))] {
            assert!(drawn == dejavu, "{what} is not drawn in DejaVu Sans");
        }
        // a fontconfig whose default and whose sans-serif differ (a user's own file): the last resort is
        // the default, and sans-serif stays what it answers for it
        let mut rows = UBUNTU_22;
        rows[0] = "Noto Sans";
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[1]);
                has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
                has(db, "Noto Sans", SHIPPED_MONO[0]);
            },
            rows,
        );
        assert!(drawn_as(&sys, "sans-serif", "DejaVu Sans", "Noto Sans"), "sans-serif is not what fontconfig answers for it");
        for (what, drawn) in [("no family", none(&sys)), ("Verdana", said(&sys, "Verdana")), ("fantasy", said(&sys, "fantasy"))] {
            assert!(drawn == said(&sys, "Noto Sans") && drawn != said(&sys, "DejaVu Sans"), "{what} is not drawn in Noto Sans, the default of fontconfig");
        }
        // Debian 13 with Liberation: Times New Roman is answered by its clone, which is the default
        let sys = asked(
            |db| {
                has(db, "DejaVu Sans", SHIPPED_SANS[0]);
                has(db, "DejaVu Serif", SHIPPED_SANS[2]);
                has(db, "Liberation Serif", SHIPPED_SANS[1]);
                has(db, "Noto Sans", SHIPPED_MONO[0]);
            },
            DEBIAN_13_LIBERATION,
        );
        let serif = said(&sys, "Liberation Serif");
        assert!(serif != said(&sys, "DejaVu Serif") && serif != said(&sys, "DejaVu Sans"));
        for (what, drawn) in [("no family", none(&sys)), ("Verdana", said(&sys, "Verdana")), ("cursive", said(&sys, "cursive")), ("fantasy", said(&sys, "fantasy"))] {
            assert!(drawn == serif, "{what} is not drawn in Liberation Serif");
        }
        // and system-ui is fontconfig's answer for no family, where the fixed rule would take Noto Sans
        assert!(said(&sys, "system-ui") == said(&sys, "DejaVu Sans"), "system-ui is not DejaVu Sans");
        assert!(said(&sys, "system-ui") != said(&sys, "Noto Sans"), "system-ui is Noto Sans");
        // Debian 13 with Liberation and nothing else: sans-serif, serif and monospace all answer Liberation Sans
        // on this machine (no serif or mono face of its own), so serif is Times New Roman's clone
        let sys = asked(
            |db| {
                has(db, "Liberation Sans", SHIPPED_SANS[0]);
                has(db, "Liberation Serif", SHIPPED_SANS[1]);
                has(db, "Liberation Mono", SHIPPED_MONO[0]);
            },
            DEBIAN_13_LIBERATION_ONLY,
        );
        assert!(none(&sys) == said(&sys, "Liberation Serif"), "no family is not drawn in Liberation Serif");
        assert!(said(&sys, "serif") == said(&sys, "Liberation Serif"), "serif is not the clone of Times New Roman");
        assert!(said(&sys, "monospace") == said(&sys, "Liberation Sans"), "monospace is not what fontconfig answers for it");
    }

    #[test]
    fn an_answer_no_face_goes_by_falls_to_the_fixed_lists() {
        let faces = |db: &mut Database| {
            has(db, "DejaVu Sans", SHIPPED_SANS[0]);
            has(db, "DejaVu Serif", SHIPPED_SANS[1]);
            has(db, "DejaVu Sans Mono", SHIPPED_SANS[2]);
            has(db, "Roboto", SHIPPED_MONO[0]);
        };
        // the first family of the answer that the machine has decides
        let sys = asked(faces, ["Inter, Roboto", "Inter, Roboto", "Inter", "Inter", "Inter", "Inter", "Inter"]);
        assert!(drawn_as(&sys, "sans-serif", "Roboto", "DejaVu Sans"), "sans-serif is not Roboto");
        assert!(drawn_as(&sys, "system-ui", "Roboto", "DejaVu Sans"), "system-ui is not Roboto");
        assert!(drawn_as(&sys, "ROBOTO", "roboto", "DejaVu Sans"));
        // none of the family names: every row goes by the fixed lists, as with no answers at all
        let sys = asked(faces, ["Inter", "Inter", "Inter", "Inter", "Inter", "Inter", "Inter"]);
        let fixed = system_asked(faces, true, Answers::none());
        for what in ["sans-serif", "serif", "monospace", "system-ui", "Arial, monospace", "Times, sans-serif", "Verdana"] {
            assert!(said(&sys, what) == said(&fixed, what), "{what:?} is not drawn as the fixed lists draw it");
        }
        assert!(draw(&sys, &text("", "Hello World")).data() == draw(&fixed, &text("", "Hello World")).data(), "no family is not drawn as the fixed lists draw it");
        assert!(drawn_as(&sys, "sans-serif", "DejaVu Sans", "Roboto"), "the fixed list's sans is not DejaVu Sans here");
        // the names of an answer are compared without regard to case
        let sys = asked(faces, ["dejavu sans", "ROBOTO", "dejavu serif", "DEJAVU SANS MONO", "Inter", "Inter", "Inter"]);
        assert!(drawn_as(&sys, "sans-serif", "Roboto", "DejaVu Sans"), "ROBOTO does not name Roboto");
        assert!(drawn_as(&sys, "monospace", "DejaVu Sans Mono", "Roboto"), "DEJAVU SANS MONO does not name DejaVu Sans Mono");
        // the row of a metric family too: an answer no face goes by says nothing of the clones of the
        // machine, so each kind is its first clone here, as with no answers at all
        let clones = |db: &mut Database| {
            has(db, "Liberation Sans", SHIPPED_SANS[0]);
            has(db, "Liberation Serif", SHIPPED_SANS[1]);
            has(db, "Liberation Mono", SHIPPED_SANS[2]);
            has(db, "DejaVu Sans Mono", SHIPPED_MONO[0]);
        };
        let sys = asked(clones, ["Inter", "Inter", "Inter", "Inter", "Inter", "Inter", "Inter"]);
        let fixed = system_asked(clones, true, Answers::none());
        assert!(drawn_as(&sys, "Arial, monospace", "Liberation Sans", "monospace"), "Arial is skipped on a machine with its clone");
        assert!(drawn_as(&sys, "Times New Roman, monospace", "Liberation Serif", "monospace"), "Times New Roman is skipped on a machine with its clone");
        assert!(drawn_as(&sys, "Courier New, sans-serif", "Liberation Mono", "sans-serif"), "Courier New is skipped on a machine with its clone");
        for what in ["Arial, monospace", "Helvetica, monospace", "Times New Roman, monospace", "Courier New, sans-serif"] {
            assert!(said(&sys, what) == said(&fixed, what), "{what:?} is not drawn as the fixed lists draw it");
        }
        // that clone stands in for the family and says nothing of the last resort, which goes by the answer
        // for a text with no family where that one names a face
        let sys = asked(clones, ["DejaVu Sans Mono", "Inter", "Inter", "Inter", "Inter", "Inter", "Inter"]);
        assert!(drawn_as(&sys, "Times New Roman, monospace", "Liberation Serif", "monospace"), "Times New Roman is skipped on a machine with its clone");
        assert!(draw(&sys, &text("", "Hello World")).data() == said(&sys, "DejaVu Sans Mono"), "no family is not drawn in what fontconfig answers for it");
    }

    // ---------------------------------------------------------------- asking fontconfig

    /// A folder of its own for a test, with scripts in it that stand for `fc-match`; gone after it.
    struct Dir(PathBuf);

    impl Dir {
        fn new(label: &str) -> Dir {
            static N: AtomicUsize = AtomicUsize::new(0);
            let dir = std::env::temp_dir().join(format!("jnv-fonts-{label}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
            std::fs::create_dir_all(&dir).expect("a folder for the test");
            Dir(dir)
        }

        /// An executable script with this body. It answers `--settle` at once: a program that was just
        /// written can be busy for an exec while another thread's fork still holds the file open, and
        /// the first exec waits that out, so that the test does not.
        fn script(&self, name: &str, body: &str) -> PathBuf {
            use std::os::unix::fs::PermissionsExt;
            let path = self.0.join(name);
            std::fs::write(&path, format!("#!/bin/sh\n[ \"$1\" = --settle ] && exit 0\n{body}\n")).expect("the script");
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("its mode");
            for _ in 0..400 {
                match Command::new(&path).arg("--settle").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status() {
                    Err(e) if e.kind() == std::io::ErrorKind::ExecutableFileBusy => std::thread::sleep(Duration::from_millis(5)),
                    other => {
                        other.expect("the script runs");
                        break;
                    }
                }
            }
            path
        }

        fn read(&self, name: &str) -> String {
            std::fs::read_to_string(self.0.join(name)).unwrap_or_default()
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn lists(answers: &Answers) -> Vec<Vec<String>> {
        answers.0.clone().expect("answers").to_vec()
    }

    fn strs(rows: &[&[&str]]) -> Vec<Vec<String>> {
        rows.iter().map(|row| row.iter().map(|s| s.to_string()).collect()).collect()
    }

    /// The seven answers, each the one list `row`.
    fn same(row: &[&str]) -> Vec<Vec<String>> {
        vec![row.iter().map(|s| s.to_string()).collect(); 7]
    }

    #[test]
    fn the_program_of_the_machine_comes_before_the_path() {
        let asked = RefCell::new(Vec::new());
        let on = |there: bool| {
            fc_match_where(|path| {
                asked.borrow_mut().push(path.to_path_buf());
                there
            })
        };
        assert_eq!(on(true), OsStr::new("/usr/bin/fc-match"), "a machine with its own program");
        assert_eq!(on(false), OsStr::new("fc-match"), "a machine with none goes by PATH");
        assert_eq!(*asked.borrow(), [Path::new("/usr/bin/fc-match"), Path::new("/usr/bin/fc-match")], "the one file looked at");
    }

    #[test]
    fn the_program_of_the_machine_runs_with_the_libraries_of_the_machine() {
        // an environment with the library folder of a conda or Pixi environment, and a PATH
        let env = FontEnv::from_pairs([("LD_LIBRARY_PATH", "/opt/env/lib"), ("PATH", "/opt/env/bin:/usr/bin")]);
        let given = |program: &str| question(OsStr::new(program), "serif", &env).get_envs().any(|(name, value)| name == "LD_LIBRARY_PATH" && value.is_some());
        assert!(!given("/usr/bin/fc-match"), "the program of the machine is not given the library folder of an environment");
        assert!(given("fc-match"), "a program found on PATH keeps a variable it can need");
    }

    /// The tests that set a variable of the process hold this, so that two of them never set one at once.
    static ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    /// A variable of the process, set for `f` and put back after it.
    fn with_process_var<T>(name: &str, value: &str, f: impl FnOnce() -> T) -> T {
        let _lock = ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let saved = std::env::var_os(name);
        std::env::set_var(name, value);
        let out = f();
        match saved {
            Some(v) => std::env::set_var(name, v),
            None => std::env::remove_var(name),
        }
        out
    }

    #[test]
    fn the_environment_of_a_search_is_what_the_submitter_read() {
        let env = FontEnv::from_pairs([("HOME", "/home/a"), ("XDG_DATA_HOME", "/data"), ("HOME", "/home/b")]);
        assert_eq!(env.get("HOME"), Some("/home/a".to_string()), "the first of two of a name, as getenv finds it");
        assert_eq!(env.get("XDG_DATA_HOME"), Some("/data".to_string()));
        assert_eq!(env.get("XDG_CACHE_HOME"), None, "a variable that is not there");
        assert_eq!(env.get("HOM"), None, "a name is not a prefix");
        assert_eq!(env.get(""), None);
        let order: Vec<_> = env.vars().map(|(k, v)| (k.to_string_lossy().into_owned(), v.to_string_lossy().into_owned())).collect();
        assert_eq!(order, [("HOME".into(), "/home/a".into()), ("XDG_DATA_HOME".into(), "/data".into()), ("HOME".into(), "/home/b".into())], "in order");
        // a value that is not text is no value for a search, as `std::env::var` has it, but it is still passed on
        use std::os::unix::ffi::OsStrExt;
        let odd = FontEnv::from_pairs([(OsStr::new("HOME"), OsStr::from_bytes(b"/h\xff"))]);
        assert_eq!(odd.get("HOME"), None);
        assert_eq!(odd.vars().count(), 1);
        assert_eq!(FontEnv::empty().vars().count(), 0);
        // what the process has, read on the thread that asks
        let read = with_process_var("JNV_ENV_PROBE", "read", FontEnv::read);
        assert_eq!(read.get("JNV_ENV_PROBE"), Some("read".to_string()));
    }

    #[test]
    fn a_search_takes_what_was_noted_else_nothing_on_a_worker_else_the_process() {
        let noted = FontEnv::from_pairs([("HOME", "/noted")]);
        assert_eq!(env_from(Some(&noted), true).get("HOME"), Some("/noted".to_string()), "a worker takes what the submitter read");
        assert_eq!(env_from(Some(&noted), false).get("HOME"), Some("/noted".to_string()), "so does the caller's own thread");
        assert_eq!(env_from(None, true).vars().count(), 0, "a worker that was handed nothing reads nothing");
        let process = with_process_var("JNV_ENV_PROBE", "process", || env_from(None, false));
        assert_eq!(process.get("JNV_ENV_PROBE"), Some("process".to_string()), "off a worker the environment is read");
        // a job on this thread, as a worker has one
        let guard = shm::enter_job(shm::JobTemp::Unread);
        assert!(shm::on_worker());
        assert_eq!(env_for_search().vars().count(), FONT_ENV.get().map_or(0, |e| e.vars().count()), "on a job: what was noted, or nothing");
        drop(guard);
        assert!(!shm::on_worker());
    }

    /// The program a question runs prints this variable of the child's environment, or `unset`.
    const PROBE: &str = r#"printf '%s' "${JNV_ENV_PROBE:-unset}""#;

    #[test]
    fn the_questions_run_with_the_environment_given_not_the_process_one() {
        let dir = Dir::new("env");
        let program = dir.script("fc-match", PROBE);
        let path = std::env::var("PATH").unwrap_or_default();
        let given = FontEnv::from_pairs([("JNV_ENV_PROBE", "given"), ("PATH", path.as_str())]);
        let without = FontEnv::from_pairs([("PATH", path.as_str())]);
        let (with, lacking) = with_process_var("JNV_ENV_PROBE", "process", || {
            (ask(program.as_os_str(), Duration::from_secs(20), &given), ask(program.as_os_str(), Duration::from_secs(20), &without))
        });
        assert_eq!(lists(&with), same(&["given"]), "all seven questions run with the environment given");
        assert_eq!(lists(&lacking), same(&["unset"]), "a variable of the process that the environment given lacks is not passed on");
        // an environment with nothing in it (a worker that was handed nothing)
        let nothing = with_process_var("JNV_ENV_PROBE", "process", || ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::empty()));
        assert_eq!(lists(&nothing), same(&["unset"]), "an empty environment is an empty environment");
    }

    #[test]
    fn a_program_that_goes_by_path_is_looked_for_in_the_path_given() {
        let dir = Dir::new("bypath");
        dir.script("jnv-fake-fc-match", r#"printf '%s' "${LD_LIBRARY_PATH:-none}""#);
        let folder = dir.0.to_str().unwrap().to_string();
        let with_path = FontEnv::from_pairs([("PATH".to_string(), format!("{folder}:/usr/bin:/bin")), ("LD_LIBRARY_PATH".to_string(), "/opt/env/lib".to_string())]);
        let name = OsStr::new("jnv-fake-fc-match");
        assert_eq!(lists(&ask(name, Duration::from_secs(20), &with_path)), same(&["/opt/env/lib"]), "found in the PATH given, which keeps the library folder it can need");
        // the PATH of the process does not hold the folder: with none given the name is looked for in the default one
        let no_path = FontEnv::from_pairs([("LD_LIBRARY_PATH", "/opt/env/lib")]);
        assert!(ask(name, Duration::from_secs(20), &no_path).0.is_none(), "a name that is on no path of the environment given");
        assert_eq!(question(name, "serif", &no_path).get_envs().find(|(k, _)| *k == "PATH").and_then(|(_, v)| v), Some(OsStr::new(DEFAULT_PATH)), "the C library is not left to read the PATH of the process");
        // the program of the machine is given no library folder, and nothing else is changed
        let program = dir.script("fc-match", r#"printf '%s' "${LD_LIBRARY_PATH:-none}""#);
        assert_eq!(lists(&ask(program.as_os_str(), Duration::from_secs(20), &with_path)), same(&["none"]), "a program named by its path is run with the libraries of the machine");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_fontconfig_folders_come_from_the_environment_given() {
        // fontconfig's `prefix="xdg"` is the folder XDG_DATA_HOME names, which the environment given says and
        // the process's own variable of the name does not
        let dir = Dir::new("xdg");
        let make = |name: &str, face: &str| {
            let folder = dir.0.join(name);
            std::fs::create_dir_all(folder.join("fonts")).unwrap();
            std::fs::write(folder.join("fonts").join(face), std::fs::read(format!("{}/vendor/fonts/{face}", env!("CARGO_MANIFEST_DIR"))).unwrap()).unwrap();
            folder
        };
        let a = make("a", "NotoSans-Regular.ttf");
        let b = make("b", "NotoSansMono-Regular.ttf");
        let conf = dir.0.join("fonts.conf");
        std::fs::write(&conf, r#"<?xml version="1.0"?><!DOCTYPE fontconfig SYSTEM "fonts.dtd"><fontconfig><dir prefix="xdg">fonts</dir></fontconfig>"#).unwrap();
        let env = FontEnv::from_pairs([("FONTCONFIG_FILE", conf.to_str().unwrap()), ("XDG_DATA_HOME", a.to_str().unwrap())]);
        let mut db = Database::new();
        with_process_var("XDG_DATA_HOME", b.to_str().unwrap(), || db.load_system_fonts_with(&|name| env.get(name)));
        let families: Vec<String> = db.faces().flat_map(|f| f.families.iter().map(|(n, _)| n.clone())).collect();
        assert!(families.iter().any(|n| n == "Noto Sans"), "the folder of the environment given has its face: {families:?}");
        assert!(!families.iter().any(|n| n == "Noto Sans Mono"), "the folder the process names is not read: {families:?}");
    }

    #[test]
    fn ask_puts_each_question_as_a_browser_does() {
        let dir = Dir::new("ask");
        let program = dir.script(
            "fc-match",
            r#"printf '%s|%s|%s\n' "$1" "$2" "$3" >> "${0%/*}/calls"
case "$3" in
  :scalable=true) printf 'Alpha, Beta' ;;
  sans-serif:scalable=true) printf 'Sans One' ;;
  serif:scalable=true) printf 'Serif One,Serif Two ,Serif Three\n' ;;
  monospace:scalable=true) printf 'Mono' ;;
  Arial:scalable=true) printf 'Arimo' ;;
  "Times New Roman:scalable=true") printf 'Tinos' ;;
  "Courier New:scalable=true") printf 'Cousine' ;;
esac"#,
        );
        let answers = ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read());
        assert_eq!(
            lists(&answers),
            strs(&[&["Alpha", "Beta"], &["Sans One"], &["Serif One", "Serif Two", "Serif Three"], &["Mono"], &["Arimo"], &["Tinos"], &["Cousine"]]),
            "the answers, in the order of the questions and of each answer"
        );
        let mut calls: Vec<String> = dir.read("calls").lines().map(String::from).collect();
        calls.sort();
        let mut want: Vec<String> = ["", "sans-serif", "serif", "monospace", "Arial", "Times New Roman", "Courier New"].iter().map(|q| format!("-f|%{{family}}|{q}:scalable=true")).collect();
        want.sort();
        assert_eq!(calls, want, "seven questions, each with these arguments");
    }

    #[test]
    fn ask_has_no_answers_without_the_program() {
        let dir = Dir::new("missing");
        assert!(ask(OsStr::new("/nonexistent/jnv-no-such-fc-match"), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "a program that is not there");
        // a folder is not a program either
        assert!(ask(dir.0.as_os_str(), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "a folder");
        // and a name that is on no PATH
        assert!(ask(OsStr::new("jnv-no-such-fc-match"), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "a name on no PATH");
    }

    #[test]
    fn ask_has_no_answers_when_a_question_fails() {
        let dir = Dir::new("fails");
        let program = dir.script("fc-match", r#"[ "$3" = "serif:scalable=true" ] && { printf 'Oops'; exit 1; }; printf 'Fine'"#);
        assert!(ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "one question failed");
        let program = dir.script("fc-match-all", "exit 1");
        assert!(ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "every question failed");
        // the control: the same script without the failure answers
        let program = dir.script("fc-match-ok", r#"printf 'Fine'"#);
        assert_eq!(lists(&ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read())), same(&["Fine"]));
    }

    #[test]
    fn ask_has_no_answers_when_a_question_prints_nothing() {
        let dir = Dir::new("empty");
        let program = dir.script("fc-match", r#"[ "$3" = "monospace:scalable=true" ] && exit 0; printf 'Fine'"#);
        assert!(ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "one question printed nothing");
        let program = dir.script("fc-match-blank", r#"printf ' \n'"#);
        assert!(ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "every answer is blank");
        let program = dir.script("fc-match-commas", r#"printf ' , ,\n'"#);
        assert!(ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read()).0.is_none(), "every answer is only commas");
    }

    #[test]
    fn ask_gives_up_at_its_cap() {
        let dir = Dir::new("cap");
        let program = dir.script("fc-match", "echo $$ >> \"${0%/*}/pids\"\nexec sleep 5");
        let t = Instant::now();
        let answers = ask(program.as_os_str(), Duration::from_millis(400), &FontEnv::read());
        let took = t.elapsed();
        assert!(answers.0.is_none(), "questions that never answer gave answers");
        assert!(took >= Duration::from_millis(400) && took < Duration::from_secs(3), "ask took {took:?} for a cap of 400 ms");
        let pids: Vec<i32> = dir.read("pids").lines().filter_map(|l| l.trim().parse().ok()).collect();
        assert!(!pids.is_empty(), "no question started");
        for pid in pids {
            // SAFETY: signal 0 only asks whether the process exists.
            let rc = unsafe { libc::kill(pid, 0) };
            let errno = std::io::Error::last_os_error().raw_os_error();
            assert!(rc == -1 && errno == Some(libc::ESRCH), "process {pid} is still there after the cap");
        }
    }

    #[test]
    fn ask_does_not_wait_for_a_stray_child() {
        // a program that leaves a child of its own holding the pipe open: its answer is all there is
        let dir = Dir::new("stray");
        let program = dir.script("fc-match", "sleep 5 &\nprintf 'Foo'\nexit 0");
        let t = Instant::now();
        let answers = ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read());
        let took = t.elapsed();
        assert_eq!(lists(&answers), same(&["Foo"]));
        assert!(took < Duration::from_secs(3), "ask waited {took:?} for a child that holds the pipe");
        // and one that has nothing to say: no answers, and not after the child that holds the pipe has gone
        let program = dir.script("fc-match-silent", "sleep 5 &\nexit 0");
        let t = Instant::now();
        let answers = ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read());
        let took = t.elapsed();
        assert!(answers.0.is_none(), "an answer out of nothing");
        assert!(took < Duration::from_secs(3), "ask waited {took:?} for a child that holds an empty pipe");
    }

    #[test]
    fn ask_asks_all_seven_at_once() {
        let dir = Dir::new("once");
        let program = dir.script("fc-match", "sleep 0.4\nprintf 'Fine'");
        let t = Instant::now();
        let answers = ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read());
        let took = t.elapsed();
        assert_eq!(lists(&answers), same(&["Fine"]));
        assert!(took < Duration::from_millis(1800), "seven questions of 0.4 s took {took:?}: they were asked one after the other");
    }

    #[test]
    fn ask_reads_no_more_than_4096_bytes_of_an_answer() {
        let dir = Dir::new("long");
        let program = dir.script("fc-match", "i=0\nwhile [ $i -lt 700 ]; do printf 'Family%04d,' $i; i=$((i+1)); done");
        let answers = ask(program.as_os_str(), Duration::from_secs(20), &FontEnv::read());
        for list in lists(&answers) {
            assert_eq!(list[0], "Family0000");
            let bytes: usize = list.iter().map(|n| n.len()).sum::<usize>() + list.len() - 1;
            assert!(bytes <= 4096 && list.len() < 700, "{} names, {bytes} bytes", list.len());
        }
    }
}
