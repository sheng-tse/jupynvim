//! Anonymous shared memory regions for frames.
//!
//! The helper renders into a region, passes its descriptor with the frame
//! (`SCM_RIGHTS`), and the library maps it read-only and keeps the mapping
//! as the frame's storage: no pixel is copied between the processes.
//!
//! No named object can leak. On Linux a region is a `memfd`, which never
//! has a name. On macOS (and as the fallback where `memfd_create` is
//! missing) it is a POSIX shared memory object that is unlinked right after
//! `shm_open`, before it is sized, so the name exists for microseconds and
//! an object left by a kill inside that window holds no bytes. macOS sizes
//! an object once only and rounds the size up to whole pages, so a region
//! may be larger than asked; the reader maps exactly the bytes it needs.
//!
//! A region keeps its size once created, so the reader's mapping can never
//! lose pages under it (which would be SIGBUS in the reader's process).
//! On Linux the memfd is sealed against shrinking and growing (and against
//! new seals) right after it is sized, and [`map_readonly`] refuses a memfd
//! without the shrink seal; on macOS a POSIX shared memory object cannot be
//! resized after its first size. (The `shm_open` fallback on a Linux
//! kernel without `memfd_create` has no seals.)

use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::ptr::NonNull;

/// A read-only mapping of a region; unmapped when dropped. The descriptor
/// is not kept: the mapping alone holds the memory.
pub struct ShmMap {
    ptr: NonNull<u8>,
    len: usize,
}

// SAFETY: the mapping is read-only shared memory owned by this value; no
// thread can change it through this value, so sharing and sending is safe.
unsafe impl Send for ShmMap {}
// SAFETY: as above.
unsafe impl Sync for ShmMap {}

impl ShmMap {
    pub fn as_slice(&self) -> &[u8] {
        // SAFETY: `ptr` maps `len` readable bytes for the life of self (or
        // is dangling with `len` 0).
        unsafe { std::slice::from_raw_parts(self.ptr.as_ptr(), self.len) }
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
}

impl Drop for ShmMap {
    fn drop(&mut self) {
        if self.len > 0 {
            // SAFETY: unmapping the mapping this value owns, exactly once.
            unsafe { libc::munmap(self.ptr.as_ptr() as *mut libc::c_void, self.len) };
        }
    }
}

impl std::fmt::Debug for ShmMap {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "ShmMap({} bytes)", self.len)
    }
}

/// A writable region with its descriptor; unmapped and closed when dropped.
pub struct ShmMapMut {
    fd: OwnedFd,
    ptr: NonNull<u8>,
    len: usize,
}

// SAFETY: the mapping and the descriptor are owned by this value; `&self`
// gives only shared reads, `&mut self` exclusive writes.
unsafe impl Send for ShmMapMut {}
// SAFETY: as above.
unsafe impl Sync for ShmMapMut {}

impl ShmMapMut {
    pub fn as_slice(&self) -> &[u8] {
        // SAFETY: `ptr` maps `len` bytes for the life of self.
        unsafe { std::slice::from_raw_parts(self.ptr.as_ptr(), self.len) }
    }

    pub fn as_mut_slice(&mut self) -> &mut [u8] {
        // SAFETY: as above, writable, and `&mut self` is exclusive.
        unsafe { std::slice::from_raw_parts_mut(self.ptr.as_ptr(), self.len) }
    }

    pub fn fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Done writing: the descriptor (to send) and the same memory as a
    /// read-only mapping (to keep, for example to diff the next frame).
    pub fn freeze(self) -> io::Result<(OwnedFd, ShmMap)> {
        let me = std::mem::ManuallyDrop::new(self);
        // SAFETY: `me` is never dropped, so the descriptor is moved out
        // exactly once and the mapping changes owner exactly once.
        let fd = unsafe { std::ptr::read(&me.fd) };
        let map = ShmMap { ptr: me.ptr, len: me.len };
        if map.len > 0 {
            // SAFETY: changing the protection of the mapping `map` owns.
            if unsafe { libc::mprotect(map.ptr.as_ptr() as *mut libc::c_void, map.len, libc::PROT_READ) } != 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok((fd, map))
    }
}

impl Drop for ShmMapMut {
    fn drop(&mut self) {
        if self.len > 0 {
            // SAFETY: unmapping the mapping this value owns, exactly once.
            unsafe { libc::munmap(self.ptr.as_ptr() as *mut libc::c_void, self.len) };
        }
    }
}

impl std::fmt::Debug for ShmMapMut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "ShmMapMut({} bytes, fd {})", self.len, self.fd.as_raw_fd())
    }
}

fn last_err<T>() -> io::Result<T> {
    Err(io::Error::last_os_error())
}

/// A new writable region of exactly `len` bytes (as the mapping; the
/// object may be page-rounded on macOS), zero-filled, close-on-exec.
pub fn create(len: usize) -> io::Result<ShmMapMut> {
    let fd = anon_fd()?;
    if len > 0 {
        // SAFETY: ftruncate on the descriptor just created.
        if unsafe { libc::ftruncate(fd.as_raw_fd(), len as libc::off_t) } != 0 {
            return last_err();
        }
    }
    seal_size(&fd)?;
    let ptr = if len == 0 {
        NonNull::dangling()
    } else {
        // SAFETY: mapping `len` bytes of an object at least that large.
        let p = unsafe { libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, fd.as_raw_fd(), 0) };
        if p == libc::MAP_FAILED {
            return last_err();
        }
        NonNull::new(p as *mut u8).ok_or_else(|| io::Error::other("mmap returned NULL"))?
    };
    Ok(ShmMapMut { fd, ptr, len })
}

/// Map `need` bytes of a region read-only and close the descriptor. A
/// region smaller than `need` is `InvalidData` (macOS may report a larger
/// size, rounded to pages; that is fine).
pub fn map_readonly(fd: OwnedFd, need: usize) -> io::Result<ShmMap> {
    // SAFETY: fstat into a zeroed stat on a valid descriptor.
    let size = unsafe {
        let mut st: libc::stat = std::mem::zeroed();
        if libc::fstat(fd.as_raw_fd(), &mut st) != 0 {
            return last_err();
        }
        st.st_size
    };
    if size < 0 || (size as u64) < need as u64 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("shared memory region of {size} bytes is shorter than the {need} the frame needs"),
        ));
    }
    check_sealed(&fd)?;
    if need == 0 {
        return Ok(ShmMap { ptr: NonNull::dangling(), len: 0 });
    }
    // SAFETY: mapping `need` bytes of an object at least that large.
    let p = unsafe { libc::mmap(std::ptr::null_mut(), need, libc::PROT_READ, libc::MAP_SHARED, fd.as_raw_fd(), 0) };
    if p == libc::MAP_FAILED {
        return last_err();
    }
    drop(fd);
    let ptr = NonNull::new(p as *mut u8).ok_or_else(|| io::Error::other("mmap returned NULL"))?;
    Ok(ShmMap { ptr, len: need })
}

/// The seals that fix a memfd's size for good.
#[cfg(any(target_os = "linux", target_os = "android"))]
const SIZE_SEALS: libc::c_int = libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | libc::F_SEAL_SEAL;

/// Fix a new region's size: seal a memfd. A descriptor that takes no seals
/// (`EINVAL`: the `shm_open` fallback) is left as it is.
#[cfg(any(target_os = "linux", target_os = "android"))]
fn seal_size(fd: &OwnedFd) -> io::Result<()> {
    // SAFETY: fcntl on the descriptor just created.
    if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_ADD_SEALS, SIZE_SEALS) } != 0 {
        let e = io::Error::last_os_error();
        if e.raw_os_error() != Some(libc::EINVAL) {
            return Err(e);
        }
    }
    Ok(())
}

/// macOS sizes a POSIX shared memory object once only: nothing to seal.
#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn seal_size(_fd: &OwnedFd) -> io::Result<()> {
    Ok(())
}

/// Refuse a memfd that could shrink under a mapping. A descriptor without
/// seals at all (`EINVAL`: not a memfd) passes.
#[cfg(any(target_os = "linux", target_os = "android"))]
fn check_sealed(fd: &OwnedFd) -> io::Result<()> {
    // SAFETY: fcntl query on a valid descriptor.
    let seals = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GET_SEALS) };
    if seals >= 0 && seals & libc::F_SEAL_SHRINK == 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "the shared memory region is not sealed against shrinking"));
    }
    Ok(())
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn check_sealed(_fd: &OwnedFd) -> io::Result<()> {
    Ok(())
}

/// An anonymous shared memory descriptor of size 0.
#[cfg(any(target_os = "linux", target_os = "android"))]
fn anon_fd() -> io::Result<OwnedFd> {
    // SAFETY: memfd_create with a static C string and flags.
    let rc = unsafe { libc::syscall(libc::SYS_memfd_create, c"jnv-frame".as_ptr(), libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING) };
    if rc >= 0 {
        // SAFETY: a descriptor just created and owned by nobody else.
        return Ok(unsafe { OwnedFd::from_raw_fd(rc as libc::c_int) });
    }
    let e = io::Error::last_os_error();
    if e.raw_os_error() == Some(libc::ENOSYS) {
        return posix_fd();
    }
    Err(e)
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn anon_fd() -> io::Result<OwnedFd> {
    posix_fd()
}

#[cfg(test)]
thread_local! {
    /// The last name `posix_fd` used on this thread (tests check it is gone).
    static LAST_NAME: std::cell::RefCell<Option<std::ffi::CString>> = const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
#[allow(dead_code)]
pub(crate) fn last_name() -> Option<std::ffi::CString> {
    LAST_NAME.with(|n| n.borrow().clone())
}

/// `shm_open` with a fresh name, `shm_unlink` at once. The name is
/// `/jnvw<pid>_<n>_<nanos>` in hex, at most 30 bytes, under the 31 that
/// macOS allows.
#[cfg_attr(any(target_os = "linux", target_os = "android"), allow(dead_code))]
fn posix_fd() -> io::Result<OwnedFd> {
    use std::sync::atomic::{AtomicU32, Ordering};
    static N: AtomicU32 = AtomicU32::new(0);
    let pid = std::process::id();
    let mut last = io::Error::from(io::ErrorKind::AlreadyExists);
    for _ in 0..64 {
        let n = N.fetch_add(1, Ordering::Relaxed);
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u32).unwrap_or(0);
        let name = std::ffi::CString::new(format!("/jnvw{pid:x}_{n:x}_{nanos:x}")).map_err(io::Error::other)?;
        let flags = libc::O_CREAT | libc::O_EXCL | libc::O_RDWR;
        // SAFETY: shm_open with a valid C string; the mode is passed as
        // the C variadic promotion of mode_t on Apple platforms.
        #[cfg(target_vendor = "apple")]
        let fd = unsafe { libc::shm_open(name.as_ptr(), flags, 0o600 as libc::c_uint) };
        // SAFETY: as above.
        #[cfg(not(target_vendor = "apple"))]
        let fd = unsafe { libc::shm_open(name.as_ptr(), flags, 0o600 as libc::mode_t) };
        if fd < 0 {
            last = io::Error::last_os_error();
            if last.raw_os_error() == Some(libc::EEXIST) {
                continue;
            }
            return Err(last);
        }
        // SAFETY: a descriptor just created and owned by nobody else.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        // SAFETY: unlinking the name just created.
        unsafe { libc::shm_unlink(name.as_ptr()) };
        #[cfg(test)]
        LAST_NAME.with(|l| *l.borrow_mut() = Some(name.clone()));
        crate::web::proto::set_cloexec(fd.as_fd())?;
        return Ok(fd);
    }
    Err(last)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::ErrorKind;
    use std::os::fd::AsRawFd;

    fn fstat_size(fd: &OwnedFd) -> u64 {
        // SAFETY: fstat into a zeroed stat of the right type.
        unsafe {
            let mut st: libc::stat = std::mem::zeroed();
            assert_eq!(libc::fstat(fd.as_raw_fd(), &mut st), 0);
            st.st_size as u64
        }
    }

    #[test]
    fn create_and_map_round_trip() {
        let len = 10_000;
        let mut region = create(len).expect("create");
        assert_eq!(region.len(), len);
        for (i, b) in region.as_mut_slice().iter_mut().enumerate() {
            *b = (i * 7 % 251) as u8;
        }
        let want: Vec<u8> = (0..len).map(|i| (i * 7 % 251) as u8).collect();
        let (fd, frozen) = region.freeze().expect("freeze");
        assert_eq!(frozen.as_slice(), &want[..], "the writer's own read-only view");
        // SAFETY: fcntl on a descriptor we own.
        let fl = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) };
        assert!(fl >= 0 && fl & libc::FD_CLOEXEC != 0, "the region's fd is close-on-exec");
        let map = map_readonly(fd, len).expect("map");
        assert_eq!(map.len(), len);
        assert_eq!(map.as_slice(), &want[..], "the reader sees the writer's bytes");
        // The mapping outlives the fd (closed by map_readonly) and is
        // shared across threads.
        let h = std::thread::spawn(move || map.as_slice().iter().map(|&b| b as u64).sum::<u64>());
        assert_eq!(h.join().unwrap(), want.iter().map(|&b| b as u64).sum::<u64>());
    }

    #[test]
    fn no_name_is_left() {
        let region = create(64).expect("create");
        #[cfg(target_vendor = "apple")]
        {
            let name = last_name().expect("create recorded the name it used");
            assert!(name.as_bytes().len() <= 31, "macOS names are at most 31 bytes: {name:?}");
            // SAFETY: shm_open with a valid C string.
            let fd = unsafe { libc::shm_open(name.as_ptr(), libc::O_RDONLY) };
            let e = std::io::Error::last_os_error();
            assert_eq!(fd, -1, "{name:?} is still there");
            assert_eq!(e.raw_os_error(), Some(libc::ENOENT), "{e}");
        }
        #[cfg(target_os = "linux")]
        {
            let link = std::fs::read_link(format!("/proc/self/fd/{}", region.fd().as_raw_fd())).unwrap();
            let s = link.to_string_lossy();
            assert!(s.starts_with("/memfd:"), "an anonymous memfd, not a named object: {s}");
        }
        drop(region);
    }

    #[test]
    fn map_readonly_rejects_short_fd() {
        let region = create(100).expect("create");
        let (fd, _frozen) = region.freeze().unwrap();
        let e = map_readonly(fd, 1 << 20).expect_err("a region shorter than asked for");
        assert_eq!(e.kind(), ErrorKind::InvalidData, "{e}");
    }

    #[test]
    fn macos_size_is_rounded_but_need_is_mapped() {
        let region = create(10).expect("create");
        let (fd, _frozen) = region.freeze().unwrap();
        let size = fstat_size(&fd);
        assert!(size >= 10, "size {size}");
        #[cfg(target_vendor = "apple")]
        {
            // SAFETY: sysconf has no preconditions.
            let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as u64;
            assert_eq!(size % page, 0, "macOS rounds a region to whole pages: {size}");
        }
        #[cfg(target_os = "linux")]
        assert_eq!(size, 10, "Linux keeps the exact size");
        let map = map_readonly(fd, 10).expect("map");
        assert_eq!(map.len(), 10, "exactly the bytes asked for are mapped");
        assert_eq!(map.as_slice().len(), 10);
    }

    #[test]
    fn empty_regions_work() {
        let region = create(0).expect("create");
        assert!(region.as_slice().is_empty());
        let (fd, frozen) = region.freeze().unwrap();
        assert!(frozen.as_slice().is_empty());
        let map = map_readonly(fd, 0).expect("map");
        assert!(map.as_slice().is_empty());
    }

    /// A region keeps its size once created, so a mapping of it can never
    /// lose its pages (which would be SIGBUS in the reader): Linux seals
    /// the memfd against shrinking and growing, macOS sizes a POSIX shared
    /// memory object once only.
    #[test]
    fn a_region_cannot_be_resized_after_create() {
        // An empty macOS region is never sized, and growing one is harmless:
        // nothing of it is mapped.
        let lens: &[usize] = if cfg!(any(target_os = "linux", target_os = "android")) { &[4096, 10, 0] } else { &[4096, 10] };
        for &len in lens {
            let region = create(len).expect("create");
            let (fd, _frozen) = region.freeze().unwrap();
            let before = fstat_size(&fd);
            for to in [0i64, 1 << 20] {
                if to as u64 == before {
                    continue;
                }
                // SAFETY: ftruncate on a descriptor we own.
                let rc = unsafe { libc::ftruncate(fd.as_raw_fd(), to as libc::off_t) };
                let e = std::io::Error::last_os_error();
                assert_eq!(rc, -1, "a {len} byte region was resized to {to}");
                #[cfg(any(target_os = "linux", target_os = "android"))]
                assert_eq!(e.raw_os_error(), Some(libc::EPERM), "sealed: {e}");
                #[cfg(not(any(target_os = "linux", target_os = "android")))]
                let _ = e;
            }
            assert_eq!(fstat_size(&fd), before);
        }
    }

    #[cfg(any(target_os = "linux", target_os = "android"))]
    #[test]
    fn linux_regions_carry_the_size_seals() {
        let region = create(4096).expect("create");
        // SAFETY: fcntl query on a descriptor the region owns.
        let seals = unsafe { libc::fcntl(region.fd().as_raw_fd(), libc::F_GET_SEALS) };
        let want = libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | libc::F_SEAL_SEAL;
        assert!(seals >= 0, "a memfd: {}", std::io::Error::last_os_error());
        assert_eq!(seals & want, want, "seals {seals:#x}");
    }

    /// The library maps only regions that cannot shrink under it.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    #[test]
    fn map_readonly_refuses_an_unsealed_memfd() {
        for flags in [libc::MFD_CLOEXEC, libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING] {
            // SAFETY: memfd_create with a static C string and flags.
            let raw = unsafe { libc::syscall(libc::SYS_memfd_create, c"jnv-test".as_ptr(), flags) };
            assert!(raw >= 0, "{}", std::io::Error::last_os_error());
            // SAFETY: a descriptor just created and owned by nobody else.
            let fd = unsafe { OwnedFd::from_raw_fd(raw as libc::c_int) };
            // SAFETY: ftruncate on a descriptor we own.
            assert_eq!(unsafe { libc::ftruncate(fd.as_raw_fd(), 4096) }, 0);
            let e = map_readonly(fd, 4096).expect_err("an unsealed memfd could shrink under the mapping");
            assert_eq!(e.kind(), ErrorKind::InvalidData, "{e}");
        }
    }

    #[test]
    fn many_regions_get_distinct_storage() {
        let mut maps = Vec::new();
        for i in 0..64u8 {
            let mut r = create(4096).unwrap();
            r.as_mut_slice().fill(i);
            let (fd, _f) = r.freeze().unwrap();
            maps.push(map_readonly(fd, 4096).unwrap());
        }
        for (i, m) in maps.iter().enumerate() {
            assert!(m.as_slice().iter().all(|&b| b == i as u8), "region {i}");
        }
    }
}
