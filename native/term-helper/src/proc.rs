//! Platform process operations: Linux cgroups (one per job) with a `/proc`
//! census fallback, CPU priority, and the Windows Job Object equivalents.
//! Design section 8: polite signal to the group, grace, then `cgroup.kill`
//! (or the census SIGKILL union where cgroups are unavailable).

use std::path::PathBuf;
#[cfg(target_os = "linux")]
use std::path::Path;
#[cfg(target_os = "linux")]
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(any(target_os = "linux", windows))]
use std::sync::Arc;

#[cfg(unix)]
extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
    fn setpriority(which: i32, who: u32, prio: i32) -> i32;
    fn prctl(option: i32, arg2: usize) -> i32;
}

#[cfg(unix)]
const SIGTERM: i32 = 15;
#[cfg(unix)]
const SIGKILL: i32 = 9;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinuxMode {
    Cgroup,
    Census,
}

/// Environment switch forcing census mode (tests; harmless in production).
pub const FORCE_CENSUS_ENV: &str = "RUNMYAI_TERM_HELPER_FORCE_CENSUS";

#[derive(Debug)]
pub struct Platform {
    #[cfg(target_os = "linux")]
    pub mode: LinuxMode,
    /// This helper's own cgroup (absolute /sys/fs path), cgroup mode only.
    #[cfg(target_os = "linux")]
    own_cgroup: Option<PathBuf>,
    /// Controllers successfully enabled on the parent cgroup at startup
    /// (cgroup mode): job cgroups only get e.g. `memory.oom.group` when
    /// the parent's `cgroup.subtree_control` enables `memory` first.
    #[cfg(target_os = "linux")]
    controllers: Vec<String>,
}

impl Platform {
    pub fn new() -> Platform {
        #[cfg(target_os = "linux")]
        {
            let forced = std::env::var(FORCE_CENSUS_ENV).is_ok();
            let (mode, own) = probe_linux_mode(forced);
            let controllers = match (mode, &own) {
                (LinuxMode::Cgroup, Some(own)) => enter_leaf_and_enable_controllers(own),
                _ => Vec::new(),
            };
            // Census mode (no cgroup of our own): the helper is the jobs' subreaper, so a program that detaches from
            // a job (`nohup ... &`, a daemon) is re-parented to the helper instead of init and can still be found and
            // stopped (stop_everything). Its exit is collected by init once the helper ends.
            if mode == LinuxMode::Census {
                // SAFETY: plain prctl(PR_SET_CHILD_SUBREAPER, 1).
                unsafe {
                    prctl(36 /* PR_SET_CHILD_SUBREAPER */, 1);
                }
            }
            Platform {
                mode,
                own_cgroup: own,
                controllers,
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            Platform {}
        }
    }

    /// Controllers enabled for job cgroups (Linux only; reported in hello).
    pub fn controllers(&self) -> Option<Vec<String>> {
        #[cfg(target_os = "linux")]
        {
            Some(self.controllers.clone())
        }
        #[cfg(not(target_os = "linux"))]
        {
            None
        }
    }

    /// "cgroup" | "census" on Linux, None elsewhere (hello reply field).
    pub fn mode_str(&self) -> Option<&'static str> {
        #[cfg(target_os = "linux")]
        {
            Some(match self.mode {
                LinuxMode::Cgroup => "cgroup",
                LinuxMode::Census => "census",
            })
        }
        #[cfg(not(target_os = "linux"))]
        {
            None
        }
    }

    /// Prepare a job's containment before spawn. In cgroup mode this creates
    /// the job cgroup and returns the `cgroup.procs` file the leader must be
    /// moved into from the pre-exec hook; otherwise None.
    pub fn prepare_spawn(&self, job_id: &str) -> Option<PathBuf> {
        #[cfg(target_os = "linux")]
        {
            if self.mode != LinuxMode::Cgroup {
                return None;
            }
            let own = self.own_cgroup.as_ref()?;
            let dir = own.join(format!("job-{}", sanitize(job_id)));
            std::fs::create_dir_all(&dir).ok()?;
            // If a job eats all memory, the system memory guard picks this
            // group, not the app (design section 1.4). Best effort.
            let _ = std::fs::write(dir.join("memory.oom.group"), "1");
            Some(dir.join("cgroup.procs"))
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = job_id;
            None
        }
    }

    /// The cgroup path for a job, derived the same way as prepare_spawn.
    pub fn cgroup_path_for(&self, job_id: &str) -> Option<PathBuf> {
        #[cfg(target_os = "linux")]
        {
            if self.mode != LinuxMode::Cgroup {
                return None;
            }
            self.own_cgroup.as_ref().map(|own| own.join(format!("job-{}", sanitize(job_id))))
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = job_id;
            None
        }
    }

    /// Member pids of a job (detectors + stopping).
    pub fn members(&self, job: &crate::jobs::Job) -> Vec<u32> {
        #[cfg(target_os = "linux")]
        {
            match self.mode {
                LinuxMode::Cgroup => match &job.cgroup_path {
                    Some(dir) => read_pid_list(&dir.join("cgroup.procs")),
                    None => vec![],
                },
                LinuxMode::Census => session_members(job.session_id),
            }
        }
        #[cfg(windows)]
        {
            job.job_object.as_ref().map(JobObject::pids).unwrap_or_default()
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            let _ = job;
            vec![]
        }
    }

    /// Whether anything of this job is still alive (stop-sequence done test):
    /// cgroup members, or census targets (session ∪ recorded descendants)
    /// still matching their start times.
    pub fn any_alive(&self, job: &crate::jobs::Job) -> bool {
        #[cfg(target_os = "linux")]
        {
            match self.mode {
                LinuxMode::Cgroup => !self.members(job).is_empty(),
                LinuxMode::Census => census_targets(job)
                    .iter()
                    .any(|(pid, start)| *start != 0 && crate::jobs::read_start_time(*pid) == *start),
            }
        }
        #[cfg(windows)]
        {
            !self.members(job).is_empty()
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            let _ = job;
            false
        }
    }

    /// Polite stop first step: SIGTERM to the job's process group (Linux);
    /// on Windows the caller writes Ctrl-C to the PTY instead (jobs.rs).
    pub fn polite_stop(&self, job: &crate::jobs::Job) {
        #[cfg(unix)]
        {
            let pgid = job.session_id as i32;
            let rc = unsafe { kill(-pgid, SIGTERM) };
            if rc != 0 {
                unsafe {
                    kill(job.pid as i32, SIGTERM);
                }
            }
        }
        #[cfg(not(unix))]
        {
            let _ = job;
        }
    }

    /// Force stop: cgroup.kill (all members), census SIGKILL union
    /// (fallback), or TerminateJobObject (Windows).
    pub fn force_stop(&self, job: &crate::jobs::Job) {
        #[cfg(target_os = "linux")]
        {
            match self.mode {
                LinuxMode::Cgroup => {
                    if let Some(dir) = &job.cgroup_path {
                        let _ = std::fs::write(dir.join("cgroup.kill"), "1");
                    }
                }
                LinuxMode::Census => {
                    for (pid, start) in census_targets(job) {
                        if crate::jobs::read_start_time(pid) == start && start != 0 {
                            unsafe {
                                kill(pid as i32, SIGKILL);
                            }
                        }
                    }
                }
            }
        }
        #[cfg(windows)]
        {
            if let Some(object) = &job.job_object {
                object.terminate();
            }
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            let _ = job;
        }
    }

    /// The helper is going away (the app closed or died): every program any of its jobs started ends now,
    /// running jobs and what ended jobs left behind alike (a server started with `&` / `nohup`, a daemon that
    /// detached itself), so nothing the AI started outlives the app. cgroup mode: every job cgroup under this
    /// helper's base is killed whole; census mode: each job's recorded processes; Windows: the job objects close
    /// with the helper (KILL_ON_JOB_CLOSE).
    pub fn stop_everything(&self, jobs: &[Arc<crate::jobs::Job>]) {
        #[cfg(target_os = "linux")]
        if let (LinuxMode::Cgroup, Some(base)) = (self.mode, &self.own_cgroup) {
            if let Ok(entries) = std::fs::read_dir(base) {
                for entry in entries.flatten() {
                    // (the helper's own leaf is left: the helper is ending by itself)
                    if entry.file_name() != "helper" && entry.path().join("cgroup.kill").exists() {
                        let _ = std::fs::write(entry.path().join("cgroup.kill"), "1");
                    }
                }
            }
        }
        for job in jobs {
            self.force_stop(job);
        }
        // Census mode: programs re-parented to the helper (it is their subreaper) that are not a job's own process,
        // and everything below them.
        #[cfg(target_os = "linux")]
        if self.mode == LinuxMode::Census {
            let leaders: std::collections::HashSet<u32> = jobs.iter().map(|j| j.pid).collect();
            for pid in adopted_trees(std::process::id(), &leaders) {
                // SAFETY: plain kill(2).
                unsafe {
                    kill(pid as i32, SIGKILL);
                }
            }
        }
    }

    /// After-exit cleanup: remove the job cgroup when empty (best effort). (A Windows Job Object stays open: closing
    /// it would end what the job left running, e.g. a server started with `&`.)
    pub fn cleanup(&self, job: &crate::jobs::Job) {
        #[cfg(target_os = "linux")]
        {
            if self.mode == LinuxMode::Cgroup {
                if let Some(dir) = &job.cgroup_path {
                    for _ in 0..20 {
                        if std::fs::remove_dir(dir).is_ok() {
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(50));
                    }
                }
            }
        }
        let _ = job;
    }

    /// CPU usage of the whole job in microseconds (quiet detector).
    /// None when unavailable.
    pub fn cpu_usage_us(&self, job: &crate::jobs::Job) -> Option<u64> {
        #[cfg(target_os = "linux")]
        {
            match self.mode {
                LinuxMode::Cgroup => {
                    let dir = job.cgroup_path.as_ref()?;
                    let stat = std::fs::read_to_string(dir.join("cpu.stat")).ok()?;
                    for line in stat.lines() {
                        if let Some(rest) = line.strip_prefix("usage_usec ") {
                            return rest.trim().parse().ok();
                        }
                    }
                    None
                }
                LinuxMode::Census => {
                    // USER_HZ is 100 on the Linux architectures we ship for.
                    let mut ticks: u64 = 0;
                    for pid in session_members(job.session_id) {
                        if let Some((utime, stime)) = proc_cpu_ticks(pid) {
                            ticks += utime + stime;
                        }
                    }
                    Some(ticks * 10_000)
                }
            }
        }
        #[cfg(windows)]
        {
            job.job_object.as_ref()?.use_so_far().map(|(cpu_us, _)| cpu_us)
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            let _ = job;
            None
        }
    }

    /// Bytes the job's living programs have read from and written to disk so far (quiet detector).
    /// None when unavailable. It drops when one of them ends: only its rises say something.
    pub fn disk_bytes(&self, job: &crate::jobs::Job) -> Option<u64> {
        #[cfg(target_os = "linux")]
        {
            let mut total = None;
            for pid in self.members(job) {
                let Ok(io) = std::fs::read_to_string(format!("/proc/{pid}/io")) else { continue };
                for line in io.lines() {
                    let bytes = line.strip_prefix("read_bytes: ").or_else(|| line.strip_prefix("write_bytes: "));
                    if let Some(n) = bytes.and_then(|b| b.trim().parse::<u64>().ok()) {
                        total = Some(total.unwrap_or(0) + n);
                    }
                }
            }
            total
        }
        #[cfg(windows)]
        {
            job.job_object.as_ref()?.use_so_far().map(|(_, bytes)| bytes)
        }
        #[cfg(not(any(target_os = "linux", windows)))]
        {
            let _ = job;
            None
        }
    }

    /// Lower CPU priority for a fresh job leader (design section 9).
    /// Best effort: a job must never fail to start over priority.
    pub fn apply_priority(&self, pid: u32) {
        #[cfg(target_os = "linux")]
        {
            unsafe {
                setpriority(0 /* PRIO_PROCESS */, pid, 10);
            }
            // Autogroup: with CONFIG_SCHED_AUTOGROUP the nice value lives on
            // the group (the child's session), not the task.
            let _ = std::fs::write(format!("/proc/{pid}/autogroup/nice"), "19");
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = pid;
        }
    }
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn sanitize(job_id: &str) -> String {
    job_id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
        .collect()
}

/// Startup probe (design section 8): cgroup mode only when cgroup v2 is
/// unified and a probe child cgroup can actually be created and used.
#[cfg(target_os = "linux")]
pub fn probe_linux_mode(force_census: bool) -> (LinuxMode, Option<PathBuf>) {
    if force_census {
        return (LinuxMode::Census, None);
    }
    let root = Path::new("/sys/fs/cgroup");
    if !root.join("cgroup.controllers").exists() {
        return (LinuxMode::Census, None);
    }
    let Some(own) = own_cgroup_path(root) else {
        return (LinuxMode::Census, None);
    };
    let probe = own.join(format!("runmyai-probe-{}", std::process::id()));
    let ok = (|| -> bool {
        if std::fs::create_dir(&probe).is_err() {
            return false;
        }
        let moved_self_in = std::fs::write(probe.join("cgroup.procs"), format!("{}\n", std::process::id())).is_ok();
        let kill_writable = probe.join("cgroup.kill").exists()
            && std::fs::OpenOptions::new().write(true).open(probe.join("cgroup.kill")).is_ok();
        // Move back out before removing the probe dir (a cgroup with members
        // cannot be removed).
        let _ = std::fs::write(own.join("cgroup.procs"), format!("{}\n", std::process::id()));
        let _ = std::fs::remove_dir(&probe);
        moved_self_in && kill_writable
    })();
    if ok {
        // Per-helper base folder: job cgroups live under
        // helper-<pid>, never directly under the shared parent, so
        // two helpers running the same job id cannot remove each
        // other's folders mid-spawn. The helper process itself sits
        // in the base's `helper` leaf (see enter_leaf…), keeping the
        // base free of internal processes for controller enabling.
        let base = own.join(format!("helper-{}", std::process::id()));
        if std::fs::create_dir_all(&base).is_err() {
            return (LinuxMode::Census, None);
        }
        (LinuxMode::Cgroup, Some(base))
    } else {
        (LinuxMode::Census, None)
    }
}

/// Move this process into a leaf child cgroup (`<own>/helper`), then enable
/// the controllers job cgroups need on the parent's `cgroup.subtree_control`.
///
/// cgroup v2 forbids enabling controllers on a cgroup that has processes in
/// it (the no-internal-process rule), and a controller only exists in a
/// child cgroup (e.g. `memory.oom.group`, `cgroup.kill` accounting,
/// `cpu.stat`) when the parent enabled it here first. Best effort per
/// controller; returns the ones that verified by readback.
#[cfg(target_os = "linux")]
fn enter_leaf_and_enable_controllers(own: &Path) -> Vec<String> {
    let leaf = own.join("helper");
    if std::fs::create_dir_all(&leaf).is_err() {
        return Vec::new();
    }
    let me = format!("{}\n", std::process::id());
    if std::fs::write(leaf.join("cgroup.procs"), &me).is_err() {
        return Vec::new();
    }
    // Controllers must be enabled on the parent first (here: the
    // shared ancestor of the per-helper base, then the base itself)
    // before they exist in the job cgroups below.
    let enable_on = |dir: &Path, controller: &str| -> bool {
        if std::fs::write(dir.join("cgroup.subtree_control"), format!("+{controller}")).is_ok() {
            let readback = std::fs::read_to_string(dir.join("cgroup.subtree_control")).unwrap_or_default();
            return readback.split_whitespace().any(|t| t == controller);
        }
        false
    };
    if let Some(parent) = own.parent() {
        for controller in ["memory", "pids", "cpu"] {
            let _ = enable_on(parent, controller);
        }
    }
    let mut enabled = Vec::new();
    for controller in ["memory", "pids", "cpu"] {
        if enable_on(own, controller) {
            enabled.push(controller.to_string());
        }
    }
    enabled
}

#[cfg(target_os = "linux")]
fn own_cgroup_path(root: &Path) -> Option<PathBuf> {
    let text = std::fs::read_to_string("/proc/self/cgroup").ok()?;
    for line in text.lines() {
        // Unified v2 line: "0::<path>"
        if let Some(path) = line.strip_prefix("0::") {
            return Some(root.join(path.trim_start_matches('/')));
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn read_pid_list(path: &Path) -> Vec<u32> {
    match std::fs::read_to_string(path) {
        Ok(text) => text
            .lines()
            .filter_map(|l| l.trim().parse::<u32>().ok())
            .collect(),
        Err(_) => vec![],
    }
}

/// One /proc/<pid>/stat line, split after the parenthesised comm.
#[cfg(target_os = "linux")]
fn proc_stat_fields(pid: u32) -> Option<Vec<String>> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let close = stat.rfind(')')?;
    // fields after comm start at field 3 (state): index 0 = field 3.
    Some(stat[close + 2..].split(' ').map(|s| s.to_string()).collect())
}

#[cfg(target_os = "linux")]
pub fn proc_cpu_ticks(pid: u32) -> Option<(u64, u64)> {
    let f = proc_stat_fields(pid)?;
    // utime field 14 -> index 11, stime field 15 -> index 12.
    Some((f.get(11)?.parse().ok()?, f.get(12)?.parse().ok()?))
}

#[cfg(target_os = "linux")]
fn all_pids() -> Vec<u32> {
    let mut pids = Vec::new();
    if let Ok(entries) = std::fs::read_dir("/proc") {
        for entry in entries.flatten() {
            if let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() {
                pids.push(pid);
            }
        }
    }
    pids
}

/// Pids whose session (field 6) equals [leader] — the census membership.
#[cfg(target_os = "linux")]
pub fn session_members(leader: u32) -> Vec<u32> {
    let mut out = Vec::new();
    for pid in all_pids() {
        if let Some(f) = proc_stat_fields(pid) {
            // (a zombie runs nothing: not a member)
            if matches!(f.first().map(String::as_str), Some("Z") | Some("X")) {
                continue;
            }
            // session field 6 -> index 3 after comm.
            if f.get(3).and_then(|s| s.parse::<u32>().ok()) == Some(leader) {
                out.push(pid);
            }
        }
    }
    out
}

/// Descendants of [leader] (ppid walk over a one-shot /proc snapshot).
#[cfg(target_os = "linux")]
pub fn descendants(leader: u32) -> Vec<u32> {
    let mut children: std::collections::HashMap<u32, Vec<u32>> = std::collections::HashMap::new();
    for pid in all_pids() {
        if let Some(f) = proc_stat_fields(pid) {
            // ppid field 4 -> index 1.
            if let Some(ppid) = f.get(1).and_then(|s| s.parse::<u32>().ok()) {
                children.entry(ppid).or_default().push(pid);
            }
        }
    }
    let mut out = Vec::new();
    let mut stack = vec![leader];
    while let Some(pid) = stack.pop() {
        if let Some(kids) = children.get(&pid) {
            for kid in kids {
                out.push(*kid);
                stack.push(*kid);
            }
        }
    }
    out
}

/// One census snapshot for the fallback stop: session members ∪
/// descendants ∪ previously recorded pids, each with its /proc start time
/// (reused pids are skipped by the start-time guard at kill time).
#[cfg(target_os = "linux")]
pub fn census_snapshot(leader: u32, recorded: &[(u32, u64)]) -> Vec<(u32, u64)> {
    let mut seen: std::collections::HashMap<u32, u64> = std::collections::HashMap::new();
    for pid in session_members(leader).into_iter().chain(descendants(leader)) {
        seen.insert(pid, crate::jobs::read_start_time(pid));
    }
    for (pid, start) in recorded {
        seen.entry(*pid).or_insert(*start);
    }
    seen.into_iter().collect()
}

#[cfg(target_os = "linux")]
fn census_targets(job: &crate::jobs::Job) -> Vec<(u32, u64)> {
    let recorded = job.shared.census_pids.lock().unwrap().clone();
    census_snapshot(job.session_id, &recorded)
}

/// A job's Job Object: every program the job starts is in it, and all of them end when it is closed (KILL_ON_JOB_CLOSE;
/// Windows closes it when the helper ends, however that happens).
#[cfg(windows)]
pub struct JobObject(std::os::windows::io::OwnedHandle);

#[cfg(windows)]
impl JobObject {
    pub fn new() -> std::io::Result<JobObject> {
        use std::os::windows::io::FromRawHandle;
        use windows_sys::Win32::System::JobObjects::{
            CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        };
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        // SAFETY: an unnamed object, and the structure its class asks for with its own size.
        unsafe {
            let handle = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if handle.is_null() {
                return Err(std::io::Error::last_os_error());
            }
            let object = JobObject(std::os::windows::io::OwnedHandle::from_raw_handle(handle));
            let size = std::mem::size_of_val(&limits) as u32;
            if SetInformationJobObject(handle, JobObjectExtendedLimitInformation, &limits as *const _ as *const _, size) == 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(object)
        }
    }

    pub fn raw(&self) -> std::os::windows::io::RawHandle {
        std::os::windows::io::AsRawHandle::as_raw_handle(&self.0)
    }

    pub fn assign(&self, process: std::os::windows::io::RawHandle) -> std::io::Result<()> {
        // SAFETY: two open handles.
        if unsafe { windows_sys::Win32::System::JobObjects::AssignProcessToJobObject(self.raw(), process) } == 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn terminate(&self) {
        // SAFETY: an open Job Object.
        unsafe { windows_sys::Win32::System::JobObjects::TerminateJobObject(self.raw(), 1) };
    }

    pub fn pids(&self) -> Vec<u32> {
        use windows_sys::Win32::System::JobObjects::{JobObjectBasicProcessIdList, QueryInformationJobObject};
        // Two 32-bit counts (in the first element), then one pointer-sized pid each.
        let mut list = vec![0usize; 256];
        loop {
            let size = std::mem::size_of_val(list.as_slice()) as u32;
            // SAFETY: the buffer and its size.
            let ok = unsafe {
                QueryInformationJobObject(
                    self.raw(),
                    JobObjectBasicProcessIdList,
                    list.as_mut_ptr() as *mut _,
                    size,
                    std::ptr::null_mut(),
                )
            };
            const HEAD: usize = 8 / std::mem::size_of::<usize>();
            // SAFETY: the counts Windows wrote at the start of the buffer.
            let (all, listed) = unsafe { *(list.as_ptr() as *const (u32, u32)) };
            if ok != 0 && all <= listed {
                return list[HEAD..HEAD + listed as usize].iter().map(|pid| *pid as u32).collect();
            }
            if list.len() > 1 << 20 || (ok == 0 && all <= listed) {
                return vec![];
            }
            list.resize(list.len() * 4, 0);
        }
    }

    /// CPU microseconds, and bytes read and written, of all its programs so far (the ended ones too).
    fn use_so_far(&self) -> Option<(u64, u64)> {
        use windows_sys::Win32::System::JobObjects::{
            JobObjectBasicAndIoAccountingInformation, QueryInformationJobObject,
            JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION,
        };
        let mut info = JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION::default();
        let size = std::mem::size_of_val(&info) as u32;
        // SAFETY: the structure its class asks for with its own size.
        let ok = unsafe {
            QueryInformationJobObject(
                self.raw(),
                JobObjectBasicAndIoAccountingInformation,
                &mut info as *mut _ as *mut _,
                size,
                std::ptr::null_mut(),
            )
        };
        // (times come in 100 ns steps)
        (ok != 0).then(|| {
            (
                (info.BasicInfo.TotalUserTime + info.BasicInfo.TotalKernelTime) as u64 / 10,
                info.IoInfo.ReadTransferCount + info.IoInfo.WriteTransferCount,
            )
        })
    }
}

/// Lower-priority class for a freshly spawned Windows child.
#[cfg(windows)]
pub fn apply_priority_windows(child_handle: *mut std::ffi::c_void) {
    use windows_sys::Win32::System::Threading::{BELOW_NORMAL_PRIORITY_CLASS, SetPriorityClass};
    unsafe {
        SetPriorityClass(child_handle as windows_sys::Win32::Foundation::HANDLE, BELOW_NORMAL_PRIORITY_CLASS);
    }
}

/// The helper must not outlive the app (design section 1.1). Linux: if the
/// app is our direct parent, `PR_SET_PDEATHSIG` does it; through a
/// systemd-run scope our parent is systemd-run (which outlives a killed
/// app), so poll the app pid instead. Windows: wait for the app's process to
/// end (the app also holds the helper in a Job Object of its own).
/// [on_gone] runs before the helper exits for the app's end (it stops every job's programs); the SIGTERM the
/// death signal sends is handled by the caller's terminate hook, which runs it too.
pub fn spawn_parent_watchdog(parent_pid: i64, on_gone: Arc<dyn Fn() + Send + Sync>) {
    #[cfg(target_os = "linux")]
    {
        if parent_pid <= 0 {
            return;
        }
        // SAFETY: prctl/getpid are plain syscalls; no pointers involved.
        let parent_now = unsafe { libc_getppid() };
        if parent_now == parent_pid as i32 {
            unsafe {
                prctl(1 /* PR_SET_PDEATHSIG */, 15 /* SIGTERM */);
            }
            // Race: parent may have died between fork and prctl.
            if unsafe { libc_getppid() } != parent_pid as i32 {
                on_gone();
                std::process::exit(0);
            }
            return;
        }
        let flag = Arc::new(AtomicBool::new(false));
        std::thread::spawn(move || {
            while !flag.load(Ordering::SeqCst) {
                let alive = unsafe { kill(parent_pid as i32, 0) } == 0;
                if !alive {
                    on_gone();
                    std::process::exit(0);
                }
                std::thread::sleep(std::time::Duration::from_secs(2));
            }
        });
    }
    #[cfg(windows)]
    {
        use windows_sys::Win32::Foundation::ERROR_INVALID_PARAMETER;
        use windows_sys::Win32::System::Threading::{OpenProcess, WaitForSingleObject, INFINITE, PROCESS_SYNCHRONIZE};
        if parent_pid <= 0 {
            return;
        }
        std::thread::spawn(move || {
            // SAFETY: a handle of our own, open for this thread's whole life.
            unsafe {
                let app = OpenProcess(PROCESS_SYNCHRONIZE, 0, parent_pid as u32);
                if !app.is_null() {
                    WaitForSingleObject(app, INFINITE);
                } else if std::io::Error::last_os_error().raw_os_error() != Some(ERROR_INVALID_PARAMETER as i32) {
                    return; // it is there, but may not be watched
                }
            }
            on_gone();
            std::process::exit(0);
        });
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    {
        let _ = (parent_pid, on_gone);
    }
}

/// SIGTERM / SIGHUP (the app's end: its death signal, or a session ending) stop every job's programs before the
/// helper exits. The handler only writes a byte to a pipe (all it may do there); a thread does the work.
#[cfg(unix)]
pub fn on_terminate(on_gone: Arc<dyn Fn() + Send + Sync>) {
    use std::sync::atomic::AtomicI32;
    static WAKE: AtomicI32 = AtomicI32::new(-1);
    extern "C" fn handler(_: i32) {
        let fd = WAKE.load(Ordering::SeqCst);
        let byte = 1u8;
        // SAFETY: write(2) is async-signal-safe; the buffer is a local.
        unsafe { libc::write(fd, &byte as *const u8 as *const libc::c_void, 1) };
    }
    let mut fds = [0i32; 2];
    // SAFETY: pipe(2) fills the two-int array.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return;
    }
    WAKE.store(fds[1], Ordering::SeqCst);
    let read_end = fds[0];
    std::thread::spawn(move || {
        let mut byte = 0u8;
        // SAFETY: a blocking 1-byte read into a local.
        unsafe { libc::read(read_end, &mut byte as *mut u8 as *mut libc::c_void, 1) };
        on_gone();
        std::process::exit(0);
    });
    // SAFETY: installing a plain handler (reset to default in children at exec).
    unsafe {
        libc::signal(libc::SIGTERM, handler as *const () as libc::sighandler_t);
        libc::signal(libc::SIGHUP, handler as *const () as libc::sighandler_t);
    }
}

#[cfg(unix)]
extern "C" {
    #[link_name = "getppid"]
    fn libc_getppid() -> i32;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_only_keeps_safe_chars() {
        assert_eq!(sanitize("jm3x8k2-q7f4a9"), "jm3x8k2-q7f4a9");
        assert_eq!(sanitize("a/b:c d"), "a-b-c-d");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn force_census_probe_is_census() {
        let (mode, own) = probe_linux_mode(true);
        assert_eq!(mode, LinuxMode::Census);
        assert!(own.is_none());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn session_members_include_self() {
        // Our own session leader: find it from /proc/self/stat (field 6).
        let me = std::process::id();
        let f = proc_stat_fields(me).expect("own stat readable");
        let leader: u32 = f.get(3).unwrap().parse().unwrap();
        let members = session_members(leader);
        assert!(members.contains(&me), "session {leader} should contain {me}: {members:?}");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn descendants_of_self_are_plausible() {
        // The test process may have no children; the walk must not panic and
        // must never include the leader itself.
        let me = std::process::id();
        let kids = descendants(me);
        assert!(!kids.contains(&me));
    }
}

/// The helper's child processes that are not a job's own process (programs re-parented to it as their subreaper)
/// and all their descendants, from /proc.
#[cfg(target_os = "linux")]
fn adopted_trees(helper: u32, leaders: &std::collections::HashSet<u32>) -> Vec<u32> {
    let mut parent_of: Vec<(u32, u32)> = Vec::new();
    if let Ok(entries) = std::fs::read_dir("/proc") {
        for entry in entries.flatten() {
            let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { continue };
            let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { continue };
            let Some(close) = stat.rfind(')') else { continue };
            let rest: Vec<&str> = stat[close + 2..].split(' ').collect();
            if let Some(ppid) = rest.get(1).and_then(|s| s.parse::<u32>().ok()) {
                parent_of.push((pid, ppid));
            }
        }
    }
    let mut found: Vec<u32> = parent_of
        .iter()
        .filter(|(pid, ppid)| *ppid == helper && !leaders.contains(pid))
        .map(|(pid, _)| *pid)
        .collect();
    let mut i = 0;
    while i < found.len() {
        let under = found[i];
        for (pid, ppid) in &parent_of {
            if *ppid == under && !found.contains(pid) {
                found.push(*pid);
            }
        }
        i += 1;
    }
    found
}
