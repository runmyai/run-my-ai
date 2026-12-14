//! Job registry: one entry per spawned command, its PTY pair, reader and
//! waiter threads, spool file, and the shared state the platform detectors
//! (proc.rs/detect.rs, T2) read. The helper knows jobs by jobId only.

use portable_pty::{CommandBuilder, MasterPty, PtySize, PtySystem};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use crate::protocol::{b64_decode, b64_encode, serialize, ExitInfo, JobInfo, Value};
use crate::spool::Spool;

pub const KIND_COMMAND: &str = "command";
pub const KIND_USER: &str = "user";
pub const KIND_TERMINAL: &str = "terminal";

/// State shared between the reader/waiter threads and the detectors.
pub struct JobShared {
    pub exited: Mutex<Option<ExitInfo>>,
    pub last_output_at: Mutex<Instant>,
    /// Last bytes of output (ring, newest at the end) for the detectors.
    pub tail: Mutex<Vec<u8>>,
    pub listening_ports: Mutex<Vec<u16>>,
    /// Set when a detector has fired for the current quiet stretch.
    pub waiting_fired: Mutex<bool>,
    pub quiet_fired: Mutex<bool>,
    pub echo_on: Mutex<bool>,
    /// Census fallback (Linux): (pid, /proc start time) snapshots taken
    /// while the job runs, so self-detaching descendants are still found
    /// at stop time. Empty in cgroup mode.
    pub census_pids: Mutex<Vec<(u32, u64)>>,
}

impl JobShared {
    fn new() -> Self {
        JobShared {
            exited: Mutex::new(None),
            last_output_at: Mutex::new(Instant::now()),
            tail: Mutex::new(Vec::new()),
            listening_ports: Mutex::new(Vec::new()),
            waiting_fired: Mutex::new(false),
            quiet_fired: Mutex::new(false),
            echo_on: Mutex::new(true),
            census_pids: Mutex::new(Vec::new()),
        }
    }

    pub fn note_output(&self, chunk: &[u8]) {
        *self.last_output_at.lock().unwrap() = Instant::now();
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

pub struct Job {
    pub job_id: String,
    pub kind: String,
    pub pid: u32,
    #[cfg(unix)]
    pub session_id: u32,
    pub started_at_ms: i64,
    pub started: Instant,
    pub master: Arc<Mutex<Box<dyn MasterPty>>>,
    writer: Mutex<Box<dyn Write + Send>>,
    pub spool: Arc<Mutex<Spool>>,
    seq: AtomicU64,
    pub shared: Arc<JobShared>,
    /// Linux cgroup mode: this job's cgroup directory.
    pub cgroup_path: Option<PathBuf>,
    #[cfg(windows)]
    pub job_object: Option<usize>,
}

impl Job {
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
}

pub struct Registry {
    jobs: Mutex<HashMap<String, Arc<Job>>>,
    agent_dir: PathBuf,
    events: mpsc::Sender<String>,
    system: Mutex<Box<dyn PtySystem + Send>>,
    platform: Arc<crate::proc::Platform>,
}

fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// /proc start time (field 22) of [pid] on Linux, 0 where unavailable.
pub fn read_start_time(pid: u32) -> u64 {
    #[cfg(target_os = "linux")]
    {
        if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            if let Some(close) = stat.rfind(')') {
                let rest: Vec<&str> = stat[close + 2..].split(' ').collect();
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
        }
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
        if !matches!(spec.kind.as_str(), KIND_COMMAND | KIND_USER | KIND_TERMINAL) {
            return Err(format!("unknown job kind {:?}", spec.kind));
        }
        {
            let jobs = self.jobs.lock().unwrap();
            if jobs.contains_key(&spec.job_id) {
                return Err(format!("job {:?} already exists", spec.job_id));
            }
        }

        let cols = if spec.cols == 0 { 80 } else { spec.cols };
        let rows = if spec.rows == 0 { 24 } else { spec.rows };
        let pair = self
            .system
            .lock()
            .unwrap()
            .openpty(PtySize { rows, cols, pixel_width: 0, pixel_height: 0 })
            .map_err(|e| format!("openpty failed: {e}"))?;

        let mut builder = CommandBuilder::new(&spec.argv[0]);
        for arg in &spec.argv[1..] {
            builder.arg(arg);
        }
        builder.cwd(&spec.cwd);
        // Hidden-terminal environment (design section 9): pagers off, sane
        // TERM. Harness-supplied env wins over these defaults.
        builder.env("TERM", "xterm-256color");
        builder.env("PAGER", "cat");
        builder.env("GIT_PAGER", "cat");
        for (k, v) in &spec.env {
            builder.env(k, v);
        }

        // Platform spawn preparation (design section 8): in Linux cgroup
        // mode the job cgroup is created now and the leader moves into it
        // from the vendored pre-exec hook, before its first instruction.
        let prep_procs = self.platform.prepare_spawn(&spec.job_id);
        #[cfg(unix)]
        if let Some(procs) = &prep_procs {
            let procs = procs.clone();
            builder.set_pre_exec_hook(move || {
                std::fs::write(&procs, format!("{}\n", std::process::id()))
            });
        }
        let cgroup_path = prep_procs.as_ref().and_then(|p| p.parent().map(|p| p.to_path_buf()));

        let mut child = pair
            .slave
            .spawn_command(builder)
            .map_err(|e| format!("spawn failed: {e}"))?;
        let pid = child.process_id().unwrap_or(0);
        #[cfg(windows)]
        let job_object = child
            .as_raw_handle()
            .and_then(|h| crate::proc::create_job_for_child(h));
        #[cfg(windows)]
        if let Some(h) = child.as_raw_handle() {
            crate::proc::apply_priority_windows(h);
        }
        #[cfg(not(windows))]
        self.platform.apply_priority(pid);

        let spool = Spool::create(Path::new(&spec.spool_path))
            .map_err(|e| format!("spool create failed: {e}"))?;
        let writer = pair
            .master
            .take_writer()
            .map_err(|e| format!("take_writer failed: {e}"))?;
        let started = Instant::now();
        let job = Arc::new(Job {
            job_id: spec.job_id.clone(),
            kind: spec.kind.clone(),
            pid,
            #[cfg(unix)]
            session_id: pid,
            started_at_ms: now_ms(),
            started,
            master: Arc::new(Mutex::new(pair.master)),
            writer: Mutex::new(writer),
            spool: Arc::new(Mutex::new(spool)),
            seq: AtomicU64::new(0),
            shared: Arc::new(JobShared::new()),
            cgroup_path,
            #[cfg(windows)]
            job_object,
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

        // Reader thread: spool first, then the live output event.
        {
            let job = Arc::clone(&job);
            let events = self.events.clone();
            let mut reader = job
                .master
                .lock()
                .unwrap()
                .try_clone_reader()
                .map_err(|e| format!("try_clone_reader failed: {e}"))?;
            std::thread::Builder::new()
                .name(format!("job-reader-{}", spec.job_id))
                .spawn(move || {
                    let mut buf = [0u8; 8192];
                    loop {
                        match reader.read(&mut buf) {
                            Ok(0) => break,
                            Ok(n) => {
                                let chunk = &buf[..n];
                                {
                                    let mut spool = job.spool.lock().unwrap();
                                    let _ = spool.append(chunk);
                                }
                                job.shared.note_output(chunk);
                                let seq = job.seq.fetch_add(1, Ordering::SeqCst) + 1;
                                let event = Value::Obj(vec![
                                    ("type".to_string(), Value::Str("output".to_string())),
                                    ("jobId".to_string(), Value::Str(job.job_id.clone())),
                                    ("seq".to_string(), Value::Num(seq as f64)),
                                    ("dataB64".to_string(), Value::Str(b64_encode(chunk))),
                                ]);
                                let _ = events.send(serialize(&event));
                            }
                            Err(_) => break,
                        }
                    }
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
                    let (code, signal) = match child.wait() {
                        Ok(status) => match status.signal() {
                            Some(sig) => (None, Some(sig.to_string())),
                            None => (Some(i64::from(status.exit_code())), None),
                        },
                        Err(_) => (None, Some("unknown".to_string())),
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
                    let _ = events.send(serialize(&Value::Obj(fields)));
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

    pub fn write(&self, job_id: &str, data_b64: &str) -> Result<Value, String> {
        let job = self.job(job_id)?;
        if job.shared.exited.lock().unwrap().is_some() {
            return Err(format!("job {job_id:?} has already exited"));
        }
        let bytes = b64_decode(data_b64)?;
        let mut writer = job.writer.lock().unwrap();
        writer.write_all(&bytes).map_err(|e| format!("write failed: {e}"))?;
        writer.flush().ok();
        Ok(Value::Obj(vec![("written".to_string(), Value::Num(bytes.len() as f64))]))
    }

    pub fn resize(&self, job_id: &str, cols: u16, rows: u16) -> Result<Value, String> {
        let job = self.job(job_id)?;
        job.master
            .lock()
            .unwrap()
            .resize(PtySize { rows, cols, pixel_width: 0, pixel_height: 0 })
            .map_err(|e| format!("resize failed: {e}"))?;
        Ok(Value::Obj(vec![]))
    }

    pub fn snapshot(&self, job_id: &str, max_bytes: u64, from_offset: Option<u64>) -> Result<Value, String> {
        let job = self.job(job_id)?;
        // info() locks the spool itself; build it before holding the lock here.
        let info = job.info().to_json();
        let spool = job.spool.lock().unwrap();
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
                    if let Ok(mut w) = job.writer.lock() {
                        let _ = w.write_all(&[3]);
                        let _ = w.flush();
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
