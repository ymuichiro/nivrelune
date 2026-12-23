//! Control, bounded binary IPC and C ABI for the Swift host.
use crate::timeline::*;
use crate::wire::{nl_wire_valid_pcm, nl_wire_valid_profile, nl_wire_wipe};
use libc::*;
use std::ffi::{CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::ptr::{self, null, null_mut};
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const FEATURE_BYTES: usize = 10_151_408;

#[cfg(target_os = "macos")]
mod signing {
    use super::*;
    type Object = *const c_void;
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringCreateWithCString(
            allocator: Object,
            text: *const c_char,
            encoding: u32,
        ) -> Object;
        fn CFRelease(value: Object);
        fn CFNumberCreate(allocator: Object, kind: i32, value: *const c_void) -> Object;
        fn CFDictionaryCreate(
            allocator: Object,
            keys: *const Object,
            values: *const Object,
            count: isize,
            key_callbacks: Object,
            value_callbacks: Object,
        ) -> Object;
        static kCFTypeDictionaryKeyCallBacks: u8;
        static kCFTypeDictionaryValueCallBacks: u8;
    }
    #[link(name = "Security", kind = "framework")]
    extern "C" {
        fn SecCodeCopySelf(flags: u32, code: *mut Object) -> i32;
        fn SecCodeCopyStaticCode(code: Object, flags: u32, result: *mut Object) -> i32;
        fn SecCodeCopyGuestWithAttributes(
            host: Object,
            query: Object,
            flags: u32,
            code: *mut Object,
        ) -> i32;
        fn SecRequirementCreateWithString(text: Object, flags: u32, rule: *mut Object) -> i32;
        fn SecStaticCodeCheckValidity(code: Object, flags: u32, rule: Object) -> i32;
        fn SecCodeCheckValidity(code: Object, flags: u32, rule: Object) -> i32;
        static kSecGuestAttributePid: Object;
    }
    struct CF(Object);
    impl Drop for CF {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe {
                    CFRelease(self.0);
                }
            }
        }
    }
    pub fn trusted(pid: Option<i32>, mlx: bool) -> bool {
        let Some(team) = option_env!("NL_SIGNING_TEAM") else {
            return true;
        };
        let identifier = match (pid, mlx) {
            (None, _) => "jp.nivrelune.app",
            (Some(_), true) => "jp.nivrelune.worker.mlx",
            _ => "jp.nivrelune.worker",
        };
        let requirement = CString::new(format!("anchor apple generic and identifier \"{identifier}\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"{team}\"")).unwrap();
        unsafe {
            let text = CF(CFStringCreateWithCString(
                null(),
                requirement.as_ptr(),
                0x08000100,
            ));
            let mut rule = CF(null());
            if text.0.is_null() || SecRequirementCreateWithString(text.0, 0, &mut rule.0) != 0 {
                return false;
            }
            let mut code = CF(null());
            if let Some(pid) = pid {
                let number = CF(CFNumberCreate(null(), 9, (&pid as *const i32).cast()));
                if number.0.is_null() {
                    return false;
                }
                let query = CF(CFDictionaryCreate(
                    null(),
                    &kSecGuestAttributePid,
                    &number.0,
                    1,
                    ptr::addr_of!(kCFTypeDictionaryKeyCallBacks).cast(),
                    ptr::addr_of!(kCFTypeDictionaryValueCallBacks).cast(),
                ));
                !query.0.is_null()
                    && SecCodeCopyGuestWithAttributes(null(), query.0, 0, &mut code.0) == 0
                    && SecCodeCheckValidity(code.0, 0, rule.0) == 0
            } else {
                let mut bundle = CF(null());
                SecCodeCopySelf(0, &mut code.0) == 0
                    && SecCodeCopyStaticCode(code.0, 0, &mut bundle.0) == 0
                    && SecStaticCodeCheckValidity(
                        bundle.0,
                        (1 << 3) | (1 << 4) | (1 << 7) | (1 << 29),
                        rule.0,
                    ) == 0
            }
        }
    }
}

struct Child {
    pid: pid_t,
    send: i32,
    recv: i32,
}
impl Drop for Child {
    fn drop(&mut self) {
        self.end_input();
        unsafe {
            if self.recv >= 0 {
                close(self.recv);
            }
            if self.pid > 0 {
                let mut done;
                loop {
                    done = waitpid(self.pid, null_mut(), WNOHANG);
                    if done >= 0 || errno() != EINTR {
                        break;
                    }
                }
                if done == 0 {
                    kill(self.pid, SIGKILL);
                    while waitpid(self.pid, null_mut(), 0) < 0 && errno() == EINTR {}
                }
            }
        }
    }
}
fn errno() -> i32 {
    std::io::Error::last_os_error().raw_os_error().unwrap_or(0)
}
fn retryable() -> bool {
    matches!(errno(), EINTR | EAGAIN)
}
impl Child {
    fn launch(path: &CStr, cmd: &CStr, mlx: bool) -> Option<Self> {
        #[cfg(target_os = "macos")]
        if !signing::trusted(None, mlx) {
            return None;
        }
        #[cfg(not(target_os = "macos"))]
        let _ = mlx;
        unsafe {
            let mut a = [-1; 2];
            let mut b = [-1; 2];
            #[cfg(target_os = "linux")]
            let pipe_open = |fds: &mut [i32; 2]| pipe2(fds.as_mut_ptr(), O_CLOEXEC);
            #[cfg(not(target_os = "linux"))]
            let pipe_open = |fds: &mut [i32; 2]| pipe(fds.as_mut_ptr());
            if pipe_open(&mut a) != 0 {
                return None;
            }
            if pipe_open(&mut b) != 0 {
                close(a[0]);
                close(a[1]);
                return None;
            }
            let mut worker = Self {
                pid: -1,
                send: a[1],
                recv: b[0],
            };
            let mut actions = std::mem::zeroed();
            if posix_spawn_file_actions_init(&mut actions) != 0 {
                close(a[0]);
                close(b[1]);
                return None;
            }
            let mut ok = posix_spawn_file_actions_adddup2(&mut actions, a[0], 0) == 0
                && posix_spawn_file_actions_adddup2(&mut actions, b[1], 1) == 0
                && posix_spawn_file_actions_addopen(
                    &mut actions,
                    2,
                    c"/dev/null".as_ptr(),
                    O_WRONLY,
                    0,
                ) == 0;
            for fd in [a[0], a[1], b[0], b[1]] {
                if fd > 2 && posix_spawn_file_actions_addclose(&mut actions, fd) != 0 {
                    ok = false;
                }
            }
            let mut attr = std::mem::zeroed();
            let initialized = posix_spawnattr_init(&mut attr) == 0;
            ok &= initialized;
            #[cfg(target_os = "macos")]
            if ok && posix_spawnattr_setflags(&mut attr, POSIX_SPAWN_CLOEXEC_DEFAULT as i16) != 0 {
                ok = false;
            }
            let args = [
                path.as_ptr().cast_mut(),
                cmd.as_ptr().cast_mut(),
                null_mut(),
            ];
            let env = [c"ORT_DISABLE_TELEMETRY=1".as_ptr().cast_mut(), null_mut()];
            let mut pid = -1;
            let result = if ok {
                posix_spawn(
                    &mut pid,
                    path.as_ptr(),
                    &actions,
                    &attr,
                    args.as_ptr(),
                    env.as_ptr(),
                )
            } else {
                EINVAL
            };
            if initialized {
                posix_spawnattr_destroy(&mut attr);
            }
            posix_spawn_file_actions_destroy(&mut actions);
            close(a[0]);
            close(b[1]);
            if result != 0 {
                return None;
            }
            worker.pid = pid;
            #[cfg(target_os = "macos")]
            if !signing::trusted(Some(pid), mlx) || fcntl(worker.send, 73, 1) < 0 {
                return None;
            }
            #[cfg(not(target_os = "macos"))]
            signal(SIGPIPE, SIG_IGN);
            for fd in [worker.send, worker.recv] {
                let flags = fcntl(fd, F_GETFL);
                if flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 {
                    return None;
                }
            }
            Some(worker)
        }
    }
    fn end_input(&mut self) {
        if self.send >= 0 {
            unsafe {
                close(self.send);
            }
            self.send = -1;
        }
    }
    fn transfer(
        &self,
        bytes: *mut u8,
        length: usize,
        sending: bool,
        end: Instant,
        cancelled: impl Fn() -> bool,
    ) -> bool {
        let fd = if sending { self.send } else { self.recv };
        let mut offset = 0;
        while offset < length {
            if Instant::now() > end || cancelled() {
                return false;
            }
            let result = unsafe {
                if sending {
                    write(fd, bytes.add(offset).cast(), length - offset)
                } else {
                    read(fd, bytes.add(offset).cast(), length - offset)
                }
            };
            if result > 0 {
                offset += result as usize;
                continue;
            }
            if result == 0 || !retryable() {
                return false;
            }
            let mut pollfd = pollfd {
                fd,
                events: if sending { POLLOUT } else { POLLIN },
                revents: 0,
            };
            if unsafe { poll(&mut pollfd, 1, 5) } < 0 && errno() != EINTR {
                return false;
            }
        }
        true
    }
    fn finish(&mut self, end: Instant, cancelled: impl Fn() -> bool) -> bool {
        while Instant::now() < end && !cancelled() {
            let mut status = 0;
            let result = unsafe { waitpid(self.pid, &mut status, WNOHANG) };
            if result == self.pid {
                self.pid = -1;
                return WIFEXITED(status) && WEXITSTATUS(status) == 0;
            }
            if result < 0 && errno() != EINTR {
                break;
            }
            thread::sleep(Duration::from_millis(1));
        }
        false
    }
}

pub struct Engine {
    path: CString,
    mlx_path: CString,
    timeline: Arc<Timeline>,
    request_mlx: AtomicBool,
    selected_mlx: AtomicBool,
    private: AtomicBool,
    thread: Mutex<Option<JoinHandle<()>>>,
    rate: AtomicU64,
    hardware: AtomicPtr<Hardware>,
}
impl Engine {
    fn available(&self) -> bool {
        if !cfg!(all(target_os = "macos", target_arch = "aarch64")) {
            return false;
        }
        let path = Path::new(std::ffi::OsStr::from_bytes(self.mlx_path.to_bytes()));
        path.symlink_metadata()
            .is_ok_and(|info| info.file_type().is_file())
            && unsafe { access(self.mlx_path.as_ptr(), X_OK) == 0 }
    }
    fn shutdown(&self) {
        let t = &self.timeline;
        unsafe {
            t.comparison_cancel();
        }
        t.mode.store(OFF, SeqCst);
        t.generation.fetch_add(1, SeqCst);
        if let Some(thread) = self.thread.lock().unwrap().take() {
            let _ = thread.join();
        }
        while t.requests.front().is_some() {
            t.requests.pop();
        }
        self.selected_mlx.store(false, SeqCst);
    }
}

// Drain a ready nonblocking pipe without re-polling for every worker
// response. Keep a bound on read attempts so request writes and cancellation
// are serviced even if the worker can keep the pipe readable.
const RESPONSE_DRAIN_LIMIT: usize = 64;
#[derive(Default)]
struct ResponseReader {
    packet: Packet,
    partial: usize,
}
impl ResponseReader {
    fn drain(&mut self, t: &Timeline, id: u32, fd: i32, sent: &Queue<Packet>) -> Result<(), i32> {
        for _ in 0..RESPONSE_DRAIN_LIMIT {
            if t.mode.load(SeqCst) < READY || t.generation.load(SeqCst) != id {
                break;
            }
            let got = unsafe {
                read(
                    fd,
                    self.packet
                        .x
                        .as_mut_ptr()
                        .cast::<u8>()
                        .add(self.partial)
                        .cast(),
                    4 * HOP - self.partial,
                )
            };
            if got <= 0 {
                if got == 0 || !retryable() {
                    return Err(DIED);
                }
                break;
            }
            self.partial += got as usize;
            if self.partial == 4 * HOP {
                self.partial = 0;
                let Some(source) = sent.front() else {
                    return Err(INVALID);
                };
                sent.pop();
                self.packet.seq = source.seq;
                self.packet.generation = id;
                self.packet.time = source.time;
                if unsafe { nl_wire_valid_pcm(self.packet.x.as_ptr(), HOP) } == 0 {
                    return Err(INVALID);
                }
                t.measure(t.micros().saturating_sub(self.packet.time));
                if !t.results.push(self.packet) {
                    return Err(CONGESTION);
                }
            }
        }
        Ok(())
    }
}

fn run(t: Arc<Timeline>, path: CString, mlx: bool, id: u32, mut profile: Vec<u8>) {
    #[cfg(target_os = "macos")]
    unsafe {
        extern "C" {
            fn pthread_set_qos_class_self_np(qos: u32, priority: i32) -> i32;
        }
        pthread_set_qos_class_self_np(0x21, 0);
        pthread_setname_np(c"Nivrelune IPC".as_ptr());
    }
    let end = Instant::now() + Duration::from_secs(15);
    let mut bytes = profile.len() as u32;
    let cancelled = || t.mode.load(SeqCst) <= OFF || t.generation.load(SeqCst) != id;
    let child = Child::launch(&path, c"stream", mlx);
    let sent = child.as_ref().is_some_and(|worker| {
        worker.transfer((&mut bytes as *mut u32).cast(), 4, true, end, cancelled)
            && worker.transfer(profile.as_mut_ptr(), profile.len(), true, end, cancelled)
    });
    unsafe {
        nl_wire_wipe(profile.as_mut_ptr(), profile.len());
    }
    let Some(worker) = child else {
        t.fail(id, STARTUP);
        return;
    };
    let mut hello = [0; 4];
    if !sent || !worker.transfer(hello.as_mut_ptr(), 4, false, end, cancelled) || &hello != b"RDY!"
    {
        t.fail(id, STARTUP);
        return;
    }
    if t.mode
        .compare_exchange(LOADING, READY, SeqCst, SeqCst)
        .is_err()
    {
        return;
    }
    let sent = Queue::new(Packet::default());
    let mut reader = ResponseReader::default();
    let mut writing = Packet::default();
    let mut written = 0;
    let mut have_write = false;
    let started = Instant::now();
    while t.mode.load(SeqCst) >= READY && t.generation.load(SeqCst) == id {
        if !have_write {
            while let Some(p) = t.requests.front() {
                t.requests.pop();
                if p.generation != id {
                    continue;
                }
                if sent.count() >= 64 {
                    t.fail(id, CONGESTION);
                    return;
                }
                writing = p;
                written = 0;
                have_write = true;
                break;
            }
        }
        let mut fds = [
            pollfd {
                fd: worker.recv,
                events: POLLIN,
                revents: 0,
            },
            pollfd {
                fd: if have_write { worker.send } else { -1 },
                events: POLLOUT,
                revents: 0,
            },
        ];
        let n = unsafe { poll(fds.as_mut_ptr(), 2, 1) };
        if n < 0 {
            if errno() == EINTR {
                continue;
            }
            t.fail(id, DIED);
            return;
        }
        if fds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 {
            if let Err(code) = reader.drain(&t, id, worker.recv, &sent) {
                t.fail(id, code);
                return;
            }
        }
        if have_write && fds[1].revents & (POLLOUT | POLLHUP | POLLERR | POLLNVAL) != 0 {
            let done = unsafe {
                write(
                    worker.send,
                    writing.x.as_ptr().cast::<u8>().add(written).cast(),
                    4 * HOP - written,
                )
            };
            if done <= 0 {
                if done == 0 || !retryable() {
                    t.fail(id, DIED);
                    return;
                }
            } else {
                written += done as usize;
                if written == 4 * HOP {
                    if !sent.push(writing) {
                        t.fail(id, CONGESTION);
                        return;
                    }
                    have_write = false;
                }
            }
        }
        if t.mode.load(SeqCst) == READY && started.elapsed() > Duration::from_secs(2) {
            t.fail(id, LATE);
            return;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn nl_create(path: *const c_char) -> *mut Engine {
    if path.is_null() {
        return null_mut();
    }
    let path = CStr::from_ptr(path).to_owned();
    let mut sibling = Path::new(std::ffi::OsStr::from_bytes(path.to_bytes())).to_owned();
    sibling.set_file_name("NivreluneWorkerMLX");
    let Ok(mlx_path) = CString::new(sibling.as_os_str().as_bytes()) else {
        return null_mut();
    };
    Box::into_raw(Box::new(Engine {
        path,
        mlx_path,
        timeline: Arc::new(Timeline::new()),
        request_mlx: AtomicBool::new(false),
        selected_mlx: AtomicBool::new(false),
        private: AtomicBool::new(false),
        thread: Mutex::new(None),
        rate: AtomicU64::new(0),
        hardware: AtomicPtr::new(null_mut()),
    }))
}
#[no_mangle]
pub unsafe extern "C" fn nl_destroy(e: *mut Engine) {
    if let Some(e_ref) = e.as_ref() {
        let hardware = e_ref.hardware.load(SeqCst);
        if !hardware.is_null() {
            ((*hardware).close)((*hardware).session);
            e_ref.hardware.store(null_mut(), SeqCst);
            drop(Box::from_raw(hardware));
        }
        e_ref.shutdown();
        #[cfg(all(feature = "testing", not(test)))]
        {
            extern "C" {
                fn nl_test_closed(e: *mut c_void);
            }
            nl_test_closed(e.cast());
        }
        drop(Box::from_raw(e));
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_mute(e: *const Engine, value: i32) {
    if let Some(e) = e.as_ref() {
        e.timeline.mute(value != 0);
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_comparison_private(e: *const Engine, value: i32) {
    // Once private, only destruction of this engine ends the private session.
    // This prevents accidental exposure of in-flight captured samples.
    if value != 0 {
        if let Some(e) = e.as_ref() {
            e.private.store(true, SeqCst);
        }
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_bypass(e: *const Engine) {
    if let Some(e) = e.as_ref() {
        e.shutdown();
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_use_mlx(e: *const Engine, val: i32) {
    if let Some(e) = e.as_ref() {
        e.request_mlx.store(val != 0, SeqCst);
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_using_mlx(e: *const Engine) -> i32 {
    e.as_ref().is_some_and(|e| e.selected_mlx.load(SeqCst)) as i32
}
#[no_mangle]
pub unsafe extern "C" fn nl_mlx_available(e: *const Engine) -> i32 {
    e.as_ref().is_some_and(Engine::available) as i32
}
#[no_mangle]
pub unsafe extern "C" fn nl_separate(e: *const Engine, profile: *const u8, len: i32) {
    let Some(e) = e.as_ref() else {
        return;
    };
    e.shutdown();
    if len < 0 || nl_wire_valid_profile(profile, len as usize) == 0 {
        e.timeline.mode.store(INVALID, SeqCst);
        return;
    }
    let mlx = e.request_mlx.load(SeqCst) && e.available();
    e.selected_mlx.store(mlx, SeqCst);
    e.timeline.mode.store(LOADING, SeqCst);
    let t = Arc::clone(&e.timeline);
    let id = t.generation.load(SeqCst);
    let path = if mlx {
        e.mlx_path.clone()
    } else {
        e.path.clone()
    };
    let mut profile = std::slice::from_raw_parts(profile, len as usize).to_vec();
    // The moved profile is wiped even when thread creation fails.
    struct PrivateProfile(Vec<u8>);
    impl Drop for PrivateProfile {
        fn drop(&mut self) {
            unsafe {
                nl_wire_wipe(self.0.as_mut_ptr(), self.0.len());
            }
        }
    }
    let mut owned = PrivateProfile(std::mem::take(&mut profile));
    match thread::Builder::new()
        .name("Nivrelune IPC".into())
        .spawn(move || run(t, path, mlx, id, std::mem::take(&mut owned.0)))
    {
        Ok(thread) => *e.thread.lock().unwrap() = Some(thread),
        Err(_) => e.timeline.mode.store(STARTUP, SeqCst),
    }
}
#[repr(C)]
#[derive(Default)]
pub struct Stats {
    mode: i32,
    recording: i32,
    input_failed: i32,
    inputs: u64,
    outputs: u64,
    missing: u64,
    overdue: u64,
    discarded: u64,
    input_errors: u64,
    measured: u64,
    mean_micros: u64,
    p95_micros: u64,
    early_fades: u64,
    input_rate: f64,
}
#[no_mangle]
pub unsafe extern "C" fn nl_stats(e: *const Engine) -> Stats {
    let Some(e) = e.as_ref() else {
        return Stats::default();
    };
    let t = &e.timeline;
    let measured = t.measured.load(SeqCst);
    let (mean_micros, p95_micros) = t.latency(measured);
    Stats {
        mode: t.mode.load(SeqCst),
        recording: t.recording(),
        input_failed: t.input_failed.load(SeqCst) as i32,
        inputs: t.inputs.load(SeqCst),
        outputs: t.outputs.load(SeqCst),
        missing: t.missing.load(SeqCst),
        overdue: t.overdue.load(SeqCst),
        discarded: t.discarded.load(SeqCst),
        input_errors: t.input_errors.load(SeqCst),
        measured,
        mean_micros,
        p95_micros,
        early_fades: t.early_fades.load(SeqCst),
        input_rate: f64::from_bits(e.rate.load(SeqCst)),
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_record(e: *const Engine) {
    if let Some(e) = e.as_ref() {
        e.timeline.record();
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_cancel(e: *const Engine) {
    if let Some(e) = e.as_ref() {
        e.timeline.cancel();
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_take_recording(e: *const Engine, dst: *mut f32, cap: i32) -> i32 {
    if dst.is_null() || cap < 80_000 {
        return 0;
    }
    e.as_ref().map_or(0, |e| {
        e.timeline
            .take_recording(std::slice::from_raw_parts_mut(dst, cap as usize))
    })
}
#[no_mangle]
pub unsafe extern "C" fn nl_debug_record(e: *const Engine) -> i32 {
    e.as_ref()
        .is_some_and(|e| e.private.load(SeqCst) && e.timeline.comparison_start()) as i32
}
#[no_mangle]
pub unsafe extern "C" fn nl_debug_recording(e: *const Engine) -> i32 {
    e.as_ref().map_or(0, |e| e.timeline.comparison_progress())
}
#[no_mangle]
pub unsafe extern "C" fn nl_debug_cancel(e: *const Engine) {
    if let Some(e) = e.as_ref() {
        e.timeline.comparison_cancel();
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_debug_take_recording(
    e: *const Engine,
    raw: *mut f32,
    wet: *mut f32,
    cap: i32,
) -> i32 {
    if raw.is_null() || wet.is_null() || cap < 240_000 {
        return 0;
    }
    e.as_ref().map_or(0, |e| {
        e.timeline.comparison_take(
            std::slice::from_raw_parts_mut(raw, cap as usize),
            std::slice::from_raw_parts_mut(wet, cap as usize),
        )
    })
}
#[no_mangle]
pub unsafe extern "C" fn nl_debug_levels(e: *const Engine, raw: *mut f32, wet: *mut f32) {
    let values = e.as_ref().map_or((0.0, 0.0), |e| e.timeline.levels());
    if let Some(raw) = raw.as_mut() {
        *raw = values.0;
    }
    if let Some(wet) = wet.as_mut() {
        *wet = values.1;
    }
}

pub struct Registration {
    cancelled: AtomicBool,
}
#[no_mangle]
pub extern "C" fn nl_registration_create() -> *mut Registration {
    Box::into_raw(Box::new(Registration {
        cancelled: AtomicBool::new(false),
    }))
}
#[no_mangle]
pub unsafe extern "C" fn nl_registration_destroy(job: *mut Registration) {
    if !job.is_null() {
        drop(Box::from_raw(job));
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_registration_cancel(job: *const Registration) {
    if let Some(job) = job.as_ref() {
        job.cancelled.store(true, SeqCst);
    }
}
#[no_mangle]
pub unsafe extern "C" fn nl_enroll(
    path: *const c_char,
    samples: *const f32,
    len: i32,
    size: *mut i32,
) -> *mut u8 {
    nl_enroll_job(null(), path, samples, len, size)
}
#[no_mangle]
pub unsafe extern "C" fn nl_enroll_job(
    job: *const Registration,
    path: *const c_char,
    samples: *const f32,
    len: i32,
    size: *mut i32,
) -> *mut u8 {
    let Some(size) = size.as_mut() else {
        return null_mut();
    };
    *size = 0;
    let cancelled = || job.as_ref().is_some_and(|j| j.cancelled.load(SeqCst));
    if path.is_null() || samples.is_null() || !(48000..=480000).contains(&len) || cancelled() {
        return null_mut();
    }
    let Some(mut worker) = Child::launch(CStr::from_ptr(path), c"enroll", false) else {
        return null_mut();
    };
    let end = Instant::now() + Duration::from_secs(30);
    if !worker.transfer(
        samples.cast::<u8>().cast_mut(),
        len as usize * 4,
        true,
        end,
        cancelled,
    ) {
        return null_mut();
    }
    worker.end_input();
    let profile = malloc(FEATURE_BYTES).cast::<u8>();
    if profile.is_null() {
        return profile;
    }
    if !worker.transfer(profile, FEATURE_BYTES, false, end, cancelled)
        || !worker.finish(end, cancelled)
        || nl_wire_valid_profile(profile, FEATURE_BYTES) == 0
    {
        nl_free_profile(profile, FEATURE_BYTES as i32);
        return null_mut();
    }
    *size = FEATURE_BYTES as i32;
    profile
}
#[no_mangle]
pub unsafe extern "C" fn nl_free_profile(profile: *mut u8, len: i32) {
    if !profile.is_null() {
        if len > 0 {
            nl_wire_wipe(profile, len as usize);
        }
        free(profile.cast());
    }
}

// AudioUnit and property-listener callbacks use the exact Apple C ABI. They do
// not access Swift objects, allocate, or take a lock on the real-time path.
const LIMIT: u32 = 16_384;
type CloseHardware = unsafe extern "C" fn(*mut c_void);
struct Hardware {
    mic: *mut c_void,
    session: *mut c_void,
    close: CloseHardware,
    samples: std::cell::UnsafeCell<Vec<f32>>,
    changed: AtomicBool,
    timeout: u64,
}
#[repr(C)]
struct AudioBuffer {
    channels: u32,
    bytes: u32,
    data: *mut c_void,
}
#[repr(C)]
pub struct AudioBufferList {
    count: u32,
    buffer: AudioBuffer,
}
type RenderCallback = unsafe extern "C" fn(
    *mut c_void,
    *mut u32,
    *const c_void,
    u32,
    u32,
    *mut AudioBufferList,
) -> i32;
type RateCallback = unsafe extern "C" fn(u32, u32, *const c_void, *mut c_void) -> i32;
#[cfg(target_os = "macos")]
#[link(name = "AudioToolbox", kind = "framework")]
extern "C" {
    fn AudioUnitRender(
        unit: *mut c_void,
        flags: *mut u32,
        stamp: *const c_void,
        bus: u32,
        count: u32,
        buffer: *mut AudioBufferList,
    ) -> i32;
}

#[no_mangle]
pub unsafe extern "C" fn nl_mac_attach(
    e: *const Engine,
    mic: *mut c_void,
    session: *mut c_void,
    rate: f64,
    input_frames: u32,
    output_frames: u32,
    muted: i32,
    close: CloseHardware,
) -> i32 {
    let Some(e) = e.as_ref() else {
        return 0;
    };
    if !e.hardware.load(SeqCst).is_null()
        || mic.is_null()
        || session.is_null()
        || !(8000.0..=192000.0).contains(&rate)
        || input_frames > LIMIT
        || output_frames > LIMIT
    {
        return 0;
    }
    let batch = if option_env!("NL_BATCH") == Some("1") {
        1
    } else {
        3
    };
    if !e.timeline.configure(
        rate,
        crate::resampler::nl_target_blocks(rate, input_frames, output_frames, batch),
    ) {
        return 0;
    }
    e.rate.store(rate.to_bits(), SeqCst);
    e.timeline.muted.store(muted != 0, SeqCst);
    let h = Box::new(Hardware {
        mic,
        session,
        close,
        samples: std::cell::UnsafeCell::new(vec![0.0; LIMIT as usize]),
        changed: AtomicBool::new(false),
        timeout: (3e6 * f64::from(input_frames) / rate) as u64,
    });
    e.hardware.store(Box::into_raw(h), SeqCst);
    1
}
#[no_mangle]
pub unsafe extern "C" fn nl_mac_session(e: *const Engine) -> *mut c_void {
    e.as_ref()
        .and_then(|e| e.hardware.load(SeqCst).as_ref())
        .map_or(null_mut(), |h| h.session)
}
#[no_mangle]
pub unsafe extern "C" fn nl_mac_rate_changed(e: *const Engine) -> i32 {
    e.as_ref()
        .and_then(|e| e.hardware.load(SeqCst).as_ref())
        .is_some_and(|h| h.changed.load(SeqCst)) as i32
}
#[no_mangle]
pub unsafe extern "C" fn nl_mac_input_failed(e: *const Engine) -> i32 {
    e.as_ref()
        .is_some_and(|e| e.timeline.input_failed.load(SeqCst)) as i32
}
unsafe extern "C" fn rate_change(_: u32, _: u32, _: *const c_void, ctx: *mut c_void) -> i32 {
    if let Some(h) = ctx
        .cast::<Engine>()
        .as_ref()
        .and_then(|e| e.hardware.load(SeqCst).as_ref())
    {
        h.changed.store(true, SeqCst);
    }
    0
}
unsafe extern "C" fn capture(
    ctx: *mut c_void,
    flags: *mut u32,
    stamp: *const c_void,
    bus: u32,
    count: u32,
    _: *mut AudioBufferList,
) -> i32 {
    let Some(e) = ctx.cast::<Engine>().as_ref() else {
        return -50;
    };
    let Some(h) = e.hardware.load(SeqCst).as_ref() else {
        return -50;
    };
    if count > LIMIT {
        e.timeline.input_errors.fetch_add(1, SeqCst);
        e.timeline.capture_fault();
        return -10874;
    }
    let mut buffer = AudioBufferList {
        count: 1,
        buffer: AudioBuffer {
            channels: 1,
            bytes: count * 4,
            data: (&mut *h.samples.get()).as_mut_ptr().cast(),
        },
    };
    #[cfg(target_os = "macos")]
    let err = AudioUnitRender(h.mic, flags, stamp, bus, count, &mut buffer);
    #[cfg(not(target_os = "macos"))]
    let err = {
        let _ = (h.mic, flags, stamp, bus, &mut buffer);
        -50
    };
    if err != 0
        || buffer.count != 1
        || buffer.buffer.channels != 1
        || buffer.buffer.data.is_null()
        || buffer.buffer.bytes < count * 4
    {
        e.timeline.input_errors.fetch_add(1, SeqCst);
        e.timeline.capture_fault();
        return if err != 0 { err } else { -50 };
    }
    e.timeline.ingest(std::slice::from_raw_parts(
        buffer.buffer.data.cast(),
        count as usize,
    ));
    0
}
unsafe extern "C" fn render(
    ctx: *mut c_void,
    _: *mut u32,
    _: *const c_void,
    _: u32,
    count: u32,
    output: *mut AudioBufferList,
) -> i32 {
    let Some(out) = output.as_mut() else {
        return -50;
    };
    if count > LIMIT
        || out.count != 1
        || out.buffer.data.is_null()
        || out.buffer.channels != 1
        || out.buffer.bytes < count * 4
    {
        return -50;
    }
    let Some(e) = ctx.cast::<Engine>().as_ref() else {
        return -50;
    };
    let Some(h) = e.hardware.load(SeqCst).as_ref() else {
        return -50;
    };
    if h.changed.load(SeqCst) {
        e.timeline.capture_fault();
    }
    e.timeline.check_timeout(h.timeout.max(100000));
    let pcm = std::slice::from_raw_parts_mut(out.buffer.data.cast(), count as usize);
    let private = e.private.load(SeqCst);
    e.timeline.play(pcm);
    if private || e.private.load(SeqCst) {
        pcm.fill(0.0);
    }
    out.buffer.bytes = count * 4;
    0
}
#[no_mangle]
pub extern "C" fn nl_mac_capture_callback() -> RenderCallback {
    capture
}
#[no_mangle]
pub extern "C" fn nl_mac_render_callback() -> RenderCallback {
    render
}
#[no_mangle]
pub extern "C" fn nl_mac_rate_callback() -> RateCallback {
    rate_change
}

#[cfg(feature = "testing")]
#[no_mangle]
pub unsafe extern "C" fn nl_test_configure(e: *const Engine, target: i32) {
    if let Some(e) = e.as_ref() {
        e.timeline.configure(48000.0, target);
        e.rate.store(48000.0_f64.to_bits(), SeqCst);
    }
}
#[cfg(feature = "testing")]
#[no_mangle]
pub unsafe extern "C" fn nl_test_ingest(e: *const Engine, pcm: *const f32, count: i32) {
    if let Some(e) = e.as_ref() {
        if !pcm.is_null() && count > 0 {
            e.timeline
                .ingest(std::slice::from_raw_parts(pcm, count as usize));
        }
    }
}
#[cfg(feature = "testing")]
#[no_mangle]
pub unsafe extern "C" fn nl_test_play(e: *const Engine, pcm: *mut f32, count: i32) {
    if let Some(e) = e.as_ref() {
        if !pcm.is_null() && count > 0 {
            e.timeline
                .play(std::slice::from_raw_parts_mut(pcm, count as usize));
        }
    }
}

#[cfg(feature = "testing")]
#[no_mangle]
pub unsafe extern "C" fn nl_test_generation(e: *const Engine) -> u64 {
    e.as_ref()
        .map_or(0, |e| u64::from(e.timeline.generation.load(SeqCst)))
}
#[cfg(feature = "testing")]
#[no_mangle]
pub unsafe extern "C" fn nl_test_histogram(e: *const Engine, index: i32) -> u64 {
    e.as_ref().map_or(0, |e| e.timeline.histogram(index))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;

    use std::fs::File;
    use std::io::Write;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    fn response_pipe() -> (OwnedFd, File) {
        let mut fds = [-1; 2];
        assert_eq!(unsafe { pipe(fds.as_mut_ptr()) }, 0);
        let (reader, writer) = unsafe { (OwnedFd::from_raw_fd(fds[0]), File::from_raw_fd(fds[1])) };
        assert_eq!(unsafe { fcntl(reader.as_raw_fd(), F_SETFL, O_NONBLOCK) }, 0);
        (reader, writer)
    }

    fn write_samples(writer: &mut File, data: &[f32]) {
        let bytes = unsafe {
            std::slice::from_raw_parts(data.as_ptr().cast::<u8>(), std::mem::size_of_val(data))
        };
        writer.write_all(bytes).unwrap();
    }

    #[test]
    fn response_drain_preserves_packet_order_and_partial_reads() {
        let t = Timeline::new();
        t.mode.store(READY, SeqCst);
        t.generation.store(7, SeqCst);
        let sent = Queue::new(Packet::default());
        for seq in 10..13 {
            assert!(sent.push(Packet {
                seq,
                time: seq * 10,
                generation: 7,
                ..Packet::default()
            }));
        }
        let (fd, mut writer) = response_pipe();
        write_samples(&mut writer, &[0.25; HOP]);
        write_samples(&mut writer, &[-0.5; HOP]);
        write_samples(&mut writer, &[0.125; HOP / 2]);
        let mut reader = ResponseReader::default();
        assert_eq!(reader.drain(&t, 7, fd.as_raw_fd(), &sent), Ok(()));
        assert_eq!(reader.partial, 2 * HOP);
        assert_eq!(sent.count(), 1);
        assert_eq!(t.measured.load(SeqCst), 2);
        for (seq, value) in [(10, 0.25), (11, -0.5)] {
            let packet = t.results.front().unwrap();
            assert_eq!(
                (packet.seq, packet.generation, packet.time),
                (seq, 7, seq * 10)
            );
            assert_eq!(packet.x, [value; HOP]);
            t.results.pop();
        }
        assert!(t.results.front().is_none());

        write_samples(&mut writer, &[0.375; HOP / 2]);
        assert_eq!(reader.drain(&t, 7, fd.as_raw_fd(), &sent), Ok(()));
        let packet = t.results.front().unwrap();
        assert_eq!((packet.seq, packet.generation, packet.time), (12, 7, 120));
        assert_eq!(packet.x[..HOP / 2], [0.125; HOP / 2]);
        assert_eq!(packet.x[HOP / 2..], [0.375; HOP / 2]);
        assert_eq!(reader.partial, 0);
        assert_eq!(sent.count(), 0);
        assert_eq!(t.measured.load(SeqCst), 3);
    }

    #[test]
    fn response_drain_honors_cancellation_and_wire_errors() {
        let t = Timeline::new();
        let sent = Queue::new(Packet::default());
        let (fd, mut writer) = response_pipe();
        let mut reader = ResponseReader::default();
        assert!(sent.push(Packet::default()));
        write_samples(&mut writer, &[0.5; HOP]);
        assert_eq!(reader.drain(&t, 0, fd.as_raw_fd(), &sent), Ok(()));
        t.mode.store(READY, SeqCst);
        assert_eq!(reader.drain(&t, 1, fd.as_raw_fd(), &sent), Ok(()));
        assert_eq!(sent.count(), 1);
        assert_eq!(t.measured.load(SeqCst), 0);
        assert_eq!(reader.drain(&t, 0, fd.as_raw_fd(), &sent), Ok(()));
        assert_eq!(sent.count(), 0);
        assert_eq!(t.measured.load(SeqCst), 1);

        assert!(sent.push(Packet::default()));
        write_samples(&mut writer, &[f32::NAN; HOP]);
        assert_eq!(reader.drain(&t, 0, fd.as_raw_fd(), &sent), Err(INVALID));
        assert_eq!(t.measured.load(SeqCst), 1);
        write_samples(&mut writer, &[0.5; HOP]);
        assert_eq!(reader.drain(&t, 0, fd.as_raw_fd(), &sent), Err(INVALID));
        assert_eq!(t.measured.load(SeqCst), 1);

        assert!(sent.push(Packet::default()));
        write_samples(&mut writer, &[0.5; HOP / 2]);
        drop(writer);
        assert_eq!(reader.drain(&t, 0, fd.as_raw_fd(), &sent), Err(DIED));
        assert_eq!(reader.partial, 2 * HOP);
        assert_eq!(sent.count(), 1);
        assert_eq!(t.measured.load(SeqCst), 1);
    }

    #[test]
    fn response_drain_honors_queue_capacity() {
        let t = Timeline::new();
        t.mode.store(READY, SeqCst);
        let sent = Queue::new(Packet::default());
        for _ in 0..64 {
            assert!(t.results.push(Packet::default()));
        }
        assert!(sent.push(Packet::default()));
        let (fd, mut writer) = response_pipe();
        write_samples(&mut writer, &[0.25; HOP]);
        let mut reader = ResponseReader::default();
        assert_eq!(reader.drain(&t, 0, fd.as_raw_fd(), &sent), Err(CONGESTION));
        assert_eq!(t.results.count(), 64);
    }

    unsafe extern "C" fn close_fixture(_: *mut c_void) {}

    #[test]
    fn private_comparison_never_reaches_virtual_mic() {
        // Invoke the actual AudioUnit render callback with a valid mono buffer
        // and an isolated hardware session; no physical hardware is opened.
        unsafe {
            let handle = nl_create(c"/nonexistent/NivreluneWorker".as_ptr());
            assert!(!handle.is_null());
            let dummy = ptr::NonNull::<u8>::dangling().as_ptr().cast();
            assert_eq!(
                nl_mac_attach(handle, dummy, dummy, 48000.0, 128, 128, 1, close_fixture),
                1
            );
            let engine = &*handle;
            assert!(engine.timeline.configure(48000.0, 6));
            nl_comparison_private(handle, 1);
            nl_mute(handle, 0);
            engine.timeline.mode.store(READY, SeqCst);
            let mut delayed = VecDeque::new();
            for block in 0..680 {
                engine.timeline.ingest(&[0.25; 384]);
                while let Some(packet) = engine.timeline.requests.front() {
                    engine.timeline.requests.pop();
                    delayed.push_back(packet);
                    if delayed.len() > 3 {
                        let mut response = delayed.pop_front().unwrap();
                        response.x.fill(-0.25);
                        assert!(engine.timeline.results.push(response));
                    }
                }
                if block == 20 {
                    assert_eq!(nl_debug_record(handle), 1);
                    // Attempts to leave private mode mid-take cannot expose
                    // buffered or future comparison samples.
                    nl_comparison_private(handle, 0);
                }
                let mut pcm = [123.0_f32; 384];
                let mut output = AudioBufferList {
                    count: 1,
                    buffer: AudioBuffer {
                        channels: 1,
                        bytes: 1536,
                        data: pcm.as_mut_ptr().cast(),
                    },
                };
                assert_eq!(
                    render(handle.cast(), null_mut(), null(), 0, 384, &mut output),
                    0
                );
                assert!(pcm.iter().all(|&v| v == 0.0));
            }
            let mut raw = vec![0.0; 240000];
            let mut wet = raw.clone();
            assert_eq!(
                nl_debug_take_recording(handle, raw.as_mut_ptr(), wet.as_mut_ptr(), 240000),
                240000
            );
            assert!(raw.iter().all(|&x| (x - 0.25).abs() <= 0.0001));
            assert!(wet.iter().all(|&x| (x + 0.25).abs() <= 0.0001));
            nl_destroy(handle);
        }
    }
}
