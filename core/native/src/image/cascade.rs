//! The macOS cascade: which face a Mac draws a character with when the face a text asked for lacks it.
//!
//! A browser on a Mac asks CoreText (`CTFontCreateForString` on the face the text uses), which knows the
//! system's order of fallback faces: Hebrew in Arial Hebrew or Lucida Grande, emoji in Apple Color Emoji.
//! The database order of usvg's own fallback picks the first face that has the character, which is another
//! face for many scripts. So a drawing runs in two passes where it needs one:
//!
//! 1. The process the SVG is read and drawn in ([`super::isolate`]) records, for each character its text
//!    needed a fallback face for, the pair (PostScript name of the face the text asked for, character), at
//!    most [`super::fonts::PAIR_CAP`] of them, and sends them back with the answer
//!    ([`super::fonts::fallback`]). It draws with the table as it is.
//! 2. The worker, which is the process that can use CoreText (CoreText never runs in the forked child: it
//!    starts threads and takes locks the child could not take), asks it for each pair it has not asked
//!    before and adds the faces CoreText named to the table ([`resolve`]). A drawing that learned a face it
//!    did not know is drawn once more with the table.
//!
//! The table holds, for a pair, the PostScript name and the file of the face CoreText answered with; the
//! process that draws finds the face in its database by that name, or loads the file when the machine's
//! search did not find it (a font the system downloads on demand). The table is read by every worker with
//! one atomic load: a snapshot is never freed, a few of them in a session (one for each drawing that met
//! pairs it had not asked).
//!
//! The frameworks are opened with `dlopen` on the first question, never linked. On a system that is not macOS no
//! pairs are recorded and nothing is asked.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicPtr, Ordering};
use std::sync::Mutex;

/// The face CoreText answered with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    /// The file of the face (a collection holds several: the PostScript name tells which).
    pub path: PathBuf,
    pub postscript: String,
}

/// The answers so far, by the PostScript name of the face a text asked for and the character.
#[derive(Default)]
pub struct Table {
    map: HashMap<(String, char), Entry>,
}

impl Table {
    pub fn get(&self, primary: &str, c: char) -> Option<&Entry> {
        self.map.get(&(primary.to_string(), c))
    }

    pub fn len(&self) -> usize {
        self.map.len()
    }

    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }
}

static TABLE: AtomicPtr<Table> = AtomicPtr::new(std::ptr::null_mut());

/// What was asked, an answer or none: a pair is asked once per process.
static ASKED: Mutex<Option<HashSet<(String, char)>>> = Mutex::new(None);

/// The table as it is now; a worker reads it with no lock.
pub fn snapshot() -> Option<&'static Table> {
    let p = TABLE.load(Ordering::Acquire);
    // SAFETY: a table made by `publish`, leaked on purpose: it lives as long as the process.
    (!p.is_null()).then(|| unsafe { &*p })
}

fn publish(table: Table) {
    TABLE.store(Box::leak(Box::new(table)), Ordering::Release);
}

/// Ask CoreText for the pairs this process has not asked about, and add what it answers. True when the table
/// gained a face, so that a drawing made without it is made again.
pub fn resolve(pairs: &[(String, char)]) -> bool {
    resolve_with(pairs, &ask)
}

/// [`resolve`] with another source of answers: for a test on a system that is not macOS.
pub fn resolve_with(pairs: &[(String, char)], ask: &dyn Fn(&str, char) -> Option<Entry>) -> bool {
    let mut asked = ASKED.lock().unwrap_or_else(|e| e.into_inner());
    let asked = asked.get_or_insert_with(HashSet::new);
    let mut gained = Vec::new();
    for (primary, c) in pairs {
        if !asked.insert((primary.clone(), *c)) {
            continue;
        }
        // the face the text asked for is the answer: nothing to change
        if let Some(entry) = ask(primary, *c).filter(|e| e.postscript != *primary) {
            gained.push(((primary.clone(), *c), entry));
        }
    }
    if gained.is_empty() {
        return false;
    }
    let mut next = Table::default();
    if let Some(t) = snapshot() {
        next.map = t.map.clone();
    }
    next.map.extend(gained);
    publish(next);
    true
}

/// Where Chrome does not take the cascade: it has a family of its own for the generic families in four scripts,
/// as it has for Windows and Linux, and draws Hebrew, Arabic, Greek and Cyrillic of a text in `sans-serif` in Arial
/// and in `serif` in Times New Roman, whichever face of the Mac the generic names (Helvetica, Times) and whether it
/// has the characters (measured against Chrome for Testing: the width of the same text in `sans-serif` equals
/// Arial's, where the cascade of Helvetica names Lucida Grande for Hebrew). The PostScript name of the face for
/// `c` instead of `primary`, for a Mac, or `None` where the face of the text stands.
pub fn chrome_script_face(primary: &str, c: char) -> Option<&'static str> {
    let u = c as u32;
    let scripts = matches!(u, 0x0370..=0x03FF | 0x1F00..=0x1FFF | 0x0400..=0x052F | 0x0590..=0x05FF | 0x0600..=0x06FF | 0x0750..=0x077F | 0xFB1D..=0xFB4F | 0xFB50..=0xFDFF | 0xFE70..=0xFEFF);
    if !scripts {
        return None;
    }
    Some(match primary {
        "Helvetica" => "ArialMT",
        "Helvetica-Bold" => "Arial-BoldMT",
        "Helvetica-Oblique" => "Arial-ItalicMT",
        "Helvetica-BoldOblique" => "Arial-BoldItalicMT",
        "Times-Roman" => "TimesNewRomanPSMT",
        "Times-Bold" => "TimesNewRomanPS-BoldMT",
        "Times-Italic" => "TimesNewRomanPS-ItalicMT",
        "Times-BoldItalic" => "TimesNewRomanPS-BoldItalicMT",
        _ => return None,
    })
}

/// The face the system's cascade names for `c` when a text asked for the face of PostScript name `primary`, as
/// Chrome takes it: CoreText on a Mac ([`chrome_primary`] for four scripts), nothing elsewhere.
#[cfg(target_os = "macos")]
pub fn ask(primary: &str, c: char) -> Option<Entry> {
    coretext::for_string(chrome_script_face(primary, c).unwrap_or(primary), c)
}

#[cfg(not(target_os = "macos"))]
pub fn ask(_: &str, _: char) -> Option<Entry> {
    None
}


#[cfg(target_os = "macos")]
mod coretext {
    //! CoreText through `dlopen`, on the first question and in the worker that asks it: the frameworks are not
    //! linked, so the library loads in an editor that never draws text from a Mac's cascade without them, and
    //! nothing of CoreText is in the process before it is needed.

    use super::Entry;
    use std::ffi::{c_char, c_void, CStr};
    use std::path::PathBuf;
    use std::sync::OnceLock;

    type CFTypeRef = *const c_void;

    #[repr(C)]
    struct CFRange {
        location: isize,
        length: isize,
    }

    const UTF8: u32 = 0x0800_0100;
    const CORE_FOUNDATION: &CStr = c"/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    const CORE_TEXT: &CStr = c"/System/Library/Frameworks/CoreText.framework/CoreText";

    /// The functions of the two frameworks that the question needs.
    struct Api {
        release: unsafe extern "C" fn(CFTypeRef),
        string_with_bytes: unsafe extern "C" fn(CFTypeRef, *const u8, isize, u32, u8) -> CFTypeRef,
        string_get_cstring: unsafe extern "C" fn(CFTypeRef, *mut c_char, isize, u32) -> u8,
        url_file_path: unsafe extern "C" fn(CFTypeRef, u8, *mut u8, isize) -> u8,
        font_with_name: unsafe extern "C" fn(CFTypeRef, f64, *const c_void) -> CFTypeRef,
        font_for_string: unsafe extern "C" fn(CFTypeRef, CFTypeRef, CFRange) -> CFTypeRef,
        font_attribute: unsafe extern "C" fn(CFTypeRef, CFTypeRef) -> CFTypeRef,
        font_postscript_name: unsafe extern "C" fn(CFTypeRef) -> CFTypeRef,
        url_attribute: CFTypeRef,
    }

    // SAFETY: function pointers and one constant of the frameworks, which never change.
    unsafe impl Send for Api {}
    unsafe impl Sync for Api {}

    unsafe fn symbol<T: Copy>(lib: *mut c_void, name: &CStr) -> Option<T> {
        // SAFETY: a handle of dlopen and a NUL-terminated name; T is a pointer-sized function pointer type.
        let p = unsafe { libc::dlsym(lib, name.as_ptr()) };
        // SAFETY: the caller names a pointer-sized type; a symbol of the frameworks is that.
        (!p.is_null()).then(|| unsafe { std::mem::transmute_copy::<*mut c_void, T>(&p) })
    }

    fn api() -> Option<&'static Api> {
        static API: OnceLock<Option<Api>> = OnceLock::new();
        API.get_or_init(|| {
            // SAFETY: dlopen of two system frameworks by their paths; every symbol is checked.
            unsafe {
                let cf = libc::dlopen(CORE_FOUNDATION.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL);
                let ct = libc::dlopen(CORE_TEXT.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL);
                if cf.is_null() || ct.is_null() {
                    return None;
                }
                // kCTFontURLAttribute is a variable: dlsym gives its address
                let url_var: *const CFTypeRef = symbol(ct, c"kCTFontURLAttribute")?;
                Some(Api {
                    release: symbol(cf, c"CFRelease")?,
                    string_with_bytes: symbol(cf, c"CFStringCreateWithBytes")?,
                    string_get_cstring: symbol(cf, c"CFStringGetCString")?,
                    url_file_path: symbol(cf, c"CFURLGetFileSystemRepresentation")?,
                    font_with_name: symbol(ct, c"CTFontCreateWithName")?,
                    font_for_string: symbol(ct, c"CTFontCreateForString")?,
                    font_attribute: symbol(ct, c"CTFontCopyAttribute")?,
                    font_postscript_name: symbol(ct, c"CTFontCopyPostScriptName")?,
                    url_attribute: *url_var,
                })
            }
        })
        .as_ref()
    }

    /// A Core Foundation object this code owns: released when it goes.
    struct Owned<'a>(CFTypeRef, &'a Api);

    impl<'a> Owned<'a> {
        fn new(p: CFTypeRef, api: &'a Api) -> Option<Owned<'a>> {
            (!p.is_null()).then_some(Owned(p, api))
        }
    }

    impl Drop for Owned<'_> {
        fn drop(&mut self) {
            // SAFETY: an object returned by a Create or Copy function, released once.
            unsafe { (self.1.release)(self.0) }
        }
    }

    fn string<'a>(api: &'a Api, s: &str) -> Option<Owned<'a>> {
        // SAFETY: valid bytes of a UTF-8 text for the length given.
        Owned::new(unsafe { (api.string_with_bytes)(std::ptr::null(), s.as_ptr(), s.len() as isize, UTF8, 0) }, api)
    }

    fn text_of(api: &Api, s: &Owned) -> Option<String> {
        let mut buf = [0 as c_char; 512];
        // SAFETY: a string and a buffer of the size given.
        if unsafe { (api.string_get_cstring)(s.0, buf.as_mut_ptr(), buf.len() as isize, UTF8) } == 0 {
            return None;
        }
        // SAFETY: the function ends the text with a zero.
        Some(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().into_owned())
    }

    /// The face CoreText draws `c` with when the text asked for the face of PostScript name `primary`.
    pub fn for_string(primary: &str, c: char) -> Option<Entry> {
        let api = api()?;
        let name = string(api, primary)?;
        // SAFETY: a CFString for a name; CoreText answers a face for any name (an unknown one gets a stand-in).
        let font = Owned::new(unsafe { (api.font_with_name)(name.0, 16.0, std::ptr::null()) }, api)?;
        let mut buf = [0u8; 4];
        let text = string(api, c.encode_utf8(&mut buf))?;
        // the range is in UTF-16 units
        let range = CFRange { location: 0, length: c.len_utf16() as isize };
        // SAFETY: a font and a string whose range is inside it.
        let found = Owned::new(unsafe { (api.font_for_string)(font.0, text.0, range) }, api)?;
        // SAFETY: a font and a constant of CoreText.
        let url = Owned::new(unsafe { (api.font_attribute)(found.0, api.url_attribute) }, api)?;
        let mut path = [0u8; 1024];
        // SAFETY: a URL and a buffer of the size given.
        if unsafe { (api.url_file_path)(url.0, 1, path.as_mut_ptr(), path.len() as isize) } == 0 {
            return None;
        }
        let len = path.iter().position(|b| *b == 0)?;
        // SAFETY: a font.
        let ps = Owned::new(unsafe { (api.font_postscript_name)(found.0) }, api)?;
        let postscript = text_of(api, &ps)?;
        Some(Entry { path: PathBuf::from(String::from_utf8_lossy(&path[..len]).into_owned()), postscript })
    }

}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pair_is_asked_once_and_an_answer_adds_a_face() {
        // names of its own: the table is the process's
        let (ps, other) = ("TestPrimary-Regular", "TestFallback-Regular");
        let asks = std::sync::atomic::AtomicUsize::new(0);
        let ask = |_: &str, c: char| {
            asks.fetch_add(1, Ordering::Relaxed);
            (c == '\u{05D0}').then(|| Entry { path: "x.ttf".into(), postscript: other.into() })
        };
        let pairs = [(ps.to_string(), '\u{05D0}'), (ps.to_string(), 'q')];
        assert!(resolve_with(&pairs, &ask), "the first answer adds a face");
        assert_eq!(snapshot().unwrap().get(ps, '\u{05D0}').map(|e| e.postscript.as_str()), Some(other));
        assert!(snapshot().unwrap().get(ps, 'q').is_none(), "no answer, no entry");
        // the same pairs again: no question, nothing gained
        assert!(!resolve_with(&pairs, &ask));
        assert_eq!(asks.load(Ordering::Relaxed), 2);
    }

    #[test]
    fn the_face_that_was_asked_for_is_no_change() {
        let ps = "TestSame-Regular";
        let ask = |_: &str, _: char| Some(Entry { path: "y.ttf".into(), postscript: ps.into() });
        assert!(!resolve_with(&[(ps.to_string(), 'z')], &ask));
        assert!(snapshot().is_none_or(|t| t.get(ps, 'z').is_none()));
    }
}
