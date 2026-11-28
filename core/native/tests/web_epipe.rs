//! The closed-peer test of the web protocol, in a test binary of its own: a
//! send to a socket whose peer is gone fails EPIPE and raises no SIGPIPE.
//! It needs a process where no other test runs. On macOS a process being
//! started holds a copy of each of its parent's descriptors until its exec
//! (close-on-exec ones too), so a peer that another test's fork or spawn
//! copied stays open for a moment and the send succeeds; and this test puts
//! SIGPIPE back to its default action for the whole process while it runs,
//! which would end the binary if another test wrote to a closed pipe then.
//! The library's unit tests start processes (the SVG isolate forks its jobs,
//! the font search asks fontconfig), so it is none of them
//! (`source_rules`: `the_closed_peer_test_runs_in_a_binary_of_its_own`).

use std::os::fd::AsFd;

use jupynvim::web::proto::{send, socketpair_cloexec, Msg, PING, REPLY};
use jupynvim::web::shm;

/// Restores SIGPIPE's previous action when dropped, even on a failure.
struct SigpipeRestore(libc::sighandler_t);
impl Drop for SigpipeRestore {
    fn drop(&mut self) {
        // SAFETY: restoring the action read before.
        unsafe { libc::signal(libc::SIGPIPE, self.0) };
    }
}

#[test]
fn send_to_closed_peer_is_epipe_without_sigpipe() {
    // SAFETY: plain signal setup; the default action terminates the
    // process, so a write without the protections fails this test by
    // killing the test binary with signal 13.
    let _restore = unsafe {
        let old = libc::signal(libc::SIGPIPE, libc::SIG_DFL);
        assert_ne!(old, libc::SIG_ERR);
        let mut set: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        libc::sigaddset(&mut set, libc::SIGPIPE);
        assert_eq!(libc::pthread_sigmask(libc::SIG_UNBLOCK, &set, std::ptr::null_mut()), 0);
        SigpipeRestore(old)
    };
    let (a, b) = socketpair_cloexec().expect("socketpair");
    drop(b);
    let small = Msg { op: PING, job: 1, head: b"{}".to_vec(), ..Msg::default() };
    let e = send(a.as_fd(), &small).expect_err("the peer is gone");
    assert_eq!(e.raw_os_error(), Some(libc::EPIPE), "{e}");
    // Also with a descriptor attached and a payload larger than the
    // socket buffer.
    let region = shm::create(64).unwrap();
    let (fd, _map) = region.freeze().unwrap();
    let big = Msg { op: REPLY, job: 2, width: 4, height: 4, stride: 16, head: vec![b' '; 2 << 20], fd: Some(fd), ..Msg::default() };
    let e = send(a.as_fd(), &big).expect_err("the peer is gone");
    assert_eq!(e.raw_os_error(), Some(libc::EPIPE), "{e}");
}
