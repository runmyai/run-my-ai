//! The network gate: one ephemeral loopback listener per boxed job.
//! Programs reach the internet only through here (proxy env / ssh shim):
//! every CONNECT or absolute-form request is judged per host through the
//! job supervisor's normal permission channel, then the helper dials
//! upstream outside every box and pumps bytes both ways. Payloads are
//! never logged; the gate log records (host, program, bytes, decision)
//! per connection.
//
// Attribution is by listener port (each job gets its own listener, whose
// port is written into the job's proxy env at spawn): TCP SO_PEERCRED
// proved useless on this kernel (it returns pid 0 / uid -1 even for
// same-process peers), while a unix-socket listener would break clients
// that only speak TCP proxy URLs.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::jobs::JobShared;
use crate::sandbox::Supervisor;

/// Shared gate state: which supervisor owns each job's listener port, and
/// the gate log file. One per helper process, owned by the registry.
pub struct GateState {
    supervisors: Mutex<HashMap<u16, Arc<Supervisor>>>,
    log: Mutex<Option<std::fs::File>>,
}

impl GateState {
    pub fn new(agent_dir: &std::path::Path) -> Arc<GateState> {
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(agent_dir.join("gate.log"))
            .ok();
        Arc::new(GateState {
            supervisors: Mutex::new(HashMap::new()),
            log: Mutex::new(log),
        })
    }

    pub fn register(&self, port: u16, sup: Arc<Supervisor>) {
        self.supervisors.lock().unwrap().insert(port, sup);
    }

    pub fn for_port(&self, port: u16) -> Option<Arc<Supervisor>> {
        self.supervisors.lock().unwrap().get(&port).map(Arc::clone)
    }

    pub fn log(&self, line: &str) {
        if let Ok(mut f) = self.log.lock() {
            if let Some(file) = f.as_mut() {
                let _ = writeln!(file, "{line}");
            }
        }
    }
}

pub struct Gate {
    pub port: u16,
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn is_loopback_host(host: &str) -> bool {
    host == "localhost" || host == "::1" || host == "[::1]" || host.starts_with("127.")
}

fn host_of(authority: &str) -> (String, Option<u16>) {
    if let Some(rest) = authority.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            let host = rest[..end].to_string();
            let port = rest[end + 1..]
                .strip_prefix(':')
                .and_then(|p| p.parse::<u16>().ok());
            return (host, port);
        }
    }
    match authority.rsplit_once(':') {
        Some((h, p)) => {
            if let Ok(port) = p.parse::<u16>() {
                (h.to_string(), Some(port))
            } else {
                (authority.to_string(), None)
            }
        }
        None => (authority.to_string(), None),
    }
}

struct ParsedRequest {
    method: String,
    target: String,
    headers: HashMap<String, String>,
}

fn parse_head(buf: &[u8]) -> Option<ParsedRequest> {
    let text = String::from_utf8_lossy(buf);
    let mut lines = text.split("\r\n");
    let first = lines.next()?;
    let mut parts = first.splitn(3, ' ');
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();
    let mut headers = HashMap::new();
    for line in lines {
        if line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    Some(ParsedRequest {
        method,
        target,
        headers,
    })
}

fn find_head_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4)
}

fn peer_pid_of(stream: &TcpStream) -> Option<i32> {
    use std::os::unix::io::AsRawFd;
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::ucred>() as u32;
    let r = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            &mut cred as *mut libc::ucred as *mut libc::c_void,
            &mut len,
        )
    };
    if r == 0 && cred.pid > 0 {
        Some(cred.pid)
    } else {
        None
    }
}

impl Gate {
    /// Binds this job's own gate listener and spawns its accept loop. The
    /// loop ends when the job exits (shared.exited), closing the listener.
    pub fn start_for_job(state: Arc<GateState>, shared: Arc<JobShared>) -> std::io::Result<Gate> {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let port = listener.local_addr()?.port();
        listener.set_nonblocking(true)?;
        std::thread::Builder::new()
            .name("gate-accept".to_string())
            .spawn(move || {
                loop {
                    if shared.exited.lock().unwrap().is_some() {
                        break;
                    }
                    match listener.accept() {
                        Ok((stream, _)) => {
                            let state = Arc::clone(&state);
                            let _ = std::thread::Builder::new()
                                .name("gate-client".to_string())
                                .spawn(move || handle_client(stream, state, port));
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(10));
                        }
                        Err(_) => {
                            if shared.exited.lock().unwrap().is_some() {
                                break;
                            }
                            std::thread::sleep(Duration::from_millis(10));
                        }
                    }
                }
            })?;
        Ok(Gate { port })
    }
}

fn handle_client(mut client: TcpStream, state: Arc<GateState>, port: u16) {
    let peer_pid = peer_pid_of(&client);
    let _ = client.set_read_timeout(Some(Duration::from_secs(30)));
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 4096];
    let head_end;
    loop {
        match client.read(&mut chunk) {
            Ok(0) => return,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if let Some(pos) = find_head_end(&buf) {
                    head_end = pos;
                    break;
                }
                if buf.len() > 16_384 {
                    let _ = client.write_all(b"HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\n\r\n");
                    return;
                }
            }
            Err(_) => return,
        }
    }
    let Some(req) = parse_head(&buf[..head_end]) else {
        let _ = client.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
        return;
    };
    let leftover = buf[head_end..].to_vec();

    let (host, target_port, is_connect, send_head): (String, u16, bool, Vec<u8>) = if req.method == "CONNECT" {
        let (h, p) = host_of(&req.target);
        (h, p.unwrap_or(443), true, Vec::new())
    } else if let Some(rest) = req
        .target
        .strip_prefix("http://")
        .or_else(|| req.target.strip_prefix("https://"))
    {
        let (authority, path) = match rest.find('/') {
            Some(i) => (&rest[..i], &rest[i..]),
            None => (rest, "/"),
        };
        let (h, p) = host_of(authority);
        let default_port = if req.target.starts_with("https://") { 443 } else { 80 };
        let mut head = format!("{} {} HTTP/1.1\r\n", req.method, path).into_bytes();
        if let Some(pos) = buf[..head_end].windows(2).position(|w| w == b"\r\n") {
            head.extend_from_slice(&buf[pos + 2..head_end]);
        }
        (h, p.unwrap_or(default_port), false, head)
    } else if req.target.starts_with('/') {
        let host_header = req.headers.get("host").cloned().unwrap_or_default();
        let (h, p) = host_of(&host_header);
        (h, p.unwrap_or(80), false, buf[..head_end].to_vec())
    } else {
        let _ = client.write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
        return;
    };
    let host_lc = host.to_ascii_lowercase();

    // Attribution is by listener port (this listener belongs to exactly one
    // job). The supervisor registers itself at spawn handshake, moments
    // after the listener exists; wait briefly for it, then fail closed.
    let mut sup: Option<Arc<Supervisor>> = None;
    for _ in 0..50 {
        sup = state.for_port(port);
        if sup.is_some() {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let job_id = sup.as_ref().map(|s| s.job_id().to_string()).unwrap_or_else(|| "-".to_string());
    let method_u = req.method.to_ascii_uppercase();
    let kind = if method_u == "POST" || method_u == "PUT" || method_u == "PATCH" {
        "send"
    } else {
        "website"
    };
    let log = |decision: &str, up: u64, down: u64, state: &GateState| {
        state.log(&format!(
            "{} job={job_id} host={host}:{target_port} decision={decision} up={down} down={up} kind={kind}",
            now_ms()
        ));
    };

    let mut decision = "deny";
    let mut allow = false;
    if is_loopback_host(&host_lc) {
        allow = true;
        decision = "loopback";
    } else if let Some(s) = &sup {
        if s.spec_ref().offline {
            decision = "offline";
            s.record_denied(kind, &host);
        } else if s.host_preallowed(kind, &host_lc) {
            allow = true;
            decision = "preallowed";
        } else {
            let still_open = {
                use std::os::unix::io::AsRawFd;
                let fd = client.as_raw_fd();
                let open = Arc::new(AtomicBool::new(true));
                move || {
                    if !open.load(Ordering::SeqCst) {
                        return false;
                    }
                    let mut pfd = libc::pollfd {
                        fd,
                        events: libc::POLLIN,
                        revents: 0,
                    };
                    let r = unsafe { libc::poll(&mut pfd, 1, 0) };
                    r <= 0 || pfd.revents & (libc::POLLHUP | libc::POLLERR) == 0
                }
            };
            let d = s.ask_while(kind, &host, None, Some(&host), peer_pid.unwrap_or(0) as u32, still_open);
            if d.allows() {
                allow = true;
                decision = "allow";
            } else {
                s.record_denied(kind, &host);
            }
        }
    }
    if !allow {
        let _ = client.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
        log(decision, 0, 0, &state);
        return;
    }

    let mut upstream: Option<TcpStream> = None;
    if let Ok(addrs) = (host.as_str(), target_port).to_socket_addrs() {
        for addr in addrs {
            if let Ok(s) = TcpStream::connect_timeout(&addr, Duration::from_secs(15)) {
                upstream = Some(s);
                break;
            }
        }
    };
    let Some(mut up) = upstream else {
        let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
        log("dial-failed", 0, 0, &state);
        return;
    };
    if is_connect {
        if client.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").is_err() {
            return;
        }
    } else if up.write_all(&send_head).is_err() {
        return;
    }
    if !leftover.is_empty() && up.write_all(&leftover).is_err() {
        return;
    }
    let up_count = Arc::new(AtomicU64::new(0));
    let down_count = Arc::new(AtomicU64::new(0));
    let mut up_read = match up.try_clone() {
        Ok(u) => u,
        Err(_) => return,
    };
    let mut client_write = match client.try_clone() {
        Ok(c) => c,
        Err(_) => return,
    };
    let up_count_c = Arc::clone(&up_count);
    let pump_up = std::thread::spawn(move || {
        let mut buf = [0u8; 16384];
        loop {
            match up_read.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    up_count_c.fetch_add(n as u64, Ordering::SeqCst);
                    if client_write.write_all(&buf[..n]).is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        let _ = client_write.shutdown(std::net::Shutdown::Write);
    });
    let mut buf = [0u8; 16384];
    loop {
        match client.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                down_count.fetch_add(n as u64, Ordering::SeqCst);
                if up.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let _ = up.shutdown(std::net::Shutdown::Write);
    let _ = pump_up.join();
    log(
        decision,
        up_count.load(Ordering::SeqCst),
        down_count.load(Ordering::SeqCst),
        &state,
    );
}

/// The `term-helper connect --host H --port P` subcommand: dial the gate,
/// speak CONNECT, then splice stdin/stdout to the tunnel. Exit 0 when the
/// tunnel closes cleanly both ways, 1 on any failure.
pub fn run_connect() -> i32 {
    let args: Vec<String> = std::env::args().collect();
    let mut host: Option<String> = None;
    let mut port: Option<u16> = None;
    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--host" => {
                i += 1;
                host = args.get(i).cloned();
            }
            "--port" => {
                i += 1;
                port = args.get(i).and_then(|v| v.parse::<u16>().ok());
            }
            other => {
                eprintln!("connect: unknown argument {other}");
                return 1;
            }
        }
        i += 1;
    }
    let (Some(host), Some(port)) = (host, port) else {
        eprintln!("connect: --host and --port are required");
        return 1;
    };
    let gate_port = match std::env::var("RUNMYAI_GATE_PORT").ok().and_then(|v| v.parse::<u16>().ok()) {
        Some(p) => p,
        None => match std::env::var("http_proxy").or_else(|_| std::env::var("HTTP_PROXY")) {
            Ok(v) => {
                let authority = v.trim_start_matches("http://");
                authority.rsplit(':').next().and_then(|p| p.parse::<u16>().ok()).unwrap_or(0)
            }
            Err(_) => 0,
        },
    };
    if gate_port == 0 {
        eprintln!("connect: no gate port (RUNMYAI_GATE_PORT unset)");
        return 1;
    }
    let mut gate = match TcpStream::connect(("127.0.0.1", gate_port)) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("connect: gate dial failed: {e}");
            return 1;
        }
    };
    let authority = if host.contains(':') && !host.starts_with('[') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    };
    let request = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n\r\n");
    if gate.write_all(request.as_bytes()).is_err() {
        eprintln!("connect: gate write failed");
        return 1;
    }
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 1024];
    let head_end;
    loop {
        match gate.read(&mut chunk) {
            Ok(0) => {
                eprintln!("connect: gate closed during CONNECT");
                return 1;
            }
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if let Some(pos) = find_head_end(&buf) {
                    head_end = pos;
                    break;
                }
                if buf.len() > 16_384 {
                    eprintln!("connect: gate response too large");
                    return 1;
                }
            }
            Err(e) => {
                eprintln!("connect: gate read failed: {e}");
                return 1;
            }
        }
    }
    let status_line = String::from_utf8_lossy(&buf[..head_end]).lines().next().unwrap_or_default().to_string();
    if !status_line.contains(" 200") {
        eprintln!("connect: gate refused: {status_line}");
        return 1;
    }
    let leftover = buf[head_end..].to_vec();
    let mut stdin = std::io::stdin();
    let mut stdout = std::io::stdout();
    if !leftover.is_empty() && stdout.write_all(&leftover).is_err() {
        return 1;
    }
    let mut gate_write = match gate.try_clone() {
        Ok(g) => g,
        Err(_) => return 1,
    };
    let _to_gate = std::thread::spawn(move || {
        let mut buf = [0u8; 16384];
        loop {
            match stdin.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if gate_write.write_all(&buf[..n]).is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        let _ = gate_write.shutdown(std::net::Shutdown::Write);
    });
    let mut buf = [0u8; 16384];
    loop {
        match gate.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if stdout.write_all(&buf[..n]).is_err() {
                    break;
                }
                let _ = stdout.flush();
            }
            Err(_) => break,
        }
    }
    // Upstream EOF (or write failure): exit now. Joining the stdin thread
    // would deadlock — the ssh client holding our stdin pipe is itself
    // waiting for our stdout to close (i.e. for this process to exit).
    let _ = stdout.flush();
    0
}
