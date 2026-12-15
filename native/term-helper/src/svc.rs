//! Per-job service socket proxies (design §6.1, §6.3–6.5): the helper binds a
//! socket inside the job's own directory and pumps bytes to the real service
//! socket outside every box. ssh/gpg agents are free pumps (no card: the
//! agent protocols never reveal key material); docker cards as `run` and the
//! display (`window`) / audio (`device`) sockets card at accept in the ask
//! profile and pump freely in Full. The session bus is not proxied here (the
//! D-Bus router is a later task), so direct well-known connects stay refused
//! by the judge exactly as before.
//!
//! Cards go through `Supervisor::ask_while` (one channel, no new variant);
//! the peer check at accept is this module's own helper over
//! `proc::descendants`/`session_members` — the network gate's peer mapping
//! has not landed yet, so the gate can adopt this when it does.

use std::io::{Read, Write};
use std::os::unix::fs::FileTypeExt;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[derive(Clone, Copy, PartialEq, Eq)]
enum SvcKind {
    SshAgent,
    GpgAgent,
    Keyboxd,
    Docker,
    Wayland,
    PipeWire,
    /// The session-bus broker (dbus.rs): cards and policy are per-message there.
    Bus,
}

impl SvcKind {
    /// The permission card kind asked at accept, if this service cards.
    fn card_kind(self) -> Option<&'static str> {
        match self {
            SvcKind::Docker => Some("run"),
            SvcKind::Wayland => Some("window"),
            SvcKind::PipeWire => Some("device"),
            SvcKind::SshAgent | SvcKind::GpgAgent | SvcKind::Keyboxd | SvcKind::Bus => None,
        }
    }
}

/// The real sockets the proxies forward to, from the helper's own environment.
/// A service whose real socket does not exist gets no proxy (and no env):
/// the job then finds nothing at its default paths — under its own runtime
/// dir, or refused by the judge for the well-known ones.
pub struct RealSockets {
    pub ssh_agent: Option<PathBuf>,
    pub gpg_agent: Option<PathBuf>,
    pub gpg_agent_extra: Option<PathBuf>,
    pub gpg_agent_browser: Option<PathBuf>,
    /// `S.keyboxd`, when gnupg's keyring daemon serves the public keys.
    pub keyboxd: Option<PathBuf>,
    /// `use-keyboxd` in the real `common.conf`: public keys live behind the
    /// keyboxd socket instead of a readable pubring file.
    pub keyboxd_active: bool,
    /// The real GNUPGHOME (config and public-keyring files gpg also reads).
    pub gnupg_home: Option<PathBuf>,
    pub docker: Option<PathBuf>,
    pub wayland: Option<PathBuf>,
    pub pipewire: Option<PathBuf>,
    /// The real session bus socket (from DBUS_SESSION_BUS_ADDRESS, else the
    /// well-known `$XDG_RUNTIME_DIR/bus`).
    pub session_bus: Option<PathBuf>,
}

fn is_socket_file(p: &Path) -> bool {
    std::fs::symlink_metadata(p).map(|m| m.file_type().is_socket()).unwrap_or(false)
}

fn env_path(key: &str) -> Option<PathBuf> {
    // Only filesystem socket paths are proxied (an abstract address, '@…',
    // has no file to forward to).
    match std::env::var(key) {
        Ok(v) if v.starts_with('/') => Some(PathBuf::from(v)),
        _ => None,
    }
}

/// Finds a gnupg socket by name: gnupg 2.4 puts its sockets in
/// `$XDG_RUNTIME_DIR/gnupg/<hash>/` (or the uid runtime dir), older layouts
/// in the homedir itself. Checks the homedir first, then the runtime dirs.
fn gpg_socket(gnupg_home: Option<&Path>, name: &str) -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(home) = gnupg_home {
        candidates.push(home.join(name));
    }
    if let Ok(xdg) = std::env::var("XDG_RUNTIME_DIR") {
        if let Ok(entries) = std::fs::read_dir(Path::new(&xdg).join("gnupg")) {
            let mut subs: Vec<PathBuf> = entries.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
            subs.sort();
            for sub in subs {
                candidates.push(sub.join(name));
            }
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        candidates.push(PathBuf::from(home).join(".gnupg").join(name));
    }
    candidates.into_iter().find(|p| is_socket_file(p))
}

fn gpg_uses_keyboxd(gnupg_home: Option<&Path>) -> bool {
    let Some(home) = gnupg_home else { return false };
    let Ok(conf) = std::fs::read_to_string(home.join("common.conf")) else { return false };
    conf.lines().any(|l| {
        let l = l.trim();
        !l.starts_with('#') && l.split_whitespace().next() == Some("use-keyboxd")
    })
}

pub fn real_sockets() -> RealSockets {
    let ssh_agent = env_path("SSH_AUTH_SOCK").filter(|p| is_socket_file(p));
    let gnupg_home = env_path("GNUPGHOME").or_else(|| std::env::var("HOME").ok().map(|h| PathBuf::from(h).join(".gnupg")));
    let gpg_agent = gpg_socket(gnupg_home.as_deref(), "S.gpg-agent");
    let gpg_agent_extra = gpg_socket(gnupg_home.as_deref(), "S.gpg-agent.extra");
    let gpg_agent_browser = gpg_socket(gnupg_home.as_deref(), "S.gpg-agent.browser");
    let keyboxd = gpg_socket(gnupg_home.as_deref(), "S.keyboxd");
    let keyboxd_active = gpg_uses_keyboxd(gnupg_home.as_deref());
    let docker = match std::env::var("DOCKER_HOST") {
        Ok(v) if v.starts_with("unix://") => {
            let p = PathBuf::from(&v["unix://".len()..]);
            is_socket_file(&p).then_some(p)
        }
        _ => ["/run/docker.sock", "/var/run/docker.sock"]
            .iter()
            .map(PathBuf::from)
            .find(|p| is_socket_file(p)),
    };
    let xdg = env_path("XDG_RUNTIME_DIR");
    let wayland = xdg.as_ref().map(|d| d.join("wayland-0")).filter(|p| is_socket_file(p));
    let pipewire = xdg.as_ref().map(|d| d.join("pipewire-0")).filter(|p| is_socket_file(p));
    let session_bus = match std::env::var("DBUS_SESSION_BUS_ADDRESS") {
        Ok(v) => v
            .split(',')
            .find_map(|part| part.strip_prefix("unix:path="))
            .map(PathBuf::from)
            .filter(|p| is_socket_file(p)),
        Err(_) => xdg.as_ref().map(|d| d.join("bus")).filter(|p| is_socket_file(p)),
    };
    RealSockets {
        ssh_agent,
        gpg_agent,
        gpg_agent_extra,
        gpg_agent_browser,
        keyboxd,
        keyboxd_active,
        gnupg_home,
        docker,
        wayland,
        pipewire,
        session_bus,
    }
}

/// The peer process id of an accepted Unix stream (SO_PEERCRED).
/// Linux-only in practice (the box is Linux); None elsewhere.
fn peer_pid(stream: &UnixStream) -> Option<u32> {
    #[cfg(target_os = "linux")]
    {
        let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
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
            return Some(cred.pid as u32);
        }
        None
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = stream;
        None
    }
}

/// Whether [peer] is the job leader or one of its descendants/session
/// members: the accepted client really belongs to this job. (Where the
/// network gate's peer mapping lands, this is the function to share.)
pub fn peer_in_job_tree(leader: u32, peer: u32) -> bool {
    if peer == 0 || leader == 0 {
        return false;
    }
    if peer == leader {
        return true;
    }
    crate::proc::session_members(leader).contains(&peer) || crate::proc::descendants(leader).contains(&peer)
}

/// Whether the accepted client is still connected (no hangup pending).
pub(crate) fn peer_still_connected(stream: &UnixStream) -> bool {
    let mut pfd = libc::pollfd {
        fd: stream.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let r = unsafe { libc::poll(&mut pfd, 1, 0) };
    r >= 0 && (pfd.revents & (libc::POLLHUP | libc::POLLERR)) == 0
}

struct Proxy {
    kind: SvcKind,
    listener: UnixListener,
    real: PathBuf,
}

/// Links `gnupg/<link_name>` to the proxy socket at [target] (replacing links).
fn link_socket(gnupg: &Path, link_name: &str, target: &Path) {
    let link = gnupg.join(link_name);
    let _ = std::fs::remove_file(&link);
    #[cfg(unix)]
    let _ = std::os::unix::fs::symlink(target, &link);
}

/// Copies gpg's non-secret homedir files into the per-job GNUPGHOME: the
/// public keyrings, trustdb and configs gpg reads itself. Copies, not
/// symlinks — Landlock judges a symlink's target, a private path. Secret
/// material (`private-keys-v1.d/`, `secring.gpg`, `openpgp-revocs.d/`)
/// never copies: it stays behind the agent. When keyboxd serves the
/// public keys (its socket proxied above), the pubring files are the
/// daemon's own — copying a snapshot could serve stale keys, so they are
/// skipped then. A key import inside the box changes only this copy.
fn copy_gpg_files(per_job_gnupg: &Path, real: &RealSockets) {
    let Some(home) = &real.gnupg_home else { return };
    let mut names: Vec<&str> = vec!["trustdb.gpg", "gpg.conf", "common.conf", "dirmngr.conf"];
    let copy_pubring = !real.keyboxd_active || real.keyboxd.is_none();
    if copy_pubring {
        names.push("pubring.kbx");
        names.push("pubring.gpg");
    }
    for name in names {
        let src = home.join(name);
        if src.is_file() {
            let _ = std::fs::copy(&src, per_job_gnupg.join(name));
        }
    }
}

/// Binds one proxy listener at [proxy_path] (creating its directory);
/// None when there is no real socket or the bind fails.
fn bind_proxy(kind: SvcKind, proxy_path: PathBuf, real: Option<PathBuf>, tmp_dir: &Path) -> Option<Proxy> {
    let real = real?;
    let _ = std::fs::create_dir_all(proxy_path.parent().unwrap_or(tmp_dir));
    UnixListener::bind(&proxy_path).ok().map(|listener| Proxy { kind, listener, real })
}

pub struct Proxies {
    proxies: Vec<Proxy>,
    env: Vec<(String, String)>,
    /// Socket files and dirs removed at close.
    cleanup: Vec<PathBuf>,
    stop: Arc<AtomicBool>,
}

impl Proxies {
    /// Binds this job's proxy sockets under [tmp_dir] (`svc/` for the agents
    /// and docker, `xdg/` for wayland/pipewire through the job's
    /// XDG_RUNTIME_DIR). Only services whose real socket exists get a proxy.
    pub fn create(tmp_dir: &Path) -> Proxies {
        let real = real_sockets();
        let svc_dir = tmp_dir.join("svc");
        let xdg_dir = tmp_dir.join("xdg");
        let mut proxies: Vec<Proxy> = Vec::new();
        let mut env: Vec<(String, String)> = Vec::new();
        let mut cleanup: Vec<PathBuf> = Vec::new();

        // ssh-agent (free pump, no card).
        if let Some(p) = bind_proxy(SvcKind::SshAgent, svc_dir.join("ssh-agent"), real.ssh_agent.clone(), tmp_dir) {
            cleanup.push(svc_dir.join("ssh-agent"));
            proxies.push(p);
            env.push((
                "SSH_AUTH_SOCK".to_string(),
                svc_dir.join("ssh-agent").to_string_lossy().into_owned(),
            ));
        }
        // gpg-agent (free pump, no card), through a per-job GNUPGHOME.
        // gpg also reads keyring/trust/config files there — copies of the
        // non-secret ones go in below, so the agent alone is not enough.
        if let Some(p) = bind_proxy(SvcKind::GpgAgent, svc_dir.join("gpg-agent"), real.gpg_agent.clone(), tmp_dir) {
            cleanup.push(svc_dir.join("gpg-agent"));
            proxies.push(p);
            let gnupg = tmp_dir.join("gnupg");
            let _ = std::fs::create_dir_all(&gnupg);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&gnupg, std::fs::Permissions::from_mode(0o700));
            }
            cleanup.push(gnupg.clone());
            link_socket(&gnupg, "S.gpg-agent", &svc_dir.join("gpg-agent"));
            cleanup.push(gnupg.join("S.gpg-agent"));
            copy_gpg_files(&gnupg, &real);
            env.push(("GNUPGHOME".to_string(), gnupg.to_string_lossy().into_owned()));

            // The agent's extra/browser sockets, when the real agent has them.
            for (kind, real_sock, proxy_name, link_name) in [
                (SvcKind::GpgAgent, real.gpg_agent_extra.clone(), "gpg-agent.extra", "S.gpg-agent.extra"),
                (SvcKind::GpgAgent, real.gpg_agent_browser.clone(), "gpg-agent.browser", "S.gpg-agent.browser"),
            ] {
                if let Some(p) = bind_proxy(kind, svc_dir.join(proxy_name), real_sock, tmp_dir) {
                    cleanup.push(svc_dir.join(proxy_name));
                    proxies.push(p);
                    link_socket(&gnupg, link_name, &svc_dir.join(proxy_name));
                    cleanup.push(gnupg.join(link_name));
                }
            }
            // keyboxd, when gnupg's keyring daemon serves the public keys:
            // proxy its socket like the agent's (the daemon itself keeps
            // using the real homedir's files).
            if real.keyboxd_active {
                if let Some(p) = bind_proxy(SvcKind::Keyboxd, svc_dir.join("keyboxd"), real.keyboxd.clone(), tmp_dir) {
                    cleanup.push(svc_dir.join("keyboxd"));
                    proxies.push(p);
                    link_socket(&gnupg, "S.keyboxd", &svc_dir.join("keyboxd"));
                    cleanup.push(gnupg.join("S.keyboxd"));
                }
            }
        }
        // docker / podman (card run at accept in the ask profile).
        if let Some(p) = bind_proxy(SvcKind::Docker, svc_dir.join("docker"), real.docker.clone(), tmp_dir) {
            cleanup.push(svc_dir.join("docker"));
            proxies.push(p);
            let v = format!("unix://{}", svc_dir.join("docker").display());
            env.push(("DOCKER_HOST".to_string(), v.clone()));
            env.push(("CONTAINER_HOST".to_string(), v));
        }
        // wayland display (card window) and pipewire (card device), in the
        // job's runtime dir where WAYLAND_DISPLAY / PIPEWIRE_RUNTIME_DIR find them.
        if let Some(p) = bind_proxy(SvcKind::Wayland, xdg_dir.join("wayland-0"), real.wayland.clone(), tmp_dir) {
            cleanup.push(xdg_dir.join("wayland-0"));
            proxies.push(p);
            env.push(("WAYLAND_DISPLAY".to_string(), "wayland-0".to_string()));
        }
        if let Some(p) = bind_proxy(SvcKind::PipeWire, xdg_dir.join("pipewire-0"), real.pipewire.clone(), tmp_dir) {
            cleanup.push(xdg_dir.join("pipewire-0"));
            proxies.push(p);
            env.push(("PIPEWIRE_RUNTIME_DIR".to_string(), xdg_dir.to_string_lossy().into_owned()));
        }
        // The session-bus broker (dbus.rs), when a real session bus exists.
        if let Some(p) = bind_proxy(SvcKind::Bus, svc_dir.join("bus"), real.session_bus.clone(), tmp_dir) {
            cleanup.push(svc_dir.join("bus"));
            proxies.push(p);
            env.push((
                "DBUS_SESSION_BUS_ADDRESS".to_string(),
                format!("unix:path={}", svc_dir.join("bus").display()),
            ));
        }
        if proxies.iter().any(|p| matches!(p.kind, SvcKind::SshAgent | SvcKind::GpgAgent | SvcKind::Docker)) {
            cleanup.push(svc_dir);
        }
        Proxies {
            proxies,
            env,
            cleanup,
            stop: Arc::new(AtomicBool::new(false)),
        }
    }

    /// The env entries to add to the job's environment (already filtered by
    /// the caller against the harness-supplied env).
    pub fn env_additions(&self) -> &[(String, String)] {
        &self.env
    }

    pub fn is_empty(&self) -> bool {
        self.proxies.is_empty()
    }

    /// Starts one accept thread per proxy. [leader] is the job leader's pid
    /// (peer checks), [sup] answers the cards (ask profile), [full] pumps
    /// without asking.
    pub fn start(
        &self,
        leader: u32,
        sup: Arc<crate::sandbox::Supervisor>,
        state: Arc<crate::sandbox::JobBoxState>,
        full: bool,
        masks: Arc<Mutex<crate::jobs::MaskRegistry>>,
    ) {
        for proxy in &self.proxies {
            let listener = match proxy.listener.try_clone() {
                Ok(l) => l,
                Err(_) => continue,
            };
            let _ = listener.set_nonblocking(true);
            let real = proxy.real.clone();
            let kind = proxy.kind;
            let stop = Arc::clone(&self.stop);
            let sup = Arc::clone(&sup);
            let state = Arc::clone(&state);
            let masks = Arc::clone(&masks);
            let _ = std::thread::Builder::new()
                .name("svc-proxy".to_string())
                .spawn(move || {
                    while !stop.load(Ordering::SeqCst) {
                        match listener.accept() {
                            Ok((stream, _)) => {
                                let real = real.clone();
                                let sup = Arc::clone(&sup);
                                let state = Arc::clone(&state);
                                let masks = Arc::clone(&masks);
                                let _ = std::thread::Builder::new().name("svc-conn".to_string()).spawn(move || {
                                    handle_connection(stream, leader, kind, &real, &sup, &state, full, masks);
                                });
                            }
                            Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                std::thread::sleep(Duration::from_millis(15));
                            }
                            Err(_) => std::thread::sleep(Duration::from_millis(15)),
                        }
                    }
                });
        }
    }

    /// Closes every proxy: accept loops stop and the socket files go away.
    pub fn close(&self) {
        self.stop.store(true, Ordering::SeqCst);
        for p in &self.cleanup {
            match std::fs::symlink_metadata(p) {
                Ok(m) if m.is_dir() => {
                    let _ = std::fs::remove_dir_all(p);
                }
                _ => {
                    let _ = std::fs::remove_file(p);
                }
            }
        }
    }
}

fn handle_connection(
    client: UnixStream,
    leader: u32,
    kind: SvcKind,
    real: &Path,
    sup: &crate::sandbox::Supervisor,
    state: &crate::sandbox::JobBoxState,
    full: bool,
    masks: Arc<Mutex<crate::jobs::MaskRegistry>>,
) {
    let place = real.to_string_lossy().into_owned();
    // Peer check at accept: only this job's own processes may use its proxies.
    // Judged connects are dialed by the supervisor with the child's dup'd fd
    // (DialDup), so a job-initiated connect arrives with the helper's own pid
    // as peer — that path exists only for this job's validated connects to
    // this path. A direct connect (no supervisor dial) must come from the
    // job's tree; anything else (a host process reaching the socket file)
    // is refused.
    let peer = peer_pid(&client).unwrap_or(0);
    let via_supervisor = peer == std::process::id();
    if !via_supervisor && !peer_in_job_tree(leader, peer) {
        state.record_denied(kind.card_kind().unwrap_or("other"), &place);
        return;
    }
    // The program the card names: the connecting peer, or the job leader when
    // the supervisor dialed (its dup carries no child pid).
    let card_pid = if via_supervisor { leader } else { peer };
    // The bus broker does its own per-message policy from here.
    if kind == SvcKind::Bus {
        crate::dbus::handle(client, leader, peer, sup, state, masks, full, real);
        return;
    }
    // The card, where the service asks (docker/display/audio), in ask profiles.
    if let Some(card_kind) = kind.card_kind() {
        if !full && !sup.already_granted(card_kind, &place) {
            let still: Box<dyn Fn() -> bool> = match client.try_clone() {
                Ok(s2) => Box::new(move || peer_still_connected(&s2)),
                Err(_) => Box::new(|| false),
            };
            let decision = sup.ask_while(card_kind, &place, Some(&place), None, card_pid, still);
            if !decision.allows() {
                state.record_denied(card_kind, &place);
                return;
            }
        }
    }
    let mut upstream = match UnixStream::connect(real) {
        Ok(u) => u,
        Err(_) => {
            state.record_denied(kind.card_kind().unwrap_or("other"), &place);
            return;
        }
    };
    let _ = client.set_nonblocking(false);
    let _ = upstream.set_nonblocking(false);
    pump_pair(client, &mut upstream);
}

/// Copies bytes both ways until either side ends or errors, then closes both.
fn pump_pair(mut a: UnixStream, b: &mut UnixStream) {
    let mut b_to_a = match b.try_clone() {
        Ok(c) => c,
        Err(_) => return,
    };
    let mut a_writer = match a.try_clone() {
        Ok(c) => c,
        Err(_) => return,
    };
    let t = std::thread::Builder::new()
        .name("svc-pump".to_string())
        .spawn(move || {
            let mut buf = [0u8; 16384];
            loop {
                match b_to_a.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if a_writer.write_all(&buf[..n]).is_err() {
                            break;
                        }
                    }
                }
            }
            let _ = a_writer.shutdown(std::net::Shutdown::Both);
        });
    let mut buf = [0u8; 16384];
    loop {
        match a.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                if b.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
        }
    }
    let _ = a.shutdown(std::net::Shutdown::Both);
    let _ = b.shutdown(std::net::Shutdown::Both);
    if let Ok(t) = t {
        let _ = t.join();
    }
}
