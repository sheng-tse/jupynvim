//! How much heap a job has grown by, counted where it is allocated.
//!
//! The SVG parser and converter can make a few kilobytes of text into
//! gigabytes of tree (a DAG of markers that use markers: a kilobyte and a
//! half for every step of the conversion), and no count of steps knows what a
//! step costs. This allocator wraps the system one and keeps, for each
//! thread, the bytes allocated minus the bytes freed there; a job that runs
//! on one thread (every job does) reads the difference between two moments,
//! and the SVG guard (`vendor/usvg`, `parser/guard.rs`) stops a conversion
//! that has grown by more than its budget. Memory freed on another thread
//! than the one that allocated it leaves the count of the first higher and the
//! second lower for good, which is why only differences within one job are
//! ever used. The cost is one add on a thread-local cell per allocation, and
//! a compare with a number that never changes outside a job's own process.
//!
//! A process that does one job ([`super::isolate`]) also gets a hard limit
//! ([`limit`]): the allocation that passes it ends the process with
//! [`EXIT_HEAP`], whatever asked for it, which holds on every system and for
//! every line of code the job runs. The count is what the system allocator
//! holds, not what was asked for: a tree of small nodes costs more than the
//! sum of their sizes.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::ffi::c_int;
use std::sync::atomic::{AtomicIsize, Ordering};

/// How a process that passed its [`limit`] exits.
pub const EXIT_HEAP: c_int = 120;

/// The count at which this process ends. Only a child ever sets it.
static CAP: AtomicIsize = AtomicIsize::new(isize::MAX);

thread_local! {
    static NET: Cell<isize> = const { Cell::new(0) };
}

/// Add to the count and answer it.
#[inline]
fn add(n: isize) -> isize {
    // a const-initialised cell of a type without a destructor: reading it
    // never allocates and never fails, also while a thread starts or ends
    NET.with(|c| {
        let v = c.get().wrapping_add(n);
        c.set(v);
        v
    })
}

/// What a block of `size` bytes takes in the system allocators of the
/// release targets: a header, a multiple of 16, at least 32.
#[inline]
fn held(size: usize) -> isize {
    ((size.saturating_add(23) & !15).max(32)) as isize
}

/// The process has passed its limit, or the system has no memory left for it.
#[cold]
fn over() -> ! {
    // SAFETY: _exit has no preconditions, and runs nothing of the host's.
    unsafe { libc::_exit(EXIT_HEAP) }
}

/// Count a block about to be taken; past the limit nothing is allocated.
#[inline]
fn take(n: isize) {
    if add(n) > CAP.load(Ordering::Relaxed) {
        over();
    }
}

/// The system gave no block: the count goes back, and a limited process ends.
#[cold]
fn refused(n: isize) {
    add(-n);
    if CAP.load(Ordering::Relaxed) != isize::MAX {
        over();
    }
}

/// The system allocator, counting.
pub struct Counting;

// SAFETY: every call is the system allocator's own; only a counter changes,
// and a limited process may end before it is called.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let n = held(layout.size());
        take(n);
        let p = System.alloc(layout);
        if p.is_null() {
            refused(n);
        }
        p
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let n = held(layout.size());
        take(n);
        let p = System.alloc_zeroed(layout);
        if p.is_null() {
            refused(n);
        }
        p
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        System.dealloc(ptr, layout);
        add(-held(layout.size()));
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let n = held(new_size) - held(layout.size());
        take(n);
        let p = System.realloc(ptr, layout, new_size);
        if p.is_null() {
            refused(n);
        }
        p
    }
}

/// The bytes the calling thread has allocated minus those it has freed.
pub fn heap_net() -> isize {
    NET.with(|c| c.get())
}

/// End this process, with [`EXIT_HEAP`], once the calling thread has grown
/// by `bytes` from now on. For a process with one thread and one job.
pub fn limit(bytes: usize) {
    CAP.store(heap_net().saturating_add(bytes as isize), Ordering::Relaxed);
}

/// Tell the SVG parser where to read the heap. Once; idempotent.
pub fn install() {
    resvg::usvg::set_heap_probe(heap_net);
}
