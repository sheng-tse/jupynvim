//! The library's runtime under every job kind: the C ABI's constants and
//! buffers (`abi`), the job kinds and their dispatch (`jobs`), the panic
//! guard every export and job runs in (`panic`), the worker pool (`pool`)
//! and the wake socket a finished batch writes to (`wake`).

pub mod abi;
pub mod jobs;
pub mod panic;
pub mod pool;
pub mod wake;
