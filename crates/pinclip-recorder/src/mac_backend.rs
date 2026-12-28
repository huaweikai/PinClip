use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

use crate::gif_enc::StreamingGifEncoder;
use crate::{
    emit_event, emit_finished, emit_started, RecordArgs, RecordFormat, RecorderEvent, CMD_CANCEL,
    CMD_RUNNING,
};

type GifFrameCallback = extern "C" fn(
    ctx: *mut c_void,
    bgra: *const u8,
    width: u32,
    height: u32,
    elapsed_ms: u64,
) -> bool;

extern "C" {
    fn pinclip_mac_rec_start_mp4(
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        fps: u32,
        max_edge: u32,
        show_cursor: bool,
        output_path: *const c_char,
        out_pixel_w: *mut u32,
        out_pixel_h: *mut u32,
        out_error: *mut *mut c_char,
    ) -> *mut c_void;

    fn pinclip_mac_rec_start_gif(
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        fps: u32,
        max_edge: u32,
        show_cursor: bool,
        cb: GifFrameCallback,
        cb_ctx: *mut c_void,
        out_pixel_w: *mut u32,
        out_pixel_h: *mut u32,
        out_error: *mut *mut c_char,
    ) -> *mut c_void;

    fn pinclip_mac_rec_frame_count(handle: *mut c_void) -> u64;
    fn pinclip_mac_rec_elapsed_ms(handle: *mut c_void) -> u64;
    fn pinclip_mac_rec_copy_runtime_error(handle: *mut c_void) -> *mut c_char;

    fn pinclip_mac_rec_stop(
        handle: *mut c_void,
        cancel: bool,
        out_frame_count: *mut u64,
        out_error: *mut *mut c_char,
    ) -> bool;

    fn pinclip_mac_rec_free_cstr(ptr: *mut c_char);
}

unsafe fn take_error(ptr: *mut c_char, fallback: &str) -> String {
    if ptr.is_null() {
        return fallback.to_string();
    }
    let msg = CStr::from_ptr(ptr).to_string_lossy().to_string();
    pinclip_mac_rec_free_cstr(ptr);
    msg
}

struct GifCallbackState {
    encoder: Option<StreamingGifEncoder>,
    output_path: std::path::PathBuf,
    error: Option<String>,
}

extern "C" fn on_gif_frame(
    ctx: *mut c_void,
    bgra: *const u8,
    width: u32,
    height: u32,
    elapsed_ms: u64,
) -> bool {
    if ctx.is_null() || bgra.is_null() || width == 0 || height == 0 {
        return false;
    }
    // ScreenCaptureKit serializes these callbacks. Rust reads the state after native stop drains them.
    let state = unsafe { &mut *(ctx as *mut GifCallbackState) };
    if state.error.is_some() {
        return false;
    }
    let Some(len) = (width as usize)
        .checked_mul(height as usize)
        .and_then(|pixels| pixels.checked_mul(4))
        .filter(|&len| len <= isize::MAX as usize)
    else {
        state.error = Some("无效的 GIF 画面尺寸".into());
        return false;
    };
    let slice = unsafe { std::slice::from_raw_parts(bgra, len) };
    let result = (|| {
        if state.encoder.is_none() {
            state.encoder = Some(StreamingGifEncoder::create(
                &state.output_path,
                width,
                height,
                Some(width.max(height)),
            )?);
        }
        state
            .encoder
            .as_mut()
            .expect("initialized GIF encoder")
            .push_bgra_frame(slice, elapsed_ms)
    })();
    match result {
        Ok(()) => true,
        Err(error) => {
            state.error = Some(error);
            false
        }
    }
}

fn monitor_capture(
    handle: *mut c_void,
    args: &RecordArgs,
    width: u32,
    height: u32,
    control: &AtomicU8,
) -> Result<u64, String> {
    let waiting_since = Instant::now();
    let mut started_at: Option<Instant> = None;
    let mut last_progress = waiting_since;
    while control.load(Ordering::SeqCst) == CMD_RUNNING {
        let runtime_error = unsafe { pinclip_mac_rec_copy_runtime_error(handle) };
        if !runtime_error.is_null() {
            return Err(unsafe { take_error(runtime_error, "macOS 录屏中断") });
        }

        let frames = unsafe { pinclip_mac_rec_frame_count(handle) };
        if let Some(start) = started_at {
            if last_progress.elapsed() >= Duration::from_millis(400) {
                last_progress = Instant::now();
                emit_event(&RecorderEvent::Progress {
                    elapsed_ms: start.elapsed().as_millis() as u64,
                    frames,
                });
            }
        } else if frames > 0 {
            started_at = Some(Instant::now());
            last_progress = Instant::now();
            emit_started(args, width, height);
        } else if waiting_since.elapsed() >= Duration::from_secs(4) {
            return Err("等待录屏首帧超时".into());
        }

        std::thread::sleep(Duration::from_millis(30));
    }
    Ok(started_at.map_or(0, |start| start.elapsed().as_millis() as u64))
}

fn stop_capture(handle: *mut c_void, discard: bool) -> Result<u64, String> {
    let mut frames = 0;
    let mut error = std::ptr::null_mut();
    let ok = unsafe { pinclip_mac_rec_stop(handle, discard, &mut frames, &mut error) };
    if !ok {
        return Err(unsafe { take_error(error, "停止 macOS 录屏失败") });
    }
    if !error.is_null() {
        unsafe { pinclip_mac_rec_free_cstr(error) };
    }
    Ok(frames)
}

pub fn run(args: &RecordArgs, control: &AtomicU8) -> Result<(), String> {
    let scale = args.scale.clamp(0.5, 4.0);
    let pt_x = f64::from(args.x) / scale;
    let pt_y = f64::from(args.y) / scale;
    let pt_w = (f64::from(args.width) / scale).max(16.0);
    let pt_h = (f64::from(args.height) / scale).max(16.0);

    match args.format {
        RecordFormat::Mp4 => run_mp4(args, pt_x, pt_y, pt_w, pt_h, control),
        RecordFormat::Gif => run_gif(args, pt_x, pt_y, pt_w, pt_h, control),
    }
}

fn run_mp4(
    args: &RecordArgs,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    control: &AtomicU8,
) -> Result<(), String> {
    let out_c = CString::new(args.output.to_string_lossy().as_ref())
        .map_err(|_| "输出路径包含非法字符".to_string())?;
    let mut px_w: u32 = 0;
    let mut px_h: u32 = 0;
    let mut err_ptr: *mut c_char = std::ptr::null_mut();

    let handle = unsafe {
        pinclip_mac_rec_start_mp4(
            x,
            y,
            w,
            h,
            args.fps,
            args.max_edge.unwrap_or(0),
            args.show_cursor,
            out_c.as_ptr(),
            &mut px_w,
            &mut px_h,
            &mut err_ptr,
        )
    };
    if handle.is_null() {
        return Err(unsafe { take_error(err_ptr, "启动 macOS 区域录屏失败") });
    }

    let capture = monitor_capture(handle, args, px_w, px_h, control);
    let cancelled = control.load(Ordering::SeqCst) == CMD_CANCEL;
    let stopped = stop_capture(handle, cancelled || capture.is_err());

    if cancelled {
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Cancelled);
        return Ok(());
    }
    let duration_ms = capture?;
    let frames = stopped?;
    emit_finished(args, duration_ms, frames)
}

fn run_gif(
    args: &RecordArgs,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    control: &AtomicU8,
) -> Result<(), String> {
    let mut gif_state = Box::new(GifCallbackState {
        encoder: None,
        output_path: args.output.clone(),
        error: None,
    });
    let state_ptr = (&mut *gif_state as *mut GifCallbackState) as *mut c_void;

    let mut px_w: u32 = 0;
    let mut px_h: u32 = 0;
    let mut err_ptr: *mut c_char = std::ptr::null_mut();

    let handle = unsafe {
        pinclip_mac_rec_start_gif(
            x,
            y,
            w,
            h,
            args.fps,
            args.max_edge.unwrap_or(0),
            args.show_cursor,
            on_gif_frame,
            state_ptr,
            &mut px_w,
            &mut px_h,
            &mut err_ptr,
        )
    };
    if handle.is_null() {
        return Err(unsafe { take_error(err_ptr, "启动 macOS GIF 录屏失败") });
    }

    let capture = monitor_capture(handle, args, px_w, px_h, control);
    let cancelled = control.load(Ordering::SeqCst) == CMD_CANCEL;
    let end_ms = unsafe { pinclip_mac_rec_elapsed_ms(handle) };
    let stopped = stop_capture(handle, cancelled || capture.is_err());
    let encoder = gif_state.encoder.take();

    if cancelled {
        drop(encoder);
        let _ = std::fs::remove_file(&args.output);
        emit_event(&RecorderEvent::Cancelled);
        return Ok(());
    }
    if let Some(error) = gif_state.error.take() {
        return Err(error);
    }
    capture?;
    stopped?;
    let encoder = encoder.ok_or("未捕获到任何画面帧")?;
    let (frames, duration_ms) = encoder.finish(end_ms)?;
    emit_finished(args, duration_ms, frames)
}
