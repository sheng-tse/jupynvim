//! The image pipeline of the editor, in the library: look at an image
//! (PROBE), turn it into what the terminal needs (PREPARE), and the small
//! jobs around that (UNLINK, QUERY, TMUX_WRAP, TTY_SIZE, B64_ENCODE). The
//! byte formats are in [`wire`].
//!
//! PROBE is bounded work: it reads the header in place and hashes the bytes
//! (a 5 MB PNG takes a fraction of a millisecond), so Lua calls it on the
//! main thread; an SVG, and base64 text of a GIF or an animated WebP longer
//! than the header prefix, answer `need_async` there (only the format and
//! the hash are known) and are read whole when the same PROBE is submitted
//! to a worker. PREPARE decodes, scales and writes the
//! canvas straight into the shared-memory mapping (or writes it to a temporary
//! file, or compresses it for the direct medium), frame by frame for
//! animations; it runs on a worker. An SVG is read and drawn in a process of its
//! own ([`isolate`]).
//!
//! Each upload takes the first of shared memory, a temporary file and direct
//! that the terminal confirmed (the medium of the request, and flag bit 3 when
//! the terminal confirmed files too) and the library can make for that canvas
//! ([`Ctx::transmit`]).

pub mod big;
pub mod blocks;
pub mod budget;
pub mod cascade;
pub mod decode;
pub mod display;
pub mod encode;
pub mod fit;
pub mod fonts;
pub mod icc;
pub mod isolate;
pub mod probe;
pub mod resize;
pub mod scripts;
pub mod shm;
pub mod svg_limits;
pub mod text;
pub mod tty;
pub mod wire;

use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use base64::Engine;

use crate::runtime::jobs::{os_error_text, JobCx, JobErr};
use decode::{Frame, Rgba};
use probe::{HdrErr, Info};
use resize::Scaler;
use shm::Shm;
use wire::*;

/// The most bytes of one canvas (256 MiB).
pub const MAX_CANVAS_BYTES: u64 = 256 << 20;
/// The most bytes one answer holds (1 GiB).
pub const MAX_RESULT: usize = 1 << 30;
/// The most pixels the frames of one animation may composite: every frame is
/// drawn on the whole logical screen, whatever the size of its own picture, so
/// a few bytes of GIF stand for a full screen. A minute of 1080p at 60 frames
/// a second is 7.5 billion. Past it the first frame stands for the animation.
pub const MAX_ANIMATION_PIXELS: u64 = 16_000_000_000;
/// What one animation may hold; past either it stays a picture.
#[derive(Clone, Copy)]
struct Limits {
    pixels: u64,
    result: usize,
}
const LIMITS: Limits = Limits { pixels: MAX_ANIMATION_PIXELS, result: MAX_RESULT };
const MIB: u64 = 1 << 20;
/// Bytes of a base64 text decoded for a first look at the header.
const HEADER_PREFIX: usize = 256 << 10;

fn read_header(bytes: &[u8], format: u8) -> Result<Info, JobErr> {
    match probe::header(bytes, format) {
        Ok(i) => Ok(i),
        Err(HdrErr::Truncated) => err("the image data ends inside its header"),
        Err(HdrErr::Bad(m)) => err(m),
    }
}

fn cancelled(cx: &JobCx) -> Result<(), JobErr> {
    if cx.cancel.load(Ordering::Relaxed) {
        Err(JobErr::Cancelled)
    } else {
        Ok(())
    }
}

// ------------------------------------------------------------------ PROBE

pub fn run_probe(input: &[u8], cx: &JobCx) -> Result<Vec<u8>, JobErr> {
    let req = parse_probe(input)?;
    // SAFETY: the job contract of the header: the source stays valid for the call.
    let raw = unsafe { source(req.src_ptr, req.src_len)? };
    let hash = xxhash_rust::xxh3::xxh3_64(raw);
    let (mut res, mut whole) = probe::resolve_prefix(raw, req.enc, req.mime, HEADER_PREFIX)?;
    if res.format == FMT_SVG {
        if !cx.on_worker {
            return Ok(build_probe(&ProbeOut {
                format: FMT_SVG,
                animated: false,
                need_async: true,
                w: 0,
                h: 0,
                frames: 0,
                loops: 0,
                hash,
            }));
        }
        if !whole {
            res = probe::resolve(raw, req.enc, req.mime)?;
        }
        let (w, h) = decode::svg_size(&res.bytes, cx)?;
        return Ok(build_probe(&ProbeOut { format: FMT_SVG, animated: false, need_async: false, w, h, frames: 1, loops: 1, hash }));
    }
    // A GIF counts its frames over the whole file, and so does an animated
    // WebP (a still one with EXIF has it after the picture): base64 text
    // longer than the prefix is decoded whole only on a worker, so the
    // calling thread answers need_async, as for an SVG.
    let needs_whole = match res.format {
        FMT_GIF => true,
        FMT_WEBP => probe::webp_needs_whole(&res.bytes),
        _ => false,
    };
    if !whole && needs_whole {
        if !cx.on_worker {
            return Ok(build_probe(&ProbeOut {
                format: res.format,
                animated: false,
                need_async: true,
                w: 0,
                h: 0,
                frames: 0,
                loops: 0,
                hash,
            }));
        }
        res = probe::resolve(raw, req.enc, req.mime)?;
        whole = true;
    }
    let info = loop {
        match probe::header(&res.bytes, res.format) {
            Ok(i) => break i,
            Err(HdrErr::Truncated) if !whole => {
                res = probe::resolve(raw, req.enc, req.mime)?;
                whole = true;
            }
            Err(HdrErr::Truncated) => return err("the image data ends inside its header"),
            Err(HdrErr::Bad(m)) => return err(m),
        }
    };
    Ok(build_probe(&ProbeOut {
        format: info.format,
        animated: info.animated,
        need_async: false,
        w: info.w,
        h: info.h,
        frames: info.frames,
        loops: info.loops,
        hash,
    }))
}

// ---------------------------------------------------------------- PREPARE

/// Where a canvas lives while it is drawn.
enum Canvas {
    Shm(Shm),
    Mem(Vec<u32>),
}

impl Canvas {
    fn bytes(&mut self) -> &mut [u8] {
        match self {
            Canvas::Shm(s) => s.as_mut_slice(),
            // SAFETY: a Vec<u32> viewed as its bytes.
            Canvas::Mem(v) => unsafe { std::slice::from_raw_parts_mut(v.as_mut_ptr() as *mut u8, v.len() * 4) },
        }
    }
}

/// Removes the shared-memory objects it holds unless they are taken: an
/// error or a cancel half way leaves no object behind.
#[derive(Default)]
struct Names(Vec<String>);

impl Names {
    fn take(&mut self) -> Vec<String> {
        std::mem::take(&mut self.0)
    }
}

impl Drop for Names {
    fn drop(&mut self) {
        for n in &self.0 {
            shm::unlink(n);
        }
    }
}

struct Ctx<'a> {
    req: &'a PrepReq,
    cw: u32,
    ch: u32,
    canvas_bytes: usize,
    /// Who holds the shared-memory objects until the caller has their names.
    scope: Option<shm::Scope>,
    limits: Limits,
    /// When the answer is due, for a job that has a clock.
    answer_by: Option<Instant>,
}

impl Ctx<'_> {
    /// A fresh zeroed canvas: shared memory when asked and possible, else
    /// memory. The context closed under a running job: cancelled.
    fn canvas(&self, want_shm: bool) -> Result<Canvas, JobErr> {
        if want_shm {
            match Shm::create(self.canvas_bytes, self.scope) {
                Ok(s) => return Ok(Canvas::Shm(s)),
                Err(e) if shm::is_closed(&e) => return Err(JobErr::Cancelled),
                // a full /dev/shm or no shared memory at all: this image goes the direct way
                Err(_) => {}
            }
        }
        Ok(Canvas::Mem(vec![0u32; self.canvas_bytes / 4]))
    }

    /// The escapes that put `canvas` on the terminal as image `id`: by the
    /// shared-memory object it was drawn in; else, when the medium is the file or
    /// shared memory with the terminal known to read files, by a temporary file
    /// written from memory; else (or when the file cannot be written: a full or
    /// unusable temp folder) direct. The context closed under a running job:
    /// cancelled.
    fn transmit(&self, canvas: Canvas, id: u32, names: &mut Names) -> Result<Vec<u8>, JobErr> {
        let r = self.req;
        let wrap = r.wrap();
        let mut esc = match canvas {
            Canvas::Shm(s) => {
                let name = s.finish();
                let e = encode::shm_transmit(&name, self.cw, self.ch, id, self.canvas_bytes, wrap);
                names.0.push(name);
                e
            }
            Canvas::Mem(v) => {
                let mut c = Canvas::Mem(v);
                let by_file = r.medium == MEDIUM_FILE || (r.medium == MEDIUM_SHM && r.file_ok());
                let written = if by_file {
                    match shm::write_file(c.bytes(), self.scope) {
                        Ok(path) => Some(path),
                        Err(e) if shm::is_closed(&e) => return Err(JobErr::Cancelled),
                        Err(_) => None,
                    }
                } else {
                    None
                };
                match written {
                    Some(path) => {
                        let e = encode::file_transmit(&path, self.cw, self.ch, id, wrap);
                        names.0.push(path);
                        e
                    }
                    None => encode::direct_transmit(c.bytes(), self.cw, self.ch, id, wrap, self.answer_by)?,
                }
            }
        };
        esc.extend_from_slice(&encode::placement(id, r.cols as u32, r.rows as u32, r.virtual_placement(), wrap));
        Ok(esc)
    }
}

/// Whether a job keeps part of its time back for the transmit: the direct
/// medium does (zlib, base64 and the chunks of the whole canvas), and not text
/// mode, which makes no canvas. A canvas written to shared memory or to a file is
/// one copy, and a canvas that falls back to direct from either was asked for
/// before the fall.
pub fn reserves_transmit_time(medium: u8, mode: u8) -> bool {
    medium == MEDIUM_DIRECT && mode != MODE_TEXT
}

pub fn run_prepare(input: &[u8], cx: &JobCx) -> Result<Vec<u8>, JobErr> {
    prepare_within(input, cx, isolate::BUDGET)
}

/// PREPARE; an SVG answers within `budget`.
fn prepare_within(input: &[u8], cx: &JobCx, budget: Duration) -> Result<Vec<u8>, JobErr> {
    let req = parse_prepare(input)?;
    // SAFETY: the job contract of the header: the source stays valid for the job.
    let raw = unsafe { source(req.src_ptr, req.src_len)? };
    cancelled(cx)?;
    let res = probe::resolve(raw, req.enc, req.mime)?;
    let bytes: &[u8] = &res.bytes;
    let (cw, ch) = (req.canvas_w() as u32, req.canvas_h() as u32);
    let canvas_bytes = cw as u64 * ch as u64 * 4;
    if canvas_bytes > MAX_CANVAS_BYTES {
        return err(format!("the canvas {cw}x{ch} is too large ({canvas_bytes} bytes, the limit is {MAX_CANVAS_BYTES})"));
    }
    let mut ctx = Ctx { req: &req, cw, ch, canvas_bytes: canvas_bytes as usize, scope: cx.shm, limits: LIMITS, answer_by: None };
    let mut scaler = Scaler::new();

    if res.format == FMT_SVG {
        ctx.answer_by = Some(Instant::now() + budget);
        let after = if reserves_transmit_time(req.medium, req.mode) { isolate::transmit_time(canvas_bytes) } else { Duration::ZERO };
        let scheme = if req.dark() { decode::ColorScheme::Dark } else { decode::ColorScheme::Light };
        let (mut rgba, missing) = decode::render_svg_noted(bytes, req.disp_w, req.disp_h, scheme, after, cx)?;
        cancelled(cx)?;
        return finish_still(&ctx, &mut rgba, 1, &mut scaler, missing);
    }
    let info = read_header(bytes, res.format)?;
    if big::wanted(&info) {
        // a PNG or a JPEG past the size of an ordinary picture: read at about twice the size it is shown at
        let after = if reserves_transmit_time(req.medium, req.mode) { isolate::transmit_time(canvas_bytes) } else { Duration::ZERO };
        let mut rgba = decode::decode_big(bytes, &info, req.disp_w, req.disp_h, after, cx)?;
        cancelled(cx)?;
        return finish_still(&ctx, &mut rgba, 1, &mut scaler, 0);
    }
    decode::check_size(info.w, info.h)?;
    if req.mode == MODE_ANIMATE && info.animated && info.frames > 1 {
        return animate(&ctx, bytes, &info, cx, &mut scaler);
    }
    still(&ctx, bytes, &info, cx, &mut scaler)
}

/// The picture of a file, the first frame of an animation.
fn still(ctx: &Ctx, bytes: &[u8], info: &Info, cx: &JobCx, scaler: &mut Scaler) -> Result<Vec<u8>, JobErr> {
    let mut rgba = decode::decode_static(bytes, info)?;
    cancelled(cx)?;
    finish_still(ctx, &mut rgba, if info.animated { info.loops } else { 1 }, scaler, 0)
}

/// The answer for one picture. `missing` is what an SVG's drawing learned about its characters
/// ([`scripts`]): the packs no face of the machine makes up for, and the HTML flag.
fn finish_still(ctx: &Ctx, rgba: &mut Rgba, loops: u32, scaler: &mut Scaler, missing: u32) -> Result<Vec<u8>, JobErr> {
    let r = ctx.req;
    if r.mode == MODE_TEXT {
        let mut out = text::render(rgba, r, scaler)?;
        // after the rows (and the block characters): the mask, when there is one
        if missing != 0 {
            out.extend_from_slice(&missing.to_le_bytes());
        }
        return Ok(out);
    }
    let mut names = Names::default();
    let mut canvas = ctx.canvas(r.medium == MEDIUM_SHM)?;
    scaler.draw(rgba, canvas.bytes(), ctx.cw, ctx.ch, r.disp_w, r.disp_h)?;
    let esc = ctx.transmit(canvas, r.ids[0], &mut names)?;
    let frames = [FrameOut { delay_ms: 0, bytes: esc }];
    let out = build_graphics_noted(KIND_STATIC, loops, ctx.canvas_bytes as u64, &frames, &names.0, missing);
    names.take();
    Ok(out)
}

/// Why an animation run stopped short of an answer.
enum Stop {
    Err(JobErr),
    /// The frames outgrew the swap cap: do it again in replace mode.
    OverCap,
    /// The frames outgrew what one animation may hold: it stays a picture.
    TooLarge,
}

impl From<JobErr> for Stop {
    fn from(e: JobErr) -> Self {
        Stop::Err(e)
    }
}

/// Whether `frames` frames of `info` stay within what one animation may composite.
fn frames_fit(limits: Limits, info: &Info, frames: u64) -> bool {
    frames.saturating_mul(info.w as u64 * info.h as u64) <= limits.pixels
}

/// How many distinct frames an animation may upload as images of their own: what the cap holds of this
/// canvas, and no more than the ids the request names.
fn swap_room(ctx: &Ctx) -> u64 {
    let cap = ctx.req.swap_cap_mb as u64 * MIB;
    (cap / (ctx.canvas_bytes as u64).max(1)).min(ctx.req.ids.len() as u64)
}

/// Whether the frames of the file, counted by what they show (equal pictures once), fit `room` images.
/// Looks at the decoded frames and nothing else, and stops at the first one past `room`.
fn distinct_fit(info: &Info, bytes: &[u8], room: u64, cx: &JobCx) -> Result<bool, JobErr> {
    let mut seen = std::collections::HashSet::new();
    for f in decode::frames(bytes, info)? {
        cancelled(cx)?;
        let Frame { rgba, .. } = f?;
        seen.insert(xxhash_rust::xxh3::xxh3_128(&rgba.data));
        if seen.len() as u64 > room {
            return Ok(false);
        }
    }
    Ok(true)
}

fn animate(ctx: &Ctx, bytes: &[u8], info: &Info, cx: &JobCx, scaler: &mut Scaler) -> Result<Vec<u8>, JobErr> {
    let n = info.frames as u64;
    if !frames_fit(ctx.limits, info, n) {
        return still(ctx, bytes, info, cx, scaler);
    }
    // Every distinct frame is an image of its own while the cap holds them: all the frames when they fit, else
    // only when the file's pictures, counted once each, do (a file of repeated frames costs what its distinct
    // frames cost). The run itself stops at the cap, and the animation is then replaced frame by frame.
    let room = swap_room(ctx);
    let swap = room > 0 && (n <= room || distinct_fit(info, bytes, room, cx)?);
    if swap {
        match run_frames(ctx, bytes, info, cx, scaler, true) {
            Ok(v) => return Ok(v),
            Err(Stop::Err(e)) => return Err(e),
            Err(Stop::TooLarge) => return still(ctx, bytes, info, cx, scaler),
            Err(Stop::OverCap) => {}
        }
    }
    match run_frames(ctx, bytes, info, cx, scaler, false) {
        Ok(v) => Ok(v),
        Err(Stop::Err(e)) => Err(e),
        Err(Stop::TooLarge | Stop::OverCap) => still(ctx, bytes, info, cx, scaler),
    }
}

/// The frames of an animation as the answer holds them. Swap: every frame whose picture is new is uploaded as
/// an image (the next of the request's ids) with its own placement; a frame that shows what an earlier one
/// shows (the same canvas, by its 128-bit xxh3) holds that earlier frame's placement alone, so its id is the
/// one in its escape and nothing is uploaded for it. Replace: the base64 of a PNG of the canvas, a frame each.
fn run_frames(ctx: &Ctx, bytes: &[u8], info: &Info, cx: &JobCx, scaler: &mut Scaler, swap: bool) -> Result<Vec<u8>, Stop> {
    let r = ctx.req;
    let cap = r.swap_cap_mb as u64 * MIB;
    let mut names = Names::default();
    let mut frames_out: Vec<FrameOut> = Vec::new();
    let mut total_out = 0usize;
    // replace mode draws every frame into one memory canvas
    let mut shared = if swap { None } else { Some(ctx.canvas(false)?) };
    // swap mode: the picture of each frame uploaded, by hash, and how many were
    let mut seen: std::collections::HashMap<u128, usize> = std::collections::HashMap::new();
    for (k, f) in decode::frames(bytes, info)?.enumerate() {
        cancelled(cx)?;
        // (a file can hold more frames than its header says)
        if !frames_fit(ctx.limits, info, k as u64 + 1) {
            return Err(Stop::TooLarge);
        }
        let Frame { mut rgba, delay_ms } = f?;
        if swap {
            let mut canvas = ctx.canvas(r.medium == MEDIUM_SHM)?;
            scaler.draw(&mut rgba, canvas.bytes(), ctx.cw, ctx.ch, r.disp_w, r.disp_h)?;
            let hash = xxhash_rust::xxh3::xxh3_128(canvas.bytes());
            let esc = if let Some(&slot) = seen.get(&hash) {
                // (a shared-memory canvas that is dropped here removes its object)
                drop(canvas);
                encode::placement(r.ids[slot], r.cols as u32, r.rows as u32, r.virtual_placement(), r.wrap())
            } else {
                let slot = seen.len();
                if slot >= r.ids.len() || (slot as u64 + 1) * ctx.canvas_bytes as u64 > cap {
                    return Err(Stop::OverCap);
                }
                let esc = ctx.transmit(canvas, r.ids[slot], &mut names)?;
                seen.insert(hash, slot);
                esc
            };
            total_out += esc.len();
            frames_out.push(FrameOut { delay_ms, bytes: esc });
        } else {
            let canvas = shared.as_mut().unwrap();
            scaler.draw(&mut rgba, canvas.bytes(), ctx.cw, ctx.ch, r.disp_w, r.disp_h)?;
            let b64 = encode::png_b64(canvas.bytes(), ctx.cw, ctx.ch)?;
            total_out += b64.len();
            frames_out.push(FrameOut { delay_ms, bytes: b64 });
        }
        if total_out > ctx.limits.result {
            return Err(Stop::TooLarge);
        }
    }
    if frames_out.is_empty() {
        return Err(Stop::Err(JobErr::Err("the animation has no frames".into())));
    }
    let (kind, term) = if swap {
        (KIND_SWAP, seen.len() as u64 * ctx.canvas_bytes as u64)
    } else {
        (KIND_REPLACE, ctx.canvas_bytes as u64)
    };
    let out = build_graphics(kind, info.loops, term, &frames_out, &names.0);
    names.take();
    Ok(out)
}

// ----------------------------------------------------------- small jobs

pub fn run_unlink(input: &[u8]) -> Result<Vec<u8>, JobErr> {
    let mut rd = Rd::new(input, "UNLINK");
    let n = rd.u16()?;
    let mut removed = 0u32;
    for _ in 0..n {
        let len = rd.u8()? as usize;
        let name = rd.bytes(len)?;
        // only this library's own objects, never another program's
        if let Ok(name) = std::str::from_utf8(name) {
            if shm::is_own_name(name) && shm::unlink(name) {
                removed += 1;
            }
        }
    }
    Ok(removed.to_le_bytes().to_vec())
}

/// FONT_DIR: the request is the absolute path of a folder (UTF-8), the answer a u32 count of the font
/// files in it. Its faces join the fonts SVG text is drawn with, from the next drawing on ([`fonts::add_dir`]).
pub fn run_font_dir(input: &[u8]) -> Result<Vec<u8>, JobErr> {
    let Ok(path) = std::str::from_utf8(input) else {
        return err("FONT_DIR: the path is not UTF-8");
    };
    let dir = std::path::Path::new(path);
    if !dir.is_absolute() {
        return err("FONT_DIR: the path must be absolute");
    }
    if !dir.is_dir() {
        return err(format!("FONT_DIR: {path} is not a folder"));
    }
    Ok((fonts::add_dir(dir) as u32).to_le_bytes().to_vec())
}

/// IMAGE_SHM_STAT: the request of UNLINK (names), the answer a u32 count of
/// the library's own names that still exist. Nothing is removed, and a
/// foreign name is never counted.
pub fn run_shm_stat(input: &[u8]) -> Result<Vec<u8>, JobErr> {
    let mut rd = Rd::new(input, "SHM_STAT");
    let n = rd.u16()?;
    let mut present = 0u32;
    for _ in 0..n {
        let len = rd.u8()? as usize;
        let name = rd.bytes(len)?;
        if let Ok(name) = std::str::from_utf8(name) {
            if shm::is_own_name(name) && shm::exists(name) {
                present += 1;
            }
        }
    }
    Ok(present.to_le_bytes().to_vec())
}

/// QUERY: an object of 3 bytes for the terminal to read, and the escape that asks
/// it to (`a=q`). The request is `u32 qid, u8 flags` (bit 0 wrap, bit 1 quiet) and an optional medium byte:
/// absent or 0, a shared-memory object; 1, the direct question (a 1 x 1 pixel in the escape itself, so
/// nothing is made: the name is empty); 2, a temporary file under the temp folder
/// (the question of the file step); any other is an error. The answer is the name
/// (an object's name or a file's path; empty for the direct question), then the escape.
pub fn run_query(input: &[u8], cx: &JobCx) -> Result<Vec<u8>, JobErr> {
    /// QUERY's own flag: the question carries `q=2`, so the terminal answers nothing.
    const QUERY_QUIET: u8 = 2;
    let mut rd = Rd::new(input, "QUERY");
    let qid = rd.u32()?;
    let flags = rd.u8()?;
    let medium = if rd.rest().is_empty() { MEDIUM_SHM } else { rd.u8()? };
    let (name, kind) = match medium {
        MEDIUM_SHM => {
            let s = match Shm::create(3, cx.shm) {
                Ok(s) => s,
                Err(e) if shm::is_closed(&e) => return Err(JobErr::Cancelled),
                Err(e) => return err(format!("QUERY: cannot make a shared-memory object: {}", os_error_text(&e))),
            };
            (s.finish(), encode::QueryKind::Shm)
        }
        MEDIUM_FILE => match shm::write_file(&[0, 0, 0], cx.shm) {
            Ok(path) => (path, encode::QueryKind::File),
            Err(e) if shm::is_closed(&e) => return Err(JobErr::Cancelled),
            Err(e) => return err(format!("QUERY: cannot write a temporary file: {}", os_error_text(&e))),
        },
        MEDIUM_DIRECT => (String::new(), encode::QueryKind::Direct),
        m => return err(format!("QUERY: unknown medium {m}")),
    };
    let esc = encode::query_escape(qid, &name, kind, flags & FLAG_WRAP != 0, flags & QUERY_QUIET != 0);
    let mut out = Vec::with_capacity(1 + name.len() + esc.len());
    out.push(name.len() as u8);
    out.extend_from_slice(name.as_bytes());
    out.extend_from_slice(&esc);
    Ok(out)
}

pub fn run_tty_size(input: &[u8]) -> Result<Vec<u8>, JobErr> {
    let Ok(b) = <[u8; 4]>::try_from(input) else {
        return err("TTY_SIZE wants 4 bytes (u32 pid)");
    };
    let w = tty::tty_size(u32::from_le_bytes(b))?;
    let mut out = Vec::with_capacity(8);
    for v in [w.rows, w.cols, w.xpixel, w.ypixel] {
        out.extend_from_slice(&v.to_le_bytes());
    }
    Ok(out)
}

pub fn run_b64_encode(input: &[u8]) -> Vec<u8> {
    probe::B64.encode(input).into_bytes()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;

    /// One frame of one pixel for each entry of `colors` (0 black, 1 white) on a screen of 4 x 4.
    fn gif_of(colors: &[u8]) -> Vec<u8> {
        let mut g = b"GIF89a\x04\0\x04\0\x80\0\0\0\0\0\xff\xff\xff".to_vec();
        g.extend_from_slice(b"\x21\xff\x0bNETSCAPE2.0\x03\x01\0\0\0");
        for &c in colors {
            g.extend_from_slice(&[0x21, 0xf9, 4, 0, 2, 0, 0, 0, 0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, if c == 0 { 0x44 } else { 0x4c }, 1, 0]);
        }
        g.push(0x3b);
        g
    }

    /// `n` frames of one pixel on a screen of 4 x 4: black in the first, white in the others.
    fn gif(n: usize) -> Vec<u8> {
        let colors: Vec<u8> = (0..n).map(|k| u8::from(k != 0)).collect();
        gif_of(&colors)
    }

    /// The frames of a graphics answer: (kind, the bytes of each frame).
    fn frames_of(v: &[u8]) -> (u8, Vec<Vec<u8>>) {
        assert_eq!(&v[..4], b"JIR1");
        let n = u32::from_le_bytes(v[8..12].try_into().unwrap());
        let mut at = 24;
        let mut out = Vec::new();
        for _ in 0..n {
            let len = u32::from_le_bytes(v[at + 4..at + 8].try_into().unwrap()) as usize;
            out.push(v[at + 8..at + 8 + len].to_vec());
            at += 8 + len;
        }
        (v[4], out)
    }

    /// The id a frame's escapes name first (`i=<id>` in its first APC).
    fn id_of(esc: &[u8]) -> u32 {
        let t = std::str::from_utf8(&esc[..esc.iter().position(|&c| c == b';' || c == 0x1b && esc[1] == b'\\').unwrap_or(esc.len().min(80))]).unwrap();
        let at = t.find("i=").expect("an id") + 2;
        t[at..].split(',').next().unwrap().parse().unwrap()
    }

    /// What `animate` answers for this file: the animation, or the still it stays.
    fn animated(g: &[u8], info: &Info, ids: usize, swap_cap_mb: u32, limits: Limits) -> Result<Vec<u8>, JobErr> {
        let req = PrepReq {
            src_ptr: 0,
            src_len: 0,
            enc: ENC_RAW,
            mode: MODE_ANIMATE,
            medium: MEDIUM_DIRECT,
            flags: 0,
            mime: 0,
            cols: 4,
            rows: 4,
            cell_w: 1,
            cell_h: 1,
            disp_w: 4,
            disp_h: 4,
            bg_rgb: 0,
            swap_cap_mb,
            ids: (1..=ids as u32).collect(),
        };
        let ctx = Ctx { req: &req, cw: 4, ch: 4, canvas_bytes: 64, scope: None, limits, answer_by: None };
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        animate(&ctx, g, info, &cx, &mut Scaler::new())
    }

    fn info(g: &[u8]) -> Info {
        probe::header(g, FMT_GIF).ok().unwrap()
    }

    /// The first frame as a picture, which is what an animation past a limit answers.
    fn first_frame(g: &[u8]) -> Vec<u8> {
        let tight = Limits { pixels: 1, result: MAX_RESULT };
        let v = animated(g, &info(g), 1, 128, tight).ok().unwrap();
        assert_eq!(v[4], KIND_STATIC);
        v
    }

    /// (ids, swap cap): every frame its own image, and one image replaced frame by frame.
    const MODES: [(usize, u32); 2] = [(40, 128), (1, 0)];

    #[test]
    fn only_the_direct_medium_keeps_time_back_for_the_transmit() {
        for mode in [MODE_STATIC, MODE_ANIMATE] {
            assert!(reserves_transmit_time(MEDIUM_DIRECT, mode), "direct, mode {mode}");
            assert!(!reserves_transmit_time(MEDIUM_SHM, mode), "shared memory, mode {mode}");
            assert!(!reserves_transmit_time(MEDIUM_FILE, mode), "the file medium, mode {mode}");
        }
        for medium in [MEDIUM_SHM, MEDIUM_DIRECT, MEDIUM_FILE] {
            assert!(!reserves_transmit_time(medium, MODE_TEXT), "text mode makes no canvas, medium {medium}");
        }
    }

    #[test]
    fn an_animation_as_it_should_be_stays_an_animation() {
        let g = gif(40);
        for ((ids, cap), kind) in MODES.into_iter().zip([KIND_SWAP, KIND_REPLACE]) {
            let v = animated(&g, &info(&g), ids, cap, LIMITS).ok().unwrap();
            assert_eq!(v[4], kind);
        }
    }

    #[test]
    fn an_animation_past_the_limit_of_an_answer_shows_its_first_frame() {
        let g = gif(40);
        for (ids, cap) in MODES {
            let limits = Limits { pixels: MAX_ANIMATION_PIXELS, result: 1000 };
            assert_eq!(animated(&g, &info(&g), ids, cap, limits).ok().unwrap(), first_frame(&g), "ids {ids}");
        }
    }

    #[test]
    fn frames_that_show_the_same_picture_are_one_image() {
        // A B A B A A B: two pictures, seven frames
        let g = gif_of(&[0, 1, 0, 1, 0, 0, 1]);
        let v = animated(&g, &info(&g), 8, 128, LIMITS).ok().unwrap();
        let (kind, frames) = frames_of(&v);
        assert_eq!((kind, frames.len()), (KIND_SWAP, 7));
        let uploads: Vec<usize> = (0..7).filter(|&k| frames[k].windows(4).any(|w| w == b"a=t,")).collect();
        assert_eq!(uploads, vec![0, 1], "only the first frame of each picture is uploaded");
        // every other frame holds the placement of the image its picture lives in, and nothing else
        for k in 2..7 {
            assert!(frames[k].windows(4).any(|w| w == b"a=p,") && !frames[k].windows(2).any(|w| w == b"m="), "frame {k}");
        }
        let ids: Vec<u32> = frames.iter().map(|f| id_of(f)).collect();
        assert_eq!(ids, vec![1, 2, 1, 2, 1, 1, 2]);
        // the terminal holds two canvases
        assert_eq!(u64::from_le_bytes(v[16..24].try_into().unwrap()), 2 * 64);
    }

    #[test]
    fn the_room_of_an_animation_counts_its_distinct_pictures() {
        let g = gif_of(&[0, 1, 0, 1, 0, 0, 1]);
        // two ids hold the two pictures of seven frames; one id does not
        assert_eq!(frames_of(&animated(&g, &info(&g), 2, 128, LIMITS).ok().unwrap()).0, KIND_SWAP);
        assert_eq!(frames_of(&animated(&g, &info(&g), 1, 128, LIMITS).ok().unwrap()).0, KIND_REPLACE);
        // no cap at all: replace
        assert_eq!(frames_of(&animated(&g, &info(&g), 8, 0, LIMITS).ok().unwrap()).0, KIND_REPLACE);
    }

    /// The zlib stream of a PREPARE of `src` in the direct medium, for a job with this budget.
    fn zlib_of(src: &[u8], budget: Duration) -> Vec<u8> {
        let mut r = b"JIQ1".to_vec();
        r.extend_from_slice(&1u32.to_le_bytes());
        r.extend_from_slice(&(src.as_ptr() as usize as u64).to_le_bytes());
        r.extend_from_slice(&(src.len() as u64).to_le_bytes());
        r.extend_from_slice(&[ENC_AUTO, MODE_STATIC, MEDIUM_DIRECT, FLAG_VIRTUAL, 0, 0]);
        for v in [40u16, 20, 1, 1, 0] {
            r.extend_from_slice(&v.to_le_bytes());
        }
        for v in [40u32, 20, 0, 128, 1, 1] {
            r.extend_from_slice(&v.to_le_bytes());
        }
        let cancel = AtomicBool::new(false);
        let cx = JobCx { cancel: &cancel, on_worker: true, shm: None };
        let o = prepare_within(&r, &cx, budget).ok().unwrap();
        // the start of the stream: the base64 of the first chunk, between ; and ESC
        let at = 1 + o.iter().position(|&c| c == b';').unwrap();
        let end = at + o[at..].iter().position(|&c| c == 0x1b).unwrap();
        probe::B64.decode(&o[at..end]).unwrap()
    }

    /// Whether this zlib stream is stored blocks: a canvas of one colour shrinks to almost nothing.
    fn is_stored(z: &[u8]) -> bool {
        z.len() > 1000
    }

    #[test]
    fn an_svg_with_no_time_left_is_sent_as_it_is() {
        let svg = b"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\" fill=\"#0a0\"/></svg>";
        assert!(!is_stored(&zlib_of(svg, Duration::from_secs(10))));
        assert!(is_stored(&zlib_of(svg, Duration::ZERO)));
    }

    #[test]
    fn a_picture_has_no_clock_to_save_time_for() {
        let mut bmp = b"BM".to_vec();
        bmp.extend_from_slice(&(54u32 + 40 * 20 * 3).to_le_bytes());
        bmp.extend_from_slice(&[0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0, 40, 0, 0, 0, 20, 0, 0, 0, 1, 0, 24, 0]);
        bmp.extend_from_slice(&[0; 24]);
        bmp.extend_from_slice(&[0x40; 40 * 20 * 3]);
        assert!(!is_stored(&zlib_of(&bmp, Duration::ZERO)));
    }

    #[test]
    fn a_file_with_more_frames_than_its_header_says_shows_its_first_frame() {
        let g = gif(40);
        let mut said = info(&g);
        said.frames = 2;
        for (ids, cap) in MODES {
            let limits = Limits { pixels: 2 * 4 * 4, result: MAX_RESULT };
            assert_eq!(animated(&g, &said, ids, cap, limits).ok().unwrap(), first_frame(&g), "ids {ids}");
        }
    }
}
