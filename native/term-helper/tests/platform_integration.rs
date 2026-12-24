//! Platform behaviour against the real helper binary: detectors, cgroup
//! stopping (with a real double-fork escapee), and the census fallback.
//! Unix/Linux only; Windows paths are compile-checked (msvc target) and
//! exercised in the Windows round.

#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use term_helper::protocol::{parse, serialize, Value};

static COUNTER: AtomicU64 = AtomicU64::new(100);

fn helper_bin() -> String {
    std::env::var("CARGO_BIN_EXE_term-helper")
        .or_else(|_| std::env::var("CARGO_BIN_EXE_term_helper"))
        .expect("cargo sets CARGO_BIN_EXE for integration tests")
}

fn obj(fields: Vec<(String, Value)>) -> Value {
    Value::Obj(fields)
}
fn s(v: &str) -> Value {
    Value::Str(v.to_string())
}
fn n(v: i64) -> Value {
    Value::Num(v as f64)
}

struct Helper {
    child: Child,
    dir: PathBuf,
    lines: BufReader<UnixStream>,
    writer: UnixStream,
}

impl Helper {
    fn start(extra_env: &[(&str, &str)], via_systemd_scope: bool) -> Helper {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!("runmyai-th-plat-{}-{n}", std::process::id()));
        let agent = dir.join("agent");
        let socket = dir.join("s.sock");
        std::fs::create_dir_all(&agent).unwrap();
        let mut cmd = if via_systemd_scope {
            let mut c = Command::new("systemd-run");
            c.arg("--user").arg("--scope").arg("-q").arg("-p").arg("Delegate=yes").arg("--");
            c.arg(helper_bin());
            c
        } else {
            Command::new(helper_bin())
        };
        cmd.arg("--agent-dir")
            .arg(&agent)
            .arg("--socket")
            .arg(&socket)
            .envs(extra_env.iter().copied())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped());
        let child = cmd.spawn().expect("spawn term-helper");
        let deadline = Instant::now() + Duration::from_secs(15);
        while !socket.exists() {
            assert!(Instant::now() < deadline, "helper socket never appeared");
            std::thread::sleep(Duration::from_millis(25));
        }
        let stream = UnixStream::connect(&socket).expect("connect helper socket");
        stream.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let writer = stream.try_clone().unwrap();
        Helper {
            child,
            dir,
            lines: BufReader::new(stream),
            writer,
        }
    }

    fn send(&mut self, v: Value) {
        writeln!(self.writer, "{}", serialize(&v)).unwrap();
        self.writer.flush().unwrap();
    }

    fn recv(&mut self) -> Value {
        let mut line = String::new();
        let n = self.lines.read_line(&mut line).expect("read from helper");
        assert!(n > 0, "helper closed the connection");
        parse(line.trim()).expect("helper line is JSON")
    }

    fn recv_timeout(&mut self, dur: Duration) -> Option<Value> {
        self.lines.get_ref().set_read_timeout(Some(dur)).ok();
        let mut line = String::new();
        match self.lines.read_line(&mut line) {
            Ok(n) if n > 0 => {
                self.lines.get_ref().set_read_timeout(Some(Duration::from_secs(20))).ok();
                parse(line.trim()).ok()
            }
            _ => {
                self.lines.get_ref().set_read_timeout(Some(Duration::from_secs(20))).ok();
                None
            }
        }
    }

    fn request(&mut self, v: Value) -> Value {
        self.send(v);
        self.recv()
    }

    fn hello(&mut self) -> Value {
        self.request(obj(vec![
            ("id".into(), s("h1")),
            ("type".into(), s("hello")),
            ("protocol".into(), n(1)),
            ("harnessPid".into(), n(4242)),
        ]))
    }

    fn recv_until(&mut self, what: &str, pred: impl Fn(&Value) -> bool) -> Value {
        for _ in 0..300 {
            let v = self.recv();
            if pred(&v) {
                return v;
            }
        }
        panic!("never saw {what}");
    }

    fn spawn(&mut self, job_id: &str, argv: Vec<Value>) -> Value {
        std::fs::create_dir_all(self.dir.join("spool")).unwrap();
        let spool = self.dir.join("spool").join(format!("{job_id}.out"));
        self.send(obj(vec![
            ("id".into(), s("spawn")),
            ("type".into(), s("spawn")),
            ("jobId".into(), s(job_id)),
            ("kind".into(), s("command")),
            ("argv".into(), Value::Arr(argv)),
            ("env".into(), Value::Obj(vec![])),
            ("cwd".into(), s("/")),
            ("spoolPath".into(), s(spool.to_str().unwrap())),
            ("cols".into(), n(120)),
            ("rows".into(), n(30)),
        ]));
        self.recv_until("spawn reply", |v| v.get("id").and_then(Value::as_str) == Some("spawn"))
    }

    fn stop(&mut self, job_id: &str, grace_ms: i64) {
        self.send(obj(vec![
            ("id".into(), s("stop")),
            ("type".into(), s("stop")),
            ("jobId".into(), s(job_id)),
            ("graceMs".into(), n(grace_ms)),
        ]));
    }

    fn wait_exit(&mut self, job_id: &str) {
        self.recv_until("exit event", |v| {
            v.get("type").and_then(Value::as_str) == Some("exit")
                && v.get("jobId").and_then(Value::as_str) == Some(job_id)
        });
    }
}

impl Drop for Helper {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn pid_alive(pid: u32) -> bool {
    // (an ended process not collected yet - a zombie - runs nothing: not alive)
    match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
        Ok(stat) => stat.rfind(')').map_or(true, |c| !matches!(stat.as_bytes().get(c + 2), Some(b'Z') | Some(b'X'))),
        Err(_) => false,
    }
}

fn wait_pid_dead(pid: u32, what: &str) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while pid_alive(pid) {
        assert!(Instant::now() < deadline, "{what} (pid {pid}) still alive after 10 s");
        std::thread::sleep(Duration::from_millis(100));
    }
}

const ESCAPEE_SCRIPT: &str = "import os,subprocess,time,sys\n\
p=subprocess.Popen(['sleep','60'], start_new_session=True)\n\
open(sys.argv[1],'w').write(str(p.pid))\n\
time.sleep(60)\n";

fn spawn_escapee(h: &mut Helper, job_id: &str) -> u32 {
    let pidfile = h.dir.join(format!("{job_id}.pid"));
    let reply = h.spawn(
        job_id,
        vec![s("python3"), s("-c"), s(ESCAPEE_SCRIPT), s(pidfile.to_str().unwrap())],
    );
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn reply: {reply:?}");
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Ok(text) = std::fs::read_to_string(&pidfile) {
            if let Ok(pid) = text.trim().parse::<u32>() {
                return pid;
            }
        }
        assert!(Instant::now() < deadline, "escapee pid file never appeared");
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn waiting_input_fires_for_blocked_reader() {
    let mut h = Helper::start(&[], false);
    let script = "import sys\nsys.stdout.write('Name? ')\nsys.stdout.flush()\nsys.stdin.readline()\n";
    let reply = h.spawn("w1", vec![s("python3"), s("-c"), s(script)]);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    let ev = h.recv_until("waiting_input", |v| {
        v.get("type").and_then(Value::as_str) == Some("waiting_input")
    });
    let tail = ev.get("tailText").and_then(Value::as_str).unwrap_or_default();
    assert!(tail.contains("Name?"), "tail was {tail:?}");
    h.stop("w1", 300);
    h.wait_exit("w1");
}

#[test]
fn echo_off_then_on_fires() {
    let mut h = Helper::start(&[], false);
    let reply = h.spawn(
        "e1",
        // Sleep after restoring echo: a real password prompt keeps running
        // after echo returns; restoring and exiting in the same instant
        // would race the 250 ms detector tick by construction.
        vec![s("/bin/bash"), s("-c"), s("stty -echo; printf 'Password: '; read x; stty echo; printf 'done\\n'; sleep 2")],
    );
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    h.recv_until("echo_off", |v| v.get("type").and_then(Value::as_str) == Some("echo_off"));
    // Type the password line so `read` returns and the script turns echo back on.
    h.send(obj(vec![
        ("id".into(), s("w")),
        ("type".into(), s("write")),
        ("jobId".into(), s("e1")),
        ("dataB64".into(), s(&term_helper::protocol::b64_encode(b"secret\n"))),
    ]));
    h.recv_until("echo_on", |v| v.get("type").and_then(Value::as_str) == Some("echo_on"));
    h.wait_exit("e1");
}

#[test]
fn a_program_that_reads_key_by_key_asks_for_a_password_only_when_it_says_so() {
    let mut h = Helper::start(&[], false);
    let reply = h.spawn(
        "k1",
        vec![s("/bin/bash"), s("-c"), s("stty -icanon -echo; printf 'package name: '; sleep 1.5; printf '\\nPassword: '; sleep 1.5; stty icanon echo; sleep 1")],
    );
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    let v = h.recv_until("echo_off", |v| v.get("type").and_then(Value::as_str) == Some("echo_off"));
    let tail = v.get("tailText").and_then(Value::as_str).unwrap_or_default().to_string();
    assert!(tail.ends_with("Password: "), "taken for a password: {tail:?}");
    h.recv_until("echo_on", |v| v.get("type").and_then(Value::as_str) == Some("echo_on"));
    h.wait_exit("k1");
}

#[test]
fn listening_port_fires_once() {
    // Find a free port, then hand it to the job script.
    let probe = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = probe.local_addr().unwrap().port();
    drop(probe);
    let mut h = Helper::start(&[], false);
    let script = format!(
        "import socket,time\ns=socket.socket()\ns.bind(('127.0.0.1',{port}))\ns.listen(1)\nprint('up',flush=True)\ntime.sleep(30)\n"
    );
    let reply = h.spawn("l1", vec![s("python3"), s("-c"), s(&script)]);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    let ev = h.recv_until("listening", |v| v.get("type").and_then(Value::as_str) == Some("listening"));
    assert_eq!(ev.get("port").and_then(Value::as_i64), Some(i64::from(port)));
    h.stop("l1", 300);
    h.wait_exit("l1");
}

#[test]
fn quiet_fires_once_with_cpu_field() {
    let mut h = Helper::start(&[("RUNMYAI_TERM_HELPER_QUIET_SECS", "2")], false);
    let reply = h.spawn("q1", vec![s("/bin/bash"), s("-c"), s("echo ready; sleep 30")]);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    let ev = h.recv_until("quiet", |v| v.get("type").and_then(Value::as_str) == Some("quiet"));
    assert!(ev.get("cpuPercent").is_some(), "quiet event: {ev:?}");
    // And it does not repeat during a further quiet stretch.
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        if let Some(v) = h.recv_timeout(Duration::from_millis(400)) {
            assert_ne!(
                v.get("type").and_then(Value::as_str),
                Some("quiet"),
                "quiet fired twice: {v:?}"
            );
        }
    }
    h.stop("q1", 300);
    h.wait_exit("q1");
}

#[test]
fn snapshot_tells_disk_use_of_the_last_minute() {
    let dir = std::env::current_dir().unwrap().join("target");
    let file = dir.join(format!("disk-use-{}", std::process::id()));
    let mut h = Helper::start(&[], false);
    // (/tmp is memory on many systems: the file goes next to the build, on a real disk)
    let script = format!(
        "import os,time\nf=open({:?},'wb')\nfor i in range(40):\n f.write(b'x'*262144); f.flush(); os.fsync(f.fileno()); time.sleep(0.1)\ntime.sleep(30)\n",
        file.display().to_string()
    );
    let reply = h.spawn("d1", vec![s("python3"), s("-c"), s(&script)]);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    let mut seen = 0;
    let deadline = Instant::now() + Duration::from_secs(10);
    while seen == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(500));
        let snap = {
            h.send(obj(vec![("id".into(), s("snap")), ("type".into(), s("snapshot")), ("jobId".into(), s("d1"))]));
            h.recv_until("snapshot", |v| v.get("id").and_then(Value::as_str) == Some("snap"))
        };
        seen = snap.get("job").and_then(|j| j.get("diskBytes")).and_then(Value::as_i64).unwrap_or(0);
    }
    h.stop("d1", 300);
    h.wait_exit("d1");
    let _ = std::fs::remove_file(&file);
    assert!(seen > 100_000, "disk use seen: {seen}");
}

#[test]
fn cgroup_mode_kills_double_fork_escapee() {
    let mut h = Helper::start(&[], true);
    let hello = h.hello();
    if hello.get("linuxMode").and_then(Value::as_str) != Some("cgroup") {
        eprintln!("skipping: helper did not report cgroup mode ({hello:?})");
        return;
    }
    let escapee = spawn_escapee(&mut h, "c1");
    assert!(pid_alive(escapee), "escapee should be alive before stop");
    h.stop("c1", 300);
    h.wait_exit("c1");
    wait_pid_dead(escapee, "cgroup.kill should end the escaped sleep");
}

#[test]
fn cgroup_mode_enables_memory_controller_for_jobs() {
    let mut h = Helper::start(&[], true);
    let hello = h.hello();
    if hello.get("linuxMode").and_then(Value::as_str) != Some("cgroup") {
        eprintln!("skipping: helper did not report cgroup mode ({hello:?})");
        return;
    }
    let controllers = hello
        .get("linuxControllers")
        .and_then(Value::as_seq)
        .expect("hello reports linuxControllers in cgroup mode");
    assert!(
        controllers.iter().any(|c| c.as_str() == Some("memory")),
        "memory controller should be enabled at startup: {controllers:?}"
    );
    let reply = h.spawn("m1", vec![s("/bin/bash"), s("-c"), s("sleep 30")]);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    let list = h.request(obj(vec![("id".into(), s("l1")), ("type".into(), s("list"))]));
    let jobs = list.get("jobs").and_then(Value::as_seq).unwrap();
    let job = jobs.iter().find(|j| j.get("jobId").and_then(Value::as_str) == Some("m1")).expect("job listed");
    let cgroup_path = job
        .get("cgroupPath")
        .and_then(Value::as_str)
        .expect("job reports its cgroupPath");
    let oom_group = std::fs::read_to_string(format!("{cgroup_path}/memory.oom.group"))
        .expect("memory.oom.group exists in the job cgroup (memory controller enabled)");
    assert_eq!(oom_group.trim(), "1");
    h.stop("m1", 300);
    h.wait_exit("m1");
}

/// A command that starts a detached program and ends at once (a server started with `nohup ... &`, a daemon):
/// the program is left running, and when the helper is told to end (the app closed or died) it is stopped too.
const LEAVE_BEHIND_SCRIPT: &str = "import subprocess,sys\n\
p=subprocess.Popen(['sleep','60'], start_new_session=True)\n\
open(sys.argv[1],'w').write(str(p.pid))\n";

fn leftover_stopped_when_helper_ends(mut h: Helper) {
    let pidfile = h.dir.join("left.pid");
    let reply = h.spawn("left", vec![s("python3"), s("-c"), s(LEAVE_BEHIND_SCRIPT), s(pidfile.to_str().unwrap())]);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn: {reply:?}");
    h.wait_exit("left");
    let left: u32 = std::fs::read_to_string(&pidfile).unwrap().trim().parse().unwrap();
    assert!(pid_alive(left), "the program the command left behind keeps running after the command ended");
    unsafe {
        libc::kill(h.child.id() as i32, libc::SIGTERM);
    }
    wait_pid_dead(left, "the left-behind program should end with the helper");
    let _ = h.child.wait();
}

#[test]
fn cgroup_mode_helper_end_stops_what_ended_jobs_left_behind() {
    let mut h = Helper::start(&[], true);
    let hello = h.hello();
    if hello.get("linuxMode").and_then(Value::as_str) != Some("cgroup") {
        eprintln!("skipping: helper did not report cgroup mode ({hello:?})");
        return;
    }
    leftover_stopped_when_helper_ends(h);
}

#[test]
fn census_mode_helper_end_stops_what_ended_jobs_left_behind() {
    let mut h = Helper::start(&[("RUNMYAI_TERM_HELPER_FORCE_CENSUS", "1")], false);
    let _ = h.hello();
    leftover_stopped_when_helper_ends(h);
}

#[test]
fn census_mode_kills_escapee_when_forced() {
    let mut h = Helper::start(&[("RUNMYAI_TERM_HELPER_FORCE_CENSUS", "1")], false);
    let hello = h.hello();
    assert_eq!(
        hello.get("linuxMode").and_then(Value::as_str),
        Some("census"),
        "forced census expected: {hello:?}"
    );
    let escapee = spawn_escapee(&mut h, "f1");
    assert!(pid_alive(escapee), "escapee should be alive before stop");
    // Let at least one 1 s census snapshot record the escapee.
    std::thread::sleep(Duration::from_millis(1600));
    h.stop("f1", 300);
    h.wait_exit("f1");
    wait_pid_dead(escapee, "census kill should end the escaped sleep");
}
