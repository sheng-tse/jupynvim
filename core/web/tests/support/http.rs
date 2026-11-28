//! A tiny HTTP server on 127.0.0.1 that counts what reaches it: every
//! connection, and every request line. It answers each request with a
//! 1 x 1 PNG and closes the connection. Each connection is served on a
//! thread of its own: Chrome may open a connection ahead of a click (a
//! speculative preconnect) that sends nothing, and served in turn it held
//! every later request for its 2 s read timeout (a window's request then
//! reached the server 2 s late, after E20 had stopped looking). Dropping
//! the server stops accepting; a connection still open ends within its
//! read timeout.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

/// A 1 x 1 opaque red PNG.
const PNG: &[u8] = &[
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
    0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41, 0x54, 0x08, 0xd7, 0x63,
    0xf8, 0xcf, 0xc0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d, 0xb0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
    0x42, 0x60, 0x82,
];

pub struct Server {
    pub port: u16,
    conns: Arc<AtomicUsize>,
    reqs: Arc<AtomicUsize>,
    lines: Arc<Mutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
    /// A connection thread could not start (its connection went unserved).
    broken: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl Server {
    pub fn start() -> Server {
        let l = TcpListener::bind("127.0.0.1:0").expect("bind 127.0.0.1:0");
        l.set_nonblocking(true).expect("nonblocking listener");
        let port = l.local_addr().expect("local addr").port();
        let conns = Arc::new(AtomicUsize::new(0));
        let reqs = Arc::new(AtomicUsize::new(0));
        let lines = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let broken = Arc::new(AtomicBool::new(false));
        let (c, r, ln, st, b) = (conns.clone(), reqs.clone(), lines.clone(), stop.clone(), broken.clone());
        let thread = std::thread::Builder::new()
            .name("jnv-test-http".into())
            .spawn(move || {
                while !st.load(Ordering::Relaxed) {
                    match l.accept() {
                        Ok((s, _)) => {
                            c.fetch_add(1, Ordering::SeqCst);
                            let (r, ln) = (r.clone(), ln.clone());
                            let conn = std::thread::Builder::new().name("jnv-test-http-conn".into()).spawn(move || serve(s, &r, &ln));
                            if conn.is_err() {
                                // A connection not served: what the
                                // server counts is wrong from now on.
                                b.store(true, Ordering::SeqCst);
                            }
                        }
                        Err(_) => std::thread::sleep(Duration::from_millis(5)),
                    }
                }
            })
            .expect("http thread");
        Server { port, conns, reqs, lines, stop, broken, thread: Some(thread) }
    }

    fn check(&self) {
        assert!(!self.broken.load(Ordering::SeqCst), "the test http server could not serve a connection");
    }

    pub fn connections(&self) -> usize {
        self.check();
        self.conns.load(Ordering::SeqCst)
    }

    pub fn requests(&self) -> usize {
        self.check();
        self.reqs.load(Ordering::SeqCst)
    }

    /// The request lines seen, in order.
    pub fn lines(&self) -> Vec<String> {
        self.check();
        self.lines.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

fn serve(mut s: TcpStream, reqs: &AtomicUsize, lines: &Mutex<Vec<String>>) {
    let _ = s.set_nonblocking(false);
    let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
    let mut buf = Vec::new();
    let mut chunk = [0u8; 1024];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") && buf.len() < 64 << 10 {
        match s.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
        }
    }
    let text = String::from_utf8_lossy(&buf);
    let first = text.lines().next().unwrap_or("").to_string();
    if first.contains(" HTTP/") {
        reqs.fetch_add(1, Ordering::SeqCst);
        lines.lock().unwrap_or_else(|e| e.into_inner()).push(first);
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            PNG.len()
        );
        let _ = s.write_all(head.as_bytes());
        let _ = s.write_all(PNG);
    }
    let _ = s.flush();
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
