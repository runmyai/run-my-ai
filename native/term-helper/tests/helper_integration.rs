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
    stderr: Option<std::fs::File>,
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
        let mut child = Command::new(helper_bin())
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
        let stderr = child.stderr.take().map(|s| {
            use std::os::unix::io::IntoRawFd;
            // SAFETY of the wrapper: keep the fd open in a File so Drop can
            // drain whatever the helper wrote before dying.
            let fd = s.into_raw_fd();
            // SAFETY: fd is owned by the taken ChildStderr.
            unsafe { <std::fs::File as std::os::unix::io::FromRawFd>::from_raw_fd(fd) }
        });
        Helper {
            child,
            dir,
            lines: BufReader::new(stream),
            writer,
            pending: String::new(),
            watchdog_stop,
            stderr,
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

    /// Send a request and return its reply (matched by id); events that arrive first are kept in `early`.
    fn request_keeping(&mut self, v: Value, early: &mut Vec<Value>) -> Value {
        let id = v.get("id").and_then(Value::as_str).map(|s| s.to_string());
        self.send(v);
        loop {
            let r = self.recv();
            if r.get("id").and_then(Value::as_str).map(|s| s.to_string()) == id {
                return r;
            }
            early.push(r);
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
        if let Some(mut err) = self.stderr.take() {
            use std::io::Read as _;
            let mut text = String::new();
            let _ = err.read_to_string(&mut text);
            if !text.trim().is_empty() {
                eprintln!("helper stderr (dir {}):\n{}", self.dir.display(), text.chars().take(4000).collect::<String>());
            }
        }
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
fn pipe_job_echoes_on_pipes_with_tagged_stderr_and_eof() {
    // A pipe job is a byte pipe, not a terminal: stdin is written verbatim, stdout
    // comes back untagged and untranslated, stderr is tagged and never spooled,
    // and close_stdin is the program's EOF.
    let mut h = Helper::start();
    std::fs::create_dir_all(h.spool_dir()).unwrap();
    let spool = h.spool_dir().join("pipe.out");
    // (the job's output can arrive before a reply: kept, not taken for the reply)
    let mut early: Vec<Value> = Vec::new();
    let reply = h.request_keeping(obj(vec![
        ("id".into(), s("s1")),
        ("type".into(), s("spawn")),
        ("jobId".into(), s("pipe1")),
        ("kind".into(), s("pipe")),
        (
            "argv".into(),
            Value::Arr(vec![s("/bin/sh"), s("-c"), s("echo oops >&2; cat")]),
        ),
        ("env".into(), Value::Obj(vec![])),
        ("cwd".into(), s("/")),
        ("spoolPath".into(), s(spool.to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
    ]), &mut early);
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "spawn reply: {reply:?}");

    let reply = h.request_keeping(obj(vec![
        ("id".into(), s("w1")),
        ("type".into(), s("write")),
        ("jobId".into(), s("pipe1")),
        ("dataB64".into(), s(&b64_encode(b"hello pipe\n"))),
    ]), &mut early);
    assert_eq!(reply.get("written").and_then(Value::as_i64), Some(11), "write reply: {reply:?}");

    let mut stdout_text = String::new();
    let mut stderr_text = String::new();
    early.reverse();
    for _ in 0..100 {
        if stdout_text.contains("hello pipe") && stderr_text.contains("oops") {
            break;
        }
        let v = early.pop().unwrap_or_else(|| h.recv());
        if v.get("type").and_then(Value::as_str) == Some("output")
            && v.get("jobId").and_then(Value::as_str) == Some("pipe1")
        {
            let data = b64_decode(v.get("dataB64").and_then(Value::as_str).unwrap()).unwrap();
            if v.get("stream").and_then(Value::as_str) == Some("stderr") {
                stderr_text.push_str(&String::from_utf8_lossy(&data));
            } else {
                stdout_text.push_str(&String::from_utf8_lossy(&data));
            }
        }
    }
    assert_eq!(stdout_text, "hello pipe\n", "stdout is verbatim, no PTY translation");
    assert_eq!(stderr_text.trim(), "oops");

    let reply = h.request(obj(vec![
        ("id".into(), s("c1")),
        ("type".into(), s("close_stdin")),
        ("jobId".into(), s("pipe1")),
    ]));
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(true), "close_stdin reply: {reply:?}");
    let exit = h.recv_until(|v| {
        v.get("type").and_then(Value::as_str) == Some("exit") && v.get("jobId").and_then(Value::as_str) == Some("pipe1")
    });
    assert_eq!(exit.get("code").and_then(Value::as_i64), Some(0));

    // Writing after the close fails instead of vanishing.
    let reply = h.request(obj(vec![
        ("id".into(), s("w2")),
        ("type".into(), s("write")),
        ("jobId".into(), s("pipe1")),
        ("dataB64".into(), s(&b64_encode(b"late\n"))),
    ]));
    assert_eq!(reply.get("ok").and_then(Value::as_bool), Some(false), "late write reply: {reply:?}");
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

// ---- Model commands: the job's tmp folder, masking, the PDF / Word search ----

struct Fixture {
    project: PathBuf,
    tmp: PathBuf,
}

fn fixture(h: &Helper) -> Fixture {
    let project = h.dir.join("project");
    let tmp = h.dir.join("chat").join("tmp");
    for d in [&project, &tmp] {
        std::fs::create_dir_all(d).unwrap();
    }
    Fixture { project, tmp }
}

/// The job's tmp folder, as the harness sends it for a model command.
fn job_tmp(fx: &Fixture) -> Value {
    s(fx.tmp.to_str().unwrap())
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
        ("tmpDir".into(), job_tmp(&fx)),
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

// ---- Review-fix tests: x32, metadata syscalls, abi=0 (items 1, 5, 6) ----

// ---- Review 2 tests: operate on the child's own socket (dup via pidfd_getfd) ----

// ---- Review 3 tests: thread ids, connected sends, worker pool, bind-port timing ----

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

/// A stand-in "real" service socket pair (wayland-0, pipewire-0): echoes
/// Send one model-command spawn and drive it by hand: the masks are registered when the spawn reply arrives,
/// output events are collected. Returns (spool, joined output-event bytes).
fn driven(h: &mut Helper, req_id: &str, job_id: &str, argv: Vec<String>, fx: &Fixture, tmp: Value) -> (String, String) {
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
        ("tmpDir".into(), tmp),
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
                ("values".into(), Value::Arr(driven_masks())),
            ]));
            // The reply line is consumed by the loop below (id match only).
        }
        match v.get("type").and_then(Value::as_str) {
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
fn driven_masks() -> Vec<Value> {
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
    let (spool, events) = driven(
        &mut h,
        "m1",
        "j1",
        vec!["sh".into(), "-c".into(), "sleep 0.3; printf part1; sleep 0.05; printf 'rest-end\n'".into()],
        &fx,
        job_tmp(&fx),
    );
    assert!(spool.contains("[hidden]-end"), "spool: {spool}");
    assert!(!spool.contains("part1"), "spool leaks the value: {spool}");
    assert!(events.contains("[hidden]"), "output events: {events}");
    assert!(!events.contains("part1rest"), "output events leak the value: {events}");
}

#[test]
fn mask_value_split_across_quiet_never_reaches_spool() {
    // A secret arriving in two writes a second apart must never be
    // emitted in pieces: the held prefix is not flushed on quiet.
    set_masks(&["part1rest"]);
    let mut h = Helper::start();
    let fx = fixture(&h);
    let (spool, events) = driven(
        &mut h,
        "m2",
        "j1",
        vec![
            "sh".into(),
            "-c".into(),
            "sleep 0.3; printf part1; sleep 1; printf 'rest-end\\n'".into(),
        ],
        &fx,
        job_tmp(&fx),
    );
    assert!(spool.contains("[hidden]-end"), "spool: {spool}");
    assert!(!spool.contains("part1"), "held prefix leaked on quiet flush: {spool}");
    assert!(!events.contains("part1"), "output events leak held prefix: {events}");
}

#[test]
fn mask_held_prompt_prefix_reaches_detectors_and_output_after_answer() {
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
        ("tmpDir".into(), job_tmp(&fx)),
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
                ("values".into(), Value::Arr(driven_masks())),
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
        if !unblocked && output_text.contains("answer ") && waiting_seen {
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
fn mask_longest_wins() {
    set_masks(&["abc", "abcd"]);
    let mut h = Helper::start();
    let fx = fixture(&h);
    let (spool, _events) = driven(
        &mut h,
        "m1",
        "j1",
        vec!["sh".into(), "-c".into(), "sleep 0.3; printf 'xabcdy abc\n'".into()],
        &fx,
        job_tmp(&fx),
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
        ("tmpDir".into(), job_tmp(&fx)),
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

// ---- PDF/Word search through rg's preprocessor ----

struct ExtractRun {
    exit: Value,
    spool: String,
    extract_requests: Vec<Value>,
    /// (ext, bytes) the fake harness read from each event's spool file.
    extracted: Vec<(String, Vec<u8>)>,
}

fn rg_path_dir() -> String {
    let path = std::env::var("PATH").unwrap_or_default();
    for dir in path.split(':') {
        if !dir.is_empty() && Path::new(dir).join("rg").exists() {
            return dir.to_string();
        }
    }
    panic!("rg not found on the test PATH (run with traces/harness-tools/bin first)");
}

/// Send a model-command spawn and answer every `extract_text_request` event with
/// `reply_text` (None = the no-app/no-text answer), like the harness does.
fn run_extract(
    h: &mut Helper,
    req_id: &str,
    job_id: &str,
    argv: Vec<String>,
    cwd: &PathBuf,
    tmp: Value,
    reply_text: Option<&str>,
) -> ExtractRun {
    // The job HOME is its tmp folder and system git config is skipped: rg's startup probes stay out of the
    // test machine's own settings.
    let job_home = h.dir.join("chat").join("tmp");
    let argv_v = Value::Arr(argv.iter().map(|a| s(a)).collect());
    let job_path = format!("{}:/usr/bin:/bin", rg_path_dir());
    h.send(obj(vec![
        ("id".into(), s(req_id)),
        ("type".into(), s("spawn")),
        ("jobId".into(), s(job_id)),
        ("kind".into(), s("command")),
        ("argv".into(), argv_v),
        (
            "env".into(),
            obj(vec![
                ("PATH".to_string(), s(&job_path)),
                ("HOME".to_string(), s(job_home.to_str().unwrap())),
                ("GIT_CONFIG_NOSYSTEM".to_string(), s("1")),
            ]),
        ),
        ("cwd".into(), s(cwd.to_str().unwrap())),
        ("spoolPath".into(), s(h.spool_dir().join(format!("{job_id}.out")).to_str().unwrap())),
        ("cols".into(), n(120)),
        ("rows".into(), n(30)),
        ("tmpDir".into(), tmp),
    ]));
    let mut extract_requests = Vec::new();
    let mut extracted: Vec<(String, Vec<u8>)> = Vec::new();
    let exit;
    loop {
        let v = h.recv();
        match v.get("type").and_then(Value::as_str) {
            Some("extract_text_request") => {
                extract_requests.push(v.clone());
                // The event points at the daemon's spool of the bytes the
                // subcommand read; read them before replying (the
                // daemon deletes the spool after the reply).
                let ext = v.get("ext").and_then(Value::as_str).unwrap_or("").to_string();
                let bytes = v
                    .get("path")
                    .and_then(Value::as_str)
                    .map(|path| std::fs::read(path).unwrap_or_default())
                    .unwrap_or_default();
                extracted.push((ext, bytes));
                let xid = v.get("id").cloned().unwrap_or(Value::Null);
                let mut fields = vec![
                    ("type".to_string(), s("extract_text_reply")),
                    ("extractId".to_string(), xid),
                ];
                if let Some(text) = reply_text {
                    fields.push(("text".to_string(), s(text)));
                }
                h.send(obj(fields));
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
        ("maxBytes".into(), n(4_000_000)),
    ]));
    let raw_spool = snap
        .get("dataB64")
        .and_then(Value::as_str)
        .map(|b| String::from_utf8_lossy(&b64_decode(b).unwrap_or_default()).into_owned())
        .unwrap_or_default();
    // rg colorizes on a PTY; assertions read the plain text.
    let spool = strip_ansi(&raw_spool);
    ExtractRun {
        exit,
        spool,
        extract_requests,
        extracted,
    }
}

fn strip_ansi(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            for c2 in chars.by_ref() {
                if c2 == 'm' {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}


#[test]
fn rg_searches_inside_pdf_and_docx_through_preprocessor() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    std::fs::write(fx.project.join("note.txt"), "invoice in text\n").unwrap();
    std::fs::write(fx.project.join("doc.PDF"), "fake-pdf").unwrap();
    std::fs::create_dir_all(fx.project.join("sub")).unwrap();
    std::fs::write(fx.project.join("sub").join("inner.docx"), "fake-docx").unwrap();
    let run = run_extract(
        &mut h,
        "b1",
        "j1",
        vec!["rg".into(), "-n".into(), "invoice".into(), ".".into()],
        &fx.project,
        job_tmp(&fx),
        Some("extracted invoice line\n"),
    );
    assert_eq!(run.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", run.spool);
    assert!(run.spool.contains("note.txt") && run.spool.contains("1:invoice in text"), "spool: {}", run.spool);
    assert!(run.spool.contains("doc.PDF") && run.spool.contains("1:extracted invoice line"), "spool: {}", run.spool);
    assert!(run.spool.contains("inner.docx") && run.spool.contains("1:extracted invoice line"), "spool: {}", run.spool);
    // The forwards carried spool paths, the extension, and exactly the bytes the subcommand read.
    assert!(run
        .extract_requests
        .iter()
        .all(|v| v.get("path").and_then(Value::as_str).map_or(false, |p| p.contains("/jobs/extract/"))));
    let mut got = run.extracted.clone();
    got.sort();
    assert_eq!(got, vec![("docx".to_string(), b"fake-docx".to_vec()), ("pdf".to_string(), b"fake-pdf".to_vec())]);
}

#[test]
fn rg_preprocessor_without_text_is_silent_and_exits_normally() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    std::fs::write(fx.project.join("note.txt"), "invoice in text\n").unwrap();
    std::fs::write(fx.project.join("doc.PDF"), "fake-pdf").unwrap();
    let run = run_extract(
        &mut h,
        "b1",
        "j1",
        vec!["rg".into(), "-n".into(), "invoice".into(), ".".into()],
        &fx.project,
        job_tmp(&fx),
        None,
    );
    assert_eq!(run.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", run.spool);
    assert!(run.spool.contains("note.txt") && run.spool.contains("1:invoice in text"), "spool: {}", run.spool);
    assert!(!run.spool.contains("doc.PDF"), "spool: {}", run.spool);
    assert!(!run.spool.contains("preprocessor"), "spool: {}", run.spool);
    assert_eq!(run.extract_requests.len(), 1);
}

#[test]
fn rg_no_config_skips_pdf_search() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    std::fs::write(fx.project.join("note.txt"), "invoice in text\n").unwrap();
    std::fs::write(fx.project.join("doc.PDF"), "fake-pdf").unwrap();
    let run = run_extract(
        &mut h,
        "b1",
        "j1",
        vec!["rg".into(), "--no-config".into(), "-n".into(), "invoice".into(), ".".into()],
        &fx.project,
        job_tmp(&fx),
        Some("extracted invoice line\n"),
    );
    assert_eq!(run.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", run.spool);
    assert!(run.spool.contains("note.txt") && run.spool.contains("1:invoice in text"), "spool: {}", run.spool);
    assert!(run.extract_requests.is_empty(), "asks: {:?}", run.extract_requests);
    assert!(!run.spool.contains("doc.PDF"), "spool: {}", run.spool);
}

#[test]
fn rg_many_pdfs_complete_through_preprocessor() {
    let mut h = Helper::start_with_env(&[("HOME", "{DIR}/home".into())]);
    let fx = fixture(&h);
    std::fs::write(fx.project.join("note.txt"), "invoice in text\n").unwrap();
    for i in 0..101 {
        std::fs::write(fx.project.join(format!("f{i:03}.pdf")), "fake-pdf").unwrap();
    }
    let started = Instant::now();
    let run = run_extract(
        &mut h,
        "b1",
        "j1",
        vec!["rg".into(), "-n".into(), "invoice".into(), ".".into()],
        &fx.project,
        job_tmp(&fx),
        Some("invoice in pdf\n"),
    );
    assert_eq!(run.exit.get("code").and_then(Value::as_i64), Some(0), "spool: {}", run.spool);
    assert_eq!(run.extract_requests.len(), 101, "spool tail: {}", &run.spool[run.spool.len().saturating_sub(400)..]);
    assert_eq!(run.spool.matches("1:invoice in pdf").count(), 101, "spool: {}", run.spool);
    assert_eq!(run.extracted.len(), 101);
    assert!(run.extracted.iter().all(|(ext, bytes)| ext == "pdf" && bytes == b"fake-pdf"));
    assert!(started.elapsed() < Duration::from_secs(120), "search took {:?}", started.elapsed());
}

