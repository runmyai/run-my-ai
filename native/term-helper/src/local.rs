//! A local two-way connection between two programs on this PC: a Unix socket, or on Windows a named pipe with the same
//! calls. (Windows runs every read and write of a pipe handle opened the plain way one after the other, so a waiting
//! read would hold the answer back: here they are overlapped.)

#[cfg(unix)]
pub use std::os::unix::net::{UnixListener as LocalListener, UnixStream as LocalStream};
#[cfg(windows)]
pub use windows_pipe::{LocalListener, LocalStream};

use std::path::{Path, PathBuf};

/// The address of a listener called [name] of this process: a socket file in [dir], or a pipe name.
pub fn address(dir: &Path, name: &str) -> PathBuf {
    if cfg!(windows) {
        PathBuf::from(format!(r"\\.\pipe\runmyai-{}-{name}", std::process::id()))
    } else {
        dir.join(format!("{name}.sock"))
    }
}

#[cfg(windows)]
mod windows_pipe {
    use std::cell::{Cell, RefCell};
    use std::io::{Error, ErrorKind, Read, Result, Write};
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::path::Path;
    use std::time::{Duration, Instant};

    use windows_sys::core::w;
    use windows_sys::Win32::Foundation::{
        LocalFree, ERROR_BROKEN_PIPE, ERROR_IO_INCOMPLETE, ERROR_IO_PENDING, ERROR_NO_DATA, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED,
        GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE, WAIT_TIMEOUT,
    };
    use windows_sys::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
    use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, ReadFile, WriteFile, FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED, OPEN_EXISTING,
        PIPE_ACCESS_DUPLEX,
    };
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, WaitNamedPipeW, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE,
        PIPE_UNLIMITED_INSTANCES,
    };
    use windows_sys::Win32::System::Threading::{CreateEventW, WaitForSingleObject, INFINITE};
    use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};

    fn wide(path: &Path) -> Vec<u16> {
        path.as_os_str().encode_wide().chain(std::iter::once(0)).collect()
    }

    fn owned(handle: HANDLE) -> Result<OwnedHandle> {
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return Err(Error::last_os_error());
        }
        // SAFETY: a fresh handle nobody else owns.
        Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
    }

    fn code(error: &Error) -> u32 {
        error.raw_os_error().unwrap_or(0) as u32
    }

    /// One overlapped call on a pipe. The structure Windows writes to is boxed: it must not move while the call runs.
    struct Operation {
        state: Box<OVERLAPPED>,
        _event: OwnedHandle,
    }

    // SAFETY: the raw pointers inside are Windows' own; one thread at a time uses an operation.
    unsafe impl Send for Operation {}

    impl Operation {
        fn new() -> Result<Operation> {
            // SAFETY: an unnamed manual-reset event; an all-zero OVERLAPPED is its documented start.
            unsafe {
                let event = owned(CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()))?;
                let mut state: Box<OVERLAPPED> = Box::new(std::mem::zeroed());
                state.hEvent = event.as_raw_handle();
                Ok(Operation { state, _event: event })
            }
        }

        /// Waits for the started call's end. After [timeout] it is still running (`WouldBlock`).
        fn wait(&self, pipe: HANDLE, timeout: Option<Duration>) -> Result<usize> {
            let ms = timeout.map_or(INFINITE, |t| t.as_millis().min(u128::from(INFINITE - 1)) as u32);
            let mut moved = 0u32;
            // SAFETY: the operation's own structure and event.
            unsafe {
                if WaitForSingleObject(self.state.hEvent, ms) == WAIT_TIMEOUT {
                    return Err(ErrorKind::WouldBlock.into());
                }
                if GetOverlappedResult(pipe, &*self.state, &mut moved, 1) == 0 {
                    return Err(Error::last_os_error());
                }
            }
            Ok(moved as usize)
        }

        /// Ends the call; afterwards Windows no longer touches its structure or buffer.
        fn cancel(&self, pipe: HANDLE) {
            let mut moved = 0u32;
            // SAFETY: as in [wait]; the second call waits until the cancelled one is really over.
            unsafe {
                CancelIoEx(pipe, &*self.state);
                GetOverlappedResult(pipe, &*self.state, &mut moved, 1);
            }
        }
    }

    pub struct LocalStream {
        pipe: OwnedHandle,
        read_timeout: Cell<Option<Duration>>,
        write_timeout: Cell<Option<Duration>>,
    }

    impl LocalStream {
        fn new(pipe: OwnedHandle) -> LocalStream {
            LocalStream { pipe, read_timeout: Cell::new(None), write_timeout: Cell::new(None) }
        }

        pub fn connect(address: impl AsRef<Path>) -> Result<LocalStream> {
            let name = wide(address.as_ref());
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                // SAFETY: a NUL-ended name and plain values.
                let handle = unsafe {
                    CreateFileW(
                        name.as_ptr(),
                        GENERIC_READ | GENERIC_WRITE,
                        0,
                        std::ptr::null(),
                        OPEN_EXISTING,
                        FILE_FLAG_OVERLAPPED,
                        std::ptr::null_mut(),
                    )
                };
                match owned(handle) {
                    Ok(pipe) => return Ok(LocalStream::new(pipe)),
                    // Somebody else took the free end a moment ago: wait for the next one.
                    Err(e) if code(&e) == ERROR_PIPE_BUSY && Instant::now() < deadline => {
                        // SAFETY: as above.
                        unsafe { WaitNamedPipeW(name.as_ptr(), 100) };
                    }
                    Err(e) => return Err(e),
                }
            }
        }

        pub fn try_clone(&self) -> Result<LocalStream> {
            Ok(LocalStream {
                pipe: self.pipe.try_clone()?,
                read_timeout: self.read_timeout.clone(),
                write_timeout: self.write_timeout.clone(),
            })
        }

        pub fn set_read_timeout(&self, timeout: Option<Duration>) -> Result<()> {
            self.read_timeout.set(timeout);
            Ok(())
        }

        pub fn set_write_timeout(&self, timeout: Option<Duration>) -> Result<()> {
            self.write_timeout.set(timeout);
            Ok(())
        }

        fn finish(&self, started: i32, operation: &Operation, timeout: Option<Duration>) -> Result<usize> {
            let pipe = self.pipe.as_raw_handle();
            if started == 0 {
                let error = Error::last_os_error();
                if code(&error) != ERROR_IO_PENDING {
                    return Err(error);
                }
            }
            let result = operation.wait(pipe, timeout);
            if matches!(&result, Err(e) if e.kind() == ErrorKind::WouldBlock) {
                operation.cancel(pipe);
            }
            result
        }
    }

    impl Read for LocalStream {
        fn read(&mut self, buf: &mut [u8]) -> Result<usize> {
            let mut operation = Operation::new()?;
            let size = buf.len().min(1 << 20) as u32;
            // SAFETY: buffer and structure outlive the call: [finish] returns only once it is over.
            let started = unsafe {
                ReadFile(self.pipe.as_raw_handle(), buf.as_mut_ptr(), size, std::ptr::null_mut(), &mut *operation.state)
            };
            match self.finish(started, &operation, self.read_timeout.get()) {
                // The other side closed its end.
                Err(e) if matches!(code(&e), ERROR_BROKEN_PIPE | ERROR_NO_DATA) => Ok(0),
                result => result,
            }
        }
    }

    impl Write for LocalStream {
        fn write(&mut self, buf: &[u8]) -> Result<usize> {
            let mut operation = Operation::new()?;
            let size = buf.len().min(1 << 20) as u32;
            // SAFETY: as in [read].
            let started = unsafe {
                WriteFile(self.pipe.as_raw_handle(), buf.as_ptr(), size, std::ptr::null_mut(), &mut *operation.state)
            };
            self.finish(started, &operation, self.write_timeout.get())
        }

        fn flush(&mut self) -> Result<()> {
            Ok(())
        }
    }

    /// Always holds one free end of the pipe, so a client that comes while another one is served waits for its turn.
    pub struct LocalListener {
        name: Vec<u16>,
        free: RefCell<OwnedHandle>,
        waiting: Cell<Option<Operation>>,
        nonblocking: Cell<bool>,
    }

    fn new_end(name: &[u16], first: bool) -> Result<OwnedHandle> {
        let mut rights = std::ptr::null_mut();
        // Full use for its owner and the system, nothing for anybody else (without this every user of the PC may read).
        // SAFETY: a NUL-ended text; the answer is freed below.
        if unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                w!("D:P(A;;GA;;;OW)(A;;GA;;;SY)"),
                SDDL_REVISION_1,
                &mut rights,
                std::ptr::null_mut(),
            )
        } == 0
        {
            return Err(Error::last_os_error());
        }
        let security = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: rights,
            bInheritHandle: 0,
        };
        // SAFETY: a NUL-ended name and plain values; [security] outlives the call.
        let end = owned(unsafe {
            CreateNamedPipeW(
                name.as_ptr(),
                PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | if first { FILE_FLAG_FIRST_PIPE_INSTANCE } else { 0 },
                PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS,
                PIPE_UNLIMITED_INSTANCES,
                1 << 16,
                1 << 16,
                0,
                &security,
            )
        });
        // SAFETY: made by the call above, used by nothing any more.
        unsafe { LocalFree(rights) };
        end
    }

    impl LocalListener {
        /// Fails when a program already listens there.
        pub fn bind(address: impl AsRef<Path>) -> Result<LocalListener> {
            let name = wide(address.as_ref());
            let free = RefCell::new(new_end(&name, true)?);
            Ok(LocalListener { name, free, waiting: Cell::new(None), nonblocking: Cell::new(false) })
        }

        pub fn set_nonblocking(&self, nonblocking: bool) -> Result<()> {
            self.nonblocking.set(nonblocking);
            Ok(())
        }

        pub fn accept(&self) -> Result<(LocalStream, ())> {
            let pipe = self.free.borrow().as_raw_handle();
            let mut connected = false;
            let operation = match self.waiting.take() {
                Some(operation) => operation,
                None => {
                    let mut operation = Operation::new()?;
                    // SAFETY: the structure lives in [waiting] until the call is over (see [drop]).
                    if unsafe { ConnectNamedPipe(pipe, &mut *operation.state) } == 0 {
                        let error = Error::last_os_error();
                        match code(&error) {
                            ERROR_IO_PENDING => {}
                            ERROR_PIPE_CONNECTED => connected = true,
                            // Came and went again before we looked: this end is used up.
                            ERROR_NO_DATA => {
                                self.free.replace(new_end(&self.name, false)?);
                                return Err(ErrorKind::ConnectionAborted.into());
                            }
                            _ => return Err(error),
                        }
                    }
                    operation
                }
            };
            if !connected {
                match operation.wait(pipe, self.nonblocking.get().then_some(Duration::ZERO)) {
                    Err(e) if e.kind() == ErrorKind::WouldBlock || code(&e) == ERROR_IO_INCOMPLETE => {
                        self.waiting.set(Some(operation));
                        return Err(ErrorKind::WouldBlock.into());
                    }
                    Err(e) => return Err(e),
                    Ok(_) => {}
                }
            }
            let next = new_end(&self.name, false)?;
            Ok((LocalStream::new(self.free.replace(next)), ()))
        }
    }

    impl Drop for LocalListener {
        fn drop(&mut self) {
            if let Some(operation) = self.waiting.take() {
                operation.cancel(self.free.borrow().as_raw_handle());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    #[test]
    fn a_waiting_read_does_not_hold_back_a_write() {
        let address = address(&std::env::temp_dir(), &format!("local-test-{}", std::process::id()));
        let listener = LocalListener::bind(&address).unwrap();
        let mut client = LocalStream::connect(&address).unwrap();
        let (mut server, _) = listener.accept().unwrap();
        let mut reader = server.try_clone().unwrap();
        let waiting = std::thread::spawn(move || {
            let mut buf = [0u8; 8];
            let n = reader.read(&mut buf).unwrap();
            buf[..n].to_vec()
        });
        std::thread::sleep(std::time::Duration::from_millis(200));
        server.write_all(b"news").unwrap();
        client.set_read_timeout(Some(std::time::Duration::from_secs(5))).unwrap();
        let mut buf = [0u8; 8];
        assert_eq!(client.read(&mut buf).unwrap(), 4);
        client.write_all(b"ask").unwrap();
        assert_eq!(waiting.join().unwrap(), b"ask");
        // What was written before the close is still read, then the end.
        server.write_all(b"last").unwrap();
        drop(server);
        let mut rest = Vec::new();
        client.read_to_end(&mut rest).unwrap();
        assert_eq!(rest, b"last");
        let _ = std::fs::remove_file(&address);
    }
}
