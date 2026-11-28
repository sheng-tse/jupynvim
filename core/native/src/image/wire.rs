//! The byte formats of the image jobs (all little endian, fixed offsets).
//!
//! ```text
//! PROBE in   24  "JIP1" u8 enc, u8 mime, u16 0, u64 src_ptr, u64 src_len
//! PROBE out  32  "JIO1" u8 format, u8 animated, u8 need_async, u8 0,
//!                u32 w, u32 h, u32 frames, u32 loops, u64 xxh3
//! PREPARE in 60+ "JIQ1" u32 1 (version), u64 src_ptr, u64 src_len,
//!                u8 enc, u8 mode, u8 medium, u8 flags, u8 mime, u8 0,
//!                u16 cols, u16 rows, u16 cell_w, u16 cell_h, u16 0,
//!                u32 disp_w, u32 disp_h, u32 bg_rgb, u32 swap_cap_mb,
//!                u32 nids, u32 ids[nids]
//! PREPARE out (graphics)  "JIR1" u8 kind (0 static, 1 swap, 2 replace),
//!                u24 missing (an SVG's mask, else 0), u32 nframes, u32 loops, u64 terminal_bytes,
//!                per frame { u32 delay_ms, u32 len, bytes },
//!                u32 nnames, per name { u8 len, bytes }
//! PREPARE out (text)      "JIT1" u16 cols, u16 rows, per row u16 nruns
//!                and runs { u16 count, u8 fg r g b, u8 bg r g b, u8 fg256, u8 bg256 }
//! PREPARE out (text, flags bit 4)  "JIT2": the JIT1 answer byte for byte,
//!                then cols * rows bytes, one a cell, row by row: 0 a space,
//!                k from 1 to 32 the character U+257F + k (U+2580 to U+259F)
//! missing (u24 of JIR1, or after the last byte of a JIT1 or JIT2 answer a u32 that is there only when it is
//!                not 0): bit n below 20 says the font pack n of `scripts` would draw characters of an SVG
//!                that no face has (bit 0 CJK, 1 emoji, 4 to 19 the scripts of Noto Sans), bit 20 that the
//!                HTML of a `foreignObject` held what the layout does not model (a table, a picture, a float)
//! UNLINK in  u16 count, per name { u8 len, bytes }      out u32 removed
//! QUERY in   u32 query id, u8 flags (bit 0: wrap for tmux, bit 1: quiet, q=2: the terminal answers
//!            nothing, for an editor that cannot take the answer), optional u8 medium
//!            (absent or 0: a shared-memory object, 1: the direct question, a 1 x 1 pixel in the escape
//!            itself, so no object and an empty name, 2: a temporary file; else an error)
//!            out u8 name_len, name (an object's name or a file's path; empty for medium 1), then the
//!            escape (rest of the buffer)
//! TMUX_WRAP in bytes, out the wrapped bytes
//! TTY_SIZE in u32 pid, out u16 rows, u16 cols, u16 xpixel, u16 ypixel
//! B64_ENCODE in bytes, out standard base64 without line breaks
//! ```
//!
//! enc: 0 auto, 1 raw bytes, 2 base64 text. mime / format codes: 0 sniff
//! (PREPARE and PROBE input), 1 png, 2 jpeg, 3 gif, 4 webp, 5 bmp, 6 svg.
//! mode: 0 static, 1 animate, 2 text. medium: 0 shared memory, 1 direct, 2 a
//! temporary file (`t=t`, the library writes the canvas under the temp folder
//! and the terminal reads and removes it).
//! flags: bit 0 wrap every APC for tmux, bit 1 virtual placement (U=1),
//! bit 2 a dark colour scheme: the canvas the image lands on is dark, so an
//! SVG takes the dark side of `light-dark()`, `prefers-color-scheme` and
//! `color-scheme` (the image key holds it too). Bit 3 (medium 0 only): the
//! terminal confirmed that it reads temporary files, so a canvas that cannot
//! go by shared memory (the object cannot be made) goes by file before it goes
//! direct. Bit 4 (text mode only, ignored
//! in the other modes): the block characters of the cells (`blocks.rs`).
//! The source is read in place through `src_ptr` and `src_len`; the caller
//! keeps it alive and unchanged until the job is done.

use crate::runtime::jobs::JobErr;

pub const FMT_PNG: u8 = 1;
pub const FMT_JPEG: u8 = 2;
pub const FMT_GIF: u8 = 3;
pub const FMT_WEBP: u8 = 4;
pub const FMT_BMP: u8 = 5;
pub const FMT_SVG: u8 = 6;

pub const ENC_AUTO: u8 = 0;
pub const ENC_RAW: u8 = 1;
pub const ENC_B64: u8 = 2;

pub const MODE_STATIC: u8 = 0;
pub const MODE_ANIMATE: u8 = 1;
pub const MODE_TEXT: u8 = 2;

pub const MEDIUM_SHM: u8 = 0;
pub const MEDIUM_DIRECT: u8 = 1;
pub const MEDIUM_FILE: u8 = 2;

pub const FLAG_WRAP: u8 = 1;
pub const FLAG_VIRTUAL: u8 = 2;
pub const FLAG_DARK: u8 = 4;
pub const FLAG_FILE_OK: u8 = 8;
pub const FLAG_BLOCKS: u8 = 16;

pub const KIND_STATIC: u8 = 0;
pub const KIND_SWAP: u8 = 1;
pub const KIND_REPLACE: u8 = 2;

/// The most bytes of source one job reads (1 GiB).
pub const MAX_SOURCE: u64 = 1 << 30;

/// A failure with this message.
pub fn err<T>(m: impl Into<String>) -> Result<T, JobErr> {
    Err(JobErr::Err(m.into()))
}

/// A bounds-checked little endian reader.
pub struct Rd<'a> {
    b: &'a [u8],
    at: usize,
    what: &'static str,
}

impl<'a> Rd<'a> {
    pub fn new(b: &'a [u8], what: &'static str) -> Self {
        Rd { b, at: 0, what }
    }
    fn take(&mut self, n: usize) -> Result<&'a [u8], JobErr> {
        if self.b.len() - self.at < n {
            return err(format!("{} request is truncated ({} bytes, wanted at least {})", self.what, self.b.len(), self.at + n));
        }
        let s = &self.b[self.at..self.at + n];
        self.at += n;
        Ok(s)
    }
    pub fn bytes(&mut self, n: usize) -> Result<&'a [u8], JobErr> {
        self.take(n)
    }
    pub fn u8(&mut self) -> Result<u8, JobErr> {
        Ok(self.take(1)?[0])
    }
    pub fn u16(&mut self) -> Result<u16, JobErr> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap()))
    }
    pub fn u32(&mut self) -> Result<u32, JobErr> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    pub fn u64(&mut self) -> Result<u64, JobErr> {
        Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }
    pub fn rest(&self) -> &'a [u8] {
        &self.b[self.at..]
    }
    pub fn magic(&mut self, m: &[u8; 4]) -> Result<(), JobErr> {
        let got = self.take(4)?;
        if got != m {
            return err(format!("{} request: bad magic (wanted {})", self.what, String::from_utf8_lossy(m)));
        }
        Ok(())
    }
}

/// A source named by address and length. The address is the caller's; the
/// library reads it only for the length of the job.
///
/// # Safety
/// `ptr` is valid for `len` bytes and unchanged until the job ends (the
/// header's rule for input of a job).
pub unsafe fn source<'a>(ptr: u64, len: u64) -> Result<&'a [u8], JobErr> {
    if len == 0 {
        return err("the image source is empty");
    }
    if len > MAX_SOURCE {
        return err(format!("the image source is {len} bytes, over the limit of {MAX_SOURCE}"));
    }
    if ptr == 0 {
        return err("the image source pointer is null");
    }
    // SAFETY: the caller's contract.
    Ok(unsafe { std::slice::from_raw_parts(ptr as usize as *const u8, len as usize) })
}

#[derive(Debug, Clone, Copy)]
pub struct ProbeReq {
    pub enc: u8,
    pub mime: u8,
    pub src_ptr: u64,
    pub src_len: u64,
}

pub fn parse_probe(input: &[u8]) -> Result<ProbeReq, JobErr> {
    let mut r = Rd::new(input, "PROBE");
    r.magic(b"JIP1")?;
    let enc = r.u8()?;
    let mime = r.u8()?;
    r.u16()?;
    let src_ptr = r.u64()?;
    let src_len = r.u64()?;
    if enc > ENC_B64 {
        return err(format!("PROBE: unknown enc {enc}"));
    }
    if mime > FMT_SVG {
        return err(format!("PROBE: unknown mime code {mime}"));
    }
    Ok(ProbeReq { enc, mime, src_ptr, src_len })
}

#[derive(Debug, Clone)]
pub struct PrepReq {
    pub src_ptr: u64,
    pub src_len: u64,
    pub enc: u8,
    pub mode: u8,
    pub medium: u8,
    pub flags: u8,
    pub mime: u8,
    pub cols: u16,
    pub rows: u16,
    pub cell_w: u16,
    pub cell_h: u16,
    pub disp_w: u32,
    pub disp_h: u32,
    pub bg_rgb: u32,
    pub swap_cap_mb: u32,
    pub ids: Vec<u32>,
}

impl PrepReq {
    pub fn wrap(&self) -> bool {
        self.flags & FLAG_WRAP != 0
    }
    pub fn virtual_placement(&self) -> bool {
        self.flags & FLAG_VIRTUAL != 0
    }
    pub fn dark(&self) -> bool {
        self.flags & FLAG_DARK != 0
    }
    /// The terminal reads temporary files: a canvas that cannot go by shared memory goes by file.
    pub fn file_ok(&self) -> bool {
        self.flags & FLAG_FILE_OK != 0
    }
    /// Asked for the block characters of a text answer (text mode only).
    pub fn blocks(&self) -> bool {
        self.flags & FLAG_BLOCKS != 0
    }
    pub fn canvas_w(&self) -> u64 {
        self.cols as u64 * self.cell_w as u64
    }
    pub fn canvas_h(&self) -> u64 {
        self.rows as u64 * self.cell_h as u64
    }
}

pub fn parse_prepare(input: &[u8]) -> Result<PrepReq, JobErr> {
    let mut r = Rd::new(input, "PREPARE");
    r.magic(b"JIQ1")?;
    let version = r.u32()?;
    if version != 1 {
        return err(format!("PREPARE: unknown request version {version}"));
    }
    let src_ptr = r.u64()?;
    let src_len = r.u64()?;
    let enc = r.u8()?;
    let mode = r.u8()?;
    let medium = r.u8()?;
    let flags = r.u8()?;
    let mime = r.u8()?;
    r.u8()?;
    let cols = r.u16()?;
    let rows = r.u16()?;
    let cell_w = r.u16()?;
    let cell_h = r.u16()?;
    r.u16()?;
    let disp_w = r.u32()?;
    let disp_h = r.u32()?;
    let bg_rgb = r.u32()?;
    let swap_cap_mb = r.u32()?;
    let nids = r.u32()? as usize;
    if enc > ENC_B64 {
        return err(format!("PREPARE: unknown enc {enc}"));
    }
    if mode > MODE_TEXT {
        return err(format!("PREPARE: unknown mode {mode}"));
    }
    if medium > MEDIUM_FILE {
        return err(format!("PREPARE: unknown medium {medium}"));
    }
    if mime > FMT_SVG {
        return err(format!("PREPARE: unknown mime code {mime}"));
    }
    if r.rest().len() != nids * 4 {
        return err(format!("PREPARE: {} bytes of ids for nids {nids}", r.rest().len()));
    }
    let mut ids = Vec::with_capacity(nids);
    for _ in 0..nids {
        ids.push(r.u32()?);
    }
    if cols == 0 || rows == 0 || cell_w == 0 || cell_h == 0 {
        return err("PREPARE: cols, rows and the cell size must be at least 1");
    }
    if disp_w == 0 || disp_h == 0 {
        return err("PREPARE: the display size must be at least 1 x 1");
    }
    let cw = cols as u64 * cell_w as u64;
    let ch = rows as u64 * cell_h as u64;
    if disp_w as u64 > cw || disp_h as u64 > ch {
        return err(format!("PREPARE: the display size {disp_w}x{disp_h} does not fit the canvas {cw}x{ch}"));
    }
    if mode != MODE_TEXT && ids.is_empty() {
        return err("PREPARE: at least one image id is needed");
    }
    Ok(PrepReq {
        src_ptr,
        src_len,
        enc,
        mode,
        medium,
        flags,
        mime,
        cols,
        rows,
        cell_w,
        cell_h,
        disp_w,
        disp_h,
        bg_rgb,
        swap_cap_mb,
        ids,
    })
}

/// The PROBE answer.
#[derive(Debug, Clone, Copy)]
pub struct ProbeOut {
    pub format: u8,
    pub animated: bool,
    pub need_async: bool,
    pub w: u32,
    pub h: u32,
    pub frames: u32,
    pub loops: u32,
    pub hash: u64,
}

pub fn build_probe(o: &ProbeOut) -> Vec<u8> {
    let mut v = Vec::with_capacity(32);
    v.extend_from_slice(b"JIO1");
    v.push(o.format);
    v.push(o.animated as u8);
    v.push(o.need_async as u8);
    v.push(0);
    v.extend_from_slice(&o.w.to_le_bytes());
    v.extend_from_slice(&o.h.to_le_bytes());
    v.extend_from_slice(&o.frames.to_le_bytes());
    v.extend_from_slice(&o.loops.to_le_bytes());
    v.extend_from_slice(&o.hash.to_le_bytes());
    v
}

/// One frame of a graphics answer: its delay and the bytes to write (an
/// escape stream for static and swap, base64 text of a PNG for replace).
pub struct FrameOut {
    pub delay_ms: u32,
    pub bytes: Vec<u8>,
}

pub fn build_graphics(kind: u8, loops: u32, terminal_bytes: u64, frames: &[FrameOut], names: &[String]) -> Vec<u8> {
    build_graphics_noted(kind, loops, terminal_bytes, frames, names, 0)
}

/// [`build_graphics`] with the mask of an SVG's drawing in the three bytes after the kind (little endian):
/// bit `n` below 20 says the pack `n` of `scripts` would draw characters no face has, bit 20 that the HTML
/// of a `foreignObject` held what the layout does not model.
pub fn build_graphics_noted(kind: u8, loops: u32, terminal_bytes: u64, frames: &[FrameOut], names: &[String], missing: u32) -> Vec<u8> {
    let total: usize = frames.iter().map(|f| f.bytes.len() + 8).sum();
    let mut v = Vec::with_capacity(32 + total + names.iter().map(|n| n.len() + 1).sum::<usize>());
    v.extend_from_slice(b"JIR1");
    v.push(kind);
    v.extend_from_slice(&missing.to_le_bytes()[..3]);
    v.extend_from_slice(&(frames.len() as u32).to_le_bytes());
    v.extend_from_slice(&loops.to_le_bytes());
    v.extend_from_slice(&terminal_bytes.to_le_bytes());
    for f in frames {
        v.extend_from_slice(&f.delay_ms.to_le_bytes());
        v.extend_from_slice(&(f.bytes.len() as u32).to_le_bytes());
        v.extend_from_slice(&f.bytes);
    }
    v.extend_from_slice(&(names.len() as u32).to_le_bytes());
    for n in names {
        v.push(n.len() as u8);
        v.extend_from_slice(n.as_bytes());
    }
    v
}
