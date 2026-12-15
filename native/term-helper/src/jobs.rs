//! Job registry: one entry per spawned command, its PTY pair, reader and
//! waiter threads, spool file, and the shared state the platform detectors
//! (proc.rs/detect.rs, T2) read. The helper knows jobs by jobId only.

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

    pub fn finish(&mut self, values: &[Vec<u8>]) -> Vec<u8> {
        if values.is_empty() {
            return std::mem::take(&mut self.pending);
        }
        self.process(true, values)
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
    pub master: Arc<Mutex<Box<dyn MasterPty>>>,
    writer: Mutex<Box<dyn Write + Send>>,
    pub spool: Arc<Mutex<Spool>>,
    seq: AtomicU64,
    pub shared: Arc<JobShared>,
    pub masks: Arc<Mutex<MaskRegistry>>,
    /// This job's service socket proxies (boxed jobs on Unix); closed when
    /// the job ends.
    #[cfg(unix)]
    pub svc: Option<Arc<crate::svc::Proxies>>,
    /// Linux cgroup mode: this job's cgroup directory.
    pub cgroup_path: Option<PathBuf>,
    /// Boxed (safe workspace) state on Unix; None for unboxed jobs.
    #[cfg(unix)]
    pub box_state: Option<Arc<crate::sandbox::JobBoxState>>,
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
            #[cfg(unix)]
            denied_accesses: self
                .box_state
                .as_ref()
                .map(|s| s.denied.lock().unwrap().clone())
                .unwrap_or_default(),
            #[cfg(not(unix))]
            denied_accesses: Vec::new(),
            last_output_at_ms: *self.shared.last_output_at_ms.lock().unwrap(),
            cpu_percent: *self.shared.cpu_percent.lock().unwrap(),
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
    pub box_spec: Option<crate::protocol::BoxSpec>,
}

pub struct Registry {
    jobs: Mutex<HashMap<String, Arc<Job>>>,
    agent_dir: PathBuf,
    events: mpsc::Sender<String>,
    system: Mutex<Box<dyn PtySystem + Send>>,
    platform: Arc<crate::proc::Platform>,
    #[cfg(unix)]
    pending: crate::sandbox::PendingTable,
    #[cfg(unix)]
    harness_pid: Arc<Mutex<i64>>,
    #[cfg(unix)]
    gate: Arc<crate::gate::GateState>,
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
        #[cfg(unix)]
        let gate = crate::gate::GateState::new(&agent_dir);
        Registry {
            jobs: Mutex::new(HashMap::new()),
            agent_dir,
            events,
            system: Mutex::new(portable_pty::native_pty_system()),
            platform: Arc::new(crate::proc::Platform::new()),
            #[cfg(unix)]
            pending: Arc::new(Mutex::new(HashMap::new())),
            #[cfg(unix)]
            harness_pid: Arc::new(Mutex::new(0)),
            #[cfg(unix)]
            gate,
        }
    }

    #[cfg(unix)]
    pub fn set_harness_pid(&self, pid: i64) {
        *self.harness_pid.lock().unwrap() = pid;
    }

    /// Answer a pending permission ask. True when the id was known.
    #[cfg(unix)]
    pub fn permission_reply(&self, permission_id: &str, decision: crate::protocol::Decision) -> bool {
        match self.pending.lock().unwrap().remove(permission_id) {
            Some(entry) => {
                let _ = entry.tx.send(decision);
                true
            }
            None => false,
        }
    }

    #[cfg(unix)]
    pub fn gate_state(&self) -> Arc<crate::gate::GateState> {
        Arc::clone(&self.gate)
    }

    /// Pending asks for the hello reply (reconnect resync, design §4.3).
    #[cfg(unix)]
    pub fn pending_list(&self) -> Vec<Value> {
        self.pending
            .lock()
            .unwrap()
            .values()
            .map(|e| Value::Obj(e.fields.clone()))
            .collect()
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
        // TERM. Harness-supplied env wins over these defaults. Collected in
        // one list so the raw-fork boxed path applies the identical env.
        let mut child_env: Vec<(String, String)> = vec![
            ("TERM".to_string(), "xterm-256color".to_string()),
            ("PAGER".to_string(), "cat".to_string()),
            ("GIT_PAGER".to_string(), "cat".to_string()),
        ];
        child_env.extend(spec.env.iter().cloned());

        // Safe workspace (H10 design §1): build the box artifacts before the
        // fork; the pre-exec hook applies them inside the child, after the
        // cgroup move and before exec.
        let shared_early = Arc::new(JobShared::new());
        let masks_early = Arc::new(Mutex::new(MaskRegistry::new()));
        #[cfg(unix)]
        let mut box_prep: Option<BoxPrep> = None;
        #[cfg(unix)]
        let mut box_unavailable = false;
        #[cfg(unix)]
        let mut admin_profile = false;
        #[cfg(unix)]
        let mut svc_proxies: Option<Arc<crate::svc::Proxies>> = None;
        #[cfg(unix)]
        if let Some(bs) = &spec.box_spec {
            // The admin profile (design §10.4): no Landlock, no seccomp —
            // the command needs the whole machine — but cgroup, PTY,
            // detectors and masking apply exactly as for every other job.
            if bs.profile == "admin" || bs.admin {
                admin_profile = true;
            } else if bs.profile != "none" {
                match prepare_box(self, &shared_early, bs, &spec.env)? {
                    Some(prep) => {
                        if let Some(tmp) = &prep.eff.tmp_dir {
                            if !spec.env.iter().any(|(k, _)| k == "TMPDIR") {
                                child_env.push(("TMPDIR".to_string(), tmp.to_str().unwrap_or("/tmp").to_string()));
                            }
                            if !spec.env.iter().any(|(k, _)| k == "XDG_RUNTIME_DIR") {
                                child_env.push((
                                    "XDG_RUNTIME_DIR".to_string(),
                                    tmp.join("xdg").to_str().unwrap_or("/tmp").to_string(),
                                ));
                            }
                            // Service proxies (design §6): bound before the fork under the job's
                            // own dirs; the env entries join the child's unless the harness set them.
                            let proxies = Arc::new(crate::svc::Proxies::create(tmp));
                            for (k, v) in proxies.env_additions() {
                                if !spec.env.iter().any(|(ek, _)| ek == k) && !child_env.iter().any(|(ek, _)| ek == k) {
                                    child_env.push((k.clone(), v.clone()));
                                }
                            }
                            svc_proxies = Some(proxies);
                        }
                        // Network gate wiring (ask profile only): proxy env
                        // for the gate, the ssh shim first in PATH, and the
                        // same shim via GIT_SSH_COMMAND for git's ssh calls.
                        if prep.eff.profile == crate::sandbox::Profile::Ask {
                            let gp = prep.eff.gate_port;
                            if gp != 0 {
                                let proxy = format!("http://127.0.0.1:{gp}");
                                for k in ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"] {
                                    if !spec.env.iter().any(|(ek, _)| ek == k) {
                                        child_env.push((k.to_string(), proxy.clone()));
                                    }
                                }
                                for k in ["no_proxy", "NO_PROXY"] {
                                    if !spec.env.iter().any(|(ek, _)| ek == k) {
                                        child_env.push((k.to_string(), "localhost,127.0.0.1,::1".to_string()));
                                    }
                                }
                                if !spec.env.iter().any(|(k, _)| k == "NODE_USE_ENV_PROXY") {
                                    child_env.push(("NODE_USE_ENV_PROXY".to_string(), "1".to_string()));
                                }
                                child_env.push(("RUNMYAI_GATE_PORT".to_string(), gp.to_string()));
                                if let Some(tmp) = &prep.eff.tmp_dir {
                                    install_ssh_shim(tmp, &mut child_env, &spec.env);
                                }
                            }
                        }
                        box_prep = Some(prep);
                    }
                    None => box_unavailable = true,
                }
            }
        }
        #[cfg(not(unix))]
        if let Some(bs) = &spec.box_spec {
            if bs.profile != "none" {
                return Err("safe workspace is not supported on Windows yet".to_string());
            }
        }

        // Platform spawn preparation (design section 8): in Linux cgroup
        // mode the job cgroup is created now and the leader moves into it
        // from the vendored pre-exec hook, before its first instruction.
        // Boxed jobs take the raw-fork path below instead of spawn_command:
        // std's spawn waits for exec, but the box filter traps execve
        // itself, so the supervisor must start while the child is frozen
        // at execve (raw fork returns immediately; pidfd grab follows).
        let prep_procs = self.platform.prepare_spawn(&spec.job_id);
        let cgroup_path = prep_procs.as_ref().and_then(|p| p.parent().map(|p| p.to_path_buf()));

        #[cfg(unix)]
        let mut raw_pid: Option<u32> = None;
        #[cfg(not(unix))]
        let raw_pid: Option<u32> = None;
        let mut spawn_child: Option<Box<dyn portable_pty::Child + Send + Sync>> = None;
        #[cfg(unix)]
        if box_prep.is_some() {
            raw_pid = Some(raw_fork_boxed(
                box_prep.as_ref().unwrap(),
                &prep_procs,
                &*pair.master,
                &spec.cwd,
                &spec.argv,
                &child_env,
            )?);
        } else {
            for (k, v) in &child_env {
                builder.env(k, v);
            }
            #[cfg(unix)]
            if let Some(procs) = &prep_procs {
                let procs = procs.clone();
                builder.set_pre_exec_hook(move || {
                    std::fs::write(&procs, format!("{}\n", std::process::id()))
                });
            }
            match pair.slave.spawn_command(builder) {
                Ok(c) => spawn_child = Some(c),
                Err(e) => return Err(format!("spawn failed: {e}")),
            }
        }
        #[cfg(not(unix))]
        {
            for (k, v) in &child_env {
                builder.env(k, v);
            }
            match pair.slave.spawn_command(builder) {
                Ok(c) => spawn_child = Some(c),
                Err(e) => return Err(format!("spawn failed: {e}")),
            }
        }
        let pid = raw_pid.unwrap_or_else(|| spawn_child.as_ref().and_then(|c| c.process_id()).unwrap_or(0));
        #[cfg(windows)]
        let job_object = spawn_child
            .as_ref()
            .and_then(|c| c.as_raw_handle())
            .and_then(|h| crate::proc::create_job_for_child(h));
        #[cfg(windows)]
        if let Some(h) = spawn_child.as_ref().and_then(|c| c.as_raw_handle()) {
            crate::proc::apply_priority_windows(h);
        }
        #[cfg(not(windows))]
        self.platform.apply_priority(pid);

        // Safe-workspace hand-over: spawn has returned (the child exec'd);
        // read the listener fd number it reported, grab the fd with
        // pidfd_getfd, and start the supervisor thread draining it.
        // Notifications queued before the thread starts wait in the kernel.
        #[cfg(unix)]
        let mut boxed_abi: Option<u64> = None;
        #[cfg(unix)]
        let mut box_state: Option<Arc<crate::sandbox::JobBoxState>> = None;
        #[cfg(unix)]
        if let Some(bp) = &box_prep {
            unsafe {
                libc::close(bp.child_sock);
            }
            let grabbed = crate::sandbox::recv_listener_number(bp.parent_sock)
                .and_then(|target| crate::sandbox::grab_fd(pid, target).map_err(|e| e.to_string()));
            match grabbed {
                Ok(listener) => {
                    let state = Arc::new(crate::sandbox::JobBoxState::new());
                    let sup = Arc::new(crate::sandbox::Supervisor::new(
                        bp.eff.clone(),
                        spec.job_id.clone(),
                        pid,
                        self.events.clone(),
                        Arc::clone(&self.pending),
                        Arc::clone(&shared_early),
                        Arc::clone(&state),
                        Arc::clone(&self.harness_pid),
                        listener,
                    ));
                    if bp.eff.gate_port != 0 {
                        self.gate_state().register(bp.eff.gate_port, Arc::clone(&sup));
                    }
                    let sup_thread = Arc::clone(&sup);
                    let _ = std::thread::Builder::new()
                        .name(format!("box-sup-{}", spec.job_id))
                        .spawn(move || crate::sandbox::supervise_loop(listener, sup_thread));
                    // Service proxies accept now that the leader pid and the supervisor exist.
                    if let Some(proxies) = &svc_proxies {
                        proxies.start(
                            pid,
                            Arc::clone(&sup),
                            Arc::clone(&state),
                            matches!(bp.eff.profile, crate::sandbox::Profile::Full),
                            Arc::clone(&masks_early),
                        );
                    }
                    unsafe {
                        libc::close(bp.parent_sock);
                        if bp.ruleset_fd >= 0 {
                            libc::close(bp.ruleset_fd);
                        }
                    }
                    boxed_abi = Some(bp.eff.abi as u64);
                    box_state = Some(state);
                }
                Err(e) => {
                    unsafe {
                        libc::kill(pid as i32, libc::SIGKILL);
                    }
                    if let Some(c) = &mut spawn_child {
                        let _ = c.wait();
                    } else {
                        let mut status: libc::c_int = 0;
                        unsafe {
                            libc::waitpid(pid as i32, &mut status, 0);
                        }
                    }
                    if let Some(dir) = &cgroup_path {
                        let _ = std::fs::remove_dir_all(dir);
                    }
                    if let Some(proxies) = &svc_proxies {
                        proxies.close();
                    }
                    return Err(format!("safe workspace failed to start: {e}"));
                }
            }
        }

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
            shared: Arc::clone(&shared_early),
            masks: masks_early,
            #[cfg(unix)]
            svc: svc_proxies,
            cgroup_path,
            #[cfg(unix)]
            box_state,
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
            // A forwarder thread does the blocking reads; the reader thread
            // below waits with a timeout so a held-back mask tail flushes
            // after a short quiet time (a prompt that ends on a mask prefix
            // must reach the spool, the events and the detectors while the
            // program is still waiting for its answer).
            let (chunks_tx, chunks_rx) = mpsc::channel::<Vec<u8>>();
            let pump_name = format!("job-pump-{}", spec.job_id);
            std::thread::Builder::new()
                .name(pump_name)
                .spawn(move || {
                    let mut buf = [0u8; 8192];
                    loop {
                        match reader.read(&mut buf) {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                if chunks_tx.send(buf[..n].to_vec()).is_err() {
                                    break;
                                }
                            }
                        }
                    }
                })
                .map_err(|e| format!("reader pump thread spawn failed: {e}"))?;
            std::thread::Builder::new()
                .name(format!("job-reader-{}", spec.job_id))
                .spawn(move || {
                    // Masking (design §7) runs here, before the spool and before output events:
                    // a registered value never leaves the helper in either.
                    let mut masker = Masker::default();
                    let emit = |bytes: &[u8]| {
                        if bytes.is_empty() {
                            return;
                        }
                        {
                            let mut spool = job.spool.lock().unwrap();
                            let _ = spool.append(bytes);
                        }
                        job.shared.note_output(bytes);
                        let seq = job.seq.fetch_add(1, Ordering::SeqCst) + 1;
                        let event = Value::Obj(vec![
                            ("type".to_string(), Value::Str("output".to_string())),
                            ("jobId".to_string(), Value::Str(job.job_id.clone())),
                            ("seq".to_string(), Value::Num(seq as f64)),
                            ("dataB64".to_string(), Value::Str(b64_encode(bytes))),
                        ]);
                        let _ = events.send(serialize(&event));
                    };
                    loop {
                        match chunks_rx.recv_timeout(std::time::Duration::from_millis(100)) {
                            Ok(chunk) => {
                                let emitted = {
                                    let reg = job.masks.lock().unwrap();
                                    masker.feed(&chunk, &reg.values)
                                };
                                emit(&emitted);
                            }
                            Err(mpsc::RecvTimeoutError::Timeout) => {
                                // Quiet for 100 ms: flush the held tail as-is
                                // (complete masks inside it are still replaced).
                                let tail = {
                                    let reg = job.masks.lock().unwrap();
                                    masker.finish(&reg.values)
                                };
                                emit(&tail);
                            }
                            Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        }
                    }
                    let tail = {
                        let reg = job.masks.lock().unwrap();
                        masker.finish(&reg.values)
                    };
                    emit(&tail);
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
                    let (code, signal) = match (&mut spawn_child, raw_pid) {
                        (Some(c), _) => match c.wait() {
                            Ok(status) => match status.signal() {
                                Some(sig) => (None, Some(sig.to_string())),
                                None => (Some(i64::from(status.exit_code())), None),
                            },
                            Err(_) => (None, Some("unknown".to_string())),
                        },
                        (None, Some(rpid)) => {
                            #[cfg(unix)]
                            {
                                let mut status: libc::c_int = 0;
                                loop {
                                    let r = unsafe { libc::waitpid(rpid as i32, &mut status, 0) };
                                    if r >= 0 {
                                        break;
                                    }
                                    if std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
                                        break;
                                    }
                                }
                                if libc::WIFEXITED(status) {
                                    (Some(libc::WEXITSTATUS(status) as i64), None)
                                } else if libc::WIFSIGNALED(status) {
                                    (None, Some(libc::WTERMSIG(status).to_string()))
                                } else {
                                    (None, Some("unknown".to_string()))
                                }
                            }
                            #[cfg(not(unix))]
                            {
                                let _ = rpid;
                                (None, Some("unknown".to_string()))
                            }
                        }
                        (None, None) => (None, Some("unknown".to_string())),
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
                    #[cfg(unix)]
                    if let Some(proxies) = &job.svc {
                        proxies.close();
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
                        && drain_start.elapsed() < Duration::from_millis(250)
                    {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    let _ = events.send(serialize(&Value::Obj(fields)));
                })
                .map_err(|e| format!("waiter thread spawn failed: {e}"))?;
        }

        #[allow(unused_mut)] // sessionId is pushed on Unix only
        let mut fields = vec![("pid".to_string(), Value::Num(f64::from(pid)))];
        #[cfg(unix)]
        fields.push(("sessionId".to_string(), Value::Num(f64::from(pid))));
        #[cfg(unix)]
        if let Some(abi) = boxed_abi {
            fields.push(("boxed".to_string(), Value::Bool(true)));
            fields.push(("landlockAbi".to_string(), Value::Num(abi as f64)));
            if let Some(bp) = &box_prep {
                if bp.eff.gate_port != 0 {
                    fields.push(("gatePort".to_string(), Value::Num(bp.eff.gate_port as f64)));
                }
            }
        }
        #[cfg(unix)]
        if box_unavailable {
            fields.push(("boxed".to_string(), Value::Bool(false)));
            fields.push(("boxUnavailable".to_string(), Value::Bool(true)));
            fields.push(("landlockAbi".to_string(), Value::Num(0.0)));
        }
        #[cfg(unix)]
        if admin_profile {
            fields.push(("adminProfile".to_string(), Value::Bool(true)));
        }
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
        let mut writer = job.writer.lock().unwrap();
        writer.write_all(&bytes).map_err(|e| format!("write failed: {e}"))?;
        writer.flush().ok();
        Ok(Value::Obj(vec![("written".to_string(), Value::Num(bytes.len() as f64))]))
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

#[cfg(unix)]
struct BoxPrep {
    eff: crate::sandbox::EffectiveSpec,
    ruleset_fd: i32,
    prog: Arc<Vec<libc::sock_filter>>,
    parent_sock: i32,
    child_sock: i32,
}

/// Builds the box artifacts for one spawn (parent side, before the fork):
/// job dirs, the Landlock ruleset fd, the seccomp program, and the hand-off
/// socketpair. A ruleset build failure degrades to notify-only (-1).
#[cfg(unix)]
fn prepare_box(reg: &Registry, shared: &Arc<JobShared>, bs: &crate::protocol::BoxSpec, env: &[(String, String)]) -> Result<Option<BoxPrep>, String> {
    if let Some(tmp) = &bs.tmp_dir {
        let _ = std::fs::create_dir_all(Path::new(tmp).join("xdg"));
        let _ = std::fs::create_dir_all(tmp);
    }
    if let Some(backup) = &bs.backup_dir {
        let _ = std::fs::create_dir_all(backup);
    }
    let path_env = env
        .iter()
        .find(|(k, _)| k == "PATH")
        .map(|(_, v)| v.clone())
        .or_else(|| std::env::var("PATH").ok());
    let mut eff = crate::sandbox::build_effective(bs, path_env.as_deref());
    // No Landlock on this kernel (or the ruleset cannot be built): there is
    // no notify-only fallback (every judged Continue would be re-read by
    // the kernel). The job spawns unboxed and says so in its reply; the
    // harness asks per command (design review item 6).
    if eff.abi == 0 {
        return Ok(None);
    }
    let ruleset_fd = match crate::sandbox::build_ruleset(&eff) {
        Ok(fd) if fd >= 0 => fd,
        _ => return Ok(None),
    };
    // Ask-profile jobs get their own gate listener (attribution by port);
    // its port goes into the job env at spawn (see spawn()).
    if eff.profile == crate::sandbox::Profile::Ask {
        let gate = crate::gate::Gate::start_for_job(reg.gate_state(), Arc::clone(shared))
            .map_err(|e| format!("gate listener failed: {e}"))?;
        eff.gate_port = gate.port;
    }
    let mut socks = [0i32; 2];
    let r = unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0, socks.as_mut_ptr()) };
    if r != 0 {
        if ruleset_fd >= 0 {
            unsafe { libc::close(ruleset_fd) };
        }
        return Err(format!("box socketpair failed: {}", std::io::Error::last_os_error()));
    }
    unsafe {
        libc::fcntl(socks[1], libc::F_SETFD, 0);
    }
    Ok(Some(BoxPrep {
        eff,
        ruleset_fd,
        prog: Arc::new(crate::sandbox::build_filter()),
        parent_sock: socks[0],
        child_sock: socks[1],
    }))
}

/// Finds the PTY slave fd belonging to [master] by matching /proc/self/fd
/// links against ptsname(master). At boxed-spawn time the new pair's slave is
/// the only /dev/pts/* fd the helper holds (earlier jobs' slave ends were
/// dropped after their spawn), and ptsname makes the match exact anyway.
#[cfg(unix)]
fn find_slave_fd(master: &dyn portable_pty::MasterPty) -> Option<i32> {
    let mfd = master.as_raw_fd()?;
    let name_ptr = unsafe { libc::ptsname(mfd) };
    if name_ptr.is_null() {
        return None;
    }
    let target = unsafe { std::ffi::CStr::from_ptr(name_ptr) }.to_string_lossy().into_owned();
    for entry in std::fs::read_dir("/proc/self/fd").ok()? {
        let entry = entry.ok()?;
        let fd: i32 = entry.file_name().to_string_lossy().parse().ok()?;
        if let Ok(link) = std::fs::read_link(entry.path()) {
            if link.to_string_lossy() == target {
                return Some(fd);
            }
        }
    }
    None
}

/// Raw fork for boxed jobs: the child setsid + dup2s the PTY slave onto
/// 0/1/2, takes its controlling tty, runs the same hook steps as the
/// vendored pre-exec (cgroup move, then the box), closes every other fd
/// except the seccomp listener, and execs. The parent returns as soon as
/// the fork lands, so it can grab the listener with pidfd_getfd and start
/// the supervisor while the child is frozen at its (trapped) execve.
#[cfg(unix)]
fn raw_fork_boxed(
    bp: &BoxPrep,
    procs_opt: &Option<PathBuf>,
    master: &dyn portable_pty::MasterPty,
    cwd: &str,
    argv: &[String],
    env: &[(String, String)],
) -> Result<u32, String> {
    let slave_fd = find_slave_fd(master).ok_or("boxed spawn: PTY slave fd not found")?;
    let hook_data = Arc::new(crate::sandbox::HookData {
        ruleset_fd: bp.ruleset_fd,
        prog: Arc::clone(&bp.prog),
        sock: bp.child_sock,
    });
    let parent_end = bp.parent_sock;
    let procs_for_child = procs_opt.clone();
    // CString material is built before the fork (the child must not allocate
    // across the fork/exec boundary beyond what libc itself does).
    let cwd_c = std::ffi::CString::new(cwd).map_err(|_| "cwd has NUL".to_string())?;
    let argv_c: Vec<std::ffi::CString> = argv
        .iter()
        .map(|a| std::ffi::CString::new(a.as_str()).map_err(|_| "argv has NUL".to_string()))
        .collect::<Result<_, _>>()?;
    let mut argv_ptrs: Vec<*const libc::c_char> = argv_c.iter().map(|a| a.as_ptr()).collect();
    argv_ptrs.push(std::ptr::null());
    let env_c: Vec<(std::ffi::CString, std::ffi::CString)> = env
        .iter()
        .map(|(k, v)| {
            Ok((
                std::ffi::CString::new(k.as_str()).map_err(|_| "env key has NUL".to_string())?,
                std::ffi::CString::new(v.as_str()).map_err(|_| "env value has NUL".to_string())?,
            ))
        })
        .collect::<Result<_, String>>()?;

    let pid = unsafe { libc::fork() };
    if pid < 0 {
        return Err(format!("boxed fork failed: {}", std::io::Error::last_os_error()));
    }
    if pid == 0 {
        unsafe {
            libc::setsid();
            libc::dup2(slave_fd, 0);
            libc::dup2(slave_fd, 1);
            libc::dup2(slave_fd, 2);
            libc::ioctl(0, libc::TIOCSCTTY, 0);
            for sig in [
                libc::SIGHUP,
                libc::SIGINT,
                libc::SIGQUIT,
                libc::SIGTERM,
                libc::SIGUSR1,
                libc::SIGUSR2,
                libc::SIGPIPE,
                libc::SIGALRM,
                libc::SIGCHLD,
            ] {
                libc::signal(sig, libc::SIG_DFL);
            }
            let empty: libc::sigset_t = std::mem::zeroed();
            libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut());

            let mut lfd: i32 = -1;
            let mut ok = true;
            if let Some(procs) = &procs_for_child {
                ok = std::fs::write(procs, format!("{}\n", libc::getpid())).is_ok();
            }
            if ok {
                libc::close(parent_end);
                match crate::sandbox::apply_in_hook(&hook_data) {
                    Ok(fd) => lfd = fd,
                    Err(_) => ok = false,
                }
            }
            if ok {
                // Close everything except stdio and the listener fd.
                if lfd > 3 {
                    libc::close_range(3, (lfd - 1) as u32, 0);
                    libc::close_range((lfd + 1) as u32, u32::MAX, 0);
                } else {
                    libc::close_range(3, u32::MAX, 0);
                }
                if libc::chdir(cwd_c.as_ptr()) == 0 {
                    for (k, v) in &env_c {
                        libc::setenv(k.as_ptr(), v.as_ptr(), 1);
                    }
                    libc::execvp(argv_ptrs[0], argv_ptrs.as_ptr());
                    let errno = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
                    let mut numbuf = [0u8; 12];
                    let mut n = errno;
                    let mut i = numbuf.len();
                    loop {
                        i -= 1;
                        numbuf[i] = b'0' + (n % 10) as u8;
                        n /= 10;
                        if n == 0 {
                            break;
                        }
                    }
                    let _ = libc::write(2, b"exec failed (errno ".as_ptr() as *const libc::c_void, 19);
                    let _ = libc::write(2, numbuf[i..].as_ptr() as *const libc::c_void, numbuf.len() - i);
                    let _ = libc::write(2, b")\n".as_ptr() as *const libc::c_void, 2);
                }
            }
            libc::_exit(127);
        }
    }
    Ok(pid as u32)
}



/// Writes the per-job `ssh` shim (<tmpDir>/bin/ssh) that execs the real ssh
/// with a ProxyCommand through this helper's `connect` gate splice, puts
/// the shim dir first in the job PATH, and sets GIT_SSH_COMMAND the same
/// way. Best-effort: no real ssh found (or any IO failure) leaves the env
/// untouched and ssh simply runs direct (judged at connect).
#[cfg(unix)]
fn install_ssh_shim(tmp_dir: &Path, child_env: &mut Vec<(String, String)>, spec_env: &[(String, String)]) {
    use std::os::unix::fs::PermissionsExt;
    let shim_dir = tmp_dir.join("bin");
    let path_val = spec_env
        .iter()
        .find(|(k, _)| k == "PATH")
        .map(|(_, v)| v.clone())
        .or_else(|| std::env::var("PATH").ok())
        .unwrap_or_default();
    let real_ssh = path_val.split(':').find_map(|dir| {
        if dir.is_empty() || Path::new(dir) == shim_dir.as_path() {
            return None;
        }
        let candidate = Path::new(dir).join("ssh");
        match std::fs::metadata(&candidate) {
            Ok(md) if md.is_file() && md.permissions().mode() & 0o111 != 0 => Some(candidate),
            _ => None,
        }
    });
    let Some(real_ssh) = real_ssh else { return };
    let Ok(exe) = std::env::current_exe() else { return };
    if std::fs::create_dir_all(&shim_dir).is_err() {
        return;
    }
    let proxy_cmd = format!("{:?} connect --host %h --port %p", exe);
    let script = format!("#!/bin/sh\nexec {:?} -o \"ProxyCommand={}\" \"$@\"\n", real_ssh, proxy_cmd);
    let shim_path = shim_dir.join("ssh");
    if std::fs::write(&shim_path, &script).is_err() {
        return;
    }
    let _ = std::fs::set_permissions(&shim_path, std::fs::Permissions::from_mode(0o755));
    let new_path = format!("{}:{}", shim_dir.display(), path_val);
    if let Some(entry) = child_env.iter_mut().find(|(k, _)| k == "PATH") {
        entry.1 = new_path;
    } else {
        child_env.push(("PATH".to_string(), new_path));
    }
    if !spec_env.iter().any(|(k, _)| k == "GIT_SSH_COMMAND") {
        child_env.push((
            "GIT_SSH_COMMAND".to_string(),
            format!("{:?} -o \"ProxyCommand={}\"", real_ssh, proxy_cmd),
        ));
    }
}
