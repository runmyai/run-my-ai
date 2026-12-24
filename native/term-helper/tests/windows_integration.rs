//! The real helper binary on Windows: its pipe, commands in Git Bash on a hidden console, and what is left behind.
#![cfg(windows)]

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use term_helper::local::LocalStream;
use term_helper::protocol::{b64_decode, b64_encode, parse, serialize, Value};

static COUNTER: AtomicU64 = AtomicU64::new(0);
const BASH: &str = r"C:\Program Files\Git\bin\bash.exe";

fn s(v: &str) -> Value {
    Value::Str(v.to_string())
}

struct Helper {
    child: Child,
    dir: PathBuf,
    address: String,
    lines: BufReader<LocalStream>,
    writer: LocalStream,
    /// Events that came while a reply was waited for.
    early: std::collections::VecDeque<Value>,
}

fn connect(address: &str) -> (BufReader<LocalStream>, LocalStream) {
    let deadline = Instant::now() + Duration::from_secs(20);
    let stream = loop {
        match LocalStream::connect(address) {
            Ok(stream) => break stream,
            Err(e) => assert!(Instant::now() < deadline, "no helper: {e}"),
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
    let writer = stream.try_clone().unwrap();
    (BufReader::new(stream), writer)
}

impl Helper {
    fn start(more: &[&str]) -> Helper {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        // (a space and a non-English letter, as user names have them)
        let dir = std::env::temp_dir().join(format!("runmyai th é {}-{n}", std::process::id()));
        std::fs::create_dir_all(dir.join("work")).unwrap();
        let address = format!(r"\\.\pipe\runmyai-test-{}-{n}", std::process::id());
        let child = Command::new(env!("CARGO_BIN_EXE_term-helper"))
            .arg("--agent-dir")
            .arg(dir.join("agent"))
            .args(["--socket", &address])
            .args(more)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let (lines, writer) = connect(&address);
        Helper { child, dir, address, lines, writer, early: Default::default() }
    }

    fn read(&mut self) -> Value {
        let mut line = String::new();
        let n = self.lines.read_line(&mut line).expect("a line from the helper");
        assert!(n > 0, "the helper closed the connection");
        parse(line.trim()).unwrap()
    }

    fn ask(&mut self, kind: &str, fields: Vec<(&str, Value)>) -> Value {
        let id = format!("r{}", COUNTER.fetch_add(1, Ordering::SeqCst));
        let mut all = vec![("id".to_string(), s(&id)), ("type".to_string(), s(kind))];
        all.extend(fields.into_iter().map(|(k, v)| (k.to_string(), v)));
        writeln!(self.writer, "{}", serialize(&Value::Obj(all))).unwrap();
        loop {
            let v = self.read();
            if v.get("id").and_then(Value::as_str) == Some(&id) && v.get("type").is_none() {
                assert_eq!(v.get("ok").and_then(Value::as_bool), Some(true), "{kind}: {v:?}");
                return v;
            }
            self.early.push_back(v);
        }
    }

    fn event(&mut self) -> Value {
        self.early.pop_front().unwrap_or_else(|| self.read())
    }

    fn spawn(&mut self, job: &str, kind: &str, argv: &[&str]) -> u32 {
        let mut fields = vec![
            ("jobId", s(job)),
            ("kind", s(kind)),
            ("argv", Value::Arr(argv.iter().map(|a| s(a)).collect())),
            ("env", Value::Obj(std::env::vars().map(|(k, v)| (k, Value::Str(v))).collect())),
            ("cwd", s(self.dir.join("work").to_str().unwrap())),
            ("spoolPath", s(self.dir.join(format!("{job}.out")).to_str().unwrap())),
            ("cols", Value::Num(120.0)),
            ("rows", Value::Num(30.0)),
        ];
        if kind == "command" {
            fields.push(("tmpDir", s(self.dir.join("tmp").join(job).to_str().unwrap())));
        }
        self.ask("spawn", fields).get("pid").and_then(Value::as_i64).unwrap() as u32
    }

    fn bash(&mut self, job: &str, command: &str) -> u32 {
        self.spawn(job, "command", &[BASH, "-c", command])
    }

    /// Events until [until] says so; returns that event and the output so far.
    fn until(&mut self, until: impl Fn(&Value, &str) -> bool) -> (Value, String) {
        let mut output = String::new();
        loop {
            let v = self.event();
            if v.get("type").and_then(Value::as_str) == Some("output") {
                let data = b64_decode(v.get("dataB64").and_then(Value::as_str).unwrap()).unwrap();
                output.push_str(&String::from_utf8_lossy(&data));
            }
            if until(&v, &output) {
                return (v, output);
            }
        }
    }

    fn exit(&mut self) -> (Option<i64>, String) {
        let (v, output) = self.until(|v, _| v.get("type").and_then(Value::as_str) == Some("exit"));
        (v.get("code").and_then(Value::as_i64), output)
    }

    fn write(&mut self, job: &str, text: &str) {
        self.ask("write", vec![("jobId", s(job)), ("dataB64", s(&b64_encode(text.as_bytes())))]);
    }
}

impl Drop for Helper {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// The running programs whose command line holds [mark].
fn running(mark: &str) -> usize {
    let list = format!(
        "Get-CimInstance Win32_Process | Where-Object {{ $_.CommandLine -like '*{mark}*' -and $_.Name -ne 'powershell.exe' }} | ForEach-Object {{ \"$($_.ProcessId) $($_.Name) $($_.CommandLine)\" }}"
    );
    let out = Command::new("powershell").args(["-NoProfile", "-Command", &list]).output().unwrap();
    let found = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if !found.is_empty() {
        println!("running: {found}");
    }
    found.lines().count()
}

#[test]
fn a_command_runs_and_its_whole_output_comes_before_its_end() {
    let mut h = Helper::start(&[]);
    let started = Instant::now();
    h.bash("a", "printf 'héllo\\n'; pwd; echo $TMPDIR; seq 1 400; echo last; exit 3");
    let (code, output) = h.exit();
    let took = started.elapsed();
    println!("{took:?} {:?}", &output[..output.len().min(400)]);
    assert_eq!(code, Some(3));
    assert!(output.starts_with("héllo\r\n"), "{output:?}");
    assert!(output.contains("héllo") && output.contains("work") && output.contains("400"), "{output}");
    assert!(output.contains("last"), "the end is missing: {output:?}");
    assert!(took < Duration::from_millis(2500), "{took:?}");
    // A long line stays one line.
    h.bash("b", "printf 'x%.0s' $(seq 1 500); echo");
    let (_, output) = h.exit();
    println!("{output:?}");
    assert!(output.contains(&"x".repeat(500)), "{output:?}");
    h.bash("d", "printf 'one\\n\\n\\n   two\\n\\tthree\\n'; printf '\\r1 %%'; sleep 0.1; printf '\\r2 %%\\n'");
    let (_, output) = h.exit();
    assert_eq!(output, "one\r\n\r\n\r\n   two\r\n        three\r\n1 %\r2 %\r\n");
}

#[test]
fn a_question_is_noticed_and_answered() {
    let mut h = Helper::start(&[]);
    h.bash("q", "read -p 'Name? ' n; echo \"hi $n\"");
    let (v, _) = h.until(|v, _| v.get("type").and_then(Value::as_str) == Some("waiting_input"));
    assert_eq!(v.get("tailText").and_then(Value::as_str), Some("Name? "));
    h.write("q", "Ada\n");
    let (code, output) = h.exit();
    assert_eq!(code, Some(0));
    assert!(output.contains("hi Ada"), "{output:?}");
    // A Windows program takes only the Enter key itself.
    h.bash("w", "cmd //v:on //c 'set /p c=Color? & set /p d=Size? & echo got !c! !d!'");
    h.until(|_, output| output.contains("Color?"));
    h.write("w", "red\nbig\n");
    let (code, output) = h.exit();
    assert_eq!(code, Some(0));
    assert!(output.contains("got red big"), "{output:?}");
}

#[test]
fn a_password_prompt_is_noticed_and_over_once_answered() {
    let mut h = Helper::start(&[]);
    h.bash("p", "read -s -p 'Password: ' p; echo; sleep 1; echo \"${#p} signs\"");
    let kind = |v: &Value| v.get("type").and_then(Value::as_str).unwrap_or("").to_string();
    h.until(|v, _| kind(v) == "echo_off");
    h.write("p", "secret\n");
    h.until(|v, _| kind(v) == "echo_on");
    let (code, output) = h.exit();
    assert_eq!(code, Some(0));
    assert!(output.contains("6 signs") && !output.contains("secret"), "{output:?}");
}

#[test]
fn stop_ends_everything_the_command_started() {
    let mut h = Helper::start(&[]);
    h.bash("s", "trap '' INT; sleep 31471 & sleep 31471 & echo up; while true; do sleep 31471; done");
    h.until(|_, output| output.contains("up"));
    assert!(running("sleep*31471") >= 2);
    h.ask("stop", vec![("jobId", s("s")), ("graceMs", Value::Num(500.0))]);
    h.exit();
    assert_eq!(running("sleep*31471"), 0);
}

#[test]
fn ctrl_c_ends_a_command_politely() {
    let mut h = Helper::start(&[]);
    h.bash("c", "trap 'echo bye; exit 7' INT; echo up; while true; do sleep 0.2; done");
    h.until(|_, output| output.contains("up"));
    h.ask("stop", vec![("jobId", s("c")), ("graceMs", Value::Num(8000.0))]);
    let (code, output) = h.exit();
    assert_eq!(code, Some(7), "{output:?}");
    assert!(output.contains("bye"), "{output:?}");
}

#[test]
fn what_a_command_leaves_running_ends_with_the_helper() {
    let mut h = Helper::start(&[]);
    h.bash("l", "sleep 31472 & echo done");
    let (code, output) = h.exit();
    assert_eq!(code, Some(0));
    assert!(output.contains("done"));
    assert!(running("sleep*31472") >= 1, "the server it started was ended with it");
    h.child.kill().unwrap();
    h.child.wait().unwrap();
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(running("sleep*31472"), 0);
}

#[test]
fn the_helper_ends_with_the_app() {
    let mut app = Command::new("cmd").args(["/c", "pause"]).stdin(Stdio::piped()).stdout(Stdio::null()).spawn().unwrap();
    let pid = app.id().to_string();
    let mut h = Helper::start(&["--parent-pid", &pid]);
    h.bash("w", "echo up; sleep 31473");
    h.until(|_, output| output.contains("up"));
    app.kill().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while h.child.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the helper goes on without the app");
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(running("sleep*31473"), 0);
}

#[test]
fn a_pipe_job_gets_plain_bytes_and_the_end_of_its_input() {
    let mut h = Helper::start(&[]);
    h.spawn("p", "pipe", &[BASH, "-c", "echo oops >&2; cat"]);
    h.write("p", "one\ntwo\n");
    h.until(|_, output| output.contains("two"));
    h.ask("close_stdin", vec![("jobId", s("p"))]);
    assert_eq!(h.exit().0, Some(0));
    assert_eq!(std::fs::read(h.dir.join("p.out")).unwrap(), b"one\ntwo\n");
}

#[test]
fn a_server_is_noticed_and_a_second_client_goes_on() {
    let mut h = Helper::start(&[]);
    h.bash("web", "python -m http.server 0 --bind 127.0.0.1");
    let (v, _) = h.until(|v, _| v.get("type").and_then(Value::as_str) == Some("listening"));
    assert!(v.get("port").and_then(Value::as_i64).unwrap() > 0);
    // The assistant restarted: a new connection finds the job still there.
    let (lines, writer) = connect(&h.address);
    (h.lines, h.writer) = (lines, writer);
    let jobs = h.ask("list", vec![]);
    let job = &jobs.get("jobs").and_then(Value::as_seq).unwrap()[0];
    assert_eq!(job.get("state").and_then(Value::as_str), Some("running"));
}

#[test]
fn rg_in_a_command_searches_inside_pdf_and_word_files() {
    let mut h = Helper::start(&[]);
    let work = h.dir.join("work");
    std::fs::write(work.join("bill é.pdf"), b"%PDF-1.4 raw").unwrap();
    std::fs::write(work.join("plain.txt"), "needle in plain text\n").unwrap();
    h.bash("rg", "rg --no-heading needle . | cat");
    let (v, before) = h.until(|v, _| v.get("type").and_then(Value::as_str) == Some("extract_text_request"));
    let spool = v.get("path").and_then(Value::as_str).unwrap().to_string();
    assert_eq!(std::fs::read(Path::new(&spool)).unwrap(), b"%PDF-1.4 raw");
    let id = v.get("id").and_then(Value::as_str).unwrap().to_string();
    h.ask("extract_text_reply", vec![("extractId", s(&id)), ("text", s("the needle on page 1\n"))]);
    let (code, output) = h.exit();
    let output = before + &output;
    assert_eq!(code, Some(0));
    assert!(output.contains("the needle on page 1") && output.contains("needle in plain text"), "{output:?}");
}
