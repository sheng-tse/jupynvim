// The capped log file behind core.log.
//
// core.log is appended to by the backend (its tracing writer) and by the
// kernel guard process. The log is capped: a write that would take it past
// the cap first copies its newest lines (at most the cap, from a line
// start) to `<log>.1` and then empties the log. The file is emptied in
// place and never renamed, so every process that has it open goes on
// appending to the same file. A line over LINE_MAX bytes is cut and says
// how much was cut. New files are private (0600). A path that is there and
// is not a regular file (a FIFO, a socket, a directory, a device) is never
// opened: that process logs to no file.

use std::borrow::Cow;
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

/// The most bytes core.log holds. Its newest lines from before the last
/// rotation, at most as many bytes, are kept beside it in core.log.1.
pub const CORE_LOG_CAP: u64 = 5 * 1024 * 1024;
/// The most bytes of one line that are written; the rest is cut.
pub const LINE_MAX: usize = 65536;

/// A log file that stays within its cap. Each `write` is taken as one whole
/// line (the tracing writer hands over one event at a time) and appended
/// with a single write, so lines of several processes never mix. A write
/// never fails: what cannot be written is dropped.
pub struct CappedFile {
    path: PathBuf,
    cap: u64,
    /// The one descriptor: every write appends through it and a rotation
    /// reads the newest lines back through it. None when the path is not a
    /// regular file or cannot be opened.
    file: Option<File>,
}

impl CappedFile {
    /// The log at `path`, made (0600) when it is not there yet.
    pub fn open(path: &Path, cap: u64) -> Self {
        let file = match fs::metadata(path) {
            Ok(m) if !m.is_file() => None,
            _ => OpenOptions::new().read(true).append(true).create(true).mode(0o600).open(path).ok(),
        };
        Self { path: path.to_path_buf(), cap, file }
    }

    fn append(&self, line: &[u8]) {
        let Some(file) = &self.file else { return };
        let line = cut(line);
        // The size is read before every write: other processes append too.
        if let Ok(m) = file.metadata() {
            if m.len() > 0 && m.len() + line.len() as u64 > self.cap {
                self.rotate(file, m.len());
            }
        }
        let mut out: &File = file;
        let _ = out.write_all(&line);
    }

    /// Runs before a write that would take the log past the cap: the newest
    /// lines go to `<log>.1` (written beside it as `<log>.1.<pid>`, then
    /// renamed over it) and the log is emptied. A log that has shrunk since
    /// its size `seen` was read was rotated by another process a moment
    /// ago: that copy stands, and nothing is emptied. A copy that cannot be
    /// written, or cannot take the place of `<log>.1`, is removed and
    /// leaves the old `<log>.1` as it is; the log is emptied all the same,
    /// so it stays bounded.
    fn rotate(&self, file: &File, seen: u64) {
        if let Some(saved) = self.copy_newest(file, seen) {
            self.empty(file, seen, saved);
        }
    }

    fn part(&self) -> PathBuf {
        with_suffix(&self.path, &format!(".1.{}", std::process::id()))
    }

    /// The first half of a rotation: the newest lines written to
    /// `<log>.1.<pid>`. None when the log has shrunk since `seen` was read,
    /// else whether the copy is whole.
    fn copy_newest(&self, file: &File, seen: u64) -> Option<bool> {
        let data = newest(file, seen, self.cap)?;
        let part = self.part();
        let _ = fs::remove_file(&part);
        let made = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&part);
        Some(made.and_then(|mut f| f.write_all(&data)).is_ok())
    }

    /// The second half: the copy takes the place of `<log>.1` and the log
    /// is emptied, unless the log has shrunk while the copy was written.
    fn empty(&self, file: &File, seen: u64, saved: bool) {
        let part = self.part();
        if !file.metadata().is_ok_and(|m| m.len() >= seen) {
            let _ = fs::remove_file(&part);
            return;
        }
        if !(saved && fs::rename(&part, with_suffix(&self.path, ".1")).is_ok()) {
            let _ = fs::remove_file(&part);
        }
        let _ = file.set_len(0);
    }
}

impl Write for CappedFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.append(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Appends one line to the log at `path`, under core.log's cap: for a
/// process that writes there once and has no writer of its own (the kernel
/// guard).
pub fn append_line(path: &Path, line: &str) {
    let mut bytes = Vec::with_capacity(line.len() + 1);
    bytes.extend_from_slice(line.as_bytes());
    if !line.ends_with('\n') {
        bytes.push(b'\n');
    }
    CappedFile::open(path, CORE_LOG_CAP).append(&bytes);
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut s = OsString::from(path);
    s.push(suffix);
    PathBuf::from(s)
}

/// The newest bytes of a log of `size` bytes, at most `cap`, from the first
/// line start among them; None when fewer are there than `size` says (the
/// log has shrunk: another process has just rotated it).
fn newest(file: &File, size: u64, cap: u64) -> Option<Vec<u8>> {
    let from = size.saturating_sub(cap);
    // The byte before `from` tells whether `from` is a line start itself.
    let at = from.saturating_sub(1);
    let mut data = vec![0; usize::try_from(size - at).ok()?];
    file.read_exact_at(&mut data, at).ok()?;
    if from > 0 {
        let start = data.iter().position(|&b| b == b'\n').map_or(data.len(), |i| i + 1);
        data.drain(..start);
    }
    Some(data)
}

/// `line` as it is written: as it is when it has at most LINE_MAX bytes
/// before its newline; else its first LINE_MAX bytes, less up to three so
/// that no UTF-8 character is cut in half, then how much was cut.
fn cut(line: &[u8]) -> Cow<'_, [u8]> {
    let body = line.strip_suffix(b"\n").unwrap_or(line);
    if body.len() <= LINE_MAX {
        return Cow::Borrowed(line);
    }
    let mut keep = LINE_MAX;
    while keep > LINE_MAX - 3 && body[keep] & 0xC0 == 0x80 {
        keep -= 1;
    }
    let mut out = body[..keep].to_vec();
    out.extend_from_slice(format!(" [cut {} bytes]\n", body.len() - keep).as_bytes());
    Cow::Owned(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{FileTypeExt, PermissionsExt};
    use std::process::{Command, Stdio};
    use std::sync::mpsc;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    struct Tmp(PathBuf);

    impl Tmp {
        fn new(name: &str) -> Self {
            let p = std::env::temp_dir().join(format!("jvtest-logfile-{}-{}", std::process::id(), name));
            let _ = fs::remove_dir_all(&p);
            fs::create_dir_all(&p).unwrap();
            Tmp(p)
        }
        fn log(&self) -> PathBuf {
            self.0.join("core.log")
        }
        fn old(&self) -> PathBuf {
            self.0.join("core.log.1")
        }
    }

    impl Drop for Tmp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// One 100-byte line: a tag, a number and filler.
    fn line(tag: char, i: usize) -> String {
        format!("{tag} line {i:06} {}\n", "x".repeat(85))
    }

    /// The lines of a log as (tag, number); every line must be one whole
    /// 100-byte line, and the file must end at a line end.
    fn parse(path: &Path) -> Vec<(char, usize)> {
        let s = fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        assert!(s.is_empty() || s.ends_with('\n'), "{} does not end at a line end", path.display());
        s.lines()
            .enumerate()
            .map(|(n, l)| {
                let whole = l.len() == 99 && l.ends_with(&"x".repeat(85)) && &l[1..7] == " line " && &l[13..14] == " ";
                assert!(whole, "{} line {} is not whole: {:?}", path.display(), n + 1, &l[..l.len().min(120)]);
                (l.chars().next().unwrap(), l[7..13].parse().unwrap())
            })
            .collect()
    }

    fn size(path: &Path) -> u64 {
        fs::metadata(path).map(|m| m.len()).unwrap_or(0)
    }

    fn mode(path: &Path) -> u32 {
        fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    fn load() -> f64 {
        let mut l = [0f64; 3];
        // SAFETY: getloadavg fills at most the three slots it is given.
        unsafe { libc::getloadavg(l.as_mut_ptr(), 3) };
        l[0]
    }

    /// The low-load limit when the 1-minute load is at most 8, five times
    /// it otherwise.
    fn limit(low: Duration) -> Duration {
        if load() <= 8.0 {
            low
        } else {
            low * 5
        }
    }

    fn mkfifo(path: &Path) {
        let c = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY: c is a valid C string; mkfifo only makes a directory entry.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0, "mkfifo {}", path.display());
    }

    #[test]
    fn rotation_at_the_cap_keeps_the_newest_lines() {
        let t = Tmp::new("rotate");
        let mut f = CappedFile::open(&t.log(), 4096);
        for i in 1..=300 {
            f.write_all(line('A', i).as_bytes()).unwrap();
        }
        let (cur, old) = (parse(&t.log()), parse(&t.old()));
        assert!(size(&t.log()) <= 4096, "core.log is {} bytes", size(&t.log()));
        assert_eq!(size(&t.old()), 4000, "core.log.1 holds as many whole lines as the cap takes");
        assert_eq!(cur.last(), Some(&('A', 300)), "the newest line is the last of core.log");
        let all: Vec<usize> = old.iter().chain(cur.iter()).map(|e| e.1).collect();
        assert!(all.windows(2).all(|w| w[1] == w[0] + 1), "core.log.1 then core.log are consecutive: {all:?}");
        assert!(all[0] > 1, "the oldest line is in neither file");
        assert_eq!(fs::read_dir(&t.0).unwrap().count(), 2, "only core.log and core.log.1 are there");
    }

    #[test]
    fn a_copy_that_cannot_take_its_place_is_removed() {
        // A directory where core.log.1 goes: the log is emptied all the
        // same, and the copy is not left behind.
        let t = Tmp::new("blocked");
        fs::create_dir(t.old()).unwrap();
        let mut f = CappedFile::open(&t.log(), 4096);
        for i in 1..=60 {
            f.write_all(line('A', i).as_bytes()).unwrap();
        }
        assert!(size(&t.log()) <= 4096 && parse(&t.log()).last() == Some(&('A', 60)));
        assert_eq!(fs::read_dir(&t.0).unwrap().count(), 2, "only core.log and the directory are there");
        assert!(t.old().is_dir() && fs::read_dir(t.old()).unwrap().count() == 0);
    }

    #[test]
    fn the_tail_starts_at_a_line_start() {
        // An older log over the cap, with lines of many lengths.
        let t = Tmp::new("tail");
        let mut content = String::new();
        let mut i = 0;
        while content.len() < 3 * 4096 {
            i += 1;
            content.push_str(&format!("old {i} {}\n", "y".repeat(i * 7 % 61)));
        }
        fs::write(t.log(), &content).unwrap();
        CappedFile::open(&t.log(), 4096).write_all(b"new\n").unwrap();
        let tail = &content[content.len() - 4096..];
        let want = &tail[tail.find('\n').unwrap() + 1..];
        assert!(!content[..content.len() - 4096].ends_with('\n'), "the cap falls inside a line");
        assert_eq!(fs::read_to_string(t.old()).unwrap(), want);
        assert_eq!(fs::read_to_string(t.log()).unwrap(), "new\n");

        // When the newest `cap` bytes begin at a line start, that line is kept.
        let t = Tmp::new("tail-exact");
        let content = "head\n".to_string() + &line('B', 1).repeat(40) + &"z".repeat(95) + "\n";
        fs::write(t.log(), &content).unwrap();
        CappedFile::open(&t.log(), 4096).write_all(b"new\n").unwrap();
        assert_eq!(fs::read_to_string(t.old()).unwrap(), content[content.len() - 4096..]);
        assert!(content[content.len() - 4096..].starts_with("B line 000001"));
    }

    #[test]
    fn a_long_line_is_cut() {
        let t = Tmp::new("cut");
        let mut f = CappedFile::open(&t.log(), CORE_LOG_CAP);
        f.write_all(format!("{}\n", "y".repeat(1024 * 1024)).as_bytes()).unwrap();
        f.write_all(b"after the long line\n").unwrap();
        f.write_all(format!("{}\n", "z".repeat(LINE_MAX)).as_bytes()).unwrap();
        // "a", then 2-byte characters: byte 65536 is the first half of one.
        f.write_all(format!("a{}\n", "\u{e9}".repeat(40000)).as_bytes()).unwrap();
        let s = fs::read_to_string(t.log()).expect("the log is valid UTF-8");
        let lines: Vec<&str> = s.split('\n').collect();
        let mark = format!(" [cut {} bytes]", 1024 * 1024 - LINE_MAX);
        assert_eq!(lines[0].len(), LINE_MAX + mark.len());
        assert!(lines[0].ends_with(&mark) && lines[0][..LINE_MAX].bytes().all(|b| b == b'y'));
        assert_eq!(lines[1], "after the long line");
        assert_eq!(lines[2], "z".repeat(LINE_MAX), "a line of exactly LINE_MAX bytes is not cut");
        let mark = format!(" [cut {} bytes]", 1 + 80000 - (LINE_MAX - 1));
        assert_eq!(lines[3].len(), LINE_MAX - 1 + mark.len(), "the cut steps back to the character's start");
        assert!(lines[3].ends_with(&mark) && lines[3][..LINE_MAX - 1].ends_with('\u{e9}'));
        assert_eq!((lines.len(), lines[4]), (5, ""), "the file ends at a line end");
    }

    #[test]
    fn an_empty_log_is_never_rotated() {
        // A line larger than the cap, into an empty log: there is nothing
        // to copy, so the copy from before stays.
        let t = Tmp::new("empty");
        fs::write(t.old(), "kept\n").unwrap();
        let mut f = CappedFile::open(&t.log(), 50);
        f.write_all(line('A', 1).as_bytes()).unwrap();
        assert_eq!(fs::read_to_string(t.old()).unwrap(), "kept\n");
        assert_eq!(parse(&t.log()), vec![('A', 1)]);
    }

    #[test]
    fn a_log_another_process_has_just_rotated_is_left_alone() {
        // The other process rotated right after this one read a size of
        // 4000: its copy is in place and the log holds a new line of its own.
        let t = Tmp::new("raced");
        let f = CappedFile::open(&t.log(), 4096);
        let file = f.file.as_ref().unwrap();
        let theirs = line('A', 1).repeat(40);
        fs::write(t.old(), &theirs).unwrap();
        fs::write(t.log(), line('B', 1)).unwrap();
        f.rotate(file, 4000);
        assert_eq!(fs::read_to_string(t.old()).unwrap(), theirs, "the other process's copy stands");
        assert_eq!(parse(&t.log()), vec![('B', 1)], "its line is not emptied away");
        assert_eq!(fs::read_dir(&t.0).unwrap().count(), 2, "no copy of this one is left");

        // The other process rotated while this one wrote its copy.
        let t = Tmp::new("raced-late");
        let f = CappedFile::open(&t.log(), 4096);
        let file = f.file.as_ref().unwrap();
        fs::write(t.log(), &theirs).unwrap();
        assert_eq!(f.copy_newest(file, 4000), Some(true));
        fs::write(t.old(), &theirs).unwrap();
        fs::write(t.log(), line('B', 1)).unwrap();
        f.empty(file, 4000, true);
        assert_eq!(parse(&t.log()), vec![('B', 1)], "its line is not emptied away");
        assert_eq!(fs::read_to_string(t.old()).unwrap(), theirs);
        assert_eq!(fs::read_dir(&t.0).unwrap().count(), 2, "the copy this one gave up is removed");
    }

    /// The writer processes of a test, stopped when the test ends early.
    struct Kids(Vec<std::process::Child>);

    impl Drop for Kids {
        fn drop(&mut self) {
            for k in &mut self.0 {
                let _ = k.kill();
                let _ = k.wait();
            }
        }
    }

    /// A writer process of its own: the test binary run again for the one
    /// test named, which then only writes its lines.
    fn writer(test: &str, log: &Path, tag: char, lines: usize, go: Option<&Path>, umask: bool) -> std::process::Child {
        let mut c = Command::new(std::env::current_exe().unwrap());
        c.args(["--exact", test, "--nocapture", "--test-threads", "1"])
            .env("JNV_LOGFILE_WRITER", log)
            .env("JNV_LOGFILE_TAG", tag.to_string())
            .env("JNV_LOGFILE_LINES", lines.to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if let Some(go) = go {
            c.env("JNV_LOGFILE_GO", go);
        }
        if umask {
            c.env("JNV_LOGFILE_UMASK", "022");
        }
        c.spawn().unwrap()
    }

    /// True in a writer process, after it wrote its lines (cap 4096): it
    /// says it is ready, waits for the go file when one is named and takes
    /// a short break every ten lines so that two writers overlap.
    fn as_writer() -> bool {
        let Some(log) = std::env::var_os("JNV_LOGFILE_WRITER") else { return false };
        let tag = std::env::var("JNV_LOGFILE_TAG").unwrap().chars().next().unwrap();
        let lines: usize = std::env::var("JNV_LOGFILE_LINES").unwrap().parse().unwrap();
        if std::env::var_os("JNV_LOGFILE_UMASK").is_some() {
            // SAFETY: umask only sets this process's file mode mask, and
            // this process runs this one test.
            unsafe { libc::umask(0o022) };
        }
        if let Some(go) = std::env::var_os("JNV_LOGFILE_GO") {
            fs::write(with_suffix(Path::new(&go), &format!(".{tag}")), "").unwrap();
            let t0 = Instant::now();
            while !Path::new(&go).exists() {
                assert!(t0.elapsed() < Duration::from_secs(120), "no go");
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        let mut f = CappedFile::open(Path::new(&log), 4096);
        for i in 1..=lines {
            f.write_all(line(tag, i).as_bytes()).unwrap();
            if i % 10 == 0 {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        true
    }

    #[test]
    fn two_writers_stay_bounded() {
        if as_writer() {
            return;
        }
        let t = Tmp::new("two");
        let go = t.0.join("go");
        let test = "logfile::tests::two_writers_stay_bounded";
        let mut kids = Kids(['A', 'B'].iter().map(|&tag| writer(test, &t.log(), tag, 300, Some(&go), false)).collect());
        let ready = |tag: char| with_suffix(&go, &format!(".{tag}")).exists();
        let t0 = Instant::now();
        while !(ready('A') && ready('B')) {
            assert!(t0.elapsed() < Duration::from_secs(60), "the writers did not start");
            std::thread::sleep(Duration::from_millis(2));
        }
        fs::write(&go, "").unwrap();
        for k in &mut kids.0 {
            assert!(k.wait().unwrap().success(), "a writer failed");
        }
        let (cur, old) = (parse(&t.log()), parse(&t.old()));
        assert!(size(&t.log()) <= 4096 + 100, "core.log is {} bytes", size(&t.log()));
        assert!(size(&t.old()) <= 4096, "core.log.1 is {} bytes", size(&t.old()));
        assert!(size(&t.old()) >= 2048, "core.log.1 is a full copy, not one cut short: {} bytes", size(&t.old()));
        for tag in ['A', 'B'] {
            let nums: Vec<usize> = old.iter().chain(cur.iter()).filter(|e| e.0 == tag).map(|e| e.1).collect();
            assert!(nums.windows(2).all(|w| w[1] > w[0]), "the lines of {tag} are in order: {nums:?}");
        }
        assert_eq!(cur.last().map(|e| e.1), Some(300), "the last line written is the last of core.log");
    }

    #[test]
    fn new_files_are_private() {
        if as_writer() {
            return;
        }
        let t = Tmp::new("mode");
        let test = "logfile::tests::new_files_are_private";
        let mut kids = Kids(vec![writer(test, &t.log(), 'M', 60, None, true)]);
        assert!(kids.0[0].wait().unwrap().success(), "the writer failed");
        assert_eq!(parse(&t.log()).last(), Some(&('M', 60)));
        assert_eq!(mode(&t.log()), 0o600, "a new core.log under umask 022");
        assert_eq!(mode(&t.old()), 0o600, "a new core.log.1 under umask 022");
        assert_eq!(fs::read_dir(&t.0).unwrap().count(), 2, "the rotation leaves no other file");
    }

    #[test]
    fn append_line_rotates_at_the_core_log_cap() {
        let t = Tmp::new("append");
        // 52,428 lines: 5,242,800 bytes, so one more line passes the cap.
        fs::write(t.log(), line('O', 7).repeat(52428)).unwrap();
        append_line(&t.log(), line('G', 1).trim_end());
        assert_eq!(parse(&t.log()), vec![('G', 1)], "the old lines left core.log, and the line got its newline");
        assert_eq!(size(&t.old()), 5_242_800);
        assert_eq!(parse(&t.old()).last(), Some(&('O', 7)));
        append_line(&t.log(), &line('G', 2));
        assert_eq!(parse(&t.log()), vec![('G', 1), ('G', 2)], "a line with its newline gets no second one");
    }

    #[test]
    fn a_path_that_is_not_a_regular_file_is_never_opened() {
        let t = Tmp::new("fifo");
        mkfifo(&t.log());
        // Opening a FIFO nobody reads for append would wait forever.
        let (tx, rx) = mpsc::channel();
        let log = t.log();
        std::thread::spawn(move || {
            let mut f = CappedFile::open(&log, 4096);
            for i in 1..=2000 {
                f.write_all(line('A', i).as_bytes()).unwrap();
            }
            append_line(&log, "one line");
            let _ = tx.send(f.file.is_none());
        });
        let wait = limit(Duration::from_secs(1));
        assert_eq!(rx.recv_timeout(wait), Ok(true), "a FIFO at the log: the writes return within {wait:?}");

        // With a reader on the FIFO nothing arrives in it.
        let rd = OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(t.log()).unwrap();
        let mut f = CappedFile::open(&t.log(), 4096);
        f.write_all(line('A', 1).as_bytes()).unwrap();
        append_line(&t.log(), "one line");
        let mut buf = [0u8; 256];
        let got = io::Read::read(&mut &rd, &mut buf);
        assert!(matches!(got, Ok(0)) || got.as_ref().is_err_and(|e| e.kind() == io::ErrorKind::WouldBlock), "{got:?}");
        assert!(fs::metadata(t.log()).unwrap().file_type().is_fifo() && !t.old().exists());

        // A directory, and a link to one.
        let t = Tmp::new("dir");
        fs::create_dir(t.log()).unwrap();
        let mut f = CappedFile::open(&t.log(), 4096);
        f.write_all(line('A', 1).as_bytes()).unwrap();
        append_line(&t.log(), "one line");
        assert!(f.file.is_none() && fs::read_dir(t.log()).unwrap().count() == 0);

        // A link to a regular file is a log like any other.
        let t = Tmp::new("link");
        fs::write(t.0.join("target"), "").unwrap();
        std::os::unix::fs::symlink(t.0.join("target"), t.log()).unwrap();
        append_line(&t.log(), "one line");
        assert_eq!(fs::read_to_string(t.0.join("target")).unwrap(), "one line\n");
    }

    #[test]
    fn b18_100000_events_through_the_tracing_writer() {
        let t = Tmp::new("b18");
        let file = CappedFile::open(&t.log(), CORE_LOG_CAP);
        let sub = tracing_subscriber::fmt()
            .with_writer(Mutex::new(file))
            .with_ansi(false)
            .with_target(true)
            .with_thread_ids(false)
            .finish();
        let t0 = Instant::now();
        tracing::subscriber::with_default(sub, || {
            for i in 0..100_000 {
                tracing::info!("event {i:06} {}", "x".repeat(24));
            }
        });
        let took = t0.elapsed();
        let lim = limit(Duration::from_secs(1));
        let s = fs::read_to_string(t.log()).unwrap();
        let (first, last) = (s.lines().next().unwrap(), s.lines().last().unwrap());
        println!(
            "B18 100,000 events of {} bytes: {took:?} (limit {lim:?}, load {:.2}); core.log {} bytes, core.log.1 {} bytes",
            first.len() + 1,
            load(),
            s.len(),
            size(&t.old())
        );
        assert!(last.ends_with(&format!("event 099999 {}", "x".repeat(24))), "the last event is the last line: {last}");
        assert!(first.contains(" INFO ") && first.contains("logfile::tests: event 0"), "a whole first line: {first}");
        assert!(s.len() as u64 <= CORE_LOG_CAP && size(&t.old()) <= CORE_LOG_CAP && size(&t.old()) > CORE_LOG_CAP - 200);
        assert!(took <= lim, "100,000 events took {took:?}, over {lim:?}");
    }
}
