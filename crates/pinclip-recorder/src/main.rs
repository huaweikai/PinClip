mod gif_enc;
#[cfg(target_os = "macos")]
mod mac_backend;
#[cfg(target_os = "windows")]
mod win_backend;

use std::io::{self, BufRead, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::Arc;

use serde::Serialize;

pub const CMD_RUNNING: u8 = 0;
pub const CMD_STOP: u8 = 1;
pub const CMD_CANCEL: u8 = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecordFormat {
    Mp4,
    Gif,
}

impl RecordFormat {
    pub fn as_str(self) -> &'static str {
        match self {
            RecordFormat::Mp4 => "mp4",
            RecordFormat::Gif => "gif",
        }
    }
}

#[derive(Debug, Clone)]
pub struct RecordArgs {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub format: RecordFormat,
    pub output: PathBuf,
    pub scale: f64,
    pub max_edge: Option<u32>,
    pub show_cursor: bool,
}

/// Computes even-aligned output dimensions, optionally capping the longest edge
/// without ever upscaling. GIF defaults to a 1080px cap when `max_edge` is None.
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
pub fn compute_output_dimensions(
    src_w: u32,
    src_h: u32,
    max_edge: Option<u32>,
    is_gif: bool,
) -> (u32, u32) {
    let sw = (src_w & !1).max(16);
    let sh = (src_h & !1).max(16);
    let cap = match max_edge.filter(|v| *v >= 16) {
        Some(limit) if is_gif => Some(limit.min(1280)),
        Some(limit) => Some(limit),
        None if is_gif => Some(1080),
        None => None,
    };
    let Some(limit) = cap else {
        return (sw, sh);
    };
    let long_edge = sw.max(sh);
    if long_edge <= limit {
        return (sw, sh);
    }
    let ratio = f64::from(limit) / f64::from(long_edge);
    let out_w = ((f64::from(sw) * ratio).round() as u32 & !1).max(16);
    let out_h = ((f64::from(sh) * ratio).round() as u32 & !1).max(16);
    (out_w, out_h)
}

#[derive(Debug, Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum RecorderEvent {
    Started {
        width: u32,
        height: u32,
        fps: u32,
        format: String,
        output: String,
    },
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

pub fn emit_event(ev: &RecorderEvent) {
    if let Ok(line) = serde_json::to_string(ev) {
        let mut out = io::stdout().lock();
        let _ = writeln!(out, "{line}");
        let _ = out.flush();
    }
}

pub fn emit_started(args: &RecordArgs, width: u32, height: u32) {
    emit_event(&RecorderEvent::Started {
        width,
        height,
        fps: args.fps,
        format: args.format.as_str().into(),
        output: args.output.to_string_lossy().into_owned(),
    });
}

pub fn emit_finished(args: &RecordArgs, duration_ms: u64, frames: u64) -> Result<(), String> {
    if frames == 0 {
        return Err("未捕获到任何画面帧".into());
    }
    let file = std::fs::metadata(&args.output)
        .map_err(|err| format!("无法读取录屏文件: {err}"))?;
    if !file.is_file() || file.len() == 0 {
        return Err("录屏文件为空".into());
    }
    emit_event(&RecorderEvent::Finished {
        path: args.output.to_string_lossy().into_owned(),
        duration_ms,
        frames,
        bytes: file.len(),
        format: args.format.as_str().into(),
    });
    Ok(())
}

fn parse_args() -> Result<RecordArgs, String> {
    let raw: Vec<String> = std::env::args().skip(1).collect();
    let mut x: Option<i32> = None;
    let mut y: Option<i32> = None;
    let mut width: Option<u32> = None;
    let mut height: Option<u32> = None;
    let mut fps: Option<u32> = None;
    let mut format = RecordFormat::Mp4;
    let mut output: Option<PathBuf> = None;
    let mut scale: f64 = 1.0;
    let mut max_edge: Option<u32> = None;
    let mut show_cursor = true;

    let mut i = 0usize;
    while i < raw.len() {
        let flag = raw[i].as_str();
        let next = || -> Result<&str, String> {
            raw.get(i + 1)
                .map(String::as_str)
                .ok_or_else(|| format!("参数 {flag} 缺少值"))
        };
        match flag {
            "--x" => {
                x = Some(next()?.parse::<i32>().map_err(|_| "无效的 --x".to_string())?);
                i += 2;
            }
            "--y" => {
                y = Some(next()?.parse::<i32>().map_err(|_| "无效的 --y".to_string())?);
                i += 2;
            }
            "--width" => {
                width = Some(next()?.parse::<u32>().map_err(|_| "无效的 --width".to_string())?);
                i += 2;
            }
            "--height" => {
                height = Some(next()?.parse::<u32>().map_err(|_| "无效的 --height".to_string())?);
                i += 2;
            }
            "--fps" => {
                fps = Some(next()?.parse::<u32>().map_err(|_| "无效的 --fps".to_string())?);
                i += 2;
            }
            "--format" => {
                let v = next()?.to_ascii_lowercase();
                format = match v.as_str() {
                    "mp4" => RecordFormat::Mp4,
                    "gif" => RecordFormat::Gif,
                    _ => return Err(format!("不支持的录制格式: {v}")),
                };
                i += 2;
            }
            "--output" => {
                output = Some(PathBuf::from(next()?));
                i += 2;
            }
            "--scale" => {
                scale = next()?
                    .parse::<f64>()
                    .ok()
                    .filter(|s| s.is_finite() && *s >= 0.5 && *s <= 4.0)
                    .unwrap_or(1.0);
                i += 2;
            }
            "--max-edge" => {
                let v = next()?
                    .parse::<u32>()
                    .map_err(|_| "无效的 --max-edge".to_string())?;
                max_edge = if v == 0 { None } else { Some(v.clamp(16, 7680)) };
                i += 2;
            }
            "--no-cursor" => {
                show_cursor = false;
                i += 1;
            }
            "--version" => {
                println!("{}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            other => return Err(format!("未知参数: {other}")),
        }
    }

    let width = width.ok_or_else(|| "缺少 --width".to_string())?;
    let height = height.ok_or_else(|| "缺少 --height".to_string())?;
    if width < 16 || height < 16 {
        return Err("录制区域过小（至少 16×16）".to_string());
    }
    let output = output.ok_or_else(|| "缺少 --output".to_string())?;
    let default_fps = match format {
        RecordFormat::Mp4 => 30,
        RecordFormat::Gif => 12,
    };
    let max_fps = match format {
        RecordFormat::Mp4 => 60,
        RecordFormat::Gif => 20,
    };
    let resolved_fps = fps.unwrap_or(default_fps).clamp(5, max_fps);

    Ok(RecordArgs {
        x: x.unwrap_or(0),
        y: y.unwrap_or(0),
        width,
        height,
        fps: resolved_fps,
        format,
        output,
        scale,
        max_edge,
        show_cursor,
    })
}

fn spawn_control_listener(state: Arc<AtomicU8>) {
    std::thread::spawn(move || {
        let stdin = io::stdin();
        for line in stdin.lock().lines() {
            match line {
                Ok(text) => {
                    let cmd = text.trim().to_ascii_lowercase();
                    if cmd == "stop" {
                        state.store(CMD_STOP, Ordering::SeqCst);
                        return;
                    }
                    if cmd == "cancel" {
                        state.store(CMD_CANCEL, Ordering::SeqCst);
                        return;
                    }
                }
                Err(_) => break,
            }
        }
        // Parent closed stdin unexpectedly: cancel cleanly so no orphan process remains.
        let _ = state.compare_exchange(CMD_RUNNING, CMD_CANCEL, Ordering::SeqCst, Ordering::SeqCst);
    });
}

fn main() {
    let args = match parse_args() {
        Ok(a) => a,
        Err(message) => {
            emit_event(&RecorderEvent::Error { message });
            std::process::exit(2);
        }
    };

    if let Some(parent) = args.output.parent() {
        if let Err(err) = std::fs::create_dir_all(parent) {
            emit_event(&RecorderEvent::Error {
                message: format!("创建输出目录失败: {err}"),
            });
            std::process::exit(1);
        }
    }

    let control = Arc::new(AtomicU8::new(CMD_RUNNING));
    spawn_control_listener(Arc::clone(&control));

    #[cfg(target_os = "windows")]
    let res = win_backend::run(&args, &control);

    #[cfg(target_os = "macos")]
    let res = mac_backend::run(&args, &control);

    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    let res: Result<(), String> = Err("当前平台暂不支持区域录屏".to_string());

    if let Err(message) = res {
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Error { message });
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::compute_output_dimensions;

    #[test]
    fn scales_and_even_aligns_without_upscaling() {
        assert_eq!(compute_output_dimensions(1921, 1081, None, false), (1920, 1080));
        assert_eq!(compute_output_dimensions(3840, 2160, Some(1920), false), (1920, 1080));
        assert_eq!(compute_output_dimensions(3840, 2160, Some(1280), false), (1280, 720));
        assert_eq!(compute_output_dimensions(640, 480, Some(1280), false), (640, 480));
        assert_eq!(compute_output_dimensions(2560, 1440, None, true), (1080, 608));
        assert_eq!(compute_output_dimensions(2560, 1440, Some(1920), true), (1280, 720));
    }
}
