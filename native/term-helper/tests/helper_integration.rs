//! End-to-end: the real helper binary, a real PTY child, the real socket.
//! Unix only (the Windows named-pipe path is compile-checked with the
//! msvc target and exercised in the Windows round).

#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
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
}

impl Helper {
    fn start() -> Helper {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        // Short path on purpose: Unix socket paths are capped (~108 bytes),
        // and spool/socket live here only for the test's lifetime.
        let dir = std::env::temp_dir().join(format!("runmyai-th-it-{}-{n}", std::process::id()));
        let agent = dir.join("agent");
        let socket = dir.join("s.sock");
        std::fs::create_dir_all(&agent).unwrap();
        let child = Command::new(helper_bin())
            .arg("--agent-dir")
            .arg(&agent)
            .arg("--socket")
            .arg(&socket)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn term-helper");
        let deadline = Instant::now() + Duration::from_secs(10);
        while !socket.exists() {
            assert!(Instant::now() < deadline, "helper socket never appeared");
            std::thread::sleep(Duration::from_millis(25));
        }
        let stream = UnixStream::connect(&socket).expect("connect helper socket");
        stream.set_read_timeout(Some(Duration::from_secs(15))).unwrap();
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
        for _ in 0..200 {
            let v = self.recv();
            if pred(&v) {
                return v;
            }
        }
        panic!("predicate never matched within 200 lines");
    }

    fn spool_dir(&self) -> PathBuf {
        self.dir.join("spool")
    }
}

impl Drop for Helper {
    fn drop(&mut self) {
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
