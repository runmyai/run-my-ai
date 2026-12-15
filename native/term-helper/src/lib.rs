//! Run My AI terminal helper library: jobs, spool and wire protocol.
//! The binary in main.rs is a thin socket front-end over these modules.

pub mod detect;
pub mod jobs;
pub mod proc;
pub mod protocol;
#[cfg(unix)]
pub mod gate;
#[cfg(unix)]
pub mod sandbox;
#[cfg(unix)]
pub mod dbus;
#[cfg(unix)]
pub mod svc;
pub mod spool;
