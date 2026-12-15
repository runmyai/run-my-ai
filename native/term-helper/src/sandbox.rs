//! The per-job safe workspace: Landlock ruleset + seccomp user-notification
//! supervisor. Applied in the vendored pre-exec hook at spawn (see jobs.rs):
//! the helper builds the ruleset and the BPF program before the fork, the
//! child restricts itself and installs the filter with a listener fd, hands
//! that fd to the supervisor, waits for the ready byte, then execs.
//!
//! The supervisor thread is the only code that opens user paths on a child's
//! behalf. Free places CONTINUE into the kernel (Landlock decides again);
//! everything else is judged here and either denied (EACCES), asked through
//! the harness (permission_request / permission_reply), or opened by the
//! supervisor and handed in with SECCOMP_IOCTL_NOTIF_ADDFD.

use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::io::RawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use crate::jobs::JobShared;
use crate::protocol::{serialize, BoxSpec, Decision, Value};

// Landlock syscall numbers are the same on x86_64 and aarch64.
#[cfg(target_arch = "x86_64")]
const SYS_LANDLOCK_CREATE: i64 = 444;
#[cfg(target_arch = "x86_64")]
const SYS_LANDLOCK_ADD_RULE: i64 = 445;
#[cfg(target_arch = "x86_64")]
const SYS_LANDLOCK_RESTRICT: i64 = 446;
#[cfg(target_arch = "aarch64")]
const SYS_LANDLOCK_CREATE: i64 = 444;
#[cfg(target_arch = "aarch64")]
const SYS_LANDLOCK_ADD_RULE: i64 = 445;
#[cfg(target_arch = "aarch64")]
const SYS_LANDLOCK_RESTRICT: i64 = 446;
#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
const SYS_LANDLOCK_CREATE: i64 = 444;
#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
const SYS_LANDLOCK_ADD_RULE: i64 = 445;
#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
const SYS_LANDLOCK_RESTRICT: i64 = 446;

const LANDLOCK_CREATE_VERSION: u64 = 1 << 0;
const SYS_FCHMODAT2_NR: i64 = 452; // asm-generic (x86_64 and aarch64); libc has no const yet
const LANDLOCK_RULE_PATH_BENEATH: u32 = 1;

// Landlock access rights (linux/landlock.h bit positions).
const LL_EXECUTE: u64 = 1 << 0;
const LL_WRITE_FILE: u64 = 1 << 1;
const LL_READ_FILE: u64 = 1 << 2;
const LL_READ_DIR: u64 = 1 << 3;
const LL_REMOVE_DIR: u64 = 1 << 4;
const LL_REMOVE_FILE: u64 = 1 << 5;
const LL_MAKE_CHAR: u64 = 1 << 6;
const LL_MAKE_DIR: u64 = 1 << 7;
const LL_MAKE_REG: u64 = 1 << 8;
const LL_MAKE_SOCK: u64 = 1 << 9;
const LL_MAKE_FIFO: u64 = 1 << 10;
const LL_MAKE_BLOCK: u64 = 1 << 11;
const LL_MAKE_SYM: u64 = 1 << 12;
const LL_REFER: u64 = 1 << 13;
const LL_TRUNCATE: u64 = 1 << 14;
const LL_WRITE_DIR: u64 = 1 << 3;

/// The probed Landlock ABI, or 0 when Landlock is unavailable.
pub fn probe_abi() -> u32 {
    let r = unsafe {
        libc::syscall(
            SYS_LANDLOCK_CREATE as libc::c_long,
            std::ptr::null::<libc::c_void>(),
            0usize,
            LANDLOCK_CREATE_VERSION,
        )
    };
    if r < 0 {
        0
    } else {
        r as u32
    }
}

/// The ABI this helper builds rules for: the probed one, lowered by the
/// test-only override (`RUNMYAI_TEST_LANDLOCK_ABI`), never raised above it.
pub fn effective_abi() -> u32 {
    let probed = probe_abi();
    match std::env::var("RUNMYAI_TEST_LANDLOCK_ABI") {
        Ok(v) => match v.trim().parse::<u32>() {
            Ok(0) => 0,
            Ok(forced) if forced >= 1 && forced < probed => forced,
            _ => probed,
        },
        Err(_) => probed,
    }
}

fn handled_bits(abi: u32) -> u64 {
    if abi == 0 {
        return 0;
    }
    let mut bits = LL_EXECUTE | LL_WRITE_FILE | LL_READ_FILE | LL_READ_DIR;
    if abi >= 2 {
        bits |= LL_REMOVE_DIR | LL_REMOVE_FILE | LL_MAKE_CHAR | LL_MAKE_DIR | LL_MAKE_REG | LL_MAKE_SOCK | LL_MAKE_FIFO | LL_MAKE_BLOCK | LL_MAKE_SYM;
    }
    if abi >= 3 {
        bits |= LL_REFER;
    }
    if abi >= 4 {
        bits |= LL_TRUNCATE;
    }
    bits
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Profile {
    Ask,
    Full,
}

#[derive(Clone)]
pub struct EffectiveSpec {
    pub profile: Profile,
    pub project_roots: Vec<PathBuf>,
    pub tmp_dir: Option<PathBuf>,
    pub backup_dir: Option<PathBuf>,
    pub deny_paths: Vec<PathBuf>,
    pub preallowed: Vec<(String, String)>,
    pub gate_port: u16,
    pub offline: bool,
    pub home: PathBuf,
    pub read_roots: Vec<PathBuf>,
    pub write_roots: Vec<PathBuf>,
    pub exec_roots: Vec<PathBuf>,
    pub path_dirs: Vec<PathBuf>,
    pub sensitive_dirs: Vec<PathBuf>,
    pub abi: u32,
}

const SYSTEM_READ_DIRS: &[&str] = &["/usr", "/bin", "/lib", "/lib64", "/sbin", "/opt", "/proc", "/sys"];
const ETC_READ_DIRS: &[&str] = &["/etc/ssl/certs", "/etc/fonts", "/etc/ca-certificates"];
const ETC_READ_FILES: &[&str] = &[
    "/etc/ld.so.cache",
    "/etc/localtime",
    "/etc/resolv.conf",
    "/etc/nsswitch.conf",
    "/etc/passwd",
    "/etc/group",
    "/etc/hosts",
];
// The sensitive place list is shared data: the harness tool gate reads the
// same JSON file (its policy module imports it), so the box judge and the
// gate can never drift apart.
const SENSITIVE_JSON: &str =
    include_str!("../../../harness/packages/coding-agent/src/core/jobs/sensitive-places.json");

fn sensitive_dims() -> &'static Vec<String> {
    static DIMS: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    DIMS.get_or_init(|| match crate::protocol::parse(SENSITIVE_JSON) {
        Ok(v) => v
            .as_seq()
            .map(|items| items.iter().filter_map(Value::as_str).map(|s| s.to_string()).collect())
            .unwrap_or_default(),
        Err(_) => Vec::new(),
    })
}

fn canon(p: &Path) -> PathBuf {
    std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

fn abs_lexical(p: &Path) -> PathBuf {
    if p.is_absolute() {
        p.to_path_buf()
    } else {
        std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/")).join(p)
    }
}

pub fn build_effective(spec: &BoxSpec, path_env: Option<&str>) -> EffectiveSpec {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/root"));
    let supported = spec.version == 1;
    let profile = if spec.profile == "full" { Profile::Full } else { Profile::Ask };
    let project_roots: Vec<PathBuf> = if supported {
        spec.project_roots.iter().map(|r| canon(&abs_lexical(Path::new(r)))).collect()
    } else {
        Vec::new()
    };
    let tmp_dir = if supported {
        spec.tmp_dir.as_deref().map(|s| canon(&abs_lexical(Path::new(s))))
    } else {
        None
    };
    let backup_dir = if supported {
        spec.backup_dir.as_deref().map(|s| canon(&abs_lexical(Path::new(s))))
    } else {
        None
    };
    let deny_paths: Vec<PathBuf> = spec.deny_paths.iter().map(|r| canon(&abs_lexical(Path::new(r)))).collect();
    let preallowed = if supported { spec.preallowed.clone() } else { Vec::new() };

    let mut path_dirs: Vec<PathBuf> = Vec::new();
    // The helper's own install dir is a program file too (the ssh shim
    // execs this binary for `connect`).
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let c = canon(dir);
            if !path_dirs.contains(&c) {
                path_dirs.push(c);
            }
        }
    }
    if let Some(path) = path_env {
        for dir in path.split(':') {
            if dir.is_empty() {
                continue;
            }
            let p = Path::new(dir);
            if p.is_dir() {
                let c = canon(p);
                if !path_dirs.contains(&c) {
                    path_dirs.push(c);
                }
            }
        }
    }

    let mut read_roots: Vec<PathBuf> = SYSTEM_READ_DIRS.iter().map(PathBuf::from).collect();
    read_roots.extend(ETC_READ_DIRS.iter().map(PathBuf::from));
    read_roots.extend(path_dirs.iter().cloned());
    read_roots.extend(project_roots.iter().cloned());
    if let Some(tmp) = &tmp_dir {
        read_roots.push(tmp.clone());
    }
    let mut write_roots = project_roots.clone();
    if let Some(tmp) = &tmp_dir {
        write_roots.push(tmp.clone());
    }
    let mut exec_roots: Vec<PathBuf> = SYSTEM_READ_DIRS
        .iter()
        .map(PathBuf::from)
        .filter(|d| d.as_os_str() != "/proc" && d.as_os_str() != "/sys")
        .collect();
    exec_roots.extend(path_dirs.iter().cloned());
    exec_roots.extend(project_roots.iter().cloned());
    if let Some(tmp) = &tmp_dir {
        exec_roots.push(tmp.clone());
    }

    EffectiveSpec {
        profile,
        project_roots,
        tmp_dir,
        backup_dir,
        deny_paths,
        preallowed,
        gate_port: spec.gate_port,
        offline: supported && spec.offline,
        sensitive_dirs: sensitive_dims().iter().map(|d| home.join(d)).collect(),
        home,
        read_roots,
        write_roots,
        exec_roots,
        path_dirs,
        abi: effective_abi(),
    }
}

fn under_any(path: &Path, roots: &[PathBuf]) -> bool {
    roots.iter().any(|r| path.starts_with(r))
}

impl EffectiveSpec {
    fn is_free_device(&self, path: &Path) -> bool {
        // The /dev nodes the Landlock rules grant (design §2.2): the judge
        // must not card a program for its own tty/pts/null/shm access.
        let s = path.to_string_lossy();
        s == "/dev/null"
            || s == "/dev/zero"
            || s == "/dev/urandom"
            || s == "/dev/random"
            || s == "/dev/tty"
            || s == "/dev/ptmx"
            || s == "/dev/kfd"
            || s.starts_with("/dev/pts/")
            || s.starts_with("/dev/shm/")
            || s.starts_with("/dev/dri/")
            || s.starts_with("/dev/nvidia")
    }

    fn free_read(&self, path: &Path) -> bool {
        if self.is_free_device(path) {
            return true;
        }
        if ETC_READ_FILES.iter().any(|f| path == Path::new(f)) {
            return true;
        }
        under_any(path, &self.read_roots)
    }

    fn free_write(&self, path: &Path) -> bool {
        self.is_free_device(path) || under_any(path, &self.write_roots)
    }

    fn free_exec(&self, path: &Path) -> bool {
        under_any(path, &self.exec_roots)
    }

    fn is_project(&self, path: &Path) -> bool {
        under_any(path, &self.project_roots)
    }

    fn is_sensitive(&self, path: &Path) -> bool {
        self.sensitive_dirs.iter().any(|d| path.starts_with(d))
    }

    fn is_denied(&self, check: &Path, resolved: &Path) -> bool {
        // A deny entry that is a folder covers everything inside it, like
        // is_sensitive: the store folder must deny its files, not just itself.
        self.deny_paths.iter().any(|d| check.starts_with(d) || resolved.starts_with(d))
    }
}

#[repr(C)]
struct RulesetAttr {
    handled_access_fs: u64,
    handled_access_net: u64,
    scoped_abstract_unix_socket: u64,
}

#[repr(C, packed)]
struct PathBeneathAttr {
    allowed_access: u64,
    parent_fd: i32,
}

fn add_rule(rs: i32, path: &Path, access: u64) -> io::Result<()> {
    let cpath = CString::new(path.as_os_str().as_bytes()).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "path has NUL"))?;
    let fd = unsafe { libc::open(cpath.as_ptr(), libc::O_PATH | libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let attr = PathBeneathAttr {
        allowed_access: access,
        parent_fd: fd,
    };
    let r = unsafe {
        libc::syscall(
            SYS_LANDLOCK_ADD_RULE as libc::c_long,
            rs as libc::c_long,
            LANDLOCK_RULE_PATH_BENEATH as libc::c_long,
            &attr as *const PathBeneathAttr,
            0usize,
        )
    };
    unsafe { libc::close(fd) };
    if r != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Builds the ruleset fd for this spec, or -1 when Landlock is unavailable
/// (notify-only supervision then applies: the judge decides everything).
pub fn build_ruleset(eff: &EffectiveSpec) -> io::Result<i32> {
    let abi = eff.abi;
    if abi == 0 {
        return Ok(-1);
    }
    let all = handled_bits(abi);
    let attr = RulesetAttr {
        handled_access_fs: all,
        handled_access_net: 0,
        scoped_abstract_unix_socket: 0,
    };
    let rs = unsafe {
        libc::syscall(
            SYS_LANDLOCK_CREATE as libc::c_long,
            &attr as *const RulesetAttr,
            std::mem::size_of::<RulesetAttr>(),
            0usize,
        )
    };
    if rs < 0 {
        return Err(io::Error::last_os_error());
    }
    let rs = rs as i32;
    let file_mask = LL_EXECUTE | LL_WRITE_FILE | LL_READ_FILE | LL_TRUNCATE;
    let rule = |path: &Path, access: u64| {
        if !path.exists() {
            return;
        }
        let mut a = access & all;
        if !path.is_dir() {
            a &= file_mask;
        }
        if a != 0 {
            let _ = add_rule(rs, path, a);
        }
    };
    match eff.profile {
        Profile::Full => {
            rule(Path::new("/"), all);
        }
        Profile::Ask => {
            let rre = LL_READ_FILE | LL_READ_DIR | LL_EXECUTE;
            for d in SYSTEM_READ_DIRS {
                rule(Path::new(d), rre);
            }
            for f in ETC_READ_FILES {
                rule(Path::new(f), LL_READ_FILE);
            }
            for d in ETC_READ_DIRS {
                rule(Path::new(d), LL_READ_FILE | LL_READ_DIR);
            }
            for d in &eff.path_dirs {
                rule(d, rre);
            }
            for root in &eff.project_roots {
                rule(root, all);
            }
            if let Some(tmp) = &eff.tmp_dir {
                rule(tmp, all);
            }
            if let Some(backup) = &eff.backup_dir {
                rule(backup, LL_WRITE_FILE | LL_MAKE_REG | LL_REMOVE_FILE | LL_WRITE_DIR);
            }
            // EXECUTE+READ_FILE on the home itself: every userspace open is
            // still judged (home is not a free read root), but the kernel's
            // own binfmt read of a script during a judge-approved execve
            // needs READ_FILE in the domain or exec fails EACCES.
            rule(&eff.home, LL_EXECUTE | LL_READ_FILE);
            // Devices programs need to run at all.
            for node in ["/dev/null", "/dev/zero", "/dev/urandom", "/dev/random", "/dev/tty", "/dev/ptmx", "/dev/kfd"] {
                rule(Path::new(node), all);
            }
            rule(Path::new("/dev/pts"), LL_READ_DIR | LL_WRITE_DIR);
            rule(Path::new("/dev/shm"), all);
            rule(Path::new("/dev/dri"), all);
            if let Ok(entries) = std::fs::read_dir("/dev") {
                for entry in entries.flatten() {
                    if entry.file_name().to_string_lossy().starts_with("nvidia") {
                        rule(&entry.path(), all);
                    }
                }
            }
        }
    }
    Ok(rs)
}

// ---- seccomp filter -------------------------------------------------------

const BPF_LD_CONST: u16 = 0x00;
const BPF_W_CONST: u16 = 0x00; // BPF_W is 0; LD_W_ABS is 0x20
const BPF_ABS_CONST: u16 = 0x20;
const BPF_JMP_CONST: u16 = 0x05;
const BPF_JEQ_CONST: u16 = 0x10;
const BPF_RET_CONST: u16 = 0x06;

fn native_arch() -> u32 {
    #[cfg(target_arch = "x86_64")]
    {
        0xC000_003E
    }
    #[cfg(target_arch = "aarch64")]
    {
        0xC000_00B7
    }
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        0
    }
}

fn sf(code: u16, jt: u8, jf: u8, k: u32) -> libc::sock_filter {
    libc::sock_filter { code, jt, jf, k }
}

/// The judged-syscall filter: native arch only, trapped syscalls notify the
/// supervisor, the escape hatches (io_uring, ptrace, keyrings, mounts, …)
/// are refused outright, everything else is allowed.
pub fn build_filter() -> Vec<libc::sock_filter> {
    use libc::*;
    const SYS_FCHMODAT2: i64 = 452; // asm-generic, x86_64 and aarch64 alike; libc has no const yet
    let mut notify: Vec<i64> = vec![
        SYS_open, SYS_openat, SYS_openat2, SYS_creat, SYS_unlink, SYS_unlinkat, SYS_rename, SYS_renameat,
        SYS_renameat2, SYS_mkdir, SYS_mkdirat, SYS_rmdir, SYS_chmod, SYS_fchmodat, SYS_chown, SYS_lchown,
        SYS_fchownat, SYS_link, SYS_linkat, SYS_symlink, SYS_symlinkat, SYS_mknod, SYS_mknodat, SYS_truncate,
        SYS_utimensat, SYS_connect, SYS_bind, SYS_sendto, SYS_sendmsg, SYS_execve, SYS_execveat, SYS_kill,
        SYS_tkill, SYS_tgkill, SYS_FCHMODAT2, SYS_utimes, SYS_setxattr, SYS_lsetxattr, SYS_removexattr,
        SYS_lremovexattr,
    ];
    #[cfg(target_arch = "x86_64")]
    {
        notify.push(SYS_utime);
        notify.push(SYS_futimesat);
    }
    let deny: &[i64] = &[
        SYS_io_uring_setup,
        SYS_ptrace,
        SYS_process_vm_readv,
        SYS_process_vm_writev,
        SYS_keyctl,
        SYS_add_key,
        SYS_request_key,
        SYS_mount,
        SYS_umount2,
        SYS_pivot_root,
        SYS_move_mount,
        SYS_open_tree,
        SYS_fsopen,
        SYS_fsconfig,
        SYS_fsmount,
        SYS_bpf,
        SYS_perf_event_open,
        SYS_userfaultfd,
        SYS_landlock_create_ruleset,
        SYS_landlock_add_rule,
        SYS_landlock_restrict_self,
    ];
    let ret_allow = SECCOMP_RET_ALLOW as u32;
    let ret_notif = SECCOMP_RET_USER_NOTIF as u32;
    let ret_errno = (SECCOMP_RET_ERRNO as u32) | (libc::EPERM as u32);
    let checks = notify.len() + deny.len();
    // Layout: LD arch(0), JEQ arch(1), RET EPERM(2), LD nr(3),
    // JGE x32(4), RET EPERM(5), checks(HDR..HDR+checks), RET ALLOW, RET NOTIF, RET ERRNO.
    // The x32 check matters: nr | 0x40000000 reports the native arch but
    // skips every equality check below, so it must die here.
    const HDR: usize = 6;
    let idx_allow = HDR + checks;
    let idx_notif = idx_allow + 1;
    let idx_errno = idx_notif + 1;
    let mut prog: Vec<libc::sock_filter> = Vec::with_capacity(idx_errno + 1);
    prog.push(sf(BPF_LD_CONST | BPF_W_CONST | BPF_ABS_CONST, 0, 0, 4)); // offsetof(seccomp_data, arch)
    prog.push(sf(BPF_JMP_CONST | BPF_JEQ_CONST, 1, 0, native_arch()));
    prog.push(sf(BPF_RET_CONST, 0, 0, ret_errno));
    prog.push(sf(BPF_LD_CONST | BPF_W_CONST | BPF_ABS_CONST, 0, 0, 0)); // offsetof(seccomp_data, nr)
    prog.push(sf(BPF_JMP_CONST | 0x30, 0, 1, 0x4000_0000)); // BPF_JGE: x32 numbers -> EPERM below
    prog.push(sf(BPF_RET_CONST, 0, 0, ret_errno));
    let n = notify.len();
    for (i, nr) in notify.iter().enumerate() {
        let idx = HDR + i;
        let jt = (idx_notif - idx - 1) as u8;
        prog.push(sf(BPF_JMP_CONST | BPF_JEQ_CONST, jt, 0, *nr as u32));
    }
    for (i, nr) in deny.iter().enumerate() {
        let idx = HDR + n + i;
        let jt = (idx_errno - idx - 1) as u32;
        prog.push(sf(BPF_JMP_CONST | BPF_JEQ_CONST, jt as u8, 0, *nr as u32));
    }
    prog.push(sf(BPF_RET_CONST, 0, 0, ret_allow));
    prog.push(sf(BPF_RET_CONST, 0, 0, ret_notif));
    prog.push(sf(BPF_RET_CONST, 0, 0, ret_errno));
    prog
}

pub struct HookData {
    pub ruleset_fd: i32,
    pub prog: Arc<Vec<libc::sock_filter>>,
    pub sock: i32,
}

/// Runs in the forked child (pre-exec): restrict, install the filter, report
/// the listener fd number to the parent (plain write; sendmsg would be
/// trapped by the filter just installed), keep the fd open across exec for
/// the parent's pidfd grab. Raw syscalls and stack buffers only.
pub fn apply_in_hook(data: &HookData) -> io::Result<i32> {
    unsafe {
        let sock = data.sock;
        let fail = |e: io::Error| -> io::Result<i32> {
            // Report the errno to the parent over the hand-off socket (the
            // spawn error reads it back), then fail the spawn.
            let mut hdr = vec![b'E'];
            hdr.extend_from_slice(&e.raw_os_error().unwrap_or(0).to_le_bytes());
            let _ = libc::write(sock, hdr.as_ptr() as *const libc::c_void, hdr.len());
            Err(e)
        };
        if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
            return fail(io::Error::last_os_error());
        }
        if data.ruleset_fd >= 0 {
            let r = libc::syscall(SYS_LANDLOCK_RESTRICT as libc::c_long, data.ruleset_fd as libc::c_long, 0usize);
            if r != 0 {
                return fail(io::Error::last_os_error());
            }
        }
        let prog = libc::sock_fprog {
            len: data.prog.len() as u16,
            filter: data.prog.as_ptr() as *mut libc::sock_filter,
        };
        let lfd = libc::syscall(
            libc::SYS_seccomp as libc::c_long,
            libc::SECCOMP_SET_MODE_FILTER as libc::c_long,
            libc::SECCOMP_FILTER_FLAG_NEW_LISTENER as libc::c_long,
            &prog as *const libc::sock_fprog,
        );
        if lfd < 0 {
            return fail(io::Error::last_os_error());
        }
        let lfd = lfd as i32;
        // Hand the listener fd to the supervisor WITHOUT sendmsg: sendmsg is
        // itself trapped by the filter just installed, so sending the fd
        // that way deadlocks (the notification waits for the supervisor the
        // sendmsg was meant to reach). Instead the listener stays open
        // across exec (CLOEXEC cleared) and the parent supervisor grabs it
        // with pidfd_getfd once spawn returns; the plain-write number text
        // below (write is not trapped) tells it which fd to grab. The
        // program inherits one extra fd (the listener) for its lifetime.
        libc::fcntl(lfd, libc::F_SETFD, 0);
        let mut text = lfd.to_string();
        text.push('\n');
        if libc::write(sock, text.as_ptr() as *const libc::c_void, text.len()) != text.len() as isize {
            let e = io::Error::last_os_error();
            libc::close(lfd);
            return fail(e);
        }
        if data.ruleset_fd >= 0 {
            libc::close(data.ruleset_fd);
        }
        libc::close(sock);
        // The listener fd stays open across exec (CLOEXEC cleared above);
        // the parent grabs its own copy with pidfd_getfd after fork. No
        // ready-byte wait: a child blocked here would deadlock against a
        // parent waiting for exec. Notifications queue in the kernel
        // against the listener until the supervisor thread starts.
        Ok(lfd)
    }
}

/// Reads the listener fd number the child wrote to the hand-off socket
/// (parent side, after spawn_command returns).
pub fn recv_listener_number(sock: i32) -> Result<i32, String> {
    unsafe {
        let mut pfd = libc::pollfd {
            fd: sock,
            events: libc::POLLIN,
            revents: 0,
        };
        let pr = libc::poll(&mut pfd, 1, 10_000);
        if pr <= 0 {
            return Err("box child never reported its seccomp listener".to_string());
        }
        let mut buf = [0u8; 16];
        let mut got = 0usize;
        while got < buf.len() {
            let n = libc::read(sock, buf[got..].as_mut_ptr() as *mut libc::c_void, buf.len() - got);
            if n < 0 {
                return Err(format!("box hand-off read failed: {}", io::Error::last_os_error()));
            }
            if n == 0 {
                break;
            }
            got += n as usize;
            if buf[..got].contains(&b'\n') {
                break;
            }
        }
        let text = String::from_utf8_lossy(&buf[..got]).trim().to_string();
        if let Some(rest) = text.strip_prefix('E') {
            let _ = rest;
            return Err("box child failed before supervision (see spawn error)".to_string());
        }
        text.parse::<i32>().map_err(|_| format!("box hand-off carried garbage: {text:?}"))
    }
}

/// Grabs the child's listener fd via pidfd (the supervisor is the child's
/// parent, so ptrace access checks pass).
pub fn grab_fd(pid: u32, target_fd: i32) -> io::Result<RawFd> {
    // req.pid in a seccomp notification is the calling THREAD's id, and
    // pidfd_open(tid) fails for non-leader threads. Threads share the fd
    // table, so grab through the thread-group leader's pidfd instead.
    let tgid = read_tgid(pid);
    let mut last_err: Option<io::Error> = None;
    // PIDFD_THREAD is spelled O_EXCL in <linux/pidfd.h> (0o200), not 1.
    for (target, flags) in [(tgid.map(|t| t as u32).unwrap_or(pid), 0u32), (pid, libc::O_EXCL as u32)] {
        let r = unsafe {
            libc::syscall(
                libc::SYS_pidfd_open as libc::c_long,
                target as libc::c_long,
                flags as libc::c_long,
            )
        };
        if r < 0 {
            last_err = Some(io::Error::last_os_error());
            continue;
        }
        let pidfd = r as i32;
        let fd = unsafe {
            libc::syscall(
                libc::SYS_pidfd_getfd as libc::c_long,
                pidfd as libc::c_long,
                target_fd as libc::c_long,
                0usize,
            )
        };
        let err = io::Error::last_os_error();
        unsafe { libc::close(pidfd) };
        if fd >= 0 {
            return Ok(fd as i32);
        }
        last_err = Some(err);
    }
    Err(last_err.unwrap_or_else(|| io::Error::new(io::ErrorKind::Other, "pidfd_open failed")))
}

fn read_tgid(pid: u32) -> Option<i32> {
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix("Tgid:") {
            return rest.trim().parse::<i32>().ok();
        }
    }
    None
}

// ---- supervisor -----------------------------------------------------------

pub struct PendingEntry {
    pub tx: mpsc::Sender<Decision>,
    pub fields: Vec<(String, Value)>,
}

pub type PendingTable = Arc<Mutex<HashMap<String, PendingEntry>>>;

/// Per-job box state shared with the registry (JobInfo) and the supervisor.
pub struct JobBoxState {
    pub denied: Mutex<Vec<(String, String)>>,
    pub backed_up: Mutex<std::collections::HashSet<PathBuf>>,
    pub backup_seq: AtomicU64,
}

impl JobBoxState {
    pub fn new() -> JobBoxState {
        JobBoxState {
            denied: Mutex::new(Vec::new()),
            backed_up: Mutex::new(std::collections::HashSet::new()),
            backup_seq: AtomicU64::new(0),
        }
    }

    pub fn record_denied(&self, kind: &str, place: &str) {
        let mut denied = self.denied.lock().unwrap();
        let item = (kind.to_string(), place.to_string());
        if !denied.contains(&item) {
            denied.push(item);
        }
    }
}

struct DialJob {
    child_fd: i32,
    raw: Vec<u8>,
    bind: bool,
    bind_port: u16,
    kind: String,
    place: String,
}

struct UdpJob {
    child_fd: i32,
    payload: Vec<u8>,
    addr: Option<Vec<u8>>,
    flags: i32,
    use_sendmsg: bool,
    rights: Vec<i32>,
    kind: String,
    place: String,
}

enum Action {
    Continue,
    Error(i32),
    AddFd(i32, bool),
    DialDup(DialJob),
    UdpDup(UdpJob),
    Done(i32),
}

/// Who connected to a service socket, recorded when the supervisor performs
/// a judged dial to the job's bus proxy: judged connects run on the child's
/// own socket in the helper process, so SO_PEERCRED at the proxy only ever
/// names the helper — the dialling thread's identity is recorded here by
/// socket inode instead (the bus broker reads it).
#[derive(Clone)]
pub struct CallerInfo {
    pub exe: String,
    pub cmdline: Vec<String>,
}

pub(crate) fn caller_info(tid: u32) -> Option<CallerInfo> {
    let exe_raw = std::fs::read_link(format!("/proc/{tid}/exe")).ok()?;
    let exe = exe_raw.to_string_lossy().trim_end_matches(" (deleted)").to_string();
    let status = std::fs::read_to_string(format!("/proc/{tid}/status")).ok()?;
    let tgid: u32 = status
        .lines()
        .find_map(|l| l.strip_prefix("Tgid:"))
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or(tid);
    let raw = std::fs::read(format!("/proc/{tgid}/cmdline")).ok()?;
    let cmdline: Vec<String> = raw
        .split(|b| *b == 0)
        .filter(|s| !s.is_empty())
        .map(|s| String::from_utf8_lossy(s).into_owned())
        .collect();
    Some(CallerInfo { exe, cmdline })
}

pub struct Supervisor {
    spec: EffectiveSpec,
    job_id: String,
    leader_pid: u32,
    events: mpsc::Sender<String>,
    pending: PendingTable,
    shared: Arc<JobShared>,
    state: Arc<JobBoxState>,
    grants: Mutex<HashSet<(String, String)>>,
    seq: AtomicU64,
    harness_pid: Arc<Mutex<i64>>,
    bind_ports: Mutex<HashSet<u16>>,
    listener: RawFd,
    /// Child socket inode -> caller, for dials to this job's svc/bus socket.
    dial_callers: Arc<Mutex<std::collections::HashMap<u64, CallerInfo>>>,
}

fn read_mem(pid: u32, addr: u64, buf: &mut [u8]) -> bool {
    if addr == 0 || buf.is_empty() {
        return false;
    }
    // process_vm_readv may return short reads at page boundaries; loop.
    let mut off = 0usize;
    while off < buf.len() {
        let mut local = libc::iovec {
            iov_base: unsafe { buf.as_mut_ptr().add(off) } as *mut libc::c_void,
            iov_len: buf.len() - off,
        };
        let mut remote = libc::iovec {
            iov_base: (addr + off as u64) as *mut libc::c_void,
            iov_len: buf.len() - off,
        };
        let n = unsafe {
            libc::process_vm_readv(
                pid as i32,
                &mut local,
                1,
                &mut remote,
                1,
                0,
            )
        };
        if n <= 0 {
            return false;
        }
        off += n as usize;
    }
    true
}

fn read_cstring(pid: u32, addr: u64) -> Option<String> {
    let mut out: Vec<u8> = Vec::new();
    let mut off = 0u64;
    while out.len() < 4096 {
        let mut chunk = [0u8; 256];
        let want = chunk.len();
        if !read_mem(pid, addr + off, &mut chunk) {
            // Shorter final read: probe what is mapped.
            let mut got = 0usize;
            for take in [64usize, 16, 1] {
                let mut small = vec![0u8; take];
                if read_mem(pid, addr + off, &mut small) {
                    chunk[..take].copy_from_slice(&small);
                    got = take;
                    break;
                }
            }
            if got == 0 {
                break;
            }
            let end = chunk[..got].iter().position(|b| *b == 0).unwrap_or(got);
            out.extend_from_slice(&chunk[..end]);
            break;
        }
        match chunk.iter().position(|b| *b == 0) {
            Some(end) => {
                out.extend_from_slice(&chunk[..end]);
                return String::from_utf8(out).ok();
            }
            None => {
                out.extend_from_slice(&chunk[..want]);
                off += want as u64;
            }
        }
    }
    if out.is_empty() {
        None
    } else {
        String::from_utf8(out).ok()
    }
}

fn canonical_parent_join(p: &Path) -> PathBuf {
    match (p.parent(), p.file_name()) {
        (Some(parent), Some(base)) => match std::fs::canonicalize(parent) {
            Ok(c) => c.join(base),
            Err(_) => p.to_path_buf(),
        },
        _ => std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf()),
    }
}

fn strip_deleted_suffix(s: &str) -> &str {
    s.strip_suffix(" (deleted)").unwrap_or(s)
}

fn resolve_path(pid: u32, dirfd: i32, path: &str) -> PathBuf {
    let p = Path::new(path);
    if p.is_absolute() {
        return canonical_parent_join(p);
    }
    let base = if dirfd < 0 {
        std::fs::read_link(format!("/proc/{pid}/cwd"))
            .unwrap_or_else(|_| PathBuf::from("/"))
    } else {
        std::fs::read_link(format!("/proc/{pid}/fd/{dirfd}"))
            .map(|x| PathBuf::from(strip_deleted_suffix(&x.to_string_lossy())))
            .unwrap_or_else(|_| PathBuf::from("/"))
    };
    canonical_parent_join(&base.join(p))
}

fn program_of(pid: u32) -> Option<String> {
    if let Ok(exe) = std::fs::read_link(format!("/proc/{pid}/exe")) {
        if let Some(name) = exe.file_name() {
            return Some(name.to_string_lossy().into_owned());
        }
    }
    let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
    let first = cmdline.split(|b| *b == 0).next()?;
    Path::new(String::from_utf8_lossy(first).as_ref())
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
}

fn session_of(pid: u32) -> Option<u32> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let after = stat.rsplit(')').next()?;
    let fields: Vec<&str> = after.split_whitespace().collect();
    // fields after comm: state ppid pgrp session ...
    fields.get(3).and_then(|s| s.parse::<u32>().ok())
}

const AT_FDCWD: i32 = -100;
const O_ACCMODE_: i32 = 0o3;

enum SockAddr {
    Unix(Vec<u8>),
    Inet { ip: String, port: u16, loopback: bool },
    Other(u16),
}

fn parse_sockaddr(buf: &[u8]) -> Option<SockAddr> {
    if buf.len() < 2 {
        return None;
    }
    let family = u16::from_le_bytes([buf[0], buf[1]]);
    match family {
        1 => {
            // AF_UNIX: sun_path follows; a leading \0 means abstract (kept, so
            // the supervisor dials exactly the judged bytes).
            if buf.len() <= 2 {
                return Some(SockAddr::Unix(vec![0]));
            }
            if buf[2] == 0 {
                let end = buf[3..]
                    .iter()
                    .position(|b| *b == 0)
                    .map(|i| i + 3)
                    .unwrap_or(buf.len());
                Some(SockAddr::Unix(buf[..end].to_vec()))
            } else {
                let end = buf[2..].iter().position(|b| *b == 0).map(|i| i + 2).unwrap_or(buf.len());
                Some(SockAddr::Unix(buf[2..end].to_vec()))
            }
        }
        2 => {
            if buf.len() < 8 {
                return None;
            }
            let port = u16::from_be_bytes([buf[2], buf[3]]);
            let ip = std::net::Ipv4Addr::new(buf[4], buf[5], buf[6], buf[7]);
            Some(SockAddr::Inet {
                loopback: ip.is_loopback(),
                ip: ip.to_string(),
                port,
            })
        }
        10 => {
            if buf.len() < 24 {
                return None;
            }
            let port = u16::from_be_bytes([buf[2], buf[3]]);
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&buf[8..24]);
            let ip = std::net::Ipv6Addr::from(octets);
            Some(SockAddr::Inet {
                loopback: ip.is_loopback(),
                ip: ip.to_string(),
                port,
            })
        }
        other => Some(SockAddr::Other(other)),
    }
}

fn read_mem_vec(pid: u32, addr: u64, len: usize) -> Option<Vec<u8>> {
    if addr == 0 {
        return None;
    }
    let mut buf = vec![0u8; len];
    if len == 0 {
        return Some(buf);
    }
    read_mem(pid, addr, &mut buf).then_some(buf)
}

impl Supervisor {
    pub fn new(
        spec: EffectiveSpec,
        job_id: String,
        leader_pid: u32,
        events: mpsc::Sender<String>,
        pending: PendingTable,
        shared: Arc<JobShared>,
        state: Arc<JobBoxState>,
        harness_pid: Arc<Mutex<i64>>,
        listener: RawFd,
    ) -> Supervisor {
        Supervisor {
            spec,
            job_id,
            leader_pid,
            events,
            pending,
            shared,
            state,
            grants: Mutex::new(HashSet::new()),
            seq: AtomicU64::new(0),
            harness_pid,
            bind_ports: Mutex::new(HashSet::new()),
            dial_callers: Arc::new(Mutex::new(std::collections::HashMap::new())),
            listener,
        }
    }

    /// Takes the caller recorded for a dialled bus-proxy socket inode (the
    /// broker's identification of its client; see CallerInfo).
    pub fn take_caller_for_inode(&self, inode: u64) -> Option<CallerInfo> {
        self.dial_callers.lock().unwrap().remove(&inode)
    }

    /// Whether (kind, place) holds already for this job (a session grant or
    /// the spawn's preallowed list) — the service proxies' accept-time check.
    pub fn already_granted(&self, kind: &str, place: &str) -> bool {
        let p = Path::new(place);
        self.granted(kind, p, p)
    }

    fn granted(&self, kind: &str, place: &Path, check: &Path) -> bool {
        if self.grants.lock().unwrap().contains(&(kind.to_string(), place.to_string_lossy().into_owned())) {
            return true;
        }
        self.spec.preallowed.iter().any(|(k, p)| {
            k == kind && {
                let pp = Path::new(p);
                check == pp || check.starts_with(pp)
            }
        })
    }

    pub fn job_id(&self) -> &str {
        &self.job_id
    }

    pub fn leader_pid(&self) -> u32 {
        self.leader_pid
    }

    pub fn spec_ref(&self) -> &EffectiveSpec {
        &self.spec
    }

    pub fn record_denied(&self, kind: &str, place: &str) {
        self.state.record_denied(kind, place);
    }

    /// Per-job host cache + the app Always list (suffix match only for a
    /// parent domain the user allowed, e.g. `github.com` covers
    /// `api.github.com` but never the reverse).
    pub fn host_preallowed(&self, kind: &str, host: &str) -> bool {
        if self.grants.lock().unwrap().contains(&(kind.to_string(), host.to_string())) {
            return true;
        }
        self.spec
            .preallowed
            .iter()
            .any(|(k, place)| k == kind && (place == host || host.ends_with(&format!(".{place}"))))
    }

    fn ask(&self, notif_id: u64, kind: &str, place: &str, path: Option<&str>, host: Option<&str>, pid: u32) -> Decision {
        self.ask_while(kind, place, path, host, pid, || self.notif_valid(notif_id))
    }

    /// A permission question with no seccomp notification behind it (the network gate, the service proxies):
    /// the same channel as [`Self::ask`]; it stops waiting (Deny) when the job exits or `still_wanted` turns false.
    pub fn ask_while(
        &self,
        kind: &str,
        place: &str,
        path: Option<&str>,
        host: Option<&str>,
        pid: u32,
        still_wanted: impl Fn() -> bool,
    ) -> Decision {
        let seq = self.seq.fetch_add(1, Ordering::SeqCst) + 1;
        let id = format!("{}:{}", self.job_id, seq);
        let program = program_of(pid);
        let mut fields: Vec<(String, Value)> = vec![
            ("type".to_string(), Value::Str("permission_request".to_string())),
            ("id".to_string(), Value::Str(id.clone())),
            ("jobId".to_string(), Value::Str(self.job_id.clone())),
            ("kind".to_string(), Value::Str(kind.to_string())),
            ("place".to_string(), Value::Str(place.to_string())),
        ];
        if let Some(p) = path {
            fields.push(("path".to_string(), Value::Str(p.to_string())));
        }
        if let Some(h) = host {
            fields.push(("host".to_string(), Value::Str(h.to_string())));
        }
        if let Some(p) = &program {
            fields.push(("program".to_string(), Value::Str(p.clone())));
        }
        let (tx, rx) = mpsc::channel::<Decision>();
        self.pending
            .lock()
            .unwrap()
            .insert(id.clone(), PendingEntry { tx, fields: fields.clone() });
        let _ = self.events.send(serialize(&Value::Obj(fields)));
        let decision = loop {
            match rx.recv_timeout(Duration::from_millis(200)) {
                Ok(d) => break d,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if self.shared.exited.lock().unwrap().is_some() || !still_wanted() {
                        break Decision::Deny;
                    }
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break Decision::Deny,
            }
        };
        self.pending.lock().unwrap().remove(&id);
        if decision.allows() {
            self.grants.lock().unwrap().insert((kind.to_string(), place.to_string()));
        }
        decision
    }

    fn notif_valid(&self, id: u64) -> bool {
        notif_valid(self.listener, id)
    }

    /// Copies [path] (once per job, before its first modifying access) into
    /// the chat's backup store and appends a manifest line (design §8).
    /// Project and tmp writes are not backed up here (project undo is
    /// H14's Git snapshots; tmp is scratch). Files over 2 MB are recorded
    /// as skipped, never copied.
    fn backup_before_modify(&self, path: &Path) {
        let Some(dir) = &self.spec.backup_dir else { return };
        if self.spec.is_project(path) {
            return;
        }
        if let Some(tmp) = &self.spec.tmp_dir {
            if path.starts_with(tmp) {
                return;
            }
        }
        {
            let mut seen = self.state.backed_up.lock().unwrap();
            if !seen.insert(path.to_path_buf()) {
                return;
            }
        }
        let seq = self.state.backup_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let now_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let mut fields: Vec<(String, Value)> = vec![
            ("path".to_string(), Value::Str(path.to_string_lossy().into_owned())),
            ("jobId".to_string(), Value::Str(self.job_id.clone())),
            ("at".to_string(), Value::Num(now_ms as f64)),
            ("seq".to_string(), Value::Num(seq as f64)),
        ];
        match std::fs::metadata(path) {
            Err(_) => {
                fields.push(("existed".to_string(), Value::Bool(false)));
                fields.push(("backup".to_string(), Value::Null));
                fields.push(("sizeBytes".to_string(), Value::Num(0.0)));
            }
            Ok(md) => {
                use std::os::unix::fs::PermissionsExt;
                let mode = md.permissions().mode() & 0o7777;
                fields.push(("existed".to_string(), Value::Bool(true)));
                fields.push(("mode".to_string(), Value::Num(mode as f64)));
                fields.push(("sizeBytes".to_string(), Value::Num(md.len() as f64)));
                if !md.is_file() {
                    fields.push(("backup".to_string(), Value::Null));
                } else if md.len() > 2_000_000 {
                    fields.push(("backup".to_string(), Value::Null));
                    fields.push(("skipped".to_string(), Value::Str("too-large".to_string())));
                } else {
                    let base = path
                        .file_name()
                        .map(|n| {
                            n.to_string_lossy()
                                .chars()
                                .map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_' { c } else { '_' })
                                .collect::<String>()
                        })
                        .unwrap_or_else(|| "file".to_string());
                    let dest = dir.join(&self.job_id).join(format!("{seq}-{base}"));
                    match std::fs::create_dir_all(dest.parent().unwrap()).and_then(|_| std::fs::copy(path, &dest)) {
                        Ok(_) => {
                            let rel = dest.strip_prefix(dir).unwrap_or(&dest).to_string_lossy().into_owned();
                            fields.push(("backup".to_string(), Value::Str(rel)));
                        }
                        Err(_) => {
                            fields.push(("backup".to_string(), Value::Null));
                            fields.push(("skipped".to_string(), Value::Str("copy-failed".to_string())));
                        }
                    }
                }
            }
        }
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("manifest.jsonl")) {
            use std::io::Write as _;
            let _ = writeln!(f, "{}", serialize(&Value::Obj(fields)));
        }
    }

    fn sup_open(&self, resolved: &Path, flags: i32, mode: u32) -> Action {
        unsafe {
            let cloexec = flags & libc::O_CLOEXEC != 0;
            let open_flags = (flags & !libc::O_CLOEXEC) | libc::O_NONBLOCK;
            let fd = if let (Some(parent), Some(base)) = (resolved.parent(), resolved.file_name()) {
                let pfd = libc::open(
                    CString::new(parent.as_os_str().as_bytes()).unwrap().as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
                );
                if pfd < 0 {
                    return Action::Error(io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES));
                }
                let base_c = CString::new(base.as_bytes()).unwrap_or_default();
                let f = libc::openat(pfd, base_c.as_ptr(), open_flags, mode as libc::c_int);
                libc::close(pfd);
                f
            } else {
                let c = CString::new(resolved.as_os_str().as_bytes()).unwrap_or_default();
                libc::open(c.as_ptr(), open_flags, mode as libc::c_int)
            };
            if fd < 0 {
                return Action::Error(io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES));
            }
            if flags & libc::O_NONBLOCK == 0 {
                let fl = libc::fcntl(fd, libc::F_GETFL);
                if fl >= 0 {
                    let _ = libc::fcntl(fd, libc::F_SETFL, fl & !libc::O_NONBLOCK);
                }
            }
            Action::AddFd(fd, cloexec)
        }
    }

    fn judge_open(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let args = req.data.args;
        let nr = req.data.nr;
        let (dirfd, path_ptr, flags, mode): (i32, u64, i32, u32) = if nr as i64 == libc::SYS_creat {
            (AT_FDCWD, args[0], libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC, args[1] as u32)
        } else if nr as i64 == libc::SYS_open {
            (AT_FDCWD, args[0], args[1] as i32, args[2] as u32)
        } else if nr as i64 == libc::SYS_openat {
            (args[0] as i32, args[1], args[2] as i32, args[3] as u32)
        } else {
            // openat2: struct how { __u64 flags; __u64 mode; __u64 resolve; }
            let mut how = [0u8; 24];
            let flags = if read_mem(pid, args[2], &mut how) {
                u64::from_le_bytes(how[0..8].try_into().unwrap()) as i32
            } else {
                libc::O_RDONLY
            };
            let mode = u64::from_le_bytes(how[8..16].try_into().unwrap()) as u32;
            (args[0] as i32, args[1], flags, mode)
        };
        let Some(path_str) = read_cstring(pid, path_ptr) else {
            return Action::Continue;
        };
        let resolved = resolve_path(pid, dirfd, &path_str);
        let check = std::fs::canonicalize(&resolved).unwrap_or_else(|_| resolved.clone());

        if self.spec.is_denied(&check, &resolved) {
            self.state.record_denied("private", &check.to_string_lossy());
            return Action::Error(libc::EACCES);
        }

        let write_kind = flags & O_ACCMODE_ != libc::O_RDONLY
            || flags & (libc::O_CREAT | libc::O_TRUNC | libc::O_APPEND) != 0;
        if self.spec.profile == Profile::Full {
            if write_kind && !self.spec.is_project(&check) {
                self.backup_before_modify(&check);
            }
            return Action::Continue;
        }

        let free = if write_kind {
            self.spec.free_write(&check)
        } else {
            self.spec.free_read(&check)
        };
        if free {
            return Action::Continue;
        }

        let (kind, place): (&str, PathBuf) = if self.spec.is_sensitive(&check) {
            ("private", check.clone())
        } else if write_kind {
            ("write", check.parent().map(|p| p.to_path_buf()).unwrap_or_else(|| PathBuf::from("/")))
        } else {
            ("read", check.parent().map(|p| p.to_path_buf()).unwrap_or_else(|| PathBuf::from("/")))
        };
        let covered = free;
        if self.granted(kind, &place, &check) {
            if covered {
                return Action::Continue;
            }
            if write_kind {
                self.backup_before_modify(&check);
            }
            return self.sup_open(&resolved, flags, mode);
        }
        let decision = self.ask(req.id, kind, &place.to_string_lossy(), Some(&check.to_string_lossy()), None, pid);
        if !decision.allows() {
            self.state.record_denied(kind, &place.to_string_lossy());
            return Action::Error(libc::EACCES);
        }
        if covered {
            Action::Continue
        } else {
            if write_kind {
                self.backup_before_modify(&check);
            }
            self.sup_open(&resolved, flags, mode)
        }
    }

    fn judge_mutation(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let args = req.data.args;
        let nr = req.data.nr as i64;
        // Resolve the path argument(s) this syscall touches, in order.
        let spec: Vec<(i32, u64)> = if nr == libc::SYS_unlink || nr == libc::SYS_rmdir || nr == libc::SYS_chmod || nr == libc::SYS_chown || nr == libc::SYS_lchown || nr == libc::SYS_truncate
            || nr == libc::SYS_utime || nr == libc::SYS_utimes
            || nr == libc::SYS_setxattr || nr == libc::SYS_lsetxattr || nr == libc::SYS_removexattr || nr == libc::SYS_lremovexattr
        {
            vec![(AT_FDCWD, args[0])]
        } else if nr == libc::SYS_unlinkat || nr == libc::SYS_mkdirat || nr == libc::SYS_fchmodat || nr == libc::SYS_fchownat || nr == libc::SYS_utimensat || nr == libc::SYS_mknodat || nr == SYS_FCHMODAT2_NR
            || (cfg!(target_arch = "x86_64") && nr == libc::SYS_futimesat)
        {
            vec![(args[0] as i32, args[1])]
        } else if nr == libc::SYS_mkdir || nr == libc::SYS_mknod {
            vec![(AT_FDCWD, args[0])]
        } else if nr == libc::SYS_rename || nr == libc::SYS_link {
            vec![(AT_FDCWD, args[0]), (AT_FDCWD, args[1])]
        } else if nr == libc::SYS_renameat || nr == libc::SYS_renameat2 || nr == libc::SYS_linkat {
            vec![(args[0] as i32, args[1]), (args[2] as i32, args[3])]
        } else if nr == libc::SYS_symlink {
            vec![(AT_FDCWD, args[1])]
        } else if nr == libc::SYS_symlinkat {
            vec![(args[1] as i32, args[2])]
        } else {
            vec![(AT_FDCWD, args[0])]
        };
        let mut paths: Vec<PathBuf> = Vec::new();
        for (dirfd, ptr) in &spec {
            let Some(path_str) = read_cstring(pid, *ptr) else {
                return Action::Error(libc::EACCES);
            };
            let resolved = resolve_path(pid, *dirfd, &path_str);
            paths.push(std::fs::canonicalize(&resolved).unwrap_or(resolved));
        }
        if paths.iter().any(|p| self.spec.is_denied(p, p)) {
            let denied = paths.iter().find(|p| self.spec.is_denied(p, p)).unwrap();
            self.state.record_denied("private", &denied.to_string_lossy());
            return Action::Error(libc::EACCES);
        }
        let victims = self.mutation_victims(nr, &paths);
        if self.spec.profile == Profile::Full {
            for v in &victims {
                self.backup_before_modify(v);
            }
            return Action::Continue;
        }
        if paths.iter().all(|p| self.spec.free_write(p)) {
            return Action::Continue;
        }
        let sensitive = paths.iter().find(|p| self.spec.is_sensitive(p));
        let (kind, place): (&str, PathBuf) = if let Some(s) = sensitive {
            ("private", s.clone())
        } else {
            let first_outside = paths.iter().find(|p| !self.spec.free_write(p)).unwrap();
            (
                "write",
                first_outside.parent().map(|x| x.to_path_buf()).unwrap_or_else(|| PathBuf::from("/")),
            )
        };
        let check_ref: &Path = sensitive.unwrap_or_else(|| paths.iter().find(|p| !self.spec.free_write(p)).unwrap());
        let perform = |sup: &Supervisor| -> Action {
            for v in &victims {
                sup.backup_before_modify(v);
            }
            Action::Done(sup.perform_mutation(nr, &args, pid, &paths))
        };
        if self.granted(kind, &place, check_ref) {
            return perform(self);
        }
        let first_path = check_ref.to_string_lossy().into_owned();
        let decision = self.ask(req.id, kind, &place.to_string_lossy(), Some(&first_path), None, pid);
        if !decision.allows() {
            self.state.record_denied(kind, &place.to_string_lossy());
            return Action::Error(libc::EACCES);
        }
        perform(self)
    }

    /// Paths whose current contents a mutation would destroy (backed up
    /// before the supervisor performs it, or before a CONTINUE in Full).
    fn mutation_victims(&self, nr: i64, paths: &[PathBuf]) -> Vec<PathBuf> {
        if nr == libc::SYS_unlink || nr == libc::SYS_unlinkat || nr == libc::SYS_rmdir || nr == libc::SYS_truncate
            || nr == libc::SYS_chmod || nr == libc::SYS_fchmodat || nr == libc::SYS_chown || nr == libc::SYS_lchown
            || nr == libc::SYS_fchownat
        {
            return vec![paths[0].clone()];
        }
        if nr == libc::SYS_rename || nr == libc::SYS_renameat || nr == libc::SYS_renameat2 {
            return vec![paths[1].clone()];
        }
        Vec::new()
    }

    /// Performs an outside mutation in the supervisor (the child is frozen
    /// in the syscall; there is no fd to hand in for these). Returns 0 or
    /// the errno to answer with.
    fn perform_mutation(&self, nr: i64, args: &[u64; 6], pid: u32, paths: &[PathBuf]) -> i32 {
        let cstr = |p: &Path| CString::new(p.as_os_str().as_bytes()).unwrap_or_default();
        let errno = |r: i32| -> i32 {
            if r == 0 {
                0
            } else {
                io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES)
            }
        };
        unsafe {
            if nr == libc::SYS_unlink || nr == libc::SYS_unlinkat {
                let removedir = nr == libc::SYS_unlinkat && (args[2] as i32) & 0x200 != 0;
                let c = cstr(&paths[0]);
                return errno(if removedir { libc::rmdir(c.as_ptr()) } else { libc::unlink(c.as_ptr()) });
            }
            if nr == libc::SYS_rmdir {
                let c = cstr(&paths[0]);
                return errno(libc::rmdir(c.as_ptr()));
            }
            if nr == libc::SYS_rename || nr == libc::SYS_renameat {
                let (o, n) = (cstr(&paths[0]), cstr(&paths[1]));
                return errno(libc::rename(o.as_ptr(), n.as_ptr()));
            }
            if nr == libc::SYS_renameat2 {
                let (o, n) = (cstr(&paths[0]), cstr(&paths[1]));
                let r = libc::syscall(
                    libc::SYS_renameat2 as libc::c_long,
                    AT_FDCWD as libc::c_long,
                    o.as_ptr(),
                    AT_FDCWD as libc::c_long,
                    n.as_ptr(),
                    args[4] as libc::c_long,
                );
                return errno(r as i32);
            }
            if nr == libc::SYS_mkdir {
                let c = cstr(&paths[0]);
                return errno(libc::mkdir(c.as_ptr(), args[1] as u32));
            }
            if nr == libc::SYS_mkdirat {
                let c = cstr(&paths[0]);
                return errno(libc::mkdir(c.as_ptr(), args[2] as u32));
            }
            if nr == libc::SYS_chmod {
                let c = cstr(&paths[0]);
                return errno(libc::chmod(c.as_ptr(), args[1] as u32));
            }
            if nr == libc::SYS_fchmodat {
                let c = cstr(&paths[0]);
                return errno(libc::fchmodat(AT_FDCWD, c.as_ptr(), args[2] as u32, args[3] as i32));
            }
            if nr == libc::SYS_chown {
                let c = cstr(&paths[0]);
                return errno(libc::chown(c.as_ptr(), args[1] as u32, args[2] as u32));
            }
            if nr == libc::SYS_lchown {
                let c = cstr(&paths[0]);
                return errno(libc::lchown(c.as_ptr(), args[1] as u32, args[2] as u32));
            }
            if nr == libc::SYS_fchownat {
                let c = cstr(&paths[0]);
                return errno(libc::fchownat(AT_FDCWD, c.as_ptr(), args[2] as u32, args[3] as u32, args[4] as i32));
            }
            if nr == libc::SYS_link {
                let (o, n) = (cstr(&paths[0]), cstr(&paths[1]));
                return errno(libc::link(o.as_ptr(), n.as_ptr()));
            }
            if nr == libc::SYS_linkat {
                let (o, n) = (cstr(&paths[0]), cstr(&paths[1]));
                return errno(libc::linkat(AT_FDCWD, o.as_ptr(), AT_FDCWD, n.as_ptr(), args[4] as i32));
            }
            if nr == libc::SYS_symlink || nr == libc::SYS_symlinkat {
                let content_ptr = args[0];
                let Some(target) = read_cstring(pid, content_ptr) else {
                    return libc::EACCES;
                };
                let (tc, pc) = (CString::new(target).unwrap_or_default(), cstr(&paths[0]));
                return errno(libc::symlink(tc.as_ptr(), pc.as_ptr()));
            }
            if nr == libc::SYS_mknod {
                let c = cstr(&paths[0]);
                return errno(libc::mknod(c.as_ptr(), args[1] as u32, args[2] as u64 as libc::dev_t));
            }
            if nr == libc::SYS_mknodat {
                let c = cstr(&paths[0]);
                return errno(libc::mknod(c.as_ptr(), args[2] as u32, args[3] as u64 as libc::dev_t));
            }
            if nr == libc::SYS_truncate {
                let c = cstr(&paths[0]);
                let fd = libc::open(c.as_ptr(), libc::O_WRONLY);
                if fd < 0 {
                    return io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES);
                }
                let r = errno(libc::ftruncate(fd, args[1] as i64));
                libc::close(fd);
                return r;
            }
            if nr == SYS_FCHMODAT2_NR {
                let c = cstr(&paths[0]);
                let r = libc::syscall(
                    SYS_FCHMODAT2_NR as libc::c_long,
                    AT_FDCWD as libc::c_long,
                    c.as_ptr(),
                    args[2] as libc::c_long,
                    args[3] as libc::c_long,
                );
                return errno(r as i32);
            }
            if nr == libc::SYS_utime || nr == libc::SYS_utimes {
                let want = if nr == libc::SYS_utime { 16 } else { 32 };
                let mut times = [libc::timespec { tv_sec: 0, tv_nsec: 0 }; 2];
                let mut raw = [0u8; 32];
                if args[1] != 0 {
                    if !read_mem(pid, args[1], &mut raw[..want]) {
                        return libc::EACCES;
                    }
                    std::ptr::copy_nonoverlapping(raw.as_ptr(), times.as_mut_ptr() as *mut u8, want);
                }
                let c = cstr(&paths[0]);
                let times_ptr: *const libc::timespec = if args[1] == 0 { std::ptr::null() } else { times.as_ptr() };
                return errno(if nr == libc::SYS_utime {
                    libc::utime(c.as_ptr(), times_ptr as *const libc::utimbuf)
                } else {
                    libc::utimes(c.as_ptr(), times_ptr as *const libc::timeval)
                });
            }
            #[cfg(target_arch = "x86_64")]
            if nr == libc::SYS_futimesat {
                let mut times = [libc::timespec { tv_sec: 0, tv_nsec: 0 }; 2];
                if args[2] != 0 {
                    let mut raw = [0u8; 32];
                    if !read_mem(pid, args[2], &mut raw) {
                        return libc::EACCES;
                    }
                    std::ptr::copy_nonoverlapping(raw.as_ptr(), times.as_mut_ptr() as *mut u8, 32);
                }
                let c = cstr(&paths[0]);
                let times_ptr: *const libc::timespec = if args[2] == 0 { std::ptr::null() } else { times.as_ptr() };
                let r = libc::syscall(libc::SYS_futimesat as libc::c_long, AT_FDCWD as libc::c_long, c.as_ptr(), times_ptr);
                return errno(r as i32);
            }
            if nr == libc::SYS_setxattr || nr == libc::SYS_lsetxattr {
                let Some(name) = read_cstring(pid, args[1]) else { return libc::EACCES };
                let size = args[3] as usize;
                if size > 1_048_576 {
                    return libc::EINVAL;
                }
                let Some(value) = read_mem_vec(pid, args[2], size) else { return libc::EACCES };
                let (nc, c) = (CString::new(name).unwrap_or_default(), cstr(&paths[0]));
                return errno(if nr == libc::SYS_setxattr {
                    libc::setxattr(c.as_ptr(), nc.as_ptr(), value.as_ptr() as *const libc::c_void, value.len(), args[4] as i32)
                } else {
                    libc::lsetxattr(c.as_ptr(), nc.as_ptr(), value.as_ptr() as *const libc::c_void, value.len(), args[4] as i32)
                });
            }
            if nr == libc::SYS_removexattr || nr == libc::SYS_lremovexattr {
                let Some(name) = read_cstring(pid, args[1]) else { return libc::EACCES };
                let (nc, c) = (CString::new(name).unwrap_or_default(), cstr(&paths[0]));
                return errno(if nr == libc::SYS_removexattr {
                    libc::removexattr(c.as_ptr(), nc.as_ptr())
                } else {
                    libc::lremovexattr(c.as_ptr(), nc.as_ptr())
                });
            }
            if nr == libc::SYS_utimensat {
                let c = cstr(&paths[0]);
                let mut times = [libc::timespec { tv_sec: 0, tv_nsec: 0 }; 2];
                let times_ptr: *const libc::timespec = if args[2] == 0 {
                    std::ptr::null()
                } else {
                    let mut raw = [0u8; 32];
                    if read_mem(pid, args[2], &mut raw) {
                        times[0].tv_sec = i64::from_le_bytes(raw[0..8].try_into().unwrap());
                        times[0].tv_nsec = i64::from_le_bytes(raw[8..16].try_into().unwrap());
                        times[1].tv_sec = i64::from_le_bytes(raw[16..24].try_into().unwrap());
                        times[1].tv_nsec = i64::from_le_bytes(raw[24..32].try_into().unwrap());
                    }
                    times.as_ptr()
                };
                return errno(libc::utimensat(AT_FDCWD, c.as_ptr(), times_ptr, args[3] as i32));
            }
        }
        libc::ENOSYS
    }

    pub(crate) fn own_port(&self, port: u16) -> bool {
        if self.bind_ports.lock().unwrap().contains(&port) {
            return true;
        }
        if self.shared.listening_ports.lock().unwrap().contains(&port) {
            return true;
        }
        // Ephemeral binds (requested port 0) are invisible to the two sets
        // above: ask the kernel whose socket listens on this port.
        self.job_listening_on(port)
    }

    fn job_listening_on(&self, port: u16) -> bool {
        let mut inodes: Vec<String> = Vec::new();
        for table in ["/proc/net/tcp", "/proc/net/tcp6"] {
            let Ok(content) = std::fs::read_to_string(table) else { continue };
            for line in content.lines().skip(1) {
                let cols: Vec<&str> = line.split_whitespace().collect();
                if cols.len() < 10 || cols[3] != "0A" {
                    continue;
                }
                let Some(local) = cols[1].rsplit(':').next() else { continue };
                if u16::from_str_radix(local, 16).ok() == Some(port) {
                    inodes.push(cols[9].to_string());
                }
            }
        }
        if inodes.is_empty() {
            return false;
        }
        for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
            let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() else { continue };
            if pid != self.leader_pid
                && session_of(pid) != Some(self.leader_pid)
                && !self.shared.census_pids.lock().unwrap().iter().any(|(p, _)| *p == pid)
            {
                continue;
            }
            if let Ok(fds) = std::fs::read_dir(entry.path().join("fd")) {
                for fd in fds.flatten() {
                    if let Ok(link) = std::fs::read_link(fd.path()) {
                        let target = link.to_string_lossy();
                        if inodes.iter().any(|i| target == format!("socket:[{i}]")) {
                            return true;
                        }
                    }
                }
            }
        }
        false
    }

    /// Sockets to a well-known service the env proxies own (T4): direct
    /// connects there are refused in ask profile (programs get proxy paths
    /// via env), never silently continued.
    fn is_wellknown_service(&self, p: &Path) -> bool {
        let s = p.to_string_lossy();
        s.contains("/.gnupg/")
            || s.ends_with("/docker.sock")
            || s.ends_with("/podman.sock")
            || (s.starts_with("/run/user/") && (s.ends_with("/bus") || s.contains("/pipewire") || s.contains("/wayland-")))
    }

    /// Act on the child's OWN socket: grab a duplicate with pidfd_getfd
    /// (same open file description: options, O_NONBLOCK, bound port all
    /// preserved), connect/bind the duplicate with the judged bytes, close
    /// the duplicate, answer with that call's result (0 or -errno,
    /// EINPROGRESS included for non-blocking connects).
    fn perform_dial_dup(&self, job: &DialJob, pid: u32) -> (i64, i32) {
        let dup = match grab_fd(pid, job.child_fd) {
            Ok(d) => d,
            Err(_) => {
                self.state.record_denied(&job.kind, &job.place);
                return (0, -libc::EACCES);
            }
        };
        let r = unsafe {
            if job.bind {
                libc::bind(dup, job.raw.as_ptr() as *const libc::sockaddr, job.raw.len() as u32)
            } else {
                libc::connect(dup, job.raw.as_ptr() as *const libc::sockaddr, job.raw.len() as u32)
            }
        };
        let result = if r == 0 {
            if job.bind && job.bind_port != 0 {
                self.bind_ports.lock().unwrap().insert(job.bind_port);
            }
            (0, 0)
        } else {
            (0, -io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES))
        };
        // Record who dialled this job's bus proxy (the broker identifies its
        // caller by this socket's inode — see CallerInfo). The dup shares the
        // child's socket, so its inode is the child's socket inode.
        if !job.bind && r == 0 {
            if let Some(SockAddr::Unix(path)) = parse_sockaddr(&job.raw) {
                let is_bus = self.spec.tmp_dir.as_ref().map_or(false, |t| {
                    let pstr = String::from_utf8_lossy(&path).into_owned();
                    Path::new(&pstr) == t.join("svc").join("bus").as_path()
                });
                if is_bus {
                    let mut st: libc::stat = unsafe { std::mem::zeroed() };
                    if unsafe { libc::fstat(dup, &mut st) } == 0 {
                        if let Some(info) = caller_info(pid) {
                            self.dial_callers.lock().unwrap().insert(st.st_ino as u64, info);
                        }
                    }
                }
            }
        }
        unsafe { libc::close(dup) };
        result
    }

    /// Send a copied datagram (and copied SCM_RIGHTS, translated by
    /// grabbing each child fd) on a duplicate of the child's own socket.
    fn perform_udp_dup(&self, job: &UdpJob, pid: u32) -> (i64, i32) {
        let dup = match grab_fd(pid, job.child_fd) {
            Ok(d) => d,
            Err(_e) => {
                self.state.record_denied(&job.kind, &job.place);
                return (0, -libc::EACCES);
            }
        };
        // Translate passed fds; they are closed again after the send.
        let mut translated: Vec<i32> = Vec::new();
        let mut trans_ok = true;
        for f in &job.rights {
            match grab_fd(pid, *f) {
                Ok(g) => translated.push(g),
                Err(_) => {
                    trans_ok = false;
                    break;
                }
            }
        }
        let result: (i64, i32) = if !trans_ok {
            self.state.record_denied(&job.kind, &job.place);
            (0, -libc::EACCES)
        } else if job.use_sendmsg {
            unsafe {
                let mut iov = libc::iovec {
                    iov_base: job.payload.as_ptr() as *mut libc::c_void,
                    iov_len: job.payload.len(),
                };
                let mut msg: libc::msghdr = std::mem::zeroed();
                msg.msg_iov = &mut iov;
                msg.msg_iovlen = 1;
                if let Some(addr) = &job.addr {
                    msg.msg_name = addr.as_ptr() as *mut libc::c_void;
                    msg.msg_namelen = addr.len() as u32;
                }
                #[allow(unused_assignments)]
                let mut cbuf: Vec<u8> = Vec::new();
                if !translated.is_empty() {
                    cbuf = vec![0u8; libc::CMSG_SPACE((translated.len() * std::mem::size_of::<i32>()) as u32) as usize];
                    msg.msg_control = cbuf.as_mut_ptr() as *mut libc::c_void;
                    msg.msg_controllen = cbuf.len();
                    let cmsg = libc::CMSG_FIRSTHDR(&msg);
                    (*cmsg).cmsg_level = libc::SOL_SOCKET;
                    (*cmsg).cmsg_type = libc::SCM_RIGHTS;
                    (*cmsg).cmsg_len = libc::CMSG_LEN((translated.len() * std::mem::size_of::<i32>()) as u32) as usize;
                    let data_ptr = libc::CMSG_DATA(cmsg) as *mut i32;
                    std::ptr::copy_nonoverlapping(translated.as_ptr(), data_ptr, translated.len());
                }
                let n = libc::sendmsg(dup, &msg, job.flags);
                if n < 0 {
                    (0, -io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES))
                } else {
                    (n as i64, 0)
                }
            }
        } else {
            unsafe {
                let (addr_ptr, addr_len) = match &job.addr {
                    Some(a) => (a.as_ptr() as *const libc::sockaddr, a.len() as u32),
                    None => (std::ptr::null(), 0),
                };
                let n = libc::sendto(
                    dup,
                    job.payload.as_ptr() as *const libc::c_void,
                    job.payload.len(),
                    job.flags,
                    addr_ptr,
                    addr_len,
                );
                if n < 0 {
                    (0, -io::Error::last_os_error().raw_os_error().unwrap_or(libc::EACCES))
                } else {
                    (n as i64, 0)
                }
            }
        };
        unsafe {
            for f in &translated {
                libc::close(*f);
            }
            libc::close(dup);
        }
        result
    }

    fn dial_action(&self, child_fd: i32, raw: Vec<u8>, bind: bool, kind: &str, place: &str) -> Action {
        self.dial_action_port(child_fd, raw, bind, 0, kind, place)
    }

    fn dial_action_port(&self, child_fd: i32, raw: Vec<u8>, bind: bool, bind_port: u16, kind: &str, place: &str) -> Action {
        Action::DialDup(DialJob {
            child_fd,
            raw,
            bind,
            bind_port,
            kind: kind.to_string(),
            place: place.to_string(),
        })
    }

    fn judge_connect(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let args = req.data.args;
        let child_fd = args[0] as i32;
        let Some(raw) = read_mem_vec(pid, args[1], (args[2] as usize).min(256)) else {
            self.state.record_denied("other", "unreadable-address");
            return Action::Error(libc::EACCES);
        };
        let Some(addr) = parse_sockaddr(&raw) else {
            self.state.record_denied("other", "unreadable-address");
            return Action::Error(libc::EACCES);
        };
        let full = self.spec.profile == Profile::Full;
        match addr {
            SockAddr::Unix(path) => {
                if path.first() == Some(&0) {
                    let name = String::from_utf8_lossy(&path[1..]).into_owned();
                    let kind = if name.starts_with("/tmp/.X11-unix/X") { "window" } else { "other" };
                    if full {
                        return self.dial_action(child_fd, raw, false, kind, &name);
                    }
                    let d = self.ask(req.id, kind, &name, None, None, pid);
                    if d.allows() {
                        return self.dial_action(child_fd, raw, false, kind, &name);
                    }
                    self.state.record_denied(kind, &name);
                    return Action::Error(libc::EACCES);
                }
                let path_s = String::from_utf8_lossy(&path).into_owned();
                let p = Path::new(&path_s);
                let place = path_s.clone();
                if self.spec.tmp_dir.as_deref().map(|t| p.starts_with(t)).unwrap_or(false) || self.spec.is_project(p) {
                    return self.dial_action(child_fd, raw, false, "other", &place);
                }
                if self.is_wellknown_service(p) && !full {
                    self.state.record_denied("other", &place);
                    return Action::Error(libc::EACCES);
                }
                if full {
                    return self.dial_action(child_fd, raw, false, "other", &place);
                }
                let kind = if self.spec.is_sensitive(p) { "private" } else { "other" };
                let d = self.ask(req.id, kind, &place, Some(&place), None, pid);
                if d.allows() {
                    self.dial_action(child_fd, raw, false, kind, &place)
                } else {
                    self.state.record_denied(kind, &place);
                    Action::Error(libc::EACCES)
                }
            }
            SockAddr::Inet { ip, port, loopback } => {
                if loopback && (self.own_port(port) || (self.spec.gate_port != 0 && port == self.spec.gate_port)) {
                    return self.dial_action(child_fd, raw, false, "other", &ip);
                }
                if full && !self.spec.offline {
                    return self.dial_action(child_fd, raw, false, "website", &ip);
                }
                if loopback {
                    let place = format!("{ip}:{port}");
                    let d = self.ask(req.id, "other", &place, None, Some(&ip), pid);
                    if d.allows() {
                        return self.dial_action(child_fd, raw, false, "other", &place);
                    }
                    self.state.record_denied("other", &place);
                    return Action::Error(libc::EACCES);
                }
                if self.spec.offline {
                    self.state.record_denied("website", &ip);
                    return Action::Error(libc::EACCES);
                }
                let d = self.ask(req.id, "website", &ip, None, Some(&ip), pid);
                if !d.allows() {
                    self.state.record_denied("website", &ip);
                    return Action::Error(libc::EACCES);
                }
                self.dial_action(child_fd, raw, false, "website", &ip)
            }
            SockAddr::Other(family) => {
                if family == 16 {
                    // AF_NETLINK: getaddrinfo/getifaddrs need it; its address
                    // carries no target a swap could redirect to.
                    return Action::Continue;
                }
                let kind = if family == 31 { "device" } else { "other" };
                let place = format!("family:{family}");
                if full {
                    return self.dial_action(child_fd, raw, false, kind, &place);
                }
                let d = self.ask(req.id, kind, &place, None, None, pid);
                if d.allows() {
                    self.dial_action(child_fd, raw, false, kind, &place)
                } else {
                    self.state.record_denied(kind, &place);
                    Action::Error(libc::EACCES)
                }
            }
        }
    }

    fn judge_bind(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let args = req.data.args;
        let child_fd = args[0] as i32;
        let Some(raw) = read_mem_vec(pid, args[1], (args[2] as usize).min(256)) else {
            self.state.record_denied("other", "unreadable-address");
            return Action::Error(libc::EACCES);
        };
        let Some(addr) = parse_sockaddr(&raw) else {
            self.state.record_denied("other", "unreadable-address");
            return Action::Error(libc::EACCES);
        };
        let full = self.spec.profile == Profile::Full;
        match addr {
            SockAddr::Unix(path) => {
                if path.first() == Some(&0) {
                    let name = String::from_utf8_lossy(&path[1..]).into_owned();
                    if full {
                        return self.dial_action(child_fd, raw, true, "other", &name);
                    }
                    let d = self.ask(req.id, "other", &name, None, None, pid);
                    if d.allows() {
                        return self.dial_action(child_fd, raw, true, "other", &name);
                    }
                    self.state.record_denied("other", &name);
                    return Action::Error(libc::EACCES);
                }
                let path_s = String::from_utf8_lossy(&path).into_owned();
                let p = Path::new(&path_s);
                if self.spec.tmp_dir.as_deref().map(|t| p.starts_with(t)).unwrap_or(false) || self.spec.is_project(p) {
                    return self.dial_action(child_fd, raw, true, "other", &path_s);
                }
                if self.is_wellknown_service(p) && !full {
                    self.state.record_denied("other", &path_s);
                    return Action::Error(libc::EACCES);
                }
                if full {
                    return self.dial_action(child_fd, raw, true, "other", &path_s);
                }
                let kind = if self.spec.is_sensitive(p) { "private" } else { "other" };
                let d = self.ask(req.id, kind, &path_s, Some(&path_s), None, pid);
                if d.allows() {
                    self.dial_action(child_fd, raw, true, kind, &path_s)
                } else {
                    self.state.record_denied(kind, &path_s);
                    Action::Error(libc::EACCES)
                }
            }
            SockAddr::Inet { ip, port, loopback } => {
                if loopback {
                    return self.dial_action_port(child_fd, raw, true, port, "other", &ip);
                }
                let place = format!("bind:{ip}:{port}");
                if full {
                    return self.dial_action_port(child_fd, raw, true, port, "other", &place);
                }
                let d = self.ask(req.id, "other", &place, None, Some(&ip), pid);
                if d.allows() {
                    self.dial_action_port(child_fd, raw, true, port, "other", &place)
                } else {
                    self.state.record_denied("other", &place);
                    Action::Error(libc::EACCES)
                }
            }
            SockAddr::Other(family) => {
                if family == 16 {
                    return Action::Continue;
                }
                let kind = if family == 31 { "device" } else { "other" };
                let place = format!("family:{family}");
                if full {
                    return self.dial_action(child_fd, raw, true, kind, &place);
                }
                let d = self.ask(req.id, kind, &place, None, None, pid);
                if d.allows() {
                    self.dial_action(child_fd, raw, true, kind, &place)
                } else {
                    self.state.record_denied(kind, &place);
                    Action::Error(libc::EACCES)
                }
            }
        }
    }

    fn judge_udp(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let args = req.data.args;
        let child_fd = args[0] as i32;
        let is_sendto = req.data.nr as i64 == libc::SYS_sendto;
        // Address bytes and control data are copied first, at judge time.
        let mut rights: Vec<i32> = Vec::new();
        let addr_raw: Option<Vec<u8>> = if is_sendto {
            let addr_ptr = args[4];
            let addr_len = args[5] as u32;
            if addr_ptr == 0 || addr_len == 0 {
                None
            } else {
                match read_mem_vec(pid, addr_ptr, (addr_len as usize).min(256)) {
                    Some(a) => Some(a),
                    None => {
                        self.state.record_denied("other", "unreadable-address");
                        return Action::Error(libc::EACCES);
                    }
                }
            }
        } else {
            // sendmsg: msghdr is args[1] (args[2] is the flags word).
            let mut hdr = [0u8; 56];
            if !read_mem(pid, args[1], &mut hdr) {
                self.state.record_denied("other", "unreadable-address");
                return Action::Error(libc::EACCES);
            }
            let name_ptr = u64::from_le_bytes(hdr[0..8].try_into().unwrap());
            let name_len = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
            let addr = if name_ptr == 0 || name_len == 0 {
                None
            } else {
                match read_mem_vec(pid, name_ptr, (name_len as usize).min(256)) {
                    Some(a) => Some(a),
                    None => {
                        self.state.record_denied("other", "unreadable-address");
                        return Action::Error(libc::EACCES);
                    }
                }
            };
            // Control data: copy and parse now. SCM_RIGHTS fds are translated
            // at perform time; any other control type is refused EPERM.
            let control_ptr = u64::from_le_bytes(hdr[32..40].try_into().unwrap());
            let control_len = usize::from_le_bytes(hdr[40..48].try_into().unwrap());
            if control_len > 0 {
                if control_len > 8192 {
                    self.state.record_denied("other", "control-data");
                    return Action::Error(libc::EPERM);
                }
                let Some(cbytes) = read_mem_vec(pid, control_ptr, control_len) else {
                    self.state.record_denied("other", "control-data");
                    return Action::Error(libc::EPERM);
                };
                let mut off = 0usize;
                let mut bad_control = false;
                while off + 16 <= cbytes.len() {
                    // cmsghdr layout: len (size_t) first, then level, then type.
                    let clen = usize::from_le_bytes(cbytes[off..off + 8].try_into().unwrap());
                    let level = i32::from_le_bytes(cbytes[off + 8..off + 12].try_into().unwrap());
                    let ctype = i32::from_le_bytes(cbytes[off + 12..off + 16].try_into().unwrap());
                    if clen < 16 || off + clen > cbytes.len() {
                        bad_control = true;
                        break;
                    }
                    if level == libc::SOL_SOCKET && ctype == libc::SCM_RIGHTS {
                        let n = (clen - 16) / std::mem::size_of::<i32>();
                        for i in 0..n {
                            let at = off + 16 + i * 4;
                            rights.push(i32::from_le_bytes(cbytes[at..at + 4].try_into().unwrap()));
                        }
                    } else if level == libc::SOL_SOCKET && ctype == libc::SCM_CREDENTIALS {
                        // GIO/godbus D-Bus clients attach their credentials to
                        // the first send on every connection. Credentials are
                        // not rights: a continued send keeps the child's own
                        // (kernel-validated), a supervisor-performed send
                        // simply goes without them — identification happens
                        // by socket inode, never by ancillary claims.
                    } else {
                        bad_control = true;
                        break;
                    }
                    off += (clen + 7) & !7;
                }
                if bad_control {
                    self.state.record_denied("other", "control-data");
                    return Action::Error(libc::EPERM);
                }
            }
            addr
        };
        // A plain send on a connected socket has nothing to judge: its
        // destination was judged at connect time, there is no control
        // data, and the kernel re-reading the payload is no risk. Let it
        // run (no supervisor round trip, no size cap).
        if addr_raw.is_none() && rights.is_empty() {
            return Action::Continue;
        }
        // Payload copied at judge time (never re-read by the kernel).
        let payload: Vec<u8> = if is_sendto {
            let plen = args[2] as usize;
            if plen > 1_048_576 {
                return Action::Error(libc::EMSGSIZE);
            }
            match read_mem_vec(pid, args[1], plen) {
                Some(p) => p,
                None => {
                    self.state.record_denied("other", "unreadable-payload");
                    return Action::Error(libc::EACCES);
                }
            }
        } else {
            let mut hdr = [0u8; 56];
            if !read_mem(pid, args[1], &mut hdr) {
                self.state.record_denied("other", "unreadable-payload");
                return Action::Error(libc::EACCES);
            }
            let iov_ptr = u64::from_le_bytes(hdr[16..24].try_into().unwrap());
            let iov_len = usize::from_le_bytes(hdr[24..32].try_into().unwrap()).min(1024);
            let mut total: Vec<u8> = Vec::new();
            let mut failure: Option<i32> = None;
            for i in 0..iov_len {
                let mut iov = [0u8; 16];
                if !read_mem(pid, iov_ptr + (i as u64) * 16, &mut iov) {
                    failure = Some(libc::EACCES);
                    break;
                }
                let base = u64::from_le_bytes(iov[0..8].try_into().unwrap());
                let len = usize::from_le_bytes(iov[8..16].try_into().unwrap());
                if total.len() + len > 1_048_576 {
                    failure = Some(libc::EMSGSIZE);
                    break;
                }
                match read_mem_vec(pid, base, len) {
                    Some(chunk) => total.extend_from_slice(&chunk),
                    None => {
                        failure = Some(libc::EACCES);
                        break;
                    }
                }
            }
            match failure {
                None => total,
                Some(libc::EMSGSIZE) => return Action::Error(libc::EMSGSIZE),
                Some(_) => {
                    self.state.record_denied("other", "unreadable-payload");
                    return Action::Error(libc::EACCES);
                }
            }
        };
        let flags = if is_sendto { args[3] as i32 } else { args[2] as i32 };
        let Some(raw) = addr_raw else {
            // Connected socket carrying control data: destination was judged
            // at connect, but the supervisor performs the send (and the fd
            // translation) itself — Landlock refuses the child's own
            // fd-passing sendmsg outright, and the kernel must not re-read
            // the control buffer from the child's memory.
            return Action::UdpDup(UdpJob {
                child_fd,
                payload,
                addr: None,
                flags,
                use_sendmsg: !is_sendto,
                rights,
                kind: "other".to_string(),
                place: "connected".to_string(),
            });
        };
        let Some(addr) = parse_sockaddr(&raw) else {
            self.state.record_denied("other", "unreadable-address");
            return Action::Error(libc::EACCES);
        };
        let make_job = |kind: &str, place: &str| -> Action {
            Action::UdpDup(UdpJob {
                child_fd,
                payload: payload.clone(),
                addr: Some(raw.clone()),
                flags,
                use_sendmsg: !is_sendto,
                rights: rights.clone(),
                kind: kind.to_string(),
                place: place.to_string(),
            })
        };
        match addr {
            SockAddr::Inet { ip, port, loopback } => {
                let resolver = port == 53 && (ip == "127.0.0.53" || ip == "127.0.0.1");
                if loopback && (self.own_port(port) || resolver) {
                    return make_job("other", &ip);
                }
                if self.spec.profile == Profile::Full && !self.spec.offline {
                    return make_job("website", &ip);
                }
                if !loopback && self.spec.offline {
                    self.state.record_denied("website", &ip);
                    return Action::Error(libc::EACCES);
                }
                let place = format!("{ip}:{port}");
                let kind = if loopback { "other" } else { "website" };
                let d = self.ask(req.id, kind, &place, None, Some(&ip), pid);
                if d.allows() {
                    make_job(kind, &place)
                } else {
                    self.state.record_denied(kind, &place);
                    Action::Error(libc::EACCES)
                }
            }
            SockAddr::Unix(path) => {
                let path_s = String::from_utf8_lossy(&path).into_owned();
                let p = Path::new(&path_s);
                if self.spec.tmp_dir.as_deref().map(|t| p.starts_with(t)).unwrap_or(false) || self.spec.is_project(p) {
                    return make_job("other", &path_s);
                }
                if self.spec.profile == Profile::Full {
                    return make_job("other", &path_s);
                }
                let d = self.ask(req.id, "other", &path_s, Some(&path_s), None, pid);
                if d.allows() {
                    make_job("other", &path_s)
                } else {
                    self.state.record_denied("other", &path_s);
                    Action::Error(libc::EACCES)
                }
            }
            SockAddr::Other(family) => {
                if family == 16 {
                    return Action::Continue;
                }
                let kind = if family == 31 { "device" } else { "other" };
                let place = format!("family:{family}");
                if self.spec.profile == Profile::Full {
                    return make_job(kind, &place);
                }
                let d = self.ask(req.id, kind, &place, None, None, pid);
                if d.allows() {
                    make_job(kind, &place)
                } else {
                    self.state.record_denied(kind, &place);
                    Action::Error(libc::EACCES)
                }
            }
        }
    }

    fn judge_exec(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let args = req.data.args;
        let (dirfd, path_ptr, flags) = if req.data.nr as i64 == libc::SYS_execveat {
            (args[0] as i32, args[1], args[3] as i32)
        } else {
            (AT_FDCWD, args[0], 0)
        };
        if self.spec.profile == Profile::Full {
            return Action::Continue;
        }
        const AT_EMPTY_PATH: i32 = 0x1000;
        let resolved = if flags & AT_EMPTY_PATH != 0 {
            std::fs::read_link(format!("/proc/{pid}/exe"))
                .map(|p| canon(&p))
                .unwrap_or_else(|_| PathBuf::from("/"))
        } else {
            let Some(path_str) = read_cstring(pid, path_ptr) else {
                return Action::Continue;
            };
            let r = resolve_path(pid, dirfd, &path_str);
            std::fs::canonicalize(&r).unwrap_or(r)
        };
        if self.spec.free_exec(&resolved) {
            return Action::Continue;
        }
        let (kind, place) = if self.spec.is_sensitive(&resolved) {
            ("private", resolved.to_string_lossy().into_owned())
        } else {
            ("run", resolved.to_string_lossy().into_owned())
        };
        let d = self.ask(req.id, kind, &place, Some(&place), None, pid);
        if d.allows() {
            Action::Continue
        } else {
            self.state.record_denied(kind, &place);
            Action::Error(libc::EACCES)
        }
    }

    fn judge_kill(&self, req: &libc::seccomp_notif) -> Action {
        let pid = req.pid;
        let target = req.data.args[0] as i32;
        let protected = |p: i64| -> bool {
            p == 1 || p == std::process::id() as i64 || p == *self.harness_pid.lock().unwrap()
        };
        if target == 0 {
            return Action::Continue;
        }
        if protected(target as i64) {
            self.state.record_denied("other", &format!("kill:{target}"));
            return Action::Error(libc::EPERM);
        }
        if target > 0 {
            let t = target as u32;
            let in_job = t == self.leader_pid
                || self.shared.census_pids.lock().unwrap().iter().any(|(p, _)| *p == t)
                || session_of(t) == Some(self.leader_pid);
            if in_job {
                return Action::Continue;
            }
        }
        if self.spec.profile == Profile::Full {
            return Action::Continue;
        }
        let place = format!("kill:{target}");
        let d = self.ask(req.id, "other", &place, None, None, pid);
        if d.allows() {
            Action::Continue
        } else {
            self.state.record_denied("other", &place);
            Action::Error(libc::EACCES)
        }
    }

    fn judge(&self, req: &libc::seccomp_notif) -> Action {
        let nr = req.data.nr;
        if nr as i64 == libc::SYS_connect {
            self.judge_connect(req)
        } else if nr as i64 == libc::SYS_bind {
            self.judge_bind(req)
        } else if nr as i64 == libc::SYS_sendto || nr as i64 == libc::SYS_sendmsg {
            self.judge_udp(req)
        } else if nr as i64 == libc::SYS_execve || nr as i64 == libc::SYS_execveat {
            self.judge_exec(req)
        } else if nr as i64 == libc::SYS_kill || nr as i64 == libc::SYS_tkill || nr as i64 == libc::SYS_tgkill {
            self.judge_kill(req)
        } else if nr as i64 == libc::SYS_open || nr as i64 == libc::SYS_openat || nr as i64 == libc::SYS_openat2 || nr as i64 == libc::SYS_creat {
            self.judge_open(req)
        } else {
            self.judge_mutation(req)
        }
    }
}

fn notif_valid(listener: RawFd, id: u64) -> bool {
    let mut id = id;
    unsafe { libc::ioctl(listener, libc::SECCOMP_IOCTL_NOTIF_ID_VALID, &mut id as *mut u64) == 0 }
}

fn respond(listener: RawFd, id: u64, val: i64, error: i32, flags: u32) {
    let resp = libc::seccomp_notif_resp {
        id,
        val,
        error,
        flags,
    };
    unsafe {
        let _ = libc::ioctl(listener, libc::SECCOMP_IOCTL_NOTIF_SEND, &resp as *const libc::seccomp_notif_resp);
    }
}

enum PerformItem {
    Dial(DialJob),
    Udp(UdpJob),
}

/// Runs one judged connect/bind/send on its own short-lived thread. The
/// number of calls in flight can never exceed the child's blocked threads,
/// so this is naturally bounded — and one hanging connect (unanswered
/// host, minutes of SYN retries) can never starve another judged call.
fn spawn_perform(sup: Arc<Supervisor>, listener: RawFd, id: u64, pid: u32, item: PerformItem) {
    let wfd = unsafe { libc::dup(listener) };
    if wfd < 0 {
        if notif_valid(listener, id) {
            respond(listener, id, 0, -libc::EACCES, 0);
        }
        return;
    }
    let spawned = std::thread::Builder::new()
        .name("box-perform".to_string())
        .spawn(move || {
            let (val, error) = match item {
                PerformItem::Dial(job) => sup.perform_dial_dup(&job, pid),
                PerformItem::Udp(job) => sup.perform_udp_dup(&job, pid),
            };
            if notif_valid(wfd, id) {
                respond(wfd, id, val, error, 0);
            }
            unsafe { libc::close(wfd) };
        });
    if spawned.is_err() {
        unsafe { libc::close(wfd) };
        if notif_valid(listener, id) {
            respond(listener, id, 0, -libc::EACCES, 0);
        }
    }
}

pub fn supervise_loop(listener: RawFd, sup: Arc<Supervisor>) {
    loop {
        let mut pfd = libc::pollfd {
            fd: listener,
            events: libc::POLLIN,
            revents: 0,
        };
        let pr = unsafe { libc::poll(&mut pfd, 1, 500) };
        let exited = sup.shared.exited.lock().unwrap().is_some();
        if pr <= 0 {
            if exited {
                break;
            }
            continue;
        }
        if pfd.revents & libc::POLLIN == 0 {
            if exited {
                break;
            }
            continue;
        }
        let mut req: libc::seccomp_notif = unsafe { std::mem::zeroed() };
        let r = unsafe { libc::ioctl(listener, libc::SECCOMP_IOCTL_NOTIF_RECV, &mut req as *mut libc::seccomp_notif) };
        if r != 0 {
            if sup.shared.exited.lock().unwrap().is_some() {
                break;
            }
            continue;
        }
        if !notif_valid(listener, req.id) {
            continue;
        }
        match sup.judge(&req) {
            Action::Continue => {
                if notif_valid(listener, req.id) {
                    respond(listener, req.id, 0, 0, libc::SECCOMP_USER_NOTIF_FLAG_CONTINUE as u32);
                }
            }
            Action::Error(errno) => {
                if notif_valid(listener, req.id) {
                    respond(listener, req.id, 0, -errno, 0);
                }
            }
            Action::AddFd(fd, cloexec) => {
                let mut add = libc::seccomp_notif_addfd {
                    id: req.id,
                    flags: libc::SECCOMP_ADDFD_FLAG_SEND as u32,
                    srcfd: fd as u32,
                    newfd: 0,
                    newfd_flags: if cloexec { libc::O_CLOEXEC as u32 } else { 0 },
                };
                let r = unsafe { libc::ioctl(listener, libc::SECCOMP_IOCTL_NOTIF_ADDFD, &mut add as *mut libc::seccomp_notif_addfd) };
                unsafe { libc::close(fd) };
                if r < 0 && notif_valid(listener, req.id) {
                    respond(listener, req.id, 0, -libc::EACCES, 0);
                }
            }
            Action::Done(errno) => {
                if notif_valid(listener, req.id) {
                    respond(listener, req.id, 0, -errno, 0);
                }
            }
            Action::DialDup(job) => {
                spawn_perform(Arc::clone(&sup), listener, req.id, req.pid, PerformItem::Dial(job));
            }
            Action::UdpDup(job) => {
                spawn_perform(Arc::clone(&sup), listener, req.id, req.pid, PerformItem::Udp(job));
            }
        }
    }
    unsafe { libc::close(listener) };
}
