//! Job registry: one entry per spawned command, its PTY pair, reader and
//! waiter threads, spool file, and the shared state the platform detectors
//! (proc.rs/detect.rs) read. The helper knows jobs by jobId only.

use portable_pty::{CommandBuilder, MasterPty, PtySize, PtySystem};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::protocol::{b64_decode, b64_encode, serialize, ExitInfo, JobInfo, Value};
use crate::spool::Spool;

pub const KIND_COMMAND: &str = "command";
pub const KIND_USER: &str = "user";
pub const KIND_TERMINAL: &str = "terminal";
/// A program on real pipes (stdin/stdout/stderr), for stdio protocols (MCP) where a PTY's
/// echo, line translation and stderr merge would corrupt the stream. Same spool and
/// stop machinery as the PTY kinds; stdout is the spooled/evented stream, stderr events
/// carry `stream: "stderr"`, and `close_stdin` gives the program its EOF.
pub const KIND_PIPE: &str = "pipe";

/// State shared between the reader/waiter threads and the detectors.
pub struct JobShared {
    pub exited: Mutex<Option<ExitInfo>>,
    pub last_output_at: Mutex<Instant>,
    /// Last bytes of output (ring, newest at the end) for the detectors.
    pub tail: Mutex<Vec<u8>>,
    pub listening_ports: Mutex<Vec<u16>>,
    /// Set when the reader thread reached EOF (all output spooled/sent).
    pub reader_done: Mutex<bool>,
    /// Set when a detector has fired for the current quiet stretch.
    pub waiting_fired: Mutex<bool>,
    pub quiet_fired: Mutex<bool>,
    pub echo_on: Mutex<bool>,
    /// Census fallback (Linux): (pid, /proc start time) snapshots taken
    /// while the job runs, so self-detaching descendants are still found
    /// at stop time. Empty in cgroup mode.
    pub census_pids: Mutex<Vec<(u32, u64)>>,
    /// Wall-clock time of the last output (epoch ms), for snapshots/takeover.
    pub last_output_at_ms: Mutex<i64>,
    /// CPU use over the last minute (percent of one core), updated by the
    /// detector; snapshots report it so the registry's quiet reminders can
    /// quote it without asking the helper again.
    pub cpu_percent: Mutex<f64>,
    /// Bytes read from and written to disk over the last minute.
    pub disk_bytes: Mutex<u64>,
}

impl JobShared {
    fn new() -> Self {
        JobShared {
            exited: Mutex::new(None),
            last_output_at: Mutex::new(Instant::now()),
            tail: Mutex::new(Vec::new()),
            listening_ports: Mutex::new(Vec::new()),
            reader_done: Mutex::new(false),
            waiting_fired: Mutex::new(false),
            quiet_fired: Mutex::new(false),
            echo_on: Mutex::new(true),
            census_pids: Mutex::new(Vec::new()),
            last_output_at_ms: Mutex::new(now_ms()),
            cpu_percent: Mutex::new(0.0),
            disk_bytes: Mutex::new(0),
        }
    }

    pub fn note_output(&self, chunk: &[u8]) {
        *self.last_output_at.lock().unwrap() = Instant::now();
        *self.last_output_at_ms.lock().unwrap() = now_ms();
        let mut tail = self.tail.lock().unwrap();
        tail.extend_from_slice(chunk);
        const KEEP: usize = 8192;
        if tail.len() > KEEP {
            let drop = tail.len() - KEEP;
            tail.drain(..drop);
        }
        *self.waiting_fired.lock().unwrap() = false;
        *self.quiet_fired.lock().unwrap() = false;
    }

    pub fn tail_text(&self) -> String {
        let tail = self.tail.lock().unwrap();
        String::from_utf8_lossy(&tail).into_owned()
    }
}

/// What a masked value is replaced with in output (design §15).
pub const MASK_REPLACEMENT: &[u8] = b"[hidden]";

/// One job's mask registry: exact byte values replaced in its output before
/// the spool and before any `output` event (design §7: every mode, Full too).
pub struct MaskRegistry {
    values: Vec<Vec<u8>>,
}

impl MaskRegistry {
    pub fn new() -> Self {
        MaskRegistry { values: Vec::new() }
    }

    pub fn register(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        let mut variants: Vec<Vec<u8>> = vec![bytes.to_vec()];
        // A value printed to a terminal arrives with \n translated to \r\n
        // (and the printing tool may add its own newline), so the exact
        // stored bytes may never appear verbatim in the output. Also
        // register the value without a trailing CRLF/LF/CR.
        let stripped = if bytes.ends_with(b"\r\n") {
            &bytes[..bytes.len() - 2]
        } else if bytes.ends_with(b"\n") || bytes.ends_with(b"\r") {
            &bytes[..bytes.len() - 1]
        } else {
            bytes
        };
        if !stripped.is_empty() && stripped != bytes {
            variants.push(stripped.to_vec());
        }
        for v in variants {
            if !self.values.iter().any(|x| *x == v) {
                self.values.push(v);
            }
        }
        self.values.sort_by(|a, b| b.len().cmp(&a.len()));
    }

    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || needle.len() > haystack.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

/// Streaming masking over one job's output: bytes are held back only while
/// they could still be the start of a value arriving in a later read (a
/// suffix that is a proper prefix of some registered value); everything
/// before that point is emitted, with full matches replaced longest-first
/// at the earliest start.
#[derive(Default)]
pub struct Masker {
    pending: Vec<u8>,
}

impl Masker {
    pub fn feed(&mut self, chunk: &[u8], values: &[Vec<u8>]) -> Vec<u8> {
        if values.is_empty() {
            return chunk.to_vec();
        }
        self.pending.extend_from_slice(chunk);
        self.process(false, values)
    }

    /// End of stream: complete matches and the proven-safe prefix
    /// are emitted; a held tail that could still be the start of a
    /// value is dropped, never emitted (a split secret must not
    /// reach the spool in pieces).
    pub fn finish(&mut self, values: &[Vec<u8>]) -> Vec<u8> {
        if values.is_empty() {
            return std::mem::take(&mut self.pending);
        }
        let out = self.process(false, values);
        self.pending.clear();
        out
    }

    fn process(&mut self, flush: bool, values: &[Vec<u8>]) -> Vec<u8> {
        let mut out = Vec::new();
        loop {
            if self.pending.is_empty() {
                break;
            }
            let mut best: Option<(usize, usize)> = None;
            for v in values {
                if let Some(pos) = find_subslice(&self.pending, v) {
                    let better = match best {
                        None => true,
                        Some((bp, bl)) => pos < bp || (pos == bp && v.len() > bl),
                    };
                    if better {
                        best = Some((pos, v.len()));
                    }
                }
            }
            let partial = if flush {
                self.pending.len()
            } else {
                (0..self.pending.len())
                    .find(|&i| {
                        let suffix = &self.pending[i..];
                        values.iter().any(|v| v.len() > suffix.len() && v.starts_with(suffix))
                    })
                    .unwrap_or(self.pending.len())
            };
            match best {
                Some((pos, len)) if pos < partial => {
                    out.extend_from_slice(&self.pending[..pos]);
                    out.extend_from_slice(MASK_REPLACEMENT);
                    self.pending.drain(..pos + len);
                }
                _ => {
                    out.extend_from_slice(&self.pending[..partial]);
                    self.pending.drain(..partial);
                    break;
                }
            }
        }
        out
    }
}

pub struct Job {
    pub job_id: String,
    pub kind: String,
    pub pid: u32,
    #[cfg(unix)]
    pub session_id: u32,
    pub started_at_ms: i64,
    pub started: Instant,
    /// None for pipe jobs (no PTY).
    pub master: Option<Arc<Mutex<Box<dyn MasterPty>>>>,
    /// None after `close_stdin` took it (pipe jobs): writes then fail with "stdin is closed".
    writer: Mutex<Option<Box<dyn Write + Send>>>,
    pub spool: Arc<Mutex<Spool>>,
    seq: AtomicU64,
    pub shared: Arc<JobShared>,
    pub masks: Arc<Mutex<MaskRegistry>>,
    /// Stop flag for this job's extract-text listener; set when the job ends.
    pub extract_stop: Option<Arc<std::sync::atomic::AtomicBool>>,
    /// Linux cgroup mode: this job's cgroup directory.
    pub cgroup_path: Option<PathBuf>,
    #[cfg(windows)]
    pub job_object: Option<crate::proc::JobObject>,
    /// What the console sends, as text (the app's Terminal tab draws the console's own codes).
    #[cfg(windows)]
    console: Option<Mutex<crate::console::ConsoleText>>,
}

impl Job {
    /// Newer Windows consoles ask their terminal what it is and hold everything back until it answers (or 3 s went by).
    #[cfg(windows)]
    fn answer_console(&self, output: &[u8]) {
        let asked = |code: &[u8]| output.windows(code.len()).any(|w| w == code);
        let mut answer = Vec::new();
        if asked(b"\x1b[c") {
            answer.extend_from_slice(b"\x1b[?1;0c");
        }
        if asked(b"\x1b[6n") {
            answer.extend_from_slice(b"\x1b[1;1R");
        }
        if !answer.is_empty() {
            if let Some(w) = self.writer.lock().unwrap().as_mut() {
                let _ = w.write_all(&answer);
            }
        }
    }

    pub fn info(&self) -> JobInfo {
        JobInfo {
            job_id: self.job_id.clone(),
            kind: self.kind.clone(),
            pid: self.pid,
            #[cfg(unix)]
            session_id: Some(self.session_id),
            #[cfg(not(unix))]
            session_id: None,
            cgroup_path: self.cgroup_path.as_ref().map(|p| p.to_string_lossy().into_owned()),
            started_at_ms: self.started_at_ms,
            exit: self.shared.exited.lock().unwrap().clone(),
            spool_size: self.spool.lock().unwrap().size(),
            listening_ports: self.shared.listening_ports.lock().unwrap().clone(),
            last_output_at_ms: *self.shared.last_output_at_ms.lock().unwrap(),
            cpu_percent: *self.shared.cpu_percent.lock().unwrap(),
            disk_bytes: *self.shared.disk_bytes.lock().unwrap(),
            waiting: *self.shared.waiting_fired.lock().unwrap()
                || !*self.shared.echo_on.lock().unwrap(),
        }
    }
}

pub struct SpawnSpec {
    pub job_id: String,
    pub kind: String,
    pub argv: Vec<String>,
    pub env: Vec<(String, String)>,
    pub cwd: String,
    pub spool_path: String,
    pub cols: u16,
    pub rows: u16,
    /// The job's own temporary folder (model commands): TMPDIR and the PDF / Word text search live there.
    pub tmp_dir: Option<String>,
    /// Secret values (e.g. $NAME fills) masked from the first output byte:
    /// registered before the process starts, so they never reach the spool.
    pub masks: Vec<String>,
}

pub struct Registry {
    jobs: Mutex<HashMap<String, Arc<Job>>>,
    agent_dir: PathBuf,
    events: mpsc::Sender<String>,
    system: Mutex<Box<dyn PtySystem + Send>>,
    platform: Arc<crate::proc::Platform>,
    extract_pending: Arc<crate::extract::ExtractPending>,
}

fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// /proc start time (field 22) of [pid] on Linux, 0 where unavailable.
/// True when no process of this job remains anywhere: cgroup empty
/// (or session empty in census mode) and every census-recorded
/// descendant gone.
pub fn job_fully_gone(platform: &crate::proc::Platform, job: &Job) -> bool {
    if !platform.members(job).is_empty() {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        let recorded = job.shared.census_pids.lock().unwrap().clone();
        for (pid, start) in recorded {
            if start != 0 && read_start_time(pid) == start {
                return false;
            }
        }
    }
    true
}

pub fn read_start_time(pid: u32) -> u64 {
    #[cfg(target_os = "linux")]
    {
        if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            if let Some(close) = stat.rfind(')') {
                let rest: Vec<&str> = stat[close + 2..].split(' ').collect();
                // An ended process not collected yet (a zombie: a detached program re-parented to the helper as its
                // subreaper) runs nothing: it counts as gone.
                if matches!(rest.first(), Some(&"Z") | Some(&"X")) {
                    return 0;
                }
                // rest[0] is field 3 (state); field 22 (starttime) is rest[19].
                if let Some(v) = rest.get(19).and_then(|s| s.parse::<u64>().ok()) {
                    return v;
                }
            }
        }
        0
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = pid;
        0
    }
}

impl Registry {
    pub fn new(agent_dir: PathBuf, events: mpsc::Sender<String>) -> Registry {
        Registry {
            jobs: Mutex::new(HashMap::new()),
            agent_dir,
            events,
            system: Mutex::new(portable_pty::native_pty_system()),
            platform: Arc::new(crate::proc::Platform::new()),
            extract_pending: Arc::new(crate::extract::ExtractPending::new()),
        }
    }

    /// Answer a pending extract-text ask from a job's rg
    /// preprocessor. True when the id was known.
    pub fn extract_reply(&self, extract_id: &str, text: Option<String>) -> bool {
        self.extract_pending.reply(extract_id, text)
    }

    pub fn platform(&self) -> Arc<crate::proc::Platform> {
        Arc::clone(&self.platform)
    }

    /// Event sink for threads this registry spawns (readers, detectors).
    pub fn events_sender(&self) -> mpsc::Sender<String> {
        self.events.clone()
    }

    fn record_line(&self, value: Value) {
        // Append-only liveness record (design section 2): the app reads it
        // only when this helper is gone and jobs may remain.
        let path = self.agent_dir.join("term-jobs.json");
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
            let _ = writeln!(f, "{}", serialize(&value));
        }
    }

    pub fn spawn(&self, spec: SpawnSpec) -> Result<Value, String> {
        if spec.argv.is_empty() {
            return Err("spawn argv is empty".to_string());
        }
        if !matches!(spec.kind.as_str(), KIND_COMMAND | KIND_USER | KIND_TERMINAL | KIND_PIPE) {
            return Err(format!("unknown job kind {:?}", spec.kind));
        }
        let pipe_kind = spec.kind == KIND_PIPE;
        {
            let jobs = self.jobs.lock().unwrap();
            if jobs.contains_key(&spec.job_id) {
                return Err(format!("job {:?} already exists", spec.job_id));
            }
        }

        let cols = if spec.cols == 0 { 80 } else { spec.cols };
        let rows = if spec.rows == 0 { 24 } else { spec.rows };
        let pair = if pipe_kind {
            None
        } else {
            Some(
                self.system
                    .lock()
                    .unwrap()
                    .openpty(PtySize { rows, cols, pixel_width: 0, pixel_height: 0 })
                    .map_err(|e| format!("openpty failed: {e}"))?,
            )
        };

        let mut builder = CommandBuilder::new(&spec.argv[0]);
        for arg in &spec.argv[1..] {
            builder.arg(arg);
        }
        builder.cwd(&spec.cwd);
        // Hidden-terminal environment (design section 9): pagers off, sane
        // TERM. Harness-supplied env wins over these defaults.
        let mut child_env: Vec<(String, String)> = vec![
            ("TERM".to_string(), "xterm-256color".to_string()),
            ("PAGER".to_string(), "cat".to_string()),
            ("GIT_PAGER".to_string(), "cat".to_string()),
        ];
        child_env.extend(spec.env.iter().cloned());

        let shared_early = Arc::new(JobShared::new());
        let masks_early = Arc::new(Mutex::new(MaskRegistry::new()));
        // Spawn-time masks land before the fork: no output byte of this job
        // is ever spooled or emitted unmasked.
        for value in &spec.masks {
            masks_early.lock().unwrap().register(value.as_bytes());
        }
        let mut extract_stop: Option<Arc<std::sync::atomic::AtomicBool>> = None;
        // A model command's own temporary folder: TMPDIR, and rg's PDF / Word search (its --pre wrapper and
        // the extract listener). The harness's or the user's own settings win.
        if let Some(tmp) = spec.tmp_dir.as_deref().map(Path::new) {
            let _ = std::fs::create_dir_all(tmp);
            if !spec.env.iter().any(|(k, _)| k == "TMPDIR") {
                // (Windows' own programs go by TEMP and TMP)
                for name in if cfg!(windows) { &["TMPDIR", "TEMP", "TMP"][..] } else { &["TMPDIR"] } {
                    child_env.push((name.to_string(), tmp.to_string_lossy().into_owned()));
                }
            }
            if !spec.env.iter().any(|(k, _)| k == crate::extract::SOCKET_ENV) {
                if let Some((sock, stop)) = crate::extract::serve_job_extract(
                    tmp,
                    &spec.job_id,
                    self.events.clone(),
                    Arc::clone(&self.extract_pending),
                    &self.agent_dir.join("jobs").join("extract"),
                ) {
                    extract_stop = Some(stop);
                    child_env.push((crate::extract::SOCKET_ENV.to_string(), sock.to_string_lossy().into_owned()));
                }
            }
            if !spec.env.iter().any(|(k, _)| k == "RIPGREP_CONFIG_PATH") {
                if let Some(config) = crate::extract::install_ripgrep_config(tmp) {
                    child_env.push(("RIPGREP_CONFIG_PATH".to_string(), config.to_string_lossy().into_owned()));
                }
            }
        }

        // Platform spawn preparation (design section 8): in Linux cgroup
        // mode the job cgroup is created now and the leader moves into it
        // from the vendored pre-exec hook, before its first instruction.
        let prep_procs = self.platform.prepare_spawn(&spec.job_id);
        let cgroup_path = prep_procs.as_ref().and_then(|p| p.parent().map(|p| p.to_path_buf()));

        // Windows: the job's Job Object, which holds every program it starts.
        #[cfg(windows)]
        let job_object = crate::proc::JobObject::new().map_err(|e| format!("job object failed: {e}"))?;

        let mut spawn_child: Option<Box<dyn portable_pty::Child + Send + Sync>> = None;
        // Pipe-kind pieces (std Command).
        let mut proc_child: Option<std::process::Child> = None;
        let mut pipe_readers: Vec<(bool, Box<dyn std::io::Read + Send>)> = Vec::new();
        let mut pipe_writer: Option<Box<dyn Write + Send>> = None;
        if pipe_kind {
            let mut cmd = std::process::Command::new(&spec.argv[0]);
            cmd.args(&spec.argv[1..])
                .current_dir(&spec.cwd)
                // A pipe job's environment is exactly the spec's (already scrubbed by the
                // harness): the helper's own environment must not leak into the program.
                .env_clear()
                .envs(child_env.iter().cloned())
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped());
            #[cfg(unix)]
            if let Some(procs) = &prep_procs {
                let procs = procs.clone();
                use std::os::unix::process::CommandExt;
                unsafe {
                    cmd.pre_exec(move || {
                        std::fs::write(&procs, format!("{}\n", std::process::id()))
                            .map_err(|e| std::io::Error::new(e.kind(), "cgroup move failed"))
                    });
                }
            }
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                cmd.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
            }
            let mut child = cmd.spawn().map_err(|e| format!("spawn failed: {e}"))?;
            #[cfg(windows)]
            if let Err(e) = job_object.assign(std::os::windows::io::AsRawHandle::as_raw_handle(&child)) {
                let _ = child.kill();
                return Err(format!("job object failed: {e}"));
            }
            pipe_writer = Some(Box::new(child.stdin.take().ok_or("pipe stdin missing")?));
            if let Some(out) = child.stdout.take() {
                pipe_readers.push((false, Box::new(out)));
            }
            if let Some(err) = child.stderr.take() {
                pipe_readers.push((true, Box::new(err)));
            }
            proc_child = Some(child);
        } else {
            for (k, v) in &child_env {
                builder.env(k, v);
            }
            #[cfg(windows)]
            builder.set_job_object(job_object.raw());
            #[cfg(unix)]
            if let Some(procs) = &prep_procs {
                let procs = procs.clone();
                builder.set_pre_exec_hook(move || {
                    std::fs::write(&procs, format!("{}\n", std::process::id()))
                });
            }
            match pair.as_ref().expect("pty pair for a non-pipe job").slave.spawn_command(builder) {
                Ok(c) => spawn_child = Some(c),
                Err(e) => return Err(format!("spawn failed: {e}")),
            }
        }
        let pid = if let Some(c) = &spawn_child {
            c.process_id().unwrap_or(0)
        } else if let Some(c) = &proc_child {
            c.id()
        } else {
            0
        };
        #[cfg(windows)]
        if let Some(h) = {
            use std::os::windows::io::AsRawHandle;
            spawn_child
                .as_ref()
                .and_then(|c| c.as_raw_handle())
                .or_else(|| proc_child.as_ref().map(|c| c.as_raw_handle()))
        } {
            crate::proc::apply_priority_windows(h);
        }
        #[cfg(not(windows))]
        self.platform.apply_priority(pid);

        let spool = Spool::create(Path::new(&spec.spool_path))
            .map_err(|e| format!("spool create failed: {e}"))?;
        let (master, writer): (Option<Arc<Mutex<Box<dyn MasterPty>>>>, Box<dyn Write + Send>) = if pipe_kind {
            (None, pipe_writer.ok_or("pipe spawn produced no stdin")?)
        } else {
            let pty_pair = pair.expect("pty pair for a non-pipe job");
            let w = pty_pair
                .master
                .take_writer()
                .map_err(|e| format!("take_writer failed: {e}"))?;
            (Some(Arc::new(Mutex::new(pty_pair.master))), w)
        };
        let started = Instant::now();
        let job = Arc::new(Job {
            job_id: spec.job_id.clone(),
            kind: spec.kind.clone(),
            pid,
            #[cfg(unix)]
            session_id: pid,
            started_at_ms: now_ms(),
            started,
            master,
            writer: Mutex::new(Some(writer)),
            spool: Arc::new(Mutex::new(spool)),
            seq: AtomicU64::new(0),
            shared: Arc::clone(&shared_early),
            masks: masks_early,
            extract_stop,
            cgroup_path,
            #[cfg(windows)]
            job_object: Some(job_object),
            #[cfg(windows)]
            console: (!pipe_kind && spec.kind != KIND_TERMINAL)
                .then(|| Mutex::new(crate::console::ConsoleText::new(rows, cols))),
        });
        self.jobs.lock().unwrap().insert(spec.job_id.clone(), Arc::clone(&job));

        let mut record = vec![
            ("jobId".to_string(), Value::Str(spec.job_id.clone())),
            ("pid".to_string(), Value::Num(f64::from(pid))),
            ("startTime".to_string(), Value::Num(read_start_time(pid) as f64)),
        ];
        #[cfg(unix)]
        record.push(("sessionId".to_string(), Value::Num(f64::from(pid))));
        if let Some(dir) = &job.cgroup_path {
            record.push(("cgroupPath".to_string(), Value::Str(dir.to_string_lossy().into_owned())));
        }
        self.record_line(Value::Obj(record));

        // Detectors (waiting input, echo, listening, quiet; census ticks in
        // fallback mode) run for the job's whole life.
        crate::detect::start(
            Arc::clone(&job),
            Arc::clone(&self.platform),
            self.events.clone(),
        );

        // Reader thread: spool first, then the live output event. Pipe jobs pump stdout and
        // stderr as tagged chunks: stdout spools and events as before; stderr only events
        // (tagged `stream: "stderr"`, never spooled, never fed to the detectors).
        {
            let job = Arc::clone(&job);
            let events = self.events.clone();
            let (chunks_tx, chunks_rx) = mpsc::channel::<(bool, Vec<u8>)>();
            let mut pumps: Vec<(bool, Box<dyn std::io::Read + Send>)> = Vec::new();
            if pipe_kind {
                pumps.append(&mut pipe_readers);
            } else {
                let reader = job
                    .master
                    .as_ref()
                    .expect("pty master for a non-pipe job")
                    .lock()
                    .unwrap()
                    .try_clone_reader()
                    .map_err(|e| format!("try_clone_reader failed: {e}"))?;
                pumps.push((false, reader));
            }
            // Forwarder threads do the blocking reads; the reader thread below waits with a
            // timeout so a held-back mask tail flushes after a short quiet time (a prompt that
            // ends on a mask prefix must reach the spool, the events and the detectors while
            // the program is still waiting for its answer).
            for (is_stderr, mut reader) in pumps {
                let tx = chunks_tx.clone();
                #[cfg(windows)]
                let pumped = Arc::clone(&job);
                std::thread::Builder::new()
                    .name(format!("job-pump-{}-{}", spec.job_id, is_stderr))
                    .spawn(move || {
                        let mut buf = [0u8; 8192];
                        loop {
                            match reader.read(&mut buf) {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    let bytes = buf[..n].to_vec();
                                    // (the app's Terminal tab answers for itself)
                                    #[cfg(windows)]
                                    let bytes = match &pumped.console {
                                        Some(console) => {
                                            pumped.answer_console(&bytes);
                                            console.lock().unwrap().feed(&bytes)
                                        }
                                        None => bytes,
                                    };
                                    if !bytes.is_empty() && tx.send((is_stderr, bytes)).is_err() {
                                        break;
                                    }
                                }
                            }
                        }
                    })
                    .map_err(|e| format!("reader pump thread spawn failed: {e}"))?;
            }
            drop(chunks_tx);
            std::thread::Builder::new()
                .name(format!("job-reader-{}", spec.job_id))
                .spawn(move || {
                    // Masking (design §7) runs here, before the spool and before output events:
                    // a registered value never leaves the helper in either. One masker per
                    // stream, so a held tail on one never delays the other.
                    let mut out_masker = Masker::default();
                    let mut err_masker = Masker::default();
                    let emit = |is_stderr: bool, bytes: &[u8]| {
                        if bytes.is_empty() {
                            return;
                        }
                        // The output's number is taken under the spool lock with its write, so a snapshot
                        // (same lock) knows exactly which numbered outputs its bytes hold.
                        let seq = if !is_stderr {
                            let mut spool = job.spool.lock().unwrap();
                            let _ = spool.append(bytes);
                            job.shared.note_output(bytes);
                            job.seq.fetch_add(1, Ordering::SeqCst) + 1
                        } else {
                            job.seq.fetch_add(1, Ordering::SeqCst) + 1
                        };
                        let mut fields = vec![
                            ("type".to_string(), Value::Str("output".to_string())),
                            ("jobId".to_string(), Value::Str(job.job_id.clone())),
                            ("seq".to_string(), Value::Num(seq as f64)),
                            ("dataB64".to_string(), Value::Str(b64_encode(bytes))),
                        ];
                        if is_stderr {
                            fields.push(("stream".to_string(), Value::Str("stderr".to_string())));
                        }
                        let _ = events.send(serialize(&Value::Obj(fields)));
                    };
                    loop {
                        match chunks_rx.recv_timeout(std::time::Duration::from_millis(100)) {
                            Ok((is_stderr, chunk)) => {
                                let emitted = {
                                    let reg = job.masks.lock().unwrap();
                                    if is_stderr {
                                        err_masker.feed(&chunk, &reg.values)
                                    } else {
                                        out_masker.feed(&chunk, &reg.values)
                                    }
                                };
                                emit(is_stderr, &emitted);
                            }
                            Err(mpsc::RecvTimeoutError::Timeout) => {
                                // Quiet for 100 ms: pipe jobs flush the held tails as-is
                                // (complete masks inside them are still replaced); PTY jobs
                                // keep holding (flushing would emit a split secret's first
                                // piece on a pause).
                                if pipe_kind {
                                let (out_tail, err_tail) = {
                                    let reg = job.masks.lock().unwrap();
                                    (out_masker.finish(&reg.values), err_masker.finish(&reg.values))
                                };
                                emit(false, &out_tail);
                                emit(true, &err_tail);
                                }
                            }
                            Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        }
                    }
                    let (out_tail, err_tail) = {
                        let reg = job.masks.lock().unwrap();
                        (out_masker.finish(&reg.values), err_masker.finish(&reg.values))
                    };
                    emit(false, &out_tail);
                    emit(true, &err_tail);
                    // Done only after the LAST bytes were masked, spooled and sent: the waiter holds the exit
                    // event until then, so the exit never overtakes the final output.
                    *job.shared.reader_done.lock().unwrap() = true;
                })
                .map_err(|e| format!("reader thread spawn failed: {e}"))?;
        }

        // Waiter thread: one exit event, then the job stays in the registry
        // (snapshot/list must still answer for it after a harness restart).
        {
            let job = Arc::clone(&job);
            let events = self.events.clone();
            let agent_dir = self.agent_dir.clone();
            let platform = Arc::clone(&self.platform);
            std::thread::Builder::new()
                .name(format!("job-waiter-{}", spec.job_id))
                .spawn(move || {
                    let (code, signal) = if let Some(c) = &mut proc_child {
                        match c.wait() {
                            Ok(status) => {
                                #[cfg(unix)]
                                {
                                    use std::os::unix::process::ExitStatusExt;
                                    match status.signal() {
                                        Some(sig) => (None, Some(sig.to_string())),
                                        None => (status.code().map(i64::from), None),
                                    }
                                }
                                #[cfg(not(unix))]
                                {
                                    (status.code().map(i64::from), None)
                                }
                            }
                            Err(_) => (None, Some("unknown".to_string())),
                        }
                    } else {
                        match &mut spawn_child {
                        Some(c) => match c.wait() {
                            Ok(status) => match status.signal() {
                                Some(sig) => (None, Some(sig.to_string())),
                                None => (Some(i64::from(status.exit_code())), None),
                            },
                            Err(_) => (None, Some("unknown".to_string())),
                        },
                        None => (None, Some("unknown".to_string())),
                        }
                    };
                    let info = ExitInfo {
                        code,
                        signal: signal.clone(),
                        duration_ms: job.started.elapsed().as_millis() as u64,
                    };
                    *job.shared.exited.lock().unwrap() = Some(info.clone());
                    // Liveness record: ended line.
                    if let Ok(mut f) =
                        std::fs::OpenOptions::new().create(true).append(true).open(agent_dir.join("term-jobs.json"))
                    {
                        let line = serialize(&Value::Obj(vec![
                            ("jobId".to_string(), Value::Str(job.job_id.clone())),
                            ("ended".to_string(), Value::Bool(true)),
                        ]));
                        let _ = writeln!(f, "{line}");
                    }
                    platform.cleanup(&job);
                    // Nothing left in the terminal: closing it brings the last output (Windows keeps it open).
                    #[cfg(windows)]
                    let left = {
                        let gone_by = Instant::now() + Duration::from_millis(250);
                        while platform.any_alive(&job) && Instant::now() < gone_by {
                            std::thread::sleep(Duration::from_millis(5));
                        }
                        let left = platform.any_alive(&job);
                        if let (false, Some(master)) = (left, &job.master) {
                            master.lock().unwrap().close();
                        }
                        left
                    };
                    #[cfg(not(windows))]
                    let left = true;
                    if let Some(stop) = &job.extract_stop {
                        stop.store(true, std::sync::atomic::Ordering::SeqCst);
                    }
                    let mut fields = vec![
                        ("type".to_string(), Value::Str("exit".to_string())),
                        ("jobId".to_string(), Value::Str(job.job_id.clone())),
                        ("durationMs".to_string(), Value::Num(info.duration_ms as f64)),
                    ];
                    if let Some(c) = info.code {
                        fields.push(("code".to_string(), Value::Num(c as f64)));
                    }
                    if let Some(s) = &info.signal {
                        fields.push(("signal".to_string(), Value::Str(s.clone())));
                    }
                    // The exit event must not overtake the final output
                    // chunks: give the reader a bounded moment to drain
                    // (descendants holding the PTY open past the bound
                    // still get their exit reported).
                    let drain_start = Instant::now();
                    while !*job.shared.reader_done.lock().unwrap()
                        && drain_start.elapsed() < Duration::from_millis(if left { 250 } else { 5000 })
                    {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    let _ = events.send(serialize(&Value::Obj(fields)));
                    #[cfg(windows)]
                    if let (true, Some(master)) = (left, &job.master) {
                        while platform.any_alive(&job) {
                            std::thread::sleep(Duration::from_millis(250));
                        }
                        master.lock().unwrap().close();
                    }
                })
                .map_err(|e| format!("waiter thread spawn failed: {e}"))?;
        }

        #[allow(unused_mut)] // sessionId is pushed on Unix only
        let mut fields = vec![("pid".to_string(), Value::Num(f64::from(pid)))];
        #[cfg(unix)]
        fields.push(("sessionId".to_string(), Value::Num(f64::from(pid))));
        Ok(Value::Obj(fields))
    }

    fn job(&self, job_id: &str) -> Result<Arc<Job>, String> {
        self.jobs
            .lock()
            .unwrap()
            .get(job_id)
            .cloned()
            .ok_or_else(|| format!("unknown job {job_id:?}"))
    }

    pub fn write(&self, job_id: &str, data_b64: &str, secret: bool) -> Result<Value, String> {
        let job = self.job(job_id)?;
        if job.shared.exited.lock().unwrap().is_some() {
            return Err(format!("job {job_id:?} has already exited"));
        }
        let bytes = b64_decode(data_b64)?;
        if secret {
            // A secret write registers its value for masking before it reaches the PTY
            // (design §7), so neither the echo nor any later output carries it. The
            // line-ending-trimmed form is registered too: terminals echo the value
            // without the trailing CR/LF the fill appends.
            let mut reg = job.masks.lock().unwrap();
            reg.register(&bytes);
            let trimmed: &[u8] = {
                let mut b = bytes.as_slice();
                while matches!(b.last(), Some(b'\n' | b'\r')) {
                    b = &b[..b.len() - 1];
                }
                b
            };
            if trimmed != bytes.as_slice() {
                reg.register(trimmed);
            }
        }
        // The console's Enter key is \r; a line end alone is not taken as one.
        #[cfg(windows)]
        let bytes = match job.console {
            Some(_) => {
                let mut keys: Vec<u8> = Vec::with_capacity(bytes.len());
                for b in bytes {
                    match b {
                        b'\n' if keys.last() == Some(&b'\r') => {}
                        b'\n' => keys.push(b'\r'),
                        b => keys.push(b),
                    }
                }
                keys
            }
            None => bytes,
        };
        let mut writer = job.writer.lock().unwrap();
        let writer = writer.as_mut().ok_or("stdin is closed")?;
        writer.write_all(&bytes).map_err(|e| format!("write failed: {e}"))?;
        writer.flush().ok();
        Ok(Value::Obj(vec![("written".to_string(), Value::Num(bytes.len() as f64))]))
    }

    /// Close a pipe job's stdin so the program sees EOF. Taking the writer drops the fd;
    /// later writes fail with "stdin is closed".
    pub fn close_stdin(&self, job_id: &str) -> Result<Value, String> {
        let job = self.job(job_id)?;
        job.writer.lock().unwrap().take();
        Ok(Value::Obj(vec![]))
    }

    /// Registers mask values for a job (design §7): its output is masked from
    /// the next byte on. Empty values are ignored.
    pub fn register_masks(&self, job_id: &str, values: &[String]) -> Result<Value, String> {
        let job = self.job(job_id)?;
        let mut reg = job.masks.lock().unwrap();
        let mut count = 0;
        for v in values {
            if !v.is_empty() {
                reg.register(v.as_bytes());
                count += 1;
            }
        }
        Ok(Value::Obj(vec![("masked".to_string(), Value::Num(count as f64))]))
    }

    pub fn resize(&self, job_id: &str, cols: u16, rows: u16) -> Result<Value, String> {
        let job = self.job(job_id)?;
        // Pipe jobs have no terminal to resize; the request is a no-op for them.
        if let Some(master) = &job.master {
            master
                .lock()
                .unwrap()
                .resize(PtySize { rows, cols, pixel_width: 0, pixel_height: 0 })
                .map_err(|e| format!("resize failed: {e}"))?;
            #[cfg(windows)]
            if let Some(console) = &job.console {
                console.lock().unwrap().resize(rows, cols);
            }
        }
        Ok(Value::Obj(vec![]))
    }

    pub fn snapshot(&self, job_id: &str, max_bytes: u64, from_offset: Option<u64>) -> Result<Value, String> {
        let job = self.job(job_id)?;
        // info() locks the spool itself; build it before holding the lock here.
        let info = job.info().to_json();
        let spool = job.spool.lock().unwrap();
        // Every output numbered up to here is in the spool (numbers are taken under this lock).
        let seq = job.seq.load(Ordering::SeqCst);
        let (bytes, size, front) = match from_offset {
            Some(off) => {
                let (b, s, _) = spool
                    .read_from(off, max_bytes)
                    .map_err(|e| format!("spool read failed: {e}"))?;
                (b, s, spool.front_truncated() || off < spool.dropped())
            }
            None => spool
                .read_tail(max_bytes)
                .map_err(|e| format!("spool read failed: {e}"))?,
        };
        Ok(Value::Obj(vec![
            ("dataB64".to_string(), Value::Str(b64_encode(&bytes))),
            ("size".to_string(), Value::Num(size as f64)),
            ("frontTruncated".to_string(), Value::Bool(front)),
            ("seq".to_string(), Value::Num(seq as f64)),
            ("job".to_string(), info),
        ]))
    }

    pub fn list(&self) -> Vec<JobInfo> {
        let jobs = self.jobs.lock().unwrap();
        let mut infos: Vec<JobInfo> = jobs.values().map(|j| j.info()).collect();
        infos.sort_by_key(|i| i.started_at_ms);
        infos
    }

    /// Polite-then-force stop (design section 8): SIGTERM to the group
    /// (Ctrl-C on Windows), grace, then `cgroup.kill` / census SIGKILL /
    /// TerminateJobObject. Runs on its own thread; the `exit` event (or a
    /// later `list`) carries the outcome, per the protocol table.
    /// Ends every program of every job, also those left by jobs that already ended (the helper is going away).
    pub fn stop_everything(&self) {
        let jobs: Vec<Arc<Job>> = self.jobs.lock().unwrap().values().cloned().collect();
        self.platform.stop_everything(&jobs);
    }

    pub fn stop(&self, job_id: &str, grace_ms: Option<u64>) -> Result<Value, String> {
        let job = self.job(job_id)?;
        if job.shared.exited.lock().unwrap().is_some() {
            return Ok(Value::Obj(vec![("alreadyExited".to_string(), Value::Bool(true))]));
        }
        let grace = std::time::Duration::from_millis(grace_ms.unwrap_or(5000));
        let platform = Arc::clone(&self.platform);
        std::thread::Builder::new()
            .name(format!("job-stop-{}", job.job_id))
            .spawn(move || {
                platform.polite_stop(&job);
                #[cfg(windows)]
                {
                    // Ctrl-C in its terminal; a pipe job's program gets the end of its input.
                    let mut writer = job.writer.lock().unwrap();
                    if job.master.is_none() {
                        writer.take();
                    } else if let Some(w) = writer.as_mut() {
                        let _ = w.write_all(&[3]);
                    }
                }
                let deadline = Instant::now() + grace;
                while Instant::now() < deadline {
                    // Done early only when the leader exited *and* nothing of
                    // the job remains (an escaped grandchild must still get
                    // the force step below).
                    if job.shared.exited.lock().unwrap().is_some() && !platform.any_alive(&job) {
                        return;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
                platform.force_stop(&job);
            })
            .map_err(|e| format!("stop thread spawn failed: {e}"))?;
        Ok(Value::Obj(vec![("stopping".to_string(), Value::Bool(true))]))
    }
}
