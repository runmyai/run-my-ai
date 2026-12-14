//! Run My AI terminal helper: owns the hidden terminals and background jobs.
//!
//! One client at a time (the harness), newline-delimited JSON both ways.
//! Events produced while no client is connected are dropped on purpose:
//! job truth is re-read with `list`/`snapshot` after a reconnect (design
//! section 1.2), so this process never buffers a stream for a dead client.
//! Replies and events share one writer thread and one channel, so lines to
//! the client are never interleaved byte-wise.

use std::io::{BufRead, BufReader, Read, Write};
use std::path::PathBuf;
#[cfg(unix)]
use std::path::Path;
use std::sync::{mpsc, Arc, Mutex};

use term_helper::jobs::{Registry, SpawnSpec};
use term_helper::protocol::{self, JobInfo, ParsedRequest, Request, Value};

struct Args {
    agent_dir: PathBuf,
    socket: Option<String>,
    parent_pid: Option<i64>,
}

fn parse_args() -> Result<Args, String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut agent_dir: Option<PathBuf> = None;
    let mut socket: Option<String> = None;
    let mut parent_pid: Option<i64> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--agent-dir" => {
                i += 1;
                agent_dir = Some(PathBuf::from(args.get(i).ok_or("--agent-dir needs a value")?));
            }
            "--socket" => {
                i += 1;
                socket = Some(args.get(i).ok_or("--socket needs a value")?.clone());
            }
            "--parent-pid" => {
                i += 1;
                parent_pid = Some(
                    args.get(i)
                        .ok_or("--parent-pid needs a value")?
                        .parse()
                        .map_err(|_| "--parent-pid must be a number")?,
                );
            }
            other => return Err(format!("unknown argument {other:?}")),
        }
        i += 1;
    }
    Ok(Args {
        agent_dir: agent_dir.ok_or("--agent-dir is required")?,
        socket,
        parent_pid,
    })
}

type SharedWriter = Arc<Mutex<Option<Box<dyn Write + Send>>>>;
type LineSender = mpsc::Sender<String>;

fn obj_fields(value: Value) -> Vec<(String, Value)> {
    match value {
        Value::Obj(f) => f,
        _ => vec![],
    }
}

fn handle(registry: &Registry, parsed: ParsedRequest) -> Value {
    let id = parsed.id;
    let result: Result<Vec<(String, Value)>, String> = (|| {
        match parsed.request {
            Request::Hello { harness_pid, .. } => {
                #[cfg(unix)]
                registry.set_harness_pid(harness_pid);
                let jobs: Vec<Value> = registry.list().iter().map(JobInfo::to_json).collect();
                let mut fields = vec![
                    ("protocol".to_string(), Value::Num(1.0)),
                    ("helperPid".to_string(), Value::Num(std::process::id() as f64)),
                    ("jobs".to_string(), Value::Arr(jobs)),
                ];
                #[cfg(unix)]
                {
                    fields.push(("landlockAbi".to_string(), Value::Num(term_helper::sandbox::effective_abi() as f64)));
                    fields.push(("pendingPermissions".to_string(), Value::Arr(registry.pending_list())));
                }
                if let Some(mode) = registry.platform().mode_str() {
                    fields.push(("linuxMode".to_string(), Value::Str(mode.to_string())));
                }
                if let Some(controllers) = registry.platform().controllers() {
                    fields.push((
                        "linuxControllers".to_string(),
                        Value::Arr(controllers.iter().map(|c| Value::Str(c.clone())).collect()),
                    ));
                }
                Ok(fields)
            }
            Request::Spawn { job_id, kind, argv, env, cwd, spool_path, cols, rows, box_spec } => {
                let fields = registry.spawn(SpawnSpec {
                    job_id,
                    kind,
                    argv,
                    env,
                    cwd,
                    spool_path,
                    cols,
                    rows,
                    box_spec,
                })?;
                Ok(obj_fields(fields))
            }
            Request::Write { job_id, data_b64, secret } => Ok(obj_fields(registry.write(&job_id, &data_b64, secret)?)),
            Request::RegisterMasks { job_id, values } => Ok(obj_fields(registry.register_masks(&job_id, &values)?)),
            Request::PermissionReply { permission_id, decision } => {
                #[cfg(unix)]
                {
                    let resolved = registry.permission_reply(&permission_id, decision);
                    Ok(vec![("resolved".to_string(), Value::Bool(resolved))])
                }
                #[cfg(not(unix))]
                {
                    let _ = (permission_id, decision);
                    Ok(vec![("resolved".to_string(), Value::Bool(false))])
                }
            }
            Request::Resize { job_id, cols, rows } => Ok(obj_fields(registry.resize(&job_id, cols, rows)?)),
            Request::Snapshot { job_id, max_bytes, from_offset } => {
                Ok(obj_fields(registry.snapshot(&job_id, max_bytes, from_offset)?))
            }
            Request::List => {
                let jobs: Vec<Value> = registry.list().iter().map(JobInfo::to_json).collect();
                Ok(vec![("jobs".to_string(), Value::Arr(jobs))])
            }
            Request::Stop { job_id, grace_ms } => Ok(obj_fields(registry.stop(&job_id, grace_ms)?)),
        }
    })();
    match result {
        Ok(extra) => protocol::reply_ok(id, extra),
        Err(e) => protocol::reply_err(id, &e),
    }
}

fn serve_connection(
    reader: Box<dyn Read + Send>,
    writer: Box<dyn Write + Send>,
    registry: Arc<Registry>,
    current_writer: SharedWriter,
    out_lines: LineSender,
) {
    *current_writer.lock().unwrap() = Some(writer);
    let mut lines = BufReader::new(reader).lines();
    while let Some(Ok(line)) = lines.next() {
        if line.trim().is_empty() {
            continue;
        }
        let reply = match protocol::parse(&line) {
            Ok(v) => match protocol::parse_request(&v) {
                Ok(parsed) => handle(&registry, parsed),
                Err(e) => protocol::reply_err(Value::Null, &e),
            },
            Err(e) => protocol::reply_err(Value::Null, &format!("bad JSON: {e}")),
        };
        let _ = out_lines.send(protocol::serialize(&reply));
    }
    *current_writer.lock().unwrap() = None;
}

/// Writer thread: drains the shared line channel to whoever is connected
/// now; lines produced while nobody is connected are dropped (see header).
fn spawn_writer_thread(rx: mpsc::Receiver<String>, current_writer: SharedWriter) {
    std::thread::spawn(move || {
        while let Ok(line) = rx.recv() {
            let mut slot = current_writer.lock().unwrap();
            if let Some(w) = slot.as_mut() {
                let _ = writeln!(w, "{line}");
                let _ = w.flush();
            }
        }
    });
}

#[cfg(unix)]
fn run_unix(socket_path: &Path, registry: Arc<Registry>, out_lines: LineSender, rx: mpsc::Receiver<String>) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixStream;

    if socket_path.exists() {
        match UnixStream::connect(socket_path) {
            Ok(_) => return Err(format!("socket {} is already served by a live helper", socket_path.display())),
            Err(_) => std::fs::remove_file(socket_path).map_err(|e| format!("remove stale socket: {e}"))?,
        }
    }
    let listener = std::os::unix::net::UnixListener::bind(socket_path)
        .map_err(|e| format!("bind {}: {e}", socket_path.display()))?;
    let _ = std::fs::set_permissions(socket_path, std::fs::Permissions::from_mode(0o600));

    let current_writer: SharedWriter = Arc::new(Mutex::new(None));
    spawn_writer_thread(rx, Arc::clone(&current_writer));

    for stream in listener.incoming() {
        match stream {
            Ok(stream) => {
                let reader = match stream.try_clone() {
                    Ok(r) => Box::new(r) as Box<dyn Read + Send>,
                    Err(_) => continue,
                };
                serve_connection(reader, Box::new(stream), Arc::clone(&registry), Arc::clone(&current_writer), out_lines.clone());
            }
            Err(_) => continue,
        }
    }
    Ok(())
}

#[cfg(windows)]
fn run_windows_pipe(pipe_name: &str, registry: Arc<Registry>, out_lines: LineSender, rx: mpsc::Receiver<String>) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::io::FromRawHandle;
    use windows_sys::Win32::Foundation::{CloseHandle, ERROR_PIPE_CONNECTED, HANDLE};
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, PIPE_READMODE_BYTE, PIPE_TYPE_BYTE,
        PIPE_UNLIMITED_INSTANCES, PIPE_WAIT,
    };
    // FILE_PIPE_ACCESS_DUPLEX (windows-sys puts it under Storage::FileSystem).
    const PIPE_ACCESS_DUPLEX: u32 = 0x0000_0003;

    let current_writer: SharedWriter = Arc::new(Mutex::new(None));
    spawn_writer_thread(rx, Arc::clone(&current_writer));

    let wide_name: Vec<u16> = std::ffi::OsString::from(pipe_name).encode_wide().chain(std::iter::once(0)).collect();
    loop {
        let handle: HANDLE = unsafe {
            CreateNamedPipeW(
                wide_name.as_ptr(),
                PIPE_ACCESS_DUPLEX,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                PIPE_UNLIMITED_INSTANCES,
                1 << 16,
                1 << 16,
                0,
                std::ptr::null_mut(),
            )
        };
        if handle.is_null() || handle == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
            return Err(format!("CreateNamedPipeW failed: {}", std::io::Error::last_os_error()));
        }
        let connected = unsafe { ConnectNamedPipe(handle, std::ptr::null_mut()) };
        let already_connected =
            std::io::Error::last_os_error().raw_os_error() == Some(ERROR_PIPE_CONNECTED as i32);
        if connected == 0 && !already_connected {
            let err = std::io::Error::last_os_error();
            unsafe {
                CloseHandle(handle);
            }
            return Err(format!("ConnectNamedPipe failed: {err}"));
        }
        // Full-duplex pipe: one File for writing (writer slot), a dup for reading.
        let writer_file = unsafe { std::fs::File::from_raw_handle(handle) };
        let reader_file = match writer_file.try_clone() {
            Ok(f) => f,
            Err(_) => {
                unsafe {
                    CloseHandle(handle);
                }
                continue;
            }
        };
        serve_connection(
            Box::new(reader_file),
            Box::new(writer_file),
            Arc::clone(&registry),
            Arc::clone(&current_writer),
            out_lines.clone(),
        );
        unsafe {
            DisconnectNamedPipe(handle);
            CloseHandle(handle);
        }
    }
}

fn main() {
    #[cfg(unix)]
    if std::env::args().nth(1).as_deref() == Some("connect") {
        std::process::exit(term_helper::gate::run_connect());
    }
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("term-helper: {e}");
            std::process::exit(2);
        }
    };
    if let Err(e) = std::fs::create_dir_all(&args.agent_dir) {
        eprintln!("term-helper: cannot create agent dir {}: {e}", args.agent_dir.display());
        std::process::exit(1);
    }
    // The helper must not outlive the app (design section 1.1).
    term_helper::proc::spawn_parent_watchdog(args.parent_pid.unwrap_or(0));

    let (out_lines, rx) = mpsc::channel::<String>();
    let registry = Arc::new(Registry::new(args.agent_dir.clone(), out_lines.clone()));
    let result = run(registry, &args, out_lines, rx);
    if let Err(e) = result {
        eprintln!("term-helper: {e}");
        std::process::exit(1);
    }
}

fn run(
    registry: Arc<Registry>,
    args: &Args,
    out_lines: LineSender,
    rx: mpsc::Receiver<String>,
) -> Result<(), String> {
    #[cfg(unix)]
    {
        let socket_path = match &args.socket {
            Some(s) => PathBuf::from(s),
            None => args.agent_dir.join("term-helper.sock"),
        };
        return run_unix(&socket_path, registry, out_lines, rx);
    }
    #[cfg(windows)]
    {
        let pipe = args.socket.clone().unwrap_or_else(|| r"\\.\pipe\runmyai-term-helper".to_string());
        return run_windows_pipe(&pipe, registry, out_lines, rx);
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (registry, args, out_lines, rx);
        Err("term-helper supports Linux and Windows only".to_string())
    }
}
