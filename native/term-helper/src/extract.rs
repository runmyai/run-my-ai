//! PDF/Word text extraction for model commands (`rg --pre`):
//!
//! `rg` searches inside `.pdf`/`.docx` files through ripgrep's own
//! preprocessor: per job the daemon writes a ripgrep config
//! (`--pre <wrapper>`, `--pre-glob *.{pdf,docx,...}`) and a wrapper script
//! in the job's tmp folder, and listens on a socket there. The wrapper runs
//! `term-helper extract-text <file>` in the command's own process tree: the
//! subcommand opens the file itself, reads at most `MAX_EXTRACT_BYTES`, and
//! streams the BYTES to the daemon over the socket (a path is never sent).
//! The daemon spools the bytes to a temp file in its own extract folder and
//! forwards mentions of that spool to the harness (`extract_text_request`
//! event); the harness converts from the spool bytes through the app's
//! extract channel and answers `extract_text_reply`. Every failure path
//! answers empty text and exit 0, so ripgrep treats the file as empty and
//! the search continues — never binary garbage, never an error.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicU64;
#[cfg(unix)]
use std::sync::atomic::Ordering;
#[cfg(unix)]
use std::sync::Condvar;
use std::sync::{mpsc, Arc, Mutex};

use std::io::Write;

#[cfg(unix)]
use std::io::Read;

#[cfg(unix)]
use crate::protocol::{serialize, Value};

/// Env var naming the per-job extract socket (set by the daemon at spawn).
pub const SOCKET_ENV: &str = "RUNMYAI_EXTRACT_SOCKET";

/// The extractor's size limit, mirrored from the app (`maxFileBytes`):
/// one file's bytes are never forwarded beyond this (50 MB).
pub const MAX_EXTRACT_BYTES: usize = 50 * 1024 * 1024;
/// Ceiling on one reply's extracted text handed back to ripgrep.
#[cfg(unix)]
const MAX_REPLY_BYTES: usize = 128 * 1024 * 1024;
/// Concurrent forwards to the harness (the app converts at most 4 at once);
/// bounds the copies in flight on both sides of the helper socket.
#[cfg(unix)]
const MAX_FORWARDS: usize = 4;

/// How long a connection waits for the harness's reply (the harness itself
/// times the app conversion out at 30 s).
#[cfg(unix)]
const REPLY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(35);
const CLIENT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(40);

/// Pending extract asks: correlation id -> sender answered by
/// `extract_text_reply` requests from the harness.
#[derive(Default)]
pub struct ExtractPending {
    map: Mutex<HashMap<String, mpsc::Sender<Option<String>>>>,
}

impl ExtractPending {
    pub fn new() -> ExtractPending {
        ExtractPending::default()
    }

    fn register(&self, id: String) -> mpsc::Receiver<Option<String>> {
        let (tx, rx) = mpsc::channel();
        self.map.lock().unwrap().insert(id, tx);
        rx
    }

    fn forget(&self, id: &str) {
        self.map.lock().unwrap().remove(id);
    }

    /// Answer a pending ask. True when the id was known.
    pub fn reply(&self, id: &str, text: Option<String>) -> bool {
        match self.map.lock().unwrap().remove(id) {
            Some(tx) => {
                let _ = tx.send(text);
                true
            }
            None => false,
        }
    }
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

/// A counting semaphore bounding concurrent forwards to the harness.
#[cfg(unix)]
struct ForwardGate {
    free: Mutex<usize>,
    cond: Condvar,
}

#[cfg(unix)]
impl ForwardGate {
    fn new() -> ForwardGate {
        ForwardGate {
            free: Mutex::new(MAX_FORWARDS),
            cond: Condvar::new(),
        }
    }

    fn acquire(&self) {
        let mut free = self.free.lock().unwrap();
        while *free == 0 {
            free = self.cond.wait(free).unwrap();
        }
        *free -= 1;
    }

    fn release(&self) {
        let mut free = self.free.lock().unwrap();
        *free += 1;
        self.cond.notify_one();
    }
}

/// Whether [ext] is a PDF or Word (.docx) extension (case-insensitive) —
/// the set the harness's extract channel accepts.
pub fn is_extractable_ext(ext: &str) -> bool {
    ext.eq_ignore_ascii_case("pdf") || ext.eq_ignore_ascii_case("docx")
}

/// Write the per-job ripgrep config and its `--pre` wrapper script under
/// [tmp]; returns the config path for `RIPGREP_CONFIG_PATH`. The wrapper
/// exists because ripgrep's `--pre` takes one program path (no argument
/// splitting), so it must exec the real subcommand itself.
#[cfg(unix)]
pub fn install_ripgrep_config(tmp: &Path) -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let wrapper = tmp.join("rg-pre");
    let script = format!(
        "#!/bin/sh\nexec '{}' extract-text \"$@\"\n",
        shell_quote(&exe)
    );
    std::fs::write(&wrapper, script).ok()?;
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755));
    }
    let config = tmp.join("ripgrep-config");
    let body = format!(
        "--pre\n{}\n--pre-glob\n*.{{pdf,docx,PDF,DOCX}}\n",
        wrapper.to_string_lossy()
    );
    std::fs::write(&config, body).ok()?;
    Some(config)
}

#[cfg(not(unix))]
pub fn install_ripgrep_config(_tmp: &Path) -> Option<PathBuf> {
    None
}

/// Single-quote [path] for a POSIX shell script.
#[cfg(unix)]
fn shell_quote(path: &Path) -> String {
    path.to_string_lossy().replace('\'', "'\\''")
}

/// Listen on `<tmp>/extract.sock` for one job: each connection carries an
/// extension line then the file's bytes (streamed to a spool file under
/// [extract_dir]); the ask is forwarded to the harness as an
/// `extract_text_request` event ([job_id], ext, spool path) and the reply
/// (or empty on error/timeout) is written back. Returns the socket path
/// and the stop flag (set when the job ends).
#[cfg(unix)]
pub fn serve_job_extract(
    tmp: &Path,
    job_id: &str,
    events: mpsc::Sender<String>,
    pending: Arc<ExtractPending>,
    extract_dir: &Path,
) -> Option<(PathBuf, Arc<std::sync::atomic::AtomicBool>)> {
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixListener;

    let socket = tmp.join("extract.sock");
    if socket.exists() {
        let _ = std::fs::remove_file(&socket);
    }
    let listener = UnixListener::bind(&socket).ok()?;
    listener.set_nonblocking(true).ok()?;
    let _ = std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600));
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let accept_stop = Arc::clone(&stop);
    let job_id = job_id.to_string();
    let extract_dir = extract_dir.to_path_buf();
    let gate = Arc::new(ForwardGate::new());
    std::thread::Builder::new()
        .name("extract-serve".to_string())
        .spawn(move || {
            while !accept_stop.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let events = events.clone();
                        let pending = Arc::clone(&pending);
                        let job_id = job_id.clone();
                        let extract_dir = extract_dir.clone();
                        let gate = Arc::clone(&gate);
                        let _ = std::thread::Builder::new()
                            .name("extract-conn".to_string())
                            .spawn(move || {
                                serve_connection(
                                    stream,
                                    &job_id,
                                    events,
                                    pending,
                                    &extract_dir,
                                    &gate,
                                )
                            });
                    }
                    Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(std::time::Duration::from_millis(100));
                    }
                    Err(_) => {
                        std::thread::sleep(std::time::Duration::from_millis(100));
                    }
                }
            }
        })
        .ok()?;
    Some((socket, stop))
}

#[cfg(not(unix))]
pub fn serve_job_extract(
    _tmp: &Path,
    _job_id: &str,
    _events: mpsc::Sender<String>,
    _pending: Arc<ExtractPending>,
    _extract_dir: &Path,
) -> Option<(PathBuf, Arc<std::sync::atomic::AtomicBool>)> {
    None
}

#[cfg(unix)]
fn serve_connection(
    mut stream: std::os::unix::net::UnixStream,
    job_id: &str,
    events: mpsc::Sender<String>,
    pending: Arc<ExtractPending>,
    extract_dir: &Path,
    gate: &ForwardGate,
) {
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(std::time::Duration::from_secs(10)));
    // Header: the extension line (bounded read), then the raw bytes.
    let mut ext = String::new();
    let mut byte = [0u8; 1];
    while ext.len() < 64 {
        match stream.read(&mut byte) {
            Ok(1) => {
                if byte[0] == b'\n' {
                    break;
                }
                ext.push(byte[0] as char);
            }
            _ => return,
        }
    }
    let ext = ext.trim().to_ascii_lowercase();
    if !is_extractable_ext(&ext) {
        return;
    }
    // Stream the bytes to a spool file, capped at the extractor's limit.
    if std::fs::create_dir_all(extract_dir).is_err() {
        return;
    }
    let n = NEXT_ID.fetch_add(1, Ordering::SeqCst);
    let spool = extract_dir.join(format!("ex{}-{}.bin", std::process::id(), n));
    let mut file = match std::fs::File::create(&spool) {
        Ok(f) => f,
        Err(_) => return,
    };
    let mut total = 0usize;
    let mut buf = [0u8; 64 * 1024];
    let streamed = loop {
        match stream.read(&mut buf) {
            Ok(0) => break true,
            Ok(read) => {
                total += read;
                if total > MAX_EXTRACT_BYTES || file.write_all(&buf[..read]).is_err() {
                    break false;
                }
            }
            Err(_) => break false,
        }
    };
    drop(file);
    if !streamed || total == 0 {
        let _ = std::fs::remove_file(&spool);
        return;
    }
    // Forward to the harness, at most MAX_FORWARDS at a time.
    gate.acquire();
    let id = format!("ex{}", NEXT_ID.fetch_add(1, Ordering::SeqCst));
    let rx = pending.register(id.clone());
    let event = Value::Obj(vec![
        (
            "type".to_string(),
            Value::Str("extract_text_request".to_string()),
        ),
        ("id".to_string(), Value::Str(id.clone())),
        ("jobId".to_string(), Value::Str(job_id.to_string())),
        ("ext".to_string(), Value::Str(ext.clone())),
        (
            "path".to_string(),
            Value::Str(spool.to_string_lossy().into_owned()),
        ),
        ("size".to_string(), Value::Num(total as f64)),
    ]);
    let mut text: Option<String> = None;
    if events.send(serialize(&event)).is_ok() {
        if let Ok(Some(reply)) = rx.recv_timeout(REPLY_TIMEOUT) {
            if reply.len() <= MAX_REPLY_BYTES {
                text = Some(reply);
            }
        }
    } else {
        pending.forget(&id);
    }
    gate.release();
    let _ = std::fs::remove_file(&spool);
    if let Some(text) = text {
        let _ = stream.write_all(text.as_bytes());
        let _ = stream.flush();
    }
    let _ = stream.shutdown(std::net::Shutdown::Both);
}

/// Open [file], stream its
/// bytes to the daemon at [socket], and return the reply bytes. None on
/// any failure (callers turn that into empty output).
#[cfg(unix)]
pub fn fetch_from_socket(
    socket: &Path,
    file: &Path,
    timeout: std::time::Duration,
) -> Option<Vec<u8>> {
    use std::io::Read as _;
    use std::os::unix::net::UnixStream;

    let ext = file.extension()?.to_str()?.to_ascii_lowercase();
    if !is_extractable_ext(&ext) {
        return None;
    }
    let mut source = std::fs::File::open(file).ok()?;
    if source.metadata().ok()?.len() > MAX_EXTRACT_BYTES as u64 {
        return None;
    }
    let mut stream = UnixStream::connect(socket).ok()?;
    stream.set_read_timeout(Some(timeout)).ok()?;
    stream
        .set_write_timeout(Some(std::time::Duration::from_secs(30)))
        .ok()?;
    stream.write_all(ext.as_bytes()).ok()?;
    stream.write_all(b"\n").ok()?;
    let mut total = 0usize;
    let mut buf = [0u8; 64 * 1024];
    loop {
        let read = source.read(&mut buf).ok()?;
        if read == 0 {
            break;
        }
        total += read;
        if total > MAX_EXTRACT_BYTES {
            return None;
        }
        stream.write_all(&buf[..read]).ok()?;
    }
    stream.shutdown(std::net::Shutdown::Write).ok()?;
    let mut reply = Vec::new();
    stream.read_to_end(&mut reply).ok()?;
    if reply.len() > MAX_REPLY_BYTES {
        return None;
    }
    Some(reply)
}

#[cfg(not(unix))]
pub fn fetch_from_socket(
    _socket: &Path,
    _file: &Path,
    _timeout: std::time::Duration,
) -> Option<Vec<u8>> {
    None
}

/// The `extract-text <file>` subcommand: print the file's extracted text
/// to stdout. Always exits 0 and prints nothing on any failure, so rg
/// treats the file as empty (see the module header).
pub fn run_extract_text_cli(file: Option<String>) -> i32 {
    let Some(file) = file else { return 0 };
    let Some(socket) = std::env::var_os(SOCKET_ENV) else {
        return 0;
    };
    let Some(bytes) = fetch_from_socket(Path::new(&socket), Path::new(&file), CLIENT_TIMEOUT)
    else {
        return 0;
    };
    let stdout = std::io::stdout();
    let mut lock = stdout.lock();
    let _ = lock.write_all(&bytes);
    let _ = lock.flush();
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extractable_ext_is_case_insensitive_pdf_docx_only() {
        assert!(is_extractable_ext("pdf"));
        assert!(is_extractable_ext("PDF"));
        assert!(is_extractable_ext("Docx"));
        assert!(!is_extractable_ext("doc"));
        assert!(!is_extractable_ext("txt"));
        assert!(!is_extractable_ext(""));
    }

    #[test]
    fn pending_reply_resolves_once() {
        let pending = ExtractPending::new();
        let rx = pending.register("ex1".to_string());
        assert!(pending.reply("ex1", Some("text".to_string())));
        assert!(!pending.reply("ex1", None));
        assert_eq!(rx.recv().ok().flatten().as_deref(), Some("text"));
    }

    #[cfg(unix)]
    #[test]
    fn serve_and_fetch_round_trip() {
        let base = std::env::temp_dir().join(format!("runmyai-extract-it-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let dir = base.join("job");
        let extract_dir = base.join("spool");
        std::fs::create_dir_all(&dir).unwrap();
        let source = dir.join("x.pdf");
        std::fs::write(&source, b"PDFBYTES").unwrap();
        let (events_tx, events_rx) = mpsc::channel::<String>();
        let pending = Arc::new(ExtractPending::new());
        let (socket, stop) =
            serve_job_extract(&dir, "j1", events_tx, Arc::clone(&pending), &extract_dir)
                .expect("serve");
        // The harness side: read the spool the event points at, answer it.
        let answer = Arc::clone(&pending);
        let harness = std::thread::spawn(move || {
            let line = events_rx.recv().expect("extract event");
            let v = crate::protocol::parse(&line).unwrap();
            assert_eq!(
                v.get("type").and_then(Value::as_str),
                Some("extract_text_request")
            );
            assert_eq!(v.get("ext").and_then(Value::as_str), Some("pdf"));
            let spool = v.get("path").and_then(Value::as_str).unwrap().to_string();
            assert!(spool.contains("/spool/"), "spool path: {spool}");
            assert_eq!(std::fs::read(&spool).unwrap(), b"PDFBYTES");
            let id = v.get("id").and_then(Value::as_str).unwrap().to_string();
            assert!(answer.reply(&id, Some("extracted words\n".to_string())));
        });
        let got = fetch_from_socket(&socket, &source, std::time::Duration::from_secs(10));
        harness.join().unwrap();
        assert_eq!(got.as_deref(), Some(b"extracted words\n".as_slice()));
        stop.store(true, Ordering::SeqCst);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn fetch_from_missing_socket_is_none() {
        let dir = std::env::temp_dir().join(format!("runmyai-extract-miss-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let source = dir.join("x.pdf");
        std::fs::write(&source, b"PDFBYTES").unwrap();
        let got = fetch_from_socket(
            Path::new("/nonexistent-runmyai/extract.sock"),
            &source,
            std::time::Duration::from_secs(2),
        );
        assert_eq!(got, None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn fetch_refuses_non_document_without_connecting() {
        let dir = std::env::temp_dir().join(format!("runmyai-extract-ext-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let source = dir.join("x.txt");
        std::fs::write(&source, b"text").unwrap();
        assert_eq!(
            fetch_from_socket(
                Path::new("/nonexistent/extract.sock"),
                &source,
                std::time::Duration::from_secs(2)
            ),
            None
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cli_without_socket_env_is_silent_zero() {
        // SAFETY: this test process is the only rater of the env var here;
        // it removes what it set so parallel tests see the unset state.
        let previous = std::env::var_os(SOCKET_ENV);
        std::env::remove_var(SOCKET_ENV);
        assert_eq!(run_extract_text_cli(Some("x.pdf".to_string())), 0);
        assert_eq!(run_extract_text_cli(None), 0);
        if let Some(value) = previous {
            std::env::set_var(SOCKET_ENV, value);
        }
    }
}
