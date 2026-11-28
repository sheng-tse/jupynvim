//! Kitty graphics escapes: the shared-memory transmit, the temporary-file
//! transmit, the direct transmit (zlib, base64, chunks of at most 4096 bytes),
//! the placement, the tmux wrap, and the box-size PNG of a replace-mode
//! animation frame.
//!
//! A chunk is `ESC _ G <keys> ; <payload> ESC \`. With the tmux flag every
//! chunk is wrapped on its own as `ESC P tmux ; <the chunk, each ESC
//! doubled> ESC \`: tmux drops one very large DCS.

use std::time::{Duration, Instant};

use base64::Engine;
use flate2::{Compress, Compression, FlushCompress, Status};

use super::probe::B64;
use super::wire::err;
use crate::runtime::jobs::JobErr;

/// The largest payload of one chunk.
pub const CHUNK: usize = 4096;
/// Raw bytes that encode to one full chunk (4096 / 4 * 3).
const RAW_PER_CHUNK: usize = CHUNK / 4 * 3;

const ESC: u8 = 0x1b;
const WRAP_HEAD: &[u8] = b"\x1bPtmux;";
const WRAP_TAIL: &[u8] = b"\x1b\\";

/// `ESC P tmux ; <s with every ESC doubled> ESC \`, built in one pass.
pub fn tmux_wrap(s: &[u8]) -> Vec<u8> {
    // At most twice the input plus the frame; the pages that stay untouched
    // are never made resident, so no second pass counts the ESCs first.
    let mut out = Vec::with_capacity(WRAP_HEAD.len() + 2 * s.len() + WRAP_TAIL.len());
    out.extend_from_slice(WRAP_HEAD);
    let mut last = 0;
    for i in memchr::memchr_iter(ESC, s) {
        out.extend_from_slice(&s[last..=i]);
        out.push(ESC);
        last = i + 1;
    }
    out.extend_from_slice(&s[last..]);
    out.extend_from_slice(WRAP_TAIL);
    out
}

/// Write one command: `ESC _ G keys ; body ESC \`, with a body that holds
/// no ESC (base64 text), wrapped for tmux when `wrap`. The ESCs of the frame
/// are the only ones to double, so no scan of the body is needed.
fn put_head(out: &mut Vec<u8>, keys: &[u8], wrap: bool) {
    if wrap {
        out.extend_from_slice(WRAP_HEAD);
        out.extend_from_slice(b"\x1b\x1b_G");
    } else {
        out.extend_from_slice(b"\x1b_G");
    }
    out.extend_from_slice(keys);
    out.push(b';');
}

fn put_tail(out: &mut Vec<u8>, wrap: bool) {
    if wrap {
        out.extend_from_slice(b"\x1b\x1b\\\x1b\\");
    } else {
        out.extend_from_slice(b"\x1b\\");
    }
}

/// One complete command; `payload` holds no ESC. Without a payload the `;`
/// is left out.
pub fn apc(keys: &str, payload: &[u8], wrap: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity(keys.len() + payload.len() + 24);
    put_head(&mut out, keys.as_bytes(), wrap);
    if payload.is_empty() {
        out.pop();
    }
    out.extend_from_slice(payload);
    put_tail(&mut out, wrap);
    out
}

/// The overhead of one chunk around its payload for these keys.
fn chunk_overhead(keys_len: usize, wrap: bool) -> usize {
    // ESC _ G keys ; payload ESC \  (+ wrap: 7 head, 2 tail, 2 doubled ESC)
    3 + keys_len + 1 + 2 + if wrap { WRAP_HEAD.len() + WRAP_TAIL.len() + 2 } else { 0 }
}

fn later_keys(last: bool) -> &'static [u8] {
    if last {
        b"m=0,q=2"
    } else {
        b"m=1,q=2"
    }
}

/// Split base64 `payload` (no ESC in it) into chunks of at most [`CHUNK`]
/// bytes. The first chunk carries `first_keys` and `m=1` (or `m=0` when it is
/// the only one); the others carry `m=1,q=2`, the last `m=0,q=2`.
pub fn chunk_b64(first_keys: &str, payload: &[u8], wrap: bool) -> Vec<u8> {
    let n = payload.len().div_ceil(CHUNK).max(1);
    let first = format!("{first_keys},m={}", (n > 1) as u8);
    let total = payload.len() + chunk_overhead(first.len(), wrap) + (n - 1) * chunk_overhead(7, wrap);
    let mut out = Vec::with_capacity(total);
    for k in 0..n {
        let body = &payload[(k * CHUNK).min(payload.len())..((k + 1) * CHUNK).min(payload.len())];
        put_head(&mut out, if k == 0 { first.as_bytes() } else { later_keys(k + 1 == n) }, wrap);
        out.extend_from_slice(body);
        put_tail(&mut out, wrap);
    }
    out
}

/// Past this many bytes zlib runs at its fastest level, which takes half the
/// processor time of level 6.
pub const FAST_ZLIB_BYTES: usize = 64 << 20;
/// Bytes between two looks at the clock. The piece compressed after the last
/// look that found time left is what the answer can be late by, so it is small:
/// 64 KiB of noise take about a millisecond at level 6 and a few on a busy
/// machine, where a MiB took 15 ms and then several times that, enough to
/// answer past the moment due (measured with transmits of noise beside load).
pub const ZLIB_PIECE: usize = 1 << 16;
/// The most bytes of one stored block of deflate.
const STORED_BLOCK: usize = 65535;
/// What stored blocks, base64 and the chunks take a byte of canvas on a busy machine.
const AFTER_ZLIB_NS_PER_BYTE: u64 = 4;

/// Push `input` into `z`, growing `out` as it needs.
fn feed(z: &mut Compress, mut input: &[u8], out: &mut Vec<u8>, flush: FlushCompress) -> Result<(), JobErr> {
    let finishing = matches!(flush, FlushCompress::Finish);
    loop {
        out.reserve(2 * ZLIB_PIECE);
        let seen = z.total_in();
        let status = z.compress_vec(input, out, flush);
        input = &input[(z.total_in() - seen) as usize..];
        match status {
            Ok(Status::StreamEnd) => return Ok(()),
            Ok(_) if !finishing && input.is_empty() && out.len() < out.capacity() => return Ok(()),
            Ok(_) => {}
            Err(_) => return err("zlib failed"),
        }
    }
}

/// The end of a zlib stream that a sync flush left on a byte boundary: `rest`
/// as stored blocks, the last one final, and the checksum of all of `raw`.
fn store(raw: &[u8], rest: &[u8], out: &mut Vec<u8>) {
    out.reserve(rest.len() + rest.len() / STORED_BLOCK * 5 + 16);
    let mut left = rest.len();
    for block in rest.chunks(STORED_BLOCK) {
        left -= block.len();
        let n = block.len() as u16;
        out.push((left == 0) as u8);
        out.extend_from_slice(&n.to_le_bytes());
        out.extend_from_slice(&(!n).to_le_bytes());
        out.extend_from_slice(block);
    }
    out.extend_from_slice(&simd_adler32::adler32(&raw).to_be_bytes());
}

/// zlib (RFC 1950) of `raw`, compressed for as long as `behind(done)` says
/// no, looked at every [`ZLIB_PIECE`] bytes; the rest goes as stored blocks,
/// which take a copy whatever the pixels are.
pub fn zlib_while(raw: &[u8], mut behind: impl FnMut(usize) -> bool) -> Result<Vec<u8>, JobErr> {
    let level = if raw.len() > FAST_ZLIB_BYTES { 1 } else { 6 };
    let mut z = Compress::new(Compression::new(level), true);
    let mut out = Vec::with_capacity(raw.len() / 3 + 64);
    for (k, piece) in raw.chunks(ZLIB_PIECE).enumerate() {
        if behind(k * ZLIB_PIECE) {
            feed(&mut z, &[], &mut out, FlushCompress::Sync)?;
            store(raw, &raw[k * ZLIB_PIECE..], &mut out);
            return Ok(out);
        }
        feed(&mut z, piece, &mut out, FlushCompress::None)?;
    }
    feed(&mut z, &[], &mut out, FlushCompress::Finish)?;
    Ok(out)
}

/// When compressing a canvas of `len` bytes must stop for an answer due at
/// `by`: what stored blocks, base64 and the chunks take after it is
/// [`AFTER_ZLIB_NS_PER_BYTE`] a byte, so the rest is stored from here and the
/// answer is still in time. A moment before the start of the clock's own
/// count is long past: stop at once.
pub fn stop_at(by: Instant, len: usize) -> Instant {
    by.checked_sub(Duration::from_nanos((len as u64).saturating_mul(AFTER_ZLIB_NS_PER_BYTE))).unwrap_or_else(Instant::now)
}

/// zlib of `raw`. With `by`, the moment a job's answer is due, compressing
/// goes on until [`stop_at`] and the rest is stored as it is: a job with a
/// clock has no way to know beforehand what the pixels and a busy machine
/// will make of the time left, and a copy of the rest costs the same whatever
/// the pixels are.
pub fn zlib(raw: &[u8], by: Option<Instant>) -> Result<Vec<u8>, JobErr> {
    let Some(by) = by else {
        return zlib_while(raw, |_| false);
    };
    let stop = stop_at(by, raw.len());
    zlib_while(raw, |_| Instant::now() >= stop)
}

/// The transmit of a canvas `w` x `h` RGBA through the control channel
/// itself: zlib, base64, chunks of at most 4096 bytes, the first with
/// `a=t,f=32,s=,v=,o=z,i=,q=2`.
pub fn direct_transmit(canvas: &[u8], w: u32, h: u32, id: u32, wrap: bool, by: Option<Instant>) -> Result<Vec<u8>, JobErr> {
    let z = zlib(canvas, by)?;
    // base64 straight into the chunks: 3072 raw bytes encode to one full chunk
    let n = z.len().div_ceil(RAW_PER_CHUNK).max(1);
    let first = format!("a=t,f=32,s={w},v={h},o=z,i={id},q=2,m={}", (n > 1) as u8);
    let total = z.len().div_ceil(3) * 4 + chunk_overhead(first.len(), wrap) + (n - 1) * chunk_overhead(7, wrap);
    let mut out = Vec::with_capacity(total);
    for k in 0..n {
        let raw = &z[(k * RAW_PER_CHUNK).min(z.len())..((k + 1) * RAW_PER_CHUNK).min(z.len())];
        put_head(&mut out, if k == 0 { first.as_bytes() } else { later_keys(k + 1 == n) }, wrap);
        let at = out.len();
        out.resize(at + raw.len().div_ceil(3) * 4, 0);
        let wrote = B64.encode_slice(raw, &mut out[at..]).map_err(|e| JobErr::Err(format!("base64: {e}")))?;
        out.truncate(at + wrote);
        put_tail(&mut out, wrap);
    }
    Ok(out)
}

/// The transmit of a canvas held in a shared-memory object: the escape
/// names the object and its size; the terminal reads it.
pub fn shm_transmit(name: &str, w: u32, h: u32, id: u32, len: usize, wrap: bool) -> Vec<u8> {
    let keys = format!("a=t,f=32,s={w},v={h},t=s,S={len},i={id},q=2");
    let payload = B64.encode(name.as_bytes());
    apc(&keys, payload.as_bytes(), wrap)
}

/// The transmit of a canvas written to the temporary file `path`: the escape
/// names the file, and the terminal reads it whole and removes it. It carries no
/// `S` key (Ghostty 1.3.1 refuses a file of exactly `S` bytes or more, and the file
/// is the canvas, `w * h * 4` bytes, whatever it says) and no `O` key.
pub fn file_transmit(path: &str, w: u32, h: u32, id: u32, wrap: bool) -> Vec<u8> {
    let keys = format!("a=t,f=32,s={w},v={h},t=t,i={id},q=2");
    let payload = B64.encode(path.as_bytes());
    apc(&keys, payload.as_bytes(), wrap)
}

/// The placement of image `id` over `cols` x `rows` cells: virtual
/// (Unicode placeholders) or at the cursor without moving it.
pub fn placement(id: u32, cols: u32, rows: u32, virt: bool, wrap: bool) -> Vec<u8> {
    let keys = if virt {
        format!("a=p,U=1,i={id},p=1,c={cols},r={rows},q=2")
    } else {
        format!("a=p,i={id},p=1,c={cols},r={rows},C=1,q=2")
    };
    apc(&keys, b"", wrap)
}

/// What a question of `QUERY` asks the terminal to read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum QueryKind {
    /// the shared-memory object named `name` (`t=s`)
    Shm,
    /// the temporary file at the path `name` (`t=t`)
    File,
    /// three bytes of pixel sent in the escape itself (`t=d`): no name
    Direct,
}

/// The query escape of `QUERY`: asks whether the terminal can read the
/// shared-memory object named `name`, or, with `QueryKind::File`, the temporary file at
/// the path `name`, or, with `QueryKind::Direct`, whether it takes a 1 x 1 pixel sent in the
/// escape itself (the transmission every terminal that draws images takes: `name` is not used).
/// With `quiet` it adds `q=2` and the terminal answers nothing
/// (an editor that is handed no APC answers has the answer typed into its buffer
/// as keys: it learns from the object being read instead).
pub fn query_escape(qid: u32, name: &str, kind: QueryKind, wrap: bool, quiet: bool) -> Vec<u8> {
    let (payload, medium) = match kind {
        QueryKind::Shm => (B64.encode(name.as_bytes()), 's'),
        QueryKind::File => (B64.encode(name.as_bytes()), 't'),
        QueryKind::Direct => (B64.encode([0u8; 3]), 'd'),
    };
    let q = if quiet { ",q=2" } else { "" };
    apc(&format!("a=q,i={qid},s=1,v=1,f=24,t={medium}{q}"), payload.as_bytes(), wrap)
}

/// The distinct RGBA values of a canvas when there are at most 256, as the
/// palette (RGB), the alpha of each entry and the index of every pixel; `None`
/// at the 257th. The frames of a GIF always fit (it has at most 256 colours a
/// frame), a photograph never does, and the scan stops at once for it.
fn indexed(canvas: &[u8]) -> Option<(Vec<u8>, Vec<u8>, Vec<u8>)> {
    const SLOTS: usize = 1024;
    let mut key = [0u32; SLOTS];
    let mut idx_of = [0u8; SLOTS];
    let mut used = [false; SLOTS];
    let mut pal: Vec<u8> = Vec::new();
    let mut alpha: Vec<u8> = Vec::new();
    let mut out = Vec::with_capacity(canvas.len() / 4);
    let (mut last_key, mut last_idx) = (0u32, 0u8);
    let mut have_last = false;
    for px in canvas.chunks_exact(4) {
        let k = u32::from_le_bytes([px[0], px[1], px[2], px[3]]);
        if have_last && k == last_key {
            out.push(last_idx);
            continue;
        }
        let mut slot = (k.wrapping_mul(0x9E37_79B1) >> 22) as usize & (SLOTS - 1);
        let i = loop {
            if !used[slot] {
                if alpha.len() == 256 {
                    return None;
                }
                used[slot] = true;
                key[slot] = k;
                idx_of[slot] = alpha.len() as u8;
                pal.extend_from_slice(&px[..3]);
                alpha.push(px[3]);
                break idx_of[slot];
            }
            if key[slot] == k {
                break idx_of[slot];
            }
            slot = (slot + 1) & (SLOTS - 1);
        };
        last_key = k;
        last_idx = i;
        have_last = true;
        out.push(i);
    }
    Some((pal, alpha, out))
}

/// A PNG of an RGBA canvas, as base64 text: indexed (a byte a pixel) when the
/// canvas has at most 256 colours, as the frames of a GIF do, else RGB when no
/// pixel is transparent, else RGBA, at a fast compression level.
pub fn png_b64(canvas: &[u8], w: u32, h: u32) -> Result<Vec<u8>, JobErr> {
    use image::codecs::png::{CompressionType, FilterType, PngEncoder};
    use image::ImageEncoder;
    let mut out = Vec::with_capacity(canvas.len() / 4 + 1024);
    if let Some((pal, alpha, idx)) = indexed(canvas) {
        let mut enc = png::Encoder::new(&mut out, w, h);
        enc.set_color(png::ColorType::Indexed);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_palette(pal);
        if alpha.iter().any(|&a| a != 255) {
            enc.set_trns(alpha);
        }
        enc.set_compression(png::Compression::Balanced);
        enc.set_filter(png::Filter::NoFilter);
        let done = enc.write_header().and_then(|mut wr| wr.write_image_data(&idx).and_then(|_| wr.finish()));
        if let Err(e) = done {
            return err(format!("could not encode a frame: {e}"));
        }
        return Ok(B64.encode(&out).into_bytes());
    }
    let enc = PngEncoder::new_with_quality(&mut out, CompressionType::Fast, FilterType::Adaptive);
    let opaque = canvas.chunks_exact(4).all(|px| px[3] == 255);
    let done = if opaque {
        let rgb: Vec<u8> = canvas.chunks_exact(4).flat_map(|px| [px[0], px[1], px[2]]).collect();
        enc.write_image(&rgb, w, h, image::ExtendedColorType::Rgb8)
    } else {
        enc.write_image(canvas, w, h, image::ExtendedColorType::Rgba8)
    };
    if let Err(e) = done {
        return err(format!("could not encode a frame: {e}"));
    }
    Ok(B64.encode(&out).into_bytes())
}
