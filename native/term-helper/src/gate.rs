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
    /// Test-only hostname pins (`RUNMYAI_GATE_TEST_HOSTS=a=127.0.0.1,...`):
    /// integration tests resolve fake names to local addresses without
    /// touching /etc/hosts. Unset in production.
    test_hosts: HashMap<String, std::net::IpAddr>,
}

impl GateState {
    pub fn new(agent_dir: &std::path::Path) -> Arc<GateState> {
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(agent_dir.join("gate.log"))
            .ok();
        let test_hosts = std::env::var("RUNMYAI_GATE_TEST_HOSTS")
            .map(|v| {
                v.split(',')
                    .filter_map(|kv| {
                        let (name, ip) = kv.split_once('=')?;
                        Some((name.trim().to_ascii_lowercase(), ip.trim().parse::<std::net::IpAddr>().ok()?))
                    })
                    .collect()
            })
            .unwrap_or_default();
        Arc::new(GateState {
            supervisors: Mutex::new(HashMap::new()),
            log: Mutex::new(log),
            test_hosts,
        })
    }

    pub fn register(&self, port: u16, sup: Arc<Supervisor>) {
        self.supervisors.lock().unwrap().insert(port, sup);
    }

    pub fn test_host(&self, host: &str) -> Option<std::net::IpAddr> {
        self.test_hosts.get(&host.to_ascii_lowercase()).copied()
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

    // Resolve the target ONCE (test-host map or IP literal or system DNS):
    // classification and dialing both use these exact addresses — no second
    // lookup between decision and dial (DNS rebinding cannot swap targets).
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
        // Everything after the first line, verbatim (connection headers are
        // stripped below when the head is finalized).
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
    let is_ip_literal = host.parse::<std::net::IpAddr>().is_ok();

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
    let log = |decision: &str, uploaded: u64, downloaded: u64, state: &GateState| {
        state.log(&format!(
            "{} job={job_id} host={host}:{target_port} decision={decision} up={uploaded} down={downloaded} kind={kind}",
            now_ms()
        ));
    };

    let addrs: Vec<std::net::SocketAddr> = resolve_gate(&state, &host, target_port);
    if addrs.is_empty() {
        let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
        log("resolve-failed", 0, 0, &state);
        return;
    }
    let loopback_addr = addrs.iter().find(|a| classify_addr(a.ip()) == AddrClass::Loopback).copied();
    let nonpublic_addr = addrs
        .iter()
        .find(|a| classify_addr(a.ip()) == AddrClass::NonPublic)
        .copied();

    // Dial candidates are pinned at decision time: only addresses judged
    // here are ever dialed, and never via a second lookup.
    let mut decision = "deny";
    let mut allow = false;
    let mut dial_candidates: Vec<std::net::SocketAddr> = Vec::new();
    if let Some(addr) = loopback_addr {
        // Loopback through the gate gets the connect judge's own rule: the
        // job's own ports pass, the gate port itself is refused (no proxy
        // loops), anything else asks as `other`.
        let place = if is_ip_literal {
            format!("{host}:{target_port} (this PC)")
        } else {
            format!("{host} -> {} (this PC)", addr.ip())
        };
        if target_port == port {
            if let Some(s) = &sup {
                s.record_denied("other", &place);
            }
        } else if let Some(s) = &sup {
            if s.own_port(target_port) {
                allow = true;
                decision = "loopback";
                dial_candidates = vec![addr];
            } else if s.spec_ref().offline {
                // Loopback stays reachable offline, but still asks like the judge.
                let d = s.ask_while("other", &place, None, Some(&host), peer_pid.unwrap_or(0) as u32, still_open(&client));
                if d.allows() {
                    allow = true;
                    decision = "allow";
                    dial_candidates = vec![addr];
                } else {
                    s.record_denied("other", &place);
                }
            } else if s.spec_ref().profile == crate::sandbox::Profile::Full {
                allow = true;
                decision = "allow";
                dial_candidates = vec![addr];
            } else {
                let d = s.ask_while("other", &place, None, Some(&host), peer_pid.unwrap_or(0) as u32, still_open(&client));
                if d.allows() {
                    allow = true;
                    decision = "allow";
                    dial_candidates = vec![addr];
                } else {
                    s.record_denied("other", &place);
                }
            }
        }
    } else if let Some(addr) = nonpublic_addr {
        // A public name resolving to this PC / the local network: judged by
        // its resolved address, never by name alone.
        let place = if is_ip_literal {
            format!("{host}:{target_port} (your local network)")
        } else {
            format!("{host} -> {} (your local network)", addr.ip())
        };
        if let Some(s) = &sup {
            if s.spec_ref().offline {
                s.record_denied("other", &place);
            } else if s.host_preallowed("other", &host_lc) {
                allow = true;
                decision = "preallowed";
                dial_candidates = vec![addr];
            } else {
                let d = s.ask_while("other", &place, None, Some(&host), peer_pid.unwrap_or(0) as u32, still_open(&client));
                if d.allows() {
                    allow = true;
                    decision = "allow";
                    dial_candidates = vec![addr];
                } else {
                    s.record_denied("other", &place);
                }
            }
        }
    } else if let Some(s) = &sup {
        // All-public target: the normal website/send flow.
        if s.spec_ref().offline {
            decision = "offline";
            s.record_denied(kind, &host);
        } else if s.spec_ref().profile == crate::sandbox::Profile::Full {
            allow = true;
            decision = "allow";
            dial_candidates = addrs.clone();
        } else if s.host_preallowed(kind, &host_lc) {
            allow = true;
            decision = "preallowed";
            dial_candidates = addrs.clone();
        } else {
            let d = s.ask_while(kind, &host, None, Some(&host), peer_pid.unwrap_or(0) as u32, still_open(&client));
            if d.allows() {
                allow = true;
                decision = "allow";
                dial_candidates = addrs.clone();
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
    for addr in &dial_candidates {
        if let Ok(s) = TcpStream::connect_timeout(addr, Duration::from_secs(15)) {
            upstream = Some(s);
            break;
        }
    }
    let Some(mut up) = upstream else {
        let _ = client.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n");
        log("dial-failed", 0, 0, &state);
        return;
    };
    if is_connect {
        if client.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").is_err() {
            return;
        }
    } else if up.write_all(&close_head(&send_head)).is_err() {
        return;
    }
    if !leftover.is_empty() && up.write_all(&leftover).is_err() {
        return;
    }
    let downloaded = Arc::new(AtomicU64::new(0));
    let uploaded = Arc::new(AtomicU64::new(0));
    let mut up_read = match up.try_clone() {
        Ok(u) => u,
        Err(_) => return,
    };
    let mut client_write = match client.try_clone() {
        Ok(c) => c,
        Err(_) => return,
    };
    let downloaded_c = Arc::clone(&downloaded);
    let pump_down = std::thread::spawn(move || {
        let mut buf = [0u8; 16384];
        loop {
            match up_read.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    downloaded_c.fetch_add(n as u64, Ordering::SeqCst);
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
                uploaded.fetch_add(n as u64, Ordering::SeqCst);
                if up.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let _ = up.shutdown(std::net::Shutdown::Write);
    let _ = pump_down.join();
    log(
        decision,
        uploaded.load(Ordering::SeqCst),
        downloaded.load(Ordering::SeqCst),
        &state,
    );
}

fn still_open(client: &TcpStream) -> impl Fn() -> bool {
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
}

/// Strips Connection / Proxy-Connection / Keep-Alive headers from a plain
/// HTTP head and appends `Connection: close`, so every plain request is
/// its own judged connection (no keep-alive reuse to a second, unjudged
/// host on the same client socket).
fn close_head(head: &[u8]) -> Vec<u8> {
    let text = String::from_utf8_lossy(head);
    let mut lines: Vec<String> = Vec::new();
    for (i, line) in text.split("\r\n").enumerate() {
        if i == 0 {
            lines.push(line.to_string());
            continue;
        }
        if line.is_empty() {
            continue;
        }
        let name = line.split(':').next().unwrap_or("").trim().to_ascii_lowercase();
        if name == "connection" || name == "proxy-connection" || name == "keep-alive" {
            continue;
        }
        lines.push(line.to_string());
    }
    lines.push("Connection: close".to_string());
    lines.push(String::new());
    lines.push(String::new());
    lines.join("\r\n").into_bytes()
}

#[derive(PartialEq, Eq, Clone, Copy)]
enum AddrClass {
    Loopback,
    NonPublic,
    Public,
}

// Address classification ranges ported from openai/codex
// codex-rs/network-proxy/src/policy.rs `is_non_public_ip` (Apache-2.0):
// std helpers for loopback/private/link-local/unspecified/multicast/
// broadcast, plus the CIDR ranges std does not cover (0/8, CGNAT
// 100.64/10, 192.0.0/24, TEST-NETs, benchmarking 198.18/15, reserved
// 240/4; IPv6 unique-local/link-local and 64:ff9b:1::/48). NAT64
// well-known-prefix embeddings (64:ff9b::/96) are unwrapped to their
// embedded IPv4 first, as Codex's `canonical_ip_for_restrictions` does.
fn classify_addr(ip: std::net::IpAddr) -> AddrClass {
    use std::net::IpAddr;
    let ip = canonical_ip(ip);
    match ip {
        IpAddr::V4(v4) if v4.is_loopback() => AddrClass::Loopback,
        IpAddr::V6(v6) if v6.is_loopback() => AddrClass::Loopback,
        _ if is_non_public_ip(ip) => AddrClass::NonPublic,
        _ => AddrClass::Public,
    }
}

fn canonical_ip(ip: std::net::IpAddr) -> std::net::IpAddr {
    use std::net::IpAddr;
    match ip {
        IpAddr::V6(v6) => {
            if v6.segments().starts_with(&[0x64, 0xff9b, 0, 0, 0, 0]) {
                let o = v6.octets();
                return IpAddr::V4(std::net::Ipv4Addr::new(o[12], o[13], o[14], o[15]));
            }
            match v6.to_ipv4_mapped() {
                Some(v4) => IpAddr::V4(v4),
                None => IpAddr::V6(v6),
            }
        }
        v4 => v4,
    }
}

fn is_non_public_ip(ip: std::net::IpAddr) -> bool {
    use std::net::IpAddr;
    match canonical_ip(ip) {
        IpAddr::V4(v4) => is_non_public_ipv4(v4),
        IpAddr::V6(v6) => is_non_public_ipv6(v6),
    }
}

fn is_non_public_ipv4(ip: std::net::Ipv4Addr) -> bool {
    ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_multicast()
        || ip.is_broadcast()
        || ipv4_in_cidr(ip, [0, 0, 0, 0], 8)
        || ipv4_in_cidr(ip, [100, 64, 0, 0], 10)
        || ipv4_in_cidr(ip, [192, 0, 0, 0], 24)
        || ipv4_in_cidr(ip, [192, 0, 2, 0], 24)
        || ipv4_in_cidr(ip, [198, 18, 0, 0], 15)
        || ipv4_in_cidr(ip, [198, 51, 100, 0], 24)
        || ipv4_in_cidr(ip, [203, 0, 113, 0], 24)
        || ipv4_in_cidr(ip, [240, 0, 0, 0], 4)
}

fn ipv4_in_cidr(ip: std::net::Ipv4Addr, base: [u8; 4], prefix: u8) -> bool {
    let ip = u32::from(ip);
    let base = u32::from(std::net::Ipv4Addr::from(base));
    let mask = if prefix == 0 { 0 } else { u32::MAX << (32 - prefix) };
    (ip & mask) == (base & mask)
}

fn is_non_public_ipv6(ip: std::net::Ipv6Addr) -> bool {
    if let Some(v4) = ip.to_ipv4() {
        return is_non_public_ipv4(v4) || ip.is_loopback();
    }
    if ip.segments().starts_with(&[0x64, 0xff9b, 1]) {
        return true;
    }
    ip.is_loopback()
        || ip.is_unspecified()
        || ip.is_multicast()
        || ip.is_unique_local()
        || ip.is_unicast_link_local()
}

fn resolve_gate(state: &GateState, host: &str, port: u16) -> Vec<std::net::SocketAddr> {
    if let Some(ip) = state.test_host(host) {
        return vec![std::net::SocketAddr::new(ip, port)];
    }
    if let Ok(ip) = host.parse::<std::net::IpAddr>() {
        return vec![std::net::SocketAddr::new(ip, port)];
    }
    match (host, port).to_socket_addrs() {
        Ok(it) => it.collect(),
        Err(_) => Vec::new(),
    }
}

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
