use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use chrono::Local;
use serde::{Deserialize, Serialize};

#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[cfg(target_os = "windows")]
const HELPER_BIN_NAME: &str = "pinclip-recorder.exe";

#[cfg(not(target_os = "windows"))]
const HELPER_BIN_NAME: &str = "pinclip-recorder";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecorderStartParams {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    #[serde(default = "default_format")]
    pub format: String,
    #[serde(default)]
    pub fps: Option<u32>,
    #[serde(default)]
    pub output_dir: Option<String>,
    #[serde(default)]
    pub scale: Option<f64>,
    #[serde(default)]
    pub max_edge: Option<u32>,
    #[serde(default = "default_true")]
    pub show_cursor: bool,
}

fn default_format() -> String {
    "mp4".to_string()
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecorderStatus {
    pub available: bool,
    pub recording: bool,
    pub elapsed_ms: u64,
    pub frames: u64,
    pub format: Option<String>,
    pub output_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecorderFinishResult {
    pub path: String,
    pub duration_ms: u64,
    pub frames: u64,
    pub bytes: u64,
    pub format: String,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
enum HelperEvent {
    Started {},
    Progress {
        elapsed_ms: u64,
        frames: u64,
    },
    Finished {
        path: String,
        duration_ms: u64,
        frames: u64,
        bytes: u64,
        format: String,
    },
    Cancelled,
    Error {
        message: String,
    },
}

enum FinishOutcome {
    Finished(RecorderFinishResult),
    Cancelled,
    Error(String),
}

struct SharedProgress {
    elapsed_ms: u64,
    frames: u64,
}

struct ActiveRecording {
    child: Child,
    stdin: Option<ChildStdin>,
    started_at: Instant,
    format: String,
    output_path: PathBuf,
    progress: Arc<Mutex<SharedProgress>>,
    done_rx: mpsc::Receiver<FinishOutcome>,
}

static ACTIVE: OnceLock<Mutex<Option<ActiveRecording>>> = OnceLock::new();

fn active_lock() -> &'static Mutex<Option<ActiveRecording>> {
    ACTIVE.get_or_init(|| Mutex::new(None))
}

/// Locates the bundled short-lived `pinclip-recorder` helper binary.
/// Search order:
/// 1. Explicit `helper_dir` passed by the host (Windows `AppContext.BaseDirectory`, which works for
///    single-file self-extracting Lite/Full EXEs as well as portable/installed builds; macOS `Contents/MacOS`).
/// 2. Sibling of `std::env::current_exe()`.
/// 3. macOS `../Helpers/pinclip-recorder` relative to `Contents/MacOS`.
pub fn resolve_helper_binary(helper_dir: Option<&Path>) -> Option<PathBuf> {
    if let Some(dir) = helper_dir {
        let cand = dir.join(HELPER_BIN_NAME);
        if cand.is_file() {
            return Some(cand);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            let sibling = exe_dir.join(HELPER_BIN_NAME);
            if sibling.is_file() {
                return Some(sibling);
            }
            #[cfg(target_os = "macos")]
            if let Some(contents) = exe_dir.parent() {
                let helpers = contents.join("Helpers").join(HELPER_BIN_NAME);
                if helpers.is_file() {
                    return Some(helpers);
                }
            }
        }
    }
    None
}

fn resolve_default_output_dir(custom: Option<&str>) -> PathBuf {
    if let Some(dir) = custom.map(str::trim).filter(|s| !s.is_empty()) {
        return PathBuf::from(dir);
    }
    #[cfg(target_os = "windows")]
    if let Ok(profile) = std::env::var("USERPROFILE") {
        let desktop = PathBuf::from(profile).join("Desktop");
        if desktop.is_dir() {
            return desktop;
        }
    }
    #[cfg(not(target_os = "windows"))]
    if let Ok(home) = std::env::var("HOME") {
        let desktop = PathBuf::from(home).join("Desktop");
        if desktop.is_dir() {
            return desktop;
        }
    }
    std::env::temp_dir()
}

fn make_output_path(output_dir: Option<&str>, format: &str) -> PathBuf {
    let dir = resolve_default_output_dir(output_dir);
    let stamp = Local::now().format("%Y%m%d_%H%M%S");
    let ext = if format == "gif" { "gif" } else { "mp4" };
    let base = dir.join(format!("PinClip_Record_{stamp}.{ext}"));
    if !base.exists() {
        return base;
    }
    for n in 1..1000u32 {
        let cand = dir.join(format!("PinClip_Record_{stamp}_{n}.{ext}"));
        if !cand.exists() {
            return cand;
        }
    }
    base
}

pub fn is_available(helper_dir: Option<&Path>) -> bool {
    resolve_helper_binary(helper_dir).is_some()
}

pub fn status(helper_dir: Option<&Path>) -> RecorderStatus {
    let available = is_available(helper_dir);
    let Ok(guard) = active_lock().lock() else {
        return RecorderStatus {
            available,
            recording: false,
            elapsed_ms: 0,
            frames: 0,
            format: None,
            output_path: None,
        };
    };
    if let Some(rec) = guard.as_ref() {
        let (elapsed_ms, frames) = rec
            .progress
            .lock()
            .map(|p| {
                let wall = rec.started_at.elapsed().as_millis() as u64;
                (p.elapsed_ms.max(wall), p.frames)
            })
            .unwrap_or_else(|_| (rec.started_at.elapsed().as_millis() as u64, 0));
        RecorderStatus {
            available,
            recording: true,
            elapsed_ms,
            frames,
            format: Some(rec.format.clone()),
            output_path: Some(rec.output_path.to_string_lossy().to_string()),
        }
    } else {
        RecorderStatus {
            available,
            recording: false,
            elapsed_ms: 0,
            frames: 0,
            format: None,
            output_path: None,
        }
    }
}

pub fn start(
    params: &RecorderStartParams,
    helper_dir: Option<&Path>,
) -> Result<RecorderStatus, String> {
    let bin = resolve_helper_binary(helper_dir)
        .ok_or_else(|| format!("未找到内置录屏组件 ({HELPER_BIN_NAME})"))?;

    let format = match params.format.trim().to_ascii_lowercase().as_str() {
        "gif" => "gif".to_string(),
        _ => "mp4".to_string(),
    };
    if params.width < 16 || params.height < 16 {
        return Err("录制区域过小（至少 16×16）".to_string());
    }

    let mut guard = active_lock()
        .lock()
        .map_err(|_| "录屏状态锁异常".to_string())?;
    if guard.is_some() {
        return Err("当前已有正在进行的录屏任务".to_string());
    }

    let output_path = make_output_path(params.output_dir.as_deref(), &format);
    let mut cmd = Command::new(&bin);
    cmd.arg("--x")
        .arg(params.x.to_string())
        .arg("--y")
        .arg(params.y.to_string())
        .arg("--width")
        .arg(params.width.to_string())
        .arg("--height")
        .arg(params.height.to_string())
        .arg("--format")
        .arg(&format)
        .arg("--output")
        .arg(&output_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());

    if let Some(fps) = params.fps {
        cmd.arg("--fps").arg(fps.to_string());
    }
    if let Some(scale) = params.scale {
        cmd.arg("--scale").arg(format!("{scale:.4}"));
    }
    if let Some(max_edge) = params.max_edge.filter(|v| *v > 0) {
        cmd.arg("--max-edge").arg(max_edge.to_string());
    }
    if !params.show_cursor {
        cmd.arg("--no-cursor");
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("启动录屏引擎失败: {e}"))?;
    let stdin = child.stdin.take();
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "无法读取录屏引擎输出".to_string())?;

    let progress = Arc::new(Mutex::new(SharedProgress {
        elapsed_ms: 0,
        frames: 0,
    }));
    let (start_tx, start_rx) = mpsc::channel::<Result<(), String>>();
    let (done_tx, done_rx) = mpsc::channel::<FinishOutcome>();
    let progress_bg = Arc::clone(&progress);

    std::thread::Builder::new()
        .name("pinclip-recorder-io".to_string())
        .spawn(move || {
            let mut reader = BufReader::new(stdout);
            let mut line = String::new();
            let mut started_sent = false;
            let mut finished_sent = false;

            loop {
                line.clear();
                match reader.read_line(&mut line) {
                    Ok(0) => break,
                    Ok(_) => {
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        let Ok(ev) = serde_json::from_str::<HelperEvent>(trimmed) else {
                            continue;
                        };
                        match ev {
                            HelperEvent::Started { .. } => {
                                if !started_sent {
                                    let _ = start_tx.send(Ok(()));
                                    started_sent = true;
                                }
                            }
                            HelperEvent::Progress { elapsed_ms, frames } => {
                                if let Ok(mut p) = progress_bg.lock() {
                                    p.elapsed_ms = elapsed_ms;
                                    p.frames = frames;
                                }
                            }
                            HelperEvent::Finished {
                                path,
                                duration_ms,
                                frames,
                                bytes,
                                format,
                            } => {
                                finished_sent = true;
                                let _ = done_tx.send(FinishOutcome::Finished(
                                    RecorderFinishResult {
                                        path,
                                        duration_ms,
                                        frames,
                                        bytes,
                                        format,
                                    },
                                ));
                                break;
                            }
                            HelperEvent::Cancelled => {
                                finished_sent = true;
                                let _ = done_tx.send(FinishOutcome::Cancelled);
                                break;
                            }
                            HelperEvent::Error { message } => {
                                if !started_sent {
                                    let _ = start_tx.send(Err(message.clone()));
                                    started_sent = true;
                                }
                                finished_sent = true;
                                let _ = done_tx.send(FinishOutcome::Error(message));
                                break;
                            }
                        }
                    }
                    Err(_) => break,
                }
            }

            if !started_sent {
                let _ = start_tx.send(Err("录屏引擎异常退出".to_string()));
            }
            if !finished_sent {
                let _ = done_tx.send(FinishOutcome::Error("录屏进程意外结束".to_string()));
            }
        })
        .map_err(|e| format!("创建录屏通信线程失败: {e}"))?;

    match start_rx.recv_timeout(Duration::from_secs(8)) {
        Ok(Ok(())) => {}
        Ok(Err(msg)) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(msg);
        }
        Err(_) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err("启动录屏超时".to_string());
        }
    }

    let out_str = output_path.to_string_lossy().to_string();
    *guard = Some(ActiveRecording {
        child,
        stdin,
        started_at: Instant::now(),
        format: format.clone(),
        output_path,
        progress,
        done_rx,
    });

    Ok(RecorderStatus {
        available: true,
        recording: true,
        elapsed_ms: 0,
        frames: 0,
        format: Some(format),
        output_path: Some(out_str),
    })
}

pub fn stop() -> Result<RecorderFinishResult, String> {
    let mut session = {
        let mut guard = active_lock()
            .lock()
            .map_err(|_| "录屏状态锁异常".to_string())?;
        guard
            .take()
            .ok_or_else(|| "当前没有进行中的录屏任务".to_string())?
    };

    if let Some(mut stdin) = session.stdin.take() {
        let _ = writeln!(stdin, "stop");
        let _ = stdin.flush();
    }

    let outcome = session.done_rx.recv_timeout(Duration::from_secs(20));
    let _ = wait_child_bounded(&mut session.child, Duration::from_secs(5));

    match outcome {
        Ok(FinishOutcome::Finished(result)) => Ok(result),
        Ok(FinishOutcome::Cancelled) => Err("录屏已取消".to_string()),
        Ok(FinishOutcome::Error(msg)) => Err(msg),
        Err(_) => {
            let _ = session.child.kill();
            let _ = session.child.wait();
            Err("停止录屏并保存文件超时".to_string())
        }
    }
}

pub fn cancel_active() {
    let session = match active_lock().lock() {
        Ok(mut guard) => guard.take(),
        Err(_) => None,
    };
    let Some(mut session) = session else {
        return;
    };
    if let Some(mut stdin) = session.stdin.take() {
        let _ = writeln!(stdin, "cancel");
        let _ = stdin.flush();
    }
    let _ = session.done_rx.recv_timeout(Duration::from_secs(3));
    if !wait_child_bounded(&mut session.child, Duration::from_secs(2)) {
        let _ = session.child.kill();
        let _ = session.child.wait();
    }
    let _ = std::fs::remove_file(&session.output_path);
}

fn wait_child_bounded(child: &mut Child, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        match child.try_wait() {
            Ok(Some(_)) => return true,
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Err(_) => return true,
        }
    }
    false
}
