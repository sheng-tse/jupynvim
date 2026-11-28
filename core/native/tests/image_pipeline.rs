//! The image engine of libjupynvim: probe, decode, fit, resize, shared memory
//! and direct escapes, the tmux wrap, text runs and their block characters, the terminal size.
//!
//! The jobs are run the way the library runs them (`jobs::run` with a byte
//! request), the wire formats are written out here byte by byte (JIP1,
//! JIO1, JIQ1, JIR1, JIT1, JIT2), so a test is also the second
//! implementation of the format. Fixtures come from
//! `tests/lib/outputs/make_image_fixtures.py` (Pillow) with their bilinear references.

use std::io::Read;
use std::os::unix::process::CommandExt;
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;

use base64::Engine;
use jupynvim::runtime::jobs::{run, JobCx, JobErr};

const PROBE: u32 = 1280;
const PREPARE: u32 = 1281;
const UNLINK: u32 = 1282;
const QUERY: u32 = 1283;
const TMUX_WRAP: u32 = 1284;
const TTY_SIZE: u32 = 1285;
const B64_ENCODE: u32 = 1286;

// mime codes of the wire
const SNIFF: u8 = 0;
const SVG: u8 = 6;

// ---------------------------------------------------------------- helpers

fn fixture(name: &str) -> Vec<u8> {
    let p = format!("{}/../../tests/fixtures/images/{}", env!("CARGO_MANIFEST_DIR"), name);
    std::fs::read(&p).unwrap_or_else(|e| panic!("fixture {p}: {e}"))
}

fn fixture_rgba(name: &str) -> (u32, u32, Vec<u8>) {
    let im = image::load_from_memory(&fixture(name)).unwrap().to_rgba8();
    (im.width(), im.height(), im.into_raw())
}

fn call_cx(kind: u32, input: &[u8], on_worker: bool) -> Result<Vec<u8>, JobErr> {
    let cancel = AtomicBool::new(false);
    run(kind, input, &JobCx { cancel: &cancel, on_worker, shm: None }).map(|o| o.unwrap_or_default())
}

/// Run on a worker (PREPARE, an SVG PROBE); an error is the message.
fn job(kind: u32, input: &[u8]) -> Result<Vec<u8>, String> {
    call_cx(kind, input, true).map_err(|e| match e {
        JobErr::Err(m) => m,
        JobErr::Cancelled => "cancelled".to_string(),
    })
}

/// Run as `jnv_call` does (bounded work on the calling thread).
fn bounded(kind: u32, input: &[u8]) -> Result<Vec<u8>, String> {
    call_cx(kind, input, false).map_err(|e| match e {
        JobErr::Err(m) => m,
        JobErr::Cancelled => "cancelled".to_string(),
    })
}

fn u16le(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes(b[at..at + 2].try_into().unwrap())
}
fn u32le(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn u64le(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}

/// A PROBE request over `src`.
fn probe_req(src: &[u8], enc: u8, mime: u8) -> Vec<u8> {
    let mut r = Vec::new();
    r.extend_from_slice(b"JIP1");
    r.push(enc);
    r.push(mime);
    r.extend_from_slice(&0u16.to_le_bytes());
    r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
    r.extend_from_slice(&(src.len() as u64).to_le_bytes());
    r
}

#[derive(Debug, Clone, PartialEq)]
struct Probe {
    format: u8,
    animated: bool,
    need_async: bool,
    w: u32,
    h: u32,
    frames: u32,
    loops: u32,
    hash: u64,
}

fn parse_probe(o: &[u8]) -> Probe {
    assert_eq!(o.len(), 32, "JIO1 is 32 bytes");
    assert_eq!(&o[..4], b"JIO1");
    assert_eq!(o[7], 0);
    Probe {
        format: o[4],
        animated: o[5] != 0,
        need_async: o[6] != 0,
        w: u32le(o, 8),
        h: u32le(o, 12),
        frames: u32le(o, 16),
        loops: u32le(o, 20),
        hash: u64le(o, 24),
    }
}

fn probe(src: &[u8]) -> Probe {
    parse_probe(&job(PROBE, &probe_req(src, 0, SNIFF)).unwrap())
}

/// A PREPARE request.
#[derive(Clone)]
struct Prep {
    enc: u8,
    mode: u8,
    medium: u8,
    flags: u8,
    mime: u8,
    cols: u16,
    rows: u16,
    cell_w: u16,
    cell_h: u16,
    disp_w: u32,
    disp_h: u32,
    bg: u32,
    cap_mb: u32,
    ids: Vec<u32>,
}

impl Prep {
    /// Static, shared memory, one pixel per cell: the canvas is the image.
    fn natural(w: u32, h: u32) -> Prep {
        Prep {
            enc: 0,
            mode: 0,
            medium: 0,
            flags: 2,
            mime: SNIFF,
            cols: w as u16,
            rows: h as u16,
            cell_w: 1,
            cell_h: 1,
            disp_w: w,
            disp_h: h,
            bg: 0,
            cap_mb: 128,
            ids: vec![0x00ab_cdef],
        }
    }
    fn direct(mut self) -> Prep {
        self.medium = 1;
        self
    }
    fn build(&self, src: &[u8]) -> Vec<u8> {
        let mut r = Vec::new();
        r.extend_from_slice(b"JIQ1");
        r.extend_from_slice(&1u32.to_le_bytes());
        r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
        r.extend_from_slice(&(src.len() as u64).to_le_bytes());
        r.extend_from_slice(&[self.enc, self.mode, self.medium, self.flags, self.mime, 0]);
        for v in [self.cols, self.rows, self.cell_w, self.cell_h, 0] {
            r.extend_from_slice(&v.to_le_bytes());
        }
        for v in [self.disp_w, self.disp_h, self.bg, self.cap_mb, self.ids.len() as u32] {
            r.extend_from_slice(&v.to_le_bytes());
        }
        for id in &self.ids {
            r.extend_from_slice(&id.to_le_bytes());
        }
        assert_eq!(r.len(), 60 + 4 * self.ids.len());
        r
    }
    fn canvas_w(&self) -> usize {
        self.cols as usize * self.cell_w as usize
    }
    fn canvas_h(&self) -> usize {
        self.rows as usize * self.cell_h as usize
    }
}

#[derive(Debug)]
struct Graphics {
    kind: u8,
    nframes: u32,
    loops: u32,
    terminal_bytes: u64,
    frames: Vec<(u32, Vec<u8>)>,
    names: Vec<String>,
}

fn parse_graphics(o: &[u8]) -> Graphics {
    assert_eq!(&o[..4], b"JIR1", "graphics result");
    assert_eq!(&o[5..8], &[0, 0, 0]);
    let nframes = u32le(o, 8);
    let mut at = 24;
    let mut frames = Vec::new();
    for _ in 0..nframes {
        let delay = u32le(o, at);
        let len = u32le(o, at + 4) as usize;
        frames.push((delay, o[at + 8..at + 8 + len].to_vec()));
        at += 8 + len;
    }
    let nn = u32le(o, at) as usize;
    at += 4;
    let mut names = Vec::new();
    for _ in 0..nn {
        let l = o[at] as usize;
        names.push(String::from_utf8(o[at + 1..at + 1 + l].to_vec()).unwrap());
        at += 1 + l;
    }
    assert_eq!(at, o.len(), "no bytes after the names");
    Graphics { kind: o[4], nframes, loops: u32le(o, 12), terminal_bytes: u64le(o, 16), frames, names }
}

fn prepare(src: &[u8], p: &Prep) -> Graphics {
    parse_graphics(&job(PREPARE, &p.build(src)).unwrap_or_else(|m| panic!("PREPARE failed: {m}")))
}

fn unlink(names: &[String]) -> u32 {
    let mut r = (names.len() as u16).to_le_bytes().to_vec();
    for n in names {
        r.push(n.len() as u8);
        r.extend_from_slice(n.as_bytes());
    }
    let o = bounded(UNLINK, &r).unwrap();
    assert_eq!(o.len(), 4);
    u32le(&o, 0)
}

/// The bytes of a shared-memory object, read the way the terminal reads them.
fn read_shm(name: &str, len: usize) -> Vec<u8> {
    let c = std::ffi::CString::new(name).unwrap();
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_RDONLY, 0);
        assert!(fd >= 0, "shm_open({name}): {}", std::io::Error::last_os_error());
        let mut st: libc::stat = std::mem::zeroed();
        assert_eq!(libc::fstat(fd, &mut st), 0);
        assert!(st.st_size as usize >= len, "object {name} holds {} bytes, wanted {len}", st.st_size);
        let m = libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ, libc::MAP_SHARED, fd, 0);
        assert_ne!(m, libc::MAP_FAILED);
        let v = std::slice::from_raw_parts(m as *const u8, len).to_vec();
        libc::munmap(m, len);
        libc::close(fd);
        v
    }
}

fn shm_exists(name: &str) -> bool {
    let c = std::ffi::CString::new(name).unwrap();
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_RDONLY, 0);
        if fd >= 0 {
            libc::close(fd);
            true
        } else {
            false
        }
    }
}

/// Prepare through shared memory, read the canvas back, unlink.
fn canvas_of(src: &[u8], p: &Prep) -> (Graphics, Vec<u8>) {
    assert_eq!(p.medium, 0);
    let g = prepare(src, p);
    assert_eq!(g.names.len(), 1, "one shared-memory object: {:?}", g.names);
    let v = read_shm(&g.names[0], p.canvas_w() * p.canvas_h() * 4);
    assert_eq!(unlink(&g.names), 1);
    (g, v)
}

fn px(canvas: &[u8], w: usize, x: usize, y: usize) -> [u8; 4] {
    let i = (y * w + x) * 4;
    canvas[i..i + 4].try_into().unwrap()
}

fn near(a: [u8; 4], b: [u8; 4], tol: i32) -> bool {
    a.iter().zip(b.iter()).all(|(&x, &y)| (x as i32 - y as i32).abs() <= tol)
}

/// Luma of RGBA composited over white, as f64 in 0..=255.
fn luma_over_white(rgba: &[u8]) -> Vec<f64> {
    rgba.chunks_exact(4)
        .map(|p| {
            let a = p[3] as f64 / 255.0;
            let c = |v: u8| v as f64 * a + 255.0 * (1.0 - a);
            0.299 * c(p[0]) + 0.587 * c(p[1]) + 0.114 * c(p[2])
        })
        .collect()
}

/// Mean SSIM over 7x7 uniform windows (stride 1) of two luma planes.
fn ssim(a: &[f64], b: &[f64], w: usize, h: usize) -> f64 {
    assert_eq!(a.len(), w * h);
    assert_eq!(b.len(), w * h);
    assert!(w >= 7 && h >= 7);
    let (c1, c2) = ((0.01f64 * 255.0).powi(2), (0.03f64 * 255.0).powi(2));
    // integral images of a, b, a*a, b*b, a*b
    let n = (w + 1) * (h + 1);
    let mut s = [vec![0f64; n], vec![0f64; n], vec![0f64; n], vec![0f64; n], vec![0f64; n]];
    for y in 0..h {
        let mut row = [0f64; 5];
        for x in 0..w {
            let (va, vb) = (a[y * w + x], b[y * w + x]);
            row[0] += va;
            row[1] += vb;
            row[2] += va * va;
            row[3] += vb * vb;
            row[4] += va * vb;
            for k in 0..5 {
                s[k][(y + 1) * (w + 1) + x + 1] = s[k][y * (w + 1) + x + 1] + row[k];
            }
        }
    }
    let win = |k: usize, x: usize, y: usize| {
        s[k][(y + 7) * (w + 1) + x + 7] - s[k][y * (w + 1) + x + 7] - s[k][(y + 7) * (w + 1) + x] + s[k][y * (w + 1) + x]
    };
    let np = 49.0;
    let (mut sum, mut cnt) = (0.0, 0u64);
    for y in 0..=h - 7 {
        for x in 0..=w - 7 {
            let (ma, mb) = (win(0, x, y) / np, win(1, x, y) / np);
            let va = win(2, x, y) / np - ma * ma;
            let vb = win(3, x, y) / np - mb * mb;
            let cov = win(4, x, y) / np - ma * mb;
            sum += ((2.0 * ma * mb + c1) * (2.0 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2));
            cnt += 1;
        }
    }
    sum / cnt as f64
}

fn ssim_rgba(a: &[u8], b: &[u8], w: usize, h: usize) -> f64 {
    ssim(&luma_over_white(a), &luma_over_white(b), w, h)
}

const ESC: u8 = 0x1b;

/// One graphics command: its control keys and payload.
#[derive(Debug, Clone)]
struct Apc {
    control: String,
    payload: Vec<u8>,
}

/// Split a stream of `ESC _ G control ; payload ESC \` commands. With `wrapped`
/// every command must be one `ESC P tmux ; <ESCs doubled> ESC \` unit by itself.
fn apcs(stream: &[u8], wrapped: bool) -> Vec<Apc> {
    let mut out = Vec::new();
    let mut at = 0;
    while at < stream.len() {
        let unit: Vec<u8>;
        if wrapped {
            assert!(stream[at..].starts_with(b"\x1bPtmux;"), "unwrapped bytes at {at}");
            let mut j = at + 7;
            let mut inner = Vec::new();
            loop {
                assert!(j < stream.len(), "unterminated tmux unit");
                if stream[j] == ESC {
                    if stream[j + 1] == ESC {
                        inner.push(ESC);
                        j += 2;
                        continue;
                    }
                    assert_eq!(stream[j + 1], b'\\', "a lone ESC inside a tmux unit");
                    j += 2;
                    break;
                }
                inner.push(stream[j]);
                j += 1;
            }
            unit = inner;
            at = j;
        } else {
            assert!(stream[at..].starts_with(b"\x1b_G"), "not a graphics command at {at}");
            let end = stream[at..].windows(2).position(|w| w == b"\x1b\\").expect("terminator") + at;
            unit = stream[at..end + 2].to_vec();
            at = end + 2;
        }
        assert!(unit.starts_with(b"\x1b_G") && unit.ends_with(b"\x1b\\"), "one APC per unit");
        let body = &unit[3..unit.len() - 2];
        assert!(!body.contains(&ESC), "ESC inside a command body");
        let semi = body.iter().position(|&c| c == b';');
        let (c, p) = match semi {
            Some(i) => (&body[..i], &body[i + 1..]),
            None => (body, &body[..0]),
        };
        out.push(Apc { control: String::from_utf8(c.to_vec()).unwrap(), payload: p.to_vec() });
    }
    out
}

fn key(control: &str, k: &str) -> Option<String> {
    control.split(',').find_map(|kv| kv.strip_prefix(&format!("{k}=")).map(|v| v.to_string()))
}

/// The canvas a direct transmit carries (a=t, o=z): chunks joined, base64,
/// inflate. Returns (apcs, canvas).
fn decode_direct(frame: &[u8], wrapped: bool) -> (Vec<Apc>, Vec<u8>) {
    let list = apcs(frame, wrapped);
    let first = &list[0];
    assert_eq!(key(&first.control, "a").as_deref(), Some("t"));
    assert_eq!(key(&first.control, "o").as_deref(), Some("z"));
    assert_eq!(key(&first.control, "f").as_deref(), Some("32"));
    let mut b64 = Vec::new();
    let mut i = 0;
    loop {
        let a = &list[i];
        assert!(a.payload.len() <= 4096, "chunk of {} bytes", a.payload.len());
        let m = key(&a.control, "m").expect("m on every chunk");
        b64.extend_from_slice(&a.payload);
        i += 1;
        if m == "0" {
            break;
        }
        assert_eq!(m, "1");
        assert!(a.payload.len() == 4096, "a chunk before the last one is full: {}", a.payload.len());
    }
    assert!(list[1..i].iter().all(|a| a.control.split(',').all(|kv| kv.starts_with("m=") || kv.starts_with("q="))),
        "later chunks carry m and q only");
    let raw = base64::engine::general_purpose::STANDARD.decode(&b64).expect("base64");
    let mut z = flate2::read::ZlibDecoder::new(&raw[..]);
    let mut canvas = Vec::new();
    z.read_to_end(&mut canvas).expect("zlib");
    (list, canvas)
}

fn png_of(w: u32, h: u32, rgba: &[u8]) -> Vec<u8> {
    let im = image::RgbaImage::from_raw(w, h, rgba.to_vec()).expect("rgba size");
    let mut out = std::io::Cursor::new(Vec::new());
    im.write_to(&mut out, image::ImageFormat::Png).unwrap();
    out.into_inner()
}

/// A deterministic byte stream (xorshift) for random inputs.
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn bytes(&mut self, n: usize) -> Vec<u8> {
        (0..n).map(|_| self.next() as u8).collect()
    }
}

fn crc32(data: &[u8]) -> u32 {
    let mut c = 0xffff_ffffu32;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { 0xedb8_8320 ^ (c >> 1) } else { c >> 1 };
        }
    }
    !c
}

// ------------------------------------------------------------------ kinds

#[test]
fn the_image_kinds_are_supported() {
    for k in 1280..=1289u32 {
        assert_eq!(jupynvim::jnv_kind_supported(k), 1, "jnv_kind_supported({k})");
    }
    assert_eq!(jupynvim::jnv_kind_supported(1279), 0);
    assert_eq!(jupynvim::jnv_kind_supported(1290), 0);
    assert_eq!(jupynvim::runtime::abi::KIND_FONT_DIR, 1289);
    assert_eq!((jupynvim::runtime::abi::KIND_IMAGE_SHM_STAT, jupynvim::runtime::abi::KIND_DISPLAY_SCALE), (1287, 1288));
    assert_eq!(
        (jupynvim::runtime::abi::KIND_IMAGE_PROBE, jupynvim::runtime::abi::KIND_IMAGE_PREPARE, jupynvim::runtime::abi::KIND_IMAGE_UNLINK),
        (PROBE, PREPARE, UNLINK)
    );
    assert_eq!(
        (jupynvim::runtime::abi::KIND_IMAGE_QUERY, jupynvim::runtime::abi::KIND_TMUX_WRAP, jupynvim::runtime::abi::KIND_TTY_SIZE),
        (QUERY, TMUX_WRAP, TTY_SIZE)
    );
    assert_eq!(jupynvim::runtime::abi::KIND_B64_ENCODE, B64_ENCODE);
    // the image kinds came with 1.2 in their own tree; merged after the output builder (1.2), the frame
    // reader (1.3) and the web engine (1.4), they are 1.5
    assert_eq!(jupynvim::runtime::abi::ABI_MINOR, 5);
}

// ------------------------------------------------------------------ probe

#[test]
fn probe_reads_every_format() {
    // (file, format code, animated, w, h, frames, loops)
    let table: &[(&str, u8, bool, u32, u32, u32, u32)] = &[
        ("plot.png", 1, false, 640, 480, 1, 1),
        ("wide.png", 1, false, 1200, 300, 1, 1),
        ("tall.png", 1, false, 300, 1200, 1, 1),
        ("alpha.png", 1, false, 200, 120, 1, 1),
        ("gray16.png", 1, false, 64, 32, 1, 1),
        ("pal.png", 1, false, 48, 36, 1, 1),
        ("photo.jpg", 2, false, 240, 320, 1, 1),
        ("anim.gif", 3, true, 480, 320, 16, 0),
        ("once.gif", 3, true, 120, 80, 4, 1),
        ("still.webp", 4, false, 160, 120, 1, 1),
        ("anim.webp", 4, true, 160, 120, 8, 0),
        ("apng.png", 1, true, 120, 80, 6, 0),
        ("bmp24.bmp", 5, false, 100, 60, 1, 1),
    ];
    for &(name, format, animated, w, h, frames, loops) in table {
        let src = fixture(name);
        let p = probe(&src);
        assert_eq!(
            (p.format, p.animated, p.need_async, p.w, p.h, p.frames, p.loops),
            (format, animated, false, w, h, frames, loops),
            "{name}"
        );
        assert_eq!(p.hash, xxhash_rust::xxh3::xxh3_64(&src), "{name}: hash of the bytes as given");
        // the same through jnv_call (bounded work)
        let q = parse_probe(&bounded(PROBE, &probe_req(&src, 0, SNIFF)).unwrap());
        assert_eq!(p, q, "{name}: call and worker agree");
    }
}

#[test]
fn finite_loop_counts_are_the_number_of_plays() {
    // GIF: a looping extension of n repeats n times after the first play, as browsers play it
    let gif = fixture("anim.gif");
    let at = gif.windows(11).position(|w| w == b"NETSCAPE2.0").expect("NETSCAPE block");
    for (n, want) in [(0u16, 0u32), (1, 2), (2, 3), (9, 10)] {
        let mut g = gif.clone();
        // after the 11 byte identifier: sub-block size 3, id 1, then the count
        g[at + 11 + 2..at + 11 + 4].copy_from_slice(&n.to_le_bytes());
        assert_eq!(probe(&g).loops, want, "GIF count {n}");
    }
    // APNG: acTL holds the number of plays, 0 for forever
    let png = fixture("apng.png");
    let at = png.windows(4).position(|w| w == b"acTL").unwrap();
    for n in [0u32, 1, 3] {
        let mut p = png.clone();
        p[at + 8..at + 12].copy_from_slice(&n.to_be_bytes());
        assert_eq!(probe(&p).loops, n, "APNG plays {n}");
    }
    // animated WebP: the ANIM chunk's loop count
    let webp = fixture("anim.webp");
    let at = webp.windows(4).position(|w| w == b"ANIM").unwrap();
    for n in [0u16, 1, 4] {
        let mut w = webp.clone();
        w[at + 8 + 4..at + 8 + 6].copy_from_slice(&n.to_le_bytes());
        assert_eq!(probe(&w).loops, n as u32, "WebP loop count {n}");
    }
}

#[test]
fn probe_applies_the_exif_orientation_to_the_size() {
    // photo.jpg is stored 320x240 with orientation 6 (rotate a quarter turn)
    let p = probe(&fixture("photo.jpg"));
    assert_eq!((p.w, p.h), (240, 320));
    let g = {
        let src = fixture("photo.jpg");
        let (g, canvas) = canvas_of(&src, &Prep::natural(240, 320));
        // the marker drawn at the top left (10..70, 10..50) of the stored
        // picture is at the top right of the displayed one: x in 189..229
        assert!(px(&canvas, 240, 209, 40).iter().take(3).all(|&c| c >= 240), "{:?}", px(&canvas, 240, 209, 40));
        assert!(!px(&canvas, 240, 30, 40).iter().take(3).all(|&c| c >= 240), "the marker is not at the left");
        g
    };
    assert_eq!(g.kind, 0);
}

#[test]
fn probe_sniffs_the_format_and_hashes_what_it_was_given() {
    let src = fixture("plot.png");
    // a wrong mime code does not beat the magic bytes
    let p = parse_probe(&job(PROBE, &probe_req(&src, 1, 2)).unwrap());
    assert_eq!(p.format, 1);
    // base64 text of the file (with newlines) probes like the file; the hash is of the text
    let b64 = base64::engine::general_purpose::STANDARD.encode(&src);
    let mut text = Vec::new();
    for (i, c) in b64.as_bytes().chunks(76).enumerate() {
        if i > 0 {
            text.extend_from_slice(if i % 2 == 0 { b"\n" } else { b"\r\n" });
        }
        text.extend_from_slice(c);
    }
    text.push(b'\n');
    for enc in [0u8, 2] {
        let q = parse_probe(&job(PROBE, &probe_req(&text, enc, SNIFF)).unwrap());
        assert_eq!((q.format, q.w, q.h), (1, 640, 480), "enc {enc}");
        assert_eq!(q.hash, xxhash_rust::xxh3::xxh3_64(&text), "enc {enc}");
    }
    // forcing raw on base64 text finds no image
    assert!(job(PROBE, &probe_req(&text, 1, SNIFF)).is_err());
}

/// The box the backend's open announces for an image (`imghead`: a raster's
/// header, an SVG's root) is the box PROBE gives, for every image of the
/// fixtures, the forms the open's tests make, and an SVG of each unit by
/// width and height, viewBox only, both and neither; where `svg_size` gives
/// none, the open sends the image as it is.
#[test]
fn stand_in_box_equals_probe() {
    let b64 = base64::engine::general_purpose::STANDARD;
    // a lossy WebP 24 x 16 and the same with EXIF orientation 6 (Pillow)
    let lossy = b64.decode("UklGRmoAAABXRUJQVlA4IF4AAADQAwCdASoYABAAPrVInkmnJCKhMAgA4BaJYgC7LoAEgA2QAXwyDAAA/uNtJ/Id71WzPAGwyurkiTD5+koEP+EiOH1Bjp9Da0R/+Iek1oQ7l9+UXru07/SX8D+uQAAA").unwrap();
    let exif = b64.decode("UklGRp4AAABXRUJQVlA4WAoAAAAIAAAAFwAADwAAVlA4IF4AAADQAwCdASoYABAAPrVInkmnJCKhMAgA4BaJYgC7LoAEgA2QAXwyDAAA/uNtJ/Id71WzPAGwyurkiTD5+koEP+EiOH1Bjp9Da0R/+Iek1oQ7l9+UXru07/SX8D+uQAAARVhJRhoAAABNTQAqAAAACAABARIAAwAAAAEABgAAAAAAAA==").unwrap();
    // photo.jpg (orientation 6) with its Exif APP1 grown by 40 KB
    let big_app1 = {
        let jpg = fixture("photo.jpg");
        let mut at = 2;
        loop {
            let len = u16::from_be_bytes([jpg[at + 2], jpg[at + 3]]) as usize;
            if jpg[at + 1] == 0xe1 && jpg[at + 4..].starts_with(b"Exif\0\0") {
                let mut out = jpg[..at + 2].to_vec();
                out.extend_from_slice(&((len + 40 * 1024) as u16).to_be_bytes());
                out.extend_from_slice(&jpg[at + 4..at + 2 + len]);
                out.extend(std::iter::repeat_n(0u8, 40 * 1024));
                out.extend_from_slice(&jpg[at + 2 + len..]);
                break out;
            }
            at += 2 + len;
        }
    };
    let mut rasters: Vec<(String, Vec<u8>)> = vec![("lossy webp".into(), lossy), ("exif webp".into(), exif), ("big APP1 jpeg".into(), big_app1)];
    let mut svgs: Vec<(String, Vec<u8>)> = Vec::new();
    let dir = format!("{}/../../tests/fixtures/images", env!("CARGO_MANIFEST_DIR"));
    let mut names: Vec<String> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().to_string()).collect();
    names.sort();
    for n in names {
        match n.rsplit('.').next().unwrap() {
            "png" | "jpg" | "gif" | "webp" | "bmp" => rasters.push((n.clone(), fixture(&n))),
            "svg" => svgs.push((n.clone(), fixture(&n))),
            _ => {}
        }
    }
    assert!(rasters.len() >= 20, "{} rasters", rasters.len());
    for (name, src) in &rasters {
        let p = probe(src);
        let format = imghead::sniff(src).unwrap_or_else(|| panic!("{name}: no format"));
        let i = imghead::header(src, format).unwrap_or_else(|e| panic!("{name}: {e:?}"));
        assert_eq!((format, i.w, i.h), (p.format, p.w, p.h), "{name}");
    }
    // the SVG matrix: each unit by width and height, viewBox only, both, neither
    let ns = "xmlns=\"http://www.w3.org/2000/svg\"";
    let body = "<rect width=\"10\" height=\"10\" fill=\"red\"/></svg>";
    for unit in ["", "px", "pt", "pc", "mm", "cm", "in", "%", "em", "ex"] {
        for (w, h) in [("37.3", "12"), ("2", "0.75"), ("150.5", "10.5")] {
            for vb in ["", " viewBox=\"0 0 300 120\"", " viewBox=\"-5,4.5,62.5,50\""] {
                svgs.push((format!("w h {unit}{vb}"), format!("<svg {ns} width=\"{w}{unit}\" height=\"{h}{unit}\"{vb}>{body}").into_bytes()));
                svgs.push((format!("w {unit}{vb}"), format!("<svg {ns} width=\"{w}{unit}\"{vb}>{body}").into_bytes()));
                svgs.push((format!("h {unit}{vb}"), format!("<svg {ns} height=\"{h}{unit}\"{vb}>{body}").into_bytes()));
            }
        }
    }
    for (name, text, want) in [
        ("viewBox only", format!("<svg {ns} viewBox=\"0 0 640 480\">{body}"), Some((640, 480))),
        ("viewBox with commas", format!("<svg {ns} viewBox=\"0,0,640.4,480.6\">{body}"), Some((640, 481))),
        ("neither", format!("<svg {ns}>{body}"), None),
        ("no xmlns", format!("<svg width=\"30\" height=\"20\">{body}"), Some((30, 20))),
        ("another default namespace", format!("<svg xmlns=\"urn:x\" width=\"30\" height=\"20\">{body}"), None),
        ("prefixed root", "<ns0:svg xmlns:ns0=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"20\"><ns0:rect width=\"30\" height=\"20\"/></ns0:svg>".to_string(), Some((30, 20))),
        ("unbound prefix", "<ns0:svg width=\"30\" height=\"20\"/>".to_string(), None),
        ("declaration, doctype, comment", format!("<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"no\"?>\n<!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\"\n  \"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd\">\n<!-- Generated -->\n<svg {ns} width=\"62pt\" height=\"116pt\" viewBox=\"0.00 0.00 62.00 116.00\">{body}"), Some((83, 155))),
        ("white space before the declaration", format!("\n <?xml version=\"1.0\"?><svg {ns} width=\"30\" height=\"20\">{body}"), None),
        ("a byte order mark", format!("\u{feff}<svg {ns} width=\"30\" height=\"20\">{body}"), Some((30, 20))),
        ("an internal subset", format!("<!DOCTYPE svg [<!ENTITY w \"30\">]><svg {ns} width=\"&w;\" height=\"20\">{body}"), None),
        ("an exponent and a sign", format!("<svg {ns} width=\"3e1\" height=\"+2E1px\">{body}"), Some((30, 20))),
        ("a space before the number", format!("<svg {ns} width=\" 30\" height=\"\n20\">{body}"), Some((30, 20))),
        ("a space after the number", format!("<svg {ns} width=\"30 \" height=\"20\" viewBox=\"0 0 60 40\">{body}"), None),
        ("a single quote", format!("<svg {ns} width='30' height='20'>{body}"), Some((30, 20))),
        ("a style naming the size", format!("<svg {ns} width=\"30\" height=\"20\" style=\"width: 90px\">{body}"), None),
        ("a zero side", format!("<svg {ns} width=\"0\" height=\"20\">{body}"), None),
        ("a huge side", format!("<svg {ns} width=\"2e6\" height=\"20\">{body}"), None),
        ("a negative viewBox", format!("<svg {ns} viewBox=\"0 0 -10 20\">{body}"), None),
    ] {
        assert_eq!(imghead::svg_size(text.as_bytes()), want, "{name}");
        svgs.push((name.to_string(), text.into_bytes()));
    }
    let mut boxed = 0;
    for (name, src) in &svgs {
        let Some((w, h)) = imghead::svg_size(src) else { continue };
        boxed += 1;
        let p = job(PROBE, &probe_req(src, 0, SVG))
            .map(|o| parse_probe(&o))
            .unwrap_or_else(|e| panic!("{name}: svg_size gives {w} x {h}, PROBE fails: {e}"));
        assert_eq!((p.format, w, h), (6, p.w, p.h), "{name}: {}", String::from_utf8_lossy(&src[..src.len().min(160)]));
    }
    // the matrix holds boxes: every unit but %, em and ex by width and height, with viewBox or not
    assert!(boxed >= 7 * 3 * 3 + 7 * 3 * 4, "{boxed} SVGs with a box of {}", svgs.len());
}

#[test]
fn an_svg_root_with_a_prefix_is_an_svg_with_no_mime_given() {
    // what xml.etree.ElementTree writes unless a namespace was registered
    let et = b"<ns0:svg xmlns:ns0=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"20\"><ns0:rect width=\"30\" height=\"20\"/></ns0:svg>";
    let p = parse_probe(&job(PROBE, &probe_req(et, 0, SNIFF)).unwrap());
    assert_eq!((p.format, p.w, p.h), (6, 30, 20));
    let short = b"<svg:svg/>";
    assert!(jupynvim::image::probe::is_svg_text(short));
    // another root, or a name that only ends alike, is no SVG
    for other in [&b"<ns0:svgx/>"[..], b"<ns0:html/>", b"<:svg/>", b"<a b:svg/>"] {
        assert!(!jupynvim::image::probe::is_svg_text(other), "{}", String::from_utf8_lossy(other));
    }
}

#[test]
fn a_compressed_svg_is_refused_in_words_a_user_can_read() {
    let mut z = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::new(6));
    use std::io::Write;
    z.write_all(&fixture("shapes.svg")).unwrap();
    let gz = z.finish().unwrap();
    assert_eq!(job(PROBE, &probe_req(&gz, 1, 6)).unwrap_err(), "could not read the SVG: compressed SVG files are not supported");
}

/// What a zlib stream holds.
fn inflated(z: &[u8]) -> Vec<u8> {
    let mut back = Vec::new();
    std::io::Read::read_to_end(&mut flate2::read::ZlibDecoder::new(z), &mut back).unwrap();
    back
}

#[test]
fn the_largest_canvases_are_compressed_at_the_fastest_level() {
    use jupynvim::image::encode::{zlib, FAST_ZLIB_BYTES};
    // the second byte of a zlib stream says which kind of level made it
    let level = |n: usize| zlib(&vec![7u8; n], None).ok().unwrap()[1];
    assert_eq!(level(FAST_ZLIB_BYTES), 0x9c, "the default level up to the limit");
    assert_eq!(level(FAST_ZLIB_BYTES + 1), 0x01, "the fastest past it");
    let raw: Vec<u8> = (0..FAST_ZLIB_BYTES + 4096).map(|i| (i >> 8) as u8).collect();
    assert!(inflated(&zlib(&raw, None).ok().unwrap()) == raw, "the stream reads back");
}

#[test]
fn a_transmit_that_falls_behind_sends_the_rest_as_it_is() {
    use jupynvim::image::encode::{zlib_while, ZLIB_PIECE};
    // pixels that compress to nothing, so what the stream holds says where compressing stopped
    let pieces = 8;
    let raw = vec![7u8; pieces * ZLIB_PIECE + 100];
    for late in 0..=pieces {
        let mut asked = Vec::new();
        let z = zlib_while(&raw, |done| {
            asked.push(done);
            done >= late * ZLIB_PIECE
        })
        .ok()
        .unwrap();
        assert!(inflated(&z) == raw, "behind from piece {late}: the stream reads back");
        let stored = raw.len() - late * ZLIB_PIECE;
        assert!(z.len() >= stored, "behind from piece {late}: {} bytes, {stored} of them stored", z.len());
        assert!(z.len() < stored + stored / 100 + ZLIB_PIECE / 64, "behind from piece {late}: {} bytes, {stored} of them stored", z.len());
        assert_eq!(*asked.last().unwrap(), late * ZLIB_PIECE, "no more looks at the clock once behind");
    }
    // never behind: the whole of it shrinks
    assert!(zlib_while(&raw, |_| false).ok().unwrap().len() < raw.len() / 100);
}

#[test]
fn the_clock_is_looked_at_often_enough_for_the_last_piece_to_be_short() {
    use jupynvim::image::encode::{zlib_while, ZLIB_PIECE};
    // the piece compressed after the last look that found time left is what the answer can be late by:
    // a look every 64 KiB at most, each a few milliseconds even for noise on a busy machine
    const { assert!(ZLIB_PIECE <= 1 << 16, "a piece of more than 64 KiB") };
    let raw = vec![7u8; 4 << 20];
    let mut looks = 0;
    let z = zlib_while(&raw, |_| {
        looks += 1;
        false
    })
    .ok()
    .unwrap();
    assert!(inflated(&z) == raw);
    assert!(looks >= raw.len() / (1 << 16), "{looks} looks at the clock for {} bytes", raw.len());
}

#[test]
fn the_clock_of_a_transmit_is_the_answer_it_owes() {
    use jupynvim::image::encode::zlib;
    use std::time::{Duration, Instant};
    let raw = vec![7u8; 8 << 20];
    // due now: nothing is compressed; due in a minute: all of it is, and a picture with no clock too
    assert!(zlib(&raw, Some(Instant::now())).ok().unwrap().len() > raw.len());
    assert!(zlib(&raw, Some(Instant::now() + Duration::from_secs(60))).ok().unwrap().len() < raw.len() / 100);
    assert!(zlib(&raw, None).ok().unwrap().len() < raw.len() / 100);
}

#[test]
fn compressing_stops_early_enough_for_the_rest_to_be_stored_in_time() {
    use jupynvim::image::encode::stop_at;
    use std::time::{Duration, Instant};
    // an answer due `by` leaves 4 ns a byte of canvas for what stored blocks, base64 and the chunks
    // take after the compressing: no clock, a table
    let by = Instant::now() + Duration::from_secs(3600);
    for (len, room_ns) in [(0usize, 0u64), (1, 4), (1 << 20, 4 << 20), (64 << 20, 4 << 26), (1 << 30, 4 << 30)] {
        assert_eq!(stop_at(by, len), by - Duration::from_nanos(room_ns), "{len} bytes");
    }
    // room that goes back further than the clock counts is long past: stop at once (an Instant of Linux or
    // macOS holds signed seconds, so this is the plain subtraction there; where one cannot go back, the
    // fallback arm of stop_at says the same)
    assert!(stop_at(by, usize::MAX) <= Instant::now(), "more room than there is clock, though the answer is an hour away");
}

#[test]
fn a_canvas_due_when_its_room_is_up_is_all_stored() {
    use jupynvim::image::encode::zlib;
    use std::time::{Duration, Instant};
    // due exactly one canvas-worth of room from now: compressing may not begin, whatever the machine does,
    // since the stored copy of all of it already takes what is left. Pixels that would shrink to nothing,
    // so that what the stream holds says where compressing stopped.
    let raw = vec![7u8; 16 << 20];
    let z = zlib(&raw, Some(Instant::now() + Duration::from_nanos(raw.len() as u64 * 4))).ok().unwrap();
    assert!(inflated(&z) == raw, "the stream reads back");
    assert!(z.len() > raw.len(), "{} bytes for {}: some of it was compressed", z.len(), raw.len());
    assert!(z.len() < raw.len() + raw.len() / 1000 + 64, "{} bytes for {}: more than stored blocks take", z.len(), raw.len());
    // a minute later it is all compressed
    let z = zlib(&raw, Some(Instant::now() + Duration::from_secs(60) + Duration::from_nanos(raw.len() as u64 * 4))).ok().unwrap();
    assert!(z.len() < raw.len() / 100);
}

// -------------------------------------------------------------------- fit

mod fit_table {
    use jupynvim::image::fit::{fit, Fit};

    fn f(px: (u32, u32), meta: (Option<u32>, Option<u32>), max_cols: u32, cell: (u32, u32)) -> (u32, u32, u32, u32) {
        fr(px, meta, max_cols, None, cell)
    }

    fn fr(px: (u32, u32), meta: (Option<u32>, Option<u32>), max_cols: u32, max_rows: Option<u32>, cell: (u32, u32)) -> (u32, u32, u32, u32) {
        let Fit { disp_w, disp_h, cols, rows } = fit(px.0, px.1, meta.0, meta.1, max_cols, max_rows, cell.0, cell.1);
        (disp_w, disp_h, cols, rows)
    }

    #[test]
    fn the_fit_table() {
        // no metadata: the image's pixels
        assert_eq!(f((640, 480), (None, None), 100, (10, 20)), (640, 480, 64, 24));
        // metadata width only: the height follows the aspect ratio
        assert_eq!(f((640, 480), (Some(320), None), 100, (10, 20)), (320, 240, 32, 12));
        // metadata height only
        assert_eq!(f((640, 480), (None, Some(100)), 100, (10, 20)), (133, 100, 14, 5));
        // both
        assert_eq!(f((640, 480), (Some(400), Some(300)), 100, (10, 20)), (400, 300, 40, 15));
        // wider than the window: scaled down to max_cols cells
        assert_eq!(f((2000, 500), (None, None), 100, (10, 20)), (1000, 250, 100, 13));
        // over 297 rows: 100x5000 at cell 10x10 is cut to 2970 px tall
        assert_eq!(f((100, 5000), (None, None), 100, (10, 10)), (59, 2970, 6, 297));
        // over 297 columns even when the window allows more
        assert_eq!(f((5000, 100), (None, None), 500, (10, 20)), (2970, 59, 297, 3));
        // 1 px and a sliver that rounds to 0 px
        assert_eq!(f((1, 1), (None, None), 100, (10, 20)), (1, 1, 1, 1));
        assert_eq!(f((5000, 1), (None, None), 10, (10, 20)), (100, 1, 10, 1));
        // metadata larger than the pixels: drawn at the metadata size (never above it)
        assert_eq!(f((100, 50), (Some(200), Some(100)), 100, (10, 20)), (200, 100, 20, 5));
        // a window of one column
        assert_eq!(f((640, 480), (None, None), 1, (10, 20)), (10, 8, 1, 1));
    }

    #[test]
    fn the_rows_cap_of_the_fit_table() {
        // image_rows = 10 rows of 20 px: 200 px tall, the width follows
        assert_eq!(fr((640, 480), (None, None), 100, Some(10), (10, 20)), (267, 200, 27, 10));
        // a cap the image stays under changes nothing
        assert_eq!(fr((640, 480), (None, None), 100, Some(100), (10, 20)), (640, 480, 64, 24));
        assert_eq!(fr((640, 480), (None, None), 100, None, (10, 20)), (640, 480, 64, 24));
        // the columns cap and the rows cap together: the tighter one decides
        assert_eq!(fr((2000, 500), (None, None), 50, Some(5), (10, 20)), (400, 100, 40, 5));
        assert_eq!(fr((2000, 500), (None, None), 20, Some(50), (10, 20)), (200, 50, 20, 3));
        // 0 rows is one row; more than 297 is 297 (the diacritic table)
        assert_eq!(fr((640, 480), (None, None), 100, Some(0), (10, 20)), (27, 20, 3, 1));
        assert_eq!(fr((100, 5000), (None, None), 100, Some(1000), (10, 10)), (59, 2970, 6, 297));
        // the metadata size is capped the same way
        assert_eq!(fr((640, 480), (Some(400), Some(300)), 100, Some(5), (10, 20)), (133, 100, 14, 5));
    }

    #[test]
    fn the_canvas_always_holds_the_image() {
        for (w, h) in [(1u32, 1u32), (7, 3), (640, 480), (1200, 300), (300, 1200), (4000, 3000), (3, 9000)] {
            for cell in [(1u32, 1u32), (8, 16), (10, 20), (13, 27)] {
                for mc in [1u32, 10, 80, 300] {
                    let r = fit(w, h, None, None, mc, None, cell.0, cell.1);
                    assert!(r.disp_w >= 1 && r.disp_h >= 1);
                    assert!(r.cols * cell.0 >= r.disp_w && (r.cols - 1) * cell.0 < r.disp_w);
                    assert!(r.rows * cell.1 >= r.disp_h && (r.rows - 1) * cell.1 < r.disp_h);
                    assert!(r.cols <= 297 && r.rows <= 297 && r.cols <= mc.max(1));
                }
            }
        }
    }
}

// ----------------------------------------------------------------- decode

#[test]
fn every_fixture_decodes_to_its_known_pixels() {
    // (file, [(x, y, rgba, tolerance)]) from Pillow (gray16: 257 * v maps to v)
    type Known = (&'static str, Vec<(usize, usize, [u8; 4], i32)>);
    let table: Vec<Known> = vec![
        ("plot.png", vec![(0, 0, [255, 255, 255, 255], 0), (100, 200, [253, 253, 254, 255], 0)]),
        ("wide.png", vec![(0, 0, [0, 90, 255, 255], 0), (600, 150, [255, 255, 255, 255], 0), (30, 30, [5, 90, 250, 255], 0)]),
        ("tall.png", vec![(0, 0, [255, 0, 120, 255], 0), (150, 1000, [43, 212, 120, 255], 0), (150, 300, [0, 0, 0, 255], 0)]),
        (
            "alpha.png",
            vec![
                (0, 0, [0, 0, 0, 0], 0),
                (199, 119, [0, 0, 0, 0], 0),
                (100, 60, [11, 201, 11, 90], 0),
                (100, 10, [220, 30, 30, 255], 0),
            ],
        ),
        ("gray16.png", vec![(0, 0, [0, 0, 0, 255], 0), (5, 2, [13, 13, 13, 255], 0), (63, 31, [187, 187, 187, 255], 0)]),
        (
            "pal.png",
            vec![(0, 0, [0, 0, 0, 0], 0), (10, 10, [220, 40, 40, 255], 0), (30, 25, [40, 80, 220, 255], 0)],
        ),
        ("photo.jpg", vec![(209, 40, [250, 250, 250, 255], 8), (30, 40, [203, 25, 101, 255], 14)]),
        ("anim.gif", vec![(0, 0, [0, 60, 255, 255], 0), (240, 160, [127, 60, 128, 255], 0)]),
        ("bmp24.bmp", vec![(0, 0, [0, 80, 255, 255], 0), (20, 20, [255, 255, 0, 255], 0), (70, 40, [0, 0, 0, 255], 0)]),
        ("still.webp", vec![(0, 0, [0, 120, 200, 255], 0), (80, 60, [255, 255, 255, 255], 0), (10, 10, [0, 0, 0, 255], 0)]),
        ("anim.webp", vec![(0, 0, [0, 60, 255, 255], 0)]),
        ("apng.png", vec![(0, 0, [0, 60, 255, 255], 0)]),
    ];
    for (name, pts) in table {
        let src = fixture(name);
        let p = probe(&src);
        let prep = Prep::natural(p.w, p.h);
        let (g, canvas) = canvas_of(&src, &prep);
        assert_eq!((g.kind, g.nframes), (0, 1), "{name}");
        for (x, y, want, tol) in pts {
            let got = px(&canvas, p.w as usize, x, y);
            assert!(near(got, want, tol), "{name} ({x},{y}): got {got:?}, want {want:?}");
        }
    }
}

#[test]
fn at_one_to_one_the_canvas_is_the_decoded_image_exactly() {
    for name in ["plot.png", "alpha.png", "wide.png", "pal.png", "bmp24.bmp", "still.webp"] {
        let src = fixture(name);
        let (w, h, want) = fixture_rgba(name);
        let (_, canvas) = canvas_of(&src, &Prep::natural(w, h));
        assert!(canvas == want, "{name}: the canvas differs from the decoded pixels at 1:1");
    }
}

#[test]
fn the_canvas_is_padded_with_transparent_pixels() {
    let src = fixture("alpha.png"); // 200x120
    let mut p = Prep::natural(200, 120);
    p.cell_w = 8;
    p.cell_h = 16;
    p.cols = 25; // 200 px
    p.rows = 8; // 128 px
    let (g, canvas) = canvas_of(&src, &p);
    assert_eq!(g.kind, 0);
    let (_, _, want) = fixture_rgba("alpha.png");
    for y in 0..120 {
        assert_eq!(&canvas[y * 200 * 4..(y + 1) * 200 * 4], &want[y * 200 * 4..(y + 1) * 200 * 4], "row {y}");
    }
    assert!(canvas[120 * 200 * 4..].iter().all(|&b| b == 0), "rows below the image are transparent");
    // an image that does not fill the cells in width
    let mut p = Prep::natural(100, 60);
    p.cell_w = 8;
    p.cell_h = 16;
    p.cols = 13; // 104 px
    p.rows = 4; // 64 px
    p.disp_w = 100;
    p.disp_h = 60;
    let (_, canvas) = canvas_of(&src, &p);
    for y in 0..64 {
        for x in 100..104 {
            assert_eq!(px(&canvas, 104, x, y), [0, 0, 0, 0], "padding ({x},{y})");
        }
    }
    for x in 0..104 {
        assert_eq!(px(&canvas, 104, x, 62), [0, 0, 0, 0]);
    }
}

// ----------------------------------------------------------------- resize

#[test]
fn resize_matches_the_pillow_references() {
    // (file, reference file, w, h, expected SSIM floor)
    let cases = [
        ("plot.png", "ref_plot_320x240.png", 320u32, 240u32),
        ("plot.png", "ref_plot_639x479.png", 639, 479),
        ("wide.png", "ref_wide_600x150.png", 600, 150),
        ("tall.png", "ref_tall_150x600.png", 150, 600),
        ("alpha.png", "ref_alpha_100x60.png", 100, 60),
        ("photo.jpg", "ref_photo_120x160.png", 120, 160),
        ("anim.gif", "ref_anim_240x160.png", 240, 160),
        ("bmp24.bmp", "ref_bmp24_50x30.png", 50, 30),
        ("still.webp", "ref_still_80x60.png", 80, 60),
        ("pal.png", "ref_pal_32x24.png", 32, 24),
    ];
    for (name, refname, w, h) in cases {
        let src = fixture(name);
        let mut p = Prep::natural(w, h);
        p.disp_w = w;
        p.disp_h = h;
        let (_, canvas) = canvas_of(&src, &p);
        let (rw, rh, want) = fixture_rgba(refname);
        assert_eq!((rw, rh), (w, h), "{refname}");
        let s = ssim_rgba(&canvas, &want, w as usize, h as usize);
        assert!(s >= 0.97, "{name} -> {w}x{h}: SSIM {s:.4} against {refname}");
        eprintln!("ssim {name} {w}x{h} = {s:.4}");
    }
}

#[test]
fn resizing_blends_on_premultiplied_alpha() {
    // 63 wide: the left 33 columns opaque red, the rest clear black. Where the
    // shrunk picture is half clear its color is still red; blending straight
    // alpha would darken it (red 255 * 0.5 over black).
    let (w, h) = (63usize, 8usize);
    let mut rgba = Vec::new();
    for _ in 0..h {
        for x in 0..w {
            rgba.extend_from_slice(if x < 33 { &[255, 0, 0, 255] } else { &[0, 0, 0, 0] });
        }
    }
    let src = png_of(w as u32, h as u32, &rgba);
    let (_, canvas) = canvas_of(&src, &Prep::natural(30, 4));
    let mut mixed = 0;
    for x in 0..30 {
        let p = px(&canvas, 30, x, 1);
        if p[3] > 8 && p[3] < 247 {
            mixed += 1;
            assert!(p[0] >= 250 && p[1] <= 3 && p[2] <= 3, "x {x}: {p:?} lost the color of the opaque part");
        }
    }
    assert!(mixed >= 1, "the edge pixel is half clear");
}

#[test]
fn resizing_keeps_straight_alpha() {
    // a half transparent solid colour stays the same colour at every size
    let rgba: Vec<u8> = (0..64 * 64).flat_map(|_| [200u8, 40, 10, 128]).collect();
    let src = png_of(64, 64, &rgba);
    for (w, h) in [(32u32, 32u32), (20, 45), (63, 7)] {
        let (_, canvas) = canvas_of(&src, &Prep::natural(w, h));
        for y in 0..h as usize {
            for x in 0..w as usize {
                let p = px(&canvas, w as usize, x, y);
                assert!(near(p, [200, 40, 10, 128], 2), "{w}x{h} ({x},{y}): {p:?}");
            }
        }
    }
}

// ----------------------------------------------------------------- shm

#[test]
fn shared_memory_round_trip() {
    let src = fixture("plot.png");
    let p = Prep::natural(640, 480);
    let g = prepare(&src, &p);
    assert_eq!((g.kind, g.nframes, g.loops), (0, 1, 1));
    assert_eq!(g.names.len(), 1);
    let name = &g.names[0];
    assert!(name.starts_with("/jnv") && name.len() <= 31, "name {name}");
    assert_eq!(g.terminal_bytes, 640 * 480 * 4);
    // the escape: a=t, f=32, the size, t=s, S=<len>, the id, q=2, the base64 of the name
    let esc = apcs(&g.frames[0].1, false);
    assert_eq!(esc.len(), 2, "transmit and placement");
    let t = &esc[0];
    assert_eq!(key(&t.control, "a").as_deref(), Some("t"));
    assert_eq!(key(&t.control, "f").as_deref(), Some("32"));
    assert_eq!(key(&t.control, "s").as_deref(), Some("640"));
    assert_eq!(key(&t.control, "v").as_deref(), Some("480"));
    assert_eq!(key(&t.control, "t").as_deref(), Some("s"));
    assert_eq!(key(&t.control, "S").as_deref(), Some(&*(640 * 480 * 4).to_string()));
    assert_eq!(key(&t.control, "i").as_deref(), Some(&*0x00ab_cdefu32.to_string()));
    assert_eq!(key(&t.control, "q").as_deref(), Some("2"));
    assert_eq!(base64::engine::general_purpose::STANDARD.decode(&t.payload).unwrap(), name.as_bytes());
    assert!(g.frames[0].1.len() < 200, "a local transmit is under 200 bytes: {}", g.frames[0].1.len());
    // the virtual placement
    let pl = &esc[1];
    assert_eq!(pl.control, format!("a=p,U=1,i={},p=1,c=640,r=480,q=2", 0x00ab_cdefu32));
    // the object holds the canvas
    let (_, _, want) = fixture_rgba("plot.png");
    assert!(read_shm(name, want.len()) == want);
    // the first unlink removes it, the second finds nothing
    assert_eq!(unlink(&g.names), 1);
    assert!(!shm_exists(name));
    assert_eq!(unlink(&g.names), 0);
    assert_eq!(unlink(&[]), 0);
}

#[test]
fn shared_memory_names_are_unique_and_unlink_counts() {
    let src = fixture("bmp24.bmp");
    let mut names = Vec::new();
    for _ in 0..5 {
        let g = prepare(&src, &Prep::natural(100, 60));
        names.extend(g.names);
    }
    let mut sorted = names.clone();
    sorted.sort();
    sorted.dedup();
    assert_eq!(sorted.len(), 5);
    names.push("/jnv_never_made".to_string());
    // another program's object is not ours to remove
    let other = format!("/other{:x}", std::process::id());
    let c = std::ffi::CString::new(other.clone()).unwrap();
    unsafe {
        let fd = libc::shm_open(c.as_ptr(), libc::O_CREAT | libc::O_RDWR, 0o600);
        assert!(fd >= 0);
        libc::close(fd);
    }
    names.push(other.clone());
    names.push("/jnv/../x".to_string());
    assert_eq!(unlink(&names), 5, "five existed, one did not, the other program's object stays");
    assert!(shm_exists(&other), "the other program's object was removed");
    unsafe { libc::shm_unlink(c.as_ptr()) };
}

#[test]
fn a_failed_shared_memory_object_falls_back_to_direct() {
    let src = fixture("bmp24.bmp");
    jupynvim::image::shm::force_fail_on_this_thread(true);
    let g = prepare(&src, &Prep::natural(100, 60));
    jupynvim::image::shm::force_fail_on_this_thread(false);
    assert!(g.names.is_empty(), "no object was made");
    let (list, canvas) = decode_direct(&g.frames[0].1[..g.frames[0].1.len()], false);
    assert!(list.len() >= 2);
    let (_, _, want) = fixture_rgba("bmp24.bmp");
    assert!(canvas == want);
}

#[test]
fn query_makes_a_three_byte_object_and_its_escape() {
    let mut req = 77u32.to_le_bytes().to_vec();
    req.push(0);
    let out = bounded(QUERY, &req).unwrap();
    let nl = out[0] as usize;
    let name = String::from_utf8(out[1..1 + nl].to_vec()).unwrap();
    assert!(name.starts_with("/jnv") && name.len() <= 31, "{name}");
    let esc = apcs(&out[1 + nl..], false);
    assert_eq!(esc.len(), 1);
    assert_eq!(esc[0].control, "a=q,i=77,s=1,v=1,f=24,t=s");
    assert_eq!(base64::engine::general_purpose::STANDARD.decode(&esc[0].payload).unwrap(), name.as_bytes());
    assert_eq!(read_shm(&name, 3), vec![0, 0, 0]);
    assert_eq!(unlink(&[name]), 1);
    // wrapped for tmux
    req[4] = 1;
    let out = bounded(QUERY, &req).unwrap();
    let nl = out[0] as usize;
    let name = String::from_utf8(out[1..1 + nl].to_vec()).unwrap();
    let esc = apcs(&out[1 + nl..], true);
    assert_eq!(esc.len(), 1);
    assert_eq!(esc[0].control, "a=q,i=77,s=1,v=1,f=24,t=s");
    assert_eq!(unlink(&[name]), 1);
}

#[test]
fn query_with_medium_one_asks_the_direct_question_with_no_object() {
    // the direct question (the third step): a 1 x 1 RGB pixel in the escape itself, nothing made for the terminal
    // to read, so the name is empty
    let mut req = 78u32.to_le_bytes().to_vec();
    req.push(0);
    req.push(1);
    let out = bounded(QUERY, &req).unwrap();
    assert_eq!(out[0], 0, "no name: nothing was made");
    let esc = apcs(&out[1..], false);
    assert_eq!(esc.len(), 1);
    assert_eq!(esc[0].control, "a=q,i=78,s=1,v=1,f=24,t=d");
    assert_eq!(esc[0].payload, "AAAA".as_bytes().to_vec(), "three zero bytes, base64");
    assert!(!String::from_utf8_lossy(&out[1..]).contains("t=s") && !String::from_utf8_lossy(&out[1..]).contains("t=t"));
    // wrapped for tmux (bit 0)
    req[4] = 1;
    let out = bounded(QUERY, &req).unwrap();
    assert_eq!(out[0], 0);
    assert!(out[1..].starts_with(b"\x1bPtmux;"), "{:?}", String::from_utf8_lossy(&out[1..]));
    let esc = apcs(&out[1..], true);
    assert_eq!(esc.len(), 1);
    assert_eq!(esc[0].control, "a=q,i=78,s=1,v=1,f=24,t=d");
    assert_eq!(esc[0].payload, "AAAA".as_bytes().to_vec());
    // quiet (bit 1: q=2, an editor handed no APC answers)
    req[4] = 2;
    let out = bounded(QUERY, &req).unwrap();
    assert_eq!(out[0], 0);
    let esc = apcs(&out[1..], false);
    assert_eq!(esc.len(), 1);
    assert_eq!(esc[0].control, "a=q,i=78,s=1,v=1,f=24,t=d,q=2");
    // wrapped and quiet
    req[4] = 3;
    let out = bounded(QUERY, &req).unwrap();
    let esc = apcs(&out[1..], true);
    assert_eq!(esc[0].control, "a=q,i=78,s=1,v=1,f=24,t=d,q=2");
    // an unknown medium byte is still an error
    req.pop();
    req.push(3);
    let e = job(QUERY, &req).unwrap_err();
    assert!(e.contains("unknown medium 3"), "{e}");
}

#[test]
fn the_file_medium_draws_the_canvas_shared_memory_draws_in_every_format() {
    // the temporary file (medium 2) is the same canvas as the shared-memory object, byte for byte,
    // for each kind of source the engine reads (a still, a transparent one, a photograph, a bitmap,
    // WebP, an SVG that is drawn in a process of its own, the first frame of a GIF)
    for name in ["plot.png", "alpha.png", "photo.jpg", "bmp24.bmp", "still.webp", "shapes.svg", "anim.gif"] {
        let src = fixture(name);
        let p0 = probe(&src);
        let mut p = Prep::natural(p0.w.min(400), p0.h.min(300));
        let (cw, ch) = (p.canvas_w(), p.canvas_h());
        let (g, want) = canvas_of(&src, &p);
        assert!(g.frames[0].1.windows(3).any(|w| w == b"t=s"), "{name}: the shared-memory transmit");
        p.medium = 2;
        let f = prepare(&src, &p);
        assert_eq!((f.kind, f.nframes), (0, 1), "{name}");
        assert_eq!(f.names.len(), 1, "{name}: one file: {:?}", f.names);
        assert!(!f.names[0].starts_with("/jnv") && f.names[0].contains("tty-graphics-protocol-jnv"), "{name}: {}", f.names[0]);
        assert_eq!(f.terminal_bytes as usize, cw * ch * 4, "{name}: the terminal holds the canvas");
        let got = std::fs::read(&f.names[0]).unwrap();
        assert!(got.len() == want.len() && got == want, "{name}: the file's canvas differs from the shared-memory canvas");
        let esc = String::from_utf8_lossy(&f.frames[0].1).to_string();
        assert!(esc.contains("t=t") && !esc.contains("t=s") && !esc.contains("o=z") && !esc.contains(",S="), "{name}: {esc:?}");
        assert_eq!(unlink(&f.names), 1, "{name}");
        assert!(!std::path::Path::new(&f.names[0]).exists(), "{name}: the file is gone with its name");
    }
}

#[test]
fn a_prepare_takes_medium_two_and_no_other_than_zero_to_two() {
    let src = fixture("plot.png");
    let mut p = Prep::natural(64, 48);
    p.medium = 2;
    let g = prepare(&src, &p);
    assert_eq!(unlink(&g.names), 1);
    p.medium = 3;
    let e = job(PREPARE, &p.build(&src)).unwrap_err();
    assert!(e.contains("unknown medium 3"), "{e}");
}

// ----------------------------------------------------------------- direct

#[test]
fn direct_escapes_decode_back_to_the_canvas() {
    for name in ["plot.png", "alpha.png", "photo.jpg"] {
        let src = fixture(name);
        let p0 = probe(&src);
        let mut p = Prep::natural(p0.w, p0.h).direct();
        p.cell_w = 8;
        p.cell_h = 16;
        p.cols = p0.w.div_ceil(8) as u16;
        p.rows = p0.h.div_ceil(16) as u16;
        let g = prepare(&src, &p);
        assert!(g.names.is_empty());
        assert_eq!((g.kind, g.nframes), (0, 1));
        let (list, canvas) = decode_direct(&g.frames[0].1, false);
        let (cw, ch) = (p.canvas_w(), p.canvas_h());
        assert_eq!(canvas.len(), cw * ch * 4, "{name}");
        let first = &list[0];
        assert_eq!(key(&first.control, "s").as_deref(), Some(&*cw.to_string()));
        assert_eq!(key(&first.control, "v").as_deref(), Some(&*ch.to_string()));
        assert_eq!(key(&first.control, "i").as_deref(), Some(&*0x00ab_cdefu32.to_string()));
        assert_eq!(key(&first.control, "q").as_deref(), Some("2"));
        assert!(key(&first.control, "t").is_none());
        // last command is the placement
        let last = list.last().unwrap();
        assert_eq!(last.control, format!("a=p,U=1,i={},p=1,c={},r={},q=2", 0x00ab_cdefu32, p.cols, p.rows));
        // the canvas is the same one the shared-memory path writes
        let mut ps = p.clone();
        ps.medium = 0;
        let (_, via_shm) = canvas_of(&src, &ps);
        assert!(canvas == via_shm, "{name}: direct and shared memory carry the same canvas");
        assert_eq!(g.terminal_bytes, (cw * ch * 4) as u64);
        // a canvas of many chunks: all but the last are exactly 4096
        let n_chunks = list.iter().filter(|a| a.control.contains("m=")).count();
        if name == "plot.png" {
            assert!(n_chunks >= 2, "{n_chunks} chunks");
        }
    }
}

#[test]
fn every_apc_is_wrapped_for_tmux_on_its_own() {
    let src = fixture("plot.png");
    let p = Prep::natural(640, 480).direct();
    let plain = prepare(&src, &p);
    let mut pw = p.clone();
    pw.flags |= 1;
    let wrapped = prepare(&src, &pw);
    let (list_w, canvas_w) = decode_direct(&wrapped.frames[0].1, true);
    let (list_p, canvas_p) = decode_direct(&plain.frames[0].1, false);
    assert_eq!(list_w.len(), list_p.len());
    assert!(canvas_w == canvas_p);
    // unwrapping each unit gives the plain stream byte for byte
    let mut unwrapped = Vec::new();
    let w = &wrapped.frames[0].1;
    let mut at = 0;
    while at < w.len() {
        assert!(w[at..].starts_with(b"\x1bPtmux;"));
        let mut j = at + 7;
        while !(w[j] == ESC && w[j + 1] == b'\\') {
            if w[j] == ESC {
                assert_eq!(w[j + 1], ESC);
                unwrapped.push(ESC);
                j += 2;
            } else {
                unwrapped.push(w[j]);
                j += 1;
            }
        }
        at = j + 2;
    }
    assert_eq!(unwrapped, plain.frames[0].1);
    // shared memory too
    let mut ps = Prep::natural(100, 60);
    ps.flags |= 1;
    let g = prepare(&fixture("bmp24.bmp"), &ps);
    let l = apcs(&g.frames[0].1, true);
    assert_eq!(l.len(), 2);
    unlink(&g.names);
}

#[test]
fn tmux_wrap_is_the_old_lua_rule() {
    // ESC P tmux ; <every ESC doubled> ESC \
    let rule = |s: &[u8]| {
        let mut v = b"\x1bPtmux;".to_vec();
        for &b in s {
            if b == ESC {
                v.push(ESC);
            }
            v.push(b);
        }
        v.extend_from_slice(b"\x1b\\");
        v
    };
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    for i in 0..1000 {
        let n = (rng.next() % 300) as usize;
        let mut data = rng.bytes(n);
        // sprinkle ESCs at a density that changes with i
        for b in data.iter_mut() {
            if (rng.next() % 16) < (i % 17) as u64 / 4 {
                *b = ESC;
            }
        }
        assert_eq!(bounded(TMUX_WRAP, &data).unwrap(), rule(&data), "input {i}: {data:?}");
    }
    assert_eq!(bounded(TMUX_WRAP, b"").unwrap(), b"\x1bPtmux;\x1b\\");
    assert_eq!(bounded(TMUX_WRAP, &[ESC; 5]).unwrap(), rule(&[ESC; 5]));
    // the library function matches
    let data = rng.bytes(4096);
    assert_eq!(jupynvim::image::encode::tmux_wrap(&data), rule(&data));
}

#[test]
fn b64_encode_is_standard_base64() {
    let mut rng = Rng(12345);
    for n in [0usize, 1, 2, 3, 4, 5, 57, 58, 59, 1000, 65537] {
        let d = rng.bytes(n);
        let want = base64::engine::general_purpose::STANDARD.encode(&d);
        assert_eq!(bounded(B64_ENCODE, &d).unwrap(), want.into_bytes(), "n {n}");
    }
}

// -------------------------------------------------------------- animation

#[test]
fn gif_frames_delays_and_loops() {
    let src = fixture("anim.gif");
    let mut p = Prep::natural(480, 320);
    p.mode = 1;
    p.ids = (1000..1016).collect();
    p.cell_w = 8;
    p.cell_h = 16;
    p.cols = 60;
    p.rows = 20;
    let g = prepare(&src, &p);
    assert_eq!((g.kind, g.nframes, g.loops), (1, 16, 0));
    assert_eq!(g.frames.len(), 16);
    assert_eq!(g.names.len(), 16);
    assert_eq!(g.terminal_bytes, 16 * 480 * 320 * 4);
    for (k, (delay, esc)) in g.frames.iter().enumerate() {
        assert_eq!(*delay, 80, "frame {k}");
        let l = apcs(esc, false);
        assert_eq!(l.len(), 2, "frame {k}: its own transmit and placement");
        assert_eq!(key(&l[0].control, "i"), Some((1000 + k as u32).to_string()));
        assert_eq!(l[1].control, format!("a=p,U=1,i={},p=1,c=60,r=20,q=2", 1000 + k as u32));
    }
    // the frames differ and each object holds its frame
    let f0 = read_shm(&g.names[0], 480 * 320 * 4);
    let f5 = read_shm(&g.names[5], 480 * 320 * 4);
    assert!(f0 != f5);
    assert!(near(px(&f0, 480, 0, 0), [0, 60, 255, 255], 0));
    assert!(near(px(&f5, 480, 0, 0), [0, 60 + 8 * 5, 255, 255], 12), "{:?}", px(&f5, 480, 0, 0));
    assert_eq!(unlink(&g.names), 16);

    let src = fixture("once.gif");
    let mut p = Prep::natural(120, 80);
    p.mode = 1;
    p.ids = vec![1, 2, 3, 4];
    let g = prepare(&src, &p);
    assert_eq!((g.kind, g.nframes, g.loops), (1, 4, 1));
    assert!(g.frames.iter().all(|f| f.0 == 50));
    unlink(&g.names);
}

#[test]
fn swap_frames_through_the_direct_medium_carry_the_same_canvases() {
    let src = fixture("anim.gif");
    let mut p = Prep::natural(480, 320);
    p.mode = 1;
    p.ids = (500..516).collect();
    let via_shm = prepare(&src, &p);
    let mut pd = p.clone();
    pd.medium = 1;
    pd.flags |= 1; // and wrapped for tmux
    let direct = prepare(&src, &pd);
    assert_eq!((direct.kind, direct.nframes), (1, 16));
    assert!(direct.names.is_empty());
    for k in 0..16 {
        let (list, canvas) = decode_direct(&direct.frames[k].1, true);
        assert_eq!(key(&list[0].control, "i"), Some((500 + k as u32).to_string()), "frame {k}");
        assert!(canvas == read_shm(&via_shm.names[k], 480 * 320 * 4), "frame {k} differs between the media");
        assert_eq!(direct.frames[k].0, via_shm.frames[k].0);
    }
    unlink(&via_shm.names);
}

#[test]
fn long_base64_probes_like_the_file() {
    // a JPEG of about 600 KB: its base64 text is longer than the prefix a PROBE decodes first
    let mut rng = Rng(77);
    let (w, h) = (1100u32, 900u32);
    let rgb: Vec<u8> = (0..w * h * 3).map(|i| ((i / 7) as u8).wrapping_add((rng.next() % 90) as u8)).collect();
    let im = image::RgbImage::from_raw(w, h, rgb).unwrap();
    let mut jpg = std::io::Cursor::new(Vec::new());
    im.write_to(&mut jpg, image::ImageFormat::Jpeg).unwrap();
    let jpg = jpg.into_inner();
    assert!(jpg.len() > 300_000, "{}", jpg.len());
    let b64 = base64::engine::general_purpose::STANDARD.encode(&jpg);
    let raw = probe(&jpg);
    let text = probe(b64.as_bytes());
    assert_eq!((raw.format, raw.w, raw.h), (2, w, h));
    assert_eq!((text.format, text.w, text.h, text.frames), (raw.format, raw.w, raw.h, raw.frames));
    assert_eq!(text.hash, xxhash_rust::xxh3::xxh3_64(b64.as_bytes()));
    // a GIF needs the whole file for its frame count
    let gif = fixture("anim.gif");
    let g64 = base64::engine::general_purpose::STANDARD.encode(&gif);
    assert!(g64.len() > 300_000);
    let (a, b) = (probe(&gif), probe(g64.as_bytes()));
    assert_eq!((a.frames, a.loops, a.w, a.h), (b.frames, b.loops, b.w, b.h));
    assert_eq!(a.frames, 16);
    // so does an animated WebP behind a long header of other chunks: the same answer
    let wp = fixture("anim.webp");
    assert_eq!(probe(&wp).frames, probe(base64::engine::general_purpose::STANDARD.encode(&wp).as_bytes()).frames);
}

#[test]
fn damaged_and_hostile_files_never_panic_or_hang() {
    use std::time::Instant;
    let mut rng = Rng(0xfeed_f00d);
    let names = [
        "plot.png", "alpha.png", "gray16.png", "pal.png", "photo.jpg", "once.gif", "still.webp", "anim.webp", "apng.png",
        "bmp24.bmp", "shapes.svg", "text.svg",
    ];
    let t = Instant::now();
    let mut runs = 0;
    let (mut shown, mut refused) = (0, 0);
    for name in names {
        let orig = fixture(name);
        // the untouched file is drawn: the damaged variants below start from a file that works
        let mut p0 = Prep::natural(40, 30);
        p0.mode = 1;
        p0.ids = (1..=32).collect();
        p0.medium = 1;
        let g0 = prepare(&orig, &p0);
        assert!(!g0.frames.is_empty(), "{name} draws");
        unlink(&g0.names);
        for i in 0..120 {
            let mut d = orig.clone();
            match i % 4 {
                // flip a few bytes anywhere
                0 => {
                    for _ in 0..1 + i % 5 {
                        let at = (rng.next() as usize) % d.len();
                        d[at] ^= 1 << (rng.next() % 8);
                    }
                }
                // overwrite a few bytes in the first 80 (the headers)
                1 => {
                    for _ in 0..3 {
                        let at = (rng.next() as usize) % d.len().min(80);
                        d[at] = rng.next() as u8;
                    }
                }
                // cut
                2 => d.truncate(1 + (rng.next() as usize) % d.len()),
                // splice junk in
                _ => {
                    let at = (rng.next() as usize) % d.len();
                    let n = 1 + (rng.next() as usize) % 40;
                    let junk = rng.bytes(n);
                    d.splice(at..at, junk);
                }
            }
            let r = std::panic::catch_unwind(|| {
                let _ = job(PROBE, &probe_req(&d, 0, SNIFF));
                let mut p = Prep::natural(40, 30);
                p.mode = 1;
                p.ids = (1..=32).collect();
                p.medium = 1;
                let got = job(PREPARE, &p.build(&d));
                let shown = match &got {
                    Ok(o) => {
                        if &o[..4] == b"JIR1" {
                            let g = parse_graphics(o);
                            unlink(&g.names);
                        }
                        true
                    }
                    Err(m) => {
                        assert!(!m.is_empty() && !m.starts_with("unknown kind"), "{name} variant {i}: message {m:?}");
                        false
                    }
                };
                let mut pt = Prep::natural(40, 30);
                pt.mode = 2;
                let _ = job(PREPARE, &pt.build(&d));
                shown
            });
            match r {
                Ok(true) => shown += 1,
                Ok(false) => refused += 1,
                Err(_) => panic!("{name} variant {i} panicked"),
            }
            runs += 1;
        }
    }
    // the variants are not all alike: some still draw (a flipped pixel byte), some are refused with a message
    assert!(shown > 100 && refused > 100, "{shown} drawn, {refused} refused");
    assert!(t.elapsed().as_secs() < 120, "{runs} runs took {:?}", t.elapsed());
}

#[test]
fn a_deeply_nested_svg_is_refused_not_a_stack_overflow() {
    let depth = 200_000;
    let mut s = String::from("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\">");
    for _ in 0..depth {
        s.push_str("<g>");
    }
    s.push_str("<rect width=\"5\" height=\"5\"/>");
    for _ in 0..depth {
        s.push_str("</g>");
    }
    s.push_str("</svg>");
    let src = s.into_bytes();
    // on a thread with the stack size of the library's workers
    let h = std::thread::Builder::new().stack_size(2 << 20).spawn(move || {
        // both answer with a message that names the SVG, not a crash and not a drawing
        for r in [job(PROBE, &probe_req(&src, 0, SNIFF)), job(PREPARE, &Prep::natural(10, 10).build(&src))] {
            let m = r.expect_err("a nest this deep is an error");
            assert!(m.starts_with("could not read the SVG"), "message: {m}");
        }
    });
    h.unwrap().join().expect("no panic and the messages are right");
}

/// The chunks of a PNG as (offset of the length field, type, data length).
fn png_chunks(b: &[u8]) -> Vec<(usize, [u8; 4], usize)> {
    let mut at = 8;
    let mut v = Vec::new();
    while at + 12 <= b.len() {
        let len = be32(b, at) as usize;
        let ty: [u8; 4] = b[at + 4..at + 8].try_into().unwrap();
        v.push((at, ty, len));
        at += 12 + len;
    }
    v
}

fn be32(b: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(b[at..at + 4].try_into().unwrap())
}

/// A PNG chunk: length, type, data, CRC.
fn png_chunk(ty: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let mut c = (data.len() as u32).to_be_bytes().to_vec();
    let mut body = ty.to_vec();
    body.extend_from_slice(data);
    c.extend_from_slice(&body);
    c.extend_from_slice(&crc32(&body).to_be_bytes());
    c
}

/// `apng.png` with the delay of every frame (fcTL) set to `num / den` seconds.
fn apng_with_delay(num: u16, den: u16) -> Vec<u8> {
    let mut src = fixture("apng.png");
    let mut n = 0;
    for (at, ty, len) in png_chunks(&fixture("apng.png")) {
        if &ty == b"fcTL" {
            let d = at + 8;
            src[d + 20..d + 22].copy_from_slice(&num.to_be_bytes());
            src[d + 22..d + 24].copy_from_slice(&den.to_be_bytes());
            let crc = crc32(&src[at + 4..at + 8 + len]);
            src[at + 8 + len..at + 12 + len].copy_from_slice(&crc.to_be_bytes());
            n += 1;
        }
    }
    assert_eq!(n, 6, "apng.png has six frame control chunks");
    src
}

/// `anim.webp` with the duration of every frame (ANMF) set to `ms`.
fn webp_with_duration(ms: u32) -> Vec<u8> {
    let mut src = fixture("anim.webp");
    let (mut at, mut n) = (12, 0);
    while at + 8 <= src.len() {
        let len = u32::from_le_bytes(src[at + 4..at + 8].try_into().unwrap()) as usize;
        if &src[at..at + 4] == b"ANMF" {
            // X, Y, width, height (3 bytes each), then the duration (3 bytes)
            src[at + 8 + 12..at + 8 + 15].copy_from_slice(&ms.to_le_bytes()[..3]);
            n += 1;
        }
        at += 8 + len + (len & 1);
    }
    assert_eq!(n, 8, "anim.webp has eight frames");
    src
}

fn delays_of(src: &[u8], w: u32, h: u32, n: u32) -> Vec<u32> {
    let mut p = Prep::natural(w, h);
    p.mode = 1;
    p.ids = (1..=n).collect();
    let g = prepare(src, &p);
    unlink(&g.names);
    g.frames.iter().map(|f| f.0).collect()
}

#[test]
fn short_delays_become_one_hundred_milliseconds() {
    // patch every graphic control extension of once.gif: 0, 1 and 2 hundredths
    let orig = fixture("once.gif");
    for (cs, want) in [(0u16, 100u32), (1, 100), (2, 20), (5, 50)] {
        let mut src = orig.clone();
        let mut at = 0;
        let mut n = 0;
        while let Some(i) = src[at..].windows(3).position(|w| w == [0x21, 0xf9, 0x04]) {
            let d = at + i + 4;
            src[d..d + 2].copy_from_slice(&cs.to_le_bytes());
            at = d + 2;
            n += 1;
        }
        assert_eq!(n, 4);
        let mut p = Prep::natural(120, 80);
        p.mode = 1;
        p.ids = vec![1, 2, 3, 4];
        let g = prepare(&src, &p);
        assert!(g.frames.iter().all(|f| f.0 == want), "{cs} cs gives {:?}", g.frames.iter().map(|f| f.0).collect::<Vec<_>>());
        unlink(&g.names);
    }
}

#[test]
fn webp_and_apng_delays_are_kept_down_to_eleven_milliseconds() {
    // Browsers play a frame that asks for 10 ms or less at 100 ms and every
    // other delay as it is: 60 fps (16 ms and 17 ms) is not slowed down.
    // WebP carries milliseconds
    for (ms, want) in [(0u32, 100u32), (1, 100), (10, 100), (11, 11), (16, 16), (17, 17), (20, 20), (80, 80)] {
        let d = delays_of(&webp_with_duration(ms), 160, 120, 8);
        assert_eq!(d, vec![want; 8], "animated WebP at {ms} ms");
    }
    // APNG a fraction of a second: 16/1000, 1/60 (16.67 ms, truncated), 1/100 (10 ms)
    for (num, den, want) in [(16u16, 1000u16, 16u32), (17, 1000, 17), (1, 60, 16), (10, 1000, 100), (1, 100, 100), (2, 100, 20), (1, 1000, 100), (0, 1000, 100)] {
        let d = delays_of(&apng_with_delay(num, den), 120, 80, 6);
        assert_eq!(d, vec![want; 6], "APNG at {num}/{den} s");
    }
}

#[test]
fn apng_and_animated_webp_animate() {
    for (name, w, h, n, loops) in [("apng.png", 120u32, 80u32, 6u32, 0u32), ("anim.webp", 160, 120, 8, 0)] {
        let src = fixture(name);
        let mut p = Prep::natural(w, h);
        p.mode = 1;
        p.ids = (1..=n).collect();
        let g = prepare(&src, &p);
        assert_eq!((g.kind, g.nframes, g.loops), (1, n, loops), "{name}");
        assert!(g.frames.iter().all(|f| f.0 == 80 || f.0 == 100), "{name}: {:?}", g.frames.iter().map(|f| f.0).collect::<Vec<_>>());
        unlink(&g.names);
    }
    // a still image asked to animate is one static frame
    let src = fixture("plot.png");
    let mut p = Prep::natural(640, 480);
    p.mode = 1;
    let g = prepare(&src, &p);
    assert_eq!((g.kind, g.nframes), (0, 1));
    unlink(&g.names);
}

#[test]
fn swap_or_replace_follows_the_cap() {
    let src = fixture("anim.gif"); // 16 frames of 614400 bytes: 9.4 MiB
    let mk = |cap: u32, nids: u32| {
        let mut p = Prep::natural(480, 320);
        p.mode = 1;
        p.cap_mb = cap;
        p.ids = (1..=nids).collect();
        p
    };
    let g = prepare(&src, &mk(1, 16));
    assert_eq!((g.kind, g.nframes, g.loops), (2, 16, 0));
    assert!(g.names.is_empty(), "replace mode makes no shared-memory object");
    assert_eq!(g.terminal_bytes, 480 * 320 * 4, "one image at the terminal");
    // each frame is the base64 of a box-size PNG
    for (k, (delay, b64)) in g.frames.iter().enumerate() {
        assert_eq!(*delay, 80);
        let png = base64::engine::general_purpose::STANDARD.decode(b64).expect("base64 frame");
        let im = image::load_from_memory(&png).expect("png frame");
        assert_eq!((im.width(), im.height()), (480, 320), "frame {k}");
    }
    // exactly at the cap still swaps; ids short of the frame count replace
    let g = prepare(&src, &mk(16, 16));
    assert_eq!(g.kind, 1);
    unlink(&g.names);
    let g = prepare(&src, &mk(128, 15));
    assert_eq!(g.kind, 2, "fewer ids than frames");
    // the replace frames show the same pictures as the swap frames
    let swap = prepare(&src, &mk(128, 16));
    let png3 = base64::engine::general_purpose::STANDARD.decode(&g.frames[3].1).unwrap();
    let rep3 = image::load_from_memory(&png3).unwrap().to_rgba8().into_raw();
    assert!(rep3 == read_shm(&swap.names[3], 480 * 320 * 4));
    unlink(&swap.names);
}

// ------------------------------------------------------------------- text

/// One run of a text-mode row: its width in cells, the two colors, and two more bytes.
type TextRun = (u16, [u8; 3], [u8; 3], u8, u8);

fn parse_text(o: &[u8]) -> (u16, u16, Vec<Vec<TextRun>>) {
    assert_eq!(&o[..4], b"JIT1");
    let (cols, rows) = (u16le(o, 4), u16le(o, 6));
    let mut at = 8;
    let mut out = Vec::new();
    for _ in 0..rows {
        let n = u16le(o, at) as usize;
        at += 2;
        let mut row = Vec::new();
        for _ in 0..n {
            row.push((u16le(o, at), [o[at + 2], o[at + 3], o[at + 4]], [o[at + 5], o[at + 6], o[at + 7]], o[at + 8], o[at + 9]));
            at += 10;
        }
        assert_eq!(row.iter().map(|r| r.0 as usize).sum::<usize>(), cols as usize, "a row covers every column");
        out.push(row);
    }
    assert_eq!(at, o.len());
    (cols, rows, out)
}

fn text_prep(cols: u16, rows: u16, cell_w: u16, cell_h: u16, disp_w: u32, disp_h: u32, bg: u32) -> Prep {
    let mut p = Prep::natural(disp_w, disp_h);
    p.mode = 2;
    p.cols = cols;
    p.rows = rows;
    p.cell_w = cell_w;
    p.cell_h = cell_h;
    p.disp_w = disp_w;
    p.disp_h = disp_h;
    p.bg = bg;
    p
}

#[test]
fn text_runs_are_exact() {
    let red = [255u8, 0, 0, 255];
    let blue = [0u8, 0, 255, 255];
    let black = [0u8, 0, 0, 255];
    let white = [255u8, 255, 255, 255];
    // 2 wide, 4 tall: two cell rows of two cells (top half is the upper pixel)
    let rows: [[[u8; 4]; 2]; 4] = [[red, blue], [blue, red], [black, white], [white, black]];
    let rgba: Vec<u8> = rows.iter().flat_map(|r| r.iter().flatten().copied()).collect();
    let src = png_of(2, 4, &rgba);
    let o = job(PREPARE, &text_prep(2, 2, 1, 2, 2, 4, 0x102030).build(&src)).unwrap();
    let (cols, nrows, runs) = parse_text(&o);
    assert_eq!((cols, nrows), (2, 2));
    assert_eq!(
        runs,
        vec![
            vec![(1, [255, 0, 0], [0, 0, 255], 196, 21), (1, [0, 0, 255], [255, 0, 0], 21, 196)],
            vec![(1, [0, 0, 0], [255, 255, 255], 16, 231), (1, [255, 255, 255], [0, 0, 0], 231, 16)],
        ]
    );
    // equal neighbours merge into one run
    let flat: Vec<u8> = (0..4 * 2).flat_map(|_| [10u8, 20, 30, 255]).collect();
    let src = png_of(4, 2, &flat);
    let o = job(PREPARE, &text_prep(4, 1, 1, 2, 4, 2, 0).build(&src)).unwrap();
    let (_, _, runs) = parse_text(&o);
    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0].len(), 1);
    assert_eq!(runs[0][0].0, 4);
    assert_eq!(runs[0][0].1, [10, 20, 30]);
    assert_eq!(runs[0][0].2, [10, 20, 30]);
    // a transparent pixel shows the canvas colour; cells past the image too
    let clear: Vec<u8> = vec![0, 0, 0, 0, 255, 255, 255, 255];
    let src = png_of(2, 1, &clear);
    // one pixel row only: the image is 2x1, the cell grid is 3 columns by 1 row of 1x2 cells
    let o = job(PREPARE, &text_prep(3, 1, 1, 2, 2, 1, 0x102030).build(&src)).unwrap();
    let (_, _, runs) = parse_text(&o);
    // (16, 32, 48) is nearest to the gray 28 of the ramp (index 234), not to a cube color
    assert_eq!(runs[0][0], (1, [0x10, 0x20, 0x30], [0x10, 0x20, 0x30], 234, 234));
    assert_eq!(runs[0][1].1, [255, 255, 255]);
    assert_eq!(runs[0][1].2, [0x10, 0x20, 0x30]);
    assert_eq!(runs[0][2], (1, [0x10, 0x20, 0x30], [0x10, 0x20, 0x30], 234, 234));
}

#[test]
fn text_mode_resizes_to_the_cell_grid() {
    let src = fixture("plot.png");
    // 640x480 in cells of 10x20: 64 columns, 24 rows, 48 half rows
    let o = job(PREPARE, &text_prep(64, 24, 10, 20, 640, 480, 0xffffff).build(&src)).unwrap();
    let (cols, rows, runs) = parse_text(&o);
    assert_eq!((cols, rows), (64, 24));
    assert_eq!(runs.len(), 24);
    // the plot's top left corner is white
    assert_eq!(runs[0][0].1, [255, 255, 255]);
    // some cell somewhere is not white (the curves)
    assert!(runs.iter().flatten().any(|r| r.1 != [255, 255, 255] || r.2 != [255, 255, 255]));
}

// ----------------------------------------------------------------- blocks
//
// The block characters of a text cell that gets no highlight group.
// The rule is written out here a second time, apart from the library: 8-line
// string masks for the shapes, the four quantities of every sample summed
// sample by sample, f64 means, and an exact integer search for the cells whose
// scores tie, so a test is also the second implementation of it.

use jupynvim::image::blocks;

/// Each shape's byte (its character is U+257F + byte) and its ink as 8 lines of 8 samples.
const SHAPE_MASKS: [(u8, &str); 28] = [
    (1, "XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/......../......../......../........"), // U+2580
    (2, "......../......../......../......../......../......../......../XXXXXXXX"), // U+2581
    (3, "......../......../......../......../......../......../XXXXXXXX/XXXXXXXX"), // U+2582
    (4, "......../......../......../......../......../XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+2583
    (5, "......../......../......../......../XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+2584
    (6, "......../......../......../XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+2585
    (7, "......../......../XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+2586
    (8, "......../XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+2587
    (10, "XXXXXXX./XXXXXXX./XXXXXXX./XXXXXXX./XXXXXXX./XXXXXXX./XXXXXXX./XXXXXXX."), // U+2589
    (11, "XXXXXX../XXXXXX../XXXXXX../XXXXXX../XXXXXX../XXXXXX../XXXXXX../XXXXXX.."), // U+258A
    (12, "XXXXX.../XXXXX.../XXXXX.../XXXXX.../XXXXX.../XXXXX.../XXXXX.../XXXXX..."), // U+258B
    (13, "XXXX..../XXXX..../XXXX..../XXXX..../XXXX..../XXXX..../XXXX..../XXXX...."), // U+258C
    (14, "XXX...../XXX...../XXX...../XXX...../XXX...../XXX...../XXX...../XXX....."), // U+258D
    (15, "XX....../XX....../XX....../XX....../XX....../XX....../XX....../XX......"), // U+258E
    (16, "X......./X......./X......./X......./X......./X......./X......./X......."), // U+258F
    (17, "....XXXX/....XXXX/....XXXX/....XXXX/....XXXX/....XXXX/....XXXX/....XXXX"), // U+2590
    (21, "XXXXXXXX/......../......../......../......../......../......../........"), // U+2594
    (22, ".......X/.......X/.......X/.......X/.......X/.......X/.......X/.......X"), // U+2595
    (23, "......../......../......../......../XXXX..../XXXX..../XXXX..../XXXX...."), // U+2596
    (24, "......../......../......../......../....XXXX/....XXXX/....XXXX/....XXXX"), // U+2597
    (25, "XXXX..../XXXX..../XXXX..../XXXX..../......../......../......../........"), // U+2598
    (26, "XXXX..../XXXX..../XXXX..../XXXX..../XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+2599
    (27, "XXXX..../XXXX..../XXXX..../XXXX..../....XXXX/....XXXX/....XXXX/....XXXX"), // U+259A
    (28, "XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXX..../XXXX..../XXXX..../XXXX...."), // U+259B
    (29, "XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/....XXXX/....XXXX/....XXXX/....XXXX"), // U+259C
    (30, "....XXXX/....XXXX/....XXXX/....XXXX/......../......../......../........"), // U+259D
    (31, "....XXXX/....XXXX/....XXXX/....XXXX/XXXX..../XXXX..../XXXX..../XXXX...."), // U+259E
    (32, "....XXXX/....XXXX/....XXXX/....XXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX/XXXXXXXX"), // U+259F
];

/// The bytes of a space, the three shades and the full block: the tones.
const TONES: [u8; 5] = [0, 18, 19, 20, 9];

const DARK: u32 = 0x14161b;
const WHITE: u32 = 0xffffff;

/// A cell: 8 x 8 colours, row by row, each over the canvas.
type Cell = [[u8; 3]; 64];

fn grey(g: u8) -> [u8; 3] {
    [g, g, g]
}

fn is_tone(b: u8) -> bool {
    TONES.contains(&b)
}

fn mask_of(s: &str) -> [bool; 64] {
    let mut m = [false; 64];
    for (y, line) in s.split('/').enumerate() {
        assert_eq!(line.len(), 8, "a mask line");
        for (x, c) in line.chars().enumerate() {
            m[8 * y + x] = c == 'X';
        }
    }
    m
}

fn shape_masks() -> Vec<(u8, [bool; 64])> {
    SHAPE_MASKS.iter().map(|(b, s)| (*b, mask_of(s))).collect()
}

fn mask_bits(m: &[bool; 64]) -> u64 {
    (0..64).fold(0u64, |a, i| a | ((m[i] as u64) << i))
}

fn mask_where(f: impl Fn(usize, usize) -> bool) -> [bool; 64] {
    let mut m = [false; 64];
    for i in 0..64 {
        m[i] = f(i % 8, i / 8);
    }
    m
}

fn below(rng: &mut Rng, n: u64) -> u64 {
    (rng.next() >> 11) % n
}

/// A cell of two colours (`inside` where the mask is, `outside` elsewhere).
fn two_colours(m: &[bool; 64], inside: [u8; 3], outside: [u8; 3]) -> Cell {
    let mut c = [outside; 64];
    for i in 0..64 {
        if m[i] {
            c[i] = inside;
        }
    }
    c
}

/// A cell of `first` where `f(x, y)` holds and `rest` elsewhere.
fn split(first: [u8; 3], rest: [u8; 3], f: impl Fn(usize, usize) -> bool) -> Cell {
    two_colours(&mask_where(f), first, rest)
}

/// The same, not flat: every sample with `x + y` odd is 2 steps up on one axis (0: each channel + 2; 1: Cb, blue + 4;
/// 2: Cr, red + 4), so no 32 samples of the cell lie within one step of one value.
fn textured(first: [u8; 3], rest: [u8; 3], axis: usize, f: impl Fn(usize, usize) -> bool) -> Cell {
    let mut c = split(first, rest, f);
    for i in 0..64 {
        if (i % 8 + i / 8) % 2 == 1 {
            match axis {
                0 => c[i] = [c[i][0] + 2, c[i][1] + 2, c[i][2] + 2],
                1 => c[i][2] += 4,
                _ => c[i][0] += 4,
            }
        }
    }
    c
}

/// `[v, o, Cb, Cr]` of every sample over the canvas: `o` its brightness toward the ink, `c` how far its colour is from
/// the canvas's, `v = o` when `|o| >= c`, else `c`.
fn quantities(cell: &Cell, canvas: u32) -> [[i64; 4]; 64] {
    let k = ycc(rgb(canvas));
    let mut q = [[0i64; 4]; 64];
    for i in 0..64 {
        let s = ycc(cell[i]);
        let o = if k[0] < 128_000 { s[0] - k[0] } else { k[0] - s[0] };
        let c = (s[1] - k[1]).abs().max((s[2] - k[2]).abs());
        q[i] = [if o.abs() >= c { o } else { c }, o, s[1], s[2]];
    }
    q
}

/// For the part a mask draws: the sums of the four quantities over it and over the rest, and its size.
fn part_sums(q: &[[i64; 4]; 64], m: &[bool; 64]) -> ([i64; 4], [i64; 4], i64) {
    let (mut inside, mut outside, mut n) = ([0i64; 4], [0i64; 4], 0i64);
    for i in 0..64 {
        let t = if m[i] { &mut inside } else { &mut outside };
        for j in 0..4 {
            t[j] += q[i][j];
        }
        n += m[i] as i64;
    }
    (inside, outside, n)
}

/// Whether the ink of the part a mask draws lies toward the ink: the first of v, o, Cb whose mean over the part
/// differs from its mean over the rest is larger over the part (means compared cross-multiplied).
fn ink_toward(q: &[[i64; 4]; 64], m: &[bool; 64]) -> bool {
    let (inside, outside, n) = part_sums(q, m);
    for j in 0..3 {
        let (a, b) = (inside[j] * (64 - n), outside[j] * n);
        if a != b {
            return a > b;
        }
    }
    false
}

/// The 8 sample rows and the 8 sample columns.
fn line_parts() -> Vec<[bool; 64]> {
    (0..8).flat_map(|k| [mask_where(move |_, y| y == k), mask_where(move |x, _| x == k)]).collect()
}

/// Marks on flat paper, written apart: on one of o, Cb, Cr, half of the samples or more within one step of the least
/// value and four or more four steps or more above it, or the same from the largest value down.
fn flat_marks(q: &[[i64; 4]; 64]) -> bool {
    (1..4).any(|j| {
        let mut v: Vec<i64> = q.iter().map(|s| s[j]).collect();
        v.sort_unstable();
        let (lo, hi) = (v[0], v[63]);
        let near = |x: i64| v.iter().filter(|&&s| (s - x).abs() <= 1_000).count();
        let far_up = v.iter().filter(|&&s| s - lo >= 4_000).count();
        let far_down = v.iter().filter(|&&s| hi - s >= 4_000).count();
        (near(lo) >= 32 && far_up >= 4) || (near(hi) >= 32 && far_down >= 4)
    })
}

/// The rule from the string masks, the gates and the tone on means compared cross-multiplied, the scores in f64; None
/// where it cannot decide (two shapes whose scores are closer than rounding).
fn search(cell: &Cell, canvas: u32, shapes: &[(u8, [bool; 64])]) -> Option<u8> {
    let q = quantities(cell, canvas);
    // ten steps or more between the mean over a part and the mean over the rest, on o, Cb or Cr
    let edge = |m: &[bool; 64]| -> bool {
        let (inside, outside, n) = part_sums(&q, m);
        (1..4).any(|j| (inside[j] * (64 - n) - outside[j] * n).abs() >= 10_000 * n * (64 - n))
    };
    let structure = shapes.iter().any(|s| edge(&s.1)) || line_parts().iter().any(|m| edge(m)) || flat_marks(&q);
    if structure {
        let mut best: Option<(f64, u8)> = None;
        let mut runner_up = 0f64;
        for (b, m) in shapes {
            if !ink_toward(&q, m) {
                continue;
            }
            let (inside, outside, n) = part_sums(&q, m);
            let n = n as f64;
            let d = |j: usize| inside[j] as f64 / n - outside[j] as f64 / (64.0 - n);
            let score = n * (64.0 - n) * (d(1) * d(1) + d(2) * d(2) + d(3) * d(3));
            match best {
                Some((s, _)) if score <= s => runner_up = runner_up.max(score),
                _ => {
                    if let Some((s, _)) = best {
                        runner_up = runner_up.max(s);
                    }
                    best = Some((score, *b));
                }
            }
        }
        if let Some((s, b)) = best {
            return if s - runner_up < 1e-9 * s { None } else { Some(b) };
        }
    }
    // the tone: the level k whose band holds the mean v, (2k - 1) / 8 of the reach from the canvas or more
    let y = ycc(rgb(canvas))[0];
    let reach = if y < 128_000 { 255_000 - y } else { y };
    let sum: i64 = q.iter().map(|s| s[0]).sum();
    let level = (1..=4).filter(|&k| 8 * sum >= (2 * k - 1) * 64 * reach).count();
    Some(TONES[level])
}

/// The same rule in exact integers (the sums, `D = 64 S - n T` and the scores compared cross-multiplied), ties to
/// the lowest code point.
fn exact_search(cell: &Cell, canvas: u32, shapes: &[(u8, [bool; 64])]) -> u8 {
    let q = quantities(cell, canvas);
    let part = |m: &[bool; 64]| -> ([i128; 4], i128) {
        let (inside, outside, n) = part_sums(&q, m);
        let mut d = [0i128; 4];
        for j in 0..4 {
            d[j] = 64 * inside[j] as i128 - n as i128 * (inside[j] + outside[j]) as i128;
        }
        (d, n as i128 * (64 - n as i128))
    };
    let mut structure = flat_marks(&q);
    for m in shapes.iter().map(|s| &s.1).chain(line_parts().iter()) {
        let (d, w) = part(m);
        structure |= (1..4).any(|j| d[j].abs() >= 10_000 * w);
    }
    if structure {
        let mut best: Option<(i128, i128, u8)> = None;
        for (b, m) in shapes {
            let (d, w) = part(m);
            if !d[..3].iter().find(|&&x| x != 0).is_some_and(|&x| x > 0) {
                continue;
            }
            let score = d[1] * d[1] + d[2] * d[2] + d[3] * d[3];
            // score / w against the best's, cross-multiplied
            match best {
                Some((bs, bw, _)) if score * bw <= bs * w => {}
                _ => best = Some((score, w, *b)),
            }
        }
        if let Some((_, _, b)) = best {
            return b;
        }
    }
    let y = ycc(rgb(canvas))[0] as i128;
    let den = 64 * if y < 128_000 { 255_000 - y } else { y };
    let num = q.iter().map(|s| s[0] as i128).sum::<i128>().clamp(0, den);
    TONES[((8 * num + den) / (2 * den)) as usize]
}

/// A part of the cell: one of the shapes, a rectangle, a line one or two samples thick, or any set of samples.
fn random_mask(rng: &mut Rng, shapes: &[(u8, [bool; 64])]) -> [bool; 64] {
    let mut m = [false; 64];
    match below(rng, 4) {
        0 => m = shapes[below(rng, shapes.len() as u64) as usize].1,
        1 => {
            let (a, b) = (below(rng, 8), below(rng, 8));
            let (c, d) = (below(rng, 8), below(rng, 8));
            for y in a.min(b)..=a.max(b) {
                for x in c.min(d)..=c.max(d) {
                    m[(8 * y + x) as usize] = true;
                }
            }
        }
        2 => {
            let horizontal = below(rng, 2) == 0;
            let thick = 1 + below(rng, 2);
            let at = below(rng, 8 - thick + 1);
            for t in 0..thick {
                for k in 0..8 {
                    let (x, y) = if horizontal { (k, at + t) } else { (at + t, k) };
                    m[(8 * y + x) as usize] = true;
                }
            }
        }
        _ => {
            let bits = rng.next();
            for i in 0..64 {
                m[i] = bits >> i & 1 == 1;
            }
        }
    }
    if m.iter().all(|&b| b) || m.iter().all(|&b| !b) {
        m[0] = !m[0];
    }
    m
}

fn random_colour(rng: &mut Rng) -> [u8; 3] {
    [below(rng, 256) as u8, below(rng, 256) as u8, below(rng, 256) as u8]
}

/// A cell of two colours on a part with noise: half of the time two colours anywhere with noise of 1 to 12 steps a
/// channel, half of the time two colours at most 12 steps apart a channel with noise of one or two steps, so the edge
/// gate and the marks gate both come close to their lines. (Cells without noise tie often: the second part of
/// `blocks_equal_a_search_written_apart` takes them.)
fn random_cell(rng: &mut Rng, shapes: &[(u8, [bool; 64])]) -> Cell {
    let m = random_mask(rng, shapes);
    let a = random_colour(rng);
    let near = |rng: &mut Rng, c: u8, d: i64| (c as i64 + below(rng, 2 * d as u64 + 1) as i64 - d).clamp(0, 255) as u8;
    let (b, noise) = if below(rng, 2) == 0 {
        (random_colour(rng), 1 + below(rng, 12) as i64)
    } else {
        ([near(rng, a[0], 12), near(rng, a[1], 12), near(rng, a[2], 12)], 1 + below(rng, 2) as i64)
    };
    let mut c = two_colours(&m, a, b);
    for s in c.iter_mut() {
        *s = [near(rng, s[0], noise), near(rng, s[1], noise), near(rng, s[2], noise)];
    }
    c
}

#[test]
fn blocks_shapes_are_the_28_two_part_characters() {
    // the table of the library is the 28 two-part characters of U+2580 to U+259F in code point order (32
    // characters less the full block and the three shades), each ink as the string masks above draw it
    assert_eq!(blocks::SHAPES.len(), 28);
    assert_eq!(blocks::EDGE_MIN, 10_000);
    assert_eq!((blocks::PAPER_COUNT, blocks::FLAT, blocks::MARK_MIN, blocks::MARK_COUNT), (32, 1_000, 4_000, 4), "the marks gate: half the cell within one step, four samples four steps off");
    for (i, (b, s)) in SHAPE_MASKS.iter().enumerate() {
        assert_eq!(blocks::SHAPES[i].0, *b, "shape {i}");
        assert_eq!(blocks::SHAPES[i].1, mask_bits(&mask_of(s)), "the ink of byte {b} (U+{:04X})", 0x257f + *b as u32);
    }
    let bytes: Vec<u8> = blocks::SHAPES.iter().map(|s| s.0).collect();
    assert!(bytes.windows(2).all(|w| w[0] < w[1]), "code point order");
}

#[test]
fn blocks_each_shape_is_found() {
    let shapes = shape_masks();
    for canvas in [DARK, WHITE] {
        let dark = canvas == DARK;
        let (far, near) = if dark { (grey(200), grey(60)) } else { (grey(60), grey(200)) };
        for (b, m) in &shapes {
            // ink painted on the side away from the canvas, the rest on the canvas's side
            let c = two_colours(m, far, near);
            assert_eq!(blocks::cell(&c, rgb(canvas)), *b, "shape {b} painted away from the canvas {canvas:06x}");
            // painted the other way round: the shape whose ink is the other part when there is one, else a
            // shape whose ink is on the far side, never the wrong side
            let rev = two_colours(m, near, far);
            let got = blocks::cell(&rev, rgb(canvas));
            let mut other = [false; 64];
            for i in 0..64 {
                other[i] = !m[i];
            }
            match shapes.iter().find(|(_, s)| *s == other) {
                Some((ob, _)) => assert_eq!(got, *ob, "shape {b} painted the other way round on {canvas:06x} is the shape of the other part"),
                None => {
                    let g = shapes.iter().find(|(gb, _)| *gb == got).unwrap_or_else(|| panic!("shape {b} reversed on {canvas:06x}: byte {got} is no shape"));
                    assert!(ink_toward(&quantities(&rev, canvas), &g.1), "shape {b} reversed on {canvas:06x}: byte {got} has its ink on the wrong side");
                }
            }
        }
    }
}

#[test]
fn blocks_ink_is_on_the_far_side() {
    // for every shape the library returns, its ink is the part that lies toward the ink: the first of v, o and Cb
    // that differs between the ink and the rest is larger over the ink (by this test's own sums)
    let shapes = shape_masks();
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    let (mut seen_shapes, mut total) = (0usize, 0usize);
    for _ in 0..20_000 {
        let cell = random_cell(&mut rng, &shapes);
        for canvas in [DARK, WHITE, 0x282828, 0xfbf1c7] {
            let b = blocks::cell(&cell, rgb(canvas));
            total += 1;
            if is_tone(b) {
                continue;
            }
            seen_shapes += 1;
            let m = &shapes.iter().find(|s| s.0 == b).unwrap_or_else(|| panic!("byte {b} is neither a shape nor a tone")).1;
            assert!(ink_toward(&quantities(&cell, canvas), m), "byte {b} on {canvas:06x} has its ink on the wrong side: {cell:?}");
        }
    }
    assert!(seen_shapes * 5 > total, "the cells are shapes often enough to mean something: {seen_shapes} of {total}");
}

#[test]
fn blocks_equal_a_search_written_apart() {
    let shapes = shape_masks();
    let mut rng = Rng(0x2545_f491_4f6c_dd1d);
    let (mut compared, mut skipped, mut shape_count, mut marks_only) = (0usize, 0usize, 0usize, 0usize);
    for _ in 0..6_000 {
        let cell = random_cell(&mut rng, &shapes);
        for canvas in SCHEME_CANVASES {
            match search(&cell, canvas, &shapes) {
                Some(want) => {
                    assert_eq!(blocks::cell(&cell, rgb(canvas)), want, "canvas {canvas:06x}: {cell:?}");
                    compared += 1;
                    shape_count += !is_tone(want) as usize;
                    marks_only += (!is_tone(want) && flat_marks(&quantities(&cell, canvas)) && exact_search_edges(&cell, canvas, &shapes) == 0) as usize;
                }
                None => skipped += 1,
            }
        }
    }
    assert!(compared > 70_000 && skipped < 100, "{compared} compared, {skipped} undecided");
    assert!(shape_count > 20_000 && marks_only > 1_000, "{shape_count} shapes among them, {marks_only} by the marks gate alone");
    // cells of two whole colours and no noise tie often (a shape and the one beside it): the lowest code point
    // wins, and the gate at exactly ten steps counts (on cells that are not flat)
    let (mut ties, mut at_gate) = (0usize, 0usize);
    for i in 0..6_000 {
        let m = random_mask(&mut rng, &shapes);
        let lo = (below(&mut rng, 23) * 10) as u8;
        let hi = lo + (below(&mut rng, 4) * 5) as u8 + if below(&mut rng, 2) == 0 { 10 } else { 0 };
        let (a, b) = if i % 3 == 2 { ([lo, 20, 240 - lo], [hi, 20, 240 - hi]) } else { (grey(lo), grey(hi)) };
        let (a, b) = if below(&mut rng, 2) == 0 { (a, b) } else { (b, a) };
        let cell = if i % 2 == 0 { two_colours(&m, a, b) } else { textured(a, b, 0, |x, y| m[8 * y + x]) };
        for canvas in SCHEME_CANVASES {
            let want = exact_search(&cell, canvas, &shapes);
            assert_eq!(blocks::cell(&cell, rgb(canvas)), want, "canvas {canvas:06x}: {cell:?}");
            ties += !is_tone(want) as usize;
            at_gate += (i % 2 == 1 && i % 3 != 2 && hi - lo == 10) as usize;
        }
    }
    assert!(ties > 5_000 && at_gate > 500, "{ties} shapes, {at_gate} cells at the gate");
}

/// How many parts (shapes, sample rows and columns) differ from the rest by ten steps or more on o, Cb or Cr.
fn exact_search_edges(cell: &Cell, canvas: u32, shapes: &[(u8, [bool; 64])]) -> usize {
    let q = quantities(cell, canvas);
    shapes
        .iter()
        .map(|s| s.1)
        .chain(line_parts())
        .filter(|m| {
            let (inside, outside, n) = part_sums(&q, m);
            (1..4).any(|j| (64 * inside[j] - n * (inside[j] + outside[j])).abs() >= 10_000 * n * (64 - n))
        })
        .count()
}

#[test]
fn blocks_gate() {
    // on cells that are not flat (every other sample 2 steps lighter), greys 100 and 109 or 110 over the dark canvas
    let canvas = rgb(DARK);
    let rest = 100u8;
    // halves of a cell: nine steps of 255 apart is the tone, ten a half block
    for (step, is_shape) in [(9u8, false), (10, true)] {
        let lower_lighter = textured(grey(rest + step), grey(rest), 0, |_, y| y >= 4); // U+2584
        let upper_lighter = textured(grey(rest + step), grey(rest), 0, |_, y| y < 4); // U+2580
        let (l, u) = (blocks::cell(&lower_lighter, canvas), blocks::cell(&upper_lighter, canvas));
        if is_shape {
            assert_eq!((l, u), (5, 1), "halves ten steps apart");
        } else {
            assert!(is_tone(l) && is_tone(u), "halves nine steps apart are a tone: {l} {u}");
            assert_eq!((l, u), (18, 18), "and the tone at this brightness is U+2591");
        }
    }
    // one sample row or column that differs from the rest by ten steps, at each of the 16 places: a shape
    for step in [9u8, 10] {
        for horizontal in [true, false] {
            for at in 0..8 {
                let got = blocks::cell(&textured(grey(rest + step), grey(rest), 0, |x, y| if horizontal { y == at } else { x == at }), canvas);
                if step == 10 {
                    assert!(!is_tone(got), "a lighter {} {at} ten steps off is a shape, got {got}", if horizontal { "row" } else { "column" });
                } else {
                    assert!(is_tone(got), "nine steps off is a tone, got {got} ({} {at})", if horizontal { "row" } else { "column" });
                }
            }
        }
    }
}

#[test]
fn blocks_thin_lines() {
    let mut cells = 0;
    for canvas in [DARK, WHITE] {
        // a white and a black field, the line 160 steps of 255 from it
        for (field, line) in [(255u8, 95u8), (0, 160)] {
            for horizontal in [true, false] {
                for (thick, places) in [(1usize, 8usize), (2, 7)] {
                    for at in 0..places {
                        let c = split(grey(line), grey(field), |x, y| {
                            let p = if horizontal { y } else { x };
                            p >= at && p < at + thick
                        });
                        let b = blocks::cell(&c, rgb(canvas));
                        assert!(
                            b != 0 && b != 9 && !is_tone(b),
                            "a line {thick} thick at {at} ({}) on field {field} over {canvas:06x} must be a shape, got {b}",
                            if horizontal { "row" } else { "column" }
                        );
                        cells += 1;
                    }
                }
            }
        }
    }
    assert_eq!(cells, 120);
    // a line one sample thick ten steps of 255 from its field (the shapes holding it differ from the rest by a
    // fourth of that): still a shape at each of the 16 places, over each canvas
    let mut faint = 0;
    for (canvas, field, line) in [(DARK, 100u8, 110u8), (WHITE, 200, 190)] {
        for horizontal in [true, false] {
            for at in 0..8 {
                let b = blocks::cell(&split(grey(line), grey(field), |x, y| if horizontal { y == at } else { x == at }), rgb(canvas));
                assert!(!is_tone(b), "a line one thick at {at} ({}) ten steps from its field over {canvas:06x} must be a shape, got {b}", if horizontal { "row" } else { "column" });
                faint += 1;
            }
        }
    }
    assert_eq!(faint, 32);
}

#[test]
fn blocks_tone() {
    // flat cells of the greys just under and just over 1/8, 3/8, 5/8 and 7/8 of the way from the canvas to the far
    // end; 707070 and 909090 are canvases next to the line between dark and light, where a picture's black (or white)
    // lies far on the canvas's own side of it and is a space, never a tone below the first
    for canvas in [DARK, 0x282828, 0x707070, 0x909090, WHITE, 0xfdf6e3] {
        let y = ycc(rgb(canvas))[0];
        let dark = y < 128_000;
        let reach = if dark { 255_000 - y } else { y };
        for k in 1..=4i64 {
            // the least distance from the canvas that rounds to level k: ceil((2k - 1) * reach / 8), and the greys on
            // each side of that line
            let least = ((2 * k - 1) * reach + 7) / 8;
            let (over, under) = if dark {
                let g = (y + least + 999) / 1000;
                (g, g - 1)
            } else {
                let g = (y - least) / 1000;
                (g, g + 1)
            };
            assert_eq!(blocks::cell(&[grey(under as u8); 64], rgb(canvas)), TONES[(k - 1) as usize], "{canvas:06x}: grey {under} just under {}/8", 2 * k - 1);
            assert_eq!(blocks::cell(&[grey(over as u8); 64], rgb(canvas)), TONES[k as usize], "{canvas:06x}: grey {over} just over {}/8", 2 * k - 1);
        }
        assert_eq!(blocks::cell(&[rgb(canvas); 64], rgb(canvas)), 0, "the canvas colour is a space on {canvas:06x}");
        // the far end is the full block and the canvas's own side of it stays a space
        let (far, beyond) = if dark { (255, 0) } else { (0, 255) };
        assert_eq!(blocks::cell(&[grey(far); 64], rgb(canvas)), 9);
        assert_eq!(blocks::cell(&[grey(beyond); 64], rgb(canvas)), 0);
    }
    // transparency through the whole job: a transparent pixel is the canvas colour (a space), a half
    // transparent one its composite, and the colour under a transparent pixel is never read
    for canvas_rgb in [DARK, WHITE] {
        let one = |px: [u8; 4]| -> Vec<u8> {
            let src = png_of(2, 2, &px.repeat(4));
            let mut p = text_prep(2, 1, 10, 20, 20, 20, canvas_rgb);
            p.flags |= 16;
            let o = job(PREPARE, &p.build(&src)).unwrap_or_else(|m| panic!("PREPARE failed: {m}"));
            assert_eq!(&o[..4], b"JIT2");
            o[jit_runs_end(&o)..].to_vec()
        };
        for under in [[0u8, 0, 0], [255, 255, 255], [255, 0, 0]] {
            assert_eq!(one([under[0], under[1], under[2], 0]), vec![0, 0], "a transparent pixel over {canvas_rgb:06x} (colour under it {under:?}) is a space");
        }
        let (far, mid) = if canvas_rgb == DARK { ([255u8, 255, 255], 19u8) } else { ([0u8, 0, 0], 19u8) };
        assert_eq!(one([far[0], far[1], far[2], 255]), vec![9, 9], "an opaque far pixel is the full block");
        assert_eq!(one([far[0], far[1], far[2], 128]), vec![mid, mid], "a half transparent one is the middle tone over {canvas_rgb:06x}");
    }
}

#[test]
fn blocks_colour_gate() {
    // over two dark and two light canvases, on cells that are not flat, 787864 and a second colour 9 or 10 steps away
    // in brightness (81816d, 82826e), in Cb (787876, 787878) and in Cr (8a7864, 8c7864): as the left half 9 steps is a
    // tone and 10 the half block; as one sample row or column at each of the 16 places, 9 a tone and 10 a shape. (Red 4
    // up on every other sample also moves Cb by two thirds of a step, so the 10-step Cr cells of 8c7864 hold marks on
    // flat paper in Cb as well; 857264 and 877164, 9.0 and 10.4 steps away in Cr and within half a step in brightness
    // and Cb, are a Cr edge alone.)
    let a = [0x78u8, 0x78, 0x64];
    let mut cells = 0;
    for canvas in [DARK, 0x282828, WHITE, 0xfdf6e3] {
        for (k, (axis, nine, ten)) in [
            (0usize, [0x81u8, 0x81, 0x6d], [0x82u8, 0x82, 0x6e]),
            (1, [0x78, 0x78, 0x76], [0x78, 0x78, 0x78]),
            (2, [0x8a, 0x78, 0x64], [0x8c, 0x78, 0x64]),
            (2, [0x85, 0x72, 0x64], [0x87, 0x71, 0x64]),
        ]
        .into_iter()
        .enumerate()
        {
            let what = ["brightness", "Cb", "Cr", "Cr alone"][k];
            let half9 = blocks::cell(&textured(nine, a, axis, |x, _| x < 4), rgb(canvas));
            assert!(is_tone(half9), "{what}: a left half 9 steps off over {canvas:06x} is a tone, got {half9}");
            let half10 = blocks::cell(&textured(ten, a, axis, |x, _| x < 4), rgb(canvas));
            assert!(half10 == 13 || half10 == 17, "{what}: a left half 10 steps off over {canvas:06x} is the half block, got {half10}");
            for p in 0..8 {
                for horizontal in [true, false] {
                    let on = |x: usize, y: usize| if horizontal { y == p } else { x == p };
                    let b9 = blocks::cell(&textured(nine, a, axis, on), rgb(canvas));
                    let b10 = blocks::cell(&textured(ten, a, axis, on), rgb(canvas));
                    let place = format!("{} {p}", if horizontal { "row" } else { "column" });
                    assert!(is_tone(b9), "{what}: {place} 9 steps off over {canvas:06x} is a tone, got {b9}");
                    assert!(!is_tone(b10), "{what}: {place} 10 steps off over {canvas:06x} is a shape, got {b10}");
                    cells += 2;
                }
            }
        }
    }
    assert_eq!(cells, 4 * 4 * 32);
}

#[test]
fn blocks_colour_ink() {
    // pure blue is about as bright as a dark canvas: beside the canvas colour it is the half it lies on, and a flat
    // cell of it the middle shade, over Neovim's dark default, Catppuccin Mocha and Gruvbox
    let blue = [0u8, 0, 255];
    for canvas in [DARK, 0x1e1e2e, 0x282828] {
        let c = rgb(canvas);
        assert_eq!(blocks::cell(&split(blue, c, |x, _| x < 4), c), 13, "blue on the left over {canvas:06x}: U+258C");
        assert_eq!(blocks::cell(&split(blue, c, |x, _| x >= 4), c), 17, "blue on the right over {canvas:06x}: U+2590");
        assert_eq!(blocks::cell(&[blue; 64], c), 19, "a flat blue cell over {canvas:06x}: U+2592");
    }
    assert_eq!(blocks::cell(&[[0, 0, 0x8b]; 64], rgb(DARK)), 18, "navy over {DARK:06x}: U+2591");
    assert_eq!(blocks::cell(&[[255, 255, 0]; 64], rgb(WHITE)), 19, "yellow over white: U+2592");
    assert_eq!(blocks::cell(&[[255, 0, 0]; 64], rgb(0x2e3440)), 20, "red over Nord: U+2593");
}

#[test]
fn blocks_colour_split() {
    // (a) two parts equal in v: the brighter is ink on a dark canvas, the darker on a light one
    assert_eq!(blocks::cell(&split([255, 0, 0], [0, 0, 255], |x, _| x < 4), rgb(0x000000)), 13, "red left of blue over black");
    assert_eq!(blocks::cell(&split([0, 0, 255], [255, 0, 0], |x, _| x < 4), rgb(0x000000)), 17, "blue left of red over black");
    assert_eq!(blocks::cell(&split([0, 0, 0x66], [0x33, 0x33, 0x99], |x, _| x < 4), rgb(DARK)), 17, "000066 left of 333399 over {DARK:06x}");
    assert_eq!(blocks::cell(&split([0, 255, 255], [255, 255, 0], |_, y| y < 4), rgb(WHITE)), 1, "cyan over yellow over white");
    assert_eq!(blocks::cell(&split(grey(0xe6), grey(0xff), |x, _| x < 4), rgb(0xfbf1c7)), 13, "a grey beside white paper over Gruvbox light");
    // (b) equal in v and in brightness: the larger Cb is ink
    assert_eq!(blocks::cell(&split([0x6f, 0x65, 0x42], [0x59, 0x63, 0x86], |x, _| x < 4), rgb(0x282828)), 17, "6f6542 left of 596386");
    assert_eq!(blocks::cell(&split([0x59, 0x63, 0x86], [0x6f, 0x65, 0x42], |x, _| x < 4), rgb(0x282828)), 13, "596386 left of 6f6542");
    // (c) the shape that separates most over the three axes: a colour edge between the halves beside a fainter
    // brightness edge between the left and the right
    let mut c = [[0u8; 3]; 64];
    for i in 0..64 {
        let (x, y) = (i % 8, i / 8);
        let base: [u8; 3] = if y < 4 { [0x6f, 0x65, 0x42] } else { [0x59, 0x63, 0x86] };
        let add = if x >= 4 { 12 } else { 0 };
        c[i] = [base[0] + add, base[1] + add, base[2] + add];
    }
    assert_eq!(blocks::cell(&c, rgb(0x282828)), 5, "the lower half U+2584");
    // (d) the same with a Cr edge: upper half 8c6464 and lower half 647864, equal in brightness to a fifth of a step
    // and in Cb to a seventh, 28 steps apart in Cr; the right half of each 12 lighter: the upper half U+2580, not the
    // right half the brightness edge alone would give
    for i in 0..64 {
        let (x, y) = (i % 8, i / 8);
        let base: [u8; 3] = if y < 4 { [0x8c, 0x64, 0x64] } else { [0x64, 0x78, 0x64] };
        let add = if x >= 4 { 12 } else { 0 };
        c[i] = [base[0] + add, base[1] + add, base[2] + add];
    }
    assert_eq!(blocks::cell(&c, rgb(0x282828)), 1, "the upper half U+2580");
}

#[test]
fn blocks_colour_areas() {
    // every colour of the grid 0, 15, ..., 255 a channel as a flat cell over the 14 canvases: a space exactly when it
    // is paper (on the canvas's far side from the ink by brightness more than by colour, or nearer the canvas than
    // the first tone)
    let mut spaces = 0usize;
    for canvas in SCHEME_CANVASES {
        let k = ycc(rgb(canvas));
        let reach = if k[0] < 128_000 { 255_000 - k[0] } else { k[0] };
        for r in (0..=255).step_by(15) {
            for g in (0..=255).step_by(15) {
                for b in (0..=255).step_by(15) {
                    let colour = [r as u8, g as u8, b as u8];
                    let y = ycc(colour);
                    let o = if k[0] < 128_000 { y[0] - k[0] } else { k[0] - y[0] };
                    let c = (y[1] - k[1]).abs().max((y[2] - k[2]).abs());
                    let paper = (o < 0 && o.abs() >= c) || 8 * o.max(c) < reach;
                    let got = blocks::cell(&[colour; 64], rgb(canvas));
                    assert_eq!(got == 0, paper, "{colour:?} over {canvas:06x} (o {o}, c {c}): byte {got}");
                    assert!(is_tone(got), "a flat cell is a tone");
                    spaces += paper as usize;
                }
            }
        }
    }
    assert!(spaces >= 2_000 && spaces <= 14 * 5_832 - 70_000, "{spaces} spaces: paper and the rest both occur");
}

#[test]
fn blocks_colour_edges() {
    // every ordered pair of the 216 colours of the grid 0, 51, ..., 255 (each pair differs by ten steps or more in Y,
    // Cb or Cr) over the 14 canvases, split as left and right halves, upper and lower halves, sample row 3, sample
    // column 5 and the lower left quadrant: never a tone; for the halves and the quadrant exactly the character whose
    // ink is the colour with the larger (v, o, Cb), compared in that order
    let levels: Vec<u8> = (0..6).map(|i| (51 * i) as u8).collect();
    let mut colours: Vec<[u8; 3]> = Vec::new();
    for &r in &levels {
        for &g in &levels {
            for &b in &levels {
                colours.push([r, g, b]);
            }
        }
    }
    let counts: Vec<usize> = std::thread::scope(|s| {
        let handles: Vec<_> = SCHEME_CANVASES
            .iter()
            .map(|&canvas| {
                let colours = &colours;
                s.spawn(move || {
                    // (v, o, Cb) of each colour over the canvas, written apart
                    let keys: Vec<(i64, i64, i64)> = colours
                        .iter()
                        .map(|&c| {
                            let q = quantities(&[c; 64], canvas)[0];
                            (q[0], q[1], q[2])
                        })
                        .collect();
                    let splits: [&dyn Fn(usize, usize) -> bool; 5] = [&|x, _| x < 4, &|_, y| y < 4, &|_, y| y == 3, &|x, _| x == 5, &|x, y| x < 4 && y >= 4];
                    let mut n = 0usize;
                    for (ia, &a) in colours.iter().enumerate() {
                        for (ib, &b) in colours.iter().enumerate() {
                            let (ya, yb) = (ycc(a), ycc(b));
                            if !(0..3).any(|j| (ya[j] - yb[j]).abs() >= 10_000) {
                                continue;
                            }
                            let a_ink = keys[ia] > keys[ib];
                            for (sp, f) in splits.iter().enumerate() {
                                let got = blocks::cell(&split(a, b, f), rgb(canvas));
                                let want = match sp {
                                    0 => Some(if a_ink { 13 } else { 17 }),
                                    1 => Some(if a_ink { 1 } else { 5 }),
                                    4 => Some(if a_ink { 23 } else { 29 }),
                                    _ => None,
                                };
                                assert!(!is_tone(got), "{a:?} on split {sp} beside {b:?} over {canvas:06x} is a tone: {got}");
                                if let Some(w) = want {
                                    assert_eq!(got, w, "{a:?} on split {sp} beside {b:?} over {canvas:06x}");
                                }
                                n += 1;
                            }
                        }
                    }
                    n
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    assert!(counts.iter().all(|&n| n == 232_200), "{counts:?} cells a canvas");
}

#[test]
fn blocks_marks_on_flat_paper() {
    let shape = |c: &Cell, canvas: u32| !is_tone(blocks::cell(c, rgb(canvas)));
    for canvas in [DARK, WHITE] {
        // (a) on 808080, sample row 2 three steps lighter is a tone and four a shape, sample column 5 the same; three
        // samples of row 2 eight steps lighter are a tone, four a shape
        assert!(!shape(&split(grey(0x83), grey(0x80), |_, y| y == 2), canvas), "(a) row 2 three steps off over {canvas:06x}");
        assert!(shape(&split(grey(0x84), grey(0x80), |_, y| y == 2), canvas), "(a) row 2 four steps off over {canvas:06x}");
        assert!(!shape(&split(grey(0x83), grey(0x80), |x, _| x == 5), canvas), "(a) column 5 three steps off over {canvas:06x}");
        assert!(shape(&split(grey(0x84), grey(0x80), |x, _| x == 5), canvas), "(a) column 5 four steps off over {canvas:06x}");
        assert!(!shape(&split(grey(0x88), grey(0x80), |x, y| y == 2 && x < 3), canvas), "(a) three samples over {canvas:06x}");
        assert!(shape(&split(grey(0x88), grey(0x80), |x, y| y == 2 && x < 4), canvas), "(a) four samples over {canvas:06x}");
        // (b) either end and each axis: a darker diagonal on white paper, a lighter one on black, and marks of Cb or
        // Cr alone on grey paper
        assert!(shape(&split(grey(0xfb), grey(0xff), |x, y| x == y), canvas), "(b) fbfbfb on white over {canvas:06x}");
        assert!(shape(&split(grey(0x04), grey(0x00), |x, y| x == y), canvas), "(b) 040404 on black over {canvas:06x}");
        for mark in [[0x80, 0x80, 0x88], [0x80, 0x80, 0x78], [0x88, 0x80, 0x80], [0x78, 0x80, 0x80]] {
            assert!(shape(&split(mark, grey(0x80), |x, y| x + y == 7), canvas), "(b) {mark:?} on 808080 over {canvas:06x}");
        }
        // (c) what paper is: paper within one step is paper, two steps wide is not, and a slope is not
        let mut one_step = [grey(0x80); 64];
        let mut two_steps = [grey(0x80); 64];
        let mut slope = [grey(0x80); 64];
        let ramp = [0u8, 0, 1, 2, 2, 2, 5, 5];
        for i in 0..64 {
            let (x, y) = (i % 8, i / 8);
            let odd = ((x + y) % 2) as u8;
            one_step[i] = if y == 2 { grey(0x86) } else { grey(0x80 + odd) };
            two_steps[i] = if y == 2 { grey(0x88) } else { grey(0x80 + 2 * odd) };
            slope[i] = grey(0x80 + ramp[x]);
        }
        assert!(shape(&one_step, canvas), "(c) paper of 808080 and 818181 with row 2 at 868686 over {canvas:06x}");
        assert!(!shape(&two_steps, canvas), "(c) paper of 808080 and 828282 with row 2 at 888888 over {canvas:06x}");
        assert!(!shape(&slope, canvas), "(c) columns 0, 0, 1, 2, 2, 2, 5, 5 steps above 808080 over {canvas:06x}");
        // (d) halves on flat colours: three steps a tone, four the half block
        assert!(!shape(&split(grey(0x83), grey(0x80), |x, _| x < 4), canvas), "(d) halves three steps apart over {canvas:06x}");
        let b = blocks::cell(&split(grey(0x84), grey(0x80), |x, _| x < 4), rgb(canvas));
        assert!(b == 13 || b == 17, "(d) halves four steps apart over {canvas:06x}: the half block, got {b}");
    }
}

/// Every thin line (for each direction (dx, dy) of eight and each sample (x0, y0), the samples with
/// `4 ((x - x0) dy - (y - y0) dx)^2 <= dx^2 + dy^2`, kept when they are 4 to 31) and every 2 x 2 dot.
fn mark_masks() -> (Vec<[bool; 64]>, Vec<[bool; 64]>) {
    let mut lines: Vec<[bool; 64]> = Vec::new();
    for (dx, dy) in [(1i64, 1i64), (1, -1), (1, 2), (1, -2), (2, 1), (2, -1), (1, 0), (0, 1)] {
        for p in 0..64i64 {
            let (x0, y0) = (p % 8, p / 8);
            let m = mask_where(|x, y| {
                let cr = (x as i64 - x0) * dy - (y as i64 - y0) * dx;
                4 * cr * cr <= dx * dx + dy * dy
            });
            let n = m.iter().filter(|&&b| b).count();
            if (4..=31).contains(&n) && !lines.contains(&m) {
                lines.push(m);
            }
        }
    }
    let dots = (0..7).flat_map(|y0| (0..7).map(move |x0| mask_where(|x, y| (x == x0 || x == x0 + 1) && (y == y0 || y == y0 + 1)))).collect();
    (lines, dots)
}

#[test]
fn blocks_marks_at_every_place() {
    // every thin line and every 2 x 2 dot on white, black and grey paper, four steps from it in brightness (each
    // channel 4 toward the middle), in Cb (blue 8) and in Cr (red 8), over the 14 canvases: never a tone
    let (lines, dots) = mark_masks();
    assert_eq!((lines.len(), dots.len()), (114, 49));
    let mut cells = 0usize;
    for canvas in SCHEME_CANVASES {
        for paper in [grey(255), grey(0), grey(128)] {
            let toward = |c: u8, d: u8| if paper[0] == 255 { c - d } else { c + d };
            let marks = [[toward(paper[0], 4), toward(paper[1], 4), toward(paper[2], 4)], [paper[0], paper[1], toward(paper[2], 8)], [toward(paper[0], 8), paper[1], paper[2]]];
            for mark in marks {
                for m in lines.iter().chain(dots.iter()) {
                    let b = blocks::cell(&two_colours(m, mark, paper), rgb(canvas));
                    assert!(!is_tone(b), "{mark:?} on {paper:?} over {canvas:06x} is a tone ({b}): {}", (0..8).map(|y| (0..8).map(|x| if m[8 * y + x] { 'X' } else { '.' }).collect::<String>()).collect::<Vec<_>>().join("/"));
                    cells += 1;
                }
            }
        }
    }
    assert_eq!(cells, 20_538);
}

/// The offset where the characters of a JIT2 answer begin: past the runs of its rows.
fn jit_runs_end(o: &[u8]) -> usize {
    let rows = u16le(o, 6) as usize;
    let mut at = 8;
    for _ in 0..rows {
        at += 2 + 10 * u16le(o, at) as usize;
    }
    at
}

fn blocks_prep(cols: u16, rows: u16, cell_w: u16, cell_h: u16, disp_w: u32, disp_h: u32, bg: u32) -> Prep {
    let mut p = text_prep(cols, rows, cell_w, cell_h, disp_w, disp_h, bg);
    p.flags |= 16;
    p
}

#[test]
fn blocks_answer() {
    let src = fixture("plot.png");
    let p = text_prep(64, 24, 10, 20, 640, 480, DARK);
    // the flag off: the answer is what it was before the characters existed
    let off = job(PREPARE, &p.build(&src)).unwrap();
    assert_eq!(&off[..4], b"JIT1");
    assert_eq!(off.len(), 6846);
    assert_eq!(xxhash_rust::xxh3::xxh3_64(&off), 0x2f47_c7ba_f0e6_33fd, "the JIT1 answer for plot.png is the answer from before the block characters existed");
    // the flag on: JIT2, the same runs, then a byte a cell
    let on = job(PREPARE, &blocks_prep(64, 24, 10, 20, 640, 480, DARK).build(&src)).unwrap();
    assert_eq!(&on[..4], b"JIT2");
    assert_eq!(&on[4..off.len()], &off[4..], "the same runs");
    assert_eq!(on.len(), off.len() + 64 * 24);
    assert_eq!(jit_runs_end(&on), off.len());
    assert!(on[off.len()..].iter().all(|&b| b <= 32));
    // a picture narrower and lower than its box (2.4 x 1.5 cells in 4 x 3): the cells past it are spaces
    let white: Vec<u8> = [255u8, 255, 255, 255].repeat(24 * 30);
    let small = png_of(24, 30, &white);
    let o = job(PREPARE, &blocks_prep(4, 3, 10, 20, 24, 30, DARK).build(&small)).unwrap();
    assert_eq!(&o[..4], b"JIT2");
    assert_eq!(&o[jit_runs_end(&o)..], &[9, 9, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0], "full blocks where it is, the upper half where it ends, spaces past it");
    // the same in black over white: the samples past the picture are the canvas colour, whatever it is
    let black = png_of(24, 30, &[0u8, 0, 0, 255].repeat(24 * 30));
    let o = job(PREPARE, &blocks_prep(4, 3, 10, 20, 24, 30, WHITE).build(&black)).unwrap();
    assert_eq!(&o[jit_runs_end(&o)..], &[9, 9, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0], "black over white: the same cells");
    // mode static with the flag set: the bytes of the same request without it, in either medium
    for medium in [0u8, 1] {
        let mut a = Prep::natural(160, 120);
        a.medium = medium;
        let mut b = a.clone();
        b.flags |= 16;
        let src = fixture("photo.jpg");
        let (oa, ob) = (job(PREPARE, &a.build(&src)).unwrap(), job(PREPARE, &b.build(&src)).unwrap());
        if medium == 1 {
            assert_eq!(oa, ob, "mode static ignores the flag");
        } else {
            let (ga, gb) = (parse_graphics(&oa), parse_graphics(&ob));
            assert_eq!((ga.kind, ga.nframes, ga.frames.len()), (gb.kind, gb.nframes, gb.frames.len()), "mode static ignores the flag");
            unlink(&ga.names);
            unlink(&gb.names);
        }
    }
}

fn rows_of_text(b: &[u8], cols: usize) -> String {
    let mut s = String::new();
    for row in b.chunks(cols) {
        for &k in row {
            s.push(if k == 0 { ' ' } else { char::from_u32(0x257f + k as u32).unwrap() });
        }
        s.push('\n');
    }
    s
}

/// The answer for a picture in a box of `cols` x `rows` cells of 10 x 20 pixels that it fills: the two colours of
/// every cell (upper, lower; from the runs), row by row, and the characters.
fn picture_answer(name: &str, cols: u16, rows: u16, canvas: u32) -> (Vec<([u8; 3], [u8; 3])>, Vec<u8>) {
    let src = fixture(name);
    let p = blocks_prep(cols, rows, 10, 20, cols as u32 * 10, rows as u32 * 20, canvas);
    let o = job(PREPARE, &p.build(&src)).unwrap_or_else(|m| panic!("PREPARE of {name} failed: {m}"));
    assert_eq!(&o[..4], b"JIT2");
    let at = jit_runs_end(&o);
    assert_eq!(o.len() - at, cols as usize * rows as usize);
    let mut runs = o[..at].to_vec();
    runs[3] = b'1';
    let (_, _, text) = parse_text(&runs);
    let colours: Vec<([u8; 3], [u8; 3])> = text.iter().flat_map(|row| row.iter().flat_map(|r| std::iter::repeat((r.1, r.2)).take(r.0 as usize))).collect();
    assert_eq!(colours.len(), cols as usize * rows as usize);
    (colours, o[at..].to_vec())
}

/// The characters of a picture in a box of `cols` x `rows` cells of 10 x 20 pixels that it fills.
fn picture_blocks(name: &str, cols: u16, rows: u16, canvas: u32) -> Vec<u8> {
    picture_answer(name, cols, rows, canvas).1
}

/// Equal to the golden of the picture (UTF-8 rows, `tests/fixtures/images/blocks_<picture>_<cols>x<rows>_<canvas>.txt`);
/// `JNV_BLOCKS_WRITE=1` makes it. (They sit beside the other image fixtures: a folder of their own would make
/// `tests/fixtures/images` hold a folder, and the layout audit then refuses every file it holds.)
fn golden(stem: &str, b: &[u8], cols: u16, rows: u16, canvas: u32) {
    let path = format!("{}/../../tests/fixtures/images/blocks_{stem}_{cols}x{rows}_{canvas:06x}.txt", env!("CARGO_MANIFEST_DIR"));
    let text = rows_of_text(b, cols as usize);
    if std::env::var("JNV_BLOCKS_WRITE").as_deref() == Ok("1") {
        std::fs::write(&path, &text).unwrap();
        return;
    }
    let want = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("golden {path}: {e}"));
    assert_eq!(text, want, "{stem} over {canvas:06x} differs from its golden {path}");
}

fn count_of(b: &[u8], f: impl Fn(u8) -> bool) -> usize {
    b.iter().filter(|&&k| f(k)).count()
}

#[test]
fn blocks_pictures() {
    // plot.png, 64 x 24, over the dark canvas: the curves and frame are shapes, the paper is full blocks
    let dark = picture_blocks("plot.png", 64, 24, DARK);
    for col in 9..=58 {
        assert!((4..=20).any(|r| dark[r * 64 + col] != 9 && dark[r * 64 + col] != 0), "column {col} holds a shape in rows 4 to 20");
    }
    let full = count_of(&dark, |k| k == 9) as f64 / dark.len() as f64;
    assert!((0.45..=0.70).contains(&full), "full blocks are {:.1} % of the plot over the dark canvas", full * 100.0);
    golden("plot", &dark, 64, 24, DARK);
    // over white: the paper stays paper
    let light = picture_blocks("plot.png", 64, 24, WHITE);
    for col in 9..=58 {
        assert!((4..=20).any(|r| light[r * 64 + col] != 0), "column {col} holds a mark over white in rows 4 to 20");
    }
    let blank = count_of(&light, |k| k == 0) as f64 / light.len() as f64;
    assert!((0.45..=0.70).contains(&blank), "spaces are {:.1} % of the plot over white", blank * 100.0);
    golden("plot", &light, 64, 24, WHITE);
    // photo.jpg, 75 x 50: its areas show as tones
    let photo = picture_blocks("photo.jpg", 75, 50, DARK);
    for r in 0..50 {
        assert!(photo[r * 75..(r + 1) * 75].iter().any(|&k| k != 0), "row {r} of the photograph is not blank");
    }
    let tones = TONES.iter().filter(|&&t| photo.contains(&t)).count();
    assert!(tones >= 4, "{tones} of the five tones occur");
    let shapes = count_of(&photo, |k| !TONES.contains(&k)) as f64 / photo.len() as f64;
    assert!(shapes < 0.05, "shapes are {:.1} % of the photograph", shapes * 100.0);
    golden("photo", &photo, 75, 50, DARK);
    // a transparent picture and a GIF's first frame
    let alpha = picture_blocks("alpha.png", 40, 12, DARK);
    assert!(count_of(&alpha, |k| k != 0) >= 150, "alpha.png: {} cells shown", count_of(&alpha, |k| k != 0));
    golden("alpha", &alpha, 40, 12, DARK);
    let demo = picture_blocks("demo.gif", 60, 20, DARK);
    assert!(count_of(&demo, |k| k != 0) >= 300, "demo.gif: {} cells shown", count_of(&demo, |k| k != 0));
    golden("demo", &demo, 60, 20, DARK);
    // the plot over a tinted light canvas (Gruvbox light): a grey line on white paper is ink on its darker side
    let tinted = picture_blocks("plot.png", 64, 24, 0xfbf1c7);
    golden("plot", &tinted, 64, 24, 0xfbf1c7);
    // figures of pure blue (#0000ff, about as bright as a dark canvas): on a transparent figure over Neovim's dark
    // default and on a paper of Gruvbox's dark background, the curves, bars and frame inside the axes are drawn
    // (columns 9 to 55, rows 3 to 20)
    for (stem, canvas) in [("fig_blue_transparent", DARK), ("fig_blue_paper", 0x282828)] {
        let b = picture_blocks(&format!("blocks_{stem}.png"), 64, 24, canvas);
        let inside = (3..=20).flat_map(|r| (9..=55).map(move |c| (r, c))).filter(|&(r, c)| b[r * 64 + c] != 0).count();
        assert!(inside >= 250, "{stem} over {canvas:06x}: {inside} cells inside the axes are not a space");
        golden(stem, &b, 64, 24, canvas);
    }
    // red and blue bars that touch, transparent, over black: each bar and the edge between them
    let bars = picture_blocks("blocks_fig_bars_rb.png", 64, 24, 0x000000);
    golden("fig_bars_rb", &bars, 64, 24, 0x000000);
    // a grid at alpha 0.3 over white: its faint lines are marks on flat paper
    let grid = picture_blocks("blocks_fig_grid_faint.png", 64, 24, WHITE);
    assert!(count_of(&grid, |k| k != 0) >= 700, "fig_grid_faint over white: {} cells not a space", count_of(&grid, |k| k != 0));
    golden("fig_grid_faint", &grid, 64, 24, WHITE);
    // 30 paths at alpha 0.1 on white paper over the dark canvas: the strands are marks on the paper's full blocks
    let paths = picture_blocks("blocks_fig_paths_faint.png", 64, 24, DARK);
    assert!(count_of(&paths, |k| k != 9) >= 450, "fig_paths_faint over {DARK:06x}: {} cells not a full block", count_of(&paths, |k| k != 9));
    golden("fig_paths_faint", &paths, 64, 24, DARK);
}

/// The 14 backgrounds of colour schemes: Neovim's dark and light defaults, black, white, Gruvbox dark and light,
/// Solarized dark and light, Catppuccin Mocha and Latte, Tokyo Night, Nord, Dracula, GitHub dark.
const SCHEME_CANVASES: [u32; 14] =
    [0x14161b, 0xe0e2ea, 0x000000, 0xffffff, 0x282828, 0xfbf1c7, 0x002b36, 0xfdf6e3, 0x1e1e2e, 0xeff1f5, 0x1a1b26, 0x2e3440, 0x282a36, 0x0d1117];

/// What a picture is to the measures against the released version.
#[derive(Clone, Copy, PartialEq)]
enum Picture {
    /// lines, fills and text, at the box of its released rows
    Figure,
    /// a photograph, a colour map or a gradient, at the box of its released rows
    Field,
    /// a figure at another box than 64 x 24 (half and one and a half of it), with the released rows at that box
    FigureAtAnotherBox,
}

/// The pictures compared with the released version, each with the box its released rows were made at
/// (`tests/fixtures/images/blocks_released_<stem>.txt`: the released renderer with its flags at that box, colours
/// stripped). The `blocks_fig_` pictures are matplotlib figures of 640 x 480: pure blue on a transparent figure and
/// on a paper of `1e1e2e`, yellow on white, single-letter colours as bars that touch, the default figure on nothing,
/// a grid at alpha 0.3, 30 paths at alpha 0.1, and two colour maps.
const RELEASED_BOXES: [(&str, &str, u16, u16, Picture); 20] = [
    ("plot.png", "plot", 64, 24, Picture::Figure),
    ("photo.jpg", "photo", 75, 50, Picture::Field),
    ("alpha.png", "alpha", 40, 12, Picture::Figure),
    ("demo.gif", "demo", 60, 20, Picture::Figure),
    ("wide.png", "wide", 120, 15, Picture::Field),
    ("tall.png", "tall", 30, 60, Picture::Field),
    ("pal.png", "pal", 32, 12, Picture::Field),
    ("blocks_fig_blue_transparent.png", "fig_blue_transparent", 64, 24, Picture::Figure),
    ("blocks_fig_blue_paper.png", "fig_blue_paper", 64, 24, Picture::Figure),
    ("blocks_fig_yellow_white.png", "fig_yellow_white", 64, 24, Picture::Figure),
    ("blocks_fig_bars_rgb.png", "fig_bars_rgb", 64, 24, Picture::Figure),
    ("blocks_fig_bars_rb.png", "fig_bars_rb", 64, 24, Picture::Figure),
    ("blocks_fig_bars_cymg.png", "fig_bars_cymg", 64, 24, Picture::Figure),
    ("blocks_fig_default_transparent.png", "fig_default_transparent", 64, 24, Picture::Figure),
    ("blocks_fig_grid_faint.png", "fig_grid_faint", 64, 24, Picture::Figure),
    ("blocks_fig_paths_faint.png", "fig_paths_faint", 64, 24, Picture::Figure),
    ("blocks_fig_viridis.png", "fig_viridis", 64, 24, Picture::Field),
    ("blocks_fig_magma.png", "fig_magma", 64, 24, Picture::Field),
    ("blocks_fig_grid_faint.png", "fig_grid_faint_32x12", 32, 12, Picture::FigureAtAnotherBox),
    ("blocks_fig_blue_transparent.png", "fig_blue_transparent_96x36", 96, 36, Picture::FigureAtAnotherBox),
];

/// The released rows of a picture, `rows` lines of `cols` characters (a short line padded with spaces).
fn released_rows(stem: &str, cols: u16, rows: u16) -> Vec<Vec<char>> {
    let path = format!("{}/../../tests/fixtures/images/blocks_released_{stem}.txt", env!("CARGO_MANIFEST_DIR"));
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    let released: Vec<Vec<char>> = text
        .lines()
        .take(rows as usize)
        .map(|l| {
            let mut v: Vec<char> = l.chars().take(cols as usize).collect();
            v.resize(cols as usize, ' ');
            v
        })
        .collect();
    assert_eq!(released.len(), rows as usize, "{stem}: rows of the released picture");
    released
}

/// How far a colour lies from the canvas toward the ink (in thousandths of a step of 255): its brightness toward
/// the ink, or how far its colour is from the canvas's where that is the larger. Written here apart from the library.
fn toward_ink(c: [u8; 3], canvas: u32) -> i64 {
    let y = ycc(c);
    let k = ycc(rgb(canvas));
    let o = if k[0] < 128_000 { y[0] - k[0] } else { k[0] - y[0] };
    let col = (y[1] - k[1]).abs().max((y[2] - k[2]).abs());
    if o.abs() >= col {
        o
    } else {
        col
    }
}

/// BT.601 brightness and colour axes of a colour, in thousandths of a step of 255: `[Y, Cb, Cr]`.
fn ycc(c: [u8; 3]) -> [i64; 3] {
    let (r, g, b) = (c[0] as i64, c[1] as i64, c[2] as i64);
    [299 * r + 587 * g + 114 * b, -169 * r - 331 * g + 500 * b, 500 * r - 419 * g - 81 * b]
}

fn rgb(c: u32) -> [u8; 3] {
    [(c >> 16) as u8, (c >> 8) as u8, c as u8]
}

/// An 8 x 8 grid over a picture of `cols` x `rows` cells: per region, the cells for which `f` holds.
fn region_counts(rows: &[Vec<char>], cols: usize, f: impl Fn(char) -> bool) -> [[usize; 8]; 8] {
    let mut g = [[0usize; 8]; 8];
    for (y, row) in rows.iter().enumerate() {
        for (x, &c) in row.iter().enumerate().take(cols) {
            if f(c) {
                g[(y * 8 / rows.len()).min(7)][(x * 8 / cols).min(7)] += 1;
            }
        }
    }
    g
}

#[test]
fn blocks_hold_a_mark_wherever_the_released_version_does() {
    // Two measures against the released renderer's rows at the same box, over the 14 canvases.
    // Regions: on every picture at the box of its released rows but fig_magma, no region of an 8 x 8 grid where the
    // released rows hold a mark is only spaces in the characters. (A smooth field is spaces where it passes through
    // the canvas's own colour, which the released renderer, not knowing the canvas, marked at the borders of its 16
    // colours: fig_magma's regions are printed, not asserted. At another box a region's border can fall between a
    // mark and its neighbour, so those rows are measured within one cell only.)
    // Within one cell: on every figure, at its box and at the other boxes, every cell the released rows mark has, in
    // the 3 x 3 cells around it, a cell that is not the commonest character of the characters. (Fields are printed:
    // the released renderer marked the borders of its 16 colours there.)
    let mut report = String::new();
    let (mut region_pairs, mut near_pairs, mut failures) = (0usize, 0usize, Vec::new());
    for (name, stem, cols, rows, what) in RELEASED_BOXES {
        let (c, r) = (cols as usize, rows as usize);
        let released = released_rows(stem, cols, rows);
        let marks = region_counts(&released, c, |ch| ch != ' ');
        for canvas in SCHEME_CANVASES {
            let b = picture_blocks(name, cols, rows, canvas);
            let mine: Vec<Vec<char>> = rows_of_text(&b, c).lines().map(|l| l.chars().collect()).collect();
            let used = region_counts(&mine, c, |ch| ch != ' ');
            let (mut held, mut lost) = (0, 0);
            for gy in 0..8 {
                for gx in 0..8 {
                    if marks[gy][gx] > 0 {
                        held += 1;
                        lost += (used[gy][gx] == 0) as usize;
                    }
                }
            }
            // the commonest character of the characters: the paper
            let mut counts = std::collections::BTreeMap::new();
            for &k in &b {
                *counts.entry(k).or_insert(0usize) += 1;
            }
            let paper = counts.iter().max_by_key(|(k, n)| (**n, std::cmp::Reverse(**k))).map(|(k, _)| *k).unwrap();
            let (mut released_marks, mut far) = (0, 0);
            for y in 0..r {
                for x in 0..c {
                    if released[y][x] == ' ' {
                        continue;
                    }
                    released_marks += 1;
                    let near = (y.saturating_sub(1)..(y + 2).min(r)).any(|yy| (x.saturating_sub(1)..(x + 2).min(c)).any(|xx| b[yy * c + xx] != paper));
                    far += !near as usize;
                }
            }
            report.push_str(&format!(
                "{stem} {cols}x{rows} over {canvas:06x}: {held} regions with a released mark, {lost} only spaces; {released_marks} released marks, {far} with no mark within one cell\n"
            ));
            if what != Picture::FigureAtAnotherBox && stem != "fig_magma" {
                region_pairs += 1;
                if lost > 0 {
                    failures.push(format!("{stem} over {canvas:06x}: {lost} regions the released version marks hold only spaces"));
                }
            }
            if what != Picture::Field {
                near_pairs += 1;
                if far > 0 {
                    failures.push(format!("{stem} {cols}x{rows} over {canvas:06x}: {far} released marks have no mark within one cell"));
                }
            }
        }
    }
    println!("{report}");
    assert_eq!((region_pairs, near_pairs), (238, 196), "the pairs of each measure");
    assert!(failures.is_empty(), "{} pairs fail:\n{}", failures.len(), failures.join("\n"));
}

#[test]
fn blocks_no_cell_with_content_is_a_space() {
    // On every picture and box of the measures, over the 14 canvases: a cell whose two colours (the runs of the same
    // answer) both lie a tone and 40 steps from the canvas toward the ink, by brightness or by colour, is not a space
    let mut report = String::new();
    let mut failures = Vec::new();
    let (mut pairs, mut cells) = (0usize, 0usize);
    for (name, stem, cols, rows, _) in RELEASED_BOXES {
        for canvas in SCHEME_CANVASES {
            let (colours, b) = picture_answer(name, cols, rows, canvas);
            let y = ycc(rgb(canvas))[0];
            // a tone: an eighth of the way from the canvas to the far end
            let reach = if y < 128_000 { 255_000 - y } else { y };
            let mut spaces = 0usize;
            for (i, &(upper, lower)) in colours.iter().enumerate() {
                let least = toward_ink(upper, canvas).min(toward_ink(lower, canvas));
                if 8 * (least - 40_000) >= reach && b[i] == 0 {
                    spaces += 1;
                }
            }
            pairs += 1;
            cells += colours.len();
            report.push_str(&format!("{stem} {cols}x{rows} over {canvas:06x}: {spaces} cells with content are a space\n"));
            if spaces > 0 {
                failures.push(format!("{stem} {cols}x{rows} over {canvas:06x}: {spaces}"));
            }
        }
    }
    println!("{report}{pairs} pairs, {cells} cells");
    assert_eq!(pairs, 280);
    assert!(failures.is_empty(), "cells with content that are a space, in {} pairs:\n{}", failures.len(), failures.join("\n"));
}

#[test]
fn blocks_a_cell_whose_deviations_cancel_shows_its_tone() {
    // A made cell whose deviations cancel in every shape: every sample row one grey, 120, row 4 lighter (160) and row
    // 7 darker (80) by the same 40 steps, over a dark canvas. The gate passes on rows 4 and 7, but each half, each
    // quadrant and the top row equal the mean in v, brightness and Cb, and every lower k eighths is darker than the
    // rest, so no shape has its ink toward the ink: the cell is the tone of its mean.
    let canvas = rgb(DARK);
    let mut c = [grey(120); 64];
    for x in 0..8 {
        c[8 * 4 + x] = grey(160);
        c[8 * 7 + x] = grey(80);
    }
    assert_eq!(blocks::cell(&c, canvas), 19, "the tone U+2592");
    // row 7 darker by half as much: the lower half is lighter than the rest, a shape
    for x in 0..8 {
        c[8 * 7 + x] = grey(100);
    }
    assert_eq!(blocks::cell(&c, canvas), 5, "the lower half U+2584");
}

#[test]
fn blocks_a_box_past_the_limit_is_refused() {
    // the plugin's boxes are at most 297 x 297 cells; a request for the characters of more than 400,000 cells is
    // an error in words, never a field of samples past what memory holds
    assert!(297 * 297 < blocks::MAX_CELLS && blocks::MAX_CELLS == 400_000);
    let src = png_of(2, 2, &[255u8, 255, 255, 255].repeat(4));
    let p = blocks_prep(1000, 1000, 1, 1, 1000, 1000, DARK);
    let e = job(PREPARE, &p.build(&src)).unwrap_err();
    assert!(e.contains("block characters") && e.contains("400000"), "{e}");
    // the same box without the flag is answered as before
    let mut q = p.clone();
    q.flags &= !16;
    assert_eq!(&job(PREPARE, &q.build(&src)).unwrap()[..4], b"JIT1");
    // and the largest box the plugin makes takes its characters
    let o = job(PREPARE, &blocks_prep(297, 297, 10, 20, 2970, 5940, DARK).build(&src)).unwrap();
    assert_eq!(&o[..4], b"JIT2");
    assert_eq!(o.len() - jit_runs_end(&o), 297 * 297);
}

#[test]
fn blocks_characters_take_the_field_of_their_cells() {
    // `characters` reads a field of 8 * cols x 8 * rows colours, row by row, cell by cell
    let (cols, rows) = (3usize, 2usize);
    let mut field = vec![rgb(DARK); 8 * cols * 8 * rows];
    // cell (1, 1): the lower half lit
    for y in 12..16 {
        for x in 8..16 {
            field[y * 8 * cols + x] = grey(200);
        }
    }
    let out = blocks::characters(&field, cols, rows, rgb(DARK));
    assert_eq!(out, vec![0, 0, 0, 0, 5, 0]);
}

// ------------------------------------------------------- input and errors

#[test]
fn base64_input_with_whitespace_equals_raw() {
    let src = fixture("plot.png");
    let b64 = base64::engine::general_purpose::STANDARD.encode(&src);
    let mut text = Vec::new();
    for (i, c) in b64.as_bytes().chunks(76).enumerate() {
        text.extend_from_slice(c);
        text.extend_from_slice(if i % 3 == 0 { b"\r\n" } else { b"\n" });
    }
    text.extend_from_slice(b" \t\n");
    let p = Prep::natural(320, 240).direct();
    let raw = prepare(&src, &p);
    for enc in [0u8, 2] {
        let mut pe = p.clone();
        pe.enc = enc;
        let g = prepare(&text, &pe);
        assert!(g.frames[0].1 == raw.frames[0].1, "enc {enc}: the escapes differ");
    }
    let mut pe = p.clone();
    pe.enc = 1;
    assert!(job(PREPARE, &pe.build(&text)).is_err(), "raw means raw");
    // the mime code alone decides nothing when the bytes say otherwise
    let mut pm = p.clone();
    pm.mime = 2;
    assert!(prepare(&src, &pm).frames[0].1 == raw.frames[0].1);
}

#[test]
fn garbage_gives_an_error_and_never_a_panic() {
    let mut rng = Rng(0xdead_beef);
    let png = fixture("plot.png");
    let gif = fixture("anim.gif");
    let jpg = fixture("photo.jpg");
    let mut cases: Vec<(String, Vec<u8>)> = vec![
        ("empty".into(), vec![]),
        ("one byte".into(), vec![0x89]),
        ("random 4 KiB".into(), rng.bytes(4096)),
        ("png magic then junk".into(), [&png[..8], &rng.bytes(500)[..]].concat()),
        ("png cut in half".into(), png[..png.len() / 2].to_vec()),
        ("png cut in the header".into(), png[..20].to_vec()),
        ("gif cut inside the first frame".into(), gif[..2000].to_vec()),
        ("gif magic then junk".into(), [&b"GIF89a"[..], &rng.bytes(300)[..]].concat()),
        ("jpeg cut before its frame header".into(), jpg[..150].to_vec()),
        ("jpeg magic then junk".into(), [&[0xff, 0xd8, 0xff][..], &rng.bytes(300)[..]].concat()),
        ("webp magic then junk".into(), [&b"RIFF\x20\0\0\0WEBPVP8 "[..], &rng.bytes(60)[..]].concat()),
        ("bmp magic then junk".into(), [&b"BM"[..], &rng.bytes(100)[..]].concat()),
        ("svg that is not xml".into(), b"<svg <<< not xml".to_vec()),
        ("text".into(), b"hello, this is not an image".to_vec()),
        ("base64 of junk".into(), base64::engine::general_purpose::STANDARD.encode(rng.bytes(300)).into_bytes()),
    ];
    // a PNG header claiming 100000 x 100000 pixels (valid CRC): refused before any allocation
    let mut ihdr = Vec::new();
    ihdr.extend_from_slice(b"IHDR");
    ihdr.extend_from_slice(&100_000u32.to_be_bytes());
    ihdr.extend_from_slice(&100_000u32.to_be_bytes());
    ihdr.extend_from_slice(&[8, 6, 0, 0, 0]);
    let mut bomb = b"\x89PNG\r\n\x1a\n".to_vec();
    bomb.extend_from_slice(&13u32.to_be_bytes());
    bomb.extend_from_slice(&ihdr);
    bomb.extend_from_slice(&crc32(&ihdr).to_be_bytes());
    bomb.extend_from_slice(&[0, 0, 0, 0, b'I', b'E', b'N', b'D', 0xae, 0x42, 0x60, 0x82]);
    cases.push(("png of 100000x100000".into(), bomb));
    for (name, src) in &cases {
        let r = std::panic::catch_unwind(|| {
            (job(PROBE, &probe_req(src, 0, SNIFF)), job(PREPARE, &Prep::natural(10, 10).build(src)))
        });
        let (pr, pp) = r.unwrap_or_else(|_| panic!("{name}: panicked"));
        // PROBE may succeed on a header that is fine (png cut in half); PREPARE of a broken image never does
        if let Err(m) = &pr {
            assert!(!m.is_empty(), "{name}: probe error without a message");
        }
        match pp {
            // a decoder reads memory, so no error it tells holds an OS error: that text is the C library's
            // (`strerror`), which a worker never asks for (`jobs::os_error_text`)
            Err(m) => {
                assert!(!m.is_empty(), "{name}: empty message");
                assert!(!m.contains("os error"), "{name}: an OS error told by a decoder of memory: {m}");
            }
            Ok(_) => panic!("{name}: PREPARE accepted garbage"),
        }
    }
    // requests that are wrong
    for bad in [&b""[..], b"JIQ1", b"XXXX\0\0\0\0", &Prep::natural(1, 1).build(&png)[..30]] {
        assert!(job(PREPARE, bad).is_err());
        assert!(job(PROBE, bad).is_err());
    }
    let mut r = Prep::natural(10, 10).build(&png);
    r[4] = 9; // a version that does not exist
    assert!(job(PREPARE, &r).unwrap_err().contains("version"));
    // a source pointer of null with a length
    let mut r = Prep::natural(10, 10).build(&png);
    r[8..16].copy_from_slice(&0u64.to_le_bytes());
    assert!(job(PREPARE, &r).is_err());
    // sizes that do not fit
    let mut p = Prep::natural(10, 10);
    p.cols = 0;
    assert!(job(PREPARE, &p.build(&png)).is_err());
    let mut p = Prep::natural(640, 480);
    p.disp_w = 641;
    assert!(job(PREPARE, &p.build(&png)).unwrap_err().contains("canvas"));
    let mut p = Prep::natural(640, 480);
    p.ids.clear();
    assert!(job(PREPARE, &p.build(&png)).is_err());
}

#[test]
fn a_cancelled_prepare_stops() {
    let src = fixture("anim.gif");
    let mut p = Prep::natural(480, 320);
    p.mode = 1;
    p.ids = (1..=16).collect();
    let cancel = AtomicBool::new(true);
    let r = run(PREPARE, &p.build(&src), &JobCx { cancel: &cancel, on_worker: true, shm: None });
    assert_eq!(r, Err(JobErr::Cancelled));
}

// -------------------------------------------------------------------- svg

#[test]
fn an_svg_probe_asks_for_a_worker() {
    let src = fixture("shapes.svg");
    let p = parse_probe(&bounded(PROBE, &probe_req(&src, 0, SNIFF)).unwrap());
    assert_eq!((p.format, p.need_async, p.w, p.h), (SVG, true, 0, 0));
    assert_eq!(p.hash, xxhash_rust::xxh3::xxh3_64(&src));
    // on a worker it is parsed: viewBox 100x60, width 75pt is 100 px at 96 dpi
    let p = parse_probe(&job(PROBE, &probe_req(&src, 0, SNIFF)).unwrap());
    assert_eq!((p.format, p.animated, p.need_async, p.w, p.h, p.frames), (SVG, false, false, 100, 60, 1));
    let t = fixture("text.svg");
    let p = probe(&t);
    assert_eq!((p.format, p.w, p.h), (SVG, 120, 40));
    // by mime code alone (no `<svg` in the first bytes) it is an SVG too
    let odd = b"<!-- c --><svg xmlns=\"http://www.w3.org/2000/svg\" width=\"30\" height=\"20\"/>".to_vec();
    let p = parse_probe(&job(PROBE, &probe_req(&odd, 0, SVG)).unwrap());
    assert_eq!((p.format, p.w, p.h), (SVG, 30, 20));
}

#[test]
fn svg_shapes_match_a_pillow_drawing() {
    let src = fixture("shapes.svg");
    for (w, h) in [(200u32, 120u32), (100, 60)] {
        let (_, canvas) = canvas_of(&src, &Prep::natural(w, h));
        let (rw, rh, want) = fixture_rgba(&format!("ref_shapes_draw_{w}x{h}.png"));
        assert_eq!((rw, rh), (w, h));
        let s = ssim_rgba(&canvas, &want, w as usize, h as usize);
        assert!(s >= 0.97, "shapes.svg at {w}x{h}: SSIM {s:.4}");
        eprintln!("ssim shapes.svg {w}x{h} = {s:.4}");
    }
}

#[test]
fn svg_text_renders_with_or_without_fonts_on_the_machine() {
    let src = fixture("text.svg");
    let (g, canvas) = canvas_of(&src, &Prep::natural(240, 80));
    assert_eq!(g.kind, 0);
    // the background rect covers the canvas
    assert!(near(px(&canvas, 240, 1, 1), [0xf4, 0xf4, 0xf0, 255], 1));
    // the sans-serif text is drawn (dark pixels on the light rect), on a machine with no fonts too
    let dark = canvas.chunks_exact(4).filter(|p| p[0] < 0x60 && p[1] < 0x60 && p[2] < 0x60).count();
    assert!(dark > 40, "the text left {dark} dark pixels");
}

#[test]
fn a_prepare_for_a_dark_canvas_draws_an_svg_on_its_dark_side() {
    // flags bit 2: the scheme the image is shown in is dark (the wire format)
    assert_eq!(jupynvim::image::wire::FLAG_DARK, 4);
    let src = b"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"40\" style=\"color-scheme: light dark\">\
        <style>@media (prefers-color-scheme: dark) { .m { fill: #0000ff } }</style>\
        <rect width=\"20\" height=\"40\" style=\"fill: light-dark(#00ff00, #0000ff)\"/><rect class=\"m\" x=\"20\" width=\"20\" height=\"40\" fill=\"#00ff00\"/></svg>";
    let light = Prep::natural(40, 40);
    let dark = Prep { flags: light.flags | 4, ..Prep::natural(40, 40) };
    let (_, l) = canvas_of(src, &light);
    let (_, d) = canvas_of(src, &dark);
    for x in [10, 30] {
        assert_eq!(px(&l, 40, x, 20), [0, 255, 0, 255], "light, x = {x}");
        assert_eq!(px(&d, 40, x, 20), [0, 0, 255, 255], "dark, x = {x}");
    }
}

#[test]
fn svg_file_references_are_refused() {
    let wide = format!("{}/../../tests/fixtures/images/wide.png", env!("CARGO_MANIFEST_DIR"));
    let wide = std::fs::canonicalize(wide).unwrap();
    let wide = wide.to_str().unwrap();
    let mk = |href: &str| {
        format!(
            "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" \
             viewBox=\"0 0 40 20\" width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\" fill=\"#fff\"/>\
             <image x=\"0\" y=\"0\" width=\"40\" height=\"20\" preserveAspectRatio=\"none\" xlink:href=\"{href}\"/></svg>"
        )
        .into_bytes()
    };
    let white = |c: &[u8]| c.chunks_exact(4).all(|p| p == [255, 255, 255, 255]);
    for href in [format!("file://{wide}"), format!("file:{wide}"), wide.to_string(), "./wide.png".to_string(), "../wide.png".to_string()] {
        let (g, canvas) = canvas_of(&mk(&href), &Prep::natural(40, 20));
        assert_eq!(g.kind, 0);
        assert!(white(&canvas), "{href}: a file was read");
    }
    // control: the same picture as a data: URI does draw
    let data = format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(fixture("wide.png")));
    let (_, canvas) = canvas_of(&mk(&data), &Prep::natural(40, 20));
    assert!(!white(&canvas), "a data: href must still render");
}

// -------------------------------------------------------------------- tty

#[test]
fn tty_size_of_a_child_on_a_pty() {
    // the pty with a window size set from the master side
    let mut master = 0;
    let mut slave = 0;
    let mut ws = libc::winsize { ws_row: 37, ws_col: 101, ws_xpixel: 1010, ws_ypixel: 740 };
    unsafe {
        assert_eq!(libc::openpty(&mut master, &mut slave, std::ptr::null_mut(), std::ptr::null_mut(), &mut ws), 0);
    }
    let mut cmd = std::process::Command::new("sleep");
    cmd.arg("60");
    unsafe {
        cmd.pre_exec(move || {
            libc::setsid();
            if libc::ioctl(slave, libc::TIOCSCTTY as _, 0) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            for fd in 0..3 {
                libc::dup2(slave, fd);
            }
            if slave > 2 {
                libc::close(slave);
            }
            libc::close(master);
            Ok(())
        });
    }
    let mut child = cmd.spawn().expect("spawn sleep");
    let pid = child.id();
    unsafe { libc::close(slave) };
    // give the child time to exec (setsid and TIOCSCTTY ran before exec)
    let r = bounded(TTY_SIZE, &pid.to_le_bytes());
    let _ = child.kill();
    let _ = child.wait();
    unsafe { libc::close(master) };
    let o = r.expect("TTY_SIZE of the child");
    assert_eq!(o.len(), 8);
    assert_eq!((u16le(&o, 0), u16le(&o, 2), u16le(&o, 4), u16le(&o, 6)), (37, 101, 1010, 740));
}

#[test]
fn tty_size_errors() {
    // no such process
    let m = bounded(TTY_SIZE, &0x7fff_fff0u32.to_le_bytes()).unwrap_err();
    assert!(m.starts_with("TTY_SIZE: no process"), "{m}");
    let m = bounded(TTY_SIZE, b"abc").unwrap_err();
    assert!(m.contains("4 bytes"), "{m}");
    // a process with no terminal at all
    let mut cmd = std::process::Command::new("sleep");
    cmd.arg("60").stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    let mut child = cmd.spawn().unwrap();
    let r = bounded(TTY_SIZE, &child.id().to_le_bytes());
    let _ = child.kill();
    let _ = child.wait();
    let m = r.expect_err("a process without a terminal has no size");
    assert!(m.starts_with("TTY_SIZE:") && m.contains("no terminal"), "{m}");
}

// ---------------------------------------------------------- the C boundary

#[test]
fn through_the_c_boundary() {
    use jupynvim::runtime::abi::{JnvBuf, JnvDone, OK};
    use std::ffi::c_char;
    use std::ptr::null_mut;
    static LOCK: Mutex<()> = Mutex::new(());
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        let mut err: *mut JnvBuf = null_mut();
        let ctx = jupynvim::jnv_open(2, &mut err);
        assert!(!ctx.is_null());
        let src = fixture("plot.png");
        // PROBE as jnv_call
        let req = probe_req(&src, 0, SNIFF);
        let mut out: *mut JnvBuf = null_mut();
        let st = jupynvim::jnv_call(ctx, PROBE, req.as_ptr() as *const c_char, req.len(), &mut out);
        assert_eq!(st, OK);
        let o = std::slice::from_raw_parts((*out).ptr, (*out).len).to_vec();
        jupynvim::jnv_buf_free(out);
        assert_eq!(parse_probe(&o).w, 640);
        // PREPARE as a submitted job: the source is read in place by a worker
        let req = Prep::natural(640, 480).build(&src);
        let mut job = 0u64;
        let st = jupynvim::jnv_submit(ctx, PREPARE, 1, req.as_ptr() as *const c_char, req.len(), &mut job);
        assert_eq!(st, OK);
        let mut done = [JnvDone { job: 0, kind: 0, status: -1, result: null_mut() }; 4];
        let t = std::time::Instant::now();
        let mut n = 0;
        while n == 0 {
            n = jupynvim::jnv_poll(ctx, done.as_mut_ptr(), 4);
            assert!(t.elapsed().as_secs() < 20, "the job never finished");
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        assert_eq!((done[0].job, done[0].kind, done[0].status), (job, PREPARE, OK));
        let r = &*done[0].result;
        let o = std::slice::from_raw_parts(r.ptr, r.len).to_vec();
        jupynvim::jnv_buf_free(done[0].result);
        let g = parse_graphics(&o);
        assert_eq!(g.nframes, 1);
        assert_eq!(unlink(&g.names), 1);
        jupynvim::jnv_close(ctx);
    }
}

// ------------------------------------------------------ minors of the fix round

/// m1: a GIF whose trailer is missing, or that has zero padding or junk after
/// its last frame, animates every complete frame (as browsers play it).
#[test]
fn a_gif_without_its_trailer_or_with_padding_animates_every_frame() {
    let orig = fixture("once.gif");
    assert_eq!(orig.last(), Some(&0x3b), "once.gif ends with its trailer");
    let body = &orig[..orig.len() - 1];
    let mut variants: Vec<(&str, Vec<u8>)> = vec![("no trailer", body.to_vec())];
    let mut zeros = body.to_vec();
    zeros.extend_from_slice(&[0u8; 37]);
    variants.push(("zero padding instead of the trailer", zeros));
    let mut after = orig.clone();
    after.extend_from_slice(&[0u8; 100]);
    variants.push(("zero padding after the trailer", after));
    let mut junk = body.to_vec();
    junk.extend_from_slice(b"\x00\x13\x37 junk that is no block");
    variants.push(("junk after the last frame", junk));
    for (what, src) in variants {
        // the header scan counts all four frames
        let pr = probe(&src);
        assert_eq!((pr.format, pr.animated, pr.frames), (3, true, 4), "{what}: probe");
        // animate mode: four frames, none lost to a decoder error at the end
        let mut p = Prep::natural(120, 80);
        p.mode = 1;
        p.ids = vec![1, 2, 3, 4];
        let g = parse_graphics(&job(PREPARE, &p.build(&src)).unwrap_or_else(|m| panic!("{what}: PREPARE failed: {m}")));
        assert_eq!((g.kind, g.nframes), (1, 4), "{what}");
        unlink(&g.names);
        // static mode shows the first frame
        let (g, c) = canvas_of(&src, &Prep::natural(120, 80));
        assert_eq!(g.nframes, 1, "{what}");
        assert!(px(&c, 120, 0, 0)[3] == 255, "{what}");
    }
    // a GIF cut inside its first frame is not turned into a blank animation:
    // it is an error or shows what decoded, never zero frames
    let cut = &orig[..orig.len() / 3];
    let mut p = Prep::natural(120, 80);
    p.mode = 1;
    p.ids = vec![1, 2, 3, 4];
    if let Ok(o) = job(PREPARE, &p.build(cut)) {
        let g = parse_graphics(&o);
        assert!(g.nframes >= 1);
        unlink(&g.names);
    }
}

/// m2: an APNG whose default image is not part of the animation shows its
/// first animation frame when it is shown still (static and text mode).
#[test]
fn an_apng_with_a_hidden_default_image_shows_its_first_animation_frame() {
    let src = fixture("apng_hidden.png");
    // the header says so: three animation frames, the default image extra
    let pr = probe(&src);
    assert_eq!((pr.format, pr.animated, pr.frames, pr.loops), (1, true, 3, 0));
    // static: the first animation frame (a gradient from (0, 60, 255)), not the red default image
    let (g, c) = canvas_of(&src, &Prep::natural(120, 80));
    assert_eq!(g.nframes, 1);
    assert!(near(px(&c, 120, 0, 0), [0, 60, 255, 255], 2), "static: {:?}", px(&c, 120, 0, 0));
    assert!(near(px(&c, 120, 117, 40), [246, 60, 9, 255], 2), "static: {:?}", px(&c, 120, 117, 40));
    // text mode: the same pixels, cells of 1 x 2 pixels
    let o = job(PREPARE, &text_prep(120, 40, 1, 2, 120, 80, 0xffffff).build(&src)).unwrap();
    let (_, _, runs) = parse_text(&o);
    assert_eq!(runs[0][0].1, [0, 60, 255], "text: the top pixel of the first cell");
    assert_eq!(runs[0][0].2, [0, 60, 255], "text: the bottom pixel of the first cell");
    // animate mode plays the three animation frames and never the default image
    let mut p = Prep::natural(120, 80);
    p.mode = 1;
    p.ids = vec![1, 2, 3];
    let g = prepare(&src, &p);
    assert_eq!((g.kind, g.nframes), (1, 3));
    let f0 = read_shm(&g.names[0], 120 * 80 * 4);
    assert!(near(px(&f0, 120, 0, 0), [0, 60, 255, 255], 2));
    unlink(&g.names);
}

/// m3: base64 text of a GIF or an animated WebP longer than the header prefix
/// is not decoded on the calling thread: `jnv_call` answers need_async (with
/// the format and the hash), a worker answers in full. A still WebP never
/// needs the whole file.
#[test]
fn long_base64_gifs_and_animated_webps_ask_for_a_worker() {
    use base64::engine::general_purpose::STANDARD;
    // a chunk the format ignores, so the file is long without a new picture
    let padded = |mut b: Vec<u8>, extra: usize| {
        let mut chunk = b"JNVX".to_vec();
        chunk.extend_from_slice(&(extra as u32).to_le_bytes());
        chunk.resize(chunk.len() + extra, 0x5a);
        b.extend_from_slice(&chunk);
        let riff = (b.len() - 8) as u32;
        b[4..8].copy_from_slice(&riff.to_le_bytes());
        b
    };
    // the name, the file, whether it asks for a worker, and the width, height and frame count of its answer
    type Case = (&'static str, Vec<u8>, bool, u32, u32, u32);
    let cases: Vec<Case> = vec![
        ("anim.gif", fixture("anim.gif"), true, 480, 320, 16),
        ("padded animated webp", padded(fixture("anim.webp"), 300_000), true, 160, 120, 8),
        ("padded still webp", padded(fixture("still.webp"), 300_000), false, 160, 120, 1),
    ];
    for (name, raw, asks, w, h, frames) in cases {
        let text = STANDARD.encode(&raw);
        assert!(text.len() > 262_144, "{name}: the text is longer than the prefix");
        let req = probe_req(text.as_bytes(), 0, SNIFF);
        let on_main = parse_probe(&bounded(PROBE, &req).unwrap());
        assert_eq!(on_main.need_async, asks, "{name}: need_async under jnv_call");
        assert_eq!(on_main.hash, xxhash_rust::xxh3::xxh3_64(text.as_bytes()), "{name}: the hash is always there");
        if asks {
            assert_eq!((on_main.w, on_main.h, on_main.frames), (0, 0, 0), "{name}: nothing else is known yet");
        } else {
            assert_eq!((on_main.w, on_main.h, on_main.frames), (w, h, 1), "{name}: answered at once");
        }
        // on a worker: the full answer, equal to the raw file's
        let on_worker = parse_probe(&job(PROBE, &req).unwrap());
        let from_raw = probe(&raw);
        assert!(!on_worker.need_async, "{name}");
        assert_eq!((on_worker.w, on_worker.h, on_worker.frames), (w, h, frames), "{name}");
        assert_eq!(
            (on_worker.w, on_worker.h, on_worker.frames, on_worker.loops),
            (from_raw.w, from_raw.h, from_raw.frames, from_raw.loops),
            "{name}"
        );
    }
    // a short base64 GIF (under the prefix) is read at once
    let short = STANDARD.encode(fixture("once.gif"));
    let p = parse_probe(&bounded(PROBE, &probe_req(short.as_bytes(), 0, SNIFF)).unwrap());
    assert_eq!((p.need_async, p.frames), (false, 4));
}

/// The Display P3 colour of the test: P3 to sRGB through XYZ (D65), written
/// from the primaries (no colour engine), for 8-bit channels.
fn p3_to_srgb(c: [u8; 3]) -> [u8; 3] {
    let lin = |v: u8| {
        let x = v as f64 / 255.0;
        if x <= 0.04045 {
            x / 12.92
        } else {
            ((x + 0.055) / 1.055).powf(2.4)
        }
    };
    let enc = |x: f64| {
        let x = x.clamp(0.0, 1.0);
        let v = if x <= 0.0031308 { x * 12.92 } else { 1.055 * x.powf(1.0 / 2.4) - 0.055 };
        (v * 255.0).round() as u8
    };
    let (r, g, b) = (lin(c[0]), lin(c[1]), lin(c[2]));
    // Display P3 to XYZ (D65)
    let x = 0.4865709 * r + 0.2656677 * g + 0.1982173 * b;
    let y = 0.2289746 * r + 0.6917385 * g + 0.0792869 * b;
    let z = 0.0451134 * g + 1.0439444 * b;
    // XYZ (D65) to linear sRGB
    let sr = 3.2404542 * x - 1.5371385 * y - 0.4985314 * z;
    let sg = -0.9692660 * x + 1.8760108 * y + 0.0415560 * z;
    let sb = 0.0556434 * x - 0.2040259 * y + 1.0572252 * z;
    [enc(sr), enc(sg), enc(sb)]
}

/// `src` (a PNG) with an ICC profile in an iCCP chunk right after IHDR.
fn png_with_profile(src: &[u8], profile: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let mut z = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
    z.write_all(profile).unwrap();
    let mut data = b"icc\0\0".to_vec();
    data.extend_from_slice(&z.finish().unwrap());
    let at = 8 + 12 + 13;
    let mut out = src[..at].to_vec();
    out.extend_from_slice(&png_chunk(b"iCCP", &data));
    out.extend_from_slice(&src[at..]);
    out
}

/// `src` (a JPEG with a JFIF header) with the profile in an APP2 segment.
fn jpeg_with_profile(src: &[u8], profile: &[u8]) -> Vec<u8> {
    assert_eq!(&src[..4], &[0xff, 0xd8, 0xff, 0xe0], "a JFIF JPEG");
    let app0 = 4 + u16::from_be_bytes([src[4], src[5]]) as usize;
    let mut seg = b"ICC_PROFILE\0\x01\x01".to_vec();
    seg.extend_from_slice(profile);
    let mut out = src[..app0].to_vec();
    out.extend_from_slice(&[0xff, 0xe2]);
    out.extend_from_slice(&((seg.len() + 2) as u16).to_be_bytes());
    out.extend_from_slice(&seg);
    out.extend_from_slice(&src[app0..]);
    out
}

fn jpeg_of(w: u32, h: u32, rgb: &[u8]) -> Vec<u8> {
    let im = image::RgbImage::from_raw(w, h, rgb.to_vec()).expect("rgb size");
    let mut out = std::io::Cursor::new(Vec::new());
    let enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 100);
    im.write_with_encoder(enc).unwrap();
    out.into_inner()
}

/// The canvas of `src` drawn 1:1.
fn canvas_1to1(src: &[u8], w: u32, h: u32) -> Vec<u8> {
    canvas_of(src, &Prep::natural(w, h)).1
}

fn assert_converted(tagged: &[u8], untagged: &[u8], what: &str) {
    assert_eq!(tagged.len(), untagged.len(), "{what}");
    let mut changed = 0;
    for (i, (t, u)) in tagged.chunks_exact(4).zip(untagged.chunks_exact(4)).enumerate() {
        assert_eq!(t[3], u[3], "{what}: alpha of pixel {i} is kept");
        let want = p3_to_srgb([u[0], u[1], u[2]]);
        for k in 0..3 {
            assert!(
                (t[k] as i32 - want[k] as i32).abs() <= 2,
                "{what}: pixel {i} channel {k}: got {:?} want {:?} (untagged {:?})",
                &t[..3],
                want,
                &u[..3]
            );
        }
        if (0..3).any(|k| (t[k] as i32 - u[k] as i32).abs() > 8) {
            changed += 1;
        }
    }
    // the profile made a difference: saturated colours move by more than the tolerance
    assert!(changed >= 3, "{what}: only {changed} pixels moved");
}

/// m5: an embedded ICC profile (Display P3) converts to the sRGB colour a
/// browser shows; sRGB-tagged and untagged images stay as they are, byte for byte.
#[test]
fn an_embedded_display_p3_profile_is_converted_to_srgb() {
    let p3 = moxcms::ColorProfile::new_display_p3().encode().expect("a P3 profile");
    let srgb = moxcms::ColorProfile::new_srgb().encode().expect("an sRGB profile");
    // 8 x 2 patches: saturated and ordinary colours, three of them translucent
    let colours: [[u8; 4]; 16] = [
        [255, 0, 0, 255],
        [0, 255, 0, 255],
        [0, 0, 255, 255],
        [255, 255, 0, 255],
        [200, 80, 40, 255],
        [20, 140, 220, 255],
        [128, 128, 128, 255],
        [255, 255, 255, 255],
        [10, 200, 120, 255],
        [240, 30, 160, 255],
        [255, 0, 0, 100],
        [0, 255, 0, 40],
        [90, 60, 200, 128],
        [0, 0, 0, 255],
        [250, 250, 20, 255],
        [60, 220, 250, 255],
    ];
    let rgba: Vec<u8> = colours.iter().flatten().copied().collect();
    let plain = png_of(8, 2, &rgba);
    let base = canvas_1to1(&plain, 8, 2);
    // untagged: taken as sRGB, nothing changes (the canvas is the pixels)
    assert_eq!(base, rgba);
    // Display P3 tagged PNG
    let tagged = png_with_profile(&plain, &p3);
    assert_converted(&canvas_1to1(&tagged, 8, 2), &base, "PNG");
    // sRGB tagged PNG: byte for byte the untagged canvas
    assert_eq!(canvas_1to1(&png_with_profile(&plain, &srgb), 8, 2), base, "sRGB-tagged PNG");
    // JPEG: 16 x 16 patches of the opaque colours
    let mut rgb = Vec::new();
    for y in 0..16usize {
        for x in 0..16usize {
            let c = colours[(y / 8) * 8 + x / 2];
            rgb.extend_from_slice(&[c[0], c[1], c[2]]);
        }
    }
    let jpeg = jpeg_of(16, 16, &rgb);
    let jbase = canvas_1to1(&jpeg, 16, 16);
    assert_converted(&canvas_1to1(&jpeg_with_profile(&jpeg, &p3), 16, 16), &jbase, "JPEG");
    assert_eq!(canvas_1to1(&jpeg_with_profile(&jpeg, &srgb), 16, 16), jbase, "sRGB-tagged JPEG");
    // an animated frame too: an APNG with the profile, every frame converted
    let apng = fixture("apng.png");
    let tagged = png_with_profile(&apng, &p3);
    let mut p = Prep::natural(120, 80);
    p.mode = 1;
    p.ids = (1..=6).collect();
    let (g_plain, g_tagged) = (prepare(&apng, &p), prepare(&tagged, &p));
    for k in 0..6 {
        let a = read_shm(&g_plain.names[k], 120 * 80 * 4);
        let b = read_shm(&g_tagged.names[k], 120 * 80 * 4);
        assert_converted(&b, &a, &format!("APNG frame {k}"));
    }
    unlink(&g_plain.names);
    unlink(&g_tagged.names);
    // the still view of the tagged APNG is converted as well
    let a = canvas_1to1(&apng, 120, 80);
    assert_converted(&canvas_1to1(&tagged, 120, 80), &a, "APNG still");
}

/// m6: `TTY_SIZE` of a process the caller cannot read says so, and does not
/// claim it is gone.
#[test]
fn tty_size_of_a_process_that_cannot_be_read_says_so() {
    // pid 1 exists on every system and is not ours (or has no terminal)
    let m = bounded(TTY_SIZE, &1u32.to_le_bytes()).unwrap_err();
    assert!(m.starts_with("TTY_SIZE: process 1 "), "{m}");
    assert!(m.contains("cannot be read") || m.contains("has no terminal"), "{m}");
    assert!(!m.contains("no process"), "pid 1 exists: {m}");
    // a pid that does not exist is still said not to exist
    let m = bounded(TTY_SIZE, &0x7fff_fff0u32.to_le_bytes()).unwrap_err();
    assert!(m.starts_with("TTY_SIZE: no process"), "{m}");
}

// ---------------------------------------------------------- frame PNGs

/// A canvas of `w` x `h` whose pixels are `colours` distinct values chosen by a fixed noise.
fn noisy_canvas(w: u32, h: u32, colours: u32, alpha: u8) -> Vec<u8> {
    let mut v = Vec::with_capacity((w * h * 4) as usize);
    let mut x = 0x1234_5678u32;
    for _ in 0..w * h {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        let c = x % colours;
        v.extend_from_slice(&[(c * 7) as u8, (c * 13 >> 1) as u8, (c * 29) as u8, alpha]);
    }
    v
}

fn decoded_png(b64: &[u8]) -> image::RgbaImage {
    use base64::Engine;
    let raw = base64::engine::general_purpose::STANDARD.decode(b64).expect("base64");
    image::load_from_memory_with_format(&raw, image::ImageFormat::Png).expect("a PNG").to_rgba8()
}

#[test]
fn a_frame_of_at_most_256_colours_is_an_indexed_png_of_about_a_byte_a_pixel() {
    let (w, h) = (200u32, 150u32);
    let canvas = noisy_canvas(w, h, 200, 255);
    let b64 = jupynvim::image::encode::png_b64(&canvas, w, h).expect("encoded");
    assert_eq!(decoded_png(&b64).into_raw(), canvas, "the pixels are the canvas's");
    let png_len = b64.len() / 4 * 3;
    assert!(png_len < (w * h) as usize * 12 / 10, "an indexed PNG takes a byte a pixel and a little: {png_len} bytes for {} pixels", w * h);
}

#[test]
fn an_indexed_frame_keeps_its_transparent_pixels() {
    let (w, h) = (64u32, 48u32);
    let mut canvas = noisy_canvas(w, h, 20, 255);
    for px in canvas.chunks_exact_mut(4).take(500) {
        px[3] = 0;
    }
    let img = decoded_png(&jupynvim::image::encode::png_b64(&canvas, w, h).expect("encoded"));
    for (i, px) in img.pixels().enumerate().take(520) {
        assert_eq!(px.0[3], if i < 500 { 0 } else { 255 }, "alpha of pixel {i}");
    }
    // opaque entries keep their colour
    assert_eq!(&img.as_raw()[2000..2004], &canvas[2000..2004]);
}

#[test]
fn a_canvas_of_more_than_256_colours_is_still_exact_in_rgb_or_rgba() {
    let (w, h) = (120u32, 90u32);
    for alpha in [255u8, 200u8] {
        let canvas = noisy_canvas(w, h, 5000, alpha);
        let b64 = jupynvim::image::encode::png_b64(&canvas, w, h).expect("encoded");
        assert_eq!(decoded_png(&b64).into_raw(), canvas, "alpha {alpha}");
    }
}

// ----------------------------------------------------------------- large

/// A picture past 64 million pixels (D23) is read at about twice the size it is shown at, in a process of its
/// own: the pictures a camera or a plotting library makes show, where they were refused before.
mod large {
    use super::*;
    use std::io::Write;
    use std::time::Instant;

    /// One at a time: each holds a few hundred megabytes while it is built.
    static ONE: Mutex<()> = Mutex::new(());

    /// Smooth colour and blocks of 400 x 300 pixels with hard edges.
    fn pattern(x: u32, y: u32, w: u32, h: u32) -> [u8; 3] {
        let r = (x as u64 * 255 / w as u64) as u8;
        let g = (y as u64 * 255 / h as u64) as u8;
        let b = if (x / 400 + y / 300) % 2 == 0 { 210 } else { 40 };
        [r, g, b]
    }

    fn row(y: u32, w: u32, h: u32) -> Vec<u8> {
        (0..w).flat_map(|x| pattern(x, y, w, h)).collect()
    }

    /// The picture as the png crate's stream writer makes it.
    fn plain_png(w: u32, h: u32) -> Vec<u8> {
        let mut out = Vec::new();
        {
            let mut enc = png::Encoder::new(&mut out, w, h);
            enc.set_color(png::ColorType::Rgb);
            enc.set_depth(png::BitDepth::Eight);
            enc.set_compression(png::Compression::Fast);
            let mut wr = enc.write_header().unwrap();
            let mut sw = wr.stream_writer().unwrap();
            for y in 0..h {
                sw.write_all(&row(y, w, h)).unwrap();
            }
            sw.finish().unwrap();
        }
        out
    }

    fn chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        let mut body = kind.to_vec();
        body.extend_from_slice(data);
        out.extend_from_slice(&body);
        out.extend_from_slice(&crc32(&body).to_be_bytes());
    }

    const ADAM7: [(u32, u32, u32, u32); 7] = [(0, 8, 0, 8), (4, 8, 0, 8), (0, 4, 4, 8), (2, 4, 0, 4), (0, 2, 2, 4), (1, 2, 0, 2), (0, 1, 1, 2)];

    /// An interlaced PNG (the png crate writes none) of 8-bit samples: `pixel` gives the bytes of the pixel at
    /// (x, y) for a colour type of `ch` channels (1 gray, 2 gray and alpha, 3 RGB, 4 RGBA).
    fn adam7_png(w: u32, h: u32, ch: usize, level: u32, pixel: impl Fn(u32, u32) -> Vec<u8>) -> Vec<u8> {
        let mut z = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::new(level));
        for (x0, dx, y0, dy) in ADAM7 {
            if x0 >= w || y0 >= h {
                continue;
            }
            let mut y = y0;
            while y < h {
                let mut line = vec![0u8];
                let mut x = x0;
                while x < w {
                    line.extend_from_slice(&pixel(x, y));
                    x += dx;
                }
                z.write_all(&line).unwrap();
                y += dy;
            }
        }
        let idat = z.finish().unwrap();
        let mut out = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
        let mut ihdr = Vec::new();
        ihdr.extend_from_slice(&w.to_be_bytes());
        ihdr.extend_from_slice(&h.to_be_bytes());
        ihdr.extend_from_slice(&[8, [0, 4, 2, 6][ch - 1], 0, 0, 1]);
        chunk(&mut out, b"IHDR", &ihdr);
        chunk(&mut out, b"IDAT", &idat);
        chunk(&mut out, b"IEND", &[]);
        out
    }

    fn big_prep(dw: u32, dh: u32) -> Prep {
        let mut p = Prep::natural(dw, dh);
        p.disp_w = dw;
        p.disp_h = dh;
        p
    }

    /// What the picture is at the size it is shown at: the mean of each box of source pixels.
    fn reference(w: u32, h: u32, dw: u32, dh: u32) -> Vec<u8> {
        let (bw, bh) = (w / dw, h / dh);
        let mut out = Vec::with_capacity(dw as usize * dh as usize * 4);
        for oy in 0..dh {
            for ox in 0..dw {
                let mut s = [0u32; 3];
                for y in oy * bh..(oy + 1) * bh {
                    for x in ox * bw..(ox + 1) * bw {
                        let p = pattern(x, y, w, h);
                        for i in 0..3 {
                            s[i] += p[i] as u32;
                        }
                    }
                }
                let n = bw * bh;
                out.extend_from_slice(&[((s[0] + n / 2) / n) as u8, ((s[1] + n / 2) / n) as u8, ((s[2] + n / 2) / n) as u8, 255]);
            }
        }
        out
    }

    fn shown(src: &[u8], dw: u32, dh: u32) -> (Vec<u8>, f64) {
        let t = Instant::now();
        let (_, canvas) = canvas_of(src, &big_prep(dw, dh));
        (canvas, t.elapsed().as_secs_f64())
    }

    #[test]
    fn a_png_of_108_million_pixels_is_shown_at_its_display_size() {
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        let (w, h, dw, dh) = (12000u32, 9000u32, 1000u32, 750u32);
        let src = plain_png(w, h);
        let info = probe(&src);
        assert_eq!((info.w, info.h), (w, h));
        let (canvas, secs) = shown(&src, dw, dh);
        let want = reference(w, h, dw, dh);
        let s = ssim_rgba(&canvas, &want, dw as usize, dh as usize);
        eprintln!("large plain PNG {w}x{h}: {} bytes, SSIM {s:.4}, {secs:.2} s", src.len());
        assert!(s >= 0.97, "SSIM {s:.4}");
    }

    #[test]
    fn an_interlaced_png_of_108_million_pixels_shows_the_same_picture() {
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        let (w, h, dw, dh) = (12000u32, 9000u32, 1000u32, 750u32);
        let src = adam7_png(w, h, 3, 1, |x, y| pattern(x, y, w, h).to_vec());
        let (canvas, secs) = shown(&src, dw, dh);
        let want = reference(w, h, dw, dh);
        let s = ssim_rgba(&canvas, &want, dw as usize, dh as usize);
        eprintln!("large interlaced PNG {w}x{h}: {} bytes, SSIM {s:.4}, {secs:.2} s", src.len());
        assert!(s >= 0.97, "SSIM {s:.4}");
        // the same boxes, the same picture as the plain one
        let (plain, _) = shown(&plain_png(w, h), dw, dh);
        assert_eq!(canvas, plain, "an interlaced PNG and its plain copy show the same pixels");
    }

    #[test]
    fn a_jpeg_of_101_million_pixels_is_shown_at_its_display_size() {
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        let (w, h, dw, dh) = (11648u32, 8736u32, 1456u32, 1092u32);
        let mut rgb = Vec::with_capacity(w as usize * h as usize * 3);
        for y in 0..h {
            rgb.extend_from_slice(&row(y, w, h));
        }
        let mut src = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut src, 90).encode(&rgb, w, h, image::ExtendedColorType::Rgb8).unwrap();
        drop(rgb);
        let info = probe(&src);
        assert_eq!((info.format, info.w, info.h), (2, w, h));
        let (canvas, secs) = shown(&src, dw, dh);
        let want = reference(w, h, dw, dh);
        let s = ssim_rgba(&canvas, &want, dw as usize, dh as usize);
        eprintln!("large JPEG {w}x{h}: {} bytes, SSIM {s:.4}, {secs:.2} s", src.len());
        assert!(s >= 0.97, "SSIM {s:.4}");
    }

    #[test]
    fn a_jpeg_of_65_million_pixels_shown_nearly_whole_is_decoded_whole() {
        // twice the display is past the picture, so the decoder is asked for the picture's own size (no scale, the
        // boxes keep what is left within the limit of an ordinary picture)
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        let (w, h, dw, dh) = (8200u32, 7900u32, 4100u32, 3950u32);
        let mut rgb = Vec::with_capacity(w as usize * h as usize * 3);
        for y in 0..h {
            rgb.extend_from_slice(&row(y, w, h));
        }
        let mut src = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut src, 92).encode(&rgb, w, h, image::ExtendedColorType::Rgb8).unwrap();
        drop(rgb);
        let (canvas, secs) = shown(&src, dw, dh);
        // the middle of three blocks of the picture: the pattern's colour there, to what JPEG keeps
        let mut worst = 0i32;
        for (bx, by) in [(1u32, 1u32), (9, 8), (15, 20)] {
            let (x, y) = (bx * 400 + 200, by * 300 + 150);
            let want = pattern(x, y, w, h);
            let got = px(&canvas, dw as usize, x as usize / 2, y as usize / 2);
            for i in 0..3 {
                worst = worst.max((got[i] as i32 - want[i] as i32).abs());
            }
        }
        eprintln!("large JPEG {w}x{h} shown at {dw}x{dh}: {secs:.2} s, worst channel difference {worst}");
        assert!(worst <= 16, "the picture is not what was encoded: {worst}");
    }

    #[test]
    fn a_picture_past_the_limit_names_it() {
        // 32769 x 32768 pixels is one past 1 << 30: the header says so, no data needed
        let mut ihdr = Vec::new();
        ihdr.extend_from_slice(&32769u32.to_be_bytes());
        ihdr.extend_from_slice(&32768u32.to_be_bytes());
        ihdr.extend_from_slice(&[8, 2, 0, 0, 0]);
        let mut src = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
        chunk(&mut src, b"IHDR", &ihdr);
        chunk(&mut src, b"IDAT", &[0x78, 0x9c]);
        chunk(&mut src, b"IEND", &[]);
        let m = job(PREPARE, &big_prep(100, 100).build(&src)).unwrap_err();
        assert!(m.contains("the image is too large") && m.contains("1073741824"), "{m}");
    }

    /// The reduced picture of a small PNG against the mean of its boxes, premultiplied.
    fn naive(w: u32, h: u32, k: u32, px: &dyn Fn(u32, u32) -> [u8; 4]) -> Vec<u8> {
        let (tw, th) = (w.div_ceil(k), h.div_ceil(k));
        let mut out = Vec::new();
        for by in 0..th {
            for bx in 0..tw {
                let (mut sa, mut sp, mut n) = (0f64, [0f64; 3], 0f64);
                for y in by * k..((by + 1) * k).min(h) {
                    for x in bx * k..((bx + 1) * k).min(w) {
                        let p = px(x, y);
                        let a = p[3] as f64 / 255.0;
                        sa += a;
                        for i in 0..3 {
                            sp[i] += p[i] as f64 * a;
                        }
                        n += 1.0;
                    }
                }
                if sa == 0.0 {
                    out.extend_from_slice(&[0, 0, 0, 0]);
                } else {
                    out.extend_from_slice(&[(sp[0] / sa).round() as u8, (sp[1] / sa).round() as u8, (sp[2] / sa).round() as u8, (sa / n * 255.0).round() as u8]);
                }
            }
        }
        out
    }

    fn small_pixel(x: u32, y: u32) -> [u8; 4] {
        let a = [255u8, 255, 200, 90, 0, 255, 128][((x / 3 + y / 5) % 7) as usize];
        [(x * 7 % 256) as u8, (y * 13 % 256) as u8, ((x + y) * 5 % 256) as u8, a]
    }

    /// `reduce_png` in this process (the process a picture is read in only adds a limit to it).
    fn reduced(src: &[u8], k: u32, w: u32, h: u32) -> (Vec<u8>, bool) {
        let mut out = vec![0u8; w.div_ceil(k) as usize * h.div_ceil(k) as usize * 4];
        let alpha = jupynvim::image::big::reduce_png(src, k, &mut out).unwrap_or_else(|e| match e {
            JobErr::Err(m) => panic!("{m}"),
            JobErr::Cancelled => panic!("cancelled"),
        });
        (out, alpha)
    }

    fn close(a: &[u8], b: &[u8], tol: i32, what: &str) {
        assert_eq!(a.len(), b.len(), "{what}");
        for (i, (x, y)) in a.iter().zip(b).enumerate() {
            assert!((*x as i32 - *y as i32).abs() <= tol, "{what}: byte {i} is {x}, wanted {y}");
        }
    }

    #[test]
    fn every_kind_of_png_reduces_to_the_mean_of_its_boxes() {
        // sizes that do not divide by k: the edge boxes hold fewer pixels
        let (w, h, k) = (37u32, 29u32, 5u32);
        for (ch, interlaced) in [(1usize, false), (2, false), (3, false), (4, false), (1, true), (2, true), (3, true), (4, true)] {
            let pix = |x: u32, y: u32| -> Vec<u8> {
                let p = small_pixel(x, y);
                match ch {
                    1 => vec![p[0]],
                    2 => vec![p[0], p[3]],
                    3 => vec![p[0], p[1], p[2]],
                    _ => p.to_vec(),
                }
            };
            let as_rgba = |x: u32, y: u32| -> [u8; 4] {
                let p = pix(x, y);
                match ch {
                    1 => [p[0], p[0], p[0], 255],
                    2 => [p[0], p[0], p[0], p[1]],
                    3 => [p[0], p[1], p[2], 255],
                    _ => [p[0], p[1], p[2], p[3]],
                }
            };
            let src = if interlaced {
                adam7_png(w, h, ch, 6, &pix)
            } else {
                let mut out = Vec::new();
                {
                    let mut enc = png::Encoder::new(&mut out, w, h);
                    enc.set_color([png::ColorType::Grayscale, png::ColorType::GrayscaleAlpha, png::ColorType::Rgb, png::ColorType::Rgba][ch - 1]);
                    enc.set_depth(png::BitDepth::Eight);
                    let mut wr = enc.write_header().unwrap();
                    let raw: Vec<u8> = (0..h).flat_map(|y| (0..w).flat_map(move |x| pix(x, y)).collect::<Vec<u8>>()).collect();
                    wr.write_image_data(&raw).unwrap();
                }
                out
            };
            let (got, alpha) = reduced(&src, k, w, h);
            let want = naive(w, h, k, &as_rgba);
            let what = format!("{ch} channels, interlaced {interlaced}");
            // (the premultiplied sums round each pixel once: a unit of tolerance)
            close(&got, &want, 2, &what);
            assert_eq!(alpha, ch % 2 == 0, "{what}: some pixel is clear");
        }
    }

    #[test]
    fn a_palette_a_small_depth_and_sixteen_bits_reduce_as_the_image_crate_reads_them() {
        let (w, h, k) = (23u32, 17u32, 4u32);
        // 16 bits: the high byte, as the image crate keeps it
        let mut out = Vec::new();
        {
            let mut enc = png::Encoder::new(&mut out, w, h);
            enc.set_color(png::ColorType::Rgb);
            enc.set_depth(png::BitDepth::Sixteen);
            let mut wr = enc.write_header().unwrap();
            let raw: Vec<u8> = (0..h * w).flat_map(|i| [(i % 251) as u8, 7, (i % 13) as u8, 0, (i % 97) as u8, 3]).collect();
            wr.write_image_data(&raw).unwrap();
        }
        let (got, alpha) = reduced(&out, k, w, h);
        let img = image::load_from_memory(&out).unwrap().to_rgba8();
        let want = naive(w, h, k, &|x, y| img.get_pixel(x, y).0);
        close(&got, &want, 2, "16 bits");
        assert!(!alpha);
        // a palette with a transparent entry
        let mut out = Vec::new();
        {
            let mut enc = png::Encoder::new(&mut out, w, h);
            enc.set_color(png::ColorType::Indexed);
            enc.set_depth(png::BitDepth::Two);
            enc.set_palette(vec![255, 0, 0, 0, 255, 0, 0, 0, 255, 9, 9, 9]);
            enc.set_trns(vec![255, 255, 255, 0]);
            let mut wr = enc.write_header().unwrap();
            let bytes_per_row = (w as usize * 2).div_ceil(8);
            let mut raw = vec![0u8; bytes_per_row * h as usize];
            for y in 0..h as usize {
                for x in 0..w as usize {
                    let v = ((x + 2 * y) % 4) as u8;
                    raw[y * bytes_per_row + x / 4] |= v << (6 - 2 * (x % 4));
                }
            }
            wr.write_image_data(&raw).unwrap();
        }
        let (got, alpha) = reduced(&out, k, w, h);
        let img = image::load_from_memory(&out).unwrap().to_rgba8();
        let want = naive(w, h, k, &|x, y| img.get_pixel(x, y).0);
        close(&got, &want, 2, "a palette with a transparent entry");
        assert!(alpha);
    }

    #[test]
    fn a_truncated_picture_is_an_error_not_a_picture() {
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        let (w, h) = (9000u32, 8000u32);
        let full = plain_png(w, h);
        let cut = &full[..full.len() / 2];
        let m = job(PREPARE, &big_prep(300, 266).build(cut)).unwrap_err();
        assert!(m.contains("could not decode the image"), "{m}");
    }
}
