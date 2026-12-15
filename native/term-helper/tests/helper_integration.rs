//! End-to-end: the real helper binary, a real PTY child, the real socket.
//! Unix only (the Windows named-pipe path is compile-checked with the
//! msvc target and exercised in the Windows round).

#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use term_helper::protocol::{b64_decode, b64_encode, parse, serialize, Value};

static COUNTER: AtomicU64 = AtomicU64::new(0);

fn helper_bin() -> String {
    std::env::var("CARGO_BIN_EXE_term-helper")
        .or_else(|_| std::env::var("CARGO_BIN_EXE_term_helper"))
        .expect("cargo sets CARGO_BIN_EXE for integration tests")
}

struct Helper {
    child: Child,
    dir: PathBuf,
    lines: BufReader<UnixStream>,
    writer: UnixStream,
    pending: String,
    watchdog_stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl Helper {
    fn start() -> Helper {
        Self::start_with_env(&[])
    }

    fn start_with_env(extra_env: &[(&str, String)]) -> Helper {
        Self::start_inner(extra_env, Duration::from_secs(180))
    }

    fn start_with_watchdog(watchdog: Duration) -> Helper {
        Self::start_inner(&[], watchdog)
    }

    fn start_inner(extra_env: &[(&str, String)], watchdog: Duration) -> Helper {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        // Short path on purpose: Unix socket paths are capped (~108 bytes),
        // and spool/socket live here only for the test's lifetime.
        let dir = std::env::temp_dir().join(format!("runmyai-th-it-{}-{n}", std::process::id()));
        let agent = dir.join("agent");
        let socket = dir.join("s.sock");
        std::fs::create_dir_all(&agent).unwrap();
        std::fs::create_dir_all(dir.join("home")).unwrap();
        let child = Command::new(helper_bin())
            .arg("--agent-dir")
            .arg(&agent)
            .arg("--socket")
            .arg(&socket)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .env("LD_LIBRARY_PATH", "")
            .envs(
                extra_env
                    .iter()
                    .map(|(k, v)| (*k, v.replace("{DIR}", &dir.to_str().unwrap()))),
            )
            .spawn()
            .expect("spawn term-helper");
        let deadline = Instant::now() + Duration::from_secs(120);
        while !socket.exists() {
            assert!(Instant::now() < deadline, "helper socket never appeared");
            std::thread::sleep(Duration::from_millis(25));
        }
        let stream = UnixStream::connect(&socket).expect("connect helper socket");
        // Short read slices; recv() loops against an overall deadline.
        stream.set_read_timeout(Some(Duration::from_millis(250))).unwrap();
        let writer = stream.try_clone().unwrap();
        // Hard per-test deadline: if this test is still holding its helper
        // when the watchdog fires, something blocked with no other bound
        // (a read, an accept, a join). Shutting the client stream down
        // makes the blocked recv fail loudly ("helper closed") instead
        // of hanging the whole suite.
        let watchdog_stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        {
            let stop = std::sync::Arc::clone(&watchdog_stop);
            let wake = stream.try_clone().unwrap();
            std::thread::spawn(move || {
                std::thread::sleep(watchdog);
                if !stop.load(std::sync::atomic::Ordering::SeqCst) {
                    eprintln!("FATAL: helper test watchdog fired after {watchdog:?}; a wait outlived its bound");
                    let _ = wake.shutdown(std::net::Shutdown::Both);
                }
            });
        }
        Helper {
            child,
            dir,
            lines: BufReader::new(stream),
            writer,
            pending: String::new(),
            watchdog_stop,
        }
    }

    fn send(&mut self, v: Value) {
        writeln!(self.writer, "{}", serialize(&v)).unwrap();
        self.writer.flush().unwrap();
    }

    fn recv(&mut self) -> Value {
        // One helper process per test and dozens of tests in parallel:
        // under heavy machine load a single blocking read can starve
        // far past any fixed socket timeout, so wait in short slices
        // against an overall deadline. Partial lines stay buffered
        // across slices instead of being lost on a timeout.
        let deadline = Instant::now() + Duration::from_secs(120);
        loop {
            if let Some(idx) = self.pending.find('\n') {
                let line: String = self.pending.drain(..=idx).collect();
                return parse(line.trim()).expect("helper line is JSON");
            }
            match self.lines.read_line(&mut self.pending) {
                Ok(0) => {
                    assert!(!self.pending.trim().is_empty(), "helper closed the connection");
                    let line = std::mem::take(&mut self.pending);
                    return parse(line.trim()).expect("helper line is JSON");
                }
                Ok(_) => {}
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    assert!(
                        Instant::now() < deadline,
                        "timed out waiting for a helper line (partial: {:?})",
                        self.pending.trim().chars().take(120).collect::<String>()
                    );
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(e) => panic!("read from helper: {e:?}"),
            }
        }
    }

    fn request(&mut self, v: Value) -> Value {
        // Caller sets id; we match the reply by it, collecting events on the way
        // is the caller's job via recv_until when events matter.
        self.send(v);
        self.recv()
    }

    /// Read lines until one satisfies `pred`; returns it. Other lines
    /// (notably the reply with our request id) are collected in passing and
    /// returned via `seen` if the caller wants them.
    fn recv_until(&mut self, pred: impl Fn(&Value) -> bool) -> Value {
        for _ in 0..100_000 {
            let v = self.recv();
            if pred(&v) {
                return v;
            }
        }
        panic!("predicate never matched within the deadline");
    }

    fn spool_dir(&self) -> PathBuf {
        self.dir.join("spool")
    }
}

impl Drop for Helper {
    fn drop(&mut self) {
        self.watchdog_stop.store(true, std::sync::atomic::Ordering::SeqCst);
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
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

#[test]
fn hello_spawn_printf_and_snapshot() {
    let mut h = Helper::start();
    let reply = h.request(obj(vec![
        ("id".into(), s("h1")),
        ("type".into(), s("hello")),
        ("protocol".into(), n(1)),
        ("harnessPid".into(), n(4242)),
    ]));
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true));
    assert_eq!(reply.get("protocol").and_then(Value::as_i64), Some(1));
    assert_eq!(reply.get("jobs").and_then(Value::as_seq).unwrap().len(), 0);

    std::fs::create_dir_all(h.spool_dir()).unwrap();
    let spool = h.spool_dir().join("j1.out");
    h.send(obj(vec![
        ("id".into(), s("s1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("j1")),
        ("kind".into(), s("command")),
        ("argv".into(), Value::Arr(vec![s("printf"), s("hello\\n")])),
        ("env".into(), Value::Obj(vec![])),
        ("cwd".into(), s("/")),
        ("spoolPath".into(), s(spool.to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
    ]));
    // Events and the spawn reply share the stream; collect until exit.
    let mut saw_output = String::new();
    let mut exit = None;
    for _ in 0..50 {
        let v = h.recv();
        match v.get("type").and_then(Value::as_str) {
            Some("output") if v.get("jobId").and_then(Value::as_str) == Some("j1") => {
                let data = b64_decode(v.get("dataB64").and_then(Value::as_str).unwrap()).unwrap();
                saw_output.push_str(&String::from_utf8_lossy(&data));
            }
            Some("exit") if v.get("jobId").and_then(Value::as_str) == Some("j1") => {
                exit = Some(v);
                break;
            }
            _ => {}
        }
    }
    assert!(saw_output.contains("hello"), "output event carried {saw_output:?}");
    let exit = exit.expect("exit event");
    assert_eq!(exit.get("code").and_then(Value::as_i64), Some(0));

    let reply = h.request(obj(vec![
        ("id".into(), s("snap1")),
        ("type".into(), s("snapshot")),
        ("jobId".into(), s("j1")),
        ("maxBytes".into(), n(1024)),
    ]));
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "snapshot reply: {reply:?}");
    let data = b64_decode(reply.get("dataB64").and_then(Value::as_str).unwrap()).unwrap();
    // Raw PTY bytes: the terminal's output processing maps \n to \r\n.
    assert_eq!(data, b"hello\r\n");
    let job = reply.get("job").unwrap();
    assert_eq!(job.get("state").and_then(Value::as_str), Some("exited"));
    assert_eq!(job.get("exitCode").and_then(Value::as_i64), Some(0));
}

#[test]
fn write_to_cat_and_stop() {
    let mut h = Helper::start();
    std::fs::create_dir_all(h.spool_dir()).unwrap();
    let spool = h.spool_dir().join("cat.out");
    h.send(obj(vec![
        ("id".into(), s("s1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("cat1")),
        ("kind".into(), s("command")),
        ("argv".into(), Value::Arr(vec![s("/bin/bash"), s("-c"), s("cat")])),
        ("env".into(), Value::Obj(vec![])),
        ("cwd".into(), s("/")),
        ("spoolPath".into(), s(spool.to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
    ]));
    // Drain until the spawn reply arrives (id s1).
    h.recv_until(|v| v.get("id").and_then(Value::as_str) == Some("s1"));

    h.send(obj(vec![
        ("id".into(), s("w1")),
        ("type".into(), s("write")),
        ("jobId".into(), s("cat1")),
        ("dataB64".into(), s(&b64_encode(b"ping\n"))),
    ]));
    let out = h.recv_until(|v| {
        v.get("type").and_then(Value::as_str) == Some("output")
            && b64_decode(v.get("dataB64").and_then(Value::as_str).unwrap_or_default())
                .map(|d| String::from_utf8_lossy(&d).contains("ping"))
                .unwrap_or(false)
    });
    assert_eq!(out.get("type").and_then(Value::as_str), Some("output"));

    h.send(obj(vec![
        ("id".into(), s("stop1")),
        ("type".into(), s("stop")),
        ("jobId".into(), s("cat1")),
        ("graceMs".into(), n(500)),
    ]));
    h.recv_until(|v| v.get("type").and_then(Value::as_str) == Some("exit"));

    let reply = h.request(obj(vec![
        ("id".into(), s("l1")),
        ("type".into(), s("list")),
    ]));
    let jobs = reply.get("jobs").and_then(Value::as_seq).unwrap();
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].get("state").and_then(Value::as_str), Some("exited"));
}

// ---- Box tests (H10 T1): Landlock + seccomp supervisor + permission cards ----

struct Fixture {
    home: PathBuf,
    project: PathBuf,
    outside: PathBuf,
    tmp: PathBuf,
    backups: PathBuf,
}

fn fixture(h: &Helper) -> Fixture {
    let home = h.dir.join("home");
    let project = h.dir.join("project");
    let outside = h.dir.join("outside");
    let tmp = h.dir.join("chat").join("tmp");
    let backups = h.dir.join("chat").join("backups");
    for d in [&home, &project, &outside, &tmp, &backups] {
        std::fs::create_dir_all(d).unwrap();
    }
    Fixture {
        home,
        project,
        outside,
        tmp,
        backups,
    }
}

fn box_obj(fx: &Fixture, deny: &[&str], preallowed: Vec<Value>) -> Value {
    obj(vec![
        ("version".into(), n(1)),
        ("profile".into(), s("ask")),
        ("projectRoots".into(), Value::Arr(vec![s(fx.project.to_str().unwrap())])),
        ("tmpDir".into(), s(fx.tmp.to_str().unwrap())),
        ("backupDir".into(), s(fx.backups.to_str().unwrap())),
        (
            "denyPaths".into(),
            Value::Arr(deny.iter().map(|d| s(d)).collect()),
        ),
        ("preallowed".into(), Value::Arr(preallowed)),
        ("offline".into(), Value::Bool(false)),
    ])
}

struct JobRun {
    exit: Value,
    permissions: Vec<Value>,
    spool: String,
    spawn_reply: Value,
}

/// Send a boxed spawn; answer every permission_request with `answer`
/// (a decision string: allow_once | always | deny); collect until exit.
fn run_boxed<F: FnMut(&Value) -> String>(
    h: &mut Helper,
    req_id: &str,
    job_id: &str,
    argv: Vec<String>,
    cwd: &PathBuf,
    boxv: Value,
    answer: F,
) -> JobRun {
    run_boxed_env(h, req_id, job_id, argv, cwd, boxv, &[], answer)
}

fn run_boxed_env<F: FnMut(&Value) -> String>(
    h: &mut Helper,
    req_id: &str,
    job_id: &str,
    argv: Vec<String>,
    cwd: &PathBuf,
    boxv: Value,
    extra_env: &[(String, String)],
    mut answer: F,
) -> JobRun {
    let argv_v = Value::Arr(argv.iter().map(|a| s(a)).collect());
    let mut env_fields = vec![("PATH".to_string(), s("/usr/bin:/bin"))];
    for (k, v) in extra_env {
        env_fields.push((k.clone(), s(v)));
    }
    h.send(obj(vec![
        ("id".into(), s(req_id)),
        ("type".into(), s("spawn")),
        ("jobId".into(), s(job_id)),
        ("kind".into(), s("command")),
        ("argv".into(), argv_v),
        ("env".into(), obj(env_fields)),
        ("cwd".into(), s(cwd.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join(format!("{job_id}.out")).to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("box".into(), boxv),
    ]));
    let mut permissions = Vec::new();
    let mut spawn_reply = Value::Null;
    let exit;
    loop {
        let v = h.recv();
        if v.get("id").and_then(Value::as_str) == Some(req_id) {
            spawn_reply = v.clone();
        }
        match v.get("type").and_then(Value::as_str) {
            Some("permission_request") => {
                let decision = answer(&v);
                permissions.push(v.clone());
                let pid = v.get("id").cloned().unwrap_or(Value::Null);
                h.send(obj(vec![
                    ("type".into(), s("permission_reply")),
                    ("permissionId".into(), pid),
                    ("decision".into(), s(&decision)),
                ]));
            }
            Some("exit") if v.get("jobId").and_then(Value::as_str) == Some(job_id) => {
                exit = v;
                break;
            }
            _ => {}
        }
    }
    let snap = h.request(obj(vec![
        ("id".into(), s("snap1")),
        ("type".into(), s("snapshot")),
        ("jobId".into(), s(job_id)),
        ("maxBytes".into(), n(1_000_000)),
    ]));
    let spool = snap
        .get("dataB64")
        .and_then(Value::as_str)
        .map(|b| String::from_utf8_lossy(&b64_decode(b).unwrap_or_default()).into_owned())
        .unwrap_or_default();
    JobRun {
        exit,
        permissions,
        spool,
        spawn_reply,
    }
}

fn denied_of(h: &mut Helper, job_id: &str) -> Value {
    let reply = h.request(obj(vec![
        ("id".into(), s("l1")),
        ("type".into(), s("list")),
    ]));
    let jobs = reply.get("jobs").and_then(Value::as_seq).unwrap();
    let job = jobs
        .iter()
        .find(|j| j.get("jobId").and_then(Value::as_str) == Some(job_id))
        .expect("job in list");
    job.get("deniedAccesses").cloned().unwrap_or(Value::Null)
}

#[test]
fn box_free_project_read_needs_no_card() {
    let mut h = Helper::start();
    let fx = fixture(&h);
    std::fs::write(fx.project.join("f.txt"), "PROJ\n").unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["head".into(), fx.project.join("f.txt").to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(run.permissions.is_empty(), "unexpected asks: {:?}", run.permissions);
    assert!(run.spool.contains("PROJ"), "spool: {}", run.spool);
}

#[test]
fn box_outside_read_denied_then_recorded() {
    let mut h = Helper::start();
    let fx = fixture(&h);
    let secret = fx.outside.join("s.txt");
    std::fs::write(&secret, "OUT42\n").unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["head".into(), secret.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert_eq!(run.permissions.len(), 1);
    let ev = &run.permissions[0];
    assert_eq!(ev.get("kind").and_then(Value::as_str), Some("read"));
    assert_eq!(
        ev.get("place").and_then(Value::as_str),
        Some(fx.outside.to_str().unwrap())
    );
    assert!(!run.spool.contains("OUT42"), "spool: {}", run.spool);
    let denied = denied_of(&mut h, "j1");
    assert_eq!(denied.as_seq().map(|v| v.len()), Some(1));
}

#[test]
fn box_allow_once_hands_file_and_covers_rest_of_job() {
    let mut h = Helper::start();
    let fx = fixture(&h);
    std::fs::write(fx.outside.join("a.txt"), "AAA\n").unwrap();
    std::fs::write(fx.outside.join("b.txt"), "BBB\n").unwrap();
    let cmd = format!(
        "head -1 {}; head -1 {}",
        fx.outside.join("a.txt").display(),
        fx.outside.join("b.txt").display()
    );
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["sh".into(), "-c".into(), cmd],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert_eq!(run.permissions.len(), 1, "asks: {:?}", run.permissions);
    assert!(run.spool.contains("AAA") && run.spool.contains("BBB"), "spool: {}", run.spool);
}

#[test]
fn box_preallowed_and_deny_paths_win() {
    let mut h = Helper::start();
    let fx = fixture(&h);
    let secrets = fx.outside.join("secrets.key");
    std::fs::write(&secrets, "KEY\n").unwrap();
    std::fs::write(fx.outside.join("ok.txt"), "OK42\n").unwrap();
    let pre = vec![obj(vec![
        ("kind".into(), s("read")),
        ("path".into(), s(fx.outside.to_str().unwrap())),
    ])];
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["head".into(), fx.outside.join("ok.txt").to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[secrets.to_str().unwrap()], pre.clone()),
        |_| "deny".to_string(),
    );
    assert!(run.permissions.is_empty(), "preallowed must not ask: {:?}", run.permissions);
    assert!(run.spool.contains("OK42"), "spool: {}", run.spool);

    let run2 = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["head".into(), secrets.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[secrets.to_str().unwrap()], pre),
        |_| "allow_once".to_string(),
    );
    assert!(run2.permissions.is_empty(), "deny path must never ask: {:?}", run2.permissions);
    assert!(!run2.spool.contains("KEY"), "spool: {}", run2.spool);
}

fn set_box_field(v: &mut Value, key: &str, val: Value) {
    if let Value::Obj(fields) = v {
        for f in fields.iter_mut() {
            if f.0 == key {
                f.1 = val;
                return;
            }
        }
        fields.push((key.to_string(), val));
    }
}

#[test]
fn box_deny_folder_covers_every_file_inside() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let secrets_dir = fx.outside.join("secrets");
    std::fs::create_dir_all(&secrets_dir).unwrap();
    let inside = secrets_dir.join("x.txt");
    std::fs::write(&inside, "FOLDERKEY\n").unwrap();
    for (i, profile) in ["ask", "full"].iter().enumerate() {
        let mut boxv = box_obj(&fx, &[secrets_dir.to_str().unwrap()], vec![]);
        set_box_field(&mut boxv, "profile", s(profile));
        let run = run_boxed(
            &mut h,
            &format!("b{i}"),
            &format!("j{i}"),
            vec!["head".into(), inside.to_str().unwrap().into()],
            &fx.project,
            boxv,
            |_| "allow_once".to_string(),
        );
        assert!(run.permissions.is_empty(), "{profile} deny folder must never ask: {:?}", run.permissions);
        assert!(!run.spool.contains("FOLDERKEY"), "{profile} deny folder leaked: {}", run.spool);
    }
}

#[test]
fn recv_watchdog_fires_loudly_when_helper_never_replies() {
    // The blocking point this guards: a test thread parked in recv() on a
    // helper that never sends (the job is frozen or starved). With a 2 s
    // watchdog the stream shuts down and recv fails loudly instead of
    // hanging the suite.
    let mut h = Helper::start_with_watchdog(Duration::from_secs(2));
    let fx = fixture(&h);
    h.send(obj(vec![
        ("id".into(), s("b1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("j1")),
        ("kind".into(), s("command")),
        ("argv".into(), Value::Arr(vec![s("sleep"), s("3600")])),
        ("env".into(), obj(vec![("PATH".into(), s("/usr/bin:/bin"))])),
        ("cwd".into(), s(fx.project.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join("j1.out").to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("box".into(), box_obj(&fx, &[], vec![])),
    ]));
    let reply = h.recv();
    assert_eq!(reply.get("id").and_then(Value::as_str), Some("b1"), "spawn reply: {reply:?}");
    let started = Instant::now();
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| loop {
        let _ = h.recv();
    }));
    assert!(outcome.is_err(), "recv must fail loudly once the watchdog fires");
    assert!(started.elapsed() < Duration::from_secs(60), "watchdog took {:?}", started.elapsed());
}

#[test]
fn box_admin_profile_runs_unboxed() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let target = fx.outside.join("ok.txt");
    std::fs::write(&target, "ADMINOK\n").unwrap();
    let mut boxv = box_obj(&fx, &[], vec![]);
    set_box_field(&mut boxv, "profile", s("admin"));
    set_box_field(&mut boxv, "admin", Value::Bool(true));
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["head".into(), target.to_str().unwrap().into()],
        &fx.project,
        boxv,
        |_| "deny".to_string(),
    );
    assert!(run.permissions.is_empty(), "admin profile must never ask: {:?}", run.permissions);
    assert!(run.spool.contains("ADMINOK"), "admin profile must read freely: {}", run.spool);
    assert_eq!(run.spawn_reply.get("adminProfile"), Some(&Value::Bool(true)), "spawn reply: {:?}", run.spawn_reply);
    assert_eq!(run.spawn_reply.get("boxUnavailable"), None, "spawn reply: {:?}", run.spawn_reply);
}

#[test]
fn box_python_and_git_work_in_project() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    std::process::Command::new("git")
        .args(["init", "-q"])
        .current_dir(&fx.project)
        .env("HOME", &fx.home)
        .status()
        .unwrap();
    std::fs::write(fx.project.join("f.txt"), "x\n").unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), "-c".into(), "print('PYOK')".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(run.spool.contains("PYOK"), "spool: {}", run.spool);
    let run2 = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["git".into(), "-C".into(), fx.project.to_str().unwrap().into(), "status".into(), "--porcelain".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert_eq!(run2.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", run2.spool);
    assert!(run2.spool.contains("f.txt"), "spool: {}", run2.spool);
}

#[test]
fn box_exec_outside_binary_asks() {
    use std::os::unix::fs::PermissionsExt;
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let tool = fx.home.join("tool.sh");
    std::fs::write(&tool, "#!/bin/sh\necho TOOLOK\n").unwrap();
    std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    let denied = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![tool.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(!denied.spool.contains("TOOLOK"), "spool: {}", denied.spool);
    assert_ne!(denied.exit.get("code").and_then(Value::as_i64), Some(0));

    let allowed = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec![tool.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(allowed.spool.contains("TOOLOK"), "spool: {}", allowed.spool);
}

#[test]
fn box_connect_judge_loopback_and_inet() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    // Own server: bind + connect inside one job needs no card.
    let srv = fx.project.join("srv.py");
    std::fs::write(
        &srv,
        "import socket\ns=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(1)\n\
         c=socket.create_connection(s.getsockname(),timeout=5); conn,_=s.accept(); conn.sendall(b'HELLO')\n\
         print(c.recv(16).decode())\n",
    )
    .unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), srv.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(run.spool.contains("HELLO"), "spool: {}", run.spool);
    assert!(run.permissions.is_empty(), "own loopback must not ask: {:?}", run.permissions);

    // Another program's loopback port: asks, deny refuses, allow connects.
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let cli = fx.project.join("cli.py");
    std::fs::write(
        &cli,
        format!(
            "import socket,sys\nc=socket.create_connection(('127.0.0.1',{port}),timeout=5)\nprint(c.recv(16).decode())\n"
        ),
    )
    .unwrap();
    let denied = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["python3".into(), cli.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    // Exactly one ask names the loopback port (python may also ask about
    // /run/systemd/journal/socket while reporting the failure — outside
    // unix paths ask too, by design).
    let port_asks = denied
        .permissions
        .iter()
        .filter(|p| p.get("place").and_then(Value::as_str).map(|s| s.starts_with("127.0.0.1:")).unwrap_or(false))
        .count();
    assert_eq!(port_asks, 1, "asks: {:?}", denied.permissions);
    assert!(!denied.spool.contains("PONG"), "spool: {}", denied.spool);

    let listener2 = listener;
    let serve = std::thread::spawn(move || {
        if let Ok((mut st, _)) = listener2.accept() {
            let _ = st.write_all(b"PONG\n");
        }
    });
    let allowed = run_boxed(
        &mut h,
        "b3",
        "j3",
        vec!["python3".into(), cli.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(allowed.spool.contains("PONG"), "spool: {}", allowed.spool);
    let _ = serve.join();

    // Non-loopback: asks kind website; deny is immediate (no dial).
    let inet = fx.project.join("inet.py");
    std::fs::write(
        &inet,
        "import socket\ntry:\n socket.create_connection(('203.0.113.7',81),timeout=3)\n print('CONNECTED')\nexcept OSError as e:\n print('ERR',e.errno)\n",
    )
    .unwrap();
    let run4 = run_boxed(
        &mut h,
        "b4",
        "j4",
        vec!["python3".into(), inet.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert_eq!(run4.permissions.len(), 1, "asks: {:?}", run4.permissions);
    assert_eq!(run4.permissions[0].get("kind").and_then(Value::as_str), Some("website"));
    assert!(run4.spool.contains("ERR 13"), "spool: {}", run4.spool);
    let _ = std::io::stdout().flush();
}

#[test]
fn box_abi_forced_variants() {
    let mut seen: Vec<(String, i64)> = Vec::new();
    for abi in ["4", "6", "10", "999"] {
        let mut h = Helper::start_with_env(&[
            ("HOME", "/nonexistent-home-for-abi-test".into()),
            ("RUNMYAI_TEST_LANDLOCK_ABI", abi.into()),
        ]);
        let hello = h.request(obj(vec![
            ("id".into(), s("h1")),
            ("type".into(), s("hello")),
            ("protocol".into(), n(1)),
        ]));
        let hello_abi = hello.get("landlockAbi").and_then(Value::as_i64).expect("hello landlockAbi");
        assert!(hello_abi >= 1, "abi {abi}: hello claimed {hello_abi}");
        seen.push((abi.to_string(), hello_abi));
        let fx = fixture(&h);
        std::fs::write(fx.outside.join("a.txt"), "ABI\n").unwrap();
        let run = run_boxed(
            &mut h,
            "b1",
            "j1",
            vec!["head".into(), "-1".into(), fx.outside.join("a.txt").to_str().unwrap().into()],
            &fx.project,
            box_obj(&fx, &[], vec![]),
            |_| "allow_once".to_string(),
        );
        assert!(run.spool.contains("ABI"), "abi {abi} spool: {}", run.spool);
    }
    let abi10 = seen.iter().find(|(a, _)| a == "10").unwrap().1;
    let abi999 = seen.iter().find(|(a, _)| a == "999").unwrap().1;
    assert_eq!(abi999, abi10, "forced 999 must clamp to the probed ABI: {seen:?}");
}

#[test]
fn box_cp_tree_timing() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let src = fx.project.join("tree");
    let mut count = 0usize;
    for d in 0..30 {
        let dir = src.join(format!("d{d}"));
        std::fs::create_dir_all(&dir).unwrap();
        for f in 0..50 {
            std::fs::write(dir.join(format!("f{f}.txt")), "x".repeat(100)).unwrap();
            count += 1;
        }
    }
    let started = Instant::now();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![
            "cp".into(),
            "-r".into(),
            src.to_str().unwrap().into(),
            fx.project.join("tree-copy").to_str().unwrap().into(),
        ],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    let elapsed = started.elapsed();
    eprintln!("box cp tree: {count} files in {elapsed:?}");
    assert_eq!(run.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", run.spool);
    assert!(elapsed < Duration::from_secs(60), "cp tree took {elapsed:?}");
    let copied = std::fs::read_dir(fx.project.join("tree-copy")).map(|r| r.count()).unwrap_or(0);
    assert_eq!(copied, 30);
}

// ---- Box mutations + backup-before-write (H10 T2) ----

fn manifest_lines(fx: &Fixture) -> Vec<Value> {
    let path = fx.backups.join("manifest.jsonl");
    let Ok(content) = std::fs::read_to_string(&path) else { return Vec::new() };
    content
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| term_helper::protocol::parse(l).expect("manifest line is JSON"))
        .collect()
}

#[test]
fn box_rm_outside_denied_then_allowed_with_backup() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let victim = fx.outside.join("victim.txt");
    std::fs::write(&victim, "ORIGINAL\n").unwrap();
    let denied = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["rm".into(), victim.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(victim.exists(), "denied rm must keep the file; spool: {}", denied.spool);
    assert_eq!(denied.permissions.len(), 1);
    assert_eq!(denied.permissions[0].get("kind").and_then(Value::as_str), Some("write"));

    let allowed = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["rm".into(), victim.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(!victim.exists(), "allowed rm must remove; spool: {}", allowed.spool);
    let lines = manifest_lines(&fx);
    let line = lines
        .iter()
        .find(|l| l.get("path").and_then(Value::as_str) == Some(victim.to_str().unwrap()))
        .expect("manifest line for victim");
    assert_eq!(line.get("existed").and_then(Value::as_bool), Some(true));
    let backup_rel = line.get("backup").and_then(Value::as_str).expect("backup path recorded");
    let backup_bytes = std::fs::read(fx.backups.join(backup_rel)).expect("backup copy exists");
    assert_eq!(backup_bytes, b"ORIGINAL\n");
}

#[test]
fn box_rename_over_outside_backs_up_destination() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let src = fx.project.join("new.txt");
    let dst = fx.outside.join("dst.txt");
    std::fs::write(&src, "NEW\n").unwrap();
    std::fs::write(&dst, "OLD\n").unwrap();
    let cmd = format!("mv {} {}", src.display(), dst.display());
    let denied = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["sh".into(), "-c".into(), cmd.clone()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert_eq!(std::fs::read_to_string(&dst).unwrap(), "OLD\n", "spool: {}", denied.spool);
    assert!(src.exists());

    let allowed = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["sh".into(), "-c".into(), cmd],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert_eq!(std::fs::read_to_string(&dst).unwrap(), "NEW\n", "spool: {}", allowed.spool);
    assert!(!src.exists());
    let lines = manifest_lines(&fx);
    let line = lines
        .iter()
        .find(|l| l.get("path").and_then(Value::as_str) == Some(dst.to_str().unwrap()))
        .expect("manifest line for destination");
    let backup_rel = line.get("backup").and_then(Value::as_str).expect("destination backed up");
    assert_eq!(std::fs::read(fx.backups.join(backup_rel)).unwrap(), b"OLD\n");
}

#[test]
fn box_mkdir_and_chmod_outside_with_backup() {
    use std::os::unix::fs::PermissionsExt;
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let dir = fx.outside.join("newdir");
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["mkdir".into(), dir.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(dir.is_dir(), "spool: {}", run.spool);

    let f = fx.outside.join("mode.txt");
    std::fs::write(&f, "M\n").unwrap();
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644)).unwrap();
    let run2 = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["chmod".into(), "600".into(), f.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert_eq!(run2.spool.contains("chmod"), false, "spool: {}", run2.spool);
    let mode = std::fs::metadata(&f).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600, "spool: {}", run2.spool);
    let lines = manifest_lines(&fx);
    assert!(lines.iter().any(|l| l.get("path").and_then(Value::as_str) == Some(f.to_str().unwrap())));
}

#[test]
fn box_truncate_backup_and_big_file_skipped() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let small = fx.outside.join("small.txt");
    std::fs::write(&small, "keep-me\n").unwrap();
    let trunc = fx.project.join("trunc.py");
    std::fs::write(
        &trunc,
        format!("import os\nos.truncate({:?}, 0)\n", small.to_str().unwrap()),
    )
    .unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), trunc.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert_eq!(std::fs::read(&small).unwrap(), b"", "spool: {}", run.spool);
    let lines = manifest_lines(&fx);
    let line = lines
        .iter()
        .find(|l| l.get("path").and_then(Value::as_str) == Some(small.to_str().unwrap()))
        .expect("manifest line for truncated file");
    let rel = line.get("backup").and_then(Value::as_str).expect("backup recorded");
    assert_eq!(std::fs::read(fx.backups.join(rel)).unwrap(), b"keep-me\n");

    // Over the 2 MB backup limit: operation proceeds, manifest records the skip.
    let big = fx.outside.join("big.bin");
    std::fs::write(&big, vec![b'x'; 3_000_000]).unwrap();
    let trunc2 = fx.project.join("trunc2.py");
    std::fs::write(
        &trunc2,
        format!("import os\nos.truncate({:?}, 4)\n", big.to_str().unwrap()),
    )
    .unwrap();
    let run2 = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["python3".into(), trunc2.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert_eq!(std::fs::metadata(&big).unwrap().len(), 4, "spool: {}", run2.spool);
    let lines = manifest_lines(&fx);
    let line = lines
        .iter()
        .find(|l| l.get("path").and_then(Value::as_str) == Some(big.to_str().unwrap()))
        .expect("manifest line for big file");
    assert_eq!(line.get("backup").and_then(Value::as_str), None);
    assert_eq!(line.get("skipped").and_then(Value::as_str), Some("too-large"));
}

#[test]
fn box_project_rm_needs_no_card_and_no_backup() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let f = fx.project.join("gone.txt");
    std::fs::write(&f, "x\n").unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["rm".into(), f.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(!f.exists(), "spool: {}", run.spool);
    assert!(run.permissions.is_empty(), "project rm must not ask: {:?}", run.permissions);
    assert!(manifest_lines(&fx).is_empty(), "project writes are not backed up here");
}

// ---- Review-fix tests: connect hand-in, bad addresses, other families (items 2-4, 7) ----

fn compile_c(fx: &Fixture, name: &str, src: &str) -> PathBuf {
    let src_path = fx.project.join(format!("{name}.c"));
    let bin = fx.project.join(name);
    std::fs::write(&src_path, src).unwrap();
    let status = std::process::Command::new("cc")
        .args(["-O2", "-pthread", src_path.to_str().unwrap(), "-o", bin.to_str().unwrap()])
        .status()
        .expect("cc available");
    assert!(status.success(), "cc failed for {name}");
    bin
}

#[test]
fn box_connect_swap_race_connects_judged_address() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let listener_a = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let listener_b = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port_a = listener_a.local_addr().unwrap().port();
    let port_b = listener_b.local_addr().unwrap().port();
    listener_a.set_nonblocking(true).unwrap();
    listener_b.set_nonblocking(true).unwrap();
    let prog = compile_c(
        &fx,
        "swapconnect",
        r##"
#include <arpa/inet.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <stdint.h>
struct ws { struct sockaddr_in sa; uint16_t newport; };
static void *swapper(void *arg) { struct ws *w = arg; usleep(200000); w->sa.sin_port = w->newport; return NULL; }
int main(int argc, char **argv) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    static struct ws w;
    memset(&w, 0, sizeof w);
    w.sa.sin_family = AF_INET;
    w.sa.sin_addr.s_addr = htonl(0x7f000001);
    w.sa.sin_port = htons((uint16_t)atoi(argv[1]));
    w.newport = htons((uint16_t)atoi(argv[2]));
    pthread_t th; pthread_create(&th, NULL, swapper, &w);
    int r = connect(fd, (struct sockaddr *)&w.sa, sizeof w.sa);
    pthread_join(th, NULL);
    if (r < 0) { perror("connect"); return 2; }
    struct sockaddr_in peer; socklen_t plen = sizeof peer;
    getpeername(fd, (struct sockaddr *)&peer, &plen);
    printf("PEERPORT=%u\n", ntohs(peer.sin_port));
    return 0;
}
"##,
    );
    let mut slept = false;
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![
            prog.to_str().unwrap().into(),
            port_a.to_string(),
            port_b.to_string(),
        ],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        move |_| {
            if !slept {
                slept = true;
                std::thread::sleep(Duration::from_millis(600));
            }
            "allow_once".to_string()
        },
    );
    assert!(
        run.spool.contains(&format!("PEERPORT={port_a}")),
        "must connect the judged port; spool: {}",
        run.spool
    );
    std::thread::sleep(Duration::from_millis(300));
    assert!(listener_b.accept().is_err(), "swapped port must never be connected");
    assert!(listener_a.accept().is_ok(), "judged port listener should have accepted");
    let _ = std::io::stdout().flush();
}

#[test]
fn box_connect_bad_address_refused() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let script = fx.project.join("badaddr.py");
    std::fs::write(
        &script,
        "import ctypes, socket\n\
         libc = ctypes.CDLL(None, use_errno=True)\n\
         libc.connect.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint]\n\
         libc.connect.restype = ctypes.c_int\n\
         s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)\n\
         buf = ctypes.create_string_buffer(16)\n\
         r = libc.connect(s.fileno(), buf, 0); print('LEN0', r, ctypes.get_errno())\n\
         buf[0] = 2\n\
         r = libc.connect(s.fileno(), buf, 4); print('TRUNC', r, ctypes.get_errno())\n",
    )
    .unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(run.spool.contains("LEN0 -1 13"), "spool: {}", run.spool);
    assert!(run.spool.contains("TRUNC -1 13"), "spool: {}", run.spool);
}

#[test]
fn box_other_families_ask_and_netlink_free() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let vsock = fx.project.join("vsock.py");
    std::fs::write(
        &vsock,
        "import socket\n\
         try:\n    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)\n\
         except OSError as e:\n    print('SKIP', e.errno); raise SystemExit(0)\n\
         try:\n    s.settimeout(5); s.connect((2, 1234)); print('CONNECTED')\n\
         except OSError as e:\n    print('ERR', e.errno)\n",
    )
    .unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), vsock.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    if run.spool.contains("SKIP") {
        eprintln!("vsock unavailable in this environment; family-ask asserted only where supported");
    } else {
        assert!(run.spool.contains("ERR 13"), "spool: {}", run.spool);
        assert!(
            run.permissions.iter().any(|p| p.get("kind").and_then(Value::as_str) == Some("other")),
            "asks: {:?}",
            run.permissions
        );
    }

    let netlink = fx.project.join("netlink.py");
    std::fs::write(
        &netlink,
        "import socket\ns = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 0)\ns.bind((0, 0))\nprint('NETLINK-OK')\n",
    )
    .unwrap();
    let run2 = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["python3".into(), netlink.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(run2.spool.contains("NETLINK-OK"), "spool: {}", run2.spool);
    assert!(run2.permissions.is_empty(), "netlink must not ask: {:?}", run2.permissions);
}

#[test]
fn box_proc_helper_environ_closed() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let hello = h.request(obj(vec![
        ("id".into(), s("h1")),
        ("type".into(), s("hello")),
        ("protocol".into(), n(1)),
    ]));
    let helper_pid = hello.get("helperPid").and_then(Value::as_i64).expect("helperPid") as u32;
    let fx = fixture(&h);
    let script = fx.project.join("envread.py");
    std::fs::write(
        &script,
        format!(
            "import sys\ntry:\n    data = open('/proc/{helper_pid}/environ','rb').read()\n    print('LEAKED', len(data))\nexcept OSError as e:\n    print('ERR', e.errno)\n"
        ),
    )
    .unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(!run.spool.contains("LEAKED"), "helper environ must stay closed; spool: {}", run.spool);
    assert!(run.spool.contains("ERR"), "spool: {}", run.spool);
}


// ---- Review-fix tests: x32, metadata syscalls, abi=0 (items 1, 5, 6) ----

#[test]
fn box_x32_syscalls_refused() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let f = fx.outside.join("x32.txt");
    std::fs::write(&f, "X32
").unwrap();
    let script = fx.project.join("x32.py");
    let py = format!("import ctypes, os\nlibc = ctypes.CDLL(None, use_errno=True)\nlibc.syscall.restype = ctypes.c_long\nfd = libc.syscall(0x40000000 | 257, -100, b'{}', 0, 0)\nprint('X32OPENAT', fd, ctypes.get_errno())\nif fd >= 0: os.close(fd)\n", f.to_str().unwrap());
    std::fs::write(&script, py).unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(run.spool.contains("X32OPENAT -1 1"), "x32 openat must be EPERM; spool: {}", run.spool);
}

#[test]
fn box_metadata_syscalls_judged() {
    use std::os::unix::fs::PermissionsExt;
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);

    // fchmodat2 (syscall 452) outside: deny keeps the mode, allow changes it.
    let f = fx.outside.join("meta.txt");
    std::fs::write(&f, "M\n").unwrap();
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644)).unwrap();
    let script = fx.project.join("fchmod2.py");
    let py = format!("import ctypes\nlibc = ctypes.CDLL(None, use_errno=True)\nlibc.syscall.restype = ctypes.c_long\nr = libc.syscall(452, -100, b'{}', 0o600, 0)\nprint('FCHMODAT2', r, ctypes.get_errno())\n", f.to_str().unwrap());
    std::fs::write(&script, py).unwrap();
    let denied = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(denied.spool.contains("FCHMODAT2 -1 13"), "spool: {}", denied.spool);
    assert_eq!(std::fs::metadata(&f).unwrap().permissions().mode() & 0o777, 0o644);
    let allowed = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(allowed.spool.contains("FCHMODAT2 0 0"), "spool: {}", allowed.spool);
    assert_eq!(std::fs::metadata(&f).unwrap().permissions().mode() & 0o777, 0o600);

    // setxattr outside: deny refuses, allow sets.
    let xf = fx.outside.join("xattr.txt");
    std::fs::write(&xf, "X\n").unwrap();
    let xscript = fx.project.join("xattr.py");
    let py = format!(
        "import os, sys\ntry:\n    os.setxattr(b'{}', 'user.review', b'v1')\n    print('SETXATTR-OK', os.getxattr(b'{}', 'user.review'))\nexcept OSError as e:\n    print('SETXATTR-ERR', e.errno)\n",
        xf.to_str().unwrap(),
        xf.to_str().unwrap()
    );
    std::fs::write(&xscript, py).unwrap();
    let xdenied = run_boxed(
        &mut h,
        "b3",
        "j3",
        vec!["python3".into(), xscript.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert!(xdenied.spool.contains("SETXATTR-ERR 13"), "spool: {}", xdenied.spool);
    let xallowed = run_boxed(
        &mut h,
        "b4",
        "j4",
        vec!["python3".into(), xscript.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(xallowed.spool.contains("SETXATTR-OK"), "spool: {}", xallowed.spool);
}

#[test]
fn box_no_landlock_marked_unboxed() {
    let mut h = Helper::start_with_env(&[
        ("HOME", "{DIR}/home".into()),
        ("RUNMYAI_TEST_LANDLOCK_ABI", "0".into()),
    ]);
    let hello = h.request(obj(vec![
        ("id".into(), s("h1")),
        ("type".into(), s("hello")),
        ("protocol".into(), n(1)),
    ]));
    assert_eq!(hello.get("landlockAbi").and_then(Value::as_i64), Some(0));
    let fx = fixture(&h);
    std::fs::write(fx.outside.join("free.txt"), "FREE
").unwrap();
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["head".into(), "-1".into(), fx.outside.join("free.txt").to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    // No notify-only supervision: the command runs unboxed and says so.
    assert!(run.spool.contains("FREE"), "spool: {}", run.spool);
    assert!(run.permissions.is_empty(), "unboxed must not ask: {:?}", run.permissions);
    assert_eq!(run.spawn_reply.get("boxUnavailable").and_then(Value::as_bool), Some(true));
    assert_ne!(run.spawn_reply.get("boxed").and_then(Value::as_bool), Some(true));
}


// ---- Review 2 tests: operate on the child's own socket (dup via pidfd_getfd) ----

#[test]
fn box_socket_semantics_survive() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let sock = fx.project.join("s.sock");
    let script = fx.project.join("probe.py");
    let py = format!(r#"
import socket, os, fcntl, select
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); srv.bind('{p}'); srv.listen(1)
c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c.setblocking(False)
r = c.connect_ex('{p}')
print('NB-CONNECT', r, 'nonblock-after', bool(fcntl.fcntl(c.fileno(), fcntl.F_GETFL) & os.O_NONBLOCK))
w, _, _ = select.select([], [c], [], 2)
print('WRITABLE', bool(w), 'SO_ERROR', c.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR))
try:
    c.send(b'x'); print('SENDOK')
except OSError as e:
    print('SENDERR', e.errno)
conn, _ = srv.accept(); conn.settimeout(2)
print('ACCEPTED', conn.recv(10))
t = socket.socket(); t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); t.bind(('127.0.0.1', 0))
print('REUSEADDR-after-bind', t.getsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR))
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(('127.0.0.1', 0)); port = u.getsockname()[1]
k = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); k.bind(('127.0.0.1', 0)); k.settimeout(2)
k.sendto(b'ping', ('127.0.0.1', port))
data, frm = u.recvfrom(100); print('UDP-from', frm[1], 'sender-port', k.getsockname()[1])
u.sendto(b'pong', frm)
try: print('UDP-REPLY', k.recvfrom(100)[0])
except Exception as e: print('UDP-REPLY-LOST', type(e).__name__)
"#, p = sock.to_str().unwrap());
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(&mut h, "b1", "j1", vec!["python3".into(), script.to_str().unwrap().into()], &fx.project,
        box_obj(&fx, &[], vec![]), |_| "allow_once".to_string());
    assert!(out.spool.contains("nonblock-after True"), "spool: {}", out.spool);
    assert!(out.spool.contains("SENDOK"), "spool: {}", out.spool);
    assert!(out.spool.contains("ACCEPTED b'x'"), "spool: {}", out.spool);
    assert!(out.spool.contains("SO_ERROR 0"), "spool: {}", out.spool);
    assert!(out.spool.contains("REUSEADDR-after-bind 1"), "spool: {}", out.spool);
    assert!(out.spool.contains("UDP-REPLY b'pong'"), "spool: {}", out.spool);
    // Sender port must be the socket's own bound port (same socket, not a fresh one).
    for line in out.spool.lines() {
        if let Some(rest) = line.strip_prefix("UDP-from ") {
            let nums: Vec<&str> = rest.split_whitespace().collect();
            assert_eq!(nums.first(), nums.get(2), "line: {line}");
        }
    }
}

#[test]
fn box_node_event_loop_unix_echo() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let sock = fx.project.join("node.sock");
    let script = fx.project.join("echo.js");
    std::fs::write(
        &script,
        format!(
            "const net = require('net');\n\
             const server = net.createServer((c) => {{ c.on('data', (d) => c.write(d)); }});\n\
             server.listen('{}', () => {{\n\
               const c = net.connect('{}');\n\
               c.setTimeout(4000, () => {{ console.log('TIMEOUT'); process.exit(3); }});\n\
               c.on('connect', () => c.write('hello-node\\n'));\n\
               c.on('data', (d) => {{ console.log('ECHO ' + d.toString().trim()); c.end(); server.close(); }});\n\
             }});\n",
            sock.to_str().unwrap(),
            sock.to_str().unwrap()
        ),
    )
    .unwrap();
    let started = Instant::now();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["node".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(out.spool.contains("ECHO hello-node"), "spool: {}", out.spool);
    assert_eq!(out.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", out.spool);
    assert!(started.elapsed() < Duration::from_secs(120), "node echo took {:?}", started.elapsed());
}

#[test]
fn box_scm_rights_passed_fd() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let sock = fx.project.join("rights.sock");
    std::fs::write(fx.project.join("passed.txt"), "FD42\n").unwrap();
    let script = fx.project.join("rights.py");
    let py = format!(r#"
import os, socket, struct
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); srv.bind('{p}'); srv.listen(1)
cli = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); cli.connect('{p}')
fd = os.open('{f}', os.O_RDONLY)
cli.sendmsg([b'go'], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack('i', fd))])
conn, _ = srv.accept(); conn.settimeout(3)
data, anc, flags, addr = conn.recvmsg(100, socket.CMSG_LEN(4))
got = None
for level, typ, cdata in anc:
    if level == socket.SOL_SOCKET and typ == socket.SCM_RIGHTS:
        (rfd,) = struct.unpack('i', cdata[:4])
        got = os.read(rfd, 100)
print('PASSED', got)
"#, p = sock.to_str().unwrap(), f = fx.project.join("passed.txt").to_str().unwrap());
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(out.spool.contains("PASSED b'FD42"), "spool: {}", out.spool);
}


// ---- Review 3 tests: thread ids, connected sends, worker pool, bind-port timing ----

#[test]
fn box_thread_syscalls_work() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let script = fx.project.join("thr.py");
    let py = format!(r#"
import socket, threading, os, struct
srv = socket.socket(); srv.bind(('127.0.0.1', 0)); srv.listen(8); port = srv.getsockname()[1]
def connect_thread():
    try:
        s = socket.socket(); s.connect(('127.0.0.1', port)); print('THREAD-CONNECT-OK', flush=True)
    except OSError as e: print('THREAD-CONNECT-ERR', e.errno, flush=True)
def bind_thread():
    try:
        s = socket.socket(); s.bind(('127.0.0.1', 0)); print('THREAD-BIND-OK', s.getsockname()[1] > 0, flush=True)
    except OSError as e: print('THREAD-BIND-ERR', e.errno, flush=True)
t = threading.Thread(target=connect_thread); t.start(); t.join()
t = threading.Thread(target=bind_thread); t.start(); t.join()
# sendto with an address from a second thread (UDP socket created in main)
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(('127.0.0.1', 0)); uport = u.getsockname()[1]
def sendto_thread():
    try:
        u.sendto(b'udp!', ('127.0.0.1', uport)); print('THREAD-SENDTO-OK', flush=True)
    except OSError as e: print('THREAD-SENDTO-ERR', e.errno, flush=True)
u.settimeout(3)
sender = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
def sendto_thread2():
    try:
        sender.sendto(b'udp!', ('127.0.0.1', uport)); print('THREAD-SENDTO2-OK', flush=True)
    except OSError as e: print('THREAD-SENDTO2-ERR', e.errno, flush=True)
t = threading.Thread(target=sendto_thread2); t.start()
try:
    data, frm = u.recvfrom(100); print('UDP-RECV', data, flush=True)
except OSError as e: print('UDP-RECV-ERR', e.errno, flush=True)
t.join()
# SCM_RIGHTS sendmsg from a second thread over a unix pair made in main
us = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); us.bind('{u}'); us.listen(1)
def rights_thread():
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c.connect('{u}')
        fd = os.open('{f}', os.O_RDONLY)
        c.sendmsg([b'go'], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack('i', fd))])
        print('THREAD-RIGHTS-SENT', flush=True)
    except OSError as e: print('THREAD-RIGHTS-ERR', e.errno, flush=True)
t = threading.Thread(target=rights_thread); t.start()
us.settimeout(5)
try:
    conn, _ = us.accept()
except OSError as e:
    print('ACCEPT-ERR', e.errno, flush=True); raise SystemExit(1)
conn.settimeout(3)
try:
    data, anc, flags, addr = conn.recvmsg(100, socket.CMSG_LEN(4))
    for level, typ, cdata in anc:
        if level == socket.SOL_SOCKET and typ == socket.SCM_RIGHTS:
            (rfd,) = struct.unpack('i', cdata[:4])
            print('RIGHTS-RECV', os.read(rfd, 100), flush=True)
except OSError as e: print('RIGHTS-RECV-ERR', e.errno, flush=True)
t.join()
"#, u = fx.project.join("thr.sock").to_str().unwrap(), f = fx.project.join("passed.txt").to_str().unwrap());
    std::fs::write(fx.project.join("passed.txt"), "FD42\n").unwrap();
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(&mut h, "b1", "j1", vec!["python3".into(), script.to_str().unwrap().into()], &fx.project,
        box_obj(&fx, &[], vec![]), |_| "allow_once".to_string());
    for marker in ["THREAD-CONNECT-OK", "THREAD-BIND-OK True", "THREAD-SENDTO2-OK", "UDP-RECV b'udp!'", "THREAD-RIGHTS-SENT", "RIGHTS-RECV b'FD42"] {
        assert!(out.spool.contains(marker), "missing {marker}; spool: {}", out.spool);
    }
}

#[test]
fn box_connected_sends_large() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let script = fx.project.join("bigsend.py");
    let py = format!(r#"
import socket, threading
# 4 MB sendall over loopback TCP (connected send: no address, no supervisor)
srv = socket.socket(); srv.bind(('127.0.0.1', 0)); srv.listen(1); port = srv.getsockname()[1]
got = [0]
def rd():
    c, _ = srv.accept()
    while True:
        b = c.recv(1 << 20)
        if not b: break
        got[0] += len(b)
t = threading.Thread(target=rd); t.start()
k = socket.create_connection(('127.0.0.1', port))
try:
    k.sendall(b'x' * (4 << 20)); print('SENDALL-4MB OK', flush=True)
except OSError as e: print('SENDALL-4MB ERR', e.errno, flush=True)
k.close(); t.join(); print('RECEIVED', got[0], flush=True)
# 64 MB over a project unix stream socket
us = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); us.bind('{u}'); us.listen(1)
got2 = [0]
def rd2():
    c, _ = us.accept()
    while True:
        b = c.recv(1 << 20)
        if not b: break
        got2[0] += len(b)
t2 = threading.Thread(target=rd2); t2.start()
c2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c2.connect('{u}')
try:
    c2.sendall(b'y' * (64 << 20)); print('SENDALL-64MB OK', flush=True)
except OSError as e: print('SENDALL-64MB ERR', e.errno, flush=True)
c2.close(); t2.join(); print('RECEIVED64', got2[0], flush=True)
"#, u = fx.project.join("big.sock").to_str().unwrap());
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(&mut h, "b1", "j1", vec!["python3".into(), script.to_str().unwrap().into()], &fx.project,
        box_obj(&fx, &[], vec![]), |_| "allow_once".to_string());
    assert!(out.spool.contains("SENDALL-4MB OK"), "spool: {}", out.spool);
    assert!(out.spool.contains(&format!("RECEIVED {}", 4 << 20)), "spool: {}", out.spool);
    assert!(out.spool.contains("SENDALL-64MB OK"), "spool: {}", out.spool);
    assert!(out.spool.contains(&format!("RECEIVED64 {}", 64 << 20)), "spool: {}", out.spool);
}

#[test]
fn box_blocking_connect_does_not_freeze_job() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let script = fx.project.join("blk.py");
    let py = format!(r#"
import socket, threading, time, os, sys
t0 = time.time()
srv = socket.socket(); srv.bind(('127.0.0.1', 0)); srv.listen(0); port = srv.getsockname()[1]
def b():
    time.sleep(0.5)
    open('{f}', 'w').write('x')
    print('B file write done at', round(time.time()-t0, 2), flush=True)
threading.Thread(target=b, daemon=True).start()
held = []
for i in range(4):
    s = socket.socket(); s.settimeout(None); s.connect(('127.0.0.1', port)); held.append(s)
    print('A connect', i, 'done at', round(time.time()-t0, 2), flush=True)
"#, f = fx.project.join("b.txt").to_str().unwrap());
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["timeout".into(), "12".into(), "python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    // B's write landed at ~0.5s while A's connects were still blocked.
    let b_secs: f64 = out
        .spool
        .lines()
        .find_map(|l| l.strip_prefix("B file write done at "))
        .and_then(|v| v.trim().parse().ok())
        .expect(&format!("B write line missing; spool: {}", out.spool));
    assert!(b_secs < 2.0, "B write landed at {b_secs}s; spool: {}", out.spool);
    assert!(fx.project.join("b.txt").exists());
    assert_eq!(out.exit.get("code").and_then(Value::as_i64), Some(124), "spool: {}", out.spool);
}

#[test]
fn box_bind_port_recorded_only_on_success() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    // Occupy a port outside the job; the job's bind to it must fail, and a
    // later connect to it must ask (not be treated as the job's own port).
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let script = fx.project.join("bindport.py");
    let py = format!(r#"
import socket
s = socket.socket()
try:
    s.bind(('127.0.0.1', {port})); print('BIND-UNEXPECTED-OK', flush=True)
except OSError as e: print('BIND-FAILED', e.errno, flush=True)
c = socket.socket(); c.settimeout(3)
try:
    c.connect(('127.0.0.1', {port})); print('CONNECT-UNEXPECTED-OK', flush=True)
except OSError as e: print('CONNECT-ERR', e.errno, flush=True)
"#);
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(&mut h, "b1", "j1", vec!["python3".into(), script.to_str().unwrap().into()], &fx.project,
        box_obj(&fx, &[], vec![]), |_| "deny".to_string());
    assert!(out.spool.contains("BIND-FAILED 98"), "spool: {}", out.spool);
    assert!(
        out.permissions.iter().any(|p| p.get("place").and_then(Value::as_str) == Some(&format!("127.0.0.1:{port}"))),
        "connect to a merely-attempted port must ask; asks: {:?}",
        out.permissions
    );
}


// ---- Review 4 tests: PIDFD_THREAD fallback, per-call perform threads ----

#[test]
fn box_thread_after_leader_exit_connects() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let prog = compile_c(
        &fx,
        "leaderexit",
        r##"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
static int port;
static void *worker(void *arg) {
    // Wait until the leader pid is gone from /proc (reaped), so only the
    // PIDFD_THREAD fallback in grab_fd can reach this thread's sockets.
    char buf[256];
    int tgid = 0;
    FILE *f = fopen("/proc/self/status", "r");
    if (f) {
        while (fgets(buf, sizeof buf, f)) {
            if (sscanf(buf, "Tgid: %d", &tgid) == 1) break;
        }
        fclose(f);
    }
    char procpath[64];
    snprintf(procpath, sizeof procpath, "/proc/%d", tgid);
    for (int i = 0; i < 200 && access(procpath, F_OK) == 0; i++) usleep(10000);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa; memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(0x7f000001);
    sa.sin_port = htons((uint16_t)port);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) == 0) {
        printf("WORKER-CONNECT-OK\n");
    } else {
        printf("WORKER-CONNECT-ERR %d\n", errno);
    }
    fflush(stdout);
    return NULL;
}
int main(void) {
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa; memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(0x7f000001);
    sa.sin_port = 0;
    bind(srv, (struct sockaddr *)&sa, sizeof sa);
    listen(srv, 8);
    socklen_t len = sizeof sa;
    getsockname(srv, (struct sockaddr *)&sa, &len);
    port = ntohs(sa.sin_port);
    pthread_t th;
    pthread_create(&th, NULL, worker, NULL);
    pthread_exit(NULL);
    return 0;
}
"##,
    );
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![prog.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(out.spool.contains("WORKER-CONNECT-OK"), "spool: {}", out.spool);
}

#[test]
fn box_many_hanging_connects_do_not_starve_next() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let script = fx.project.join("manyconn.py");
    let py = r#"
import socket, threading, time, os
t0 = time.time()
full = socket.socket(); full.bind(('127.0.0.1', 0)); full.listen(0); fport = full.getsockname()[1]
norm = socket.socket(); norm.bind(('127.0.0.1', 0)); norm.listen(8); nport = norm.getsockname()[1]
def hang():
    try:
        s = socket.socket(); s.connect(('127.0.0.1', fport))
    except OSError:
        pass
threads = [threading.Thread(target=hang, daemon=True) for _ in range(6)]
for t in threads: t.start()
time.sleep(1.0)
s = socket.socket(); s.settimeout(5)
try:
    s.connect(('127.0.0.1', nport))
    print('SEVENTH-OK at', round(time.time()-t0, 2), flush=True)
except OSError as e:
    print('SEVENTH-ERR', e.errno, 'at', round(time.time()-t0, 2), flush=True)
os._exit(0)
"#;
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    let secs: f64 = out
        .spool
        .lines()
        .find_map(|l| l.strip_prefix("SEVENTH-OK at "))
        .and_then(|v| v.trim().parse().ok())
        .expect(&format!("seventh connect did not succeed; spool: {}", out.spool));
    assert!(secs < 2.5, "seventh connect took {secs}s; spool: {}", out.spool);
}


// ---- H10-T3 gate tests ----

fn gate_log(h: &Helper) -> String {
    std::fs::read_to_string(h.dir.join("agent").join("gate.log")).unwrap_or_default()
}

fn box_obj_offline(fx: &Fixture) -> Value {
    obj(vec![
        ("version".into(), n(1)),
        ("profile".into(), s("ask")),
        ("projectRoots".into(), Value::Arr(vec![s(fx.project.to_str().unwrap())])),
        ("tmpDir".into(), s(fx.tmp.to_str().unwrap())),
        ("backupDir".into(), s(fx.backups.to_str().unwrap())),
        ("denyPaths".into(), Value::Arr(vec![])),
        ("preallowed".into(), Value::Arr(vec![])),
        ("offline".into(), Value::Bool(true)),
    ])
}

#[test]
fn box_gate_curl_allowed_and_denied() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let allowed = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["curl".into(), "-sS".into(), "--max-time".into(), "20".into(), "https://example.com".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(allowed.spool.contains("Example Domain"), "spool: {}", allowed.spool);
    assert!(allowed.permissions.iter().any(|p| p.get("host").and_then(Value::as_str) == Some("example.com")), "asks: {:?}", allowed.permissions);
    assert!(gate_log(&h).contains("example.com"), "gate.log: {}", gate_log(&h));

    let denied = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec!["curl".into(), "-sS".into(), "--max-time".into(), "20".into(), "https://example.com".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    assert_ne!(denied.exit.get("code").and_then(Value::as_i64), Some(0), "curl must fail on deny; spool: {}", denied.spool);
    assert!(denied.permissions.iter().any(|p| p.get("host").and_then(Value::as_str) == Some("example.com")), "asks: {:?}", denied.permissions);
    assert!(gate_log(&h).contains("deny"), "gate.log: {}", gate_log(&h));
}

#[test]
fn box_gate_two_jobs_own_cards() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let spool_dir = h.spool_dir();
    let spawn = |id: &str, job: &str| {
        obj(vec![
            ("id".into(), s(id)),
            ("type".into(), s("spawn")),
            ("jobId".into(), s(job)),
            ("kind".into(), s("command")),
            ("argv".into(), Value::Arr(vec![s("curl"), s("-sS"), s("--max-time"), s("20"), s("https://example.com")])),
            ("env".into(), obj(vec![("PATH".into(), s("/usr/bin:/bin"))])),
            ("cwd".into(), s(fx.project.to_str().unwrap())),
            ("spoolPath".into(), s(spool_dir.join(format!("{job}.out")).to_str().unwrap())),
            ("cols".into(), n(120)),
            ("rows".into(), n(30)),
            ("box".into(), box_obj(&fx, &[], vec![])),
        ])
    };
    h.send(spawn("b1", "j1"));
    // Wait until j1's first ask appears (proves j1 is in flight), then spawn j2.
    let first = h.recv_until(|v| v.get("type").and_then(Value::as_str) == Some("permission_request"));
    assert_eq!(first.get("jobId").and_then(Value::as_str), Some("j1"));
    h.send(spawn("b2", "j2"));
    // Answer one ask at a time as they come: j1's website ask is denied,
    // everything else (file reads, j2's website ask) is allowed. The first
    // captured ask may be a file read; capture website asks per job first.
    let mut website_asks: Vec<Value> = vec![first.clone()];
    let mut exits: Vec<Value> = Vec::new();
    let answer_one = |h: &mut Helper, ev: &Value| {
        let is_j1_website = ev.get("jobId").and_then(Value::as_str) == Some("j1")
            && matches!(ev.get("kind").and_then(Value::as_str), Some("website") | Some("send") | Some("account"));
        h.send(obj(vec![
            ("type".into(), s("permission_reply")),
            ("permissionId".into(), ev.get("id").cloned().unwrap_or(Value::Null)),
            ("decision".into(), s(if is_j1_website { "deny" } else { "allow_once" })),
        ]));
    };
    // Collect j2's website ask while answering others, until both website asks seen.
    let mut j2_website_seen = false;
    answer_one(&mut h, &first);
    while exits.len() < 2 {
        let v = h.recv();
        if v.get("type").and_then(Value::as_str) == Some("permission_request") {
            if v.get("jobId").and_then(Value::as_str) == Some("j2")
                && matches!(v.get("kind").and_then(Value::as_str), Some("website"))
            {
                j2_website_seen = true;
            }
            if matches!(v.get("kind").and_then(Value::as_str), Some("website") | Some("send") | Some("account")) {
                website_asks.push(v.clone());
            }
            answer_one(&mut h, &v);
        }
        if v.get("type").and_then(Value::as_str) == Some("exit") {
            exits.push(v);
        }
    }
    assert!(j2_website_seen, "j2 website ask never seen");
    assert!(
        website_asks.iter().any(|a| a.get("jobId").and_then(Value::as_str) == Some("j1") && a.get("host").and_then(Value::as_str) == Some("example.com")),
        "j1 website ask missing: {website_asks:?}"
    );
    assert!(
        website_asks.iter().any(|a| a.get("jobId").and_then(Value::as_str) == Some("j2") && a.get("host").and_then(Value::as_str) == Some("example.com")),
        "j2 website ask missing: {website_asks:?}"
    );
    let _ = &website_asks;
    let mut snap = |job: &str| {
        let r = h.request(obj(vec![
            ("id".into(), s("snap")),
            ("type".into(), s("snapshot")),
            ("jobId".into(), s(job)),
            ("maxBytes".into(), n(1_000_000)),
        ]));
        r.get("dataB64").and_then(Value::as_str).map(|b| String::from_utf8_lossy(&b64_decode(b).unwrap_or_default()).into_owned()).unwrap_or_default()
    };
    assert!(!snap("j1").contains("Example Domain"), "denied job must not fetch");
    assert!(snap("j2").contains("Example Domain"), "allowed job must fetch");
}

#[test]
fn box_gate_git_ls_remote_https() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["git".into(), "ls-remote".into(), "https://github.com/git/git".into(), "HEAD".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(
        out.spool.lines().any(|l| l.trim().len() >= 40 && l.trim().chars().take(40).all(|c| c.is_ascii_hexdigit())),
        "ls-remote HEAD line missing; spool: {}",
        out.spool
    );
}

#[test]
fn box_ssh_shim_splices_to_local_server() {
    use std::io::Read as _;
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let banner = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    let banner_c = std::sync::Arc::clone(&banner);
    let server = std::thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            if let Ok((mut st, _)) = listener.accept() {
                let mut buf = [0u8; 64];
                if let Ok(n) = st.read(&mut buf) {
                    *banner_c.lock().unwrap() = String::from_utf8_lossy(&buf[..n]).into_owned();
                }
                drop(st);
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    });
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![
            "ssh".into(),
            "-T".into(),
            "-o".into(),
            "BatchMode=yes".into(),
            "-o".into(),
            "StrictHostKeyChecking=no".into(),
            "-p".into(),
            port.to_string(),
            "127.0.0.1".into(),
        ],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    let _ = server.join();
    assert!(banner.lock().unwrap().starts_with("SSH-"), "echo fixture must receive the ssh banner through the shim+gate splice; spool: {}", out.spool);
}

#[test]
fn box_node_fetch_through_gate() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![
            "node".into(),
            "-e".into(),
            "fetch('https://example.com').then(r=>console.log('STATUS',r.status)).catch(e=>console.log('FETCH-ERR', e.message))".into(),
        ],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    let plain: String = out.spool.chars().filter(|c| *c != '\u{1b}').collect();
    assert!(plain.contains("STATUS") && plain.contains("200"), "spool: {}", out.spool);
    assert!(
        out.permissions.iter().any(|p| p.get("host").and_then(Value::as_str) == Some("example.com")),
        "card must name the hostname; asks: {:?}",
        out.permissions
    );
}

#[test]
fn box_raw_socket_public_allow_connects() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let script = fx.project.join("rawconn.py");
    std::fs::write(
        &script,
        "import socket\ns = socket.create_connection(('example.com', 80), timeout=10)\nprint('CONNECTED', s.getpeername())\n",
    )
    .unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(out.spool.contains("CONNECTED"), "spool: {}", out.spool);
}

#[test]
fn box_offline_gate_and_judge_refuse_without_card() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["curl".into(), "-sS".into(), "--max-time".into(), "15".into(), "https://example.com".into()],
        &fx.project,
        box_obj_offline(&fx),
        |_| "allow_once".to_string(),
    );
    assert_ne!(out.exit.get("code").and_then(Value::as_i64), Some(0), "offline curl must fail; spool: {}", out.spool);
    // No NETWORK card offline (file-read asks from curl's startup are fine).
    assert!(
        out.permissions
            .iter()
            .all(|p| !matches!(p.get("kind").and_then(Value::as_str), Some("website") | Some("send") | Some("account"))),
        "offline must not card for network: {:?}",
        out.permissions
    );
    assert!(gate_log(&h).contains("offline"), "gate.log: {}", gate_log(&h));

    // Loopback stays reachable offline (direct, via no_proxy).
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let lport = listener.local_addr().unwrap().port();
    let serve = std::thread::spawn(move || {
        use std::io::Read as _;
        if let Ok((mut st, _)) = listener.accept() {
            let mut buf = [0u8; 1024];
            let _ = st.read(&mut buf);
            let _ = st.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
        }
    });
    let local = run_boxed(
        &mut h,
        "b2",
        "j2",
        vec![
            "curl".into(),
            "-sS".into(),
            "--max-time".into(),
            "10".into(),
            format!("http://127.0.0.1:{lport}/").into(),
        ],
        &fx.project,
        box_obj_offline(&fx),
        |_| "allow_once".to_string(),
    );
    assert!(local.spool.contains("hello"), "loopback must work offline; spool: {}", local.spool);
    let _ = serve.join();
}

#[test]
fn box_npm_view_through_gate() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let cache = fx.tmp.join("npm-cache");
    let boxv = box_obj(&fx, &[], vec![]);
    let out = run_boxed_env(
        &mut h,
        "b1",
        "j1",
        vec!["npm".into(), "view".into(), "is-number".into(), "version".into()],
        &fx.project,
        boxv,
        &[("npm_config_cache".to_string(), cache.to_str().unwrap().to_string())],
        |_| "allow_once".to_string(),
    );
    // npm's spinner glues escape junk around the version; look for a
    // digit.digit.digit token anywhere in the output.
    let has_version = out.spool.split(|c: char| !(c.is_ascii_digit() || c == '.')).any(|tok| {
        let parts: Vec<&str> = tok.split('.').collect();
        parts.len() == 3 && parts.iter().all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))
    });
    assert!(has_version, "version line missing; spool: {}", out.spool);
    fn count_files(dir: &std::path::Path) -> usize {
        let mut n = 0;
        if let Ok(rd) = std::fs::read_dir(dir) {
            for e in rd.flatten() {
                if e.path().is_dir() {
                    n += count_files(&e.path());
                } else {
                    n += 1;
                }
            }
        }
        n
    }
    assert_eq!(count_files(&fx.home), 0, "nothing may be written under HOME");
}


// ---- Review 3 (gate) tests: loopback/resolved-local judging, log columns, keep-alive ----

fn serve_http_once(body: &'static str) -> u16 {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        use std::io::Read as _;
        if let Ok((mut st, _)) = listener.accept() {
            let mut buf = [0u8; 8192];
            let _ = st.read(&mut buf);
            let resp = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len());
            let _ = st.write_all(resp.as_bytes());
        }
    });
    port
}

#[test]
fn box_gate_loopback_target_asks_and_own_port_free() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    // A listener the job did NOT open, reached through the gate: asks.
    let other_port = serve_http_once("OTHEROK");
    let script = fx.project.join("lb.py");
    let py = format!(r#"
import os, subprocess, socket, threading
# Own server bound by this job, reached through the gate: no card.
srv = socket.socket(); srv.bind(('127.0.0.1', 0)); srv.listen(1); own_port = srv.getsockname()[1]
def serve():
    c, _ = srv.accept(); c.recv(4096); c.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello'); c.close()
threading.Thread(target=serve, daemon=True).start()
gate = os.environ['RUNMYAI_GATE_PORT']
r = subprocess.run(['curl', '-sS', '--max-time', '10', '--noproxy', '', '-x', f'http://127.0.0.1:GATEPORT', f'http://127.0.0.1:OWNPORT/'], capture_output=True, text=True)
print('OWN-VIA-GATE', r.returncode, r.stdout.strip(), flush=True)
# Someone else's loopback listener through the gate: cards (place names this PC).
r2 = subprocess.run(['curl', '-sS', '--max-time', '10', '--noproxy', '', '-x', f'http://127.0.0.1:GATEPORT', 'http://127.0.0.1:{other}/'], capture_output=True, text=True)
print('OTHER-VIA-GATE', r2.returncode, r2.stdout.strip(), flush=True)
"#, other = other_port);
    let py = py.replace("GATEPORT", "{gate}").replace("OWNPORT", "{own_port}");
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |ev| {
            // Deny only the other-loopback ask; allow reads and the rest.
            let place = ev.get("place").and_then(Value::as_str).unwrap_or("");
            if place.contains("(this PC)") {
                "deny".to_string()
            } else {
                "allow_once".to_string()
            }
        },
    );
    assert!(out.spool.contains("OWN-VIA-GATE 0 hello"), "own server via gate must work card-free; spool: {}", out.spool);
    let other_asks: Vec<&Value> = out
        .permissions
        .iter()
        .filter(|p| p.get("place").and_then(Value::as_str).map(|s| s.contains("(this PC)")).unwrap_or(false))
        .collect();
    assert_eq!(other_asks.len(), 1, "exactly one this-PC ask expected: {:?}", out.permissions);
    assert_ne!(out.exit.get("code").and_then(Value::as_i64), Some(99));
    assert!(out.spool.contains("OTHER-VIA-GATE"), "spool: {}", out.spool);
    assert!(!out.spool.contains("OTHEROK"), "denied loopback target must not answer; spool: {}", out.spool);
    assert!(gate_log(&h).contains("(this PC)") || gate_log(&h).contains("127.0.0.1"), "gate.log: {}", gate_log(&h));
}

#[test]
fn box_gate_resolved_local_classification() {
    let mut h = Helper::start_with_env(&[
        ("HOME", "{DIR}/home".into()),
        ("RUNMYAI_GATE_TEST_HOSTS", "evil.example=127.0.0.1,priv.example=192.168.77.7".into()),
    ]);
    let fx = fixture(&h);
    let other_port = serve_http_once("EVILOK");
    let script = fx.project.join("evil.py");
    let py = format!(
        "import os, subprocess\n\
         gate = os.environ['RUNMYAI_GATE_PORT']\n\
         for url in ['http://evil.example:{p}/', 'http://priv.example/', 'http://192.168.77.7/']:\n\
         \x20   r = subprocess.run(['curl', '-sS', '--max-time', '10', '--noproxy', '', '-x', f'http://127.0.0.1:{{gate}}', url], capture_output=True, text=True)\n\
         \x20   print('URLRES', url, r.returncode, r.stdout.strip()[:40], flush=True)\n",
        p = other_port
    );
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |ev| {
            // Allow the loopback-resolved name (its listener is ours to test
            // with), deny the private ones.
            let place = ev.get("place").and_then(Value::as_str).unwrap_or("");
            if place.contains("127.0.0.1") {
                "allow_once".to_string()
            } else {
                "deny".to_string()
            }
        },
    );
    // evil.example -> 127.0.0.1:<other_port>: asked as other with the resolved address named, then connected.
    assert!(
        out.permissions.iter().any(|p| p.get("place").and_then(Value::as_str) == Some("evil.example -> 127.0.0.1 (this PC)")),
        "asks: {:?}",
        out.permissions
    );
    assert!(out.spool.contains("EVILOK"), "allowed resolved-loopback must connect; spool: {}", out.spool);
    // priv.example -> 192.168.77.7 and the literal: asked naming the local network, denied.
    assert!(
        out.permissions.iter().any(|p| p.get("place").and_then(Value::as_str) == Some("priv.example -> 192.168.77.7 (your local network)")),
        "asks: {:?}",
        out.permissions
    );
    assert!(
        out.permissions.iter().any(|p| p.get("place").and_then(Value::as_str) == Some("192.168.77.7:80 (your local network)")),
        "asks: {:?}",
        out.permissions
    );
    assert!(!out.spool.contains("URLRES http://priv.example 0"), "spool: {}", out.spool);
}

#[test]
fn box_gate_log_upload_lands_in_up() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        use std::io::Read as _;
        if let Ok((mut st, _)) = listener.accept() {
            let mut buf = [0u8; 65536];
            let mut total = 0usize;
            // Read until the declared Content-Length body arrived (script sends 10000).
            while total < 10_000 {
                match st.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        total += n;
                        if total >= 10_000 {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
            let _ = st.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        }
    });
    let script = fx.project.join("up.py");
    let py = format!(r#"
import os, subprocess
gate = os.environ['RUNMYAI_GATE_PORT']
body = b'x' * 10000
r = subprocess.run(['curl', '-sS', '--max-time', '15', '--noproxy', '', '-x', f'http://127.0.0.1:{{gate}}', '-T', '-', 'http://127.0.0.1:{port}/up'], input=body, capture_output=True)
print('PUT-RESULT', r.returncode, flush=True)
"#);
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(out.spool.contains("PUT-RESULT 0"), "spool: {}", out.spool);
    let log = gate_log(&h);
    let line = log.lines().find(|l| l.contains("decision=loopback") || format!("127.0.0.1:{port}").len() > 0 && l.contains(&format!(":{port} "))).expect(&format!("gate line missing: {log}"));
    let up: u64 = line
        .split_whitespace()
        .find_map(|tok| tok.strip_prefix("up="))
        .and_then(|v| v.parse().ok())
        .expect(&format!("up column missing: {line}"));
    assert!(up >= 10_000, "upload bytes must land in up; line: {line}");
}

#[test]
fn box_gate_plain_http_keepalive_is_cut() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    fn serve_keepalive(body: &'static str, log: std::sync::Arc<std::sync::Mutex<Vec<String>>>) -> u16 {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            use std::io::Read as _;
            if let Ok((mut st, _)) = listener.accept() {
                let mut buf: Vec<u8> = Vec::new();
                let mut chunk = [0u8; 4096];
                loop {
                    match st.read(&mut chunk) {
                        Ok(0) => break,
                        Ok(n) => {
                            buf.extend_from_slice(&chunk[..n]);
                            while let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                                let head = String::from_utf8_lossy(&buf[..pos]).into_owned();
                                let first = head.lines().next().unwrap_or("").to_string();
                                let close = head.to_ascii_lowercase().contains("connection: close");
                                log.lock().unwrap().push(first);
                                buf.drain(..pos + 4);
                                let resp = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len());
                                if st.write_all(resp.as_bytes()).is_err() {
                                    return;
                                }
                                if close {
                                    return;
                                }
                            }
                        }
                        Err(_) => break,
                    }
                }
            }
        });
        port
    }
    let log_a = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let port_a = serve_keepalive("HOSTA", log_a.clone());
    let port_b = serve_keepalive("HOSTB", std::sync::Arc::new(std::sync::Mutex::new(Vec::new())));
    let script = fx.project.join("keepalive.py");
    let py = format!(r#"
import os, socket
gate = int(os.environ['RUNMYAI_GATE_PORT'])
s = socket.create_connection(('127.0.0.1', gate)); s.settimeout(5)
s.sendall(b'GET http://127.0.0.1:{a}/one HTTP/1.1\r\nHost: 127.0.0.1:{a}\r\nConnection: keep-alive\r\n\r\n')
resp = b''
while b'HOSTA' not in resp:
    chunk = s.recv(4096)
    if not chunk: break
    resp += chunk
print('FIRST', b'HOSTA' in resp, flush=True)
try:
    s.sendall(b'GET http://127.0.0.1:{b}/two HTTP/1.1\r\nHost: 127.0.0.1:{b}\r\n\r\n')
    resp2 = s.recv(4096)
    print('SECOND-ON-SAME', resp2[:60], flush=True)
except OSError as e:
    print('SECOND-CLOSED', e.errno, flush=True)
# A fresh connection gets its own judgement and reaches B.
s2 = socket.create_connection(('127.0.0.1', gate)); s2.settimeout(5)
s2.sendall(b'GET http://127.0.0.1:{b}/two HTTP/1.1\r\nHost: 127.0.0.1:{b}\r\n\r\n')
resp3 = b''
while b'HOSTB' not in resp3:
    chunk = s2.recv(4096)
    if not chunk: break
    resp3 += chunk
print('SECOND-FRESH', b'HOSTB' in resp3, flush=True)
"#, a = port_a, b = port_b);
    std::fs::write(&script, py).unwrap();
    let out = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec!["python3".into(), script.to_str().unwrap().into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(out.spool.contains("FIRST True"), "spool: {}", out.spool);
    assert!(
        out.spool.contains("SECOND-CLOSED") || out.spool.contains("SECOND-ON-SAME b''"),
        "second request on the kept-alive socket must not reach B unjudged; spool: {}",
        out.spool
    );
    assert!(!out.spool.contains("HOSTB' in resp2") && !out.spool.lines().any(|l| l.contains("SECOND-ON-SAME") && l.contains("HOSTB")), "spool: {}", out.spool);
    assert!(out.spool.contains("SECOND-FRESH True"), "spool: {}", out.spool);
    let a_requests = log_a.lock().unwrap().clone();
    assert_eq!(a_requests.len(), 1, "second request must not reach host A unjudged: {a_requests:?}");
}

#[test]
fn unknown_job_is_an_error_reply() {
    let mut h = Helper::start();
    let reply = h.request(obj(vec![
        ("id".into(), s("x1")),
        ("type".into(), s("snapshot")),
        ("jobId".into(), s("nope")),
        ("maxBytes".into(), n(10)),
    ]));
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(false));
    assert!(reply.get("error").and_then(Value::as_str).unwrap().contains("unknown job"));
}

// ---- Service proxies + masking (H10 T4a) ----

fn write_script(h: &Helper, name: &str, src: &str) -> PathBuf {
    let p = h.dir.join(name);
    std::fs::write(&p, src).unwrap();
    p
}

fn wait_for_path(p: &PathBuf) {
    let deadline = Instant::now() + Duration::from_secs(120);
    while !p.exists() {
        assert!(Instant::now() < deadline, "socket {} never appeared", p.display());
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// A stand-in "real" service socket pair (wayland-0, pipewire-0): echoes
/// every chunk back prefixed with `ECHO:`.
const ECHO_SERVER: &str = r#"
import socket, sys, threading
def serve(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(path)
    s.listen(8)
    while True:
        c, _ = s.accept()
        def handle(c):
            try:
                while True:
                    d = c.recv(4096)
                    if not d: break
                    c.sendall(b"ECHO:" + d)
            except OSError:
                pass
            finally:
                c.close()
        threading.Thread(target=handle, args=(c,), daemon=True).start()
for p in sys.argv[1:]:
    threading.Thread(target=serve, args=(p,), daemon=True).start()
import time
while True: time.sleep(60)
"#;

/// A fake Docker daemon socket: answers any HTTP request with a marker body.
const DOCKER_SERVER: &str = r#"
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(8)
BODY = b"FAKE-DOCKER-OK"
while True:
    c, _ = s.accept()
    try:
        c.settimeout(3)
        data = b""
        while b"\r\n\r\n" not in data and len(data) < 65536:
            chunk = c.recv(4096)
            if not chunk: break
            data += chunk
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " +
                  str(len(BODY)).encode() + b"\r\nConnection: close\r\n\r\n" + BODY)
    except OSError:
        pass
    finally:
        c.close()
"#;

/// Answer closure for the service tests: plain reads are allowed (the caller
/// decides everything else), so the program under test actually starts.
fn read_allow(other: &str) -> impl FnMut(&Value) -> String {
    let other = other.to_string();
    move |p: &Value| {
        if p.get("kind").and_then(Value::as_str) == Some("read") {
            "allow_once".to_string()
        } else {
            other.clone()
        }
    }
}

fn spawn_py(h: &Helper, name: &str, src: &str, args: &[&str]) -> Child {
    let script = write_script(h, name, src);
    let mut cmd = Command::new("python3");
    cmd.arg(&script);
    for a in args {
        cmd.arg(a);
    }
    cmd.stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    cmd.spawn().expect("spawn python stand-in")
}

#[test]
fn svc_ssh_agent_proxy_lists_fixture_key() {
    // The "real" agent: a throwaway ssh-agent with one generated fixture key.
    let scratch = std::env::temp_dir().join(format!("runmyai-th-ssh-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&scratch);
    std::fs::create_dir_all(&scratch).unwrap();
    let sock = scratch.join("agent.sock");
    let key = scratch.join("id_fixture");
    let agent_out = Command::new("ssh-agent").arg("-a").arg(&sock).output().expect("ssh-agent");
    let agent_text = String::from_utf8_lossy(&agent_out.stdout).into_owned();
    let agent_pid: i64 = agent_text
        .split("SSH_AGENT_PID=")
        .nth(1)
        .and_then(|t| t.trim().split(|c: char| !c.is_ascii_digit()).next())
        .and_then(|t| t.parse().ok())
        .expect("ssh-agent pid");
    let _ = Command::new("ssh-keygen")
        .args(["-t", "ed25519", "-f"])
        .arg(&key)
        .args(["-N", "", "-C", "fixture-key"])
        .output()
        .unwrap();
    let add = Command::new("ssh-add")
        .arg(&key)
        .env("SSH_AUTH_SOCK", &sock)
        .output()
        .unwrap();
    assert!(add.status.success(), "ssh-add: {}", String::from_utf8_lossy(&add.stderr));

    let mut h = Helper::start_with_env(&[("SSH_AUTH_SOCK", sock.to_str().unwrap().to_string())]);
    let fx = fixture(&h);
    let run = run_boxed(
        &mut h,
        "s1",
        "j1",
        vec!["ssh-add".into(), "-l".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("deny"),
    );
    let _ = Command::new("kill").arg(agent_pid.to_string()).output();
    assert!(
        run.permissions.iter().all(|p| p.get("kind").and_then(Value::as_str) == Some("read")),
        "ssh-agent itself is card-free (only plain reads asked): {:?}",
        run.permissions
    );
    assert!(run.spool.contains("fixture-key"), "spool: {}", run.spool);
    let _ = std::fs::remove_dir_all(&scratch);
}

#[test]
fn svc_docker_proxy_cards_then_pumps() {
    let probe = Helper::start();
    let dsock = probe.dir.join("docker.sock");
    let mut server = spawn_py(&probe, "docker_server.py", DOCKER_SERVER, &[dsock.to_str().unwrap()]);
    wait_for_path(&dsock);
    // probe stays alive until the test ends (its Drop removes the dir).
    let _probe_keep = probe;

    let mut h = Helper::start_with_env(&[("DOCKER_HOST", format!("unix://{}", dsock.display()))]);
    let fx = fixture(&h);
    let argv = || {
        vec![
            "sh".to_string(),
            "-c".to_string(),
            "curl -s --unix-socket \"${DOCKER_HOST#unix://}\" http://localhost/version; echo; echo CURL_EXIT:$?".to_string(),
        ]
    };
    let denied = run_boxed(&mut h, "d1", "j1", argv(), &fx.project, box_obj(&fx, &[], vec![]), read_allow("deny"));
    assert!(!denied.spool.contains("FAKE-DOCKER-OK"), "denied spool must not reach docker: {}", denied.spool);
    assert!(
        denied.permissions.iter().any(|p| p.get("kind").and_then(Value::as_str) == Some("run")),
        "docker asks kind run: {:?}",
        denied.permissions
    );
    let allowed = run_boxed(&mut h, "d2", "j2", argv(), &fx.project, box_obj(&fx, &[], vec![]), read_allow("allow_once"));
    assert!(allowed.spool.contains("FAKE-DOCKER-OK"), "allowed spool: {}", allowed.spool);

    let _ = server.kill();
    let _ = server.wait();
}

#[test]
fn svc_wayland_and_pipewire_proxy_cards() {
    let probe = Helper::start();
    let realxdg = probe.dir.join("realxdg");
    std::fs::create_dir_all(&realxdg).unwrap();
    let wsock = realxdg.join("wayland-0");
    let psock = realxdg.join("pipewire-0");
    let mut server = spawn_py(
        &probe,
        "echo_server.py",
        ECHO_SERVER,
        &[wsock.to_str().unwrap(), psock.to_str().unwrap()],
    );
    wait_for_path(&wsock);
    wait_for_path(&psock);
    let xdg = realxdg.to_str().unwrap().to_string();
    // probe stays alive until the test ends (its Drop removes the dir).
    let _probe_keep = probe;

    let mut h = Helper::start_with_env(&[("XDG_RUNTIME_DIR", xdg)]);
    let fx = fixture(&h);
    let client = |what: &str, path_expr: &str| {
        vec![
            "python3".to_string(),
            "-c".to_string(),
            format!(
                "import socket,os\ns=socket.socket(socket.AF_UNIX)\ns.settimeout(3)\ntry:\n p={path_expr}\n s.connect(p); s.sendall(b'{what}'); print('RECV:'+s.recv(1024).decode())\nexcept Exception as e:\n print('REFUSED')\n"
            ),
        ]
    };
    let wdeny = run_boxed(
        &mut h,
        "w1",
        "j1",
        client("ping-wayland", "os.path.join(os.environ['XDG_RUNTIME_DIR'], os.environ['WAYLAND_DISPLAY'])"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("deny"),
    );
    assert!(wdeny.spool.contains("REFUSED"), "wayland denied spool: {}", wdeny.spool);
    assert!(
        wdeny.permissions.iter().any(|p| p.get("kind").and_then(Value::as_str) == Some("window")),
        "wayland asks kind window: {:?}",
        wdeny.permissions
    );
    let wallow = run_boxed(
        &mut h,
        "w2",
        "j2",
        client("ping-wayland", "os.path.join(os.environ['XDG_RUNTIME_DIR'], os.environ['WAYLAND_DISPLAY'])"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("allow_once"),
    );
    assert!(wallow.spool.contains("RECV:ECHO:ping-wayland"), "wayland allowed spool: {}", wallow.spool);

    let pallow = run_boxed(
        &mut h,
        "p1",
        "j3",
        client("ping-pipewire", "os.path.join(os.environ['PIPEWIRE_RUNTIME_DIR'],'pipewire-0')"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("allow_once"),
    );
    assert!(pallow.spool.contains("RECV:ECHO:ping-pipewire"), "pipewire spool: {}", pallow.spool);
    assert!(
        pallow.permissions.iter().any(|p| p.get("kind").and_then(Value::as_str) == Some("device")),
        "pipewire asks kind device: {:?}",
        pallow.permissions
    );

    let _ = server.kill();
    let _ = server.wait();
}

#[test]
fn svc_direct_real_bus_still_refused() {
    let xdg = std::env::var("XDG_RUNTIME_DIR").expect("test session has XDG_RUNTIME_DIR");
    let bus = format!("{xdg}/bus");
    let mut h = Helper::start();
    let fx = fixture(&h);
    let run = run_boxed(
        &mut h,
        "b1",
        "j1",
        vec![
            "python3".to_string(),
            "-c".to_string(),
            format!(
                "import socket\ns=socket.socket(socket.AF_UNIX)\ns.settimeout(3)\ntry:\n s.connect('{bus}'); print('CONNECTED')\nexcept Exception:\n print('REFUSED')\n"
            ),
        ],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "allow_once".to_string(),
    );
    assert!(run.spool.contains("REFUSED"), "direct real bus spool: {}", run.spool);
    assert!(!run.spool.contains("CONNECTED"), "direct real bus must never connect: {}", run.spool);
}

#[test]
fn svc_proxies_gone_after_job_ends() {
    // Bound stand-in sockets so the proxies are created.
    let probe = Helper::start();
    let realxdg = probe.dir.join("realxdg");
    std::fs::create_dir_all(&realxdg).unwrap();
    let _ssh = std::os::unix::net::UnixListener::bind(probe.dir.join("ssh.sock")).unwrap();
    let _docker = std::os::unix::net::UnixListener::bind(probe.dir.join("docker.sock")).unwrap();
    let _way = std::os::unix::net::UnixListener::bind(realxdg.join("wayland-0")).unwrap();
    let xdg = realxdg.to_str().unwrap().to_string();
    let ssh_env = probe.dir.join("ssh.sock").to_str().unwrap().to_string();
    let docker_env = format!("unix://{}", probe.dir.join("docker.sock").display());
    // probe stays alive until the test ends (its Drop removes the dir).
    let _probe_keep = probe;

    let mut h = Helper::start_with_env(&[("SSH_AUTH_SOCK", ssh_env), ("DOCKER_HOST", docker_env), ("XDG_RUNTIME_DIR", xdg)]);
    let fx = fixture(&h);
    let run = run_boxed(
        &mut h,
        "g1",
        "j1",
        vec!["sh".into(), "-c".into(), "ls \"$TMPDIR/svc\"; ls \"$TMPDIR/xdg\"".into()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        |_| "deny".to_string(),
    );
    // The proxies were there while the job ran...
    assert!(run.spool.contains("ssh-agent"), "mid-job svc listing: {}", run.spool);
    assert!(run.spool.contains("docker"), "mid-job svc listing: {}", run.spool);
    assert!(run.spool.contains("wayland-0"), "mid-job xdg listing: {}", run.spool);
    assert!(!fx.tmp.join("svc/ssh-agent").exists(), "ssh proxy socket must be gone");
    assert!(!fx.tmp.join("svc/docker").exists(), "docker proxy socket must be gone");
    assert!(!fx.tmp.join("xdg/wayland-0").exists(), "wayland proxy socket must be gone");
    assert!(!fx.tmp.join("svc").exists(), "svc dir must be gone");
}

/// Send one boxed spawn and drive it by hand: `on_spawn` runs when the spawn
/// reply arrives (e.g. to register masks), output events are collected,
/// permissions denied. Returns (spool, joined output-event bytes).
fn driven_boxed(h: &mut Helper, req_id: &str, job_id: &str, argv: Vec<String>, fx: &Fixture, boxv: Value) -> (String, String) {
    let argv_v = Value::Arr(argv.iter().map(|a| s(a)).collect());
    h.send(obj(vec![
        ("id".into(), s(req_id)),
        ("type".into(), s("spawn")),
        ("jobId".into(), s(job_id)),
        ("kind".into(), s("command")),
        ("argv".into(), argv_v),
        ("env".into(), obj(vec![("PATH".into(), s("/usr/bin:/bin"))])),
        ("cwd".into(), s(fx.project.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join(format!("{job_id}.out")).to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("box".into(), boxv),
    ]));
    let mut events_text = String::new();
    let mut registered = false;
    loop {
        let v = h.recv();
        if v.get("id").and_then(Value::as_str) == Some(req_id) && !registered {
            registered = true;
            h.send(obj(vec![
                ("id".into(), s("mask1")),
                ("type".into(), s("register_masks")),
                ("jobId".into(), s(job_id)),
                ("values".into(), Value::Arr(driven_boxed_masks())),
            ]));
            // The reply line is consumed by the loop below (id match only).
        }
        match v.get("type").and_then(Value::as_str) {
            Some("permission_request") => {
                let pid = v.get("id").cloned().unwrap_or(Value::Null);
                h.send(obj(vec![
                    ("type".into(), s("permission_reply")),
                    ("permissionId".into(), pid),
                    ("decision".into(), s("deny")),
                ]));
            }
            Some("output") => {
                if let Some(b64) = v.get("dataB64").and_then(Value::as_str) {
                    events_text.push_str(&String::from_utf8_lossy(&b64_decode(b64).unwrap_or_default()));
                }
            }
            Some("exit") if v.get("jobId").and_then(Value::as_str) == Some(job_id) => break,
            _ => {}
        }
    }
    let snap = h.request(obj(vec![
        ("id".into(), s("snap1")),
        ("type".into(), s("snapshot")),
        ("jobId".into(), s(job_id)),
        ("maxBytes".into(), n(1_000_000)),
    ]));
    let spool = snap
        .get("dataB64")
        .and_then(Value::as_str)
        .map(|b| String::from_utf8_lossy(&b64_decode(b).unwrap_or_default()).into_owned())
        .unwrap_or_default();
    (spool, events_text)
}

// The values the driven runs register — set per test through this thread-local-ish cell.
thread_local! {
    static MASKS: std::cell::RefCell<Vec<Value>> = const { std::cell::RefCell::new(Vec::new()) };
}
fn driven_boxed_masks() -> Vec<Value> {
    MASKS.with(|m| m.borrow().clone())
}
fn set_masks(values: &[&str]) {
    MASKS.with(|m| *m.borrow_mut() = values.iter().map(|v| s(v)).collect());
}

#[test]
fn mask_registered_value_split_across_writes_never_reaches_spool() {
    set_masks(&["part1rest"]);
    let mut h = Helper::start();
    let fx = fixture(&h);
    let (spool, events) = driven_boxed(
        &mut h,
        "m1",
        "j1",
        vec!["sh".into(), "-c".into(), "sleep 0.3; printf part1; sleep 0.05; printf 'rest-end\n'".into()],
        &fx,
        box_obj(&fx, &[], vec![]),
    );
    assert!(spool.contains("[hidden]-end"), "spool: {spool}");
    assert!(!spool.contains("part1"), "spool leaks the value: {spool}");
    assert!(events.contains("[hidden]"), "output events: {events}");
    assert!(!events.contains("part1rest"), "output events leak the value: {events}");
}

/// A throwaway GNUPGHOME with one unprotected fixture key and its agent
/// running. Returns (gnupg_home, primary fingerprint, xdg_dir) where
/// xdg_dir symlinks gnupg/<agentdir> to the fixture agent's real socket dir
/// (gnupg 2.4 puts agent sockets under the runtime dir, never in GNUPGHOME),
/// so the helper under test finds only the fixture agent. The caller keeps
/// `probe` alive (its Drop removes the dir) and kills the agent at the end.
fn gpg_fixture(probe: &Helper) -> (PathBuf, String, PathBuf) {
    let gnupg = probe.dir.join("gnupg");
    std::fs::create_dir_all(&gnupg).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&gnupg, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let gpg = |args: &[&str]| {
        // No XDG_RUNTIME_DIR: gnupg then puts its agent socket in GNUPGHOME
        // (the classic layout the helper looks for first).
        let out = Command::new("gpg")
            .args(args)
            .env("GNUPGHOME", &gnupg)
            .env_remove("XDG_RUNTIME_DIR")
            .output()
            .expect("gpg");
        assert!(
            out.status.success(),
            "gpg {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        out
    };
    gpg(&["--batch", "--passphrase", "", "--quick-gen-key", "Fixture <fix@example.com>", "ed25519", "sign", "never"]);
    let listed = gpg(&["--batch", "--with-colons", "--list-keys"]);
    let listed = String::from_utf8_lossy(&listed.stdout).into_owned();
    let fpr = listed
        .lines()
        .find_map(|l| l.strip_prefix("fpr:"))
        .and_then(|l| l.split(':').nth(9))
        .expect("key fingerprint")
        .to_string();
    // Key generation usually already started the agent; starting it again is
    // harmless ("already running") — what matters is the socket.
    let _ = Command::new("gpg-agent")
        .arg("--daemon")
        .env("GNUPGHOME", &gnupg)
        .env_remove("XDG_RUNTIME_DIR")
        .output();
    let info = Command::new("gpg-connect-agent")
        .args(["GETINFO socket_name", "/bye"])
        .env("GNUPGHOME", &gnupg)
        .env_remove("XDG_RUNTIME_DIR")
        .output()
        .expect("gpg-connect-agent");
    let raw = String::from_utf8_lossy(&info.stdout).into_owned();
    let socket = raw
        .lines()
        .find_map(|l| l.trim().strip_prefix("D "))
        .unwrap_or("")
        .trim()
        .to_string();
    assert!(socket.starts_with('/'), "agent socket_name: {raw:?}");
    let socket_dir = Path::new(&socket).parent().expect("agent socket dir").to_path_buf();
    let xdg = probe.dir.join("xdg");
    std::fs::create_dir_all(xdg.join("gnupg")).unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(&socket_dir, xdg.join("gnupg").join("agent")).unwrap();
    (gnupg, fpr, xdg)
}

fn gpg_agent_stop(gnupg: &Path) {
    let _ = Command::new("gpg-connect-agent")
        .args(["killagent", "/bye"])
        .env("GNUPGHOME", gnupg)
        .output();
}

#[test]
fn svc_gpg_signs_and_verifies_through_proxy() {
    let probe = Helper::start();
    let (gnupg, _fpr, xdg) = gpg_fixture(&probe);
    let _probe_keep = probe;

    let mut h = Helper::start_with_env(&[
        ("GNUPGHOME", gnupg.to_str().unwrap().to_string()),
        ("XDG_RUNTIME_DIR", xdg.to_str().unwrap().to_string()),
    ]);
    let fx = fixture(&h);
    let run = run_boxed(
        &mut h,
        "g1",
        "j1",
        vec![
            "sh".to_string(),
            "-c".to_string(),
            "printf hello > msg.txt; gpg --batch --yes --clearsign --pinentry-mode loopback --passphrase '' -o msg.asc msg.txt; echo SIGN:$?; gpg --verify msg.asc; echo VERIFY:$?".to_string(),
        ],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("deny"),
    );
    gpg_agent_stop(&gnupg);
    assert!(run.spool.contains("SIGN:0"), "spool: {}", run.spool);
    assert!(run.spool.contains("Good signature"), "spool: {}", run.spool);
    assert!(run.spool.contains("VERIFY:0"), "spool: {}", run.spool);
}

#[test]
fn svc_git_commit_signed_through_proxy() {
    let probe = Helper::start();
    let (gnupg, fpr, xdg) = gpg_fixture(&probe);
    let _probe_keep = probe;

    let mut h = Helper::start_with_env(&[
        ("GNUPGHOME", gnupg.to_str().unwrap().to_string()),
        ("XDG_RUNTIME_DIR", xdg.to_str().unwrap().to_string()),
    ]);
    let fx = fixture(&h);
    let script = format!(
        "git init -q; git config user.name Fixture; git config user.email fix@example.com; git config user.signingkey {fpr}; \
         printf hi > f; git add f; git commit -S -q -m init; echo COMMIT:$?; git log --show-signature -1"
    );
    let run = run_boxed(
        &mut h,
        "g1",
        "j1",
        vec!["sh".to_string(), "-c".to_string(), script],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("deny"),
    );
    gpg_agent_stop(&gnupg);
    assert!(run.spool.contains("COMMIT:0"), "spool: {}", run.spool);
    assert!(run.spool.contains("Good signature"), "spool: {}", run.spool);
}

#[test]
fn mask_held_prompt_flushes_after_quiet_and_detectors_see_it() {
    set_masks(&["secret-XYZ"]);
    let mut h = Helper::start();
    let fx = fixture(&h);
    let argv_v = Value::Arr(vec![
        s("sh"),
        s("-c"),
        s("printf 'answer s'; read x; echo got:$x"),
    ]);
    h.send(obj(vec![
        ("id".into(), s("mp1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("j1")),
        ("kind".into(), s("command")),
        ("argv".into(), argv_v),
        ("env".into(), obj(vec![("PATH".into(), s("/usr/bin:/bin"))])),
        ("cwd".into(), s(fx.project.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join("j1.out").to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("box".into(), box_obj(&fx, &[], vec![])),
    ]));
    let mut output_text = String::new();
    let mut waiting_seen = false;
    let mut unblocked = false;
    let mut lines = 0;
    loop {
        lines += 1;
        assert!(lines < 400, "the held prompt end never flushed (output: {output_text:?}, waiting: {waiting_seen})");
        let v = h.recv();
        if v.get("id").and_then(Value::as_str) == Some("mp1") {
            h.send(obj(vec![
                ("id".into(), s("mask1")),
                ("type".into(), s("register_masks")),
                ("jobId".into(), s("j1")),
                ("values".into(), Value::Arr(driven_boxed_masks())),
            ]));
            continue;
        }
        match v.get("type").and_then(Value::as_str) {
            Some("output") => {
                if let Some(b64) = v.get("dataB64").and_then(Value::as_str) {
                    output_text.push_str(&String::from_utf8_lossy(&b64_decode(b64).unwrap_or_default()));
                }
            }
            Some("waiting_input") => waiting_seen = true,
            Some("exit") if v.get("jobId").and_then(Value::as_str) == Some("j1") => break,
            _ => {}
        }
        if !unblocked && output_text.contains("answer s") && waiting_seen {
            unblocked = true;
            h.send(obj(vec![
                ("id".into(), s("w1")),
                ("type".into(), s("write")),
                ("jobId".into(), s("j1")),
                ("dataB64".into(), s(&b64_encode(b"\n"))),
            ]));
        }
    }
    assert!(output_text.contains("answer s"), "output before unblock: {output_text}");
    assert!(waiting_seen, "waiting_input never fired");
    assert!(output_text.contains("got:"), "job finished after unblock: {output_text}");
}

#[test]
fn mask_longest_wins_and_full_profile_masks_too() {
    set_masks(&["abc", "abcd"]);
    let mut h = Helper::start();
    let fx = fixture(&h);
    let mut full = box_obj(&fx, &[], vec![]);
    if let Value::Obj(fields) = &mut full {
        for (k, v) in fields.iter_mut() {
            if k == "profile" {
                *v = s("full");
            }
        }
    }
    let (spool, _events) = driven_boxed(
        &mut h,
        "m1",
        "j1",
        vec!["sh".into(), "-c".into(), "sleep 0.3; printf 'xabcdy abc\n'".into()],
        &fx,
        full,
    );
    assert!(spool.contains("x[hidden]y [hidden]"), "spool: {spool}");
    assert!(!spool.contains("abcd") && !spool.contains("[hidden]d"), "spool: {spool}");
}

#[test]
fn mask_secret_write_is_masked_in_echo() {
    let mut h = Helper::start();
    let fx = fixture(&h);
    let argv_v = Value::Arr(vec![s("cat")]);
    h.send(obj(vec![
        ("id".into(), s("sw1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("j1")),
        ("kind".into(), s("command")),
        ("argv".into(), argv_v),
        ("env".into(), obj(vec![("PATH".into(), s("/usr/bin:/bin"))])),
        ("cwd".into(), s(fx.project.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join("j1.out").to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("box".into(), box_obj(&fx, &[], vec![])),
    ]));
    let mut saw_hidden = false;
    let mut stopped = false;
    let mut lines = 0;
    loop {
        lines += 1;
        assert!(lines < 400, "the secret echo never arrived masked");
        let v = h.recv();
        if v.get("id").and_then(Value::as_str) == Some("sw1") {
            h.send(obj(vec![
                ("id".into(), s("w1")),
                ("type".into(), s("write")),
                ("jobId".into(), s("j1")),
                ("dataB64".into(), s(&b64_encode(b"hunter2\n"))),
                ("secret".into(), Value::Bool(true)),
            ]));
            continue;
        }
        match v.get("type").and_then(Value::as_str) {
            Some("output") => {
                if let Some(b64) = v.get("dataB64").and_then(Value::as_str) {
                    let text = String::from_utf8_lossy(&b64_decode(b64).unwrap_or_default()).into_owned();
                    assert!(!text.contains("hunter2"), "output event leaks the secret: {text}");
                    if text.contains("[hidden]") {
                        saw_hidden = true;
                    }
                }
                if saw_hidden && !stopped {
                    stopped = true;
                    h.send(obj(vec![
                        ("id".into(), s("stop1")),
                        ("type".into(), s("stop")),
                        ("jobId".into(), s("j1")),
                    ]));
                    let _ = h.recv();
                }
            }
            Some("exit") if v.get("jobId").and_then(Value::as_str) == Some("j1") => break,
            _ => {}
        }
    }
    let snap = h.request(obj(vec![
        ("id".into(), s("snap1")),
        ("type".into(), s("snapshot")),
        ("jobId".into(), s("j1")),
        ("maxBytes".into(), n(1_000_000)),
    ]));
    let spool = snap
        .get("dataB64")
        .and_then(Value::as_str)
        .map(|b| String::from_utf8_lossy(&b64_decode(b).unwrap_or_default()).into_owned())
        .unwrap_or_default();
    assert!(!spool.contains("hunter2"), "spool leaks the secret: {spool}");
    assert!(spool.contains("[hidden]"), "spool: {spool}");
}

// ---- Session-bus broker (H10 T4b): keyring per program, notifications ----

struct PrivateBus {
    dir: PathBuf,
    bus_pid: i64,
    svc_pid: Option<Child>,
    bus_path: PathBuf,
    notify_log: PathBuf,
}

impl PrivateBus {
    fn start(seed_json: &str) -> PrivateBus {
        static BUS_COUNTER: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "runmyai-th-dbus-{}-{}",
            std::process::id(),
            BUS_COUNTER.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let bus_path = dir.join("bus");
        let out = Command::new("dbus-daemon")
            .args(["--session", &format!("--address=unix:path={}", bus_path.display()), "--fork", "--print-pid"])
            .output()
            .expect("dbus-daemon");
        assert!(out.status.success(), "dbus-daemon: {}", String::from_utf8_lossy(&out.stderr));
        let bus_pid: i64 = String::from_utf8_lossy(&out.stdout).trim().parse().expect("bus pid");
        wait_for_path(&bus_path);
        let seed = dir.join("seed.json");
        std::fs::write(&seed, seed_json).unwrap();
        let notify_log = dir.join("notify.log");
        let ready = dir.join("ready");
        let script = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/secret_service.py");
        let svc = Command::new("python3")
            .arg(&script)
            .arg(&seed)
            .arg(&notify_log)
            .arg(&ready)
            .env("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={}", bus_path.display()))
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .expect("secret stand-in");
        wait_for_path(&ready);
        PrivateBus {
            dir,
            bus_pid,
            svc_pid: Some(svc),
            bus_path,
            notify_log,
        }
    }

    fn helper(&self) -> Helper {
        Helper::start_with_env(&[(
            "DBUS_SESSION_BUS_ADDRESS",
            format!("unix:path={}", self.bus_path.display()),
        )])
    }
}

impl Drop for PrivateBus {
    fn drop(&mut self) {
        if let Some(mut c) = self.svc_pid.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        let _ = Command::new("kill").arg(self.bus_pid.to_string()).output();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn sh(script: &str) -> Vec<String> {
    vec!["sh".to_string(), "-c".to_string(), script.to_string()]
}

#[test]
fn dbus_secret_tool_store_lookup_masked() {
    let bus = PrivateBus::start(r#"{"items":[]}"#);
    let mut h = bus.helper();
    let fx = fixture(&h);
    // libsecret also makes plain connects (journal) that must not be carded away.
    let allow_reads_connects = |p: &Value| {
        if matches!(p.get("kind").and_then(Value::as_str), Some("read") | Some("other")) {
            "allow_once".to_string()
        } else {
            "deny".to_string()
        }
    };
    let stored = run_boxed(
        &mut h,
        "d1",
        "j1",
        sh("printf 'storedpw\\n' | secret-tool store --label='svc X' service X; echo STORE:$?"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        allow_reads_connects,
    );
    assert!(stored.spool.contains("STORE:0"), "store spool: {}", stored.spool);
    let looked = run_boxed(
        &mut h,
        "d2",
        "j2",
        sh("secret-tool lookup service X; echo LOOKUP:$?"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        allow_reads_connects,
    );
    assert!(looked.spool.contains("LOOKUP:0"), "lookup spool: {}", looked.spool);
    assert!(looked.spool.contains("[hidden]"), "lookup spool masked: {}", looked.spool);
    assert!(!looked.spool.contains("storedpw"), "lookup spool leaks: {}", looked.spool);
}

#[test]
fn dbus_other_program_lookup_cards_private_and_is_denied() {
    let bus = PrivateBus::start(
        r#"{"items":[{"label":"y","attrs":{"service":"Y"},"secret":"topsecretY"}]}"#,
    );
    let mut h = bus.helper();
    let fx = fixture(&h);
    // A python D-Bus client (not secret-tool/gh): an "anything else" caller.
    let client = r#"
import dbus
bus = dbus.SessionBus()
svc = bus.get_object('org.freedesktop.secrets', '/org/freedesktop/secrets')
attrs = dbus.Dictionary({'service': dbus.String('Y')}, signature='sv')
try:
    svc.SearchItems(attrs, dbus_interface='org.freedesktop.Secret.Service')
    print('ALLOWED')
except dbus.DBusException as e:
    print('DENIED:' + e.get_dbus_name())
"#;
    let run = run_boxed(
        &mut h,
        "d1",
        "j1",
        vec!["python3".to_string(), "-c".to_string(), client.to_string()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("deny"),
    );
    assert!(run.spool.contains("DENIED:org.freedesktop.DBus.Error.AccessDenied"), "spool: {}", run.spool);
    assert!(!run.spool.contains("topsecretY"), "spool leaks: {}", run.spool);
    assert!(
        run.permissions.iter().any(|p| p.get("kind").and_then(Value::as_str) == Some("private")),
        "asks private: {:?}",
        run.permissions
    );
    let denied = denied_of(&mut h, "j1");
    assert!(
        format!("{denied:?}").contains("private"),
        "deniedAccesses records the private refusal: {denied:?}"
    );
}

#[test]
fn dbus_go_keyring_flow_masked() {
    // The go-keyring flow gh uses (collection SearchItems with a{ss} attrs,
    // DH session, Item.GetSecret), driven by a python client: the gh binary
    // itself fails against this stand-in even with no broker in the path
    // (godbus reply parsing), which is a stand-in fidelity limit, not the
    // broker's — the broker forwards these calls byte-faithfully.
    let bus = PrivateBus::start(
        r#"{"items":[{"label":"gh:github.com","attrs":{"service":"gh:github.com","username":"fixture"},"secret":"ghp_fixturetoken123"}]}"#,
    );
    let mut h = bus.helper();
    let fx = fixture(&h);
    let client = r#"
import hashlib, dbus
from cryptography.hazmat.primitives.asymmetric import dh
from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives import padding
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes
P = int("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF", 16)
params = dh.DHParameterNumbers(P, 2).parameters(default_backend())
priv = params.generate_private_key()
pub = priv.public_key().public_numbers().y.to_bytes(128, "big")
bus = dbus.SessionBus()
svc = bus.get_object("org.freedesktop.secrets", "/org/freedesktop/secrets")
props = dbus.Interface(svc, "org.freedesktop.DBus.Properties")
colls = props.Get("org.freedesktop.Secret.Service", "Collections")
print("COLLS:", list(colls), flush=True)
iface = dbus.Interface(svc, "org.freedesktop.Secret.Service")
iface.Unlock(colls)
out, session = iface.OpenSession("dh-ietf1024-sha256-aes128-cbc-pkcs7", dbus.Array(pub, signature="y"), signature="sv")
print("DH_OK", session, flush=True)
shared = pow(int.from_bytes(bytes(out), "big"), priv.private_numbers().x, P).to_bytes(128, "big")
key = HKDF(algorithm=hashes.SHA256(), length=16, salt=None, info=b"").derive(shared)
coll = bus.get_object("org.freedesktop.secrets", "/org/freedesktop/secrets/aliases/default")
ci = dbus.Interface(coll, "org.freedesktop.Secret.Collection")
items = ci.SearchItems(dbus.Dictionary({"service": "gh:github.com", "username": ""}, signature="ss"))
if isinstance(items, tuple):
    items = items[0]
print("ITEMS:", list(items), flush=True)
item = bus.get_object("org.freedesktop.secrets", items[0])
ii = dbus.Interface(item, "org.freedesktop.Secret.Item")
sess2, iv, blob, ctype = ii.GetSecret(session)
iv = bytes(iv); blob = bytes(blob)
dec = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
padder = padding.PKCS7(128).unpadder()
plain = padder.update(dec.update(blob) + dec.finalize()) + padder.finalize()
print("TOKEN:", plain.decode(), flush=True)
sess_obj = bus.get_object("org.freedesktop.secrets", session)
dbus.Interface(sess_obj, "org.freedesktop.Secret.Session").Close()
print("GK_DONE", flush=True)
"#;
    let run = run_boxed(
        &mut h,
        "g1",
        "j1",
        vec!["python3".to_string(), "-c".to_string(), client.to_string()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("allow_once"),
    );
    assert!(run.spool.contains("DH_OK"), "flow spool: {}", run.spool);
    assert!(run.spool.contains("GK_DONE"), "flow spool: {}", run.spool);
    assert!(run.spool.contains("[hidden]"), "flow spool masked: {}", run.spool);
    assert!(!run.spool.contains("ghp_fixturetoken123"), "flow spool leaks: {}", run.spool);
    assert!(!run.spool.contains("Traceback"), "client errored: {}", run.spool);
}

#[test]
fn dbus_notify_send_reaches_standin() {
    let bus = PrivateBus::start(r#"{"items":[]}"#);
    let mut h = bus.helper();
    let fx = fixture(&h);
    let run = run_boxed(
        &mut h,
        "n1",
        "j1",
        sh("notify-send shipped-ok; echo NOTIFY:$?"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        read_allow("deny"),
    );
    assert!(run.spool.contains("NOTIFY:0"), "notify spool: {}", run.spool);
    let log = std::fs::read_to_string(&bus.notify_log).unwrap_or_default();
    assert!(log.contains("shipped-ok"), "stand-in notify log: {log}");
}

#[test]
fn dbus_systemd1_denied_and_recorded() {
    let bus = PrivateBus::start(r#"{"items":[]}"#);
    let mut h = bus.helper();
    let fx = fixture(&h);
    let run = run_boxed(
        &mut h,
        "s1",
        "j1",
        sh("busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager ListUnits 2>&1; echo BUSCTL:$?"),
        &fx.project,
        box_obj(&fx, &[], vec![]),
        // Reads and plain connects (journal socket) allowed; cards denied.
        |p| {
            if matches!(p.get("kind").and_then(Value::as_str), Some("read") | Some("other")) {
                "allow_once".to_string()
            } else {
                "deny".to_string()
            }
        },
    );
    assert!(run.spool.contains("Access denied"), "busctl spool: {}", run.spool);
    let denied = denied_of(&mut h, "j1");
    assert!(
        format!("{denied:?}").contains("org.freedesktop.systemd1.Manager.ListUnits"),
        "deniedAccesses records systemd1: {denied:?}"
    );
}

#[test]
fn dbus_dh_session_terminated_and_values_decrypt() {
    // A full DH client in the box (python): broker terminates the DH session,
    // opens its own plain session upstream, and the returned secret arrives
    // masked in the spool (the client prints it decrypted).
    let bus = PrivateBus::start(
        r#"{"items":[{"label":"x","attrs":{"service":"X"},"secret":"correct-horse-battery"}]}"#,
    );
    let mut h = bus.helper();
    let fx = fixture(&h);
    let client = r#"
import hashlib, os, dbus
from cryptography.hazmat.primitives.asymmetric import dh
from cryptography.hazmat.backends import default_backend
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives import padding
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives import hashes
P = int("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF", 16)
params = dh.DHParameterNumbers(P, 2).parameters(default_backend())
priv = params.generate_private_key()
pub = priv.public_key().public_numbers().y.to_bytes(128, "big")
bus = dbus.SessionBus()
svc = bus.get_object("org.freedesktop.secrets", "/org/freedesktop/secrets")
iface = dbus.Interface(svc, "org.freedesktop.Secret.Service")
out, session = iface.OpenSession("dh-ietf1024-sha256-aes128-cbc-pkcs7", dbus.Array(pub, signature="y"), signature="sv")
print("DH_OK", session)
shared = pow(int.from_bytes(bytes(out), "big"), priv.private_numbers().x, P).to_bytes(128, "big")
key = HKDF(algorithm=hashes.SHA256(), length=16, salt=None, info=b"").derive(shared)
attrs = dbus.Dictionary({"service": dbus.String("X")}, signature="sv")
items, _locked = iface.SearchItems(attrs)
secrets = iface.GetSecrets(items, session)
for path, tup in secrets.items():
    iv, ct = bytes(tup[1]), bytes(tup[2])
    # tuple is (session, parameters, secret, content-type) on the wire for libsecret;
    # print whichever field decrypts is left to the broker format: try field2 as ct with field1 iv.
    dec = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
    padder = padding.PKCS7(128).unpadder()
    plain = padder.update(dec.update(ct) + dec.finalize()) + padder.finalize()
    print("PLAIN:", plain.decode())
"#;
    let run = run_boxed(
        &mut h,
        "h1",
        "j1",
        vec!["python3".to_string(), "-c".to_string(), client.to_string()],
        &fx.project,
        box_obj(&fx, &[], vec![]),
        // reads allowed; the private card for this unidentified caller allowed once
        |p| {
            if p.get("kind").and_then(Value::as_str) == Some("private") {
                "allow_once".to_string()
            } else {
                "allow_once".to_string()
            }
        },
    );
    assert!(run.spool.contains("DH_OK"), "dh spool: {}", run.spool);
    assert!(run.spool.contains("[hidden]"), "dh spool masked: {}", run.spool);
    assert!(!run.spool.contains("correct-horse-battery"), "dh spool leaks: {}", run.spool);
    // The client itself decrypted successfully (its print is masked in the spool,
    // so correctness shows only as absence of a client error):
    assert!(!run.spool.contains("Traceback"), "client errored: {}", run.spool);
}

#[test]
fn dbus_outside_process_refused_at_accept() {
    let bus = PrivateBus::start(r#"{"items":[]}"#);
    let mut h = bus.helper();
    let fx = fixture(&h);
    // Spawn a boxed sleeper and, while it runs, connect to its bus proxy from
    // this (outside) process: the connection must be refused at accept.
    let argv_v = Value::Arr(vec![s("sh"), s("-c"), s("sleep 3; echo SLEPT")]);
    h.send(obj(vec![
        ("id".into(), s("o1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("j1")),
        ("kind".into(), s("command")),
        ("argv".into(), argv_v),
        ("env".into(), obj(vec![("PATH".into(), s("/usr/bin:/bin"))])),
        ("cwd".into(), s(fx.project.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join("j1.out").to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("box".into(), box_obj(&fx, &[], vec![])),
    ]));
    // Wait for the spawn reply (proxies are started by then).
    let mut spawned = false;
    while !spawned {
        let v = h.recv();
        if v.get("id").and_then(Value::as_str) == Some("o1") {
            spawned = true;
        }
    }
    let proxy = fx.tmp.join("svc/bus");
    assert!(proxy.exists(), "broker socket should exist during the job");
    let mut stream = std::os::unix::net::UnixStream::connect(&proxy).expect("connect to broker socket");
    use std::io::{Read as _, Write as _};
    stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    let _ = stream.write_all(b"AUTH EXTERNAL 31\r\nBEGIN\r\n");
    let mut buf = [0u8; 64];
    let n = stream.read(&mut buf).unwrap_or(0);
    let got = String::from_utf8_lossy(&buf[..n]).into_owned();
    assert!(n == 0 || !got.contains("OK"), "outside process must not be greeted: {got:?}");
    // Let the job finish.
    loop {
        let v = h.recv();
        if v.get("type").and_then(Value::as_str) == Some("exit") {
            break;
        }
    }
    assert!(!proxy.exists(), "broker socket gone after the job");
}
