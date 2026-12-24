//! Per-job detectors (design section 5): waiting for input, echo off
//! (password hand-off), listening ports, and 10-minute quiet. One thread
//! per job, ticking every 250 ms; events go to the shared line channel the
//! harness connection drains.

use std::collections::HashSet;
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use crate::jobs::Job;
use crate::proc::Platform;
use crate::protocol::{serialize, Value};

pub struct DetectorConfig {
    pub tick: Duration,
    /// Quiet threshold (design: 10 min; tests shrink it via env).
    pub quiet_after: Duration,
}

impl Default for DetectorConfig {
    fn default() -> Self {
        let quiet_secs = std::env::var("RUNMYAI_TERM_HELPER_QUIET_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(600);
        DetectorConfig {
            tick: Duration::from_millis(250),
            quiet_after: Duration::from_secs(quiet_secs),
        }
    }
}

pub fn start(job: Arc<Job>, platform: Arc<Platform>, events: mpsc::Sender<String>) {
    // Pipe jobs have no terminal to detect on (no echo, no foreground group, no prompt tail).
    if job.kind == crate::jobs::KIND_PIPE {
        return;
    }
    let config = DetectorConfig::default();
    std::thread::Builder::new()
        .name(format!("job-detect-{}", job.job_id))
        .spawn(move || run(job, platform, events, config))
        .ok();
}

fn emit(events: &mpsc::Sender<String>, value: Value) {
    let _ = events.send(serialize(&value));
}

/// Trailing fragment after the last newline ("" when output ends with \n).
fn pending_fragment(tail: &[u8]) -> Vec<u8> {
    match tail.iter().rposition(|b| *b == b'\n') {
        Some(idx) => tail[idx + 1..].to_vec(),
        None => tail.to_vec(),
    }
}

#[cfg(target_os = "linux")]
fn syscall_is_read(pid: u32) -> Option<bool> {
    // /proc/<pid>/syscall first field is the syscall number (read is 0 on x86-64, 63 on ARM64), or
    // "-1" when the kernel cannot report it (running/unreadable).
    let text = std::fs::read_to_string(format!("/proc/{pid}/syscall")).ok()?;
    let first = text.split_whitespace().next()?;
    let read = if cfg!(target_arch = "x86_64") { "0" } else { "63" };
    match first {
        "-1" => None,
        _ => Some(first == read),
    }
}

#[cfg(target_os = "linux")]
fn listening_ports_of(members: &[u32]) -> Vec<u16> {
    // inode -> pid for member processes, then LISTEN rows from /proc/net/tcp*.
    let mut wanted: std::collections::HashMap<String, u16> = std::collections::HashMap::new();
    for pid in members {
        if let Ok(fds) = std::fs::read_dir(format!("/proc/{pid}/fd")) {
            let mut inodes = Vec::new();
            for entry in fds.flatten() {
                if let Ok(target) = std::fs::read_link(entry.path()) {
                    let text = target.to_string_lossy();
                    if let Some(inode) = text.strip_prefix("socket:[").and_then(|t| t.strip_suffix(']')) {
                        inodes.push(inode.to_string());
                    }
                }
            }
            for inode in inodes {
                wanted.insert(inode, *pid as u16);
            }
        }
    }
    if wanted.is_empty() {
        return vec![];
    }
    let mut ports = Vec::new();
    for table in ["/proc/net/tcp", "/proc/net/tcp6"] {
        let Ok(text) = std::fs::read_to_string(table) else { continue };
        for line in text.lines().skip(1) {
            let fields: Vec<&str> = line.split_whitespace().collect();
            // local_address(1) rem_address(2) st(3) ... inode(9)
            if fields.len() < 10 || fields[3] != "0A" {
                continue;
            }
            if wanted.contains_key(fields[9]) {
                if let Some((_, port_hex)) = fields[1].split_once(':') {
                    if let Ok(port) = u16::from_str_radix(port_hex, 16) {
                        ports.push(port);
                    }
                }
            }
        }
    }
    ports.sort_unstable();
    ports.dedup();
    ports
}

#[cfg(windows)]
fn listening_ports_of(members: &[u32]) -> Vec<u16> {
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GetExtendedTcpTable, MIB_TCP6ROW_OWNER_PID, MIB_TCPROW_OWNER_PID, TCP_TABLE_OWNER_PID_ALL,
    };
    const AF_INET: u32 = 2;
    let member_set: std::collections::HashSet<u32> = members.iter().copied().collect();
    let mut ports = Vec::new();
    unsafe {
        let mut size: u32 = 0;
        GetExtendedTcpTable(std::ptr::null_mut(), &mut size, 0, AF_INET as u32, TCP_TABLE_OWNER_PID_ALL, 0);
        if size > 0 {
            let mut buf = vec![0u8; size as usize];
            if GetExtendedTcpTable(buf.as_mut_ptr() as *mut _, &mut size, 0, AF_INET as u32, TCP_TABLE_OWNER_PID_ALL, 0) != 0 {
                // ERROR_INSUFFICIENT_BUFFER=122 also lands here on a race; only rows read on success.
            } else {
                let count = u32::from_le_bytes(buf[0..4].try_into().unwrap()) as usize;
                let rows = buf.as_ptr().add(4) as *const MIB_TCPROW_OWNER_PID;
                for i in 0..count.min(65536) {
                    let row = &*rows.add(i);
                    if row.dwState == 2 /* MIB_TCP_STATE_LISTEN */ && member_set.contains(&row.dwOwningPid) {
                        // dwLocalPort carries the port in network byte order.
                        ports.push((row.dwLocalPort as u16).swap_bytes());
                    }
                }
            }
        }
        // IPv6
        const AF_INET6: u32 = 23;
        let mut size6: u32 = 0;
        GetExtendedTcpTable(std::ptr::null_mut(), &mut size6, 0, AF_INET6, TCP_TABLE_OWNER_PID_ALL, 0);
        if size6 > 0 {
            let mut buf = vec![0u8; size6 as usize];
            if GetExtendedTcpTable(buf.as_mut_ptr() as *mut _, &mut size6, 0, AF_INET6, TCP_TABLE_OWNER_PID_ALL, 0) == 0 {
                let count = u32::from_le_bytes(buf[0..4].try_into().unwrap()) as usize;
                let rows = buf.as_ptr().add(4) as *const MIB_TCP6ROW_OWNER_PID;
                for i in 0..count.min(65536) {
                    let row = &*rows.add(i);
                    if row.dwState == 2 && member_set.contains(&row.dwOwningPid) {
                        ports.push((row.dwLocalPort as u16).swap_bytes());
                    }
                }
            }
        }
    }
    ports.sort_unstable();
    ports.dedup();
    ports
}

#[cfg(not(any(target_os = "linux", windows)))]
fn listening_ports_of(_members: &[u32]) -> Vec<u16> {
    vec![]
}

fn has_password_keyword(fragment: &[u8]) -> bool {
    let text = String::from_utf8_lossy(fragment).to_lowercase();
    // (sudo and others ask in the system's language)
    const WORDS: [&str; 16] = [
        "password", "passphrase", "[sudo", "passwort", "mot de passe", "contraseña", "senha", "wachtwoord", "hasło",
        "lösenord", "пароль", "parola", "密码", "密碼", "パスワード", "암호",
    ];
    WORDS.iter().any(|w| text.contains(w)) || text.split(|c: char| !c.is_alphanumeric()).any(|w| w == "pin")
}

/// How long a job must be silent behind [fragment] to count as waiting for an answer, where the system cannot tell
/// whether it reads: soon behind what looks like a question.
#[cfg(any(not(target_os = "linux"), test))]
fn quiet_before_waiting(fragment: &[u8]) -> Duration {
    let text = String::from_utf8_lossy(fragment);
    let asks = text.ends_with(' ') && text.trim_end().ends_with(['?', ':', ']', ')', '>']);
    Duration::from_secs(match (asks, has_password_keyword(fragment)) {
        (true, true) => 1,
        (true, false) => 3,
        _ => 10,
    })
}

fn run(job: Arc<Job>, platform: Arc<Platform>, events: mpsc::Sender<String>, config: DetectorConfig) {
    #[cfg_attr(not(unix), allow(unused_mut, unused_assignments, unused_variables))]
    let mut echo_on = true;
    let mut ever_listened = false;
    let mut seen_ports: HashSet<u16> = HashSet::new();
    // Rolling CPU-usage samples (last ~65 s) for the shared cpu_percent.
    let mut cpu_samples: std::collections::VecDeque<(Instant, u64)> = std::collections::VecDeque::new();
    // What was read from and written to disk between two looks, over the last minute.
    let mut disk_moves: std::collections::VecDeque<(Instant, u64)> = std::collections::VecDeque::new();
    let mut disk_total: Option<u64> = None;
    let mut tick_count: u64 = 0;

    loop {
        // Echo is polled before the exit check below: a program that
        // restores echo and exits inside one tick must still produce its
        // echo_on (the master's termios outlives the child).
        #[cfg(unix)]
        {
            let now_echo = {
                // Detectors never run for pipe jobs (see start), so a master is always here.
                let master = job.master.as_ref().expect("pty master on a detected job").lock().unwrap();
                match master.get_termios() {
                    Some(t) => {
                        let bits = t.local_flags.bits();
                        let line_mode = (bits & if cfg!(target_os = "macos") { 0x100 } else { 0o2 }) != 0; // ICANON
                        // (a program that reads key by key - a line editor, a menu - hides them all the time: it asks
                        // for a password only when it says so)
                        (bits & 0o10) != 0 // ECHO
                            || (!line_mode && !has_password_keyword(&pending_fragment(&job.shared.tail.lock().unwrap())))
                    }
                    None => echo_on,
                }
            };
            if now_echo != echo_on {
                echo_on = now_echo;
                *job.shared.echo_on.lock().unwrap() = now_echo;
                let tail = job.shared.tail_text();
                emit(
                    &events,
                    Value::Obj(vec![
                        ("type".into(), Value::Str(if now_echo { "echo_on" } else { "echo_off" }.to_string())),
                        ("jobId".into(), Value::Str(job.job_id.clone())),
                        ("tailText".into(), Value::Str(tail)),
                    ]),
                );
            }
        }
        if job.shared.exited.lock().unwrap().is_some() {
            // The leader is gone but descendants may outlive it (and ask
            // for a password): keep ticking (echo polling above still runs)
            // until nothing of the job remains.
            if crate::jobs::job_fully_gone(&platform, &job) {
                break;
            }
            std::thread::sleep(config.tick);
            continue;
        }
        tick_count += 1;

        // Census snapshot (fallback mode only), once a second.
        #[cfg(target_os = "linux")]
        if platform.mode_str() == Some("census") && tick_count % 4 == 0 {
            let recorded = job.shared.census_pids.lock().unwrap().clone();
            let snap = crate::proc::census_snapshot(job.session_id, &recorded);
            *job.shared.census_pids.lock().unwrap() = snap;
        }

        let last_output = *job.shared.last_output_at.lock().unwrap();
        let quiet_for = last_output.elapsed();
        // Rolling last-minute CPU use (shared.cpu_percent), sampled per tick.
        if let Some(us) = platform.cpu_usage_us(&job) {
            let now = Instant::now();
            cpu_samples.push_back((now, us));
            while let Some((at, _)) = cpu_samples.front() {
                if now.duration_since(*at) > Duration::from_secs(65) {
                    cpu_samples.pop_front();
                } else {
                    break;
                }
            }
            if let (Some((first_at, first_us)), Some((last_at, last_us))) =
                (cpu_samples.front(), cpu_samples.back())
            {
                let span_us = last_at.duration_since(*first_at).as_micros() as u64;
                if span_us >= 1_000_000 && *last_us >= *first_us {
                    *job.shared.cpu_percent.lock().unwrap() =
                        (((*last_us - *first_us) as f64 / span_us as f64) * 1000.0).round() / 10.0;
                }
            }
        }

        // Disk use over the last minute (shared.disk_bytes), looked at about once a second.
        if tick_count % 4 == 0 {
            if let Some(total) = platform.disk_bytes(&job) {
                let now = Instant::now();
                let moved = total.saturating_sub(disk_total.unwrap_or(total));
                disk_total = Some(total);
                if moved > 0 {
                    disk_moves.push_back((now, moved));
                }
                while disk_moves.front().is_some_and(|(at, _)| now.duration_since(*at) > Duration::from_secs(65)) {
                    disk_moves.pop_front();
                }
                *job.shared.disk_bytes.lock().unwrap() = disk_moves.iter().map(|(_, bytes)| bytes).sum();
            }
        }

        // Waiting for input.
        {
            let tail = job.shared.tail.lock().unwrap().clone();
            let fragment = pending_fragment(&tail);
            let waiting_fired = *job.shared.waiting_fired.lock().unwrap();
            // The console does not tell whether typing is shown: a password prompt is over once something new came.
            #[cfg(windows)]
            if !waiting_fired && !std::mem::replace(&mut *job.shared.echo_on.lock().unwrap(), true) {
                emit(
                    &events,
                    Value::Obj(vec![
                        ("type".into(), Value::Str("echo_on".into())),
                        ("jobId".into(), Value::Str(job.job_id.clone())),
                        ("tailText".into(), Value::Str(String::from_utf8_lossy(&fragment).into_owned())),
                    ]),
                );
            }
            if !waiting_fired && !fragment.is_empty() {
                #[cfg(target_os = "linux")]
                let threshold = {
                    let fg = job
                        .master
                        .as_ref()
                        .expect("pty master on a detected job")
                        .lock()
                        .unwrap()
                        .process_group_leader();
                    match fg.and_then(|pid| syscall_is_read(pid as u32)) {
                        Some(true) => Duration::from_secs(3),
                        Some(false) => Duration::from_secs(3600), // running, not blocked
                        None => Duration::from_secs(10),
                    }
                };
                #[cfg(not(target_os = "linux"))]
                let threshold = quiet_before_waiting(&fragment);
                if quiet_for >= threshold {
                    *job.shared.waiting_fired.lock().unwrap() = true;
                    let tail_text = String::from_utf8_lossy(&fragment).into_owned();
                    #[cfg(windows)]
                    {
                        if has_password_keyword(&fragment) {
                            emit(
                                &events,
                                Value::Obj(vec![
                                    ("type".into(), Value::Str("echo_off".into())),
                                    ("jobId".into(), Value::Str(job.job_id.clone())),
                                    ("tailText".into(), Value::Str(tail_text.clone())),
                                ]),
                            );
                            *job.shared.echo_on.lock().unwrap() = false;
                        } else {
                            emit(
                                &events,
                                Value::Obj(vec![
                                    ("type".into(), Value::Str("waiting_input".into())),
                                    ("jobId".into(), Value::Str(job.job_id.clone())),
                                    ("tailText".into(), Value::Str(tail_text)),
                                ]),
                            );
                        }
                    }
                    #[cfg(not(windows))]
                    {
                        emit(
                            &events,
                            Value::Obj(vec![
                                ("type".into(), Value::Str("waiting_input".into())),
                                ("jobId".into(), Value::Str(job.job_id.clone())),
                                ("tailText".into(), Value::Str(tail_text)),
                            ]),
                        );
                    }
                }
            }
        }

        // Listening ports, every ~2 s.
        if tick_count % 8 == 0 {
            let members = platform.members(&job);
            if !members.is_empty() {
                for port in listening_ports_of(&members) {
                    if seen_ports.insert(port) {
                        ever_listened = true;
                        let mut ports = job.shared.listening_ports.lock().unwrap();
                        if !ports.contains(&port) {
                            ports.push(port);
                        }
                        drop(ports);
                        emit(
                            &events,
                            Value::Obj(vec![
                                ("type".into(), Value::Str("listening".into())),
                                ("jobId".into(), Value::Str(job.job_id.clone())),
                                ("port".into(), Value::Num(f64::from(port))),
                            ]),
                        );
                    }
                }
                if !seen_ports.is_empty() {
                    ever_listened = true;
                }
            }
        }

        // Quiet for a long stretch (once per stretch; note_output re-arms).
        // The registry owns the reminder ladder from here: this event syncs
        // its last-output time and CPU figure, it does not tell the model.
        {
            let quiet_fired = *job.shared.quiet_fired.lock().unwrap();
            let waiting_now = *job.shared.waiting_fired.lock().unwrap();
            if !quiet_fired && !ever_listened && !waiting_now && quiet_for >= config.quiet_after {
                *job.shared.quiet_fired.lock().unwrap() = true;
                emit(
                    &events,
                    Value::Obj(vec![
                        ("type".into(), Value::Str("quiet".into())),
                        ("jobId".into(), Value::Str(job.job_id.clone())),
                        ("cpuPercent".into(), Value::Num(*job.shared.cpu_percent.lock().unwrap())),
                        (
                            "lastOutputAtMs".into(),
                            Value::Num(*job.shared.last_output_at_ms.lock().unwrap() as f64),
                        ),
                    ]),
                );
            }
        }

        std::thread::sleep(config.tick);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pending_fragment_splits_at_last_newline() {
        assert_eq!(pending_fragment(b"line one\n"), Vec::<u8>::new());
        assert_eq!(pending_fragment(b"line one\npar"), b"par");
        assert_eq!(pending_fragment(b"no newline at all"), b"no newline at all");
        assert_eq!(pending_fragment(b""), Vec::<u8>::new());
    }

    #[test]
    fn questions_are_noticed_sooner_than_unfinished_lines() {
        let seconds = |text: &str| quiet_before_waiting(text.as_bytes()).as_secs();
        assert_eq!(seconds("Password: "), 1);
        assert_eq!(seconds("Go on? [y/N] "), 3);
        assert_eq!(seconds("Name? "), 3);
        assert_eq!(seconds("Downloading 40 %"), 10);
        assert_eq!(seconds("Loading..."), 10);
    }

    #[test]
    fn password_keywords_match_design_rule() {
        assert!(has_password_keyword(b"Password: "));
        assert!(has_password_keyword(b"Enter PASSPHRASE for key"));
        assert!(has_password_keyword(b"bad PIN, try again"));
        assert!(!has_password_keyword(b"Name? "));
        assert!(!has_password_keyword(b"Stopping the server"));
        assert!(!has_password_keyword(b"Continue? [y/n]"));
    }
}
