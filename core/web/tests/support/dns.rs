//! E45's DNS observers: the names this machine is asked to look up that
//! hold a test's nonce as one of their labels.
//!
//! - macOS (`mdns`): a name under `.local` is looked up by mDNSResponder,
//!   which asks for it by multicast on UDP 5353, and every engine's lookup
//!   goes through it. A socket of the test's own, bound to port 5353 with
//!   SO_REUSEADDR and SO_REUSEPORT and joined to 224.0.0.251 and ff02::fb,
//!   receives a copy of each such query, with no root and beside
//!   mDNSResponder. A thread reads both sockets until the watch is dropped.
//! - Linux (`resolver`): the rows' resolver (`tests/container/web/resolver.pl`,
//!   the only name server of the container or runner) writes a line
//!   `<epoch secs> <name>` for each name it is asked into the file
//!   `JNV_DNS_LOG` names. Without that variable there is no observer.
//!
//! A page's names end in [`suffix`] of the nonce ([`nonce`]: the process
//! id and a counter, so no two watches of a run share one).

use std::collections::BTreeSet;
use std::net::{Ipv4Addr, Ipv6Addr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The file the Linux rows' resolver logs each name it is asked into.
pub const LOG_VAR: &str = "JNV_DNS_LOG";

static COUNTER: AtomicU32 = AtomicU32::new(0);

/// A nonce no other watch of this run has: `jnv<pid>n<counter>`, one DNS
/// label (lower case: names are matched without regard to case).
pub fn nonce() -> String {
    format!("jnv{}n{}", std::process::id(), COUNTER.fetch_add(1, Ordering::SeqCst))
}

/// What a page's names end in for `nonce`, the fixture's `JNV_DNS_SUFFIX`:
/// on macOS `.<nonce>.local` (looked up by multicast, so the observer sees
/// it), on Linux `.<nonce>.jnvdns.test` (asked of the rows' resolver;
/// `.test` is reserved, RFC 6761, so no real name server has it).
pub fn suffix(nonce: &str) -> String {
    if cfg!(target_os = "macos") {
        format!(".{nonce}.local")
    } else {
        format!(".{nonce}.jnvdns.test")
    }
}

/// Whether `name` holds `nonce` as one of its labels.
pub fn holds(name: &str, nonce: &str) -> bool {
    name.trim_end_matches('.').split('.').any(|l| l.eq_ignore_ascii_case(nonce))
}

enum How {
    Mdns { stop: Arc<AtomicBool>, threads: Vec<JoinHandle<()>>, families: Vec<&'static str> },
    Log { path: std::path::PathBuf, at: Instant, epoch: f64 },
}

/// The names asked that hold one nonce, as an observer sees them.
pub struct DnsWatch {
    nonce: String,
    /// macOS: each name with when it came and the family of the socket
    /// it came on (`v4`, `v6`).
    seen: Arc<Mutex<Vec<(Instant, String, &'static str)>>>,
    how: How,
}

impl DnsWatch {
    /// A watch of the names holding `nonce`, from now on; `None` where
    /// this machine has no observer (Linux without `JNV_DNS_LOG`, the mDNS
    /// port cannot be shared, or this process may not use the local
    /// network: [`absent`] says why).
    pub fn start(nonce: &str) -> Option<DnsWatch> {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let how = if cfg!(target_os = "macos") {
            if local_network_refused().is_some() {
                return None;
            }
            let socks = mdns_sockets()?;
            let stop = Arc::new(AtomicBool::new(false));
            let mut threads = Vec::new();
            let families: Vec<&'static str> = socks.iter().map(|(_, f)| *f).collect();
            for (s, family) in socks {
                let (st, sn, n) = (stop.clone(), seen.clone(), nonce.to_string());
                match std::thread::Builder::new().name("jnv-test-mdns".into()).spawn(move || read_queries(&s, family, &st, &sn, &n)) {
                    Ok(t) => threads.push(t),
                    Err(_) => {
                        // Dropping the watch ends the threads started.
                        drop(DnsWatch { nonce: String::new(), seen, how: How::Mdns { stop, threads, families } });
                        return None;
                    }
                }
            }
            How::Mdns { stop, threads, families }
        } else {
            return DnsWatch::from_log(std::path::Path::new(&std::env::var_os(LOG_VAR)?), nonce);
        };
        Some(DnsWatch { nonce: nonce.to_string(), seen, how })
    }

    /// A watch of the names holding `nonce` in the resolver's log `path`
    /// (`<epoch secs> <name>` lines); `None` when it cannot be read.
    pub fn from_log(path: &std::path::Path, nonce: &str) -> Option<DnsWatch> {
        std::fs::File::open(path).ok()?;
        let how = How::Log { path: path.to_path_buf(), at: Instant::now(), epoch: epoch_now() };
        Some(DnsWatch { nonce: nonce.to_string(), seen: Arc::new(Mutex::new(Vec::new())), how })
    }

    /// The observer's name: `mdns` or `resolver`.
    pub fn observer(&self) -> &'static str {
        match self.how {
            How::Mdns { .. } => "mdns",
            How::Log { .. } => "resolver",
        }
    }

    /// The nonce watched.
    pub fn nonce(&self) -> &str {
        &self.nonce
    }

    /// Every name asked since the start that holds the nonce, with when it
    /// was seen, in order.
    pub fn names(&self) -> Vec<(Instant, String)> {
        if let How::Log { path, at, epoch } = &self.how {
            // The whole log each time: it is small, and a line the
            // resolver is still writing is left for the next read.
            let text = std::fs::read_to_string(path).unwrap_or_default();
            let mut out = Vec::new();
            for line in text.lines() {
                let Some((secs, name)) = line.split_once(' ') else { continue };
                let (Ok(secs), name) = (secs.parse::<f64>(), name.trim()) else { continue };
                // No line before the start holds the nonce: it is new.
                if !holds(name, &self.nonce) {
                    continue;
                }
                let after = Duration::from_secs_f64((secs - epoch).max(0.0));
                out.push((*at + after, name.trim_end_matches('.').to_ascii_lowercase()));
            }
            return out;
        }
        self.seen.lock().unwrap_or_else(|e| e.into_inner()).iter().map(|(t, n, _)| (*t, n.clone())).collect()
    }

    /// macOS: the families of the sockets watched, and of those a name
    /// came on so far (`v4`, `v6`); none for a log.
    pub fn families(&self) -> (Vec<&'static str>, BTreeSet<&'static str>) {
        let open = match &self.how {
            How::Mdns { families, .. } => families.clone(),
            How::Log { .. } => Vec::new(),
        };
        (open, self.seen.lock().unwrap_or_else(|e| e.into_inner()).iter().map(|(_, _, f)| *f).collect())
    }
}

impl Drop for DnsWatch {
    fn drop(&mut self) {
        if let How::Mdns { stop, threads, .. } = &mut self.how {
            stop.store(true, Ordering::SeqCst);
            for t in threads.drain(..) {
                let _ = t.join();
            }
        }
    }
}

fn epoch_now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// Why this machine has no DNS observer, `None` where it has one (or the
/// reason is not one this module can tell: the mDNS port not shared).
pub fn absent() -> Option<String> {
    if cfg!(target_os = "macos") {
        local_network_refused()
    } else if std::env::var_os(LOG_VAR).is_none() {
        Some(format!("{LOG_VAR} names no resolver log"))
    } else {
        None
    }
}

/// macOS: why this process may not use the local network, if it may not.
/// Local network privacy (macOS 15 and later) refuses a process the system
/// has not allowed (a GitHub macOS runner's jobs, which no one can allow)
/// every multicast send, as "No route to host", and gives it no multicast
/// either, so an mDNS observer there sees nothing whatever the engines ask.
/// Read once, by one query sent to the mDNS group for a name nobody has
/// (one label a nonce of its own; mDNSResponder asks the same way for every
/// `.local` lookup). A send that goes is no refusal: then the observer is
/// held to see every lookup.
pub fn local_network_refused() -> Option<String> {
    static ONCE: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    ONCE.get_or_init(|| {
        let s = match UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)) {
            Ok(s) => s,
            Err(e) => return Some(format!("no UDP socket for the local network probe: {e}")),
        };
        let mut q = vec![0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        for l in ["probe", &nonce(), "local"] {
            q.push(l.len() as u8);
            q.extend_from_slice(l.as_bytes());
        }
        q.extend_from_slice(&[0, 0, 1, 0, 1]);
        match s.send_to(&q, (MDNS_V4, MDNS_PORT)) {
            Ok(_) => None,
            Err(e) => Some(format!(
                "a multicast send to {MDNS_V4}:{MDNS_PORT} fails ({e}): this process may not use the local network (macOS local network privacy), so no mDNS query reaches an observer here"
            )),
        }
    })
    .clone()
}

/// The mDNS group and port.
const MDNS_V4: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
const MDNS_V6: Ipv6Addr = Ipv6Addr::new(0xff02, 0, 0, 0, 0, 0, 0, 0xfb);
const MDNS_PORT: u16 = 5353;

/// A UDP socket of `family` on port 5353 that shares the port
/// (SO_REUSEADDR and SO_REUSEPORT before the bind, which the standard
/// library cannot set), IPv6 only for IPv6.
fn shared_socket(v6: bool) -> Option<UdpSocket> {
    use std::os::fd::FromRawFd;
    // SAFETY: plain socket calls on a descriptor this function owns; it is
    // closed on every failure and else handed to the UdpSocket.
    unsafe {
        let fd = libc::socket(if v6 { libc::AF_INET6 } else { libc::AF_INET }, libc::SOCK_DGRAM, 0);
        if fd < 0 {
            return None;
        }
        let one: libc::c_int = 1;
        let set = |level, name| libc::setsockopt(fd, level, name, &one as *const libc::c_int as *const libc::c_void, std::mem::size_of::<libc::c_int>() as libc::socklen_t) == 0;
        let mut ok = set(libc::SOL_SOCKET, libc::SO_REUSEADDR) && set(libc::SOL_SOCKET, libc::SO_REUSEPORT);
        if ok && v6 {
            ok = set(libc::IPPROTO_IPV6, libc::IPV6_V6ONLY);
        }
        if ok {
            ok = if v6 {
                let mut a: libc::sockaddr_in6 = std::mem::zeroed();
                a.sin6_family = libc::AF_INET6 as libc::sa_family_t;
                a.sin6_port = MDNS_PORT.to_be();
                libc::bind(fd, &a as *const libc::sockaddr_in6 as *const libc::sockaddr, std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t) == 0
            } else {
                let mut a: libc::sockaddr_in = std::mem::zeroed();
                a.sin_family = libc::AF_INET as libc::sa_family_t;
                a.sin_port = MDNS_PORT.to_be();
                libc::bind(fd, &a as *const libc::sockaddr_in as *const libc::sockaddr, std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t) == 0
            };
        }
        if !ok {
            libc::close(fd);
            return None;
        }
        Some(UdpSocket::from_raw_fd(fd))
    }
}

/// The interface indexes of this machine.
fn interfaces() -> Vec<u32> {
    let mut out = Vec::new();
    // SAFETY: the list if_nameindex gives ends with a zero index and is
    // freed once.
    unsafe {
        let list = libc::if_nameindex();
        if list.is_null() {
            return out;
        }
        let mut p = list;
        while (*p).if_index != 0 {
            out.push((*p).if_index);
            p = p.add(1);
        }
        libc::if_freenameindex(list);
    }
    out
}

/// The IPv4 socket joined to 224.0.0.251 (on the interface the system
/// picks) and the IPv6 one joined to ff02::fb on every interface that
/// takes it, each with its family; `None` unless the IPv4 one is there
/// and joined.
fn mdns_sockets() -> Option<Vec<(UdpSocket, &'static str)>> {
    let v4 = shared_socket(false)?;
    v4.join_multicast_v4(&MDNS_V4, &Ipv4Addr::UNSPECIFIED).ok()?;
    let mut socks = vec![(v4, "v4")];
    if let Some(v6) = shared_socket(true) {
        let joined = interfaces().into_iter().filter(|&i| v6.join_multicast_v6(&MDNS_V6, i).is_ok()).count();
        if joined > 0 {
            socks.push((v6, "v6"));
        }
    }
    for (s, _) in &socks {
        s.set_read_timeout(Some(Duration::from_millis(200))).ok()?;
    }
    Some(socks)
}

/// Read mDNS messages from `s` until `stop`: each question of a query
/// that holds `nonce` goes into `seen`, with the socket's `family`.
fn read_queries(s: &UdpSocket, family: &'static str, stop: &AtomicBool, seen: &Mutex<Vec<(Instant, String, &'static str)>>, nonce: &str) {
    let mut b = [0u8; 9000];
    while !stop.load(Ordering::Relaxed) {
        let Ok((n, _)) = s.recv_from(&mut b) else { continue };
        let at = Instant::now();
        for name in questions(&b[..n]) {
            if holds(&name, nonce) {
                seen.lock().unwrap_or_else(|e| e.into_inner()).push((at, name.to_ascii_lowercase(), family));
            }
        }
    }
}

/// The question names of a DNS query (RFC 1035 4.1; none of a response),
/// names compressed or not; a message cut short gives what came before.
pub fn questions(m: &[u8]) -> Vec<String> {
    let mut out = Vec::new();
    if m.len() < 12 || m[2] & 0x80 != 0 {
        return out;
    }
    let count = u16::from_be_bytes([m[4], m[5]]);
    let mut at = 12;
    for _ in 0..count {
        let Some((name, next)) = read_name(m, at) else { break };
        // A question is its name, its type and its class.
        if next + 4 > m.len() {
            break;
        }
        out.push(name);
        at = next + 4;
    }
    out
}

/// The name at `at` and where the message goes on after it; a pointer is
/// followed (at most 64 of them, so a loop of pointers ends).
fn read_name(m: &[u8], mut at: usize) -> Option<(String, usize)> {
    let mut labels: Vec<String> = Vec::new();
    let mut next = None;
    let mut jumps = 0;
    loop {
        let n = *m.get(at)? as usize;
        if n == 0 {
            return Some((labels.join("."), next.unwrap_or(at + 1)));
        }
        if n & 0xc0 == 0xc0 {
            jumps += 1;
            if jumps > 64 {
                return None;
            }
            let to = ((n & 0x3f) << 8) | *m.get(at + 1)? as usize;
            next.get_or_insert(at + 2);
            at = to;
            continue;
        }
        if n & 0xc0 != 0 {
            return None;
        }
        let label = m.get(at + 1..at + 1 + n)?;
        labels.push(String::from_utf8_lossy(label).into_owned());
        at += 1 + n;
    }
}
