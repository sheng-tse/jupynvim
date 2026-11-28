//! The wire protocol between the library and the web helper.
//!
//! One Unix stream socket carries every request, reply and event in order.
//! A frame is a fixed 48-byte little-endian header, then a JSON head, then
//! an opaque body:
//!
//! | off | type | field    | meaning                                         |
//! |-----|------|----------|-------------------------------------------------|
//! | 0   | u32  | len      | bytes after this field: 44 + head + body        |
//! | 4   | u16  | op       | the operation ([`HELLO`] ... [`EV_VIEW_LOST`])  |
//! | 6   | u16  | flags    | [`F_FD`], [`F_ERROR`], [`F_CACHE`], [`F_PNG`]   |
//! | 8   | u64  | job      | the library's job id; 0 for events and hello    |
//! | 16  | u64  | view     | view id or 0                                    |
//! | 24  | u32  | head_len | JSON head length                                |
//! | 28  | u32  | width    | frame pixels when F_FD, else 0                  |
//! | 32  | u32  | height   |                                                 |
//! | 36  | u32  | stride   | bytes per row, width x 4 (with F_PNG: its size) |
//! | 40  | u64  | seq      | the view's frame sequence when F_FD, else 0     |
//!
//! Pixels never travel in the stream. A frame with `F_FD` carries one
//! shared memory descriptor as `SCM_RIGHTS`, attached to the frame's first
//! byte; the reader queues received descriptors in arrival order and each
//! `F_FD` frame takes the oldest one, after checking that it arrived with
//! that frame's bytes. Anything outside the limits ([`MAX_LEN`],
//! [`MAX_HEAD`], [`MAX_SIDE`], [`MAX_AREA`]) is `InvalidData` and the
//! connection is closed. The library never parses heads; only the helper
//! and the callers do.
//!
//! Neither side can be killed by SIGPIPE: every send uses `MSG_NOSIGNAL`,
//! and on Apple platforms the sockets also carry `SO_NOSIGPIPE`.
//!
//! Heads the callers rely on beyond the plain request and reply shapes:
//!
//! - A `RENDER`, `VIEW_OPEN` or `VIEW_LOAD` reply has `timed_out: true`
//!   when the page was not ready within `timeout_ms`. A page that answered
//!   late (its own timeout) gives a frame of its measured size. A page that
//!   never answered gives the fallback: the full request width by the
//!   request's `height`, or 300 CSS pixels without one, and
//!   `content_width` and `content_height` are null.
//! - `EV_VIEW_LOST` `{"view":..,"reason":..}`: the helper sends reason
//!   `page crashed` (the live view's page process died), `cancelled` (a
//!   running `VIEW_LOAD` was cancelled, which destroys the view) or
//!   `timeout` (a `VIEW_LOAD`, `VIEW_RESIZE` or `VIEW_CAPTURE` hit its
//!   hard timeout: a load has `timeout_ms + 2000` from its start, then its
//!   settle, paint and snapshot have `timeout_ms + 2000` from the load; a
//!   resize or capture has `timeout_ms + 2000` from its paint. The page
//!   stopped answering, and the view is destroyed; the request itself fails
//!   `timeout`). The library adds `engine restarted` (the
//!   helper died) and `stopped` (the helper was stopped). After any of
//!   these the view id is free and every request on it fails.
//! - No `EV_FRAME` of a view follows the reply to its `VIEW_VISIBLE`
//!   `false`, and every frame's `width` and `height` are its own head's
//!   `css_width` and `css_height` times the view's scale, rounded, and at
//!   least 1 each: a request whose width or height times its scale rounds
//!   to 0 is refused (`bad_request`), and a frame is never wider than its
//!   view.
//!
//! No single message can silence the helper. It checks every message
//! against the limits before sending (see [`refusal`]), so the page can
//! never make it send one that [`send`] would refuse:
//!
//! - A `VIEW_EVAL` whose value would make the reply's head larger than
//!   [`MAX_HEAD`] fails with code `script` and a short error naming the
//!   limit.
//! - The text of an `F_ERROR` head (an exception, an engine error) is cut
//!   to its first 16 KiB, ending with a note that it was cut, so every
//!   error head is small.
//! - A page message whose `EV_MESSAGE` head would be larger than
//!   [`MAX_HEAD`] is dropped and logged as a warning; it is never sent.
//! - An engine snapshot whose pixel size is not the frame size the helper
//!   computed, or is outside the limits, fails its job with code `engine`
//!   (a live view's is dropped and logged).
//! - Any other reply outside the limits becomes a small `F_ERROR` with code
//!   `engine`, any other event is dropped and logged, and the helper's
//!   writer itself logs and skips a message the limits refuse instead of
//!   stopping; only a failed write to the socket stops it.

use std::collections::VecDeque;
use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};

/// Bytes in a header.
pub const HEADER_LEN: usize = 48;
/// The smallest `len`: the rest of the header after the length field.
pub const LEN_MIN: u32 = 44;
/// The largest `len`.
pub const MAX_LEN: u32 = 256 << 20;
/// The largest JSON head.
pub const MAX_HEAD: u32 = 4 << 20;
/// The largest frame width or height in pixels.
pub const MAX_SIDE: u32 = 10_000;
/// The largest frame area in pixels.
pub const MAX_AREA: u64 = 16_777_216;
/// The protocol revision the helper reports in its hello reply.
pub const PROTO: u32 = 1;
/// Descriptors one receive can take; more is a protocol error.
pub const MAX_FDS: usize = 8;

/// One shared memory descriptor travels with this frame.
pub const F_FD: u16 = 1;
/// The reply's head is an error object.
pub const F_ERROR: u16 = 2;
/// A request the library may answer from its frame cache.
pub const F_CACHE: u16 = 4;
/// The reply's frame is a PNG, not pixels: a render asked with `format`
/// `png`. Only a `REPLY` with `F_FD` carries it; `width` and `height` are
/// the image's size in pixels (within [`MAX_SIDE`] and [`MAX_AREA`]) and
/// `stride` is the PNG's length in bytes, 8 to [`MAX_LEN`].
pub const F_PNG: u16 = 8;

// Library to helper.
pub const HELLO: u16 = 1;
pub const RENDER: u16 = 2;
pub const VIEW_OPEN: u16 = 3;
pub const VIEW_LOAD: u16 = 4;
pub const VIEW_RESIZE: u16 = 5;
pub const VIEW_INPUT: u16 = 6;
pub const VIEW_POST: u16 = 7;
pub const VIEW_EVAL: u16 = 8;
pub const VIEW_CAPTURE: u16 = 9;
pub const VIEW_VISIBLE: u16 = 10;
pub const VIEW_CLOSE: u16 = 11;
pub const CANCEL: u16 = 12;
pub const PING: u16 = 13;
pub const SHUTDOWN: u16 = 14;
pub const DEBUG: u16 = 15;
// Helper to library.
pub const REPLY: u16 = 128;
pub const EV_FRAME: u16 = 129;
pub const EV_MESSAGE: u16 = 130;
pub const EV_VIEW_LOST: u16 = 131;

/// One frame of the protocol.
#[derive(Debug, Default)]
pub struct Msg {
    pub op: u16,
    pub flags: u16,
    pub job: u64,
    pub view: u64,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub seq: u64,
    pub head: Vec<u8>,
    pub body: Vec<u8>,
    /// The shared memory descriptor of an `F_FD` frame.
    pub fd: Option<OwnedFd>,
}

/// The header of `m`, its fields as they are (`len` from the head and body
/// lengths, saturating; [`send`] refuses anything over the limits first).
pub fn encode_header(m: &Msg) -> [u8; HEADER_LEN] {
    header_for(m, m.head.len(), m.body.len())
}

/// The header of `m`'s fields with a head and body of these lengths.
fn header_for(m: &Msg, head_len: usize, body_len: usize) -> [u8; HEADER_LEN] {
    let len = (LEN_MIN as u64 + head_len as u64 + body_len as u64).min(u32::MAX as u64) as u32;
    let head_len = (head_len as u64).min(u32::MAX as u64) as u32;
    let mut h = [0u8; HEADER_LEN];
    h[0..4].copy_from_slice(&len.to_le_bytes());
    h[4..6].copy_from_slice(&m.op.to_le_bytes());
    h[6..8].copy_from_slice(&m.flags.to_le_bytes());
    h[8..16].copy_from_slice(&m.job.to_le_bytes());
    h[16..24].copy_from_slice(&m.view.to_le_bytes());
    h[24..28].copy_from_slice(&head_len.to_le_bytes());
    h[28..32].copy_from_slice(&m.width.to_le_bytes());
    h[32..36].copy_from_slice(&m.height.to_le_bytes());
    h[36..40].copy_from_slice(&m.stride.to_le_bytes());
    h[40..48].copy_from_slice(&m.seq.to_le_bytes());
    h
}

/// A decoded header.
#[derive(Clone, Copy, Debug)]
struct Header {
    len: u32,
    op: u16,
    flags: u16,
    job: u64,
    view: u64,
    head_len: u32,
    width: u32,
    height: u32,
    stride: u32,
    seq: u64,
}

fn u16_at(b: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([b[at], b[at + 1]])
}

fn u32_at(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

fn u64_at(b: &[u8], at: usize) -> u64 {
    let mut x = [0u8; 8];
    x.copy_from_slice(&b[at..at + 8]);
    u64::from_le_bytes(x)
}

/// Why a frame with these sizes is outside the limits, if it is.
fn limits(len: u64, head_len: u64, width: u32, height: u32, stride: u32, flags: u16) -> Option<&'static str> {
    if len < LEN_MIN as u64 {
        return Some("len below the header size");
    }
    if len > MAX_LEN as u64 {
        return Some("len above the limit");
    }
    if head_len > MAX_HEAD as u64 {
        return Some("head above its limit");
    }
    if head_len > len - LEN_MIN as u64 {
        return Some("head_len beyond len");
    }
    if width > MAX_SIDE || height > MAX_SIDE {
        return Some("frame side above the limit");
    }
    if width as u64 * height as u64 > MAX_AREA {
        return Some("frame area above the limit");
    }
    if flags & F_PNG != 0 {
        if !(8..=MAX_LEN).contains(&stride) {
            return Some("a PNG's length is not 8 to the limit");
        }
    } else if stride as u64 != width as u64 * 4 {
        return Some("stride is not width x 4");
    }
    None
}

fn invalid(why: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("web protocol: {why}"))
}

fn parse_header(b: &[u8]) -> io::Result<Header> {
    let h = Header {
        len: u32_at(b, 0),
        op: u16_at(b, 4),
        flags: u16_at(b, 6),
        job: u64_at(b, 8),
        view: u64_at(b, 16),
        head_len: u32_at(b, 24),
        width: u32_at(b, 28),
        height: u32_at(b, 32),
        stride: u32_at(b, 36),
        seq: u64_at(b, 40),
    };
    if let Some(why) = limits(h.len as u64, h.head_len as u64, h.width, h.height, h.stride, h.flags) {
        return Err(invalid(why));
    }
    Ok(h)
}

/// Flags for every send: never SIGPIPE (Apple sockets also carry
/// `SO_NOSIGPIPE`, set by [`socketpair_cloexec`] and [`set_nosigpipe`]).
const SEND_FLAGS: libc::c_int = libc::MSG_NOSIGNAL;

/// Why [`send`] would refuse `m` (a size outside the limits), if it would.
/// A sender checks this first to answer or drop such a message itself.
pub fn refusal(m: &Msg) -> Option<&'static str> {
    refusal_for(m, m.head.len(), m.body.len())
}

fn refusal_for(m: &Msg, head_len: usize, body_len: usize) -> Option<&'static str> {
    let len = LEN_MIN as u64 + head_len as u64 + body_len as u64;
    limits(len, head_len as u64, m.width, m.height, m.stride, m.flags)
}

/// Write one whole frame. The header, head and body go out as one
/// `sendmsg` iovec list, looping over partial writes; `m.fd`, if any, is
/// attached as `SCM_RIGHTS` to the first call that writes, and `F_FD` is
/// set exactly when there is a descriptor. Interrupted calls are retried, a
/// nonblocking socket is waited on, a descriptor refused for want of room
/// waits for room (see [`control_refused`]), and a vanished peer is `EPIPE`
/// (never SIGPIPE). Anything over the limits is `InvalidInput` and nothing
/// is sent.
pub fn send(fd: BorrowedFd<'_>, m: &Msg) -> io::Result<()> {
    send_with(fd, m, &m.head, &m.body)
}

/// [`send`] of `m` with `head` and `body` in place of its own (which are
/// not sent): bytes the sender does not own go out where they are, never
/// copied.
pub fn send_with(fd: BorrowedFd<'_>, m: &Msg, head: &[u8], body: &[u8]) -> io::Result<()> {
    if let Some(why) = refusal_for(m, head.len(), body.len()) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("web protocol: {why}")));
    }
    let mut hdr = header_for(m, head.len(), body.len());
    let flags = if m.fd.is_some() { m.flags | F_FD } else { m.flags & !F_FD };
    hdr[6..8].copy_from_slice(&flags.to_le_bytes());
    let parts: [&[u8]; 3] = [&hdr, head, body];
    let total = HEADER_LEN + head.len() + body.len();
    let mut sent = 0usize;
    let mut pass = m.fd.as_ref().map(|f| f.as_raw_fd());
    let mut refused = 0u32;
    while sent < total {
        let mut iov: [libc::iovec; 3] = [libc::iovec { iov_base: std::ptr::null_mut(), iov_len: 0 }; 3];
        let mut k = 0;
        let mut skip = sent;
        for p in parts {
            if skip >= p.len() {
                skip -= p.len();
                continue;
            }
            let rest = &p[skip..];
            skip = 0;
            iov[k] = libc::iovec { iov_base: rest.as_ptr() as *mut libc::c_void, iov_len: rest.len() };
            k += 1;
        }
        match sendmsg_once(fd.as_raw_fd(), &iov[..k], pass) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(n) => {
                // The descriptor went with these bytes.
                pass = None;
                sent += n;
                refused = 0;
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => wait_fd(fd.as_raw_fd(), libc::POLLOUT)?,
            Err(e) if pass.is_some() && control_refused(&e) => {
                // Nothing was written: wait for room, then send the frame
                // with its descriptor again.
                refused += 1;
                wait_room(fd.as_raw_fd(), refused)?;
            }
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

/// Control buffer for up to [`MAX_FDS`] descriptors, aligned for cmsghdr.
#[repr(C, align(8))]
struct Cmsg([u8; 128]);

fn cmsg_space(fds: usize) -> usize {
    // SAFETY: CMSG_SPACE is arithmetic on its argument.
    unsafe { libc::CMSG_SPACE((fds * std::mem::size_of::<RawFd>()) as u32) as usize }
}

fn sendmsg_once(fd: RawFd, iov: &[libc::iovec], pass: Option<RawFd>) -> io::Result<usize> {
    let mut cbuf = Cmsg([0; 128]);
    // SAFETY: the msghdr points at live iovecs and at a control buffer
    // large enough for one descriptor (CMSG_SPACE of one int, 16 or 24
    // bytes, against 128); the header is written through CMSG_FIRSTHDR as
    // the C API requires.
    let n = unsafe {
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = iov.as_ptr() as *mut libc::iovec;
        msg.msg_iovlen = iov.len() as _;
        if let Some(pfd) = pass {
            let space = cmsg_space(1);
            msg.msg_control = cbuf.0.as_mut_ptr() as *mut libc::c_void;
            msg.msg_controllen = space as _;
            let c = libc::CMSG_FIRSTHDR(&msg);
            (*c).cmsg_level = libc::SOL_SOCKET;
            (*c).cmsg_type = libc::SCM_RIGHTS;
            (*c).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as _;
            std::ptr::write_unaligned(libc::CMSG_DATA(c) as *mut RawFd, pfd);
        }
        libc::sendmsg(fd, &msg, SEND_FLAGS)
    };
    if n < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(n as usize)
    }
}

/// Whether a send that carried a descriptor was refused only for want of
/// room. On Apple platforms a Unix stream socket lowers the sender's
/// high-water mark by what waits unread in the peer's receive buffer, and a
/// send whose control bytes (the descriptor) exceed that mark fails with
/// EMSGSIZE at once instead of blocking. It happens when a frame completes
/// just as the reader frees room: the next frame's descriptor finds a mark
/// of a few bytes. Nothing of the frame is written then. Elsewhere EMSGSIZE
/// is never a matter of room on a stream socket, and is an error.
fn control_refused(e: &io::Error) -> bool {
    cfg!(target_vendor = "apple") && e.raw_os_error() == Some(libc::EMSGSIZE)
}

/// Wait for room after a refused descriptor: until the socket is writable
/// (then the mark is above the low-water mark, far above the control
/// bytes), at most 10 ms at a time; from the second refusal in a row also
/// 1 ms, so a socket that keeps refusing never spins. The peer going away
/// ends it: the next send is `EPIPE`.
fn wait_room(fd: RawFd, refused: u32) -> io::Result<()> {
    let mut p = libc::pollfd { fd, events: libc::POLLOUT, revents: 0 };
    // SAFETY: one valid pollfd.
    if unsafe { libc::poll(&mut p, 1, 10) } < 0 {
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
    if refused > 1 {
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    Ok(())
}

/// Block until `fd` is ready for `events` (a nonblocking socket).
fn wait_fd(fd: RawFd, events: libc::c_short) -> io::Result<()> {
    let mut p = libc::pollfd { fd, events, revents: 0 };
    loop {
        // SAFETY: one valid pollfd.
        let rc = unsafe { libc::poll(&mut p, 1, -1) };
        if rc >= 0 {
            return Ok(());
        }
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

/// A received descriptor and the stream bytes it arrived with: offsets
/// `[first, last)`. The frame it belongs to starts inside that range.
#[derive(Debug)]
struct Arrived {
    fd: OwnedFd,
    first: u64,
    last: u64,
}

/// Reads frames from a socket. Bytes are kept in a growable buffer across
/// calls, so a frame may arrive in any number of pieces, and a receive may
/// hold several frames.
#[derive(Debug, Default)]
pub struct Reader {
    buf: Vec<u8>,
    start: usize,
    end: usize,
    /// Stream offset of `buf[start]`.
    off: u64,
    fds: VecDeque<Arrived>,
    eof: bool,
}

/// The smallest receive buffer.
const READ_CHUNK: usize = 64 << 10;

impl Reader {
    pub fn new() -> Reader {
        Reader::default()
    }

    /// Bytes received and not yet returned as a frame.
    pub fn pending(&self) -> usize {
        self.end - self.start
    }

    /// The next frame, reading as needed: `Ok(None)` at end of file on a
    /// frame boundary, `UnexpectedEof` inside a frame, `InvalidData` for a
    /// bad header, a truncated control message, an `F_FD` frame without
    /// its descriptor or a descriptor no frame claims. It blocks on a
    /// blocking socket; on a nonblocking one a receive with nothing to read
    /// is `WouldBlock` (poll, then [`Reader::fill`] and
    /// [`Reader::take_buffered`], is the way to read one).
    pub fn read_msg(&mut self, fd: BorrowedFd<'_>) -> io::Result<Option<Msg>> {
        loop {
            if let Some(m) = self.take_buffered()? {
                return Ok(Some(m));
            }
            if self.eof {
                return if self.pending() == 0 { Ok(None) } else { Err(io::ErrorKind::UnexpectedEof.into()) };
            }
            if self.fill(fd)? == 0 {
                self.eof = true;
            }
        }
    }

    /// The next complete frame already received, without reading. A bad
    /// header is refused as soon as its 48 bytes are in.
    pub fn take_buffered(&mut self) -> io::Result<Option<Msg>> {
        let avail = self.end - self.start;
        if avail < HEADER_LEN {
            return Ok(None);
        }
        let h = parse_header(&self.buf[self.start..self.start + HEADER_LEN])?;
        let total = 4 + h.len as usize;
        if avail < total {
            return Ok(None);
        }
        let at = self.off;
        // A descriptor whose bytes all lie before this frame was claimed
        // by no frame.
        if self.fds.front().is_some_and(|a| a.last <= at) {
            return Err(invalid("a descriptor arrived that no frame claims"));
        }
        let fd = if h.flags & F_FD != 0 {
            match self.fds.pop_front() {
                Some(a) if a.first <= at && at < a.last => Some(a.fd),
                Some(_) => return Err(invalid("an F_FD frame arrived without its descriptor")),
                None => return Err(invalid("F_FD with no descriptor")),
            }
        } else {
            None
        };
        let s = self.start + HEADER_LEN;
        let hl = h.head_len as usize;
        let head = self.buf[s..s + hl].to_vec();
        let body = self.buf[s + hl..self.start + total].to_vec();
        self.start += total;
        self.off += total as u64;
        if self.start == self.end {
            self.start = 0;
            self.end = 0;
            // Give back a buffer a large frame grew.
            if self.buf.len() > 4 << 20 {
                self.buf = Vec::new();
            }
        }
        Ok(Some(Msg {
            op: h.op,
            flags: h.flags,
            job: h.job,
            view: h.view,
            width: h.width,
            height: h.height,
            stride: h.stride,
            seq: h.seq,
            head,
            body,
            fd,
        }))
    }

    /// One receive into the buffer: the bytes read, 0 at end of file.
    /// Received descriptors are queued with the stream range they came with.
    pub fn fill(&mut self, fd: BorrowedFd<'_>) -> io::Result<usize> {
        // How much to make room for: the rest of a frame whose header is
        // in, else one chunk.
        let avail = self.end - self.start;
        let want = if avail >= HEADER_LEN {
            let h = parse_header(&self.buf[self.start..self.start + HEADER_LEN])?;
            (4 + h.len as usize).saturating_sub(avail).max(1)
        } else {
            READ_CHUNK
        };
        if self.buf.len() - self.end < want {
            if self.start > 0 {
                self.buf.copy_within(self.start..self.end, 0);
                self.end -= self.start;
                self.start = 0;
            }
            if self.buf.len() - self.end < want {
                let need = (self.end + want).max(READ_CHUNK);
                self.buf.resize(need, 0);
            }
        }
        let mut cbuf = Cmsg([0; 128]);
        let space = cmsg_space(MAX_FDS);
        debug_assert!(space <= cbuf.0.len());
        let room = self.buf.len() - self.end;
        let mut iov = libc::iovec { iov_base: self.buf[self.end..].as_mut_ptr() as *mut libc::c_void, iov_len: room };
        // SAFETY: a zeroed msghdr pointing at live buffers.
        let mut msg: libc::msghdr = unsafe { std::mem::zeroed() };
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cbuf.0.as_mut_ptr() as *mut libc::c_void;
        msg.msg_controllen = space as _;
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let flags = libc::MSG_CMSG_CLOEXEC;
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        let flags = 0;
        let n = loop {
            // SAFETY: as above; the kernel writes at most `room` bytes and
            // `space` control bytes.
            let n = unsafe { libc::recvmsg(fd.as_raw_fd(), &mut msg, flags) };
            if n >= 0 {
                break n as usize;
            }
            let e = io::Error::last_os_error();
            if e.kind() != io::ErrorKind::Interrupted {
                return Err(e);
            }
        };
        let first = self.off + (self.end - self.start) as u64;
        let last = first + n as u64;
        // Take ownership of every descriptor before anything can fail, so
        // none leaks.
        // SAFETY: walking the control messages the kernel wrote with the
        // CMSG macros; SCM_RIGHTS data is an array of ints.
        unsafe {
            let mut c = libc::CMSG_FIRSTHDR(&msg);
            while !c.is_null() {
                if (*c).cmsg_level == libc::SOL_SOCKET && (*c).cmsg_type == libc::SCM_RIGHTS {
                    let data = libc::CMSG_DATA(c) as *const RawFd;
                    let bytes = (*c).cmsg_len as usize - (data as usize - c as usize);
                    for i in 0..bytes / std::mem::size_of::<RawFd>() {
                        let raw = std::ptr::read_unaligned(data.add(i));
                        let fd = OwnedFd::from_raw_fd(raw);
                        #[cfg(not(any(target_os = "linux", target_os = "android")))]
                        libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC);
                        self.fds.push_back(Arrived { fd, first, last });
                    }
                }
                c = libc::CMSG_NXTHDR(&msg, c);
            }
        }
        if msg.msg_flags & libc::MSG_CTRUNC != 0 {
            return Err(invalid("truncated control message"));
        }
        self.end += n;
        Ok(n)
    }
}

/// A connected pair of Unix stream sockets, both close-on-exec and, on
/// Apple platforms, both `SO_NOSIGPIPE`.
pub fn socketpair_cloexec() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as RawFd; 2];
    #[cfg(not(target_vendor = "apple"))]
    let ty = libc::SOCK_STREAM | libc::SOCK_CLOEXEC;
    #[cfg(target_vendor = "apple")]
    let ty = libc::SOCK_STREAM;
    // SAFETY: socketpair into a 2-int array.
    if unsafe { libc::socketpair(libc::AF_UNIX, ty, 0, fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: both descriptors were just created and are owned by nobody.
    let (a, b) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
    #[cfg(target_vendor = "apple")]
    for s in [&a, &b] {
        use std::os::fd::AsFd;
        set_cloexec(s.as_fd())?;
        set_nosigpipe(s.as_fd())?;
    }
    Ok((a, b))
}

/// Set close-on-exec on `fd`.
pub fn set_cloexec(fd: BorrowedFd<'_>) -> io::Result<()> {
    // SAFETY: fcntl on a valid descriptor.
    let fl = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
    if fl < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: as above.
    if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, fl | libc::FD_CLOEXEC) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// `SO_NOSIGPIPE` on Apple platforms (a socket option, so it stays with
/// the socket across `dup2` and `exec`); nothing elsewhere, where every
/// send's `MSG_NOSIGNAL` is enough.
pub fn set_nosigpipe(fd: BorrowedFd<'_>) -> io::Result<()> {
    #[cfg(target_vendor = "apple")]
    {
        let one: libc::c_int = 1;
        // SAFETY: a valid socket and a c_int option of the right size.
        let rc = unsafe {
            libc::setsockopt(
                fd.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_NOSIGPIPE,
                &one as *const libc::c_int as *const libc::c_void,
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    #[cfg(not(target_vendor = "apple"))]
    let _ = fd;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::web::shm;
    use std::io::ErrorKind;
    use std::os::fd::{AsFd, AsRawFd, OwnedFd};
    use std::thread;
    use std::time::Duration;

    fn pair() -> (OwnedFd, OwnedFd) {
        socketpair_cloexec().expect("socketpair")
    }

    /// A small deterministic generator (xorshift64*), so the writer and the
    /// reader can each build the same messages.
    struct Rng(u64);
    impl Rng {
        fn new(seed: u64) -> Rng {
            Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1)
        }
        fn next(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.0 = x;
            x.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n
        }
    }

    fn bytes(rng: &mut Rng, len: usize) -> Vec<u8> {
        let mut v = Vec::with_capacity(len);
        while v.len() < len {
            let x = rng.next().to_le_bytes();
            let take = (len - v.len()).min(8);
            v.extend_from_slice(&x[..take]);
        }
        v
    }

    /// Message `i` of a run: random sizes up to 1 MiB (one in four large,
    /// the others small) and random field values within the limits.
    fn sample(i: u64) -> Msg {
        let mut r = Rng::new(i + 1);
        let big = r.below(4) == 0;
        let hl = if big { r.below(1 << 20) } else { r.below(4096) } as usize;
        let bl = if r.below(4) == 0 { r.below(1 << 20) } else { r.below(4096) } as usize;
        let width = r.below(MAX_SIDE as u64 + 1) as u32;
        let height = r.below((MAX_AREA / (width.max(1) as u64)).min(MAX_SIDE as u64) + 1) as u32;
        Msg {
            op: r.below(200) as u16,
            flags: (r.below(8) as u16) & !F_FD,
            job: r.next(),
            view: r.next(),
            width,
            height,
            stride: width * 4,
            seq: r.next(),
            head: bytes(&mut r, hl),
            body: bytes(&mut r, bl),
            fd: None,
        }
    }

    fn assert_same(a: &Msg, b: &Msg, what: &str) {
        assert_eq!(a.op, b.op, "{what}: op");
        assert_eq!(a.flags, b.flags, "{what}: flags");
        assert_eq!(a.job, b.job, "{what}: job");
        assert_eq!(a.view, b.view, "{what}: view");
        assert_eq!(a.width, b.width, "{what}: width");
        assert_eq!(a.height, b.height, "{what}: height");
        assert_eq!(a.stride, b.stride, "{what}: stride");
        assert_eq!(a.seq, b.seq, "{what}: seq");
        assert!(a.head == b.head, "{what}: head differs ({} vs {} bytes)", a.head.len(), b.head.len());
        assert!(a.body == b.body, "{what}: body differs ({} vs {} bytes)", a.body.len(), b.body.len());
    }

    /// A blocking read never hangs a test: after this long it fails with
    /// WouldBlock instead.
    fn recv_timeout(fd: &OwnedFd, ms: u64) {
        let tv = libc::timeval { tv_sec: (ms / 1000) as _, tv_usec: ((ms % 1000) * 1000) as _ };
        // SAFETY: a valid socket and a timeval of the right size.
        let rc = unsafe {
            libc::setsockopt(
                fd.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_RCVTIMEO,
                &tv as *const libc::timeval as *const libc::c_void,
                std::mem::size_of::<libc::timeval>() as libc::socklen_t,
            )
        };
        assert_eq!(rc, 0);
    }

    fn write_all_raw(fd: &OwnedFd, mut b: &[u8]) {
        while !b.is_empty() {
            // SAFETY: a valid fd and a live buffer of b.len() bytes.
            let n = unsafe { libc::write(fd.as_raw_fd(), b.as_ptr() as *const libc::c_void, b.len()) };
            assert!(n > 0, "write: {}", std::io::Error::last_os_error());
            b = &b[n as usize..];
        }
    }

    fn frame_bytes(m: &Msg) -> Vec<u8> {
        let mut v = encode_header(m).to_vec();
        v.extend_from_slice(&m.head);
        v.extend_from_slice(&m.body);
        v
    }

    #[test]
    fn header_layout_is_the_documented_one() {
        let m = Msg {
            op: 0x0102,
            flags: 0x0304,
            job: 0x1112_1314_1516_1718,
            view: 0x2122_2324_2526_2728,
            width: 0x3132_3334,
            height: 0x4142_4344,
            stride: 0x5152_5354,
            seq: 0x6162_6364_6566_6768,
            head: vec![0; 5],
            body: vec![0; 7],
            fd: None,
        };
        let h = encode_header(&m);
        assert_eq!(h.len(), HEADER_LEN);
        assert_eq!(u32::from_le_bytes(h[0..4].try_into().unwrap()), 44 + 5 + 7, "len counts what follows it");
        assert_eq!(u16::from_le_bytes(h[4..6].try_into().unwrap()), 0x0102);
        assert_eq!(u16::from_le_bytes(h[6..8].try_into().unwrap()), 0x0304);
        assert_eq!(u64::from_le_bytes(h[8..16].try_into().unwrap()), m.job);
        assert_eq!(u64::from_le_bytes(h[16..24].try_into().unwrap()), m.view);
        assert_eq!(u32::from_le_bytes(h[24..28].try_into().unwrap()), 5, "head_len");
        assert_eq!(u32::from_le_bytes(h[28..32].try_into().unwrap()), m.width);
        assert_eq!(u32::from_le_bytes(h[32..36].try_into().unwrap()), m.height);
        assert_eq!(u32::from_le_bytes(h[36..40].try_into().unwrap()), m.stride);
        assert_eq!(u64::from_le_bytes(h[40..48].try_into().unwrap()), m.seq);
    }

    #[test]
    fn round_trip_200_messages() {
        let (a, b) = pair();
        let w = thread::spawn(move || {
            for i in 0..200 {
                send(a.as_fd(), &sample(i)).expect("send");
            }
        });
        let mut r = Reader::new();
        for i in 0..200 {
            let got = r.read_msg(b.as_fd()).expect("read").expect("a message, not EOF");
            assert_same(&got, &sample(i), &format!("message {i}"));
            assert!(got.fd.is_none(), "message {i} has no fd");
        }
        w.join().unwrap();
        assert!(r.read_msg(b.as_fd()).expect("read at EOF").is_none(), "EOF after the last message");
    }

    #[test]
    fn partial_writes_reassemble() {
        let (a, b) = pair();
        let one = Msg { op: RENDER, job: 7, view: 3, head: br#"{"width":80}"#.to_vec(), body: b"<p>hello</p>".to_vec(), ..Msg::default() };
        let two = Msg { op: PING, job: 8, ..Msg::default() };
        let mut all = frame_bytes(&one);
        all.extend(frame_bytes(&two));
        let w = thread::spawn(move || {
            for (i, byte) in all.iter().enumerate() {
                write_all_raw(&a, std::slice::from_ref(byte));
                // Pauses inside the header, at its end and inside the head,
                // so the reader really sees each piece on its own.
                if matches!(i, 2 | 20 | 47 | 50 | 70) {
                    thread::sleep(Duration::from_millis(5));
                }
            }
        });
        let mut r = Reader::new();
        let got1 = r.read_msg(b.as_fd()).unwrap().unwrap();
        assert_same(&got1, &one, "first");
        let got2 = r.read_msg(b.as_fd()).unwrap().unwrap();
        assert_same(&got2, &two, "second");
        w.join().unwrap();
        assert!(r.read_msg(b.as_fd()).unwrap().is_none());
    }

    #[test]
    fn fds_arrive_with_their_messages() {
        let (a, b) = pair();
        let w = thread::spawn(move || {
            for i in 0..100u64 {
                let mut m = Msg { op: EV_FRAME, view: 1, seq: i, head: format!("{{\"i\":{i}}}").into_bytes(), ..Msg::default() };
                if i % 3 == 0 {
                    let mut region = shm::create(4096).expect("shm");
                    region.as_mut_slice()[0] = i as u8;
                    let (fd, _map) = region.freeze().expect("freeze");
                    m.flags = F_FD;
                    m.width = 16;
                    m.height = 16;
                    m.stride = 64;
                    m.fd = Some(fd);
                }
                send(a.as_fd(), &m).expect("send");
            }
        });
        let mut r = Reader::new();
        for i in 0..100u64 {
            let m = r.read_msg(b.as_fd()).unwrap().unwrap();
            assert_eq!(m.seq, i, "messages in order");
            if i % 3 == 0 {
                assert!(m.flags & F_FD != 0, "message {i} says it carries an fd");
                let fd = m.fd.unwrap_or_else(|| panic!("message {i} lost its fd"));
                // SAFETY: fcntl on a descriptor we own.
                let fl = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
                assert!(fl >= 0 && fl & libc::FD_CLOEXEC != 0, "a received fd is close-on-exec");
                let map = shm::map_readonly(fd, 1024).expect("map");
                assert_eq!(map.as_slice()[0], i as u8, "message {i} got another message's fd");
            } else {
                assert!(m.flags & F_FD == 0);
                assert!(m.fd.is_none(), "message {i} got an fd it never had");
            }
        }
        w.join().unwrap();
        assert!(r.read_msg(b.as_fd()).unwrap().is_none());
    }

    /// Frames with descriptors, of varying sizes, to a reader that drains
    /// unevenly (the editor reading live frames while busy). macOS refuses
    /// a descriptor with EMSGSIZE instead of blocking when the sender
    /// finishes a frame just as room frees up (the peer's full buffer has
    /// shrunk the sender's high-water mark below the control bytes); the
    /// sender must wait for room then, and nothing is lost or reordered.
    #[test]
    fn fd_frames_wait_for_a_slow_reader() {
        for nonblocking in [false, true] {
            let (a, b) = pair();
            if nonblocking {
                // SAFETY: fcntl on a socket we own.
                unsafe {
                    let fl = libc::fcntl(a.as_raw_fd(), libc::F_GETFL);
                    assert_eq!(libc::fcntl(a.as_raw_fd(), libc::F_SETFL, fl | libc::O_NONBLOCK), 0);
                }
            }
            let n = 10_000u64;
            let w = thread::spawn(move || {
                for i in 0..n {
                    let mut region = shm::create(64).expect("shm");
                    region.as_mut_slice()[0] = i as u8;
                    let (fd, _map) = region.freeze().expect("freeze");
                    let head = vec![b'h'; (i as usize * 37) % 400];
                    let m = Msg { op: EV_FRAME, view: 1, seq: i, width: 4, height: 4, stride: 16, head, fd: Some(fd), ..Msg::default() };
                    if let Err(e) = send(a.as_fd(), &m) {
                        return Err(format!("message {i}: {e}"));
                    }
                }
                Ok(a)
            });
            let mut r = Reader::new();
            for i in 0..n {
                let m = match r.read_msg(b.as_fd()) {
                    Ok(Some(m)) => m,
                    other => panic!("nonblocking {nonblocking}: message {i}: {other:?}; the sender: {:?}", w.join().unwrap().err()),
                };
                assert_eq!(m.seq, i, "in order");
                let fd = m.fd.unwrap_or_else(|| panic!("message {i} lost its fd"));
                let map = shm::map_readonly(fd, 64).expect("map");
                assert_eq!(map.as_slice()[0], i as u8, "message {i} got another message's fd");
                if i % 5 == 0 {
                    thread::sleep(Duration::from_micros(200));
                }
            }
            let a = w.join().unwrap().unwrap_or_else(|e| panic!("nonblocking {nonblocking}: the sender failed: {e}"));
            drop(a);
            assert!(r.read_msg(b.as_fd()).unwrap().is_none());
        }
    }

    #[test]
    fn eof_on_boundary_is_none() {
        let (a, b) = pair();
        send(a.as_fd(), &Msg { op: HELLO, head: b"{}".to_vec(), ..Msg::default() }).unwrap();
        drop(a);
        let mut r = Reader::new();
        let m = r.read_msg(b.as_fd()).unwrap().expect("the message before EOF");
        assert_eq!(m.op, HELLO);
        assert!(r.read_msg(b.as_fd()).unwrap().is_none(), "EOF on a frame boundary is Ok(None)");
        assert!(r.read_msg(b.as_fd()).unwrap().is_none(), "and stays so");
    }

    #[test]
    fn eof_inside_frame_is_unexpected_eof() {
        // Cut inside the header, and cut inside the head.
        for cut in [10usize, 52] {
            let (a, b) = pair();
            // Before the peer closes: macOS refuses socket options on a
            // socket whose peer is gone.
            recv_timeout(&b, 3000);
            let m = Msg { op: RENDER, job: 1, head: vec![b'x'; 40], body: vec![b'y'; 40], ..Msg::default() };
            let all = frame_bytes(&m);
            write_all_raw(&a, &all[..cut]);
            drop(a);
            let mut r = Reader::new();
            let e = r.read_msg(b.as_fd()).expect_err("a cut frame is an error");
            assert_eq!(e.kind(), ErrorKind::UnexpectedEof, "cut at {cut}: {e}");
        }
    }

    #[test]
    fn bad_header_is_invalid_data() {
        fn header(f: impl Fn(&mut [u8; HEADER_LEN])) -> [u8; HEADER_LEN] {
            let m = Msg { op: RENDER, job: 1, head: vec![b'{'; 4], ..Msg::default() };
            let mut h = encode_header(&m);
            f(&mut h);
            h
        }
        fn put32(h: &mut [u8; HEADER_LEN], at: usize, v: u32) {
            h[at..at + 4].copy_from_slice(&v.to_le_bytes());
        }
        let cases: Vec<(&str, [u8; HEADER_LEN])> = vec![
            ("len below 44", header(|h| put32(h, 0, 43))),
            ("len above the limit", header(|h| put32(h, 0, MAX_LEN + 1))),
            ("head_len beyond len", header(|h| put32(h, 24, 5))),
            (
                "head_len above its limit",
                header(|h| {
                    put32(h, 0, 44 + MAX_HEAD + 1);
                    put32(h, 24, MAX_HEAD + 1);
                }),
            ),
            (
                "width 10001",
                header(|h| {
                    put32(h, 28, 10001);
                    put32(h, 32, 1);
                    put32(h, 36, 40004);
                }),
            ),
            (
                "height 10001",
                header(|h| {
                    put32(h, 28, 1);
                    put32(h, 32, 10001);
                    put32(h, 36, 4);
                }),
            ),
            (
                "area above the limit",
                header(|h| {
                    put32(h, 28, 5000);
                    put32(h, 32, 4000);
                    put32(h, 36, 20000);
                }),
            ),
            (
                "stride not width x 4",
                header(|h| {
                    put32(h, 28, 10);
                    put32(h, 32, 10);
                    put32(h, 36, 44);
                }),
            ),
        ];
        for (what, h) in cases {
            let (a, b) = pair();
            // Only the header is written and the writer stays open: the
            // reader must refuse on the header alone, never wait for a
            // payload a bad length announces.
            write_all_raw(&a, &h);
            recv_timeout(&b, 3000);
            let mut r = Reader::new();
            let e = r.read_msg(b.as_fd()).expect_err(what);
            assert_eq!(e.kind(), ErrorKind::InvalidData, "{what}: {e}");
            drop(a);
        }
    }

    #[test]
    fn fd_flag_without_fd_is_invalid() {
        let (a, b) = pair();
        let m = Msg { op: REPLY, flags: F_FD, job: 1, width: 2, height: 2, stride: 8, head: b"{}".to_vec(), ..Msg::default() };
        // A plain write: the flag says an fd travels, but none does.
        write_all_raw(&a, &frame_bytes(&m));
        recv_timeout(&b, 3000);
        let mut r = Reader::new();
        let e = r.read_msg(b.as_fd()).expect_err("F_FD with no fd");
        assert_eq!(e.kind(), ErrorKind::InvalidData, "{e}");
    }

    #[test]
    fn an_fd_without_the_flag_is_invalid() {
        let (a, b) = pair();
        let region = shm::create(64).unwrap();
        let (fd, _map) = region.freeze().unwrap();
        // send() sets F_FD from the fd it is given, so a frame claiming no
        // fd while carrying one is built here by hand: the fd goes with a
        // frame whose header has no flag, then a second frame follows.
        // The second frame is sent only once the first was read, so the
        // descriptor's stream range is exactly the first frame's bytes.
        let lie = Msg { op: EV_MESSAGE, head: b"{}".to_vec(), ..Msg::default() };
        send_raw_with_fd(&a, &frame_bytes(&lie), fd.as_raw_fd());
        recv_timeout(&b, 3000);
        let mut r = Reader::new();
        let first = r.read_msg(b.as_fd()).expect("the first frame itself reads");
        assert!(first.is_some_and(|m| m.fd.is_none()), "a frame without F_FD never hands out a descriptor");
        send(a.as_fd(), &Msg { op: EV_MESSAGE, head: b"{}".to_vec(), ..Msg::default() }).unwrap();
        let e = r.read_msg(b.as_fd()).expect_err("a stray fd is a protocol error");
        assert_eq!(e.kind(), ErrorKind::InvalidData, "{e}");
    }

    /// sendmsg of `data` with `fd` attached, bypassing [`send`].
    fn send_raw_with_fd(s: &OwnedFd, data: &[u8], fd: i32) {
        // SAFETY: plain sendmsg with a stack control buffer large enough
        // for one int, as CMSG_SPACE computes.
        unsafe {
            let mut iov = libc::iovec { iov_base: data.as_ptr() as *mut libc::c_void, iov_len: data.len() };
            let space = libc::CMSG_SPACE(std::mem::size_of::<i32>() as u32) as usize;
            let mut cbuf = vec![0u64; space.div_ceil(8)];
            let mut msg: libc::msghdr = std::mem::zeroed();
            msg.msg_iov = &mut iov;
            msg.msg_iovlen = 1;
            msg.msg_control = cbuf.as_mut_ptr() as *mut libc::c_void;
            msg.msg_controllen = space as _;
            let c = libc::CMSG_FIRSTHDR(&msg);
            (*c).cmsg_level = libc::SOL_SOCKET;
            (*c).cmsg_type = libc::SCM_RIGHTS;
            (*c).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<i32>() as u32) as _;
            std::ptr::write_unaligned(libc::CMSG_DATA(c) as *mut i32, fd);
            let n = libc::sendmsg(s.as_raw_fd(), &msg, 0);
            assert_eq!(n as usize, data.len(), "sendmsg: {}", std::io::Error::last_os_error());
        }
    }

    #[test]
    fn send_refuses_a_message_over_the_limits() {
        let (a, _b) = pair();
        let m = Msg { op: RENDER, job: 1, head: vec![b' '; MAX_HEAD as usize + 1], ..Msg::default() };
        let e = send(a.as_fd(), &m).expect_err("head over its limit");
        assert_eq!(e.kind(), ErrorKind::InvalidInput, "{e}");
        let m = Msg { op: REPLY, job: 1, width: 10001, height: 1, stride: 40004, ..Msg::default() };
        let e = send(a.as_fd(), &m).expect_err("width over its limit");
        assert_eq!(e.kind(), ErrorKind::InvalidInput, "{e}");
    }

    /// With `F_PNG` the header's `stride` is the PNG's length (8 to
    /// [`MAX_LEN`]) and the frame's sides and area keep their limits;
    /// without it, `stride` stays width x 4.
    #[test]
    fn a_png_frame_carries_its_length_as_stride() {
        let m = |flags: u16, w: u32, h: u32, stride: u32| Msg { op: REPLY, flags, job: 1, width: w, height: h, stride, head: b"{}".to_vec(), ..Msg::default() };
        for ok in [m(F_PNG, 400, 200, 1234), m(F_PNG | F_FD, 1, 1, 8), m(F_PNG, 400, 200, MAX_LEN), m(0, 400, 200, 1600)] {
            assert_eq!(refusal(&ok), None, "{:?}", (ok.flags, ok.width, ok.height, ok.stride));
        }
        for bad in [
            m(F_PNG, 400, 200, 0),
            m(F_PNG, 400, 200, 7),
            m(F_PNG, 400, 200, MAX_LEN + 1),
            m(F_PNG, 10001, 1, 64),
            m(F_PNG, 5000, 5000, 64),
            m(0, 400, 200, 1234),
        ] {
            assert!(refusal(&bad).is_some(), "{:?}", (bad.flags, bad.width, bad.height, bad.stride));
        }
        // The reader takes the same rule from a header.
        let (a, b) = pair();
        let t = std::thread::spawn(move || {
            let mut r = Reader::new();
            r.read_msg(b.as_fd()).expect("read").expect("a message")
        });
        send(a.as_fd(), &m(F_PNG, 400, 200, 1234)).expect("sent");
        let got = t.join().unwrap();
        assert_eq!((got.flags, got.width, got.height, got.stride), (F_PNG, 400, 200, 1234));
    }

    #[test]
    fn refusal_names_exactly_what_send_refuses() {
        let refused = [
            Msg { op: REPLY, head: vec![b' '; MAX_HEAD as usize + 1], ..Msg::default() },
            Msg { op: REPLY, width: 10001, height: 1, stride: 40004, ..Msg::default() },
            Msg { op: REPLY, width: 5000, height: 5000, stride: 20000, ..Msg::default() },
            Msg { op: REPLY, width: 4, height: 1, stride: 15, ..Msg::default() },
            Msg { op: REPLY, body: vec![0; MAX_LEN as usize], ..Msg::default() },
        ];
        for m in &refused {
            assert!(refusal(m).is_some(), "{:?}", (m.head.len(), m.body.len(), m.width, m.height, m.stride));
        }
        let (a, b) = pair();
        let ok = Msg { op: REPLY, job: 7, head: vec![b' '; MAX_HEAD as usize], ..Msg::default() };
        assert_eq!(refusal(&ok), None, "a head of exactly the limit is allowed");
        let t = std::thread::spawn(move || {
            let mut r = Reader::new();
            r.read_msg(b.as_fd()).expect("read").expect("a message")
        });
        send(a.as_fd(), &ok).expect("sent");
        let got = t.join().unwrap();
        assert_eq!((got.job, got.head.len()), (7, MAX_HEAD as usize));
    }

    #[test]
    fn socketpair_ends_are_cloexec_and_nosigpipe() {
        let (a, b) = pair();
        for fd in [&a, &b] {
            // SAFETY: fcntl on a descriptor we own.
            let fl = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
            assert!(fl >= 0 && fl & libc::FD_CLOEXEC != 0, "close-on-exec");
            #[cfg(target_vendor = "apple")]
            {
                let mut v: libc::c_int = 0;
                let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
                // SAFETY: getsockopt into a c_int of the right size.
                let rc = unsafe {
                    libc::getsockopt(
                        fd.as_raw_fd(),
                        libc::SOL_SOCKET,
                        libc::SO_NOSIGPIPE,
                        &mut v as *mut libc::c_int as *mut libc::c_void,
                        &mut len,
                    )
                };
                assert_eq!(rc, 0);
                assert!(v != 0, "SO_NOSIGPIPE");
            }
        }
    }
}
