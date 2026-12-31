//! Isolated on-demand child process (`PinClip-PackWorker`) hosting all ONNX capability packs
//! (`ocr-ppocr`, `privacy-ner`, and `privacy-face`).
//!
//! Benefits:
//! - The main `PinClip` process never `dlopen`s `libonnxruntime` or allocates ONNX arenas/threads.
//! - Installing or removing any capability pack immediately shuts down the old worker process so
//!   both model weights and upgraded `libonnxruntime` versions hot-swap cleanly without restarting
//!   PinClip (and without Windows DLL lock issues).
//! - Exiting the worker after 60s idle lets the OS reclaim 100% of dynamic library & heap memory.

use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use image::RgbaImage;
use serde::{Deserialize, Serialize};

use crate::ocr_onnx::OnnxOcrLine;
use crate::privacy::PrivacyRegion;
use crate::privacy_ner::NerDetections;
use crate::privacy_scan::PrivacyImage;
use crate::translate::ocr::OcrBlock;

#[cfg(target_os = "windows")]
pub const WORKER_BIN_NAME: &str = "PinClip-PackWorker.exe";
#[cfg(not(target_os = "windows"))]
pub const WORKER_BIN_NAME: &str = "PinClip-PackWorker";

const MAX_HEADER_BYTES: usize = 16 * 1024 * 1024;
const MAX_PAYLOAD_BYTES: usize = 256 * 1024 * 1024;
const WORKER_IDLE_EXIT_SECS: u64 = 60;
const WORKER_SELF_IDLE_EXIT_SECS: u64 = 90;
const WORKER_PING_TIMEOUT: Duration = Duration::from_secs(5);
const WORKER_INFERENCE_TIMEOUT: Duration = Duration::from_secs(60);

// NOTE: Keep `WorkerRequest` and `WorkerResponse` externally tagged (never `#[serde(tag = ...)]`).
// `pinclip-core` enables `serde_json`'s `arbitrary_precision` feature, which breaks `f64`
// deserialization inside internally-tagged enums (`invalid type: map, expected f64`).
#[derive(Debug, Serialize, Deserialize)]
enum WorkerRequest {
    Ping,
    OcrRgba {
        width: u32,
        height: u32,
        detailed: bool,
        data_dir: String,
        bundled_packs_dir: Option<String>,
    },
    PrivacyNer {
        blocks: Vec<OcrBlock>,
        data_dir: String,
        bundled_packs_dir: Option<String>,
    },
    PrivacyFace {
        width: u32,
        height: u32,
        data_dir: String,
        bundled_packs_dir: Option<String>,
    },
    Shutdown,
}

#[derive(Debug, Serialize, Deserialize)]
enum WorkerResponse {
    Pong { pid: u32 },
    OcrLines { lines: Option<Vec<OnnxOcrLine>> },
    NerResult { result: Option<NerDetections> },
    FaceResult { regions: Option<Vec<PrivacyRegion>> },
    ShutdownAck,
    Error { message: String },
}

fn write_frame<W: Write, T: Serialize>(
    writer: &mut W,
    header: &T,
    payload: &[u8],
) -> Result<(), String> {
    let header_bytes =
        serde_json::to_vec(header).map_err(|e| format!("序列化能力包请求失败: {e}"))?;
    if header_bytes.len() > MAX_HEADER_BYTES {
        return Err("能力包请求头过大".to_string());
    }
    if payload.len() > MAX_PAYLOAD_BYTES {
        return Err("能力包图像载荷过大".to_string());
    }
    writer
        .write_all(&(header_bytes.len() as u32).to_le_bytes())
        .and_then(|_| writer.write_all(&header_bytes))
        .and_then(|_| writer.write_all(&(payload.len() as u32).to_le_bytes()))
        .and_then(|_| writer.write_all(payload))
        .and_then(|_| writer.flush())
        .map_err(|e| format!("写入能力包进程通信通道失败: {e}"))
}

fn read_frame<R: Read, T: for<'de> Deserialize<'de>>(
    reader: &mut R,
) -> Result<Option<(T, Vec<u8>)>, String> {
    let mut len_buf = [0u8; 4];
    match reader.read_exact(&mut len_buf) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(err) => return Err(format!("读取能力包进程响应头长度失败: {err}")),
    }
    let header_len = u32::from_le_bytes(len_buf) as usize;
    if header_len == 0 || header_len > MAX_HEADER_BYTES {
        return Err(format!("能力包进程响应头长度异常: {header_len}"));
    }
    let mut header_buf = vec![0u8; header_len];
    reader
        .read_exact(&mut header_buf)
        .map_err(|e| format!("读取能力包进程响应头失败: {e}"))?;
    let header: T =
        serde_json::from_slice(&header_buf).map_err(|e| format!("解析能力包进程消息失败: {e}"))?;

    reader
        .read_exact(&mut len_buf)
        .map_err(|e| format!("读取能力包进程载荷长度失败: {e}"))?;
    let payload_len = u32::from_le_bytes(len_buf) as usize;
    if payload_len > MAX_PAYLOAD_BYTES {
        return Err(format!("能力包进程载荷过大: {payload_len}"));
    }
    let mut payload = vec![0u8; payload_len];
    if payload_len > 0 {
        reader
            .read_exact(&mut payload)
            .map_err(|e| format!("读取能力包进程载荷失败: {e}"))?;
    }
    Ok(Some((header, payload)))
}

/// Locates the bundled `PinClip-PackWorker` binary.
pub fn resolve_worker_binary() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("PINCLIP_PACK_WORKER_BIN") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() {
            let cand = PathBuf::from(trimmed);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }

    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            let sibling = exe_dir.join(WORKER_BIN_NAME);
            if sibling.is_file() {
                return Some(sibling);
            }
            #[cfg(target_os = "macos")]
            if let Some(contents) = exe_dir.parent() {
                let helpers = contents.join("Helpers").join(WORKER_BIN_NAME);
                if helpers.is_file() {
                    return Some(helpers);
                }
            }
            // Cargo unit tests execute from `target/<profile>/deps/`; sibling binaries sit one level up.
            #[cfg(debug_assertions)]
            if exe_dir.file_name().and_then(|n| n.to_str()) == Some("deps") {
                if let Some(profile_dir) = exe_dir.parent() {
                    let cand = profile_dir.join(WORKER_BIN_NAME);
                    if cand.is_file() {
                        return Some(cand);
                    }
                }
            }
        }
    }

    #[cfg(target_os = "windows")]
    if let Some(dll_dir) = current_module_dir() {
        let sibling = dll_dir.join(WORKER_BIN_NAME);
        if sibling.is_file() {
            return Some(sibling);
        }
    }

    None
}

#[cfg(target_os = "windows")]
fn current_module_dir() -> Option<PathBuf> {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::HMODULE;
    use windows::Win32::System::LibraryLoader::{
        GetModuleFileNameW, GetModuleHandleExW, GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
        GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
    };

    unsafe {
        let mut module = HMODULE::default();
        let addr = current_module_dir as *const () as *const u16;
        if GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            PCWSTR(addr),
            &mut module,
        )
        .is_err()
        {
            return None;
        }
        let mut buf = vec![0u16; 4096];
        let len = GetModuleFileNameW(module, &mut buf) as usize;
        if len == 0 || len >= buf.len() {
            return None;
        }
        let path = PathBuf::from(String::from_utf16_lossy(&buf[..len]));
        path.parent().map(Path::to_path_buf)
    }
}

// MARK: - Parent Process Client Manager

struct WorkerConn {
    stdin: BufWriter<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    generation: u64,
}

struct WorkerProc {
    child: Child,
}

enum WorkerIoError {
    Timeout,
    Disconnected(String),
    Watchdog(String),
}

struct WorkerManager {
    /// Outer lock serializing RPC calls; always acquired before `proc_lock` when both are taken.
    rpc_lock: Mutex<Option<WorkerConn>>,
    /// Short-lived lock holding the `Child` handle so `shutdown_worker` can terminate an
    /// in-flight worker immediately without waiting on blocked pipe I/O.
    proc_lock: Mutex<Option<WorkerProc>>,
    generation: AtomicU64,
    pack_changes: AtomicUsize,
    last_used: Mutex<Instant>,
    reaper_running: AtomicBool,
}

static MANAGER: OnceLock<WorkerManager> = OnceLock::new();

fn manager() -> &'static WorkerManager {
    MANAGER.get_or_init(WorkerManager::new)
}

impl WorkerManager {
    fn new() -> Self {
        Self {
            rpc_lock: Mutex::new(None),
            proc_lock: Mutex::new(None),
            generation: AtomicU64::new(1),
            pack_changes: AtomicUsize::new(0),
            last_used: Mutex::new(Instant::now()),
            reaper_running: AtomicBool::new(false),
        }
    }

    fn touch_last_used(&self) {
        if let Ok(mut guard) = self.last_used.lock() {
            *guard = Instant::now();
        }
        self.ensure_idle_reaper();
    }

    fn ensure_idle_reaper(&self) {
        if self.reaper_running.swap(true, Ordering::SeqCst) {
            return;
        }
        let spawned = std::thread::Builder::new()
            .name("pinclip-pack-worker-idle".to_string())
            .spawn(|| {
                let mgr = manager();
                loop {
                    let sleep_dur = {
                        let has_proc = mgr
                            .proc_lock
                            .lock()
                            .map(|g| g.is_some())
                            .unwrap_or(false);
                        if !has_proc {
                            mgr.reaper_running.store(false, Ordering::SeqCst);
                            let respawned = mgr
                                .proc_lock
                                .lock()
                                .map(|g| g.is_some())
                                .unwrap_or(false);
                            if respawned && !mgr.reaper_running.swap(true, Ordering::SeqCst) {
                                Duration::from_secs(5)
                            } else {
                                return;
                            }
                        } else {
                            let elapsed = mgr
                                .last_used
                                .lock()
                                .map(|t| t.elapsed())
                                .unwrap_or_default();
                            let ttl = Duration::from_secs(WORKER_IDLE_EXIT_SECS);
                            if elapsed >= ttl {
                                mgr.shutdown_graceful_if_idle(ttl);
                                let still_alive = mgr
                                    .proc_lock
                                    .lock()
                                    .map(|g| g.is_some())
                                    .unwrap_or(false);
                                if !still_alive {
                                    mgr.reaper_running.store(false, Ordering::SeqCst);
                                    let respawned = mgr
                                        .proc_lock
                                        .lock()
                                        .map(|g| g.is_some())
                                        .unwrap_or(false);
                                    if respawned && !mgr.reaper_running.swap(true, Ordering::SeqCst) {
                                        Duration::from_secs(5)
                                    } else {
                                        return;
                                    }
                                } else {
                                    Duration::from_secs(5)
                                }
                            } else {
                                (ttl - elapsed).min(Duration::from_secs(10))
                            }
                        }
                    };
                    std::thread::sleep(sleep_dur);
                }
            });
        if spawned.is_err() {
            self.reaper_running.store(false, Ordering::SeqCst);
        }
    }

    fn shutdown_graceful_if_idle(&self, ttl: Duration) {
        let Ok(mut conn_guard) = self.rpc_lock.try_lock() else {
            return;
        };
        let elapsed = self
            .last_used
            .lock()
            .map(|t| t.elapsed())
            .unwrap_or_default();
        if elapsed < ttl {
            return;
        }
        // Closing stdin asks the worker to exit normally without waiting for an acknowledgement.
        drop(conn_guard.take());
        self.reap_child_locked(false);
    }

    /// Immediately shuts down and reaps any active `PinClip-PackWorker` child process.
    /// Safe to invoke concurrently with an in-flight request (e.g. during pack install/upgrade
    /// or app exit): killing the child breaks the pipe and unblocks any pending read cleanly.
    fn shutdown_now(&'static self) {
        let _guard = self.begin_pack_change();
    }

    /// Terminates and reaps any active worker, then holds `rpc_lock` until the returned guard
    /// drops so no concurrent request can respawn a worker while pack files are mid-rename.
    fn begin_pack_change(&'static self) -> PackChangeGuard {
        self.pack_changes.fetch_add(1, Ordering::SeqCst);
        self.generation.fetch_add(1, Ordering::SeqCst);

        // Step 1: terminate running child without holding `rpc_lock` so blocked reads unblock.
        self.kill_child();

        // Step 2: acquire `rpc_lock`, drop pipes, reap child, and keep `rpc_lock` held across swap.
        let conn_guard = self.rpc_lock.lock().ok().map(|mut guard| {
            if let Some(conn) = guard.take() {
                drop(conn);
            }
            self.reap_child_locked(true);
            guard
        });
        PackChangeGuard {
            manager: self,
            guard: conn_guard,
        }
    }

    fn kill_child(&self) {
        let mut proc_guard = self.proc_lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(proc) = proc_guard.as_mut() {
            let _ = proc.child.kill();
        }
    }

    fn reap_child_locked(&self, force_kill: bool) {
        let child_opt = self
            .proc_lock
            .lock()
            .ok()
            .and_then(|mut guard| guard.take());
        if let Some(mut proc) = child_opt {
            if force_kill {
                let _ = proc.child.kill();
            }
            // Wait briefly for clean exit; kill if it somehow ignored EOF/Shutdown.
            for _ in 0..30 {
                match proc.child.try_wait() {
                    Ok(Some(_)) => return,
                    Ok(None) => std::thread::sleep(Duration::from_millis(10)),
                    Err(_) => return,
                }
            }
            let _ = proc.child.kill();
            let _ = proc.child.wait();
        }
    }

    fn spawn_locked(&self, generation: u64) -> Result<WorkerConn, String> {
        let bin = resolve_worker_binary()
            .ok_or_else(|| format!("未找到能力包辅助进程 ({WORKER_BIN_NAME})"))?;

        // Clean up any stale exited child before spawning a fresh one.
        self.reap_child_locked(true);

        let mut cmd = Command::new(&bin);
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());

        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        // A concurrent pack change can kill this child as soon as it is published.
        let mut proc_guard = self.proc_lock.lock().map_err(|_| "能力包进程锁异常")?;
        if self.pack_changes.load(Ordering::SeqCst) != 0 {
            return Err("能力包正在更新".to_string());
        }
        let mut child = cmd
            .spawn()
            .map_err(|e| format!("启动能力包辅助进程失败 ({}): {e}", bin.display()))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "无法打开能力包进程标准输入".to_string())?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "无法打开能力包进程标准输出".to_string())?;
        *proc_guard = Some(WorkerProc { child });
        Ok(WorkerConn {
            stdin: BufWriter::new(stdin),
            stdout: BufReader::new(stdout),
            generation,
        })
    }

    fn call(
        &self,
        request: &WorkerRequest,
        payload: &[u8],
    ) -> Result<WorkerResponse, String> {
        let timeout = match request {
            WorkerRequest::Ping => WORKER_PING_TIMEOUT,
            _ => WORKER_INFERENCE_TIMEOUT,
        };
        self.call_with_timeout(request, payload, timeout)
    }

    fn call_with_timeout(
        &self,
        request: &WorkerRequest,
        payload: &[u8],
        timeout: Duration,
    ) -> Result<WorkerResponse, String> {
        let mut conn_guard = self.rpc_lock.lock().map_err(|_| "能力包进程锁异常")?;
        if self.pack_changes.load(Ordering::SeqCst) != 0 {
            return Err("能力包正在更新".to_string());
        }
        let generation = self.generation.load(Ordering::SeqCst);
        let mut last_err = String::new();
        for _ in 0..2 {
            if conn_guard
                .as_ref()
                .is_none_or(|conn| conn.generation != generation)
            {
                drop(conn_guard.take());
                *conn_guard = Some(self.spawn_locked(generation)?);
            }

            let conn = conn_guard.as_mut().expect("worker connection spawned");
            let error = match self.exchange(conn, request, payload, timeout) {
                Ok(response) => {
                    self.touch_last_used();
                    return Ok(response);
                }
                Err(error) => error,
            };

            drop(conn_guard.take());
            self.reap_child_locked(true);
            if self.generation.load(Ordering::SeqCst) != generation {
                return Err("能力包进程已停止".to_string());
            }
            match error {
                WorkerIoError::Timeout => return Err("能力包进程响应超时".to_string()),
                WorkerIoError::Watchdog(error) => return Err(error),
                WorkerIoError::Disconnected(error) => last_err = error,
            }
        }
        Err(last_err)
    }

    fn exchange(
        &self,
        conn: &mut WorkerConn,
        request: &WorkerRequest,
        payload: &[u8],
        timeout: Duration,
    ) -> Result<WorkerResponse, WorkerIoError> {
        // A timeout covers writes as well as reads. Killing the child closes both pipes and
        // interrupts blocked I/O on Windows and macOS without copying the image payload.
        std::thread::scope(|scope| {
            let (done, wait) = mpsc::channel::<()>();
            let watchdog = std::thread::Builder::new()
                .name("pinclip-pack-rpc-timeout".to_string())
                .spawn_scoped(scope, move || {
                    let timed_out = wait.recv_timeout(timeout) == Err(RecvTimeoutError::Timeout);
                    if timed_out {
                        self.kill_child();
                    }
                    timed_out
                })
                .map_err(|e| WorkerIoError::Watchdog(format!("无法启动能力包请求计时器: {e}")))?;
            let result = write_frame(&mut conn.stdin, request, payload)
                .and_then(|_| read_frame::<_, WorkerResponse>(&mut conn.stdout));
            drop(done);
            if watchdog
                .join()
                .map_err(|_| WorkerIoError::Watchdog("能力包请求计时器异常".to_string()))?
            {
                return Err(WorkerIoError::Timeout);
            }
            result
                .map_err(WorkerIoError::Disconnected)?
                .map(|(response, _)| response)
                .ok_or_else(|| WorkerIoError::Disconnected("能力包辅助进程意外退出".to_string()))
        })
    }
}

/// RAII guard returned by `begin_pack_change()`: guarantees no `PinClip-PackWorker`
/// process is running or can be spawned until the pack directory swap/removal finishes.
pub(crate) struct PackChangeGuard {
    manager: &'static WorkerManager,
    guard: Option<std::sync::MutexGuard<'static, Option<WorkerConn>>>,
}

impl Drop for PackChangeGuard {
    fn drop(&mut self) {
        self.manager.pack_changes.fetch_sub(1, Ordering::SeqCst);
        drop(self.guard.take());
    }
}

/// Shuts down and reaps any active worker and blocks respawns until the returned guard drops.
pub(crate) fn begin_pack_change() -> PackChangeGuard {
    manager().begin_pack_change()
}

/// Immediately stops and reaps the `PinClip-PackWorker` child process.
/// Called on app shutdown and tests.
pub fn shutdown_worker() {
    manager().shutdown_now();
}

/// Pings the worker (spawning it on demand) and returns its OS PID.
pub fn ping_worker() -> Result<u32, String> {
    match manager().call(&WorkerRequest::Ping, &[])? {
        WorkerResponse::Pong { pid } => Ok(pid),
        WorkerResponse::Error { message } => Err(message),
        other => Err(format!("能力包进程返回异常响应: {other:?}")),
    }
}

pub(crate) fn ocr_rgba(
    img: &RgbaImage,
    detailed: bool,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<Vec<OnnxOcrLine>>, String> {
    let req = WorkerRequest::OcrRgba {
        width: img.width(),
        height: img.height(),
        detailed,
        data_dir: data_dir.to_string_lossy().to_string(),
        bundled_packs_dir: bundled_packs_dir.map(|p| p.to_string_lossy().to_string()),
    };
    match manager().call(&req, img.as_raw())? {
        WorkerResponse::OcrLines { lines } => Ok(lines),
        WorkerResponse::Error { message } => Err(message),
        other => Err(format!("能力包进程 OCR 响应异常: {other:?}")),
    }
}

pub(crate) fn privacy_ner(
    blocks: &[OcrBlock],
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<NerDetections>, String> {
    let req = WorkerRequest::PrivacyNer {
        blocks: blocks.to_vec(),
        data_dir: data_dir.to_string_lossy().to_string(),
        bundled_packs_dir: bundled_packs_dir.map(|p| p.to_string_lossy().to_string()),
    };
    match manager().call(&req, &[])? {
        WorkerResponse::NerResult { result } => Ok(result),
        WorkerResponse::Error { message } => Err(message),
        other => Err(format!("能力包进程 NER 响应异常: {other:?}")),
    }
}

pub(crate) fn privacy_face(
    image: PrivacyImage<'_>,
    data_dir: &Path,
    bundled_packs_dir: Option<&Path>,
) -> Result<Option<Vec<PrivacyRegion>>, String> {
    let req = WorkerRequest::PrivacyFace {
        width: image.width(),
        height: image.height(),
        data_dir: data_dir.to_string_lossy().to_string(),
        bundled_packs_dir: bundled_packs_dir.map(|p| p.to_string_lossy().to_string()),
    };
    match manager().call(&req, image.bytes())? {
        WorkerResponse::FaceResult { regions } => Ok(regions),
        WorkerResponse::Error { message } => Err(message),
        other => Err(format!("能力包进程人脸检测响应异常: {other:?}")),
    }
}

// MARK: - Child Worker Server Loop (executed only by `PinClip-PackWorker`)

/// Runs the length-prefixed stdin/stdout server loop inside `PinClip-PackWorker`.
/// Exits cleanly on EOF (parent exit/crash), explicit `Shutdown`, or idle timeout.
pub fn run_worker_stdio_loop() -> Result<(), String> {
    let last_activity = Arc::new(Mutex::new(Instant::now()));
    let busy = Arc::new(AtomicBool::new(false));

    // Self-exit watchdog so a forgotten worker never lingers even if parent never closes stdin.
    {
        let last_activity = Arc::clone(&last_activity);
        let busy = Arc::clone(&busy);
        let _ = std::thread::Builder::new()
            .name("pinclip-pack-worker-watchdog".to_string())
            .spawn(move || loop {
                std::thread::sleep(Duration::from_secs(10));
                if busy.load(Ordering::SeqCst) {
                    continue;
                }
                let idle = last_activity
                    .lock()
                    .map(|t| t.elapsed())
                    .unwrap_or_default();
                if idle >= Duration::from_secs(WORKER_SELF_IDLE_EXIT_SECS) {
                    std::process::exit(0);
                }
            });
    }

    let stdin = io::stdin();
    let mut reader = BufReader::new(stdin.lock());
    #[cfg(unix)]
    let mut writer = {
        use std::os::unix::io::FromRawFd;
        extern "C" {
            fn dup(fd: i32) -> i32;
            fn dup2(oldfd: i32, newfd: i32) -> i32;
        }
        // Detach the binary protocol stream from fd 1 and redirect fd 1 -> fd 2 (stderr)
        // so any stray C/C++ stdout log from ONNX Runtime never corrupts framed responses.
        let proto_fd = unsafe {
            let duplicated = dup(1);
            if duplicated >= 0 {
                let _ = dup2(2, 1);
            }
            duplicated
        };
        if proto_fd >= 0 {
            BufWriter::new(unsafe { std::fs::File::from_raw_fd(proto_fd) })
        } else {
            return Err("无法分离能力包进程通信通道".to_string());
        }
    };
    #[cfg(not(unix))]
    let stdout = io::stdout();
    #[cfg(not(unix))]
    let mut writer = BufWriter::new(stdout.lock());

    // Parent closing stdin or exiting yields Ok(None) -> exit immediately so OS reclaims all memory.
    while let Some((request, payload)) = read_frame::<_, WorkerRequest>(&mut reader)? {
        busy.store(true, Ordering::SeqCst);
        let is_shutdown = matches!(request, WorkerRequest::Shutdown);
        let response = handle_worker_request(request, payload);
        if let Ok(mut t) = last_activity.lock() {
            *t = Instant::now();
        }
        busy.store(false, Ordering::SeqCst);

        write_frame(&mut writer, &response, &[])?;
        if is_shutdown {
            break;
        }
    }

    crate::ocr_onnx::unload_engine();
    crate::privacy_ner::unload_engine();
    crate::privacy_face_onnx::unload_engine();
    Ok(())
}

fn handle_worker_request(request: WorkerRequest, payload: Vec<u8>) -> WorkerResponse {
    match request {
        WorkerRequest::Ping => WorkerResponse::Pong {
            pid: std::process::id(),
        },
        WorkerRequest::Shutdown => {
            crate::ocr_onnx::unload_engine();
            crate::privacy_ner::unload_engine();
            crate::privacy_face_onnx::unload_engine();
            WorkerResponse::ShutdownAck
        }
        WorkerRequest::OcrRgba {
            width,
            height,
            detailed,
            data_dir,
            bundled_packs_dir,
        } => {
            let data_path = PathBuf::from(data_dir);
            let bundled = bundled_packs_dir.map(PathBuf::from);
            let Some(pack) = crate::ocr_pack::resolve_pack(&data_path, bundled.as_deref()) else {
                crate::ocr_onnx::unload_engine();
                return WorkerResponse::OcrLines { lines: None };
            };
            let Some(img) = RgbaImage::from_raw(width, height, payload) else {
                return WorkerResponse::Error {
                    message: format!("OCR 图像尺寸与缓冲区长度不匹配 ({width}x{height})"),
                };
            };
            match crate::ocr_onnx::recognize_rgba_inprocess(&img, detailed, &pack, &data_path) {
                Ok(lines) => WorkerResponse::OcrLines { lines: Some(lines) },
                Err(message) => WorkerResponse::Error { message },
            }
        }
        WorkerRequest::PrivacyNer {
            blocks,
            data_dir,
            bundled_packs_dir,
        } => {
            let data_path = PathBuf::from(data_dir);
            let bundled = bundled_packs_dir.map(PathBuf::from);
            match crate::privacy_ner::detect_entities_inprocess(
                &blocks,
                &data_path,
                bundled.as_deref(),
            ) {
                Ok(result) => WorkerResponse::NerResult { result },
                Err(message) => WorkerResponse::Error { message },
            }
        }
        WorkerRequest::PrivacyFace {
            width,
            height,
            data_dir,
            bundled_packs_dir,
        } => {
            let data_path = PathBuf::from(data_dir);
            let bundled = bundled_packs_dir.map(PathBuf::from);
            let image = match PrivacyImage::from_bgra(&payload, width, height) {
                Ok(img) => img,
                Err(message) => return WorkerResponse::Error { message },
            };
            match crate::privacy_face_onnx::detect_faces_inprocess(
                image,
                &data_path,
                bundled.as_deref(),
            ) {
                Ok(regions) => WorkerResponse::FaceResult { regions },
                Err(message) => WorkerResponse::Error { message },
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn silent_worker_times_out_and_is_reaped() {
        #[cfg(windows)]
        let mut command = {
            let mut command = Command::new("powershell.exe");
            command.args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "Start-Sleep -Seconds 30",
            ]);
            command
        };
        #[cfg(not(windows))]
        let mut command = {
            let mut command = Command::new("sleep");
            command.arg("30");
            command
        };
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let conn = WorkerConn {
            stdin: BufWriter::new(child.stdin.take().unwrap()),
            stdout: BufReader::new(child.stdout.take().unwrap()),
            generation: 1,
        };
        let manager = WorkerManager::new();
        *manager.rpc_lock.lock().unwrap() = Some(conn);
        *manager.proc_lock.lock().unwrap() = Some(WorkerProc { child });
        let started = Instant::now();
        let error = manager
            .call_with_timeout(&WorkerRequest::Ping, &[], Duration::from_millis(100))
            .unwrap_err();
        assert_eq!(error, "能力包进程响应超时");
        assert!(started.elapsed() < Duration::from_secs(5));
        assert!(manager.rpc_lock.lock().unwrap().is_none());
        assert!(manager.proc_lock.lock().unwrap().is_none());
    }

    #[test]
    fn frame_roundtrip_preserves_header_and_binary_payload() {
        let req = WorkerRequest::OcrRgba {
            width: 2,
            height: 1,
            detailed: true,
            data_dir: "/tmp/pinclip".to_string(),
            bundled_packs_dir: Some("/tmp/packs".to_string()),
        };
        let payload = vec![10u8, 20, 30, 255, 40, 50, 60, 255];
        let mut wire = Vec::new();
        write_frame(&mut wire, &req, &payload).expect("write frame");

        let mut cursor = io::Cursor::new(wire);
        let (decoded, decoded_payload) = read_frame::<_, WorkerRequest>(&mut cursor)
            .expect("read frame")
            .expect("some frame");
        assert_eq!(decoded_payload, payload);
        match decoded {
            WorkerRequest::OcrRgba {
                width,
                height,
                detailed,
                data_dir,
                bundled_packs_dir,
            } => {
                assert_eq!((width, height, detailed), (2, 1, true));
                assert_eq!(data_dir, "/tmp/pinclip");
                assert_eq!(bundled_packs_dir.as_deref(), Some("/tmp/packs"));
            }
            other => panic!("unexpected variant: {other:?}"),
        }

        // Subsequent read hits clean EOF -> Ok(None)
        assert!(read_frame::<_, WorkerRequest>(&mut cursor)
            .expect("eof")
            .is_none());
    }

    #[test]
    fn worker_binary_name_contains_pinclip() {
        assert!(
            WORKER_BIN_NAME.to_ascii_lowercase().contains("pinclip"),
            "worker process name must contain pinclip: {WORKER_BIN_NAME}"
        );
    }

    #[test]
    fn float_bearing_requests_and_responses_roundtrip_with_arbitrary_precision() {
        let ner_req = WorkerRequest::PrivacyNer {
            blocks: vec![OcrBlock {
                text: "张三 13800138000".to_string(),
                x: 0.125,
                y: 0.25,
                width: 0.5,
                height: 0.0625,
                bg_color: "#ffffff".to_string(),
                text_color: "#000000".to_string(),
                spans: vec![crate::translate::ocr::OcrSpan {
                    start: 0,
                    end: 6,
                    x: 0.125,
                    y: 0.25,
                    width: 0.2,
                    height: 0.0625,
                }],
            }],
            data_dir: "/tmp/pinclip".to_string(),
            bundled_packs_dir: None,
        };
        let mut wire = Vec::new();
        write_frame(&mut wire, &ner_req, &[]).expect("write ner req");
        let (decoded_req, _) = read_frame::<_, WorkerRequest>(&mut io::Cursor::new(wire))
            .expect("read ner req")
            .expect("some ner req");
        match decoded_req {
            WorkerRequest::PrivacyNer { blocks, .. } => {
                assert_eq!(blocks.len(), 1);
                assert!((blocks[0].x - 0.125).abs() < 1e-12);
                assert_eq!(blocks[0].spans.len(), 1);
            }
            other => panic!("unexpected req: {other:?}"),
        }

        let ocr_resp = WorkerResponse::OcrLines {
            lines: Some(vec![OnnxOcrLine {
                spans: vec![],
                text: "Hello".to_string(),
                x: 0.1,
                y: 0.2,
                width: 0.3,
                height: 0.05,
            }]),
        };
        let mut wire = Vec::new();
        write_frame(&mut wire, &ocr_resp, &[]).expect("write ocr resp");
        let (decoded_resp, _) = read_frame::<_, WorkerResponse>(&mut io::Cursor::new(wire))
            .expect("read ocr resp")
            .expect("some ocr resp");
        match decoded_resp {
            WorkerResponse::OcrLines { lines: Some(lines) } => {
                assert_eq!(lines.len(), 1);
                assert_eq!(lines[0].text, "Hello");
                assert!((lines[0].x - 0.1).abs() < 1e-12);
            }
            other => panic!("unexpected resp: {other:?}"),
        }

        let face_resp = WorkerResponse::FaceResult {
            regions: Some(vec![PrivacyRegion {
                x: 0.2,
                y: 0.3,
                width: 0.15,
                height: 0.2,
                kind: crate::privacy::PrivacyKind::Avatar,
            }]),
        };
        let mut wire = Vec::new();
        write_frame(&mut wire, &face_resp, &[]).expect("write face resp");
        let (decoded_face, _) = read_frame::<_, WorkerResponse>(&mut io::Cursor::new(wire))
            .expect("read face resp")
            .expect("some face resp");
        match decoded_face {
            WorkerResponse::FaceResult {
                regions: Some(regions),
            } => {
                assert_eq!(regions.len(), 1);
                assert!((regions[0].x - 0.2).abs() < 1e-12);
            }
            other => panic!("unexpected face resp: {other:?}"),
        }
    }
}
