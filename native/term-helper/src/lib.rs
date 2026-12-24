//! Run My AI terminal helper library: jobs, spool and wire protocol.
//! The binary in main.rs is a thin socket front-end over these modules.

#[cfg(any(windows, test))]
mod console;
pub mod detect;
pub mod extract;
pub mod jobs;
pub mod local;
pub mod proc;
pub mod protocol;
pub mod spool;
#[cfg(windows)]
pub mod unpack;
