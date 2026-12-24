//! Run My AI terminal helper: owns the hidden terminals and background jobs.
//!
//! One client at a time (the harness), newline-delimited JSON both ways.
//! Events produced while no client is connected are dropped on purpose:
//! job truth is re-read with `list`/`snapshot` after a reconnect (design
//! section 1.2), so this process never buffers a stream for a dead client.
//! Replies and events share one writer thread and one channel, so lines to
//! the client are never interleaved byte-wise.

use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Mutex};

use term_helper::jobs::{Registry, SpawnSpec};
use term_helper::local::LocalListener;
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
            Request::Hello { .. } => {
                let jobs: Vec<Value> = registry.list().iter().map(JobInfo::to_json).collect();
                let mut fields = vec![
                    ("protocol".to_string(), Value::Num(1.0)),
                    ("helperPid".to_string(), Value::Num(std::process::id() as f64)),
                    ("jobs".to_string(), Value::Arr(jobs)),
                ];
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
            Request::Spawn { job_id, kind, argv, env, cwd, spool_path, cols, rows, tmp_dir, masks } => {
                let fields = registry.spawn(SpawnSpec {
                    job_id,
                    kind,
                    argv,
                    env,
                    cwd,
                    spool_path,
                    cols,
                    rows,
                    tmp_dir,
                    masks,
                })?;
                Ok(obj_fields(fields))
            }
            Request::Write { job_id, data_b64, secret } => Ok(obj_fields(registry.write(&job_id, &data_b64, secret)?)),
            Request::CloseStdin { job_id } => Ok(obj_fields(registry.close_stdin(&job_id)?)),
            Request::RegisterMasks { job_id, values } => Ok(obj_fields(registry.register_masks(&job_id, &values)?)),
            Request::ExtractTextReply { extract_id, text } => {
                Ok(vec![("resolved".to_string(), Value::Bool(registry.extract_reply(&extract_id, text)))])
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

/// Listens at [address] (a socket file, or a pipe name on Windows). One client is served at a time; the next one waits.
fn run(address: &Path, registry: Arc<Registry>, out_lines: LineSender, rx: mpsc::Receiver<String>) -> Result<(), String> {
    #[cfg(unix)]
    if address.exists() {
        match term_helper::local::LocalStream::connect(address) {
            Ok(_) => return Err(format!("socket {} is already served by a live helper", address.display())),
            Err(_) => std::fs::remove_file(address).map_err(|e| format!("remove stale socket: {e}"))?,
        }
    }
    let listener = LocalListener::bind(address).map_err(|e| format!("bind {}: {e}", address.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(address, std::fs::Permissions::from_mode(0o600));
    }

    let current_writer: SharedWriter = Arc::new(Mutex::new(None));
    spawn_writer_thread(rx, Arc::clone(&current_writer));

    loop {
        let Ok((stream, _)) = listener.accept() else {
            std::thread::sleep(std::time::Duration::from_millis(50));
            continue;
        };
        let Ok(reader) = stream.try_clone() else { continue };
        serve_connection(Box::new(reader), Box::new(stream), Arc::clone(&registry), Arc::clone(&current_writer), out_lines.clone());
    }
}

fn main() {
    // ripgrep --pre runs this with a file for a command's search; it must stay silent and
    // exit 0 whatever happens (see extract.rs).
    if std::env::args_os().len() == 2 && std::env::var_os(term_helper::extract::SOCKET_ENV).is_some() {
        let file = std::env::args_os().nth(1).unwrap_or_default();
        std::process::exit(term_helper::extract::run_extract_text_cli(Path::new(&file)));
    }
    #[cfg(windows)]
    if std::env::args_os().nth(1).is_some_and(|a| a == "unpack-7z") {
        let paths: Vec<PathBuf> = std::env::args_os().skip(2).map(PathBuf::from).collect();
        let [archive, folder] = paths.as_slice() else {
            eprintln!("term-helper: unpack-7z <archive> <folder>");
            std::process::exit(2);
        };
        if let Err(e) = term_helper::unpack::unpack_7z(archive, folder) {
            eprintln!("{e}");
            std::process::exit(1);
        }
        return;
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
    let (out_lines, rx) = mpsc::channel::<String>();
    let registry = Arc::new(Registry::new(args.agent_dir.clone(), out_lines.clone()));
    // The helper must not outlive the app (design section 1.1), and neither may anything the AI started: when the
    // app ends (closed, or crashed) every job's programs are stopped first.
    let on_gone: Arc<dyn Fn() + Send + Sync> = {
        let registry = registry.clone();
        Arc::new(move || registry.stop_everything())
    };
    #[cfg(unix)]
    term_helper::proc::on_terminate(on_gone.clone());
    term_helper::proc::spawn_parent_watchdog(args.parent_pid.unwrap_or(0), on_gone);
    let address = args.socket.map_or_else(|| term_helper::local::address(&args.agent_dir, "term-helper"), PathBuf::from);
    if let Err(e) = run(&address, registry, out_lines, rx) {
        eprintln!("term-helper: {e}");
        std::process::exit(1);
    }
}
